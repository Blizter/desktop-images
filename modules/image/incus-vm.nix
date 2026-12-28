{ config, lib, pkgs, modulesPath, ... }:

let
  cfg = config.windbreak.image;
  efiArch = pkgs.stdenv.hostPlatform.efiArch;
  rawImage = config.image.repart.image;
  incusImage = rawImage.overrideAttrs (previousAttrs: {
    nativeBuildInputs = (previousAttrs.nativeBuildInputs or [ ]) ++ [
      pkgs.gptfdisk
      pkgs.gnutar
      pkgs.python3
      pkgs.qemu-utils
      pkgs.xz
    ];
    postBuild = ''
      base=${config.image.baseName}
      rounded_size=$(qemu-img info --output=json "$base.raw" | python3 -c \
        'import json, sys; size = json.load(sys.stdin)["virtual-size"]; print(-(-size // 2**30) * 2**30)')
      qemu-img resize -f raw "$base.raw" "$rounded_size"
      sgdisk --move-second-header "$base.raw"
      sgdisk --verify "$base.raw"
      qemu-img convert -c -O qcow2 -o compression_type=zstd -m 8 -W "$base.raw" "$base.qcow2"
      qemu-img check "$base.qcow2"

      size=$(qemu-img info --output=json "$base.qcow2" | python3 -c \
        'import json, sys; print(json.load(sys.stdin)["virtual-size"])')
      if ((size % 2**30 != 0)); then
        echo "VM disk size $size is not a whole number of GiB" >&2
        exit 1
      fi
      qemu-img convert -O raw "$base.qcow2" incus-test.raw
      truncate -s +12288 incus-test.raw
      sgdisk --move-second-header incus-test.raw
      sgdisk --verify incus-test.raw
      rm incus-test.raw "$base.raw"

      # The qcow2 is over GitHub's 2 GiB release-asset limit, so it has no release asset: it is a layer of
      # ghcr.io/blizter/desktop-office-vm:<version>, with these two sha256 files' values (.github/workflows/nix.yml).
      mkdir metadata
      cat >metadata/metadata.yaml <<EOF
      architecture: ${pkgs.stdenv.hostPlatform.linuxArch}
      creation_date: ''${SOURCE_DATE_EPOCH:-1}
      properties:
        os: nixos
        release: "${config.system.nixos.release}"
        description: ${cfg.name} ${if cfg.version == null then "development" else cfg.version}
      requirements.secureboot: "false"
      requirements.cdrom_cloud_init: "true"
      EOF
      tar --sort=name --mtime="@''${SOURCE_DATE_EPOCH:-1}" --owner=0 --group=0 --numeric-owner \
        -cJf "$base-metadata.tar.xz" -C metadata metadata.yaml
      sha256sum "$base.qcow2" >"$base.qcow2.sha256"
      sha256sum "$base-metadata.tar.xz" >"$base-metadata.tar.xz.sha256"
    '';
    postInstall = ''
      mkdir -p $out/nix-support
      echo "file qcow2-image $out/${config.image.baseName}.qcow2" \
        >$out/nix-support/hydra-build-products
    '';
  });
in
{
  imports = [
    "${modulesPath}/image/repart.nix"
    "${modulesPath}/profiles/qemu-guest.nix"
  ];

  options.windbreak.image = {
    name = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z0-9._-]+";
      description = "The Incus image and artifact base name.";
    };
    version = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "The image version, or null for a development spike.";
    };
    rootSize = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGTP]";
      default = "8G";
      description = "Fixed size of the ext4 root partition (no boot-time grow).";
    };
  };

  config = {
    system.image.id = cfg.name;
    system.image.version = cfg.version;
    system.build.incusVmImage = incusImage;
    system.build.repartImage = incusImage;
    system.build.image = lib.mkForce incusImage;
    image.filePath = "${config.image.baseName}.qcow2";
    image.modules.incus-vm = import ./incus-vm.nix;

    boot.loader.systemd-boot.enable = true;
    boot.kernelParams = [
      "console=ttyS0"
      "rw"
    ];
    boot.growPartition = false;

    assertions = [
      {
        assertion = lib.all
          (module: lib.elem module config.boot.initrd.availableKernelModules)
          [ "virtio_scsi" "sd_mod" "sr_mod" ];
        message = "The Incus image must boot virtio-scsi disks and probe SCSI CD-ROM media.";
      }
    ];

    fileSystems = {
      "/" = {
        device = "/dev/disk/by-label/nixos";
        fsType = "ext4";
        autoResize = false;
      };
      "/boot" = {
        device = "/dev/disk/by-label/ESP";
        fsType = "vfat";
      };
    };

    image.repart = {
      enable = true;
      name = cfg.name;
      version = cfg.version;
      sectorSize = 512;
      compression.enable = false;
      mkfsOptions.ext4 = [
        "-i"
        "8192"
      ];
      partitions = {
        esp = {
          contents = {
            "/EFI/BOOT/BOOT${lib.toUpper efiArch}.EFI".source =
              "${config.systemd.package}/lib/systemd/boot/efi/systemd-boot${efiArch}.efi";
            "/EFI/Linux/${config.system.boot.loader.ukiFile}".source =
              "${config.system.build.uki}/${config.system.boot.loader.ukiFile}";
          };
          repartConfig = {
            Type = "esp";
            Format = "vfat";
            Label = "ESP";
            SizeMinBytes = "512M";
            SizeMaxBytes = "512M";
          };
        };
        root = {
          storePaths = [ config.system.build.toplevel ];
          repartConfig = {
            Type = "root";
            Format = "ext4";
            Label = "nixos";
            SizeMinBytes = cfg.rootSize;
            SizeMaxBytes = cfg.rootSize;
          };
        };
      };
    };
  };
}
