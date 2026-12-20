# Reconnect (work/patches/kyctl-port-release.patch): a headless Chromium on a second VM opens the web
# client, checks that the stream plays, closes the page and opens it again at once, `cycles` times,
# with a short and varied time on about:blank in between. Stock Kyber tears its QUIC data-plane
# endpoint down when the last session ends while the old connection still holds the UDP socket, so a
# new session's start could fail with "Kymux start rejected: ... AddrInUse" (adaptive-resolution
# spike, 2026-12-18). Each cycle must give a first video frame, a 1920x1080 canvas, a WebTransport
# session, a stream that flows for 5 s and no AddrInUse in the journal; any miss fails the build.
# One unscored warm-up open comes first. Over the run the endpoint must start exactly once and never
# stop (stock starts it per session, so a revert of the patch fails here), and at most one cycle may
# need a second open because its page never reached Kyber.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv mkNetwork idp;

  mk = { name, cycles ? 10 }: pkgs.testers.nixosTest {
    inherit name;
    globalTimeout = 3600;

    nodes.desktop = { lib, ... }: {
      imports = [ (mkNodeWith {
        persistentHome = false;
        seedDisc = seedWithEnv "windbreak-reconnect-seed" "KYBER_LOG_LEVEL=info\n" (mkNetwork {
          address = "10.0.2.15/24";
          gateway = "10.0.2.2";
          dns = "10.0.2.3";
        });
      }) ];
      services.journald.settings.Journal.ForwardToConsole = lib.mkForce "no";
    };
    nodes.client = {
      virtualisation.memorySize = 3072;
      virtualisation.cores = 4;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };

    testScript = { nodes, ... }: ''
      import json
      import shlex
      import time
      from datetime import timedelta

      address = "${nodes.desktop.networking.primaryIPAddress}"
      client_address = "${nodes.client.networking.primaryIPAddress}"
      failures = []


      def result(label, ok, detail=""):
          print(f"RESULT {'PASS' if ok else 'FAIL'} {label}" + (f": {detail}" if detail else ""), flush=True)
          if not ok:
              failures.append(label)


      start_all()
      desktop.wait_for_unit("windbreak-desktop.service")
      desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
      desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
      # A window to drag, so the encoder has work (started here: Nextcloud's autostart can take minutes on a busy host).
      desktop.execute("as-desktop-unit sh -c 'mousepad >/dev/null 2>&1 &'")
      desktop.wait_until_succeeds("as-desktop wmctrl -l | grep -q Mousepad", timeout=timedelta(seconds=300))
      client.wait_for_unit("multi-user.target")
      net = desktop.succeed(f"ip -o route get {client_address} | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'").strip()

      token = open("${idp}/token").read().strip()
      client.copy_from_host("${./browser_probe.py}", "/tmp/browser_probe.py")
      client.copy_from_host("${./reconnect_probe.py}", "/tmp/reconnect_probe.py")
      client.execute(
          "chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors "
          "--autoplay-policy=no-user-gesture-required --window-size=1920,1080 "
          "--remote-debugging-port=9222 --user-data-dir=/tmp/chrome about:blank >/tmp/chromium.log 2>&1 &"
      )
      client.wait_until_succeeds("python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')\"", timeout=timedelta(seconds=120))
      # By its IPv4 address: Kyber's data plane listens on IPv4 only (browser.nix).
      url = f"https://{address}:8443/webclient/#kyber={token}"
      client.execute("python3 /tmp/reconnect_probe.py about:blank >/tmp/probe.json 2>/tmp/probe.err &")
      client.wait_until_succeeds("grep -q '^{' /tmp/probe.err", timeout=timedelta(seconds=60))

      command_id = [0]


      def probe(op, **fields):
          command_id[0] += 1
          number = command_id[0]
          client.succeed(f"echo {shlex.quote(json.dumps(dict(id=number, op=op, **fields)))} >>/tmp/probe.cmd")
          deadline = time.monotonic() + 60
          while time.monotonic() < deadline:
              line = client.execute(f"grep -a '\"id\": {number},' /tmp/probe.ack")[1].strip()
              if line:
                  return json.loads(line)
              time.sleep(0.2)
          raise Exception(f"the probe did not answer {op} in 60 s")


      def events_since(at):
          """Console events of the page after the unix time `at`."""
          found = []
          for line in client.execute("grep -a '^EVENT ' /tmp/probe.err")[1].splitlines():
              fields = line.split(" ", 2)
              try:
                  if float(fields[1]) >= at:
                      found.append(fields[2])
              except (IndexError, ValueError):
                  pass
          return found


      def canvas_since(at, w=1920, h=1080):
          for line in reversed(client.execute("grep -a '^{' /tmp/probe.err | tail -n 400")[1].splitlines()):
              sample = json.loads(line)
              if sample["at"] < at:
                  return False
              if sample["page"] and {"w": w, "h": h} in sample["page"]["canvases"]:
                  return True
          return False


      def journal_mark():
          return desktop.succeed("date '+%Y-%m-%d %H:%M:%S.%N'").strip()[:23]


      def kyber_log(since):
          return desktop.execute(f"journalctl -u windbreak-desktop.service --since '{since}' --no-pager -o short-precise | grep -v actix_web | cut -c1-300")[1]


      def tx_bytes():
          return int(desktop.succeed(f"cat /sys/class/net/{net}/statistics/tx_bytes"))


      def flowing(seconds=5):
          """Bytes per second the desktop sends while a window is dragged."""
          per_second, step, tx0 = [], 0, tx_bytes()
          for _ in range(seconds):
              end = time.monotonic() + 1
              while time.monotonic() < end:
                  desktop.execute(f"as-desktop wmctrl -r Mousepad -e 0,{100 + 40 * (step % 12)},{100 + 25 * (step % 12)},728,450")
                  step += 1
                  time.sleep(0.15)
              tx1 = tx_bytes()
              per_second.append(tx1 - tx0)
              tx0 = tx1
          return per_second


      # Seconds on about:blank between closing a stream and opening the next: mostly at once.
      blanks = [0.2, 1, 0.2, 3, 0.5, 0.2, 8, 0.2, 1, 0.2]
      since_all = journal_mark()
      # Unscored warm-up: the first page load after boot compiles the client's wasm and starts
      # Chromium's decoder cold (on a busy host it missed its first frame in 2 of 3 runs).
      warm = probe("open", url=url, blank=0.2)["at"]
      started = time.monotonic()
      while time.monotonic() - started < 120 and not any("First video frame rendered" in e for e in events_since(warm)):
          time.sleep(0.5)
      print(f"WARM-UP first frame: {'none in 120 s' if time.monotonic() - started >= 120 else f'{time.monotonic() - started:.1f} s'} (not scored)")
      timings = []
      retries = []
      for cycle in range(1, ${toString cycles} + 1):
          blank = blanks[(cycle - 1) % len(blanks)]
          mark = journal_mark()
          holder = desktop.execute("ss -uanp 'sport = :8443' | tail -n +2")[1].strip()
          for attempt in (1, 2):
              answer = probe("open", url=url, blank=blank)
              opened = answer["at"]
              started = time.monotonic()
              frame = None
              while time.monotonic() - started < 90:
                  if any("First video frame rendered" in e for e in events_since(opened)):
                      frame = time.monotonic() - started
                      break
                  time.sleep(0.5)
              log = kyber_log(mark)
              # A page that never reached Kyber (no login: on a loaded host Chromium can abort its
              # own wasm download) says nothing about the data plane: once more, reported.
              if frame is not None or "Logging in" in log or attempt == 2:
                  break
              retries.append(cycle)
              print(f"RETRY cycle {cycle}: the page never signed in to Kyber; its last events\n" + "\n".join(events_since(opened)[-5:]))
          events = events_since(opened)
          addr_in_use = log.count("AddrInUse")
          label = f"cycle {cycle} (after {blank} s on about:blank)"
          print(f"CYCLE {cycle}: UDP 8443 before opening: {holder or 'free'}")
          result(f"{label}: no AddrInUse", addr_in_use == 0, f"{addr_in_use} lines" if addr_in_use else "")
          result(f"{label}: a first video frame", frame is not None, f"{frame:.1f} s after opening" if frame is not None else "none in 90 s")
          if frame is None:
              print(f"MISSED cycle {cycle}: 'Logging in' in the log: {'Logging in' in log}, 'Session started' in the log: {'Session started' in log}, "
                    f"config packets sent (video and audio): {log.count('Send config packet')}")
              print(f"KYBER log, cycle {cycle} (kycontroller and errors)\n" + "\n".join(l for l in log.splitlines() if "kycontroller" in l or "ERROR" in l)[-6000:])
              print(f"PROBE samples, cycle {cycle}\n" + client.execute("grep -a '^{' /tmp/probe.err | tail -n 3 | cut -c1-300")[1])
              print(f"BROWSER events, cycle {cycle}\n" + "\n".join(events[-30:]))
              continue
          timings.append(frame)
          result(f"{label}: over WebTransport", any("Connect using Webtransport backend" in e for e in events))
          # The canvas takes the stream's size a moment after the first frame.
          deadline = time.monotonic() + 15
          while not canvas_since(opened) and time.monotonic() < deadline:
              time.sleep(0.5)
          result(f"{label}: a 1920x1080 canvas", canvas_since(opened))
          per_second = flowing()
          result(f"{label}: the stream flows for 5 s", all(b > 2000 for b in per_second), f"tx B/s {per_second}")

      if timings:
          print(f"TIME first frame after opening: min {min(timings):.1f} s, max {max(timings):.1f} s, over {len(timings)} cycles")
      # The probe exits on stop without an answer.
      client.succeed(f"echo {shlex.quote(json.dumps(dict(id=command_id[0] + 1, op='stop')))} >>/tmp/probe.cmd")
      whole = kyber_log(since_all)
      for line in ["Starting common Kymux server", "Stopping shared Kymux infrastructure", "Kymux start rejected", "Session started"]:
          print(f"COUNT {line}: {whole.count(line)}")
      # The revert detector: stock Kyber starts (and stops) the endpoint once per session.
      result("one data-plane endpoint for the whole run (warm-up and every cycle)", whole.count("Starting common Kymux server") == 1,
             f"started {whole.count('Starting common Kymux server')} times")
      result("the endpoint is never stopped", whole.count("Stopping shared Kymux infrastructure") == 0,
             f"stopped {whole.count('Stopping shared Kymux infrastructure')} times")
      result("at most one retry of a page that never reached Kyber", len(retries) <= 1, f"retried cycles {retries}" if retries else "none")
      print("KYBER log lines naming the data plane\n" + "\n".join(
          l for l in kyber_log(since_all).splitlines() if any(k in l for k in ["Kymux", "kymux", "AddrInUse", "Session st", "takes over"]))[-6000:])
      assert not failures, failures
    '';
  };
in
{
  kyber-reconnect = mk { name = "windbreak-kyber-reconnect"; };
}
