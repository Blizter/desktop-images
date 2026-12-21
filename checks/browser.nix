# The web client in a real browser (P2, as far as it goes in a VM): a headless Chromium on a second
# VM opens https://desktop:8443/webclient/ with the realm's token (the portal's "#kyber=<token>"
# hand-off), and the test looks at what the page shows. This runs Kyber's wasm (the build with
# Binaryen 133's wasm-opt), WebTransport to the data plane and WebCodecs for the video.
#
# Also the soft keyboard (kyber-web-soft-keyboard.patch): the page is opened with
# touch_keyboard=on and the probe drives the hidden textarea with DevTools' IME calls
# (Input.imeSetComposition, Input.insertText), as Gboard would; a GTK text view on the desktop
# (test-only) records what arrives, byte for byte.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedUserNet idp;

  # Test-only: a GTK 3 text view that writes what it is typed to a file (checks/gtk_typed.py).
  gtkTyped = pkgs.stdenv.mkDerivation {
    name = "windbreak-test-gtk-typed";
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.wrapGAppsHook3 pkgs.gobject-introspection pkgs.makeWrapper ];
    buildInputs = [ pkgs.gtk3 ];
    installPhase = ''
      install -Dm644 ${./gtk_typed.py} $out/libexec/gtk_typed.py # not executable: the hook would wrap it
      makeWrapper ${pkgs.python3.withPackages (p: [ p.pygobject3 ])}/bin/python3 $out/bin/gtk-typed \
        --add-flags $out/libexec/gtk_typed.py
    '';
  };

  test = pkgs.testers.nixosTest {
    name = "windbreak-browser";

    nodes.desktop = {
      imports = [ (mkNodeWith { persistentHome = false; seedDisc = seedUserNet; }) ];
      environment.systemPackages = [ gtkTyped ];
    };
    nodes.client = {
      # 10 GiB: the page's software video decoder falls behind and its backlog grows (about 1 GiB a
      # minute while the screen changes a lot); at 3 and 6 GiB the keyboard steps (several minutes of
      # streaming) ran the VM out of memory and the page stalled.
      virtualisation.memorySize = 10240;
      virtualisation.cores = 4;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };

    testScript = { nodes, ... }: ''
      import base64
      import json
      import re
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
      client.execute(f"python3 /tmp/browser_probe.py 'https://{address}:8443/webclient/?touch_keyboard=on#kyber={token}' 1200 /tmp/web.png >/tmp/probe.json 2>/tmp/probe.err &")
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

      # The soft keyboard. The probe runs DevTools steps written to /tmp/probe.cmd (browser_probe.py).
      def probe_steps(steps):
          payload = base64.b64encode(json.dumps(steps).encode()).decode()
          client.succeed(f"rm -f /tmp/probe.cmd.out; echo {payload} | base64 -d >/tmp/probe.cmd.tmp; mv /tmp/probe.cmd.tmp /tmp/probe.cmd")
          try:
              client.wait_until_succeeds("test -s /tmp/probe.cmd.out", timeout=timedelta(seconds=150))
          except Exception:
              print("KEYBOARD probe stuck; its last events\n" + client.execute("grep -a EVENT /tmp/probe.err | tail -25 | cut -c1-300")[1])
              print("CLIENT top\n" + client.execute("top -b -n 1 -w 200 | head -14")[1])
              print("CHROMIUM log\n" + client.execute("tail -20 /tmp/chromium.log")[1])
              raise
          results = json.loads(client.succeed("cat /tmp/probe.cmd.out"))
          print("KEYBOARD steps", json.dumps(steps, ensure_ascii=True)[:200], "->", json.dumps(results, ensure_ascii=True)[:400])
          return results

      def evaluate(expression):
          return probe_steps([{"eval": expression}])[0].get("value")

      def typed():
          return desktop.succeed("cat /tmp/typed").encode() if desktop.execute("test -e /tmp/typed")[0] == 0 else b""

      def settles_at(expected, label, seconds=30):
          deadline = time.monotonic() + seconds
          while time.monotonic() < deadline and typed() != expected:
              time.sleep(0.5)
          time.sleep(1.5)  # and stays there: nothing doubled or late
          check(label, typed() == expected, repr(typed()))

      # The browser path is under test, not the X server's autorepeat: a key-up the busy page delivers
      # late must not turn into repeats.
      desktop.succeed("as-desktop xset r off")
      # 1. A GTK text view on the desktop, focused.
      desktop.execute("as-desktop gtk-typed /tmp/typed >/tmp/gtk-typed.log 2>&1 &")
      try:
          desktop.wait_until_succeeds("as-desktop xdotool search --name '^typed$'", timeout=timedelta(seconds=60))
      except Exception:
          print("GTK typed log\n" + desktop.execute("cat /tmp/gtk-typed.log")[1])
          raise
      desktop.execute("as-desktop wmctrl -r typed -e 0,40,40,800,400")
      desktop.wait_until_succeeds("as-desktop xdotool search --name '^typed$' windowactivate --sync; as-desktop xdotool getactivewindow getwindowname | grep -qx typed", timeout=timedelta(seconds=30))
      # The view itself takes XTEST keys (xdotool's), then is emptied with them.
      desktop.succeed("as-desktop xdotool type --delay 50 zz")
      settles_at(b"zz", "the GTK view on the desktop records keys typed with xdotool", seconds=15)
      desktop.succeed("as-desktop xdotool key --delay 50 BackSpace BackSpace")
      settles_at(b"", "and Backspace empties it", seconds=15)

      def desktop_state(label):
          print(f"KEYBOARD desktop state {label}: active window",
                desktop.execute("as-desktop xdotool getactivewindow getwindowname")[1].strip(),
                "| typed", desktop.execute("ls -l /tmp/typed*; od -c /tmp/typed | head -3")[1].strip(),
                "| app log", desktop.execute("tail -5 /tmp/gtk-typed.log")[1].strip())
      # 2. The keyboard button focuses the hidden textarea.
      probe_steps([{"click": "#kb-button"}])
      check("the keyboard button focuses the soft keyboard's textarea", evaluate("document.activeElement && document.activeElement.id") == "kb-input")
      check("the key bar shows while the keyboard is open", evaluate("getComputedStyle(document.getElementById('kb-bar')).display") == "flex")
      # 3. Composition, then the autocorrect that rewrites it, then text with accents and an emoji.
      probe_steps([{"compose": "t"}, {"compose": "te"}, {"compose": "teh"}, {"insert": "the "}, {"insert": "quick"},
                   {"insert": "\u00e9\u00e8\U0001F600"}, {"insert": "\n"}])
      # 4. What GTK received: Backspaces applied, accents and the emoji as their code points, Enter.
      expected = "the quick\u00e9\u00e8\U0001F600\n".encode()
      settles_at(expected, "the desktop received the composed, corrected text with its accents and emoji (UTF-8 bytes)")
      desktop_state("after the text")
      if typed() != expected:
          print("KEYBOARD page events:", json.dumps(probe_steps([{"events": 40}])[0], ensure_ascii=True)[-3000:])
      print("KEYBOARD kynputserver Unicode log:", desktop.execute("journalctl -u windbreak-desktop.service --no-pager -o cat | grep -a 'Unicode input' | tail -5")[1])
      # 5. Sticky Ctrl from the bar, then "c" from the keyboard: Ctrl+C, nothing typed.
      probe_steps([{"click": "#kb-bar button[data-action='mod:Control']"}])
      check("a tap on the bar keeps the textarea focused", evaluate("document.activeElement && document.activeElement.id") == "kb-input")
      check("the bar's Ctrl latches", evaluate("document.querySelector(\"#kb-bar button[data-action='mod:Control']\").className") == "latched")
      probe_steps([{"insert": "c"}])
      desktop.execute("for i in $(seq 30); do test -e /tmp/typed.ctrlc && break; sleep 1; done")
      check("sticky Ctrl then c reached the desktop as Ctrl+C", desktop.execute("test -e /tmp/typed.ctrlc")[0] == 0)
      check("the bar's Ctrl is released after one key", evaluate("document.querySelector(\"#kb-bar button[data-action='mod:Control']\").className") == "")
      settles_at(expected, "Ctrl+C typed nothing")
      # 6. A hardware key with the textarea focused: one x, not two.
      probe_steps([{"key": "KeyX", "text": "x"}])
      expected += b"x"
      settles_at(expected, "a hardware key with the textarea focused arrives once")
      # 7. A 129-code-point insert is refused whole; typing goes on after it.
      probe_steps([{"insert": "a" * 129}])
      settles_at(expected, "an insert of 129 code points is refused whole", seconds=3)
      probe_steps([{"insert": "ok"}])
      expected += b"ok"
      settles_at(expected, "typing goes on after a refused insert")
      # 9. A held hardware key: its repeats change neither the field nor the desktop (the X server repeats keys itself).
      time.sleep(1.5)  # past the field's idle reset
      before = evaluate("document.getElementById('kb-input').value")
      probe_steps([{"keydown": "KeyY", "text": "y"}] + [{"keydown": "KeyY", "text": "y", "repeat": True}] * 5 + [{"keyup": "KeyY", "text": "y"}])
      time.sleep(2)
      check("a held key's repeats do not change the textarea", evaluate("document.getElementById('kb-input').value") == before)
      tail = typed()[len(expected):]
      check("a held key arrives once (X autorepeat is off here)", tail == b"y", repr(tail))
      expected = typed()
      # 9b. A hardware key pressed while soft-keyboard keys are still queued goes after them.
      line = "abcdefghij" * 10
      probe_steps([{"insert": line}, {"key": "Enter", "text": "\r", "name": "Enter", "keyCode": 13}])
      expected += line.encode() + b"\n"
      settles_at(expected, "100 typed characters, then a hardware Enter: the text, then the newline")
      # From here X autorepeats keys again, as in production: a key held too long would show.
      desktop.succeed("as-desktop xset r on")
      # 10. Ordering of keys and Unicode: "cafe", then the Backspace and é an autocorrect makes.
      for _ in range(10):
          probe_steps([{"insert": "cafe"}, {"eval": "document.execCommand('delete')"}, {"insert": "\u00e9"}, {"insert": "\n"}])
      expected += "caf\u00e9\n".encode() * 10
      settles_at(expected, "keys and Unicode keep their order: caf\u00e9 ten times")
      # 11. One Backspace deletes a whole cluster (an emoji with joiners).
      probe_steps([{"insert": "ab\U0001F468\u200d\U0001F469\u200d\U0001F467"}])
      settles_at(expected + "ab\U0001F468\u200d\U0001F469\u200d\U0001F467".encode(), "a family emoji arrives as its five code points")
      probe_steps([{"eval": "document.execCommand('delete')"}, {"insert": "\n"}])
      expected += b"ab\n"
      settles_at(expected, "one Backspace deletes the family emoji whole")
      # 12. Into an application that lags 300 ms: N + 5 distinct new characters at once, N being the
      #     spare keycodes the server found. Each keycode is bound again only a second after its last
      #     use: the last 5 are dropped, or typed on keycodes freed meanwhile (the server takes about a
      #     second for N), never on one rebound early: no character may come out wrong or out of order.
      #     Then 10 Cyrillic letters more than a second later take keycodes the first ones used.
      def server_log(pattern):
          return desktop.execute(f"journalctl -u windbreak-desktop.service --no-pager -o cat | grep -a '{pattern}' | tail -1")[1].strip()
      found = re.search(r"(\d+) spare keycodes", server_log("spare keycodes"))
      assert found is not None, "the server logged no spare keycodes"
      spare = int(found.group(1))
      print("KEYBOARD spare keycodes:", spare)
      fresh = "".join(chr(0x4E00 + i) for i in range(spare + 5))
      second = "\u043f\u0440\u0441\u0442\u0443\u0444\u0445\u0446\u0447\u0448"
      desktop.succeed("pkill -USR1 -f gtk_typed.py")
      probe_steps([{"insert": fresh[i:i + 100]} for i in range(0, len(fresh), 100)] + [{"sleep": 1.5}, {"insert": second}, {"insert": "\n"}])
      deadline, previous = time.monotonic() + 60, None
      while time.monotonic() < deadline and (typed() != previous or not typed().endswith(b"\n")):
          previous = typed()
          time.sleep(1)
      burst = typed()[len(expected):].decode()
      new = [c for c in burst if 0x4E00 <= ord(c) < 0x4F00]
      dropped12 = len(fresh) - len(new)
      run = server_log("dropped in the last run")
      print(f"KEYBOARD reuse guard: {len(new)} of {len(fresh)} typed; log: {run}")
      check("no character came out wrong or out of order in the lagging application",
            all(ord(b) > ord(a) for a, b in zip(new, new[1:])) and burst == "".join(new) + second + "\n", repr(burst[:8]) + "..." + repr(burst[-14:]))
      check("what was not typed was dropped and counted (no silent loss)",
            dropped12 == 0 or f"Unicode input: {dropped12} characters dropped in the last run" in run, f"{dropped12} missing; {run}")
      before = re.search(r"since start \d+ typed, (\d+) dropped", run)
      dropped_before = int(before.group(1)) if before is not None else 0
      expected = typed()
      # 13. The server's cap, past the client's: ten inserts of 100 non-US characters at once (each
      #     under the client's 128). The bucket refills while the server types (two X round trips a
      #     character), so what it may type is 128 plus 64 a second of the time it took.
      started = time.monotonic()
      probe_steps([{"insert": "\u0436" * 100}] * 10)
      previous, stable = None, 0
      while stable < 4 and time.monotonic() - started < 60:
          now = typed()
          stable = stable + 1 if now == previous else 0
          previous = now
          time.sleep(0.5)
      elapsed = time.monotonic() - started - 2  # less the 2 s the file was seen unchanged
      probe_steps([{"sleep": 1.5}, {"insert": "\n"}])  # a packet after the run: the server logs it
      time.sleep(3)
      burst = typed()[len(expected):].decode()
      count = burst.count("\u0436")
      check("the server caps a flood of 1000 non-US characters (128, then 64 a second)",
            count < 1000 and count <= 128 + 64 * elapsed + 64, f"{count} typed in {elapsed:.1f} s")
      check("and nothing else arrived (X autorepeat on)", burst == "\u0436" * count + "\n", repr(burst[-20:]))
      run = desktop.execute("journalctl -u windbreak-desktop.service --no-pager -o cat | grep -a 'dropped in the last run' | tail -1")[1].strip()
      print("KEYBOARD server cap log:", run)
      # Drops come in runs, each logged once it ends: the total since start, less step 12's.
      total = re.search(r"since start \d+ typed, (\d+) dropped", run)
      check("the server logs the dropped count, and only a count", total is not None and int(total.group(1)) - dropped_before == 1000 - count and "\u0436" not in run, run)
      expected = typed()
      # 8. A tap on the desktop closes the keyboard.
      probe_steps([{"click": "#canvas"}])
      check("a tap on the desktop blurs the textarea", evaluate("(document.activeElement || {}).id") != "kb-input")
      check("the key bar hides with the keyboard", evaluate("getComputedStyle(document.getElementById('kb-bar')).display") == "none")
      desktop.execute("pkill -f gtk_typed.py")
      print("KEYBOARD client memory after the keyboard steps\n" + client.succeed("free -m; ps -eo rss=,args= --sort=-rss | head -3 | cut -c1-120"))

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
      try:
          client.wait_until_succeeds("test -s /tmp/probe.json", timeout=timedelta(seconds=180))
      except Exception:
          print("PROBE no result; its last lines\n" + client.execute("tail -15 /tmp/probe.err | cut -c1-300")[1])
          print("CLIENT top\n" + client.execute("top -b -n 1 -w 200 | head -14")[1])
          raise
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
      check("the refused insert was logged, as a count", "softkbd: refused 1 inserts over the cap" in events)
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
