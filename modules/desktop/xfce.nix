# Xfce 4.20 on Xorg's dummy driver (design 2.2): no display manager, no login screen, no GPU.
# One entry point, `windbreak-desktop-session`, starts X, a session bus and the Xfce session for
# uid 1000 and returns when that session ends. The panel, the window manager and the settings a
# streamed desktop must not lose are defined here, locked in the xfconf system layer and reapplied
# to the home at each start.
{ config, lib, pkgs, ... }:

let
  cfg = config.windbreak.desktop;
  device = config.windbreak.device;

  # ---- Xorg: one virtual screen, its mode computed at build time for the device class --------
  xkbDir = "${pkgs.xkeyboard-config}/etc/X11/xkb";
  modeline = pkgs.runCommand "windbreak-modeline" { nativeBuildInputs = [ pkgs.libxcvt ]; } ''
    width=${lib.head (lib.splitString "x" device.geometry)}
    height=${lib.last (lib.splitString "x" device.geometry)}
    cvt "$width" "$height" 60 | sed -n 's/^ *Modeline *//p' >$out
  '';
  xorgConf = pkgs.runCommand "windbreak-xorg.conf" { } ''
    modeline=$(cat ${modeline})
    cat >$out <<EOF
    Section "ServerFlags"
      Option "DontVTSwitch" "true"
      Option "AllowMouseOpenFail" "true"
      Option "AutoAddDevices" "false"
      Option "AutoEnableDevices" "false"
      Option "AutoAddGPU" "false"
      Option "BlankTime" "0"
      Option "StandbyTime" "0"
      Option "SuspendTime" "0"
      Option "OffTime" "0"
    EndSection
    Section "Files"
      ModulePath "${pkgs.xorg-server}/lib/xorg/modules,${pkgs.xf86-video-dummy}/lib/xorg/modules"
      FontPath "built-ins"
    EndSection
    Section "Device"
      Identifier "screen"
      Driver "dummy"
      VideoRam 256000
    EndSection
    Section "Monitor"
      Identifier "monitor"
      HorizSync 5.0-1000.0
      VertRefresh 5.0-200.0
      Modeline $modeline
    EndSection
    Section "Screen"
      Identifier "screen"
      Device "screen"
      Monitor "monitor"
      DefaultDepth 24
      SubSection "Display"
        Depth 24
        Modes "${device.geometry}_60.00"
      EndSubSection
    EndSection
    EOF
  '';

  # ---- Launchers hidden from every menu: settings, session and about dialogs ------------------
  # xfce4-settings pulls xapp (for one gsettings schema of its Appearance dialog, which is hidden)
  # and through it mate-panel, and colord: neither is used.
  xfce4-settings = pkgs.xfce4-settings.override {
    xapp = pkgs.emptyDirectory;
    withColord = false;
  };
  # xdg-utils reaches libwww-perl (lwp-request, lwp-download) through the perl paths of XML::Twig and
  # XML::Parser: cut it there (nothing of xdg-utils uses LWP).
  dropLwp = package: package.overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.removeReferencesTo ];
    postFixup = (old.postFixup or "") + ''
      find "$out" -type f -exec remove-references-to -t ${pkgs.perlPackages.LWP} '{}' +
    '';
  });
  xdg-utils = pkgs.xdg-utils.override {
    perlPackages = pkgs.perlPackages.overrideScope (final: prev: {
      XMLParser = dropLwp prev.XMLParser;
      XMLTwig = dropLwp prev.XMLTwig;
    });
  };
  hiddenPackages = with pkgs; [
    xfce4-settings
    xfce4-session
    xfce4-panel
    xfdesktop
    xfwm4
    libxfce4ui
    xfce4-notifyd
  ];
  hiddenFiles = [
    "${pkgs.thunar}/share/applications/thunar-settings.desktop"
    "${pkgs.mousepad}/share/applications/org.xfce.mousepad-settings.desktop"
  ] ++ cfg.hiddenLaunchers;
  hiddenApps = pkgs.runCommand "windbreak-hidden-launchers" { } ''
    mkdir -p $out/share/applications
    hide() {
      sed -e '/^NoDisplay=/d' -e '0,/^\[Desktop Entry\]/s//[Desktop Entry]\nNoDisplay=true/' "$1" \
        >"$out/share/applications/$(basename "$1")"
    }
    for dir in ${lib.concatMapStringsSep " " (package: "${package}/share/applications") hiddenPackages}; do
      for file in "$dir"/*.desktop; do hide "$file"; done
    done
    for file in ${lib.concatMapStringsSep " " toString hiddenFiles}; do hide "$file"; done
    ${lib.concatStrings (lib.mapAttrsToList (id: override: ''
      sed -e 's/^Icon=.*/Icon=${override.icon}/' ${override.source} >"$out/share/applications/${id}"
    '') cfg.iconOverrides)}
  '';

  # ---- xfconf: the system layer. `unlocked="root"` makes a channel read-only for everyone but root (xfconf has no wildcard) and makes
  # the daemon ignore what a home holds for it (docs/spec/perchannel-xml.txt in xfconf). ----------
  launcherIds = lib.imap0 (index: _: 11 + index) cfg.launchers;
  strings = values: lib.concatMapStrings (value: ''<value type="string" value="${value}"/>'') values;
  panelPlugins = ''
    <property name="plugin-1" type="string" value="whiskermenu">
      <property name="button-title" type="string" value="Start"/>
      <property name="show-button-title" type="bool" value="true"/>
      <property name="default-category" type="int" value="0"/>
      <property name="favorites" type="array">${strings cfg.favorites}</property>
      <property name="recent-items-max" type="int" value="0"/>
      <property name="search-actions" type="int" value="0"/>
      <property name="show-command-settings" type="bool" value="false"/>
      <property name="show-command-lockscreen" type="bool" value="false"/>
      <property name="show-command-switchuser" type="bool" value="false"/>
      <property name="show-command-logoutuser" type="bool" value="true"/>
      <property name="command-logoutuser" type="string" value="xfce4-session-logout --logout --fast"/>
      <property name="confirm-session-command" type="bool" value="true"/>
      <property name="show-command-logout" type="bool" value="false"/>
      <property name="show-command-restart" type="bool" value="false"/>
      <property name="show-command-shutdown" type="bool" value="false"/>
      <property name="show-command-suspend" type="bool" value="false"/>
      <property name="show-command-hibernate" type="bool" value="false"/>
      <property name="show-command-menueditor" type="bool" value="false"/>
      <property name="show-command-profile" type="bool" value="false"/>
    </property>
    <property name="plugin-2" type="string" value="separator">
      <property name="style" type="uint" value="0"/>
    </property>
    ${lib.concatStrings (lib.zipListsWith (id: launcher: ''
      <property name="plugin-${toString id}" type="string" value="launcher">
        <property name="items" type="array">${strings [ launcher ]}</property>
        <property name="disable-tooltips" type="bool" value="false"/>
      </property>
    '') launcherIds cfg.launchers)}
    <property name="plugin-3" type="string" value="separator">
      <property name="style" type="uint" value="0"/>
    </property>
    <property name="plugin-4" type="string" value="tasklist">
      <property name="grouping" type="uint" value="0"/>
      <property name="show-labels" type="bool" value="true"/>
      <property name="flat-buttons" type="bool" value="true"/>
      <property name="show-handle" type="bool" value="false"/>
    </property>
    <property name="plugin-7" type="string" value="separator">
      <property name="style" type="uint" value="0"/>
      <property name="expand" type="bool" value="true"/>
    </property>
    <property name="plugin-5" type="string" value="systray">
      <property name="known-legacy-items" type="array"/>
    </property>
    <property name="plugin-6" type="string" value="clock">
      <property name="mode" type="uint" value="2"/>
      <property name="digital-layout" type="uint" value="1"/>
      <property name="digital-time-format" type="string" value="%H:%M"/>
      <property name="tooltip-format" type="string" value="%A %d %B %Y"/>
    </property>
  '';
  panelIds = [ 1 2 ] ++ launcherIds ++ [ 3 4 7 5 6 ];
  channels = {
    xfce4-panel = ''
      <channel name="xfce4-panel" version="1.0" unlocked="root">
        <property name="configver" type="int" value="2"/>
        <property name="panels" type="array">
          <value type="int" value="1"/>
          <property name="panel-1" type="empty">
            <property name="position" type="string" value="p=8;x=0;y=0"/>
            <property name="position-locked" type="bool" value="true"/>
            <property name="length" type="double" value="100"/>
            <property name="length-adjust" type="bool" value="false"/>
            <property name="size" type="uint" value="${toString device.panelSize}"/>
            <property name="autohide-behavior" type="uint" value="0"/>
            <property name="plugin-ids" type="array">${lib.concatMapStrings (id: ''<value type="int" value="${toString id}"/>'') panelIds}</property>
          </property>
        </property>
        <property name="plugins" type="empty">
          ${panelPlugins}
        </property>
      </channel>
    '';
    xfwm4 = ''
      <channel name="xfwm4" version="1.0" unlocked="root">
        <property name="general" type="empty">
          <property name="use_compositing" type="bool" value="false"/>
          <property name="theme" type="string" value="Default"/>
          <property name="button_layout" type="string" value="O|HMC"/>
          <property name="title_alignment" type="string" value="left"/>
          <property name="double_click_action" type="string" value="maximize"/>
          <property name="workspace_count" type="int" value="1"/>
          <property name="wrap_windows" type="bool" value="false"/>
          <property name="wrap_workspaces" type="bool" value="false"/>
          <property name="snap_to_border" type="bool" value="true"/>
          <property name="snap_to_windows" type="bool" value="false"/>
          <property name="show_dock_shadow" type="bool" value="false"/>
          <property name="show_frame_shadow" type="bool" value="false"/>
          <property name="show_popup_shadow" type="bool" value="false"/>
          <property name="mousewheel_rollup" type="bool" value="false"/>
          <property name="scroll_workspaces" type="bool" value="false"/>
          <property name="use_compositing_vblank" type="bool" value="false"/>
        </property>
      </channel>
    '';
    xsettings = ''
      <channel name="xsettings" version="1.0" unlocked="root">
        <property name="Net" type="empty">
          <property name="ThemeName" type="string" value="Adwaita"/>
          <property name="IconThemeName" type="string" value="Adwaita"/>
          <property name="EnableEventSounds" type="bool" value="false"/>
          <property name="EnableInputFeedbackSounds" type="bool" value="false"/>
        </property>
        <property name="Xft" type="empty">
          <property name="DPI" type="int" value="${toString device.dpi}"/>
          <property name="Antialias" type="int" value="1"/>
          <property name="Hinting" type="int" value="1"/>
          <property name="HintStyle" type="string" value="hintslight"/>
          <property name="RGBA" type="string" value="rgb"/>
        </property>
        <property name="Gtk" type="empty">
          <property name="CursorThemeName" type="string" value="Adwaita"/>
          <property name="CursorThemeSize" type="int" value="24"/>
          <property name="FontName" type="string" value="DejaVu Sans 10"/>
          <property name="MonospaceFontName" type="string" value="DejaVu Sans Mono 10"/>
        </property>
      </channel>
    '';
    xfce4-session = ''
      <channel name="xfce4-session" version="1.0" unlocked="root">
        <property name="general" type="empty">
          <property name="FailsafeSessionName" type="string" value="Failsafe"/>
          <property name="PromptOnLogout" type="bool" value="false"/>
          <property name="SaveOnExit" type="bool" value="false"/>
          <property name="AutoSave" type="bool" value="false"/>
          <property name="LockCommand" type="string" value=""/>
        </property>
        <property name="startup" type="empty">
          <property name="ssh-agent" type="empty">
            <property name="enabled" type="bool" value="false"/>
          </property>
          <property name="gpg-agent" type="empty">
            <property name="enabled" type="bool" value="false"/>
          </property>
        </property>
        <property name="compat" type="empty">
          <property name="LaunchGNOME" type="bool" value="false"/>
          <property name="LaunchKDE" type="bool" value="false"/>
        </property>
        <property name="sessions" type="empty">
          <property name="Failsafe" type="empty">
            <property name="IsFailsafe" type="bool" value="true"/>
            <property name="Count" type="int" value="4"/>
            <property name="Client0_Command" type="array"><value type="string" value="xfwm4"/></property>
            <property name="Client0_Priority" type="int" value="15"/>
            <property name="Client0_PerScreen" type="bool" value="false"/>
            <property name="Client1_Command" type="array"><value type="string" value="xfsettingsd"/></property>
            <property name="Client1_Priority" type="int" value="20"/>
            <property name="Client1_PerScreen" type="bool" value="false"/>
            <property name="Client2_Command" type="array"><value type="string" value="xfce4-panel"/></property>
            <property name="Client2_Priority" type="int" value="25"/>
            <property name="Client2_PerScreen" type="bool" value="false"/>
            <property name="Client3_Command" type="array"><value type="string" value="xfdesktop"/></property>
            <property name="Client3_Priority" type="int" value="35"/>
            <property name="Client3_PerScreen" type="bool" value="false"/>
          </property>
        </property>
      </channel>
    '';
    # The desktop has no icons and no menu of its own: right-click opens nothing.
    xfce4-desktop = ''
      <channel name="xfce4-desktop" version="1.0" unlocked="root">
        <property name="backdrop" type="empty">
          <property name="screen0" type="empty">
            <property name="monitorDUMMY0" type="empty">
              <property name="workspace0" type="empty">
                <property name="color-style" type="int" value="0"/>
                <property name="image-style" type="int" value="0"/>
                <property name="rgba1" type="array">
                  <value type="double" value="0.0"/>
                  <value type="double" value="0.2"/>
                  <value type="double" value="0.4"/>
                  <value type="double" value="1.0"/>
                </property>
              </property>
            </property>
          </property>
        </property>
        <property name="desktop-icons" type="empty">
          <property name="style" type="int" value="0"/>
        </property>
        <property name="desktop-menu" type="empty">
          <property name="show" type="bool" value="false"/>
        </property>
        <property name="windowlist-menu" type="empty">
          <property name="show" type="bool" value="false"/>
        </property>
      </channel>
    '';
    # Only the shortcuts a Windows user knows. No terminal, no screen locker, no power keys.
    xfce4-keyboard-shortcuts = ''
      <channel name="xfce4-keyboard-shortcuts" version="1.0" unlocked="root">
        <property name="commands" type="empty">
          <property name="default" type="empty"/>
          <property name="custom" type="empty">
            <property name="override" type="bool" value="true"/>
            <property name="&lt;Super&gt;e" type="string" value="thunar"/>
          </property>
        </property>
        <property name="xfwm4" type="empty">
          <property name="default" type="empty"/>
          <property name="custom" type="empty">
            <property name="override" type="bool" value="true"/>
            <property name="&lt;Alt&gt;Tab" type="string" value="cycle_windows_key"/>
            <property name="&lt;Alt&gt;&lt;Shift&gt;Tab" type="string" value="cycle_reverse_windows_key"/>
            <property name="&lt;Alt&gt;F4" type="string" value="close_window_key"/>
            <property name="&lt;Alt&gt;F7" type="string" value="move_window_key"/>
            <property name="&lt;Alt&gt;F8" type="string" value="resize_window_key"/>
            <property name="&lt;Alt&gt;F9" type="string" value="hide_window_key"/>
            <property name="&lt;Alt&gt;F10" type="string" value="maximize_window_key"/>
            <property name="&lt;Alt&gt;space" type="string" value="popup_menu_key"/>
            <property name="&lt;Super&gt;Up" type="string" value="maximize_window_key"/>
            <property name="&lt;Super&gt;d" type="string" value="show_desktop_key"/>
          </property>
        </property>
      </channel>
    '';
    xfce4-notifyd = ''
      <channel name="xfce4-notifyd" version="1.0" unlocked="root">
        <property name="notify-location" type="uint" value="3"/>
        <property name="do-not-disturb" type="bool" value="false"/>
        <property name="log-level" type="uint" value="0"/>
        <property name="expire-timeout" type="int" value="10"/>
      </channel>
    '';
  };
  # The kiosk file (libxfce4util): xfce4-session refuses every shutdown, restart, suspend and
  # hibernate request, and never saves a session. Logging out stays, for the stop sequence.
  kioskrc = ''
    [xfce4-session]
    Shutdown=NONE
    SaveSession=NONE
  '';
  autostart = lib.mapAttrs' (name: text: lib.nameValuePair "xdg/autostart/${name}.desktop" (pkgs.writeText "${name}.desktop" text)) cfg.autostart;
  xdgConfig = pkgs.linkFarm "windbreak-xfce-xdg" (
    lib.mapAttrs' (name: text: lib.nameValuePair "xdg/xfce4/xfconf/xfce-perchannel-xml/${name}.xml" (pkgs.writeText "${name}.xml" ''
      <?xml version="1.0" encoding="UTF-8"?>
      ${text}
    '')) channels
    // {
      "xdg/xfce4/kiosk/kioskrc" = pkgs.writeText "kioskrc" kioskrc;
      # Thunar's stock custom actions include "Open Terminal Here".
      "xdg/Thunar/uca.xml" = pkgs.writeText "uca.xml" ''<?xml version="1.0" encoding="UTF-8"?><actions/>'';
    }
    // autostart
  );

  # ---- The session ---------------------------------------------------------------------------
  stateEnv = ''. "''${RUNTIME_DIRECTORY:-''${XDG_RUNTIME_DIR:-/run/windbreak-desktop}}/session.env"'';
  logout = pkgs.writeShellApplication {
    name = "windbreak-desktop-logout";
    runtimeInputs = [ pkgs.xfce4-session ];
    text = ''
      # Ask Xfce to end the session now: no dialog, no session saving. Run as uid 1000.
      set -a
      # shellcheck source=/dev/null
      ${stateEnv}
      set +a
      exec xfce4-session-logout --logout --fast
    '';
  };
  session = pkgs.writeShellApplication {
    name = "windbreak-desktop-session";
    excludeShellChecks = [ "SC2317" "SC2329" ]; # cleanup and stop are reached through traps
    runtimeInputs = with pkgs; [
      coreutils
      dbus
      findutils
      gnugrep
      logout
      xfce4-session
      xorg-server
      xset
    ];
    text = ''
      # Starts X (dummy driver), a session bus and the Xfce session; returns when the session ends.
      # Exit status: that of xfce4-session, or 1 when X dies first.
      export HOME=''${HOME:-/home/user}
      export XDG_RUNTIME_DIR=''${RUNTIME_DIRECTORY:-''${XDG_RUNTIME_DIR:-/tmp/desktop/run}}
      export DISPLAY=''${DISPLAY:-:0}
      mkdir -p "$XDG_RUNTIME_DIR" /tmp/xkb
      chmod 700 "$XDG_RUNTIME_DIR"

      export PATH="$PATH:/run/current-system/sw/bin"
      export XDG_CONFIG_DIRS=${xdgConfig}/xdg:/etc/xdg:/run/current-system/sw/etc/xdg
      export XDG_DATA_DIRS=${hiddenApps}/share:/run/current-system/sw/share
      export XDG_MENU_PREFIX=xfce-
      export XDG_CURRENT_DESKTOP=XFCE XDG_SESSION_DESKTOP=xfce XDG_SESSION_TYPE=x11
      export LANG=${config.i18n.defaultLocale} LOCALE_ARCHIVE=${config.i18n.glibcLocales}/lib/locale/locale-archive
      # No GPU: Mesa's software renderer, for Xfce, Firefox and Electron alike.
      export LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe
      export NO_AT_BRIDGE=1 MOZ_ENABLE_WAYLAND=0 QT_QPA_PLATFORM=xcb
      export GDK_BACKEND=x11

      # Reapply the locked parts to a home that already exists: the system layer wins for the
      # channels it locks, and nothing stale may linger beside it.
      rm -rf "$HOME/.config/xfce4/panel" "$HOME/.config/Thunar/uca.xml" "$HOME/.cache/sessions"
      for channel in ${lib.concatStringsSep " " (lib.attrNames channels)}; do
        rm -f "$HOME/.config/xfce4/xfconf/xfce-perchannel-xml/$channel.xml"
      done

      # The launcher plugin copies a desktop-file ID into its own folder and then tries to rewrite
      # its (locked) item list, again and again. Give it the copies it wants, so nothing is rewritten.
      ${lib.concatStrings (lib.zipListsWith (id: launcher: ''
        mkdir -p "$HOME/.config/xfce4/panel/launcher-${toString id}"
        cp -L ${if cfg.iconOverrides ? ${launcher} then "${hiddenApps}/share/applications" else "/run/current-system/sw/share/applications"}/${launcher} "$HOME/.config/xfce4/panel/launcher-${toString id}/${launcher}"
        chmod u+w "$HOME/.config/xfce4/panel/launcher-${toString id}/${launcher}"
      '') launcherIds cfg.launchers)}

      # Defaults for programs that ask first-run questions; a file the user already has is left alone.
      ${lib.concatStrings (lib.mapAttrsToList (relative: source: ''
        if [ ! -e "$HOME/${relative}" ]; then
          mkdir -p "$(dirname "$HOME/${relative}")"
          cp ${source} "$HOME/${relative}"
          chmod u+w "$HOME/${relative}"
        fi
      '') cfg.homeDefaults)}

      xorg_pid="" session_pid="" bus_pid=""
      cleanup() {
        trap - EXIT
        # shellcheck disable=SC2086 # empty ones must vanish
        for pid in $session_pid $bus_pid $xorg_pid; do kill "$pid" 2>/dev/null || true; done
        wait 2>/dev/null || true
      }
      trap cleanup EXIT
      # A stop request: let Xfce log out, and give it the stop budget before the cleanup above.
      stop() {
        trap "" TERM INT
        windbreak-desktop-logout || true
        for _ in $(seq ${toString (config.windbreak.session.stopBudget * 2)}); do
          kill -0 "$session_pid" 2>/dev/null || break
          sleep 0.5
        done
        exit 0
      }

      Xorg "$DISPLAY" -config ${xorgConf} -xkbdir ${xkbDir} -logfile "$XDG_RUNTIME_DIR/xorg.log" \
        -nolisten tcp -noreset -novtswitch -sharevts -s 0 -dpms &
      xorg_pid=$!
      for _ in $(seq 100); do xset q >/dev/null 2>&1 && break; sleep 0.1; done
      xset q >/dev/null || { cat "$XDG_RUNTIME_DIR/xorg.log" >&2; exit 1; }
      xset s off s noblank -dpms

      # The socket lives in the runtime directory: the unit has a private /tmp.
      dbus-daemon --session --fork --address="unix:path=$XDG_RUNTIME_DIR/bus" --print-address=3 --print-pid=4 \
        3>"$XDG_RUNTIME_DIR/bus-address" 4>"$XDG_RUNTIME_DIR/bus-pid"
      DBUS_SESSION_BUS_ADDRESS=$(<"$XDG_RUNTIME_DIR/bus-address")
      export DBUS_SESSION_BUS_ADDRESS
      bus_pid=$(<"$XDG_RUNTIME_DIR/bus-pid")
      # What a program started beside the session needs to reach it: KEY=VALUE lines.
      for name in DISPLAY DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR XDG_CONFIG_DIRS XDG_DATA_DIRS \
        XDG_MENU_PREFIX XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_SESSION_TYPE LANG LOCALE_ARCHIVE \
        LIBGL_ALWAYS_SOFTWARE GALLIUM_DRIVER PATH; do
        printf '%s=%s\n' "$name" "''${!name}"
      done >"$XDG_RUNTIME_DIR/session.env"

      ${lib.optionalString (cfg.hooks.keyring != null) ''
        # P2 hook: unlock the keyring before any application asks for a secret.
        ${cfg.hooks.keyring}
      ''}
      ${lib.optionalString (cfg.hooks.sessionEnd != null) ''
        # P2 hook: the warnings before the session's end (notify-send), detached.
        ${cfg.hooks.sessionEnd} &
      ''}

      trap stop TERM INT
      xfce4-session &
      session_pid=$!
      status=0
      wait "$session_pid" || status=$?
      if ! kill -0 "$xorg_pid" 2>/dev/null; then
        echo "windbreak-desktop-session: X exited" >&2
        exit 1
      fi
      exit "$status"
    '';
  };
