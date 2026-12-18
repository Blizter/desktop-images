{ config, lib, pkgs, ... }:

let
  cfg = config.windbreak.session;
  seedReadWritePaths = [
    "/run/windbreak"
    "/run/systemd/network"
    "/run/kyber-tls" # the operator's TLS pair: /run/kyber-tls/tls.{crt,key}
  ];
  python = pkgs.python3.withPackages (pythonPackages: [ pythonPackages.pyyaml ]);
  homeSerial = "incus_${cfg.homeDeviceName}";
  # Virtio-blk exposes at most 20 serial bytes to the guest.
  homeDevicePaths = [
    "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_${homeSerial}"
    "/dev/disk/by-id/virtio-${lib.substring 0 20 homeSerial}"
  ];
  package = pkgs.runCommand "windbreak-session-w0" { } ''
    mkdir -p $out/bin
    for program in windbreak-seed windbreak-identity windbreak-spike; do
      install -m 755 ${../../pkgs/windbreak-session}/$program $out/bin/$program
      substituteInPlace $out/bin/$program \
        --replace-fail '#!/usr/bin/env python3' '#!${python}/bin/python3'
    done
  '';
  seed = pkgs.writeShellScript "windbreak-seed-wait" ''
    device=/dev/disk/by-label/cidata
    if ! ${config.systemd.package}/bin/udevadm wait --timeout=${toString cfg.deviceTimeout} "$device"; then
      if [ -e "$device" ]; then
        if ! ${config.systemd.package}/bin/udevadm wait --timeout=2 "$device"; then
          echo "windbreak-seed: settings disc did not become ready within ${toString cfg.deviceTimeout}s" >&2
          exit 1
        fi
      else
        echo "windbreak-seed: no settings disc after ${toString cfg.deviceTimeout}s; desktop remains disabled" >&2
        exit 0
      fi
    fi
    exec ${package}/bin/windbreak-seed
  '';
  home = pkgs.writeShellScriptBin "windbreak-home" ''
    set -eu
    label=windbreak-home
    scsi=${builtins.elemAt homeDevicePaths 0}
    virtio=${builtins.elemAt homeDevicePaths 1}
    # Only one bus link exists; wait concurrently to avoid a second timeout.
    ${config.systemd.package}/bin/udevadm wait --timeout=${toString cfg.deviceTimeout} "$scsi" &
    scsi_pid=$!
    ${config.systemd.package}/bin/udevadm wait --timeout=${toString cfg.deviceTimeout} "$virtio" &
    virtio_pid=$!
    dev=
    while [ -z "$dev" ]; do
      if wait -n; then
        for candidate in "$scsi" "$virtio"; do
          if [ -b "$candidate" ]; then
            dev=$candidate
            break
          fi
        done
        if [ -n "$dev" ]; then
          break
        fi
      fi
      if ! kill -0 "$scsi_pid" 2>/dev/null && ! kill -0 "$virtio_pid" 2>/dev/null; then
        break
      fi
    done
    kill "$scsi_pid" "$virtio_pid" 2>/dev/null || true
    wait "$scsi_pid" "$virtio_pid" 2>/dev/null || true
    if [ -z "$dev" ]; then
      for candidate in "$scsi" "$virtio"; do
        if [ -b "$candidate" ] && ${config.systemd.package}/bin/udevadm wait --timeout=2 "$candidate"; then
          dev=$candidate
          break
        fi
      done
    fi
    if [ -z "$dev" ]; then
      if [ -e "$scsi" ] || [ -e "$virtio" ]; then
        echo "windbreak-home: home disk did not become ready within ${toString cfg.deviceTimeout}s" >&2
        exit 1
      fi
      ${if cfg.homeRequired then ''
        echo "windbreak-home: required home disk with serial ${homeSerial} did not appear within ${toString cfg.deviceTimeout}s" >&2
        exit 1
      '' else ''
        echo "windbreak-home: no home disk after ${toString cfg.deviceTimeout}s; this profile permits /home/user on the system disk" >&2
        exit 0
      ''}
    fi
    dev=$(readlink -f "$dev")
    system=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")
    [ "$dev" != "/dev/$system" ] || { echo "windbreak-home: $dev is the system disk" >&2; exit 1; }
    [ "$(lsblk -n -o NAME "$dev" | wc -l)" -eq 1 ] || { echo "windbreak-home: $dev must be a whole disk" >&2; exit 1; }
    type=$(blkid -o value -s TYPE "$dev" || true)
    if [ -z "$type" ]; then
      mkfs.ext4 -q -L "$label" "$dev"
    elif [ "$type" != ext4 ] || [ "$(blkid -o value -s LABEL "$dev")" != "$label" ]; then
      echo "windbreak-home: $dev is not blank or ext4 labelled $label" >&2
      exit 1
    fi
    mount -o nosuid,nodev "$dev" /home/user
    chown 1000:1000 /home/user
  '';
