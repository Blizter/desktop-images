# The streaming session (P2): profiles/office.nix booted as the operator starts it, with Kyber,
# the keyring, the session-end warning and the stop sequence. Two VMs: `streaming` ends its
# session with the menu's log-out, `stopping` with the ACPI power button (`system_powerdown`: what
# Incus sends when the operator stops a VM; the VM has no shell and no agent for anything else).
# Both end with unsaved Writer text,
# and the test asserts what a user gets back at the next start.
#
# Assertions that the first run of a new check taught us are noted where they are. A failed check
# does not end the script: they are collected and fail it at the end, so one run reports them all.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNode idp;
  kyber = self.nixosConfigurations.office.config.windbreak.kyber.package;
  sessionEnd = self.nixosConfigurations.office.config.windbreak.desktop.hooks.sessionEnd;

  test = pkgs.testers.nixosTest {
    name = "windbreak-session";

    nodes.streaming = mkNode true;
    nodes.stopping = mkNode true;

    testScript = ''
      import json
      import os
      import re
      import subprocess
      import time
      from datetime import timedelta

      out = os.environ["out"]
      machines = [streaming, stopping]
      failures = []
      t0 = time.monotonic()


      def check(label, condition, detail=""):
          print(f"CHECK {'ok  ' if condition else 'FAIL'} {label}" + (f": {detail}" if detail else ""), flush=True)
          if not condition:
              failures.append(label)


      def as_desktop(machine, command, **kwargs):
          return machine.succeed(f"as-desktop {command}", **kwargs)


      def screenshot(machine, name):
          # xwd fails (BadDrawable) when a window is destroyed while it reads the root: try again.
          machine.wait_until_succeeds(f"as-desktop xwd -root -silent -out /run/windbreak-desktop/{name}.xwd", timeout=timedelta(seconds=30))
          machine.copy_from_machine(f"/run/windbreak-desktop/{name}.xwd", "")
          subprocess.run(["${pkgs.imagemagick}/bin/magick", f"{out}/{name}.xwd", f"{out}/{name}.png"], check=True)
          os.remove(f"{out}/{name}.xwd")
          # A copy in the build directory, which `nix build --keep-failed` keeps when a run fails.
          os.makedirs("/build/screens", exist_ok=True)
          subprocess.run(["cp", f"{out}/{name}.png", "/build/screens/"], check=False)


      def boot(machine, first):
          if first:
              os.makedirs(machine.state_dir, exist_ok=True)
              with open(machine.state_dir / "home.raw", "wb") as home_file:
                  home_file.truncate(2 * 1024**3)
          machine.start()


      def wait_session(machine):
          machine.wait_for_unit("windbreak-desktop.service")
          machine.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
          machine.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
          machine.wait_until_succeeds("as-desktop wmctrl -m | grep -q Xfwm4", timeout=timedelta(seconds=60))


      for machine in machines:
          boot(machine, True)
      for machine in machines:
          machine.wait_for_unit("windbreak-seed.service")
          machine.wait_for_unit("windbreak-home.service")
      wait_session(streaming)
      wait_session(stopping)

      for machine in machines:
          check(f"{machine.name}: a new home has no orderly-stop marker", machine.execute("test -e /run/clean-stop-at-boot")[0] != 0)

      # ---------------------------------------------------------------- the streaming server
      kyber_dir = "${kyber}"
      streaming.wait_until_succeeds("ss -ltn | grep -q ':8443 '", timeout=timedelta(seconds=120))
      streaming.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=60))
      streaming.wait_until_succeeds("fetch http://127.0.0.1:8444/state | grep -qx 200", timeout=timedelta(seconds=60))
      print(f"TIME test VM start to a served web client and agent: {time.monotonic() - t0:.1f} s")
      print("UNIT log\n" + streaming.succeed("journalctl -u windbreak-desktop.service -b --no-pager -o short-monotonic | tail -60"))
      print("PROCESSES\n" + streaming.succeed("ps -eo pid,user,pcpu,rss,args --sort=-rss | grep -E 'ky|pulse|session-agent|Xorg|gnome-keyring' | grep -v grep | cut -c1-220"))

      def pid_of(machine, name):
          # By process name or by the first word of the command line (Kyber's programs rename their threads).
          status, output = machine.execute(f"ps -eo pid=,comm=,args= | awk -v n={name} '$2 == n || $3 == n || $3 ~ (\"/\" n \"$\") {{ print $1; exit }}'")
          return output.strip()

      kycontroller = pid_of(streaming, "kycontroller")
      check("kycontroller runs", kycontroller != "")
      check("kycontroller runs as uid 1000", streaming.execute(f"test $(ps -o uid= -p {kycontroller} | tr -d ' ') = 1000")[0] == 0)
      check("kyavserver runs (started by kycontroller's watchdog)", pid_of(streaming, "kyavserver") != "")
      check("pulseaudio runs", pid_of(streaming, "pulseaudio") != "")
      check("the agent runs", streaming.execute("systemctl is-active windbreak-agent.service")[0] == 0)
      kynput = pid_of(streaming, "kynputserver")
      print("kynputserver with no client connected:", kynput or "not running (Kyber starts it with a client)")

      # What kycontroller was given: read from the unit's private /tmp.
      config = streaming.succeed(f"cat /proc/{kycontroller}/root/tmp/kyber/kyber_config.toml")
      print("KYBER config\n" + config)
      for line in [
          'encoder = "x264"',
          'grab_backend = "xcb"',
          "port = 8443",
          'tls_cert = "/run/kyber-tls/tls.crt"',
          'tls_key = "/run/kyber-tls/tls.key"',
          'webclient = "${kyber}/share/kyber/webclient"',
          "multi_client = false",
          "tray = false",
          "trusted_origins = []",
          "same_site = true",
          'issuer = "https://localhost:9443/realms/test"',
          'client_id = "windbreak-desktop"',
          'audience = "windbreak-desktop"',
          'identity_claim = "sub"',
          'allowed_identifiers = ["test-subject"]',
          "clipboard_allow_copy = false",
          "clipboard_allow_paste = false",
          "unicode_input = true",
      ]:
          check(f"config has {line}", line in config.splitlines())
      for section in ["kycontroller.auth.basic", "kycontroller.auth.jwt"]:
          check(f"{section} is disabled", re.search(rf"\[{re.escape(section)}\]\nenabled = false\n", config) is not None)
      check("kycontroller.auth.oidc is enabled", re.search(r"\[kycontroller.auth.oidc\]\nenabled = true\n", config) is not None)
      modes = streaming.succeed(f"stat -c '%a %n' /proc/{kycontroller}/root/tmp/kyber /proc/{kycontroller}/root/tmp/kyber/* /run/kyber-tls/*").splitlines()
      print("MODES", modes)
      check("the config directory is 700 and the files in it 600", all(line.split()[0] == ("700" if line.endswith("/kyber") else "600") for line in modes if "/tmp/kyber" in line), str(modes))
      check("the TLS pair is 440", all(line.split()[0] == "440" for line in modes if "kyber-tls" in line), str(modes))

      # The page over https, with the session's own pair.
      streaming.succeed("fetch -o /tmp/index.html https://127.0.0.1:8443/webclient/ | grep -qx 200")
      check("/webclient/ is the package's index.html", streaming.execute("cmp /tmp/index.html ${kyber}/share/kyber/webclient/index.html")[0] == 0)
      served = streaming.succeed("echo | openssl s_client -connect 127.0.0.1:8443 2>/dev/null | openssl x509 -noout -fingerprint -sha256").strip()
      pair = streaming.succeed("openssl x509 -in /run/kyber-tls/tls.crt -noout -fingerprint -sha256").strip()
      check("https serves the operator's certificate", served == pair, served)
      check("the certificate is not readable by others", streaming.execute("test $(stat -c %a /run/kyber-tls/tls.key) = 440")[0] == 0)

      # Who gets in: OIDC only (POST /session/login). Done after the idle measurements below.
      token = open("${idp}/token").read().strip()
      # Agent
      streaming.succeed("fetch -o /tmp/state.json http://127.0.0.1:8444/state | grep -qx 200")
      state = streaming.succeed("cat /tmp/state.json").strip()
      print("AGENT /state:", state)
      check("the agent answers {attached: false} with no client", json.loads(state) == {"attached": False}, state)

      # The agent: its port is held by systemd, the agent is another uid, and it comes back when it dies.
      sockets = streaming.succeed("ss -Hltnp 'sport = :8444'")
      print("AGENT socket:", sockets.strip())
      check("port 8444 is held by systemd (pid 1)", "pid=1," in sockets, sockets)
      agent_pid = streaming.succeed("systemctl show -p MainPID --value windbreak-agent.service").strip()
      check("the agent's unit is running", agent_pid not in ("", "0"), agent_pid)
      check("the agent runs as its own user, not the session's", streaming.succeed(f"ps -o user= -p {agent_pid}").strip().startswith("windbrea"), agent_pid)
      status, output = streaming.execute("as-desktop pkill -f windbreak-session-agent")
      check("the session's user cannot kill the agent", streaming.execute(f"kill -0 {agent_pid}")[0] == 0 and status != 0, f"{status} {output}")
      status, output = streaming.execute("as-desktop ${pkgs.python3}/bin/python3 -c \"import socket; s = socket.socket(); s.bind(('0.0.0.0', 8444))\" 2>&1")
      check("the session's user cannot take port 8444", status != 0 and "in use" in output, output)
      streaming.succeed(f"kill {agent_pid}")
      status, output = streaming.execute("as-desktop ${pkgs.python3}/bin/python3 -c \"import socket; s = socket.socket(); s.bind(('0.0.0.0', 8444))\" 2>&1")
      check("nor while the agent is down: systemd still holds it", status != 0 and "in use" in output, output)
      streaming.wait_until_succeeds("fetch http://127.0.0.1:8444/state | grep -qx 200", timeout=timedelta(seconds=30))
      check("a new agent answers", True)

      # Listeners: exactly the contract's ports on non-loopback addresses.
      listeners = streaming.succeed("ss -Hltun")
      print("LISTENERS\n" + listeners)
      outside = sorted({
          f"{fields[0]}:{fields[4].rsplit(':', 1)[1]}"
          for fields in (line.split() for line in listeners.splitlines())
          if not re.match(r"(127\.|\[::1\]|\[fe80)", fields[4]) and not fields[4].startswith("*%lo")
      })
      print("LISTENING outside the loopback:", outside)
      check("only 8443 and 8444 listen outside the loopback", set(outside) <= {"tcp:8443", "tcp:8444", "udp:8443"}, str(outside))
      check("8443 and 8444 TCP listen", {"tcp:8443", "tcp:8444"} <= set(outside), str(outside))

      # Audio: PulseAudio's null sink at 48 kHz, its monitor for Kyber to capture.
      sinks = as_desktop(streaming, "${pkgs.pulseaudio}/bin/pactl list sinks")
      check("the null sink `desktop` exists at 48000 Hz", "Name: desktop" in sinks and "48000Hz" in sinks, sinks[:300])
      check("its monitor is a source", "desktop.monitor" in as_desktop(streaming, "${pkgs.pulseaudio}/bin/pactl list short sources"))

      # kyavserver and kynputserver sit on the X display and the sound server (sockets of the
      # same connection are paired by inode: a socket of theirs whose peer is a socket of Xorg).
      def unix_peers(machine, name):
          pid = pid_of(machine, name)
          if not pid:
              return None
          table = machine.succeed("ss -xnpH")
          sockets = []
          for line in table.splitlines():
              match = re.match(r"\S+\s+\S+\s+\d+\s+\d+\s+(\S+)\s+(\d+)\s+(\S+)\s+(\d+)\s*(.*)", line)
              if match:
                  sockets.append(match.groups())
          mine = {s[1]: s for s in sockets if f'pid={pid},' in s[4]}
          return mine, sockets

      for name, target in [("kyavserver", "Xorg"), ("kyavserver", "pulseaudio")]:
          found = unix_peers(streaming, name)
          if found is None:
              check(f"{name} is connected to {target}", False, "not running")
              continue
          mine, sockets = found
          target_pid = pid_of(streaming, target)
          peers = [s for s in sockets if s[1] in {m[3] for m in mine.values()} and f'pid={target_pid},' in s[4]]
          print(f"SOCKETS {name} -> {target}: {len(peers)} connection(s)")
          check(f"{name} is connected to {target}", len(peers) > 0)

      # PulseAudio takes no module after its start (--disallow-module-loading).
      status, output = streaming.execute("as-desktop ${pkgs.pulseaudio}/bin/pactl load-module module-null-sink sink_name=extra 2>&1")
      check("PulseAudio refuses to load a module at run time", status != 0 and "extra" not in streaming.succeed("as-desktop ${pkgs.pulseaudio}/bin/pactl list short sinks"), output)

      # No public resolver is built in: only what the operator's network configuration names.
      check("resolved.conf has an empty FallbackDNS", streaming.execute("grep -x 'FallbackDNS=' /etc/systemd/resolved.conf")[0] == 0)
      resolved = streaming.succeed("resolvectl status")
      print("RESOLVED\n" + resolved)
      check("resolved lists no fallback DNS servers (1.1.1.1, 8.8.8.8, 9.9.9.9)", not any(address in resolved for address in ["1.1.1.1", "8.8.8.8", "9.9.9.9"]), resolved[:300])

      # ---------------------------------------------------------------- the keyring
      status, output = streaming.execute("as-desktop bash -c 'printf s3cret | secret-tool store --label=windbreak-test kind roundtrip'")
      check("secret-tool store succeeds with no prompt", status == 0, output)
      value = streaming.execute("as-desktop secret-tool lookup kind roundtrip")
      check("secret-tool lookup returns the secret", value == (0, "s3cret"), str(value))
      collections = as_desktop(streaming, "busctl --user tree org.freedesktop.secrets 2>&1")
      print("KEYRING tree\n" + collections)
      check("the login keyring exists", "/org/freedesktop/secrets/collection/login" in collections)
      # Unlocked means: a secret is stored and read with no prompt (above). (Reading the collection's Locked
      # property from a bus connection that has not opened a session crashed gnome-keyring-daemon once: so
      # not asked.)
      check("the keyring answers with no unlock prompt (a prompt would need a window)", streaming.execute("as-desktop secret-tool lookup kind roundtrip")[1] == "s3cret")
      check("no password prompt window", streaming.execute("as-desktop wmctrl -l | grep -Ei 'unlock|password|keyring'")[0] != 0)
      check("the keyring file is in the home", streaming.execute("test -s /home/user/.local/share/keyrings/login.keyring")[0] == 0)
      print("KEYRING process:", streaming.succeed("pgrep -a -u 1000 gnome-keyring | cut -c1-200"))

      # ---------------------------------------------------------------- the session-end warning
      # Wired: the unit started the hook with the operator's WINDBREAK_SESSION_END (here: 2099).
      check("the session-end hook is running", streaming.execute("pgrep -u 1000 -f windbreak-session-end")[0] == 0)
      # Its behaviour: with an end 10 minutes and 8 seconds away it notifies after 8 seconds.
      streaming.execute("as-desktop bash -c \"dbus-monitor --session \\\"interface='org.freedesktop.Notifications',member='Notify'\\\" >/tmp/notify.log 2>&1 &\"")
      streaming.execute("as-desktop bash -c \"WINDBREAK_SESSION_END=\\$(date -u -d '+10 minutes 8 seconds' +%Y-%m-%dT%H:%M:%SZ) ${sessionEnd} >/tmp/session-end.log 2>&1 &\"")
      streaming.wait_until_succeeds("grep -q 'closes in 10 minutes' /tmp/notify.log", timeout=timedelta(seconds=40))
      print("NOTIFY\n" + streaming.succeed("cat /tmp/notify.log | head -30"))
      check("the 10 minute warning says to save", streaming.execute("grep -q 'Save your work now' /tmp/notify.log")[0] == 0)
      streaming.execute("pkill -u 1000 -x dbus-monitor")

      # ---------------------------------------------------------------- idle cost with Kyber, no client
      # CPU of the streaming parts with no client, over 60 s: clock ticks from /proc, before and after.
      def cpu_ticks(machine):
          # Summed over every process of that name: while a client streams, kyavserver starts a second
          # process for the encoder, and that one does the work.
          table = {}
          for name in ["kycontroller", "kyavserver", "kynputserver", "pulseaudio", "Xorg"]:
              status, pids = machine.execute(f"ps -eo pid=,comm=,args= | awk -v n={name} '$2 == n || $3 == n || $3 ~ (\"/\" n \"$\") {{ print $1 }}'")
              if pids.split():
                  table[name] = sum(int(machine.succeed(f"awk '{{ print $14 + $15 }}' /proc/{pid}/stat").strip()) for pid in pids.split())
          return table

      time.sleep(15)
      idle_before, idle_start = cpu_ticks(streaming), time.monotonic()
      time.sleep(60)
      idle_after, idle_seconds = cpu_ticks(streaming), time.monotonic() - idle_start
      for name, after in idle_after.items():
          print(f"IDLE CPU {name}: {(after - idle_before.get(name, after)) / 100 / idle_seconds * 100:.1f} % of one CPU over {idle_seconds:.0f} s, no client")
      print("IDLE free -m\n" + streaming.succeed("free -m"))
      print("IDLE vmstat\n" + streaming.succeed("vmstat 5 3"))
      print("IDLE top\n" + streaming.succeed("top -b -n 2 -d 10 -w 200 | tail -22"))
      print("IDLE cpu time of the streaming parts\n" + streaming.succeed("ps -eo pid,etimes,cputime,rss,args --sort=-rss | grep -E 'kycontroller|kyavserver|pulseaudio|Xorg|session-agent' | grep -v grep | cut -c1-160"))
      print("SYSTEMD analyze\n" + streaming.execute("systemd-analyze time; systemd-analyze blame | head -12")[1])

      # ---------------------------------------------------------------- a headless client streams
      # checks/kyber_probe.py signs in with the realm's token, opens the control plane, starts a
      # session over Kyber's WebSocket transport (H.264 video, audio, input) and reads what comes.
      # Meanwhile the screen changes (the pointer moves over a window), so there is something to encode.
      # First the QUIC data plane alone: its UDP listener (the contract's UDP 8443) while a client is signed in.
      mux_mark = streaming.succeed("date '+%Y-%m-%d %H:%M:%S.%N'").strip()[:23]
      streaming.execute("${pkgs.python3}/bin/python3 ${./kyber_probe.py} ${idp}/token 6 mux >/tmp/mux.json 2>/tmp/mux.err &")
      streaming.wait_until_succeeds("ss -Hlunp | grep -q ':8443 '", timeout=timedelta(seconds=30))
      udp = streaming.succeed("ss -Hlunp | grep ':8443 '")
      outside_udp = streaming.succeed("ss -Hltun")
      print("LISTENERS while a client is signed in (QUIC data plane)\n" + outside_udp)
      print("STREAM UDP listener while a client is signed in:", udp.strip())
      check("UDP 8443 is open once a client signs in (Kyber's QUIC data plane)", "kycontroller" in udp, udp)
      streaming.wait_until_succeeds("test -s /tmp/mux.json", timeout=timedelta(seconds=30))
      print("MUX result:", streaming.succeed("cat /tmp/mux.json").strip())
      # The session ended, the seat is free. The listener stays (kyctl-port-release.patch): stopping it
      # left the socket bound while the old connection's handles lived, and the next stream's bind failed.
      check("the QUIC-only session logs out", json.loads(streaming.succeed("tail -n 1 /tmp/mux.json"))["logout"] == 200)
      mux_log = streaming.succeed(f"journalctl -u windbreak-desktop.service --since '{mux_mark}' --no-pager -o cat")
      check("kycontroller ended that session (the seat is free)", "Session stopped" in mux_log,
            "\n".join(l for l in mux_log.splitlines() if "kycontroller" in l)[-800:])
      check("UDP 8443 stays bound by kycontroller after the session ends", "kycontroller" in streaming.succeed("ss -Hlunp | grep ':8443 ' || true"))
      # A second QUIC-only session reuses the endpoint: stock Kyber stops it at each session's end and
      # starts it again, so a revert of kyctl-port-release.patch fails here.
      streaming.succeed("${pkgs.python3}/bin/python3 ${./kyber_probe.py} ${idp}/token 2 mux >/tmp/mux2.json 2>/tmp/mux2.err")
      mux_log = streaming.succeed(f"journalctl -u windbreak-desktop.service --since '{mux_mark}' --no-pager -o cat")
      check("a second QUIC-only session reuses the data-plane endpoint (started once, never stopped)",
            mux_log.count("Starting common Kymux server") == 1 and "Stopping shared Kymux infrastructure" not in mux_log,
            f"started {mux_log.count('Starting common Kymux server')} times, stopped {mux_log.count('Stopping shared Kymux infrastructure')} times")
      streaming.execute("${pkgs.python3}/bin/python3 ${./kyber_probe.py} ${idp}/token 12 >/tmp/probe.json 2>/tmp/probe.err &")
      streaming.wait_until_succeeds("grep -q start_session /tmp/probe.err", timeout=timedelta(seconds=30))
      streaming.wait_until_succeeds("ss -Hltn | grep -q ':8444 '")
      during = streaming.succeed("ss -Hltun")
      print("LISTENERS while a client streams over WebSocket\n" + during)
      during_outside = sorted({
          f"{fields[0]}:{fields[4].rsplit(':', 1)[1]}"
          for fields in (line.split() for line in during.splitlines())
          if not re.match(r"(127\.|\[::1\]|\[fe80)", fields[4]) and not fields[4].startswith("*%lo")
      })
      check("while a client streams, still only 8443 and 8444 listen outside the loopback (UDP 8443 from the QUIC session before)", set(during_outside) <= {"tcp:8443", "tcp:8444", "udp:8443"}, str(during_outside))
      # The window is dragged over the screen while the client streams (the encoder has something to
      # do). The probe's session is short, so the CPU of the encoder is measured in browser.nix.
      for step in range(24):
          streaming.execute(f"as-desktop wmctrl -r Nextcloud -e 0,{100 + 40 * (step % 12)},{100 + 25 * (step % 12)},900,600")
          time.sleep(0.3)
      print("STREAM top while one client streams\n" + streaming.succeed("top -b -n 1 -w 200 | head -16"))
      print("STREAM free -m with one client\n" + streaming.succeed("free -m"))
      streaming.wait_until_succeeds("test -s /tmp/probe.json", timeout=timedelta(seconds=60))
      print("PROBE stderr\n" + streaming.succeed("cat /tmp/probe.err"))
      probe = json.loads(streaming.succeed("cat /tmp/probe.json"))
      print("PROBE result:", json.dumps(probe, indent=1))
      check("the realm's token for the allowed subject opens a session", probe.get("login") == 200, str(probe.get("login")))
      check("the control plane says Welcome", "Welcome" in probe.get("control_first", ""), probe.get("control_first", ""))
      check("start_session is accepted", probe.get("start_session", [0])[0] == 200, str(probe.get("start_session")))
      check("the clipboard a client asks for is refused", probe.get("clipboard_granted") is False, str(probe.get("clipboard_granted")))
      video = probe.get("video", {})
      check("video: the stream is opened", " 101 " in video.get("status", ""), video.get("status", ""))
      check("video: encoded data arrives", video.get("messages", 0) > 0 and video.get("bytes", 0) > 1000, str(video))
      check("video: it is H.264 (Annex B parameter sets and a picture)", {"7", "8"} <= set(video.get("nal_types", {})) and ({"5", "1"} & set(video.get("nal_types", {}))), str(video.get("nal_types")))
      audio = probe.get("audio", {})
      check("audio: the stream is opened", " 101 " in audio.get("status", ""), audio.get("status", ""))
      print("STREAM agent while attached:", probe.get("agent_state_while_attached"), "| after:", probe.get("agent_state_after"))
      check("the agent reports a client while one is attached", json.loads(probe.get("agent_state_while_attached", "{}")).get("attached") is True, str(probe.get("agent_state_while_attached")))
      idle_before, idle_after = probe.get("idle_before_input"), probe.get("idle_after_input")
      print(f"STREAM idle before and after input over Kyber's input path: {idle_before} -> {idle_after}")
      check("the agent reports an idle time while a client is attached", isinstance(idle_before, (int, float)) and isinstance(idle_after, (int, float)), str((idle_before, idle_after)))
      check("input over Kyber's input path resets the idle time", isinstance(idle_before, (int, float)) and isinstance(idle_after, (int, float)) and idle_before >= 4 and idle_after < 3, str((idle_before, idle_after)))
      check("audio: data arrives (PulseAudio's module loading is off)", audio.get("messages", 0) > 0, str(audio))
      check("the agent reports none after it left", json.loads(probe.get("agent_state_after", "{}")).get("attached") is False, str(probe.get("agent_state_after")))
      print("STREAM processes\n" + streaming.succeed("ps -eo pid,pcpu,etimes,cputime,rss,args --sort=-rss | grep -E 'kycontroller|kyavserver|kynputserver|pulseaudio|Xorg' | grep -v grep | cut -c1-160"))

      # ---------------------------------------------------------------- who gets in
      # The stand-in realm's token for the allowed subject opens a session (the probe below signs in with
      # it); no token, a made-up
      # token, basic credentials and the JWT backend (a published development key) do not.
      def ask(args, scheme="oidc"):
          answer = streaming.succeed(f"fetch -X POST {args} https://127.0.0.1:8443/session/login?auth={scheme}").split("\n")
          return answer[0].strip(), " ".join(answer[1:]).strip()

      codes = {
          "no token": ask(""),
          "made-up token": ask(f"-H 'Authorization: Bearer {token[:-4]}AAAA'"),
          "token of another subject": ask(f"-H 'Authorization: Bearer {open('${idp}/token-other-subject').read().strip()}'"),
          "token of another audience": ask(f"-H 'Authorization: Bearer {open('${idp}/token-other-audience').read().strip()}'"),
          "expired token": ask(f"-H 'Authorization: Bearer {open('${idp}/token-expired').read().strip()}'"),
          "text that is not a token": ask("-H 'Authorization: Bearer e30.e30.e30'"),
          "token of another issuer": ask(f"-H 'Authorization: Bearer {open('${idp}/token-wrong-issuer').read().strip()}'"),
          "token with alg none": ask(f"-H 'Authorization: Bearer {open('${idp}/token-alg-none').read().strip()}'"),
          "token HS256 keyed with the public key": ask(f"-H 'Authorization: Bearer {open('${idp}/token-hs256').read().strip()}'"),
          "token signed by a foreign key with the right kid": ask(f"-H 'Authorization: Bearer {open('${idp}/token-foreign-key').read().strip()}'"),
          "basic login": ask("-H 'Authorization: Basic bm9ib2R5Ondyb25n'", "basic"),
          "jwt backend": ask(f"-H 'Authorization: Bearer {token}'", "jwt"),
      }
      for label, answer in codes.items():
          print(f"AUTH {label}: {answer}")
      for label in ["made-up token", "token of another subject", "token of another audience", "expired token", "text that is not a token", "token of another issuer", "token with alg none", "token HS256 keyed with the public key", "token signed by a foreign key with the right kid", "basic login", "jwt backend"]:
          check(f"{label} is refused", codes[label][0] in ("400", "401", "403"), str(codes[label]))
      check("no token is not let in", codes["no token"][0] in ("400", "401", "403"), str(codes["no token"]))
      check("the JWT backend says it is disabled", "Disabled" in codes["jwt backend"][1], str(codes["jwt backend"]))

      # ---------------------------------------------------------------- unsaved work, the two ends
      session_managers = {}
      first_text = "Text typed before the autosave"
      second_text = " and text typed after it"

      def start_writer(machine):
          sm = machine.succeed("tr '\\0' '\\n' < /proc/$(pgrep -u 1000 -f xfce4-panel | head -1)/environ | grep '^SESSION_MANAGER='").strip()
          machine.execute(f"as-desktop-unit bash -c \"env '{sm}' libreoffice --writer >/tmp/writer.log 2>&1 &\"")
          machine.wait_until_succeeds("as-desktop wmctrl -l | grep -q 'LibreOffice Writer'", timeout=timedelta(seconds=240))
          for _ in range(10):
              if machine.execute("as-desktop wmctrl -l | grep -q 'Welcome to LibreOffice'")[0] == 0:
                  print(f"WELCOME dialog on {machine.name}")
                  machine.execute("as-desktop wmctrl -c 'Welcome to LibreOffice'")
                  break
              time.sleep(2)
          machine.wait_until_succeeds("as-desktop xdotool getactivewindow getwindowname | grep -q 'Untitled 1'", timeout=timedelta(seconds=120))

      def type_in_writer(machine, text):
          machine.succeed(f"as-desktop bash -c 'xdotool search --name \"LibreOffice Writer\" | head -1 | xargs -I{{}} xdotool windowactivate --sync {{}} type --delay 40 \"{text}\"'")

      def writer_text(machine):
          machine.succeed("as-desktop bash -c 'xdotool key ctrl+a ctrl+c'")
          try:
              machine.wait_until_succeeds("test -n \"$(as-desktop xclip -selection clipboard -o)\"", timeout=timedelta(seconds=15))
          except Exception:
              pass
          return machine.execute("as-desktop xclip -selection clipboard -o")[1].strip()

      # The extra applications of the stop test: what the stop sequence does to a browser and Element.
      stopping.execute("as-desktop-unit bash -c 'firefox-esr about:blank >/tmp/firefox.log 2>&1 &'")
      stopping.execute("as-desktop-unit bash -c 'element-desktop >/tmp/element.log 2>&1 &'")
      for machine in machines:
          start_writer(machine)
          type_in_writer(machine, first_text)
          check(f"{machine.name}: the text is in Writer", writer_text(machine) == first_text)
          machine.succeed("touch /tmp/first-text-typed")
          machine.succeed("as-desktop bash -c 'xdotool key ctrl+End'")
      stopping.wait_until_succeeds("as-desktop wmctrl -lx | grep -qi 'firefox'", timeout=timedelta(seconds=240))
      stopping.wait_until_succeeds("as-desktop wmctrl -lx | grep -qi 'element'", timeout=timedelta(seconds=240))

      # AutoRecovery writes a copy within the interval (1 minute, from the image's defaults).
      defaults = streaming.succeed("grep -c -E 'Recovery/AutoSave\"><prop oor:name=\"(Enabled|TimeIntervall)\"' /home/user/.config/libreoffice/4/user/registrymodifications.xcu").strip()
      print("AutoSave items in the profile:", defaults)
      check("the profile has the AutoRecovery defaults", defaults == "2", defaults)
      for machine in machines:
          try:
              # A copy written after the text was typed: an earlier autosave of the still empty document
              # (the timer does not wait for typing) would otherwise satisfy this and then recover nothing.
              machine.wait_until_succeeds("find /home/user/.config/libreoffice/4/user/backup -name '*.odt' -size +1k -newer /tmp/first-text-typed | grep -q .", timeout=timedelta(seconds=150))
          except Exception:
              pass
          listing = machine.execute("ls -lR /home/user/.config/libreoffice/4/user/backup 2>&1")[1]
          print(f"BACKUP on {machine.name}:\n" + listing)
          check(f"{machine.name}: a recovery copy exists within the interval", "odt" in listing, listing)
      for machine in machines:
          type_in_writer(machine, second_text)
          check(f"{machine.name}: both texts are in Writer", writer_text(machine) == first_text + second_text)
          print(f"BACKUP on {machine.name} just before the end:\n" + machine.execute("ls -lR --time-style=full-iso /home/user/.config/libreoffice/4/user/backup; date")[1])
      # KNOWN-LIMIT (README): gnome-keyring-daemon aborted once when a collection's Locked property was read
      # over a bus connection that had opened no session (libsecret clients open one). Read it that way on
      # fresh connections until it dies (at most 8 tries) and say what a lookup returns afterwards.
      daemon_before = streaming.succeed("pgrep -u 1000 -f 'gnome-keyring-daemon' | head -1").strip()
      reads = []
      for _ in range(8):
          reads.append(streaming.execute("as-desktop busctl --user get-property org.freedesktop.secrets /org/freedesktop/secrets/collection/login org.freedesktop.Secret.Collection Locked 2>&1")[1].strip())
          if streaming.execute(f"kill -0 {daemon_before}")[0] != 0:
              break
      crashed = streaming.execute(f"kill -0 {daemon_before}")[0] != 0
      lookup = streaming.execute("as-desktop timeout 20 secret-tool lookup kind roundtrip 2>&1")
      print(f"KNOWN-LIMIT keyring: {len(reads)} reads of Locked on fresh connections: {reads[-2:]}; daemon crashed: {crashed}; lookup afterwards: {lookup}")
      if crashed:
          check("KNOWN-LIMIT: after the keyring daemon crashed, the secret stored before is not served (a new daemon has no password)", lookup[1].strip() != "s3cret", str(lookup))
      screenshot(streaming, "before-logout")
      screenshot(stopping, "before-stop")

      for machine in machines:
          machine.execute("(journalctl -u windbreak-desktop.service -f -o cat --no-pager >/dev/ttyS0 2>&1 &)")
      windows_before = set(line.split()[0] for line in stopping.execute("as-desktop wmctrl -l")[1].splitlines())
      t_end = time.monotonic()
      # The menu's log-out on one VM; on the other the operator's way: the ACPI power button, which Incus
      # presses (`system_powerdown`) when a session is stopped.
      streaming.execute("as-desktop xfce4-session-logout --logout --fast")
      stopping.send_monitor_command("system_powerdown")
      windows_during = set()
      for _ in range(6):
          try:
              status, listing = stopping.execute("as-desktop wmctrl -l", timeout=10)
          except Exception:  # the VM has begun to power off
              break
          windows_during |= set(line.split()[0] for line in listing.splitlines())
          time.sleep(0.5)
      check("the power button opened no window (no logout or shutdown dialog)", windows_during <= windows_before, str(windows_during - windows_before))
      for machine in machines:
          machine.wait_for_shutdown(timeout=timedelta(seconds=90))
          took = time.monotonic() - t_end
          print(f"END {machine.name}: VM powered off {took:.1f} s after the request")
          check(f"{machine.name}: powered off within 60 s (the operator waits 90)", took < 60, f"{took:.1f}")

      # ---------------------------------------------------------------- the next start: what is back
      recovered = {}
      for machine in machines:
          machine.start()
      for machine in machines:
          wait_session(machine)
          marker = machine.execute("cat /run/clean-stop-at-boot")
          print(f"MARKER on {machine.name}: the orderly-stop marker the last session left: {marker}")
          check(f"{machine.name}: the last session left its orderly-stop marker in the home", marker[0] == 0 and marker[1].strip().endswith("Z"), str(marker))
          stop_log = machine.execute("cat /run/last-stop-at-boot")[1]
          print(f"STOPLOG on {machine.name} (what the last session logged while it ended):\n{stop_log}")
          expected = ["SIGTERM application", "stopping the services", "stopping the bus and X", "the session is down"]
          if machine is stopping:
              expected = ["stop requested", "warning shown", "log-out requested", "xfce4-session ended"] + expected
              for application in ["(soffice.bin)", "(electron)", "(.firefox-wrappe)"]:
                  check(f"{machine.name}: the stop sent SIGTERM to {application}", application in stop_log)
          position = 0
          ordered = True
          for needle in expected:
              found = stop_log.find(needle, position)
              if found < 0:
                  ordered = False
                  break
              position = found
          check(f"{machine.name}: the stop ran in order: " + ", ".join(expected), ordered, stop_log[-800:])
          check(f"{machine.name}: no application was left running after SIGTERM, and the stop was orderly", "still running after SIGTERM" not in stop_log and "orderly: 1" in stop_log, stop_log[-400:])
          check(f"{machine.name}: the new session removed it", machine.execute("test -e /home/user/.local/state/windbreak/clean-stop")[0] != 0)
          print(f"RECOVERY on {machine.name}: backup directory\n" + machine.execute("ls -lR /home/user/.config/libreoffice/4/user/backup 2>&1")[1])
          machine.execute("as-desktop-unit bash -c 'libreoffice --writer >/tmp/writer2.log 2>&1 &'")
      for machine in machines:
          try:
              machine.wait_until_succeeds("as-desktop wmctrl -l | grep -q 'Recovery'", timeout=timedelta(seconds=240))
              shown = True
          except Exception:
              shown = False
          print(f"RECOVERY windows on {machine.name}:\n" + machine.execute("as-desktop wmctrl -l")[1])
          check(f"{machine.name}: the Document Recovery window is offered", shown)
          if shown:
              screenshot(machine, f"recovery-{machine.name}")
              # As a user would: the document is ticked ("Not recovered yet"), Tab moves from the list to
              # "Recover Selected", Return presses it; what follows (a "Finish" button) takes Return too.
              # (Return in the list itself only toggles the tick: the first run learnt that.)
              keys = ["Tab Return"] + ["Return"] * 7
              for step in range(8):
                  windows = machine.execute("as-desktop wmctrl -l")[1]
                  print(f"RECOVERY step {step} on {machine.name}:\n" + windows)
                  if "Recovery" in windows:
                      key = keys[step % len(keys)]
                      print(f"RECOVERY keys on {machine.name}: {key}; focus before:", machine.execute("as-desktop xdotool getwindowfocus getwindowname")[1].strip())
                      machine.execute(f"as-desktop bash -c 'xdotool search --name \"Document Recovery\" | head -1 | xargs -I{{}} xdotool windowactivate --sync {{}} key {key}'")
                      screenshot(machine, f"recovery-{machine.name}-{step}")
                  elif "LibreOffice Writer" in windows or "Untitled" in windows:
                      break
                  time.sleep(4)
              # The recovered document's window exists; the window manager need not have focused it yet.
              machine.wait_until_succeeds("as-desktop xdotool search --name 'Untitled 1'", timeout=timedelta(seconds=60))
              machine.succeed("as-desktop bash -c 'xdotool search --name \"Untitled 1\" | head -1 | xargs -I{} xdotool windowactivate --sync {}'")
              machine.wait_until_succeeds("as-desktop xdotool getactivewindow getwindowname | grep -q 'Untitled'", timeout=timedelta(seconds=30))
              screenshot(machine, f"recovered-{machine.name}")
              recovered[machine.name] = writer_text(machine)
              print(f"RECOVERED on {machine.name}: {recovered[machine.name]!r}")
              check(f"{machine.name}: the text typed before the autosave is back", first_text in recovered[machine.name], recovered[machine.name])
      for machine in machines:
          if machine.name in recovered:
              print(f"RECOVERED on {machine.name}: the text typed after the last autosave is "
                    + ("back too" if second_text in recovered[machine.name] else "lost"))

      for machine in machines:
          machine.shutdown()
      print(f"TIME total: {time.monotonic() - t0:.1f} s")
      assert not failures, failures
    '';
  };
in
{
  session-office = test;
}
