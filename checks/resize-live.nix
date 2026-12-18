# Spike gate (adaptive resolution, txproto-resize.patch): the desktop's X screen changes size while
# a headless Chromium streams it, and the stream must follow. After each live resize (cvt + xrandr
# as uid 1000): the page's canvas has the new size within 2 s, the browser's mouse moved to three
# desktop pixels lands within 4 px of each (read back with xdotool), the stream flows for 10 s with
# a window dragged (desktop sends and client receives over 2 kB every second), and the browser's
# picture matches the X screen (normalised RMSE under 0.10, a garbage or stretched frame is far
# above). 2560x1440 is above the 2.1 MP budget: measured, not gated. Any gated miss fails the build.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv mkNetwork idp;

  test = pkgs.testers.nixosTest {
    name = "windbreak-resize-live";
    globalTimeout = 3600;

    nodes.desktop = { lib, ... }: {
      imports = [ (mkNodeWith {
        persistentHome = false;
        seedDisc = seedWithEnv "windbreak-resize-live-seed" "KYBER_LOG_LEVEL=info\n" (mkNetwork {
          address = "10.0.2.15/24";
          gateway = "10.0.2.2";
          dns = "10.0.2.3";
        });
      }) ];
      services.journald.settings.Journal.ForwardToConsole = lib.mkForce "no";
      # Test tools only, as in nodes.nix.
      environment.systemPackages = [ pkgs.xrandr pkgs.libxcvt ];
    };
    nodes.client = {
      virtualisation.memorySize = 3072;
      virtualisation.cores = 4;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };

    testScript = { nodes, ... }: ''
      import json
      import os
      import re
      import shlex
      import subprocess
      import time
      from datetime import timedelta

      out = os.environ["out"]
      address = "${nodes.desktop.networking.primaryIPAddress}"
      client_address = "${nodes.client.networking.primaryIPAddress}"
      magick = "${pkgs.imagemagick}/bin/magick"
      results = []


      def result(label, ok, detail="", gated=True):
          results.append({"label": label, "ok": ok, "detail": detail, "gated": gated})
          tag = ("PASS" if ok else "FAIL") if gated else ("INFO" if ok else "MISS")
          print(f"RESULT {tag} {label}" + (f": {detail}" if detail else ""), flush=True)


      def x(command):
          return desktop.execute(f"as-desktop sh -c {shlex.quote(command)} 2>&1")


      start_all()
      desktop.wait_for_unit("windbreak-desktop.service")
      desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
      desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
      # A window to drag, so the encoder has work (started here: Nextcloud's autostart can take minutes on a busy host).
      desktop.execute("as-desktop-unit sh -c 'mousepad >/dev/null 2>&1 &'")
      desktop.wait_until_succeeds("as-desktop wmctrl -l | grep -q Mousepad", timeout=timedelta(seconds=300))
      client.wait_for_unit("multi-user.target")
      output = x("xrandr | awk '/ connected/ {print $1; exit}'")[1].strip()
      net = desktop.succeed(f"ip -o route get {client_address} | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'").strip()
      client_net = client.succeed(f"ip -o route get {address} | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'").strip()

      token = open("${idp}/token").read().strip()
      client.copy_from_host("${./browser_probe.py}", "/tmp/browser_probe.py")
      client.copy_from_host("${./resize_probe.py}", "/tmp/resize_probe.py")
      client.execute(
          "chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors "
          "--autoplay-policy=no-user-gesture-required --window-size=1920,1080 "
          "--remote-debugging-port=9222 --user-data-dir=/tmp/chrome about:blank >/tmp/chromium.log 2>&1 &"
      )
      client.wait_until_succeeds("python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')\"", timeout=timedelta(seconds=120))
      url = f"https://{address}:8443/webclient/#kyber={token}"
      client.execute(f"python3 /tmp/resize_probe.py '{url}' >/tmp/probe.json 2>/tmp/probe.err &")


      def last_sample():
          line = client.execute("grep -a '^{' /tmp/probe.err | tail -n 1")[1].strip()
          return json.loads(line) if line else None


      def wait_canvas(w, h, timeout, since=0.0):
          """Seconds (the driver's clock) until a sample newer than `since` (the client's clock) shows
          a w x h canvas, or None. The probe samples every 0.25 s; a check costs about 0.1 s."""
          started = time.monotonic()
          while time.monotonic() - started < timeout:
              sample = last_sample()
              if sample and sample["at"] > since and sample["page"] and {"w": w, "h": h} in sample["page"]["canvases"]:
                  return time.monotonic() - started
              time.sleep(0.05)
          return None


      if wait_canvas(1920, 1080, 180) is None:
          print("PROBE tail\n" + client.execute("tail -n 30 /tmp/probe.err | cut -c1-300")[1])
          raise Exception("no 1920x1080 canvas: the stream never started")
      print("STREAMING at 1920x1080; decoder", json.dumps(last_sample()["page"].get("decoder")))
      time.sleep(3)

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
          return None


      def journal_mark():
          return desktop.succeed("date '+%Y-%m-%d %H:%M:%S.%N'").strip()[:23]


      def kyber_log(since):
          return desktop.execute(f"journalctl -u windbreak-desktop.service --since '{since}' --no-pager -o short-precise | grep -v actix_web | cut -c1-300")[1]


      def counter(machine, iface, which):
          return int(machine.succeed(f"cat /sys/class/net/{iface}/statistics/{which}_bytes"))


      def flowing(w, h, seconds=10):
          per_second, step = [], 0
          tx0, rx0 = counter(desktop, net, "tx"), counter(client, client_net, "rx")
          ww, wh = min(728, w - 100), min(450, h - 200)
          for _ in range(seconds):
              end = time.monotonic() + 1
              while time.monotonic() < end:
                  x(f"wmctrl -r Mousepad -e 0,{50 + (40 * step) % max(w - ww - 100, 1)},{60 + (25 * step) % max(h - wh - 150, 1)},{ww},{wh}")
                  step += 1
                  time.sleep(0.15)
              tx1, rx1 = counter(desktop, net, "tx"), counter(client, client_net, "rx")
              per_second.append((tx1 - tx0, rx1 - rx0))
              tx0, rx0 = tx1, rx1
          return per_second


      current = ["1920x1080_60.00"]


      def resize(w, h):
          line = x(f"cvt {w} {h} 60 | sed -n 's/^Modeline //p'")[1].strip()
          name, params = line.split(None, 1)
          name = name.strip('"')
          x(f"xrandr --newmode {name} {params}")
          x(f"xrandr --addmode {output} {name}")
          switch = time.monotonic()
          status, error = x(f"xrandr --output {output} --mode {name}")
          if status == 0 and current[0] != name:
              x(f"xrandr --delmode {output} {current[0]}; xrandr --rmmode {current[0]}")  # BadAccess on the boot mode: harmless
              current[0] = name
          return status, error.strip(), switch


      def pointer(w, h):
          worst = 0
          for px, py in [(w // 2, h // 2), (w - 40, h - 40), (40, 40)]:
              answer = probe("move", x=px, y=py, w=w, h=h)
              time.sleep(0.6)
              match = re.search(r"x:(\d+) y:(\d+)", x("xdotool getmouselocation")[1])
              got = (int(match.group(1)), int(match.group(2))) if match else None
              off = max(abs(got[0] - px), abs(got[1] - py)) if got else 9999
              worst = max(worst, off)
              print(f"POINTER {w}x{h}: desktop ({px},{py}) css {answer and answer.get('css')} -> X {got}")
          return worst


      def picture(label, w, h):
          """Normalised RMSE of the browser's canvas against the X screen, or None without a screenshot."""
          name = f"{label}"
          desktop.succeed(f"as-desktop xwd -root -silent -out /tmp/{name}.xwd")
          answer = probe("shot", path=f"/tmp/{name}-browser.png")
          desktop.copy_from_machine(f"/tmp/{name}.xwd", "")
          subprocess.run([magick, f"{out}/{name}.xwd", f"{out}/{name}-x.png"], check=False)
          os.remove(f"{out}/{name}.xwd")
          if not answer or answer.get("shot") != "ok":
              return None
          client.copy_from_machine(f"/tmp/{name}-browser.png", "")
          sample = last_sample()
          left, top, cw, ch = [round(v) for v in sample["page"]["rect"]]
          subprocess.run([magick, f"{out}/{name}-browser.png", "-crop", f"{cw}x{ch}+{left}+{top}", "+repage",
                          "-resize", f"{w}x{h}!", f"{out}/{name}-browser-canvas.png"], check=True)
          measure = subprocess.run([magick, "compare", "-metric", "RMSE", f"{out}/{name}-browser-canvas.png", f"{out}/{name}-x.png", "null:"],
                                   capture_output=True, text=True)
          try:
              return float(measure.stderr.split("(")[1].split(")")[0])
          except (IndexError, ValueError):
              print(f"PICTURE {label}: compare said {measure.stderr.strip()}")
              return None


      steps = [(1080, 1920, True), (1920, 1080, True), (1280, 800, True), (800, 1280, True), (1920, 1080, True), (2560, 1440, False)]
      since_all = journal_mark()
      for number, (w, h, gated) in enumerate(steps, 1):
          label = f"{number:02d}-live-{w}x{h}"
          mark = journal_mark()
          events_before = int(client.execute("grep -ac '^EVENT ' /tmp/probe.err")[1].strip() or 0)
          before = last_sample()["at"]
          status, error, switch = resize(w, h)
          switched = time.monotonic() - switch
          result(f"{label}: xrandr sets the size", status == 0, f"{switched:.2f} s {error}".strip(), gated)
          seen = wait_canvas(w, h, 15, since=before)
          # From the xrandr call to the canvas.
          took = None if seen is None else switched + seen
          result(f"{label}: the canvas follows within 2 s", took is not None and took <= 2,
                 "not in 15 s" if took is None else f"{took:.2f} s", gated)
          time.sleep(1)
          worst = pointer(w, h)
          result(f"{label}: the pointer maps within 4 px", worst <= 4, f"worst {worst} px", gated)
          per_second = flowing(w, h)
          print(f"FLOW {label} (tx desktop, rx client, per second): {per_second}")
          # Audio alone is about 7 kB/s: video of a dragged window brings the 10 s well above 150 kB.
          result(f"{label}: the stream flows for 10 s", all(t > 2000 and r > 2000 for t, r in per_second) and sum(r for _, r in per_second) > 150000,
                 f"min tx {min(t for t, _ in per_second)} B/s, min rx {min(r for _, r in per_second)} B/s, rx {sum(r for _, r in per_second)} B in 10 s", gated)
          x("wmctrl -r Mousepad -e 0,100,100,728,450")
          time.sleep(2)
          rmse = picture(label, w, h)
          result(f"{label}: the browser's picture is the X screen", rmse is not None and rmse < 0.10,
                 "no screenshot" if rmse is None else f"normalised RMSE {rmse:.3f}", gated)
          log = kyber_log(mark)
          print(f"DECODER after {label}: {json.dumps((last_sample() or {}).get('page', {}) and last_sample()['page'].get('decoder'))}")
          print(f"BROWSER console during {label}\n" + client.execute(f"grep -a '^EVENT ' /tmp/probe.err | tail -n +{events_before + 1} | grep -av -e skipped -e Buffering | tail -n 25 | cut -c1-300")[1])
          print(f"KYBER log during {label}\n" + "\n".join(l for l in log.splitlines() if not any(k in l for k in ["Dropping", "Queue input", "Cannot get the image"]))[-3000:])
          print(f"KYBER {label}: graph rebuilt {log.count('rebuilding the graph')}, encoder reconfigured {log.count('Configuration change detected')}, "
                f"BadMatch bursts {log.count('Cannot get the image data')}, recovered {log.count('BadMatch errors')}, "
                f"on-the-fly warnings {log.count('on the fly')}, dropped filtered frames {log.count('Dropping filtered')}")
          time.sleep(1)

      print("KYBER log over the live resizes (sizes, changes, errors, warnings)\n" + "\n".join(
          l for l in kyber_log(since_all).splitlines() if "Dropping" not in l and "Queue input" not in l and re.search(r"(?i)rebuild|config|resiz|change|error|warn|fail|display update|screen|badmatch|flushed|recreate", l))[-12000:])
      # The probe exits on stop without an answer.
      client.succeed(f"echo {shlex.quote(json.dumps(dict(id=command_id[0] + 1, op='stop')))} >>/tmp/probe.cmd")
      client.wait_until_succeeds("test -s /tmp/probe.json", timeout=timedelta(seconds=60))
      events = json.loads(client.succeed("cat /tmp/probe.json"))["events"]
      print("BROWSER events naming a size, a resize, a frame or an error\n" +
            "\n".join(e for e in events if re.search(r"(?i)resiz|canvas|display list|frame|error|fail|decoder", e))[-6000:])
      desktop.succeed("journalctl -u windbreak-desktop.service --no-pager -o short-precise >/tmp/desktop.journal")
      desktop.copy_from_machine("/tmp/desktop.journal", "")
      client.succeed("cp /tmp/probe.err /tmp/probe.log")
      client.copy_from_machine("/tmp/probe.log", "")
      with open(f"{out}/results.json", "w") as handle:
          json.dump(results, handle, indent=1)
      print("SUMMARY\n" + "\n".join(f"{'PASS' if r['ok'] else 'FAIL'}{"" if r['gated'] else ' (not gated)'} {r['label']}: {r['detail']}" for r in results))
      missed = [r["label"] for r in results if r["gated"] and not r["ok"]]
      assert not missed, missed
    '';
  };
in
{
  resize-live = test;
}