in
{
  options.windbreak.session = {
    enable = lib.mkEnableOption "the windbreak session contract";
    uid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      readOnly = true;
      description = "The session's fixed uid and gid.";
    };
    seed = lib.mkOption {
      type = lib.types.enum [ "native" ];
      default = "native";
      description = "The NoCloud settings reader (cloud-init is the documented fallback).";
    };
    deviceTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds to wait for the settings disc and second disk, which appear within seconds under KVM.";
    };
    homeDeviceName = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z0-9_.-]+";
      default = "home";
      description = "Incus device name for the home volume; its serial is incus_<name>.";
    };
    homeRequired = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Fail instead of using the system disk when the operator's second disk is absent.";
    };
    stopBudget = lib.mkOption {
      type = lib.types.ints.positive;
      default = 25;
      description = "Seconds reserved for the desktop's own stop sequence.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ package ];
    systemd.tmpfiles.rules = [
      "d /run/windbreak 0755 root root -"
      "d /run/windbreak/etc 0755 root root -"
      # The seed unit's ReadWritePaths must exist before its mount namespace is set up; nothing
      # else creates this one before systemd-networkd starts.
      "d /run/systemd/network 0755 root root -"
      "d /run/kyber-tls 0755 root root -"
      "L+ /etc/windbreak - - - - /run/windbreak/etc"
      "d /home/user 0755 root root -"
      "L+ /bin/bash - - - - ${pkgs.bashInteractive}/bin/bash"
    ];

    systemd.services.windbreak-seed = {
      description = "Wait for and read windbreak's NoCloud settings";
      after = [
        "local-fs.target"
        "systemd-udevd.service"
        "systemd-tmpfiles-setup.service"
      ];
      requires = [ "systemd-tmpfiles-setup.service" ];
      before = [
        "systemd-networkd.service"
        "windbreak-identity.service"
        "windbreak-home.service"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = seed;
        Environment = "PATH=${lib.makeBinPath [ pkgs.util-linux ]}";
        ProtectSystem = "strict";
        ReadWritePaths = seedReadWritePaths;
        StandardOutput = "journal+console";
        StandardError = "journal+console";
        TimeoutStartSec = cfg.deviceTimeout + 30;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    systemd.services.windbreak-identity = {
      description = "Create the windbreak session identity";
      after = [ "windbreak-seed.service" ];
      before = [ "windbreak-home.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${package}/bin/windbreak-identity";
        Environment = "PATH=${lib.makeBinPath [ config.systemd.package ]}";
      };
    };

    systemd.services.windbreak-home = {
      description = "Wait for, format once, and mount the windbreak home disk";
      after = [
        "local-fs.target"
        "systemd-udevd.service"
        "windbreak-identity.service"
      ];
      before = [ "windbreak-desktop.service" ];
      requires = [ "windbreak-identity.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${home}/bin/windbreak-home";
        ExecStop = "${pkgs.runtimeShell} -c 'if mountpoint -q /home/user; then umount /home/user || { sync; mount -o remount,ro /home/user || umount -l /home/user; }; fi'";
        Environment = "PATH=${lib.makeBinPath [
          pkgs.coreutils
          pkgs.e2fsprogs
          pkgs.util-linux
        ]}";
        StandardOutput = "journal+console";
        StandardError = "journal+console";
        TimeoutStartSec = cfg.deviceTimeout + 30;
        TimeoutStopSec = "15s";
      };
    };

    systemd.services.windbreak-desktop = {
      description = "W0 placeholder for the windbreak desktop";
      after = [
        "windbreak-seed.service"
        "windbreak-home.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      requires = [
        "windbreak-seed.service"
        "windbreak-home.service"
      ];
      unitConfig = {
        ConditionPathExists = "/etc/windbreak/session.env";
        SuccessAction = "poweroff";
        FailureAction = "poweroff";
      };
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = toString cfg.uid;
        Group = toString cfg.uid;
        EnvironmentFile = "/etc/windbreak/session.env";
        Environment = "HOME=/home/user";
        WorkingDirectory = "/home/user";
        ExecStart = "${package}/bin/windbreak-spike";
        KillMode = "mixed";
        TimeoutStopSec = "60s";
        ProtectSystem = "strict";
        ReadWritePaths = [ "/home/user" ];
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    assertions = [
      {
        assertion = config.systemd.services.windbreak-seed.serviceConfig.ReadWritePaths == seedReadWritePaths;
        message = "The seed may write only its runtime settings and network directories.";
      }
      {
        assertion = config.systemd.services.windbreak-seed.serviceConfig.StandardError == "journal+console";
        message = "Seed failures must reach the serial console.";
      }
      {
        assertion =
          !(config.systemd.services.windbreak-seed.unitConfig ? ConditionPathExists)
          && lib.elem "systemd-udevd.service" config.systemd.services.windbreak-seed.after
          && lib.elem "systemd-udevd.service" config.systemd.services.windbreak-home.after;
        message = "Seed and home must wait for udev devices instead of racing a path condition.";
      }
      {
        assertion =
          config.systemd.services.windbreak-seed.serviceConfig.TimeoutStartSec > cfg.deviceTimeout
          && config.systemd.services.windbreak-home.serviceConfig.TimeoutStartSec > cfg.deviceTimeout;
        message = "The service timeouts must leave room for work after the device waits.";
      }
      {
        assertion = config.systemd.services.windbreak-home.serviceConfig.StandardError == "journal+console";
        message = "Home disk failures must reach the serial console.";
      }
      {
        assertion = lib.elem "windbreak-seed.service" config.systemd.services.windbreak-desktop.requires;
        message = "A failed seed must keep the desktop stopped without stopping the VM.";
      }
      {
        assertion = config.systemd.services.windbreak-desktop.serviceConfig.ProtectSystem == "strict";
        message = "The desktop must have a read-only system.";
      }
      {
        assertion = cfg.uid == 1000;
        message = "The windbreak contract fixes uid/gid 1000.";
      }
    ];
  };
}
