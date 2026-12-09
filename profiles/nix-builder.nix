{ config, lib, modulesPath, pkgs, ... }:

let
  # Reuse the locked nixpkgs default; do not duplicate the cache's public key.
  defaultTrustedPublicKeys = (lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [ ];
  }).config.nix.settings.trusted-public-keys;
in
{
  imports = [ "${modulesPath}/virtualisation/incus-virtual-machine.nix" ];

  # Infrastructure supplies a 40 GiB root and a separate 260 GiB cache volume.
  # The bootstrap copies and verifies the running closure on the latter before
  # the first rebuild. Stage 1 must mount it before using the store's init path.
  fileSystems."/nix" = {
    device = "/dev/disk/by-label/nix";
    fsType = "ext4";
    neededForBoot = true;
  };

  networking.hostName = "nix-builder";
  networking.useNetworkd = true;
  networking.useDHCP = true;
  virtualisation.incus.agent.enable = true;
  services.openssh.enable = false;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ ];
    allowedUDPPorts = [ ];
  };

  nix.enable = true;
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    sandbox = true;
    substituters = lib.mkForce [ "https://cache.nixos.org" ];
    trusted-public-keys = lib.mkForce defaultTrustedPublicKeys;
    require-sigs = true;
    trusted-users = lib.mkForce [ "root" ];
    system-features = lib.mkForce [
      "nixos-test"
      "benchmark"
      "big-parallel"
      "kvm"
    ];
  };

  users.allowNoPasswordLogin = true;
  users.mutableUsers = false;
  users.groups.kvm = { };
  users.users.builder = {
    isNormalUser = true;
    uid = 1000;
    extraGroups = [ "kvm" ];
    home = "/home/builder";
    createHome = true;
  };
  # systemd's 50-udev-default.rules defaults KVM to 0666. Sandboxed builds
  # run as nixbld users, which deliberately have no supplementary groups.
  services.udev.extraRules = ''
    KERNEL=="kvm", GROUP="kvm", MODE="0666"
  '';

  assertions = [
    {
      assertion =
        lib.hasInfix ''KERNEL=="kvm", GROUP="kvm", MODE="0666"'' config.services.udev.extraRules
        && !lib.hasInfix ''KERNEL=="kvm", GROUP="kvm", MODE="0660"'' config.services.udev.extraRules;
      message = "Sandboxed nixbld users require world-accessible /dev/kvm for VM tests.";
    }
    {
      assertion =
        config.fileSystems."/".device == "/dev/disk/by-label/nixos"
        && config.fileSystems."/".fsType == "ext4"
        && config.fileSystems."/boot".device == "/dev/disk/by-label/ESP"
        && config.fileSystems."/boot".fsType == "vfat";
      message = "The builder must use the stock Incus root and ESP mounts.";
    }
    {
      assertion = config.boot.loader.systemd-boot.enable;
      message = "The builder must boot through systemd-boot.";
    }
    {
      assertion =
        config.fileSystems."/nix".device == "/dev/disk/by-label/nix"
        && config.fileSystems."/nix".fsType == "ext4"
        && config.fileSystems."/nix".neededForBoot;
      message = "The populated /nix volume must be ext4 and mounted in stage 1.";
    }
    {
      assertion = !config.services.openssh.enable;
      message = "The builder must not enable SSH.";
    }
    {
      assertion = config.virtualisation.incus.agent.enable;
      message = "The builder requires the Incus agent for administration.";
    }
    {
      assertion = config.nix.settings.substituters == [ "https://cache.nixos.org" ];
      message = "The builder may substitute only from cache.nixos.org.";
    }
    {
      assertion = config.nix.settings.trusted-public-keys == defaultTrustedPublicKeys;
      message = "The builder trusts only the cache.nixos.org public key.";
    }
    {
      assertion = config.nix.settings.require-sigs;
      message = "The builder requires signed substitutes.";
    }
    {
      assertion = config.nix.settings.trusted-users == [ "root" ];
      message = "Only root is a trusted Nix user.";
    }
    {
      assertion =
        config.networking.firewall.enable
        && config.networking.firewall.allowedTCPPorts == [ ]
        && config.networking.firewall.allowedUDPPorts == [ ];
      message = "The builder firewall must allow no inbound TCP or UDP ports.";
    }
  ];

  environment.systemPackages = [ pkgs.git ];
  system.stateVersion = "26.11";
}
