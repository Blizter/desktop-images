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
      virtualisation.cores = 4;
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
      client.copy_from_host("${./browser_audio_flows.py}", "/tmp/browser_audio_flows.py")
      # A 1 kHz tone into the desktop's sink, so that the page's audio player has something to buffer.
      desktop.succeed("cp ${./audio_tone.py} /tmp/audio_tone.py && chmod 644 /tmp/audio_tone.py")
      desktop.execute("as-desktop-unit bash -c '${pkgs.python3}/bin/python3 /tmp/audio_tone.py | ${pkgs.pulseaudio}/bin/pacat --device=desktop --rate=48000 --format=s16le --channels=2 --latency-msec=50 >/tmp/pacat.log 2>&1 &'")
      client.execute(
          "chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors "
          "--autoplay-policy=no-user-gesture-required --window-size=1920,1080 "
          "--remote-debugging-port=9222 --user-data-dir=/tmp/chrome about:blank >/tmp/chromium.log 2>&1 &"
      )
      client.wait_until_succeeds("python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')\"", timeout=timedelta(seconds=120))
      print("CHROMIUM", client.succeed("python3 -c \"import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:9222/json/version').read().decode())\""))

      address = "${nodes.desktop.networking.primaryIPAddress}"

      # The audio buffer the page's player uses, in every way a page starts or restarts a stream
      # (checks/browser_audio_flows.py), with the screen busy (a window dragged all the time). It runs
      # first, apart from the picture checks below (those can fail on a slow host without it mattering
      # here). The target is 200 ms (work/patches/kyber-web-audio-buffer.patch), not the player's 50.
      desktop.execute("as-desktop-unit bash -c 'while true; do for x in 100 300 500 700; do wmctrl -r Nextcloud -e 0,$x,150,900,600; sleep 0.15; done; done >/dev/null 2>&1 &'")
      flows_out = client.execute(f"python3 /tmp/browser_audio_flows.py 'https://{address}:8443/webclient/#kyber={token}' 2>/tmp/flows.err", timeout=None)[1]
      print("FLOWS stderr\n" + client.execute("grep -a FLOW /tmp/flows.err | cut -c1-400")[1])
      flows = json.loads(flows_out.strip().splitlines()[-1])
      print("AUDIO_FLOWS " + json.dumps(flows))
      for flow in ["handoff", "reconnect_after_drop", "reload_through_portal"]:
          got = flows.get(flow, {})
          check(f"audio buffer in the flow {flow} is 200 ms", got.get("target_ms") == 200, json.dumps(got)[:300])
      # The sidebar's Connect (updateConfig(), as Restart and the settings apply, on the page of a plain
      # reload, where the sidebar exists) rebuilds the config: it must carry 200 ms.
      sidebar = flows.get("sidebar_connect", {})
      check("the config the sidebar's Connect builds has audio_buffer 200", sidebar.get("config_audio_buffer") == [200], json.dumps(sidebar)[:300])
      direct = flows.get("updateStreamingConfig_direct", {})
      check("updateStreamingConfig gives 200 ms for an empty sidebar and a cleared field, and keeps the user's value (also 0)",
            direct == {"empty": [200], "NaN": [200], "user_80": [80], "user_0": [0]}, json.dumps(direct))
      # The tab frozen and resumed may or may not restart the stream: when it does, it must be 200 ms.
      if flows.get("tab_frozen_20s", {}).get("target_ms") is not None:
          check("audio buffer after the tab slept is 200 ms", flows["tab_frozen_20s"]["target_ms"] == 200, json.dumps(flows["tab_frozen_20s"]))
      else:
          print("NOTE the frozen tab did not restart the stream:", flows.get("tab_frozen_20s"))
      check("a plain reload (no handoff) starts no stream", flows.get("plain_reload", {}).get("players_started") == 0, json.dumps(flows.get("plain_reload")))
      desktop.execute("pkill -f 'wmctrl -r Nextcloud'; pkill -f 'while true; do for x in 100'; true")
      desktop.execute("as-desktop wmctrl -r Nextcloud -e 0,640,300,728,450")
      # kycontroller refuses a login for 15 s after a seat was taken over (work/patches/kyctl-seat-takeover.patch):
      # the flows above ended with one, and the next page's login would be refused.
      time.sleep(20)

      t0 = time.monotonic()
      # By its IPv4 address: the test network is dual-stack and Kyber's data plane listens on IPv4 only
      # (the VM's address from the operator is IPv4 too), so a name that resolves to both would send QUIC to IPv6.
      client.execute(f"python3 /tmp/browser_probe.py 'https://{address}:8443/webclient/#kyber={token}' 150 /tmp/web.png >/tmp/probe.json 2>/tmp/probe.err &")
      desktop.wait_until_succeeds("fetch http://127.0.0.1:8444/state | grep -q '\"attached\": true'", timeout=timedelta(seconds=60))
      print(f"TIME browser start to a client attached: {time.monotonic() - t0:.1f} s")
      # The first picture takes a while: Chromium's software H.264 decoder starts slowly.
      try:
          client.wait_until_succeeds("grep -q '\"w\": 1920, \"h\": 1080' /tmp/probe.err", timeout=timedelta(seconds=120))
      except Exception:
          print("PROBE events when no picture came\n" + client.execute("grep -a EVENT /tmp/probe.err | cut -c1-260 | tail -70")[1])
          print("DESKTOP log when no picture came\n" + desktop.execute("journalctl -u windbreak-desktop.service --no-pager -o cat | grep -v actix_web | tail -50 | cut -c1-260")[1])
          print("CLIENT top\n" + client.execute("top -b -n 1 -w 200 | head -14")[1])
          print("DESKTOP top\n" + desktop.execute("top -b -n 1 -w 200 | head -14")[1])
          print("CHROMIUM log\n" + client.execute("tail -20 /tmp/chromium.log")[1])
          raise
      print(f"TIME browser start to the video canvas at 1920x1080: {time.monotonic() - t0:.1f} s")
      time.sleep(5)

      # What the encoder and the capture cost with one real client: first a still desktop, then a window dragged around.
      def cpu_ticks():
          # Summed over every process of that name: while a client streams, kyavserver starts a second
          # process for the encoder, and that one does the work.
          table = {}
          for name in ["kycontroller", "kyavserver", "kynputserver", "pulseaudio", "Xorg"]:
              status, pids = desktop.execute(f"ps -eo pid=,comm=,args= | awk -v n={name} '$2 == n || $3 == n || $3 ~ (\"/\" n \"$\") {{ print $1 }}'")
              if pids.split():
                  table[name] = sum(int(desktop.succeed(f"awk '{{ print $14 + $15 }}' /proc/{pid}/stat").strip()) for pid in pids.split())
          return table

      def cpu_report(label, seconds, activity):
          before, started = cpu_ticks(), time.monotonic()
          activity(seconds)
          after, elapsed = cpu_ticks(), time.monotonic() - started
          for name, ticks in after.items():
              if name in before:
                  print(f"BROWSER CPU {label}, {name}: {(ticks - before[name]) / 100 / elapsed * 100:.0f} % of one CPU over {elapsed:.0f} s")

      cpu_report("still desktop", 10, lambda seconds: time.sleep(seconds))

      def drag(seconds):
          step, end = 0, time.monotonic() + seconds
          while time.monotonic() < end:
              desktop.execute(f"as-desktop wmctrl -r Nextcloud -e 0,{100 + 40 * (step % 12)},{100 + 25 * (step % 12)},900,600")
              step += 1
              time.sleep(0.2)

      cpu_report("a window dragged over the screen", 10, drag)
      # Put the window back and let the screen settle before the picture is compared.
      desktop.execute("as-desktop wmctrl -r Nextcloud -e 0,640,300,728,450")
      time.sleep(3)
      print("BROWSER desktop free -m\n" + desktop.succeed("free -m"))
      print("DESKTOP processes\n" + desktop.succeed("ps -eo pid,pcpu,etimes,cputime,rss,args --sort=-pcpu | head -8 | cut -c1-150"))
      # The X screen at the moment the browser takes its picture.
      desktop.succeed("as-desktop xwd -root -silent -out /run/windbreak-desktop/real.xwd")
      client.succeed("touch /tmp/probe.stop")
      client.wait_until_succeeds("test -s /tmp/probe.json", timeout=timedelta(seconds=180))
      print("PROBE stderr\n" + client.succeed("grep -a -v EVENT /tmp/probe.err | tail -5 | cut -c1-300"))
      have_shot = client.execute("test -s /tmp/web.png")[0] == 0
      # The page's main thread is saturated by the software decoder on this host (its samples can be 40 s apart,
      # "VideoFrames have been skipped"), so a DevTools screenshot may not come, and one that does shows
      # what was painted last. The picture is therefore reported, not asserted.
      print("SCREENSHOT taken by the browser:", have_shot)
      if have_shot:
          client.copy_from_machine("/tmp/web.png", "")
          os.makedirs("/build/screens", exist_ok=True)
          subprocess.run(["cp", f"{out}/web.png", "/build/screens/"], check=False)
      probe = json.loads(client.succeed("cat /tmp/probe.json"))
      events = "\n".join(probe["events"])
      last = probe["samples"][-1]["page"]
      print("BROWSER last sample:", json.dumps(last))
      check("the browser has WebTransport and WebCodecs", last["webtransport"] == "function" and last["videodecoder"] == "function")
      check("the page reaches the connection status Streaming", "Connection status:\nStreaming" in last["text"], last["text"][:300])
      check("the video canvas has the desktop's size", {"w": 1920, "h": 1080} in last["canvases"], str(last["canvases"]))
      check("the client rendered a video frame", "First video frame rendered" in events)
      check("the client uses the WebTransport (QUIC) data plane", "Connect using Webtransport backend" in events and "Session started" in events)
      check("the client's request for the clipboard is refused by the server", "Requested clipboard forwarding but server did not enable it" in events)
      check("no streaming error reached the console", "Streaming start failed" not in events and "ControlError" not in events, events[-600:])

      print("BROWSER events (last 40)\n" + "\n".join(probe["events"][-40:]))
      if have_shot:
        desktop.copy_from_machine("/run/windbreak-desktop/real.xwd", "")
        subprocess.run(["${pkgs.imagemagick}/bin/magick", f"{out}/real.xwd", f"{out}/desktop.png"], check=True)
        os.remove(f"{out}/real.xwd")
        subprocess.run(["cp", f"{out}/desktop.png", "/build/screens/"], check=False)
        # What the browser shows against what X shows: the video part of the page (the page letterboxes the
        # 16:9 picture in the middle of its window), scaled to the screen's size.
        width, height = [int(value) for value in subprocess.run(
            ["${pkgs.imagemagick}/bin/magick", f"{out}/web.png", "-format", "%w %h", "info:"], capture_output=True, text=True).stdout.split()]
        video_width = round(height * 1920 / 1080)
        subprocess.run(
            ["${pkgs.imagemagick}/bin/magick", f"{out}/web.png", "-crop", f"{video_width}x{height}+{(width - video_width) // 2}+0", "+repage",
             "-resize", "1920x1080!", f"{out}/web-scaled.png"], check=True)
        measure = subprocess.run(
            ["${pkgs.imagemagick}/bin/magick", "compare", "-metric", "RMSE", f"{out}/web-scaled.png", f"{out}/desktop.png", "null:"],
            capture_output=True, text=True)
        print("SCREENSHOT RMSE of the browser's picture against the X screen:", measure.stderr.strip())
        rmse = float(measure.stderr.split("(")[1].split(")")[0])
        print(f"SCREENSHOT normalised RMSE {rmse:.3f} (about 0.015 on a still desktop, calibrated by hand)")
      print(f"TIME browser part: {time.monotonic() - t0:.1f} s")

      assert not failures, failures
    '';
  };
in
{
  browser-office = test;
}
