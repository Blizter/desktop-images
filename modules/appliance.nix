{ config, lib, modulesPath, pkgs, ... }:

{
  imports = [ "${modulesPath}/profiles/minimal.nix" ];

  options.windbreak.policy = {
    deniedExecutables = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "curl"
        "wget"
        "nc"
        "ncat"
        "socat"
        "ssh"
        "scp"
        "sftp"
        "busybox"
        "sudo"
        "nix"
        "telnet"
        "ftp"
        "rsync"
        "git"
        "smbclient"
        "rpcclient"
        "openssl"
      ];
      description = "Executable names forbidden in the final image closure.";
    };
    allowedExecutables = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "systemd-pull"
        "systemd-journal-upload"
      ];
      description = "Reviewed exceptions to deniedExecutables.";
    };
  };

  config = {
    nix.enable = false;
    system.switch.enable = false;
    services.openssh.enable = false;
    virtualisation.incus.agent.enable = false;
    security.sudo.enable = false;
    security.sudo-rs.enable = false;

    users.allowNoPasswordLogin = true;

    # NixOS's normal core environment includes curl, netcat and the OpenSSH
    # client even when their services are disabled. Keep the base tools minus
    # those network clients; the image's runtime services carry their own paths.
    environment.corePackages = lib.mkForce (with pkgs; [
      acl
      attr
      bashInteractive
      bind
      bzip2
      coreutils-full
      cpio
      diffutils
      findutils
      gawk
      getconf
      getent
      glibc
      gnugrep
      gnupatch
      gnused
      gnutar
      gzip
      hostname-debian
      iproute2
      iputils
      less
      libcap
      mkpasswd
      ncurses
      procps
      shadow
      time
      util-linux
      which
      xz
      zstd
    ]);

    networking.useDHCP = false;
    networking.useNetworkd = true;
    systemd.network.enable = true;
    services.resolved.enable = true;
    # No name-service listeners on the session network: without these, systemd-resolved answers
    # LLMNR (5355) and mDNS (5353) on every interface.
    services.resolved.settings.Resolve = {
      LLMNR = "no";
      MulticastDNS = "no";
      # No public resolvers built into systemd (1.1.1.1, 8.8.8.8, ...): only what the operator gives.
      FallbackDNS = [ ];
    };
    networking.firewall.allowedTCPPorts = [
      8443
      8444
    ];
    networking.firewall.allowedUDPPorts = [ 8443 ];

    systemd.services = {
      "getty@tty1".enable = false;
      "serial-getty@ttyS0".enable = false;
      "serial-getty@hvc0".enable = false;
      "autovt@".enable = false;
    };

    assertions = [
      {
        assertion = !config.services.openssh.enable;
        message = "The desktop appliance must not enable sshd.";
      }
      {
        assertion = !config.nix.enable;
        message = "The desktop appliance must not enable Nix.";
      }
      {
        assertion = !config.virtualisation.incus.agent.enable;
        message = "The desktop appliance must not enable the Incus agent.";
      }
      {
        assertion = !config.security.sudo.enable && !config.security.sudo-rs.enable;
        message = "The desktop appliance must not enable sudo.";
      }
      {
        assertion =
          !config.systemd.services."getty@tty1".enable
          && !config.systemd.services."serial-getty@ttyS0".enable
          && !config.systemd.services."serial-getty@hvc0".enable
          && !config.systemd.services."autovt@".enable;
        message = "The desktop appliance must not start a console getty.";
      }
      {
        assertion = !(lib.any (user: user.uid == 1000) (lib.attrValues config.users.users));
        message = "uid 1000 is created by windbreak-identity, not declared in the image.";
      }
      {
        assertion = !(lib.any
          (package: lib.elem (package.pname or package.name) [
            "busybox"
            "curl"
            "libressl"
            "nix"
            "openssh"
            "sudo"
          ])
          config.environment.systemPackages);
        message = "The system path contains a forbidden network or privilege tool.";
      }
    ];
  };
}
