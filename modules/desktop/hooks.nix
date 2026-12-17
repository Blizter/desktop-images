# What the session runs around Xfce (imported by xfce.nix): the keyring that opens without a
# password prompt, and the warnings before the session's end. Both are the container's
# (work/windbreak-keyring, work/windbreak-session-end), on gnome-keyring and xfce4-notifyd.
{ config, lib, pkgs, ... }:

let
  cfg = config.windbreak.desktop;

  # gnome-keyring-daemon --login reads all of stdin as the login password, creates the login
  # keyring with it when there is none, and unlocks it (gnome-keyring-daemon(1)). The password is
  # derived from the operator's key file (SHAKE-256, hex): the user never types or sees it. Without
  # the file nothing is started and the keyring asks, as it always has.
  keyring = pkgs.writeShellApplication {
    name = "windbreak-keyring";
    runtimeInputs = with pkgs; [ coreutils dbus gawk gnome-keyring python3 ];
    text = ''
      key_file=/run/windbreak/keyring/key
      [ -r "$key_file" ] || exit 0
      if [ ! -s "$key_file" ]; then
        echo "windbreak-keyring: $key_file is empty" >&2
        exit 1
      fi
      password=$(python3 -c 'import hashlib, sys; print(hashlib.shake_256(open(sys.argv[1], "rb").read()).hexdigest(32))' "$key_file")
      # In the foreground of a background job, so that its pid is known and the stop sequence
      # can spare it until the applications have closed. The password goes in on stdin.
      log="''${XDG_RUNTIME_DIR:?}/keyring.log"
      printf '%s' "$password" | gnome-keyring-daemon --foreground --components=secrets --login >"$log" 2>&1 &
      echo $! >>"''${WINDBREAK_KEEP_PIDS:?}"
      # After --login the daemon waits for --start, which initialises its components (the secret
      # service) and exports its environment; it connects through the daemon's control socket.
      for _ in $(seq 100); do
        [ -S "$XDG_RUNTIME_DIR/keyring/control" ] && break
        sleep 0.1
      done
      gnome-keyring-daemon --start --components=secrets >>"$log" 2>&1
      # Xfce starts once the daemon holds its name: a request before that would D-Bus-activate a
      # second daemon, without the password, which asks for one.
      for _ in $(seq 100); do
        if [ "$(dbus-send --session --print-reply=literal --dest=org.freedesktop.DBus /org/freedesktop/DBus \
          org.freedesktop.DBus.NameHasOwner string:org.freedesktop.secrets | awk '{ print $NF }')" = true ]; then
          exit 0
        fi
        sleep 0.1
      done
      echo "windbreak-keyring: the secret service did not start; the daemon said:" >&2
      cat "$log" >&2
      exit 1
    '';
  };

  # 10 and 1 minute before WINDBREAK_SESSION_END (RFC 3339, set by the operator), a notification
  # that stays until dismissed. Without the variable there is nothing to do.
  sessionEnd = pkgs.writeShellApplication {
    name = "windbreak-session-end";
    runtimeInputs = with pkgs; [ coreutils systemd ];
    text = ''
      [ -n "''${WINDBREAK_SESSION_END:-}" ] || exit 0
      end=$(date -d "$WINDBREAK_SESSION_END" +%s) || exit 1
      for minutes in 10 1; do
        wait=$((end - minutes * 60 - $(date +%s)))
        [ "$wait" -ge 0 ] || continue
        sleep "$wait"
        unit=minutes
        [ "$minutes" -eq 1 ] && unit=minute
        busctl --user call org.freedesktop.Notifications /org/freedesktop/Notifications \
          org.freedesktop.Notifications Notify 'susssasa{sv}i' Desktop 0 dialog-warning \
          "This desktop closes in $minutes $unit" \
          "Save your work now. What you saved in your home folder is kept: afterwards, start a new desktop from the portal." \
          0 1 urgency y 2 0 >/dev/null
      done
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    windbreak.desktop.hooks.keyring = lib.mkDefault "${keyring}/bin/windbreak-keyring";
    windbreak.desktop.hooks.sessionEnd = lib.mkDefault "${sessionEnd}/bin/windbreak-session-end";
    # Electron (Element) and the other libsecret clients find the service on the session bus.
    environment.systemPackages = [ pkgs.gnome-keyring ];
    # The package's own autostart entries would run its capability wrapper (not in this image) to
    # start the daemon again: the hook does it, once, with the password.
    windbreak.desktop.autostart = lib.genAttrs [ "gnome-keyring-pkcs11" "gnome-keyring-secrets" "gnome-keyring-ssh" ] (_: ''
      [Desktop Entry]
      Type=Application
      Hidden=true
    '');
  };
}
