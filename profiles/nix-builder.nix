{ lib, modulesPath, pkgs, ... }:

{
  imports = [
    "${modulesPath}/profiles/minimal.nix"
    "${modulesPath}/profiles/qemu-guest.nix"
  ];

  # Infrastructure supplies one 300 GiB virtio root disk labelled nixos. The
  # persistent /nix/store on this ext4 filesystem is the build cache. No runner
  # credentials or GitHub runner service belong in this W0 configuration.
  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
    autoResize = true;
  };
  boot.growPartition = true;
  boot.loader.systemd-boot.enable = true;
  boot.kernelParams = [ "console=ttyS0" ];

  networking.hostName = "nix-builder";
  networking.useNetworkd = true;
  networking.useDHCP = true;
  virtualisation.incus.agent.enable = true;
  services.openssh.enable = false;

  nix.enable = true;
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    sandbox = true;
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
  services.udev.extraRules = ''
    KERNEL=="kvm", GROUP="kvm", MODE="0660"
  '';

  environment.systemPackages = [ pkgs.git ];
  system.stateVersion = "26.11";
}
