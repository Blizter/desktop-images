# Spike (adaptive resolution, not a gate): can the desktop's X screen change size under Kyber? The
# nodes are browser-office-probe's; a headless Chromium streams. Kyber 0.29 does not follow a live
# resize (txproto's filter graph scales new frames back to the first size; earlier runs also saw the
# stream stall), so the sequence closes the stream, resizes the dummy screen with cvt + xrandr (as
# uid 1000, on the session's DISPLAY), and opens a new session, through phone, tablet and monitor
# sizes. After each step: the size X reports, the time until the new page's canvas has the new size,
# the pointer mapping (the browser's mouse moved to a desktop pixel, read back with xdotool), a click
# on the Start button, and that the stream keeps flowing. Then CPU and bitrate per size with a window
# dragged, a live Xfce scale change, and one live resize for the record. Nothing is asserted: the
# result is the log (lines RESULT, CPU, XFCE, SCALE, REOPEN) and the screenshots in $out.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv mkNetwork idp;

  test = pkgs.testers.nixosTest {
    name = "windbreak-resize";
    globalTimeout = 5400;

    nodes.desktop = { lib, ... }: {
      imports = [ (mkNodeWith {
        persistentHome = false;
        seedDisc = seedWithEnv "windbreak-resize-seed" "KYBER_LOG_LEVEL=info\n" (mkNetwork {
          address = "10.0.2.15/24";
          gateway = "10.0.2.2";
          dns = "10.0.2.3";
        });
      }) ];
      services.journald.settings.Journal.ForwardToConsole = lib.mkForce "no";
      # Test tools only, as in nodes.nix.
      environment.systemPackages = [ pkgs.xrandr pkgs.libxcvt pkgs.xfconf ];
    };
    nodes.client = {
      virtualisation.memorySize = 3072;
      virtualisation.cores = 4;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };

    testScript = { nodes, ... }: ''
      import json
      import os
      import shlex
      import re
      import subprocess
      import time
      from datetime import timedelta

      out = os.environ["out"]
      address = "${nodes.desktop.networking.primaryIPAddress}"
      client_address = "${nodes.client.networking.primaryIPAddress}"
      magick = "${pkgs.imagemagick}/bin/magick"
      results = []


      def result(label, ok, detail=""):
          results.append({"label": label, "ok": ok, "detail": detail})
          print(f"RESULT {'PASS' if ok else 'FAIL'} {label}" + (f": {detail}" if detail else ""), flush=True)


      def x(command):
          """A command as uid 1000 in the session's environment; returns (status, output)."""
          return desktop.execute(f"as-desktop sh -c {shlex.quote(command)} 2>&1")


      start_all()
      desktop.wait_for_unit("windbreak-desktop.service")
      desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
      desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
      client.wait_for_unit("multi-user.target")
      print("DESKTOP vCPUs:", desktop.succeed("nproc").strip(), "memory:", desktop.succeed("free -m | awk '/Mem/ {print $2}'").strip(), "MiB")
      print("XRANDR at boot\n" + x("xrandr --verbose | head -40")[1])
      output = x("xrandr | awk '/ connected/ {print $1; exit}'")[1].strip()
      print("OUTPUT name:", output)
      net = desktop.succeed(f"ip -o route get {client_address} | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'").strip()
      client_net = client.succeed(f"ip -o route get {address} | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'").strip()
      print("INTERFACES desktop", net, "client", client_net)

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
      desktop.wait_until_succeeds("fetch http://127.0.0.1:8444/state | grep -q '\"attached\": true'", timeout=timedelta(seconds=60))


      def last_sample():
          line = client.execute("grep -a '^{' /tmp/probe.err | tail -n 1")[1].strip()
          return json.loads(line) if line else None


      def canvas_is(w, h, since=0.0):
          sample = last_sample()
          return bool(sample and sample["at"] > since and sample["page"] and {"w": w, "h": h} in sample["page"]["canvases"])


      def wait_canvas(w, h, timeout, since=0.0):
          started = time.monotonic()
          while time.monotonic() - started < timeout:
              if canvas_is(w, h, since):
                  return time.monotonic()
              time.sleep(0.1)
          return None


      if wait_canvas(1920, 1080, 180) is None:
          print("PROBE tail\n" + client.execute("tail -n 30 /tmp/probe.err | cut -c1-300")[1])
          raise Exception("no 1920x1080 canvas: the stream never started")
      print("STREAMING at 1920x1080")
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
          print(f"PROBE no answer to {op} in 60 s; its last lines\n" + client.execute("tail -n 5 /tmp/probe.err | cut -c1-300")[1])
          return None


      shots = [0]


      def screenshots(label):
          shots[0] += 1
          name = f"{shots[0]:02d}-{label}"
          desktop.succeed(f"as-desktop xwd -root -silent -out /tmp/{name}.xwd")
          desktop.copy_from_machine(f"/tmp/{name}.xwd", "")
          subprocess.run([magick, f"{out}/{name}.xwd", f"{out}/{name}-x.png"], check=False)
          os.remove(f"{out}/{name}.xwd")
          answer = probe("shot", path=f"/tmp/{name}-browser.png")
          if answer and answer.get("shot") == "ok":
              client.copy_from_machine(f"/tmp/{name}-browser.png", "")
          print(f"SHOTS {name}: X {name}-x.png, browser {answer and answer.get('shot')}")


      def screen_size():
          match = re.search(r"current (\d+) x (\d+)", x("xrandr --current")[1])
          return (int(match.group(1)), int(match.group(2))) if match else None


      def geometry(selector):
          """x y w h of the first window wmctrl -lG lists whose title matches."""
          for line in x("wmctrl -lG")[1].splitlines():
              fields = line.split(None, 7)
              if len(fields) == 8 and re.search(selector, fields[7]):
                  return [int(v) for v in fields[2:6]]
          return None


      def panel():
          lines = x("for w in $(xdotool search --class xfce4-panel); do xwininfo -id $w | awk '/Absolute upper-left X|Absolute upper-left Y|Width|Height|Map State/ {print $NF}' | tr '\\n' ' '; echo; done")[1]
          viewable = [l.split() for l in lines.splitlines() if "IsViewable" in l]
          return max(viewable, key=lambda f: int(f[2]) * int(f[3]))[:4] if viewable else None


      def desktop_window():
          return x("xwininfo -root -tree | grep -i xfdesktop | head -2")[1].strip()


      def xfce_state(label):
          print(f"XFCE {label}: panel {panel()}, Nextcloud (normal) {geometry('Nextcloud')}, Mousepad (maximized) {geometry('Mousepad')}, xfdesktop {desktop_window()}")


      def journal_mark():
          return desktop.succeed("date '+%Y-%m-%d %H:%M:%S.%N'").strip()[:23]


      def kyber_log(since):
          return desktop.execute(f"journalctl -u windbreak-desktop.service --since '{since}' --no-pager -o short-precise | grep -v actix_web | cut -c1-300")[1]


      def tx_bytes():
          return int(desktop.succeed(f"cat /sys/class/net/{net}/statistics/tx_bytes"))


      def rx_bytes():
          return int(client.succeed(f"cat /sys/class/net/{client_net}/statistics/rx_bytes"))


      def drag_step(step, w, h):
          ww, wh = min(728, w - 100), min(450, h - 200)
          span_x, span_y = max(w - ww - 100, 1), max(h - wh - 150, 1)
          x(f"wmctrl -r Nextcloud -e 0,{50 + (40 * step) % span_x},{60 + (25 * step) % span_y},{ww},{wh}")


      def flowing(w, h, seconds=10):
          """Bytes the desktop sends and the client receives, per second, while a window is dragged."""
          per_second, step = [], 0
          tx0, rx0 = tx_bytes(), rx_bytes()
          for _ in range(seconds):
              end = time.monotonic() + 1
              while time.monotonic() < end:
                  drag_step(step, w, h)
                  step += 1
                  time.sleep(0.15)
              tx1, rx1 = tx_bytes(), rx_bytes()
              per_second.append((tx1 - tx0, rx1 - rx0))
              tx0, rx0 = tx1, rx1
          return per_second


      # Windows for Xfce's behaviour: Nextcloud's (autostarted) as a normal window, Mousepad maximized.
      desktop.wait_until_succeeds("as-desktop wmctrl -l | grep -q Nextcloud", timeout=timedelta(seconds=120))
      desktop.execute("as-desktop-unit sh -c 'mousepad >/dev/null 2>&1 &'")
      desktop.wait_until_succeeds("as-desktop wmctrl -l | grep -q Mousepad", timeout=timedelta(seconds=60))
      x("wmctrl -r Mousepad -b add,maximized_vert,maximized_horz")
      time.sleep(2)
      xfce_state("at boot 1920x1080")
      screenshots("boot-1920x1080")

      current = ["1920x1080_60.00"]


      def resize(w, h):
          """cvt + xrandr as the feature doc says; returns (seconds xrandr took, xrandr's error or "")."""
          line = x(f"cvt {w} {h} 60 | sed -n 's/^Modeline //p'")[1].strip()
          name, params = line.split(None, 1)
          name = name.strip('"')
          print(f"RESIZE {current[0]} -> {name}: {params}")
          # Either may fail harmlessly: the mode exists already (the boot mode), or is already on the output.
          print("  newmode:", x(f"xrandr --newmode {name} {params}"))
          print("  addmode:", x(f"xrandr --addmode {output} {name}"))
          started = time.monotonic()
          status, error = x(f"xrandr --output {output} --mode {name}")
          took = time.monotonic() - started
          if status != 0:
              return took, error.strip() or f"exit {status}"
          if current[0] != name:
              print("  delmode/rmmode old:", x(f"xrandr --delmode {output} {current[0]} && xrandr --rmmode {current[0]}"))
          current[0] = name
          return took, ""


      def kyber_processes():
          return desktop.execute("ps -eo pid,etimes,pcpu,comm | grep -i '[k]y'")[1].strip()


      def close_stream():
          """Closes the web client's page; waits until the agent says no client is attached."""
          started = time.monotonic()
          probe("open", url="about:blank")
          try:
              desktop.wait_until_succeeds("fetch http://127.0.0.1:8444/state | grep -q '\"attached\": false'", timeout=timedelta(seconds=30))
          except Exception:
              print("CLOSE the agent still says attached after 30 s")
          print(f"CLOSE stream closed in {time.monotonic() - started:.1f} s")


      def reopen(w, h, t0, attempts=3):
          """Opens the web client again (up to `attempts` times, 30 s each); returns seconds from t0
          to a canvas of w x h, or None."""
          for attempt in range(1, attempts + 1):
              print(f"REOPEN {w}x{h} attempt {attempt}; Kyber processes before\n{kyber_processes()}")
              answer = probe("open", url=url)
              # Only samples of the new page count: the old one may still show a canvas of the same size.
              seen = wait_canvas(w, h, 30, since=answer["at"] + 1.5 if answer else 0.0)
              if seen is not None:
                  print(f"REOPEN {w}x{h}: canvas after attempt {attempt}, {seen - t0:.2f} s after t0")
                  return seen - t0
              print(f"REOPEN {w}x{h} attempt {attempt} failed; last sample {json.dumps(last_sample())[:300]}")
          return None


      def check_pointer(w, h, label):
          ok_all = True
          for px, py in [(w // 2, h // 2), (w - 40, h - 40), (40, 40)]:
              answer = probe("move", x=px, y=py, w=w, h=h)
              time.sleep(0.6)
              where = x("xdotool getmouselocation")[1]
              match = re.search(r"x:(\d+) y:(\d+)", where)
              got = (int(match.group(1)), int(match.group(2))) if match else None
              ok = bool(got) and abs(got[0] - px) <= 4 and abs(got[1] - py) <= 4
              ok_all = ok_all and ok
              print(f"POINTER {label}: browser at desktop ({px},{py}) css {answer and answer.get('css')} -> X {got}")
          result(f"{label}: pointer maps to the right desktop pixel", ok_all)
          # A click on a known target: the Start (Whisker) menu button, the panel's first plugin.
          geometry_ = panel()
          if geometry_:
              px_, py_, pw, ph = [int(v) for v in geometry_]
              before = x("xdotool search --onlyvisible --name . | sort")[1].split()
              probe("move", x=px_ + ph // 2, y=py_ + ph // 2, w=w, h=h, click=True)
              time.sleep(1.5)
              after = x("xdotool search --onlyvisible --name . | sort")[1].split()
              new = [wid for wid in after if wid not in before]
              names = [x(f"xdotool getwindowname {wid}; xwininfo -id {wid} | awk '/Width|Height|upper-left/ {{print $NF}}' | tr '\\n' ' '")[1].strip() for wid in new]
              print(f"CLICK {label}: Start button at ({px_ + ph // 2},{py_ + ph // 2}); new windows {names}")
              screenshots(f"menu-{w}x{h}")
              result(f"{label}: a click on the Start button opens a window", bool(new), str(names))
              x("xdotool key Escape")
              time.sleep(0.5)


      check_pointer(1920, 1080, "boot 1920x1080")
      # Control: open the web client again with no resize. Does a reconnect alone work?
      mark = journal_mark()
      latency = reopen(1920, 1080, time.monotonic())
      result("control (no resize): reopening the web client gives a picture", latency is not None, f"{latency:.2f} s" if latency is not None else "no")
      print("KYBER log, control reopen\n" + kyber_log(mark)[-5000:])
      sequence = [(1080, 1920), (1920, 1080), (1280, 800), (800, 1280), (2560, 1440), (1920, 1080)]
      since_all = journal_mark()
      for w, h in sequence:
          label = f"{w}x{h}"
          # A normal window near the right edge before the screen changes: does xfwm4 pull it back?
          size = screen_size()
          if size:
              x(f"wmctrl -r Nextcloud -e 0,{max(size[0] - 400, 0)},{max(size[1] // 2, 0)},728,450")
              time.sleep(0.5)
          xfce_state(f"before {label}")
          mark = journal_mark()
          # Between sessions: the stream is closed while the screen changes (a live resize wedges
          # Kyber, runs 3 to 5), then the web client opens a new session at the new size.
          close_stream()
          t0 = time.monotonic()
          took, error = resize(w, h)
          if error:
              result(f"{label}: xrandr sets the size", False, error)
              print("XRANDR after the failure\n" + x("xrandr")[1])
              reopen(*screen_size(), time.monotonic())
              continue
          got = screen_size()
          result(f"{label}: xrandr sets the size", got == (w, h), f"xrandr reports {got}, the switch took {took:.2f} s")
          time.sleep(2)
          xfce_state(f"after {label}, no stream")
          latency = reopen(w, h, t0)
          result(f"{label}: a new session streams at the new size", latency is not None,
                 f"{latency:.2f} s from the xrandr call to the new page's canvas" if latency is not None else f"none: {last_sample()}")
          if latency is None:
              print("UDP sockets\n" + desktop.execute("ss -uanp | grep -E '8443|ky' | cut -c1-200")[1])
              print(f"KYBER log for {label}\n" + kyber_log(mark)[-5000:])
              continue
          xfce_state(f"after {label}")
          check_pointer(w, h, label)
          per_second = flowing(w, h)
          print(f"FLOW {label} (tx bytes desktop, rx bytes client, per second): {per_second}")
          result(f"{label}: the stream keeps flowing for 10 s", all(tx > 2000 and rx > 2000 for tx, rx in per_second), f"min {min(t for t, _ in per_second)} B/s")
          screenshots(label)
          print(f"KYBER log for {label} (errors, warnings, sizes)\n" + "\n".join(l for l in kyber_log(mark).splitlines() if re.search(r"(?i)error|warn|config|display update|\d{3,4}x\d{3,4}", l))[-4000:])
          x("wmctrl -r Nextcloud -e 0,100,100,728,450")

      # CPU and bitrate per size, a window dragged for 30 s.
      def cpu_ticks():
          table = {}
          for name in ["kycontroller", "kyavserver", "kynputserver", "Xorg"]:
              pids = desktop.execute(f"ps -eo pid=,comm=,args= | awk -v n={name} '$2 == n || $3 == n || $3 ~ (\"/\" n \"$\") {{ print $1 }}'")[1].split()
              if pids:
                  table[name] = sum(int(desktop.execute(f"awk '{{ print $14 + $15 }}' /proc/{pid}/stat")[1].strip() or 0) for pid in pids)
          return table

      for w, h in [(1080, 1920), (1280, 800), (1920, 1080), (2560, 1440)]:
          close_stream()
          took, error = resize(w, h)
          if error or reopen(w, h, time.monotonic()) is None:
              print(f"CPU {w}x{h}: skipped ({error or 'no canvas of that size after reopening'})")
              continue
          time.sleep(3)
          skipped_before = client.execute("grep -ac 'skipped' /tmp/probe.err")[1].strip()
          before, tx0, started = cpu_ticks(), tx_bytes(), time.monotonic()
          per_second = flowing(w, h, 30)
          after, tx1, elapsed = cpu_ticks(), tx_bytes(), time.monotonic() - started
          skipped_after = client.execute("grep -ac 'skipped' /tmp/probe.err")[1].strip()
          cpu = {name: round((after[name] - before[name]) / elapsed, 1) for name in after if name in before}
          print(f"CPU {w}x{h} ({w * h / 1e6:.2f} MP), % of one CPU over {elapsed:.0f} s: {cpu}; "
                f"stream {(tx1 - tx0) * 8 / elapsed / 1000:.0f} kbit/s; seconds under 2 kB: {sum(1 for t, _ in per_second if t < 2000)}; "
                f"console lines with 'skipped' {skipped_before} -> {skipped_after}")

      # Live scale change at phone portrait.
      close_stream()
      took, error = resize(1080, 1920)
      reopen(1080, 1920, time.monotonic())
      for app, command, title in [("Thunar", "thunar", "Thunar|user"), ("Firefox", "firefox", "Firefox|Mozilla")]:
          desktop.execute(f"as-desktop-unit sh -c '{command} >/dev/null 2>&1 &'")
          try:
              desktop.wait_until_succeeds(f"as-desktop wmctrl -l | grep -Eq '{title}'", timeout=timedelta(seconds=90))
          except Exception:
              print(f"SCALE {app} did not open a window in 90 s")
      time.sleep(10)
      print("SCALE windows before\n" + x("wmctrl -lG")[1])
      print(f"SCALE panel before: {panel()}")
      screenshots("scale1-1080x1920")
      status, answer = x("xfconf-query -c xsettings -p /Gdk/WindowScalingFactor -n -t int -s 2")
      print(f"SCALE xfconf-query as the user (locked channel): exit {status}: {answer.strip()}")
      # The system layer locks xsettings and xfce4-panel. For the spike only: restart xfconfd on a copy
      # of the system layer without the locks, so the live change itself can be watched.
      environ = desktop.succeed("tr '\\0' '\\n' </proc/$(pgrep -u lab-admin -f xfce4-session | head -1)/environ | grep ^XDG_CONFIG_DIRS=").strip().split("=", 1)[1]
      first = environ.split(":")[0]
      xfconfd = desktop.succeed("readlink -f /proc/$(pgrep -u lab-admin -f xfconfd | head -1)/exe").strip()
      desktop.succeed(f"rm -rf /run/resize-spike && mkdir -p /run/resize-spike && cp -rL {first} /run/resize-spike/xdg && chmod -R u+w /run/resize-spike "
                      "&& sed -i 's/ unlocked=\"root\"//' /run/resize-spike/xdg/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml /run/resize-spike/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml "
                      "&& chmod -R a+rX /run/resize-spike")
      unlocked_dirs = ":".join(["/run/resize-spike/xdg"] + environ.split(":")[1:])
      desktop.execute(f"pkill -u lab-admin -f xfconfd; as-desktop sh -c 'XDG_CONFIG_DIRS={unlocked_dirs} setsid {xfconfd} >/tmp/xfconfd.log 2>&1 &'")
      time.sleep(2)
      for prop, kind, value in [("/Gdk/WindowScalingFactor", "int", 2), ("/Xft/DPI", "int", 192)]:
          print(f"SCALE set xsettings {prop}={value}: {x(f'xfconf-query -c xsettings -p {prop} -n -t {kind} -s {value}')}")
      print(f"SCALE set panel size 48: {x('xfconf-query -c xfce4-panel -p /panels/panel-1/size -s 48')}")
      time.sleep(8)
      print("SCALE windows after\n" + x("wmctrl -lG")[1])
      print(f"SCALE panel after: {panel()}")
      xfce_state("after scale 2 at 1080x1920")
      screenshots("scale2-1080x1920")
      # A Thunar started after the change, to compare with the one that was open.
      desktop.execute("as-desktop-unit sh -c 'thunar /tmp >/dev/null 2>&1 &'")
      time.sleep(8)
      print("SCALE windows with a new Thunar\n" + x("wmctrl -lG")[1])
      screenshots("scale2-new-thunar")
      result("1080x1920 at scale 2: the canvas still has the screen's size", canvas_is(1080, 1920))

      # Once more, live (the stream open while X changes size), with what holds the data-plane port.
      took, error = resize(1920, 1080)
      reopen(1920, 1080, time.monotonic())
      print("UDP sockets before the live resize\n" + desktop.execute("ss -uanp | grep -E '8443|ky' | cut -c1-200")[1])
      mark = journal_mark()
      t0 = time.monotonic()
      took, error = resize(1280, 800)
      seen = wait_canvas(1280, 800, 10)
      result("live 1920x1080 -> 1280x800: the canvas follows within 2 s", seen is not None and seen - t0 <= 2, "no" if seen is None else f"{seen - t0:.2f} s")
      live_flow = flowing(1280, 800, 30)
      print(f"FLOW live 1280x800, 30 s (tx bytes desktop, rx bytes client, per second): {live_flow}")
      result("live 1280x800: the stream keeps flowing for 30 s", all(tx > 2000 for tx, _ in live_flow), f"tx per second {[t for t, _ in live_flow]}")
      screenshots("live-1280x800")
      print(f"KYBER capture errors (BadMatch) after the live resize: {kyber_log(mark).count('Cannot get the image data')}")
      print("KYBER log, live resize\n" + "\n".join(l for l in kyber_log(mark).splitlines() if "Cannot get the image data" not in l and "Dropping filtered" not in l)[-5000:])
      print(f"KYBER filtered frames dropped after the live resize: {kyber_log(mark).count('Dropping filtered')}")
      close_stream()
      print("UDP sockets after closing the stream\n" + desktop.execute("ss -uanp | grep -E '8443|ky' | cut -c1-200")[1])
      print("Kyber processes after closing\n" + kyber_processes())
      latency = reopen(1280, 800, time.monotonic(), attempts=2)
      result("after a live resize, a new session streams", latency is not None, "no" if latency is None else f"{latency:.2f} s")
      if latency is None:
          time.sleep(120)
          latency = reopen(1280, 800, time.monotonic(), attempts=1)
          result("after a live resize, a new session streams 2 min later", latency is not None, "no" if latency is None else f"{latency:.2f} s")
          print("UDP sockets 2 min later\n" + desktop.execute("ss -uanp | grep -E '8443|ky' | cut -c1-200")[1])
          print("KYBER log, reopen after the live resize\n" + kyber_log(mark)[-3000:])

      print("KYBER log over every resize (lines naming a size, a change, an error or a warning)\n" +
            "\n".join(l for l in kyber_log(since_all).splitlines() if re.search(r"(?i)config|resiz|change|error|warn|fail|display|\d{3,4}x\d{3,4}", l)))
      probe("stop")
      client.wait_until_succeeds("test -s /tmp/probe.json", timeout=timedelta(seconds=60))
      events = json.loads(client.succeed("cat /tmp/probe.json"))["events"]
      print("BROWSER events naming a size, a resize, a frame or an error\n" +
            "\n".join(e for e in events if re.search(r"(?i)resiz|canvas|frame|skipp|error|fail|decoder", e))[-6000:])
      desktop.succeed("journalctl -u windbreak-desktop.service --no-pager -o short-precise >/tmp/desktop.journal")
      desktop.copy_from_machine("/tmp/desktop.journal", "")
      client.succeed("cp /tmp/probe.err /tmp/probe.log")
      client.copy_from_machine("/tmp/probe.log", "")
      with open(f"{out}/results.json", "w") as handle:
          json.dump(results, handle, indent=1)
      print("SUMMARY\n" + "\n".join(f"{'PASS' if r['ok'] else 'FAIL'} {r['label']}: {r['detail']}" for r in results))
    '';
  };
in
{
  resize-office = test;
}
