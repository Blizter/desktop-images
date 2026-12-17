# The office desktop (P3): boots profiles/office.nix with a valid settings disc and a home disk the
# way contract.nix's main node does, and drives the Xfce session on the dummy X display.
# Also: the closure policy over the image's toplevel.
{ self, pkgs }:

let
  inherit (import ./fixtures.nix { inherit pkgs; }) seed;
  office = self.nixosConfigurations.office;
  policy = office.config.windbreak.policy;
  closure = pkgs.closureInfo { rootPaths = [ office.config.system.build.toplevel ]; };

  # A sparse 2 GiB home: LibreOffice's and Firefox's profiles do not fit the contract test's 16 MiB.
  home = pkgs.runCommand "windbreak-office-empty-home" { } ''
    truncate -s 2G $out
  '';

  # A tiny PDF for Evince. Its cross-reference table is deliberately absent: poppler rebuilds it.
  pdf = pkgs.writeText "windbreak-test.pdf" ''
    %PDF-1.4
    1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
    2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
    3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj
    4 0 obj << /Length 44 >> stream
    BT /F1 24 Tf 20 100 Td (windbreak pdf) Tj ET
    endstream endobj
    5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj
    trailer << /Root 1 0 R /Size 6 >>
    %%EOF
  '';

  # What an old home may hold: a panel layout of its own.
  staleLayout = pkgs.writeText "stale-panel.xml" ''
    <channel name="xfce4-panel" version="1.0"><property name="panels" type="array"><value type="int" value="9"/></property></channel>
  '';

  # Terminal emulators: none may be in the image's closure, by package or by program name.
  terminals = [
    "xfce4-terminal"
    "xterm"
    "konsole"
    "gnome-terminal"
    "alacritty"
    "kitty"
    "foot"
    "lxterminal"
    "qterminal"
    "mate-terminal"
    "rxvt"
    "urxvt"
    "st"
    "wezterm"
  ];

  closureCheck = pkgs.runCommand "windbreak-office-closure-policy" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    python3 - ${closure}/store-paths <<'PY'
    import os, sys
    denied = ${builtins.toJSON policy.deniedExecutables}
    allowed = ${builtins.toJSON policy.allowedExecutables}
    terminals = ${builtins.toJSON terminals}
    paths = open(sys.argv[1]).read().split()
    hits, terminal_hits = [], []
    for path in paths:
        package = path.split("-", 1)[1]
        for directory in ("bin", "sbin"):
            full = os.path.join(path, directory)
            if os.path.isdir(full):
                for name in os.listdir(full):
                    if name in denied and name not in allowed:
                        hits.append((name, package))
                    if name in terminals:
                        terminal_hits.append((name, package))
        if any(package == t or package.startswith(t + "-") for t in terminals):
            terminal_hits.append(("package", package))
    print(f"closure: {len(paths)} store paths")
    print("denied executables not allowed:", hits or "none")
    print("terminal emulators:", terminal_hits or "none")
    if hits or terminal_hits:
        sys.exit(1)
    PY
    touch $out
  '';

  officeNode = {
        imports = with self.nixosModules; [
          appliance
          session
          image-incus-vm
          desktop-xfce
          device-laptop
          apps-office
          ../profiles/office.nix
        ];
        virtualisation.graphics = false;
        virtualisation.qemu.forceAccel = pkgs.lib.mkForce true;
        virtualisation.memorySize = 6144;
        virtualisation.cores = 4;
        virtualisation.qemu.options = [
          "-device virtio-scsi-pci,id=scsi0"
          "-drive file=${home},if=none,id=home,format=raw,snapshot=on"
          "-device scsi-hd,drive=home,serial=incus_home,bus=scsi0.0"
          "-drive file=${seed}/seed.iso,if=none,id=seed,media=cdrom,readonly=on,format=raw"
          "-device scsi-cd,drive=seed,bus=scsi0.0"
        ];
        # Test tools only; none of them is in the image.
        environment.systemPackages = with pkgs; [
          xdotool
          wmctrl
          xwd
          xdpyinfo
          xwininfo
          (writeShellScriptBin "as-desktop" ''
            # Run a command as uid 1000 inside the desktop session's environment.
            set -a
            . /run/windbreak-desktop/session.env
            set +a
            HOME=/home/user
            exec ${pkgs.util-linux}/bin/runuser -u lab-admin -- "$@"
          '')
        ];
      };

  test = pkgs.testers.nixosTest {
    name = "windbreak-office-desktop";

    nodes.office = officeNode;
    # A second boot, for the `--halt` form of the log-out (the first VM is gone by then).
    nodes.office2 = officeNode;
    # A third, for the stop sequence (what `systemctl stop` of the desktop unit does).
    nodes.office3 = officeNode;

    testScript = ''
      import os
      import re
      import subprocess
      import time
      from datetime import timedelta

      out = os.environ["out"]
      EXPECT_SHORTCUT_EFFECT = True  # observed: see the README's known limits
      t_start = time.monotonic()


      def as_desktop(command, **kwargs):
          return office.succeed(f"as-desktop {command}", **kwargs)


      def screenshot(name):
          office.succeed(f"as-desktop xwd -root -silent -out /run/windbreak-desktop/{name}.xwd")
          office.copy_from_machine(f"/run/windbreak-desktop/{name}.xwd", "")
          subprocess.run(["${pkgs.imagemagick}/bin/magick", f"{out}/{name}.xwd", f"{out}/{name}.png"], check=True)
          os.remove(f"{out}/{name}.xwd")


      office.start()
      office.wait_for_unit("windbreak-seed.service")
      office.wait_for_unit("windbreak-home.service")
      office.wait_for_unit("windbreak-desktop.service")
      office.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
      office.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      print(f"TIME boot to panel: {time.monotonic() - t_start:.1f} s")
      office.wait_until_succeeds("as-desktop wmctrl -m | grep -q Xfwm4", timeout=timedelta(seconds=60))
      office.wait_until_succeeds("test $(pgrep -u 1000 -c xfdesktop) -ge 1", timeout=timedelta(seconds=60))
      print(f"TIME boot to complete session: {time.monotonic() - t_start:.1f} s")

      # --- The session runs as uid 1000 on the dummy display, no display manager or login screen
      office.succeed("test $(ps -o uid= -p $(pgrep -x Xorg) | tr -d ' ') = 1000")
      office.succeed("grep -q 'dummy' /run/windbreak-desktop/xorg.log")
      office.succeed("as-desktop xdpyinfo | grep -q 'dimensions: *1920x1080'")
      office.fail("systemctl list-units --no-legend | grep -Ei 'display-manager|lightdm|gdm|sddm|greetd'")
      office.succeed("test $(pgrep -u 1000 -c xfce4-session) = 1")
      office.succeed("as-desktop xfconf-query -c xsettings -p /Xft/DPI | grep -qx 96")

      # --- Panel layout: the panel's own configuration, as the running panel applied it
      def xfconf(channel, prop):
          return as_desktop(f"xfconf-query -c {channel} -p {prop}").strip()

      ids = [int(line) for line in xfconf("xfce4-panel", "/panels/panel-1/plugin-ids").splitlines() if line.strip().lstrip("-").isdigit()]
      kinds = [xfconf("xfce4-panel", f"/plugins/plugin-{i}") for i in ids]
      launchers = [
          xfconf("xfce4-panel", f"/plugins/plugin-{i}/items").splitlines()[-1].strip()
          for i, kind in zip(ids, kinds)
          if kind == "launcher"
      ]
      print("PANEL plugins:", list(zip(ids, kinds)))
      print("PANEL launchers:", launchers)
      expected = [
          "thunar.desktop",
          "firefox-esr.desktop",
          "element-desktop.desktop",
          "com.nextcloud.desktopclient.nextcloud.desktop",
          "vlc.desktop",
      ]
      assert launchers == expected, launchers
      assert kinds == ["whiskermenu", "separator"] + ["launcher"] * 5 + ["separator", "tasklist", "systray", "clock"], kinds
      assert xfconf("xfce4-panel", "/panels/panel-1/size") == "32"
      assert xfconf("xfce4-panel", "/panels/panel-1/position") == "p=8;x=0;y=0"
      office.succeed("as-desktop xfconf-query -c xfwm4 -p /general/use_compositing | grep -qx false")
      # The panel is a real 32 px dock window along the bottom edge.
      tree = as_desktop("xwininfo -root -tree")
      print("WINDOWS\n" + "\n".join(line for line in tree.splitlines() if "xfce4-panel" in line.lower()))
      assert re.search(r"xfce4-panel.*1920x3[23]\+0\+0\s+\+0\+104[78]", tree, re.I), "no 32 px panel at the bottom edge"  # the toolkit adds a pixel

      # --- Applications: desktop files, programs and default handlers
      for desktop_id in expected + ["writer.desktop", "calc.desktop", "impress.desktop", "org.gnome.Evince.desktop"]:
          path = f"/run/current-system/sw/share/applications/{desktop_id}"
          office.succeed(f"test -e {path}")
          exec_line = office.succeed(f"grep -m1 '^Exec=' {path}").strip()[5:].split()[0]
          office.succeed(f"as-desktop bash -c 'command -v {exec_line}'")
      handlers = {
          "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "writer.desktop",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "calc.desktop",
          "application/vnd.openxmlformats-officedocument.presentationml.presentation": "impress.desktop",
          "application/pdf": "org.gnome.Evince.desktop",
          "x-scheme-handler/http": "firefox-esr.desktop",
          "x-scheme-handler/https": "firefox-esr.desktop",
          "inode/directory": "thunar.desktop",
      }
      for mime, wanted in handlers.items():
          got = as_desktop(f"xdg-mime query default {mime}").strip()
          assert got == wanted, (mime, got, wanted)
      # Firefox: policies in place, no telemetry, no updates.
      office.succeed("grep -q DisableTelemetry /etc/firefox/policies/policies.json || grep -rq DisableTelemetry /run/current-system/sw/lib/firefox*")

      # --- Lockdown: refused through xfconf-query, as uid 1000
      # xfconf-query writes through a cache and exits 0 before the daemon answers, so the proof of
      # refusal is twofold: the value stays, and the daemon's own reply to SetProperty is an error.
      for channel, prop, query_args, variant in [
          ("xfce4-panel", "/panels/panel-1/size", "-s 48", "u 48"),
          ("xfce4-panel", "/plugins/plugin-1/show-command-logout", "-s true", "b true"),
          ("xfwm4", "/general/use_compositing", "-s true", "b true"),
          ("xsettings", "/Xft/DPI", "-s 200", "i 200"),
          ("xfce4-session", "/general/SaveOnExit", "-s true", "b true"),
      ]:
          before = office.execute(f"as-desktop xfconf-query -c {channel} -p {prop}")[1]
          office.execute(f"as-desktop xfconf-query -c {channel} -p {prop} {query_args}")
          after = office.execute(f"as-desktop xfconf-query -c {channel} -p {prop}")[1]
          assert before == after, (channel, prop, before, after)
          status, output = office.execute(
              f"as-desktop busctl --user call org.xfce.Xfconf /org/xfce/Xfconf org.xfce.Xfconf SetProperty ssv {channel} {prop} {variant} 2>&1"
          )
          print("LOCKED", channel, prop, status, output.strip())
          assert status != 0 and "ermission" in output, (channel, prop, status, output)
      # KNOWN LIMIT (README): xfconf 4.20 locks the properties a system file defines, not new ones, so
      # a user can still bind a key to a program of the image. If a later xfconf refuses this, the
      # assertions below fail: update them and the README together.
      pwned = "/run/windbreak-desktop/pwned"
      status, output = office.execute(
          f"as-desktop busctl --user call org.xfce.Xfconf /org/xfce/Xfconf org.xfce.Xfconf SetProperty ssv xfce4-keyboard-shortcuts '/commands/custom/<Super>t' s 'touch {pwned}' 2>&1"
      )
      print("KNOWN-LIMIT new shortcut created:", status, output.strip())
      assert status == 0, output
      time.sleep(2)
      office.execute("as-desktop xdotool key super+t")
      time.sleep(3)
      effect = office.execute(f"test -e {pwned}")[0] == 0
      print("KNOWN-LIMIT the new shortcut runs the command when pressed:", effect)
      assert effect == EXPECT_SHORTCUT_EFFECT
      # The defined shortcut properties stay refused.
      status, output = office.execute(
          "as-desktop busctl --user call org.xfce.Xfconf /org/xfce/Xfconf org.xfce.Xfconf SetProperty ssv xfce4-keyboard-shortcuts '/commands/custom/<Super>e' s 'touch /nonexistent' 2>&1"
      )
      assert status != 0 and "ermission" in output, output
      office.execute("as-desktop xfconf-query -c xfce4-keyboard-shortcuts -p '/commands/custom/<Super>t' -r")
      # Elsewhere a new property can be created (xfconf lets it) but nothing reads it: a stray
      # plugin or panel does not change the panel, whose plugin list is a locked property.
      screenshot("panel-before")
      for prop, variant in [("/plugins/plugin-99", "s launcher"), ("/panels/panel-2/size", "u 32"), ("/panels/panel-1/new-property", "i 1")]:
          print("STRAY", prop, office.execute(f"as-desktop busctl --user call org.xfce.Xfconf /org/xfce/Xfconf org.xfce.Xfconf SetProperty ssv xfce4-panel {prop} {variant} 2>&1"))
      office.succeed("as-desktop busctl --user call org.xfce.Xfconf /org/xfce/Xfconf org.xfce.Xfconf SetProperty ssv xfce4-panel /plugins/plugin-99/items as 1 thunar.desktop")
      time.sleep(4)
      screenshot("panel-after")
      for name in ["panel-before", "panel-after"]:
          subprocess.run(["${pkgs.imagemagick}/bin/magick", f"{out}/{name}.png", "-crop", "300x40+0+1040", "+repage", f"{out}/{name}-crop.png"], check=True)
      same = subprocess.run(["${pkgs.imagemagick}/bin/magick", "compare", "-metric", "AE", f"{out}/panel-before-crop.png", f"{out}/panel-after-crop.png", "null:"], capture_output=True, text=True)
      print("STRAY panel pixels changed:", same.stderr)
      subprocess.run(["${pkgs.imagemagick}/bin/magick", "compare", f"{out}/panel-before-crop.png", f"{out}/panel-after-crop.png", "-compose", "src", f"{out}/panel-diff.png"])
      print("STRAY diff box:", subprocess.run(["${pkgs.imagemagick}/bin/magick", f"{out}/panel-diff.png", "-fuzz", "5%", "-trim", "info:"], capture_output=True, text=True).stdout)
      print("STRAY before:", subprocess.run(["${pkgs.imagemagick}/bin/magick", f"{out}/panel-before-crop.png", "-resize", "100x13!", "txt:-"], capture_output=True, text=True).stdout[:0])
      assert xfconf("xfce4-panel", "/panels/panel-1/size") == "32"

      # --- Keyboard shortcuts: the stock defaults are replaced; what stays is listed and checked
      shortcuts = as_desktop("xfconf-query -c xfce4-keyboard-shortcuts -lv")
      print("SHORTCUTS\n" + shortcuts)
      bound = sorted(line.split()[0] for line in shortcuts.splitlines() if "/custom/<" in line)
      print("SHORTCUTS bound:", bound)
      assert not [line for line in shortcuts.splitlines() if "/default/" in line], "stock defaults are active"
      commands = [line for line in shortcuts.splitlines() if line.startswith("/commands/custom/<")]
      assert [line.split()[0] for line in commands] == ["/commands/custom/<Super>e"], commands
      for forbidden in ["terminal", "xflock4", "appfinder", "exo-open", "logout", "suspend", "hibernate", "power", "screenshooter", "xterm"]:
          assert forbidden not in shortcuts.lower(), forbidden
      # No run dialog and no search-action command runner in the Start menu.
      office.fail("as-desktop bash -c 'command -v xfce4-appfinder'")
      assert xfconf("xfce4-panel", "/plugins/plugin-1/search-actions") == "0"
      assert xfconf("xfce4-panel", "/plugins/plugin-1/show-command-logoutuser") == "true"
      for button in ["settings", "lockscreen", "switchuser", "logout", "restart", "shutdown", "suspend", "hibernate", "menueditor", "profile"]:
          assert xfconf("xfce4-panel", f"/plugins/plugin-1/show-command-{button}") == "false", button
      # What a user could run if they find a way (Thunar's "Open With", a LibreOffice macro): the closure's programs.
      programs = office.succeed("ls /run/current-system/sw/bin").split()
      print(f"REACHABLE sw/bin: {len(programs)} programs; interpreters:", [p for p in ["sh", "bash", "python3", "perl", "ruby", "node", "lua", "tclsh"] if p in programs])
      print("REACHABLE network clients:", [p for p in ["curl", "wget", "nc", "ncat", "socat", "ssh", "scp", "sftp", "telnet", "ftp"] if p in programs])

      assert xfconf("xfce4-panel", "/panels/panel-1/size") == "32"
      assert xfconf("xfce4-panel", "/plugins/plugin-1/show-command-logout") == "false"
      # An unlocked channel still takes writes, so the refusals above are the lock and not a dead daemon.
      office.succeed("as-desktop xfconf-query -c thunar -p /misc-full-path-in-title -n -t bool -s true")
      # A stale home cannot keep an old layout: plant one, restart the daemon so it rereads the files.
      office.succeed("as-desktop bash -c 'mkdir -p ~/.config/xfce4/xfconf/xfce-perchannel-xml && cp ${staleLayout} ~/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml'")
      office.succeed("pkill -u 1000 -x xfconfd; sleep 1")
      assert xfconf("xfce4-panel", "/panels/panel-1/size") == "32"
      assert xfconf("xfce4-panel", "/panels").splitlines()[-1].strip() == "1"

      # --- No screen locker, screensaver or power manager; the display never blanks
      processes = office.succeed("ps -eo comm=")
      for name in ["xfce4-screensaver", "xscreensaver", "light-locker", "xss-lock", "xfce4-power-man", "upowerd", "gnome-screensav", "xflock4", "xfce4-terminal", "xterm"]:
          assert name not in processes.split(), name
      # xflock4 is xfce4-session's script; with no locker installed it has nothing to start.
      for program in ["xfce4-screensaver", "xfce4-power-manager", "xfce4-terminal", "xterm", "xscreensaver"]:
          office.fail(f"as-desktop bash -c 'command -v {program}'")
      xset = as_desktop("xset q")
      print(xset)
      assert "DPMS is Enabled" not in xset, xset  # the dummy X server may not offer DPMS at all
      assert re.search(r"timeout:\s+0\s", xset), xset
      assert re.search(r"prefer blanking:\s+no", xset), xset
      # The Start menu has no log-out, lock, switch-user or power buttons; the kiosk file refuses the rest.
      # The kiosk file is in the config path, and the session manager offers no power action.
      office.succeed("as-desktop bash -c 'grep -q Shutdown=NONE ${"$"}{XDG_CONFIG_DIRS%%:*}/xfce4/kiosk/kioskrc'")
      for method in ["CanShutdown", "CanRestart", "CanSuspend", "CanHibernate"]:
          output = as_desktop(f"busctl --user call org.xfce.SessionManager /org/xfce/SessionManager org.xfce.Session.Manager {method} 2>&1")
          print("KIOSK", method, output.strip())
          assert output.strip() == "b false", (method, output)
      # (Asking anyway ends the session: a refused shutdown becomes a log-out. Tested below.)
      office.succeed("test $(pgrep -u 1000 -c xfce4-session) = 1")

      # --- Closure: no terminal emulator in the image
      store_names = [path.split("-", 1)[1] for path in open("${closure}/store-paths").read().split()]
      for name in ${builtins.toJSON terminals}:
          assert not any(entry == name or entry.startswith(name + "-") for entry in store_names), name

      # --- Notifications through xfce4-notifyd (the session-end warning uses notify-send)
      as_desktop("notify-send -u critical 'This desktop closes in 10 minutes' 'Save your work now.'")
      office.wait_until_succeeds("pgrep -u 1000 -x xfce4-notifyd", timeout=timedelta(seconds=30))
      office.succeed("as-desktop busctl --user list | grep -q org.freedesktop.Notifications")

      # --- Idle: after 60 s, the figures a session costs before any application starts
      time.sleep(60)
      print("IDLE free -m\n" + office.succeed("free -m"))
      print("IDLE loadavg " + office.succeed("cat /proc/loadavg"))
      print("IDLE vmstat\n" + office.succeed("vmstat 5 3"))
      print("IDLE top\n" + office.succeed("top -b -n 2 -d 5 | tail -25"))
      office.fail("journalctl -b --since '-30s' | grep -q 'Failed to set property .*items'")
      print("IDLE processes\n" + office.succeed("ps -eo rss,comm --sort=-rss | head -15"))
      screenshot("desktop-idle")

      # --- Applications start and show a window
      office.execute("as-desktop bash -c 'libreoffice --writer >/tmp/writer.log 2>&1 &'")
      office.wait_until_succeeds("as-desktop wmctrl -l | grep -q 'LibreOffice Writer'", timeout=timedelta(seconds=240))
      office.execute("as-desktop bash -c 'firefox-esr about:blank >/tmp/firefox.log 2>&1 &'")
      office.wait_until_succeeds("as-desktop wmctrl -lx | grep -qi 'firefox'", timeout=timedelta(seconds=240))
      office.execute("as-desktop bash -c 'evince ${pdf} >/tmp/evince.log 2>&1 &'")
      office.wait_until_succeeds("as-desktop wmctrl -l | grep -q 'windbreak-test.pdf'", timeout=timedelta(seconds=240))
      office.execute("as-desktop bash -c 'element-desktop >/tmp/element.log 2>&1 &'")
      # Without a keyring (P2) Element shows a "No encryption support" dialog first: an Electron window.
      try:
          office.wait_until_succeeds("as-desktop wmctrl -lx | grep -qi 'electron\\|element'", timeout=timedelta(seconds=180))
      except Exception:
          print("ELEMENT log:\n" + office.execute("cat /tmp/element.log | tail -40")[1])
          print("ELEMENT processes:\n" + office.execute("ps -eo pid,args | grep -i [e]lement | cut -c1-200")[1])
          print("ELEMENT windows:\n" + office.execute("as-desktop wmctrl -lx")[1])
          raise
      # Element keeps its sandbox: no --no-sandbox on any Electron process.
      office.fail("pgrep -af -- '--no-sandbox'")
      time.sleep(10)
      print("APPS free -m\n" + office.succeed("free -m"))
      print("APPS windows\n" + as_desktop("wmctrl -lx"))
      screenshot("desktop-apps")

      # --- A user logs out from the Start menu with an unsaved document open: what happens
      office.succeed("as-desktop bash -c 'xdotool search --name \"LibreOffice Writer\" | head -1 | xargs -I{} xdotool windowactivate --sync {} type --delay 40 \"unsaved text\"'")
      screenshot("before-logout")
      logout_command = xfconf("xfce4-panel", "/plugins/plugin-1/command-logoutuser")
      assert logout_command == "xfce4-session-logout --logout --fast", logout_command
      t_logout = time.monotonic()
      office.execute(f"as-desktop {logout_command}")
      time.sleep(6)
      try:
          screenshot("logout-after-6s")
      except Exception as error:
          print("LOGOUT no screenshot after 6 s:", error)
      try:
          office.wait_for_shutdown(timeout=timedelta(seconds=90))
      except Exception:
          print("LOGOUT did not power off within 90 s")
          raise
      print(f"LOGOUT --logout: VM powered off {time.monotonic() - t_logout:.1f} s after the request")
      assert time.monotonic() - t_logout < 90

      # --- The `--halt` form (refused as a shutdown by the kiosk file) also ends the session, and the VM powers off
      office2.start()
      office2.wait_for_unit("windbreak-desktop.service")
      office2.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      office2.wait_until_succeeds("as-desktop wmctrl -m | grep -q Xfwm4", timeout=timedelta(seconds=60))
      t_halt = time.monotonic()
      office2.execute("as-desktop xfce4-session-logout --halt --fast")
      office2.wait_for_shutdown(timeout=timedelta(seconds=90))
      print(f"LOGOUT --halt: VM powered off {time.monotonic() - t_halt:.1f} s after the request")
      assert time.monotonic() - t_halt < 90

      # --- The stop sequence: stopping the unit asks Xfce to log out, and everything ends within the budget
      office3.start()
      office3.wait_for_unit("windbreak-desktop.service")
      office3.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      office3.wait_until_succeeds("as-desktop wmctrl -m | grep -q Xfwm4", timeout=timedelta(seconds=60))
      t_stop = time.monotonic()
      office3.execute("systemctl --no-block stop windbreak-desktop.service")
      # The unit ends successfully, and the contract powers the VM off when the desktop ends.
      office3.wait_for_shutdown(timeout=timedelta(seconds=90))
      stop_took = time.monotonic() - t_stop
      print(f"STOP unit stop to VM power-off: {stop_took:.1f} s")
      assert stop_took < 90
      print(f"TIME total: {time.monotonic() - t_start:.1f} s")
    '';
  };
in
{
  desktop-office = test;
  desktop-office-closure = closureCheck;
}
