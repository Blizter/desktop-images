# Streaming (design 2.1, 3.1): Kyber's controller beside the Xfce session, PulseAudio's null sink
# for it to capture, and the session agent the operator polls. They run inside the
# `windbreak-desktop` unit, as `windbreak.desktop.hooks.services` of the desktop module, so the
# stop sequence closes the applications first and these after. The settings are the container's
# (work/start-desktop): everything that matters for the enclave is written out, as Kyber's
# defaults are open (basic logins, JWTs signed with a published development key, a second viewer,
# a clipboard both ways).
{ config, lib, pkgs, ... }:

let
  cfg = config.windbreak.kyber;

  # Sound goes to a null sink; Kyber captures its monitor. At 48 kHz, Opus's own rate: from
  # PulseAudio's default 44.1 kHz, Kyber's resampler ends up handing the encoder a short frame,
  # and the sound stops for the rest of the connection (work/start-desktop).
  audio = pkgs.writeShellScript "windbreak-audio" ''
    exec ${pkgs.pulseaudio}/bin/pulseaudio --daemonize=no --exit-idle-time=-1 --realtime=no \
      --high-priority=no --disallow-module-loading -n --load=module-native-protocol-unix \
      --load="module-null-sink sink_name=desktop rate=48000 sink_properties=device.description=Desktop"
  '';

  ports = cfg.dataplanePorts;
  # The operator gives every exposed session its own UDP port for the stream (windbreak's
  # --stream-ports, vms.go: KYBER_DATAPLANE_PORT, written with the TLS pair). Kyber listens on it, so the
  # firewall must accept exactly that port. Debian's VM image has no firewall at all (the network
  # fence is outside the VM); this image keeps one and opens the one port.
  dataplaneFirewall = pkgs.writeShellScript "windbreak-dataplane-port" ''
    set -eu
    port=$(${pkgs.gnused}/bin/sed -n 's/^KYBER_DATAPLANE_PORT=//p' /etc/windbreak/session.env | ${pkgs.coreutils}/bin/tail -n 1)
    [ -n "$port" ] || { echo "windbreak-dataplane-port: no KYBER_DATAPLANE_PORT: the stream stays on UDP 8443"; exit 0; }
    case $port in
      "" | *[!0-9]* | 0* | ??????*) echo "windbreak-dataplane-port: KYBER_DATAPLANE_PORT is not a port number (1 to 5 digits): $port" >&2; exit 1 ;;
    esac
    if [ "$port" -ne 8443 ] && { [ "$port" -lt ${toString ports.from} ] || [ "$port" -gt ${toString ports.to} ]; }; then
      echo "windbreak-dataplane-port: UDP port $port is outside ${toString ports.from}-${toString ports.to}" >&2
      exit 1
    fi
    [ "$port" -ne 8443 ] || exit 0
    iptables=${pkgs.iptables}/bin/iptables
    $iptables -w -C nixos-fw -p udp --dport "$port" -j nixos-fw-accept 2>/dev/null \
      || $iptables -w -I nixos-fw 1 -p udp --dport "$port" -j nixos-fw-accept
    echo "windbreak-dataplane-port: UDP $port accepted"
  '';

  tomlBool = value: if value then "true" else "false";

  # Environment, set by windbreak's Kyber backend (work/start-desktop lists them):
  #   KYBER_OIDC_ISSUER, KYBER_OIDC_CLIENT_ID, KYBER_OIDC_ALLOWED_IDENTIFIERS (required),
  #   KYBER_OIDC_AUDIENCE, KYBER_PORT (default 8443), KYBER_DATAPLANE_PORT,
  #   KYBER_TLS_CERT and KYBER_TLS_KEY (default /run/kyber-tls/tls.{crt,key}, as the seed writes them).
  start = pkgs.writeShellApplication {
    name = "windbreak-kyber";
    runtimeInputs = with pkgs; [ coreutils pulseaudio ];
    text = ''
      need() {
        if [ -z "''${!1:-}" ]; then
          echo "windbreak-kyber: $1 is required''${2:+: $2}" >&2
          exit 1
        fi
      }
      need KYBER_OIDC_ISSUER
      need KYBER_OIDC_CLIENT_ID
      need KYBER_OIDC_ALLOWED_IDENTIFIERS "an empty list lets any user of the realm in"

      # TOML strings and string lists from environment values.
      quote() {
        local v=''${1//\\/\\\\}
        printf '"%s"' "''${v//\"/\\\"}"
      }
      quote_list() {
        local out="" id ids
        IFS=, read -ra ids <<<"$1"
        for id in "''${ids[@]}"; do
          id=''${id//[[:space:]]/}
          if [ -n "$id" ]; then out+="''${out:+, }$(quote "$id")"; fi
        done
        printf '[%s]' "$out"
      }

      # Checked after parsing, not just set: "," or " " passes need() and would render [].
      allowed=$(quote_list "$KYBER_OIDC_ALLOWED_IDENTIFIERS")
      if [ "$allowed" = "[]" ]; then
        echo "windbreak-kyber: KYBER_OIDC_ALLOWED_IDENTIFIERS holds no identifier: an empty list lets any user of the realm in" >&2
        exit 1
      fi
      port=''${KYBER_PORT:-8443}
      case $port in
      *[!0-9]*) echo "windbreak-kyber: KYBER_PORT must be a port number" >&2; exit 1 ;;
      esac
      case ''${KYBER_DATAPLANE_PORT:-} in
      "") dataplane="" ;;
      *[!0-9]* | 0*) echo "windbreak-kyber: KYBER_DATAPLANE_PORT must be a port number" >&2; exit 1 ;;
      *)
        if [ "$KYBER_DATAPLANE_PORT" -ne 8443 ] && { [ "$KYBER_DATAPLANE_PORT" -lt ${toString ports.from} ] || [ "$KYBER_DATAPLANE_PORT" -gt ${toString ports.to} ]; }; then
          echo "windbreak-kyber: KYBER_DATAPLANE_PORT is outside ${toString ports.from}-${toString ports.to}, which the firewall opens" >&2
          exit 1
        fi
        dataplane="dataplane_port = $KYBER_DATAPLANE_PORT" ;;
      esac
      tls_cert=''${KYBER_TLS_CERT:-/run/kyber-tls/tls.crt}
      tls_key=''${KYBER_TLS_KEY:-/run/kyber-tls/tls.key}
      for file in "$tls_cert" "$tls_key"; do
        [ -r "$file" ] || { echo "windbreak-kyber: cannot read $file (the operator's TLS pair)" >&2; exit 1; }
      done

      umask 077 # the config names the realm and the allowed subject: the file is 600, its directory 700
      mkdir -p /tmp/kyber
      chmod 700 /tmp/kyber
      config=/tmp/kyber/kyber_config.toml
      cat >"$config" <<EOF
      [kyavserver]
      encoder = "${cfg.encoder}"
      grab_backend = "${cfg.grabBackend}"

      [kycontroller]
      port = $port
      $dataplane
      listen_mode = "ipv4"
      tls_cert = $(quote "$tls_cert")
      tls_key = $(quote "$tls_key")
      webclient = "${cfg.package}/share/kyber/webclient"
      multi_client = ${tomlBool cfg.multiClient}
      tray = false

      [kycontroller.security]
      trusted_origins = []
      same_site = true

      [kycontroller.auth.basic]
      enabled = ${tomlBool cfg.basicAuth}

      [kycontroller.auth.jwt]
      enabled = ${tomlBool cfg.jwtAuth}

      [kycontroller.auth.oidc]
      enabled = true
      issuer = $(quote "$KYBER_OIDC_ISSUER")
      client_id = $(quote "$KYBER_OIDC_CLIENT_ID")
      audience = $(quote "''${KYBER_OIDC_AUDIENCE:-$KYBER_OIDC_CLIENT_ID}")
      identity_claim = "sub"
      allowed_identifiers = $allowed

      [kynputserver]
      clipboard_allow_copy = ${tomlBool cfg.clipboardCopy}
      clipboard_allow_paste = ${tomlBool cfg.clipboardPaste}
      unicode_input = ${tomlBool cfg.unicodeInput}
      EOF

      # kyavserver (started by kycontroller's watchdog) needs the sound server and the X display.
      for _ in $(seq 100); do
        if pactl info >/dev/null 2>&1; then break; fi
        sleep 0.1
      done
      pactl info >/dev/null
      exec ${cfg.package}/bin/kycontroller -c "$config"
    '';
  };

  # The session agent (windbreak's docs/desktop-contract.md): who is connected, and the X
  # server's idle time, on port 8444.
  python = pkgs.python3;
  agentScript = pkgs.runCommand "windbreak-session-agent" { } ''
    install -D -m755 ${../pkgs/windbreak-session/session-agent} $out/bin/windbreak-session-agent
    substituteInPlace $out/bin/windbreak-session-agent \
      --replace-fail '#!/usr/bin/python3' '#!${python}/bin/python3'
  '';
  agent = pkgs.writeShellScript "windbreak-agent" ''
    export PATH=${lib.makeBinPath [ pkgs.xprintidle ]}
    exec ${agentScript}/bin/windbreak-session-agent
  '';

  guard = description: lib.mkOption {
    type = lib.types.bool;
    default = false;
    readOnly = true;
    inherit description;
  };
