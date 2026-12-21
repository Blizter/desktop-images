# Certificate renewal (work/patches/kyctl-port-release.patch), in a test-only build: kycontroller
# compiled with the feature test-cert-renewal (pkgs/kyber: kyber-test-renewal) takes the renewal delay
# from KYBER_TEST_CERT_RENEW_AFTER_SECS, here 30 s instead of a day. A headless Chromium on a second
# VM opens a stream (the endpoint's first certificate, hash H1), keeps it playing past the delay, then
# opens the web client again: the next start_mux must renew the certificate in place ("Renewed the
# WebTransport certificate", a hash other than H1, no new bind) and the new stream must play over
# WebTransport, which it can only do if the browser was given the new hash. Any miss fails the build.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv mkNetwork idp;

  test = pkgs.testers.nixosTest {
    name = "windbreak-kyber-renewal";
    globalTimeout = 1800;

    nodes.desktop = { lib, ... }: {
      imports = [ (mkNodeWith {
        persistentHome = false;
        seedDisc = seedWithEnv "windbreak-renewal-seed" "KYBER_LOG_LEVEL=info\nKYBER_TEST_CERT_RENEW_AFTER_SECS=30\n" (mkNetwork {
          address = "10.0.2.15/24";
          gateway = "10.0.2.2";
          dns = "10.0.2.3";
        });
      }) ];
      windbreak.kyber.package = lib.mkForce self.packages.x86_64-linux.kyber-test-renewal;
      services.journald.settings.Journal.ForwardToConsole = lib.mkForce "no";
    };
    nodes.client = {
      virtualisation.memorySize = 3072;
      virtualisation.cores = 4;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };

    testScript = { nodes, ... }: ''
      import json
      import re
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
      client.execute("python3 /tmp/reconnect_probe.py about:blank >/tmp/probe.json 2>/tmp/probe.err &")
      client.wait_until_succeeds("grep -q '^{' /tmp/probe.err", timeout=timedelta(seconds=60))
      url = f"https://{address}:8443/webclient/#kyber={token}"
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
          found = []
          for line in client.execute("grep -a '^EVENT ' /tmp/probe.err")[1].splitlines():
              fields = line.split(" ", 2)
              try:
                  if float(fields[1]) >= at:
                      found.append(fields[2])
              except (IndexError, ValueError):
                  pass
          return found


      def kyber_log():
          return desktop.succeed("journalctl -u windbreak-desktop.service --no-pager -o cat | grep kycontroller | cut -c1-300")


      def open_stream(label):
          opened = probe("open", url=url, blank=1)["at"]
          started = time.monotonic()
          while time.monotonic() - started < 120:
              if any("First video frame rendered" in e for e in events_since(opened)):
                  break
              time.sleep(0.5)
          events = events_since(opened)
          frame = any("First video frame rendered" in e for e in events)
          result(f"{label}: a first video frame", frame, f"{time.monotonic() - started:.1f} s" if frame else "none in 120 s")
          result(f"{label}: over WebTransport", any("Connect using Webtransport backend" in e for e in events))
          return frame


      def flowing(seconds):
          per_second, step = [], 0
          tx0 = int(desktop.succeed(f"cat /sys/class/net/{net}/statistics/tx_bytes"))
          for _ in range(seconds):
              end = time.monotonic() + 1
              while time.monotonic() < end:
                  desktop.execute(f"as-desktop wmctrl -r Mousepad -e 0,{100 + 40 * (step % 12)},{100 + 25 * (step % 12)},728,450")
                  step += 1
                  time.sleep(0.15)
              tx1 = int(desktop.succeed(f"cat /sys/class/net/{net}/statistics/tx_bytes"))
              per_second.append(tx1 - tx0)
              tx0 = tx1
          return per_second


      if open_stream("first stream"):
          result("the test build takes its renewal delay from the env", "renewed after 30 s" in kyber_log())
          first = re.findall(r"Generated certificate with hash: ([0-9a-f]{64})", kyber_log())
          result("the endpoint generated a certificate (H1)", len(first) == 1, first[0] if first else "none")
          started_at = time.monotonic()
          # The renewal delay passes while this stream plays: it must go on, on its old certificate.
          per_second = flowing(40)
          result("the first stream keeps playing past the 30 s delay", all(b > 2000 for b in per_second), f"tx B/s {per_second}")
          if open_stream("stream after the delay"):
              log = kyber_log()
              renewed = re.findall(r"Renewed the WebTransport certificate, new hash: ([0-9a-f]{64})", log)
              result("the next start_mux renewed the certificate", len(renewed) >= 1, renewed[0] if renewed else "no 'Renewed the WebTransport certificate'")
              result("the new hash differs from H1", bool(renewed and first and renewed[0] != first[0]))
              result("no new bind: one endpoint start", log.count("Starting common Kymux server") == 1, f"{log.count('Starting common Kymux server')} starts")
              result("no start was rejected", "Kymux start rejected" not in log)
              per_second = flowing(5)
              result("the new stream flows", all(b > 2000 for b in per_second), f"tx B/s {per_second}")
      print("KYBER kycontroller lines naming the data plane\n" + "\n".join(l for l in kyber_log().splitlines() if any(k in l for k in ["Kymux", "certificate", "Session st"]))[-5000:])
      assert not failures, failures
    '';
  };
in
{
  kyber-renewal = test;
}
