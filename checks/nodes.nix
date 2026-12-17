# A test VM that boots profiles/office.nix the way the operator starts a session: a settings disc
# in windbreak's format and a second disk labelled by serial `incus_home`. Shared by the desktop
# and session tests. Returns `persistentHome: nixosModule`.
#
# Test-only additions (none is in the image): a stand-in identity provider on https://localhost:9443
# (Kyber fetches the realm's keys over https when it starts, and the session ends if it cannot),
# the tools the scripts drive the session with, and the session-end time the unit hands the hook.
{ self, pkgs }:

let
  inherit (import ./fixtures.nix { inherit pkgs; }) mkSeed mkNetwork defaultNetwork idp idpServer;

  sessionEnv = ''
    HOME=/home/user
    KYBER_OIDC_ISSUER=https://localhost:9443/realms/test
    KYBER_OIDC_CLIENT_ID=windbreak-desktop
    KYBER_OIDC_ALLOWED_IDENTIFIERS=test-subject
    KYBER_TLS_CERT=/run/kyber-tls/tls.crt
    KYBER_TLS_KEY=/run/kyber-tls/tls.key
    WINDBREAK_SESSION_END=2099-01-01T00:00:00Z
  '';
  seed = mkSeed "windbreak-office-seed" sessionEnv defaultNetwork;
  # A settings disc with more variables in session.env (test-only: debug logging, a data-plane port).
  seedWithEnv = name: extra: network: mkSeed name (sessionEnv + extra) network;
  # For the test with a second VM: the settings disc's address on the test driver's own network
  # (QEMU's user-mode network, which has the MAC the disc matches), so the vlan between the VMs is untouched.
  seedUserNet = mkSeed "windbreak-office-seed-usernet" sessionEnv (mkNetwork {
    address = "10.0.2.15/24";
    gateway = "10.0.2.2";
    dns = "10.0.2.3";
  });

  # A sparse 2 GiB home: LibreOffice's and Firefox's profiles do not fit the contract test's 16 MiB.
  home = pkgs.runCommand "windbreak-office-empty-home" { } ''
    truncate -s 2G $out
  '';
in
rec {
  inherit seed seedUserNet seedWithEnv mkNetwork defaultNetwork sessionEnv idp;
  mkNode = persistentHome: mkNodeWith { inherit persistentHome; seedDisc = seed; };
  mkNodeWith = { persistentHome, seedDisc, cores ? 4, memory ? 6144, withIdp ? true, homeImage ? home }: {
    imports = with self.nixosModules; [
      appliance
      session
      image-incus-vm
      desktop-xfce
      kyber
      device-laptop
      apps-office
      ../profiles/office.nix
    ];
    virtualisation.graphics = false;
    virtualisation.qemu.forceAccel = pkgs.lib.mkForce true;
    virtualisation.memorySize = memory;
    virtualisation.cores = cores;
    virtualisation.qemu.options = [
      "-device virtio-scsi-pci,id=scsi0"
      (if persistentHome
        # A writable home that outlives a power-off: the test creates the file before the first boot.
        then "-drive file=$(dirname $NIX_DISK_IMAGE)/home.raw,if=none,id=home,format=raw"
        else "-drive file=${homeImage},if=none,id=home,format=raw,snapshot=on")
      "-device scsi-hd,drive=home,serial=incus_home,bus=scsi0.0"
      "-drive file=${seedDisc}/seed.iso,if=none,id=seed,media=cdrom,readonly=on,format=raw"
      "-device scsi-cd,drive=seed,bus=scsi0.0"
    ];

    security.pki.certificateFiles = [ "${idp}/ca.crt" ];
    systemd.services.windbreak-test-idp = {
      description = "Test stand-in for the realm's identity provider";
      wantedBy = if withIdp then [ "multi-user.target" ] else [ ];
      before = [ "windbreak-desktop.service" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${idpServer} ${idp}";
      # Ready when it answers: Kyber fetches the realm's keys at its own start and exits if it cannot.
      serviceConfig.ExecStartPost = pkgs.writeShellScript "windbreak-test-idp-ready" ''
        for _ in $(seq 100); do
          ${pkgs.python3}/bin/python3 -c "import socket; socket.create_connection(('127.0.0.1', 9443), 1)" 2>/dev/null && exit 0
          sleep 0.1
        done
        exit 1
      '';
    };

    # What the home held when the desktop was about to start: the orderly-stop marker of the last
    # session (the desktop removes it at its own start).
    systemd.services.windbreak-test-marker = {
      description = "Test: copy the orderly-stop marker aside before the desktop starts";
      wantedBy = [ "multi-user.target" ];
      requires = [ "windbreak-home.service" ];
      after = [ "windbreak-home.service" ];
      before = [ "windbreak-desktop.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = pkgs.writeShellScript "windbreak-test-marker" ''
          if [ -e /home/user/.local/state/windbreak/clean-stop ]; then
            cp /home/user/.local/state/windbreak/clean-stop /run/clean-stop-at-boot
          fi
          if [ -e /home/user/.local/state/windbreak/last-stop.log ]; then
            cp /home/user/.local/state/windbreak/last-stop.log /run/last-stop-at-boot
          fi
        '';
      };
    };

    # Test tools only; none of them is in the image.
    environment.systemPackages = with pkgs; [
      xdotool
      wmctrl
      xwd
      xdpyinfo
      xwininfo
      xprop
      xclip
      openssl
      (writeShellScriptBin "fetch" ''
        # curl stand-in (the appliance forbids curl in the system path):
        #   fetch [-X METHOD] [-o FILE] [-H 'Name: value'] [-u user:pass] URL
        # Prints the HTTP status, then (without -o) the first 200 bytes of the body. Certificates
        # are not verified (the test compares them itself).
        exec ${python3}/bin/python3 - "$@" <<'PY'
        import base64, ssl, sys, urllib.error, urllib.request
        args, out, headers, method = sys.argv[1:], None, {}, None
        url = args.pop()
        while args:
            flag = args.pop(0)
            if flag == "-o":
                out = args.pop(0)
            elif flag == "-X":
                method = args.pop(0)
            elif flag == "-H":
                name, _, value = args.pop(0).partition(": ")
                headers[name] = value
            elif flag == "-u":
                headers["Authorization"] = "Basic " + base64.b64encode(args.pop(0).encode()).decode()
        context = ssl.create_default_context()
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=headers, method=method, data=b"" if method == "POST" else None), context=context, timeout=20) as answer:
                status, body = answer.status, answer.read()
        except urllib.error.HTTPError as error:
            status, body = error.code, error.read()
        if out:
            open(out, "wb").write(body)
        print(status)
        if not out:
            print(body[:200].decode(errors="replace"))
        PY
      '')
      libsecret
      pulseaudio
      (writeShellScriptBin "as-desktop-unit" ''
        # Like as-desktop, but the program first joins the desktop unit's cgroup, as a program started
        # from the panel is in it: the stop sequence must find it there.
        echo $$ >/sys/fs/cgroup/system.slice/windbreak-desktop.service/cgroup.procs
        exec as-desktop "$@"
      '')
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
}