in
{
  imports = [ ../device/options.nix ];

  options.windbreak.desktop = {
    enable = lib.mkEnableOption "the Xfce desktop on Xorg's dummy driver";
    name = lib.mkOption {
      type = lib.types.str;
      default = "xfce";
      readOnly = true;
      description = "The desktop environment.";
    };
    sessionCommand = lib.mkOption {
      type = lib.types.path;
      default = "${session}/bin/windbreak-desktop-session";
      readOnly = true;
      description = ''
        The one entry point: starts X, the session bus and Xfce for uid 1000 and returns when the
        session ends. It reads HOME, and RUNTIME_DIRECTORY (or XDG_RUNTIME_DIR) for its files.
      '';
    };
    logoutCommand = lib.mkOption {
      type = lib.types.path;
      default = "${logout}/bin/windbreak-desktop-logout";
      readOnly = true;
      description = ''
        Asks Xfce to log out without a prompt, run as uid 1000 while the session runs. Programs
        that speak X session management (XSMP) are asked to quit and may show their own "save?"
        dialog; others are left to the stop sequence's SIGTERM. Unsaved documents are not saved
        by Xfce: LibreOffice keeps a recovery copy in the home and offers it at the next start.
      '';
    };
    launchers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "thunar.desktop" ];
      description = "Desktop file IDs pinned to the panel, in order, after the Start menu.";
    };
    favorites = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = cfg.launchers;
      defaultText = lib.literalExpression "config.windbreak.desktop.launchers";
      description = "Desktop file IDs in the Start menu's favourites.";
    };
    hiddenLaunchers = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = "Further desktop files to hide from every menu, as store paths.";
    };
    iconOverrides = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          source = lib.mkOption { type = lib.types.path; description = "The package's desktop file."; };
          icon = lib.mkOption { type = lib.types.str; description = "The icon name to show instead."; };
        };
      });
      default = { };
      description = "Desktop file IDs shown with another icon, in the menu and on the panel.";
    };
    homeDefaults = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      description = "Files copied into the home at session start when absent: path relative to the home, and the source.";
    };
    autostart = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
      description = "Autostart entries: file name without .desktop, and its content.";
    };
    hooks = {
      keyring = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "P2: a program run in the session after the bus is up and before Xfce starts (keyring unlock).";
      };
      sessionEnd = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "P2: the session-end warning program, started detached (it uses notify-send).";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !config.services.displayManager.enable && !config.services.xserver.displayManager.lightdm.enable;
        message = "The streamed desktop has no display manager and no login screen.";
      }
      {
        assertion = !config.services.xserver.desktopManager.xfce.enable;
        message = "windbreak.desktop starts Xfce itself; do not enable the NixOS Xfce module.";
      }
      {
        assertion = cfg.launchers != [ ];
        message = "windbreak.desktop.launchers is empty: the panel would have no pinned applications.";
      }
    ];

    environment.systemPackages = [ session logout xfce4-settings xdg-utils ] ++ (with pkgs; [
      xfce4-session
      xfwm4
      xfce4-panel
      xfce4-whiskermenu-plugin
      xfdesktop
      xfce4-notifyd
      garcon
      libxfce4ui
      xfce4-exo
      mousepad
      ristretto
      libnotify
      desktop-file-utils
      shared-mime-info
      adwaita-icon-theme
      hicolor-icon-theme
      gnome-themes-extra
      xset
    ]);

    programs.xfconf.enable = true;
    programs.thunar.enable = true; # no plugins: no volume manager, no archive or terminal actions
    programs.dconf.enable = true;
    environment.pathsToLink = [ "/share/xfce4" "/lib/xfce4" ];

    xdg.icons.enable = true;
    xdg.mime.enable = true;

    # Software rendering for every client (llvmpipe), and fonts whose metrics match Office's.
    hardware.graphics.enable = true;
    fonts.packages = with pkgs; [ dejavu_fonts liberation_ttf carlito caladea ];
    fonts.fontconfig.defaultFonts.sansSerif = [ "DejaVu Sans" ];

    # A streamed desktop never blanks, locks, suspends or hibernates; nothing here asks it to.
    powerManagement.enable = false;
    services.logind.settings.Login = {
      HandlePowerKey = "ignore";
      HandleSuspendKey = "ignore";
      HandleHibernateKey = "ignore";
      HandleLidSwitch = "ignore";
      HandleLidSwitchExternalPower = "ignore";
      HandleLidSwitchDocked = "ignore";
      IdleAction = "ignore";
    };
    systemd.sleep.settings.Sleep = {
      AllowSuspend = "no";
      AllowHibernation = "no";
      AllowHybridSleep = "no";
      AllowSuspendThenHibernate = "no";
    };

    # The X server compiles keymaps into /var/lib/xkb; the system is read-only for the session.
    systemd.tmpfiles.rules = [ "L+ /var/lib/xkb - - - - /tmp/xkb" ];

    # The W0 placeholder is replaced by the session (P2 owns this unit and moves these lines).
    systemd.services.windbreak-desktop = lib.mkIf config.windbreak.session.enable {
      description = lib.mkForce "windbreak desktop: Xorg on the dummy driver and Xfce";
      serviceConfig = {
        ExecStart = lib.mkForce cfg.sessionCommand;
        RuntimeDirectory = "windbreak-desktop";
        RuntimeDirectoryMode = "0700";
      };
    };
  };
}
