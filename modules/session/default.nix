{ config, lib, pkgs, ... }:

let
  cfg = config.windbreak.session;
  seedReadWritePaths = [
    "/run/windbreak"
    "/run/systemd/network"
  ];
  python = pkgs.python3.withPackages (pythonPackages: [ pythonPackages.pyyaml ]);
  package = pkgs.runCommand "windbreak-session-w0" { } ''
    mkdir -p $out/bin
    for program in windbreak-seed windbreak-identity windbreak-spike; do
      install -m 755 ${../../pkgs/windbreak-session}/$program $out/bin/$program
      substituteInPlace $out/bin/$program \
        --replace-fail '#!/usr/bin/env python3' '#!${python}/bin/python3'
    done
  '';
  home = pkgs.writeShellScriptBin "windbreak-home" ''
    set -eu
    label=windbreak-home
    system=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")
    for name in $(lsblk -dn -o NAME,TYPE | awk '$2 == "disk" { print $1 }'); do
      dev=/dev/$name
      [ "$name" = "$system" ] && continue
      [ "$(lsblk -n -o NAME "$dev" | wc -l)" -eq 1 ] || continue
      type=$(blkid -o value -s TYPE "$dev" || true)
      if [ -z "$type" ]; then
        mkfs.ext4 -q -L "$label" "$dev"
      elif [ "$type" != ext4 ] || [ "$(blkid -o value -s LABEL "$dev")" != "$label" ]; then
        continue
      fi
      mount -o nosuid,nodev "$dev" /home/user
      chown 1000:1000 /home/user
      exit 0
    done
    echo "windbreak-home: no home disk, /home/user is on the system disk" >&2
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
    stopBudget = lib.mkOption {
      type = lib.types.int;
      default = 25;
      description = "Seconds reserved for the desktop's own stop sequence.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ package ];
    systemd.tmpfiles.rules = [
      "d /run/windbreak 0755 root root -"
      "d /run/windbreak/etc 0755 root root -"
      "L+ /etc/windbreak - - - - /run/windbreak/etc"
      "d /home/user 0755 root root -"
      "L+ /bin/bash - - - - ${pkgs.bashInteractive}/bin/bash"
    ];

    systemd.services.windbreak-seed = {
      description = "Read windbreak's NoCloud settings";
      unitConfig.ConditionPathExists = "/dev/disk/by-label/cidata";
      after = [ "local-fs.target" ];
      before = [
        "systemd-networkd.service"
        "windbreak-identity.service"
        "windbreak-home.service"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${package}/bin/windbreak-seed";
        Environment = "PATH=${lib.makeBinPath [ pkgs.util-linux ]}";
        ProtectSystem = "strict";
        ReadWritePaths = seedReadWritePaths;
        StandardOutput = "journal+console";
        StandardError = "journal+console";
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
      description = "Format once and mount the windbreak home disk";
      after = [
        "local-fs.target"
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
          pkgs.gawk
          pkgs.util-linux
        ]}";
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
