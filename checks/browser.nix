# The web client in a real browser (P2, as far as it goes in a VM): a headless Chromium on a second
# VM opens https://desktop:8443/webclient/ with the realm's token (the portal's "#kyber=<token>"
# hand-off), and the test looks at what the page shows. This runs Kyber's wasm (the build with
# Binaryen 133's wasm-opt), WebTransport to the data plane and WebCodecs for the video.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedUserNet idp;

  test = pkgs.testers.nixosTest {
    name = "windbreak-browser";

    nodes.desktop = mkNodeWith { persistentHome = false; seedDisc = seedUserNet; };
    nodes.client = {
      virtualisation.memorySize = 3072;
      virtualisation.cores = 2;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };

    testScript = { nodes, ... }: ''
      import json
      import os
      import subprocess
      import time
      from datetime import timedelta

      out = os.environ["out"]
      failures = []


      def check(label, condition, detail=""):
          print(f"CHECK {'ok  ' if condition else 'FAIL'} {label}" + (f": {detail}" if detail else ""), flush=True)
          if not condition:
              failures.append(label)


      start_all()
      desktop.wait_for_unit("windbreak-desktop.service")
      desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
      desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
      client.wait_for_unit("multi-user.target")
      print("NETWORK desktop:", desktop.succeed("ip -br addr"))
      client.succeed("ping -c 2 -W 3 desktop")
      client.wait_until_succeeds("python3 -c \"import ssl,socket; s=socket.create_connection(('desktop',8443),5); c=ssl.create_default_context(); c.check_hostname=False; c.verify_mode=ssl.CERT_NONE; c.wrap_socket(s)\"", timeout=timedelta(seconds=30))

      token = open("${idp}/token").read().strip()
      client.copy_from_host("${./browser_probe.py}", "/tmp/browser_probe.py")
      client.execute(
          "chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors "
          "--autoplay-policy=no-user-gesture-required --window-size=1920,1080 "
          "--remote-debugging-port=9222 --user-data-dir=/tmp/chrome about:blank >/tmp/chromium.log 2>&1 &"
      )
      client.wait_until_succeeds("python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')\"", timeout=timedelta(seconds=120))
      print("CHROMIUM", client.succeed("python3 -c \"import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:9222/json/version').read().decode())\""))

      t0 = time.monotonic()
      # By its IPv4 address: the test network is dual-stack and Kyber's data plane listens on IPv4 only
      # (the VM's address from the operator is IPv4 too), so a name that resolves to both would send QUIC to IPv6.
      address = "${nodes.desktop.networking.primaryIPAddress}"
      client.execute(f"python3 /tmp/browser_probe.py 'https://{address}:8443/webclient/#kyber={token}' 45 /tmp/web.png >/tmp/probe.json 2>/tmp/probe.err &")
      time.sleep(25)
      print("AGENT while the browser is connected:", desktop.succeed("fetch http://127.0.0.1:8444/state").strip())
      print("DESKTOP processes\n" + desktop.succeed("ps -eo pid,pcpu,etimes,cputime,rss,args --sort=-pcpu | head -8 | cut -c1-150"))
      client.wait_until_succeeds("test -s /tmp/probe.json", timeout=timedelta(seconds=120))
      print("PROBE stderr\n" + client.succeed("cat /tmp/probe.err"))
      print("CHROMIUM log\n" + client.succeed("tail -30 /tmp/chromium.log"))
      print("DESKTOP kycontroller log\n" + desktop.succeed("journalctl -u windbreak-desktop.service --no-pager -o cat | grep -E 'kycontroller|kymux|kycom|Session|stream' | tail -40 | cut -c1-240"))
      client.copy_from_machine("/tmp/web.png", "")
      os.makedirs("/build/screens", exist_ok=True)
      subprocess.run(["cp", f"{out}/web.png", "/build/screens/"], check=False)
      probe = json.loads(client.succeed("cat /tmp/probe.json"))
      print("BROWSER samples:", json.dumps(probe["samples"], indent=1)[:3000])
      screenshot = f"{out}/web.png"
      desktop.succeed("as-desktop xwd -root -silent -out /run/windbreak-desktop/real.xwd")
      desktop.copy_from_machine("/run/windbreak-desktop/real.xwd", "")
      subprocess.run(["${pkgs.imagemagick}/bin/magick", f"{out}/real.xwd", f"{out}/desktop.png"], check=True)
      os.remove(f"{out}/real.xwd")
      fraction = subprocess.run(
          ["${pkgs.imagemagick}/bin/magick", screenshot, "-fuzz", "8%", "-fill", "white", "-opaque", "#003366",
           "-fill", "black", "+opaque", "white", "-format", "%[fx:mean]", "info:"],
          capture_output=True, text=True).stdout
      print("SCREENSHOT share of the desktop's backdrop colour in the browser's page:", fraction)
      check("the page shows the desktop's backdrop (more than a fifth of it)", float(fraction or 0) > 0.2, fraction)
      print(f"TIME browser part: {time.monotonic() - t0:.1f} s")
      assert not failures, failures
    '';
  };
in
{
  browser-office = test;
}
