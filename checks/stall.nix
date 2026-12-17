# Investigation (not a gate): how often does a session's first video picture fail to start? Each
# iteration boots the desktop VM (and a client VM with headless Chromium) cold, opens the web client
# once, and records when the page's first frame came and what the server logged. With `cycles`, it
# then starts that many further sessions over WebSocket on the same boot and times their first video.
# Debug logging is on (KYBER_LOG_LEVEL in the settings disc: test only).
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv defaultNetwork mkNetwork idp;

  mk = { name, desktopCores ? 4, clientCores ? 4, iterations ? 10, browser ? true, cycles ? 0, logLevel ? "debug" }:
    pkgs.testers.nixosTest {
      inherit name;
      globalTimeout = 10800;
      nodes.desktop = mkNodeWith {
        persistentHome = false;
        cores = desktopCores;
        seedDisc = seedWithEnv "${name}-seed" "KYBER_LOG_LEVEL=${logLevel}\n" (mkNetwork {
          address = "10.0.2.15/24";
          gateway = "10.0.2.2";
          dns = "10.0.2.3";
        });
      };
      nodes.client = {
        virtualisation.memorySize = 3072;
        virtualisation.cores = clientCores;
        environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
      };
      testScript = { nodes, ... }: ''
        import json
        import re
        import time
        from datetime import timedelta

        address = "${nodes.desktop.networking.primaryIPAddress}"
        token = open("${idp}/token").read().strip()
        results = []
        KEY = r"config packet|Session started|Start Kymux|Start video|Start audio|Start Audio|Start Video|Last client|frame=   0 |Connection received|libx264 - profile|Encoder initialized|kyavserver - Using|Start Inputservice|ERROR|WARN|kycom::connection|packet sink - connect|register_io_cb|Start screen grab|Start audio grab|Using XCB|PulseAudio connection|Connecting to PulseAudio|drm_card"

        start_all()
        for index in range(${toString iterations}):
            if index:
                desktop.start()
                client.start()
            desktop.wait_for_unit("windbreak-desktop.service")
            desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
            desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
            desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
            row = {"iteration": index}
            if ${if browser then "True" else "False"}:
                client.wait_for_unit("multi-user.target")
                client.copy_from_host("${./browser_probe.py}", "/tmp/browser_probe.py")
                client.execute(
                    "chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors "
                    "--autoplay-policy=no-user-gesture-required --window-size=1920,1080 "
                    "--remote-debugging-port=9222 --user-data-dir=/tmp/chrome about:blank >/tmp/chromium.log 2>&1 &"
                )
                client.wait_until_succeeds("python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')\"", timeout=timedelta(seconds=120))
                t0 = time.monotonic()
                client.execute(f"python3 /tmp/browser_probe.py 'https://{address}:8443/webclient/#kyber={token}' 50 - >/tmp/probe.json 2>/tmp/probe.err &")
                time.sleep(55)
                err = client.execute("cat /tmp/probe.err")[1]
                first = None
                for line in err.splitlines():
                    if line.startswith('{"at"') and '"w": 1920, "h": 1080' in line:
                        first = json.loads(line)["at"]
                        break
                events = client.execute("grep -a '^EVENT' /tmp/probe.err | grep -a -i -E 'video|codec|keyframe|canvas|webtransport|Session started|Streaming|first|skipped' | cut -c1-200")[1]
                print(f"ITERATION {index} CLIENT EVENTS (epoch seconds)\n" + events)
                row["browser_first_picture_s"] = first
                row["browser_streaming"] = "Streaming" in err
            if ${toString cycles} > 0:
                out = desktop.execute("${pkgs.python3}/bin/python3 ${./kyber_cycles.py} ${idp}/token ${toString cycles} 20000000 2>&1")[1]
                print(f"ITERATION {index} WEBSOCKET CYCLES\n" + out[-1500:])
                cyc = [json.loads(line) for line in out.splitlines() if line.startswith("{")]
                row["ws_first_video_s"] = [c.get("first_video_s") for c in cyc]
                row["ws_first_audio_s"] = [c.get("first_audio_s") for c in cyc]
            journal = desktop.execute("journalctl -u windbreak-desktop.service --no-pager -o cat | grep -v 'actix_web\\|quinn\\|h2::' | grep -E '%s' | cut -c1-200" % KEY)[1]
            print(f"ITERATION {index} SERVER LOG\n" + journal)
            row["server_config_packets"] = len(re.findall(r"onfig packet", journal))
            print("RESULT " + json.dumps(row), flush=True)
            results.append(row)
            if index < ${toString iterations} - 1:
                desktop.shutdown()
                client.shutdown()
        print("SUMMARY " + json.dumps(results))
        failed = [r for r in results if r.get("browser_first_picture_s", 1) is None]
        print(f"SUMMARY browser: {len(results) - len(failed)} of {len(results)} iterations got a first picture")
      '';
    };
in
{
  # Server side only: WebSocket sessions on one boot, no browser.
  stall-a-ws = mk { name = "stall-a-ws"; iterations = 2; browser = false; cycles = 40; };
  stall-b-ws = mk { name = "stall-b-ws"; iterations = 2; browser = false; cycles = 40; desktopCores = 6; };
  # A cold browser session per boot.
  stall-a = mk { name = "stall-a"; iterations = 10; cycles = 0; };
  stall-b = mk { name = "stall-b"; iterations = 10; cycles = 0; desktopCores = 6; clientCores = 2; };
}