in
{
  options.windbreak.kyber = {
    enable = lib.mkEnableOption "Kyber streaming, PulseAudio's null sink and the session agent in the desktop session";
    package = lib.mkOption {
      type = lib.types.package;
      description = "The Kyber package (pkgs/kyber).";
    };
    dataplanePorts = {
      from = lib.mkOption {
        type = lib.types.port;
        default = 20000;
        description = "First UDP port the operator may give a session's stream (windbreak's --stream-ports).";
      };
      to = lib.mkOption {
        type = lib.types.port;
        default = 20999;
        description = "Last of them. The image opens the one port a session is given, and refuses one outside the range.";
      };
    };
    encoder = lib.mkOption {
      type = lib.types.enum [ "x264" ];
      default = "x264";
      description = "Software encoding: the session hosts have no GPU.";
    };
    grabBackend = lib.mkOption {
      type = lib.types.enum [ "xcb" ];
      default = "xcb";
      description = "Screen capture: an XSHM GetImage of the X root window. Comes with the X11 desktop.";
    };
    # The enclave's guardrails: fixed, so that a second definition fails the evaluation.
    multiClient = guard "A second viewer: refused (the session has one seat).";
    basicAuth = guard "Kyber's own username and password logins: off, OIDC only.";
    jwtAuth = guard "Kyber's JWT backend (a published development key signs its tokens): off.";
    clipboardCopy = guard "Clipboard from the desktop to the viewer: off.";
    clipboardPaste = guard "Clipboard from the viewer to the desktop: off.";
    unicodeInput = lib.mkOption {
      type = lib.types.bool;
      default = true;
      readOnly = true;
      description = ''
        Characters no key of the desktop's layout makes (a soft keyboard's accents and emoji),
        typed through a brief change of the X keymap (kynput-xtest-input.patch): on. At most
        128 at once and 64 a second; the web client also refuses more than 128 per action.
        Typed text, like a hardware keyboard's: the clipboard stays off.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.windbreak.desktop.enable && config.windbreak.session.enable;
        message = "windbreak.kyber runs inside the desktop session: enable windbreak.session and windbreak.desktop.";
      }
    ];

    systemd.services.windbreak-dataplane-port = {
      description = "Open the UDP port the operator gave this session's stream";
      after = [ "windbreak-seed.service" "firewall.service" ];
      requires = [ "windbreak-seed.service" ];
      wants = [ "firewall.service" ];
      before = [ "windbreak-desktop.service" ];
      wantedBy = [ "windbreak-desktop.service" ];
      unitConfig.ConditionPathExists = "/etc/windbreak/session.env";
      # A refused port powers the VM off, as a missing TLS pair does: the operator sees it gone at once.
      unitConfig.FailureAction = "poweroff";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = dataplaneFirewall;
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
    };
    # No port is no stream: a refused port powers the VM off.
    systemd.services.windbreak-desktop = {
      requires = [ "windbreak-dataplane-port.service" ];
      after = [ "windbreak-dataplane-port.service" ];
    };

    # The agent is its own unit on a socket systemd holds: a user process cannot take port 8444 while the
    # agent restarts (or after it was killed), and it is another uid, so the session's user cannot kill or
    # debug it. It reaches X through an `xhost` grant the desktop makes for it.
    users.users.windbreak-agent = {
      isSystemUser = true;
      group = "windbreak-agent";
    };
    users.groups.windbreak-agent = { };
    windbreak.desktop.xUsers = [ "windbreak-agent" ];
    systemd.sockets.windbreak-agent = {
      description = "The session agent's port, held by systemd";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "8444" ];
    };
    systemd.services.windbreak-agent = {
      description = "The session agent: who is connected, and since when they gave no input";
      requires = [ "windbreak-agent.socket" ];
      after = [ "windbreak-agent.socket" ];
      serviceConfig = {
        User = "windbreak-agent";
        Group = "windbreak-agent";
        ExecStart = agent;
        Environment = "DISPLAY=:0";
        Restart = "always";
        RestartSec = "1s";
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
      };
    };

    windbreak.desktop.hooks.services = [
      {
        name = "audio";
        command = audio;
      }
      {
        name = "kyber";
        command = "${start}/bin/windbreak-kyber";
      }
    ];
  };
}
