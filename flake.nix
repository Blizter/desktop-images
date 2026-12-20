{
  description = "Windbreak desktop images";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      spike = self.nixosConfigurations.spike;
      hang = import ./checks/hang.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; };
      stall = import ./checks/stall.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; };
      kyberParts =
        (import nixpkgs {
          system = "x86_64-linux";
          overlays = [ self.overlays.kyber ];
        }).kyberScope;
      seedPython = pkgs: pkgs.python3.withPackages (python: [ python.pyyaml ]);
      evalPath = derivation: builtins.unsafeDiscardStringContext (
        builtins.seq derivation.drvPath "${derivation}"
      );
    in
    {
      # Kyber: `pkgs.kyber` and its parts (kymedia, kynput, kyber-web), for other flakes too.
      overlays = rec {
        kyber = final: _prev: rec {
          kyberScope = final.callPackage ./pkgs/kyber { };
          kyber = kyberScope.kyber;
        };
        default = kyber;
      };

      nixosModules = {
        appliance = import ./modules/appliance.nix;
        session = import ./modules/session;
        image-incus-vm = import ./modules/image/incus-vm.nix;
        desktop-xfce = import ./modules/desktop/xfce.nix;
        kyber = {
          imports = [ ./modules/kyber.nix ];
          windbreak.kyber.package = lib.mkDefault kyberParts.kyber;
        };
        device-laptop = import ./modules/device/laptop.nix;
        apps-office = import ./modules/apps/office.nix;
      };

      nixosConfigurations = {
        spike = lib.nixosSystem {
          system = "x86_64-linux";
          modules = with self.nixosModules; [
            appliance
            session
            image-incus-vm
            ./profiles/spike.nix
          ];
        };

        office = lib.nixosSystem {
          system = "x86_64-linux";
          modules = with self.nixosModules; [
            appliance
            session
            image-incus-vm
            desktop-xfce
            kyber
            device-laptop
            apps-office
            ./profiles/office.nix
          ];
        };

        # The office image plus the stand-in identity provider's CA: for debian-compare, which boots both
        # images under the same runner and the same settings disc (investigation only, never released).
        office-idp-test = lib.nixosSystem {
          system = "x86_64-linux";
          modules = with self.nixosModules; [
            appliance
            session
            image-incus-vm
            desktop-xfce
            kyber
            device-laptop
            apps-office
            ./profiles/office.nix
            ({ lib, ... }: {
              security.pki.certificateFiles = [ "${(import ./checks/fixtures.nix { pkgs = nixpkgs.legacyPackages.x86_64-linux; }).mkIdp { host = "10.0.2.2"; ip = "10.0.2.2"; }}/ca.crt" ];
              windbreak.image.name = lib.mkForce "desktop-office-idp-test-vm";
            })
          ];
        };

        nix-builder = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [ ./profiles/nix-builder.nix ];
        };
      };

      packages.x86_64-linux.spike-vm = spike.config.system.build.incusVmImage;
      packages.x86_64-linux.desktop-office-vm = self.nixosConfigurations.office.config.system.build.incusVmImage;
      packages.x86_64-linux.office-idp-test-vm = self.nixosConfigurations.office-idp-test.config.system.build.incusVmImage;
      packages.x86_64-linux.kyber = kyberParts.kyber;
      # Tests that are not gates (they are not stable, or they investigate): built on request.
      packages.x86_64-linux.browser-office-probe = (import ./checks/browser.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; }).browser-office;
      packages.x86_64-linux.kyber-reconnect-probe = (import ./checks/reconnect.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; }).kyber-reconnect;
      packages.x86_64-linux.kyber-takeover-probe = (import ./checks/takeover.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; }).kyber-takeover;
      packages.x86_64-linux.kyber-renewal-probe = (import ./checks/renewal.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; }).kyber-renewal;
      # Test only: kycontroller whose certificate renewal delay comes from an env var (checks/renewal.nix).
      packages.x86_64-linux.kyber-test-renewal = kyberParts.kyber-test-renewal;
      packages.x86_64-linux.stall-a = stall.stall-a;
      packages.x86_64-linux.kyber-hang-probe = hang.kyber-hang-probe;
      packages.x86_64-linux.kyber-hang-probe-gdb = hang.kyber-hang-probe-gdb;
      packages.x86_64-linux.halt-stress = (import ./checks/edges.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; }).halt-stress;
      packages.x86_64-linux.idp-stress = (import ./checks/edges.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; }).idp-stress;
      packages.x86_64-linux.stall-a-ws = stall.stall-a-ws;
      packages.x86_64-linux.stall-a-ws-sample = stall.stall-a-ws-sample;
      packages.x86_64-linux.stall-b-ws = stall.stall-b-ws;
      packages.x86_64-linux.stall-a-ws-active = stall.stall-a-ws-active;
      packages.x86_64-linux.stall-b = stall.stall-b;
      packages.x86_64-linux.debian-compare = (import ./checks/debian-compare.nix { inherit self; pkgs = nixpkgs.legacyPackages.x86_64-linux; }).debian-compare;
      packages.x86_64-linux.kymedia = kyberParts.kymedia;
      packages.x86_64-linux.kynput = kyberParts.kynput;
      packages.x86_64-linux.kyber-web = kyberParts.kyber-web;
      packages.x86_64-linux.kyber-source = kyberParts.kyber-source;
      packages.x86_64-linux.fixedOutputs = kyberParts.fixedOutputs;

      checks = lib.genAttrs systems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          evalReport = builtins.toJSON {
            image = evalPath spike.config.system.build.incusVmImage;
            toplevel = evalPath spike.config.system.build.toplevel;
            builderToplevel = evalPath self.nixosConfigurations.nix-builder.config.system.build.toplevel;
            release = spike.config.system.nixos.release;
            policy = spike.config.windbreak.policy;
            sshd = spike.config.services.openssh.enable;
            nix = spike.config.nix.enable;
            sudo = spike.config.security.sudo.enable;
            incusAgent = spike.config.virtualisation.incus.agent.enable;
            ttyGetty = spike.config.systemd.services."getty@tty1".enable;
            serialGetty = spike.config.systemd.services."serial-getty@ttyS0".enable;
          };
        in
        {
          eval = pkgs.writeText "windbreak-w0-eval.json" evalReport;
          # Kyber's patches: the Dockerfile's (work/patches) and the Nix build's are one set
          kyber-patches = pkgs.runCommand "windbreak-kyber-patches" { } ''
            for f in ${./work/patches}/*.patch; do
              cmp "$f" ${./pkgs/kyber/patches}/"$(basename "$f")"
            done
            for f in ${./pkgs/kyber/patches}/*.patch; do
              test -e ${./work/patches}/"$(basename "$f")"
            done
            touch $out
          '';
          seed-parser = pkgs.runCommand "windbreak-seed-tests" {
            nativeBuildInputs = [ (seedPython pkgs) ];
          } ''
            python ${./checks/seed_test.py} ${./pkgs/windbreak-session/windbreak-seed}
            python ${./checks/identity_test.py} ${./pkgs/windbreak-session/windbreak-identity}
            ! grep -q 'user\.windbreak\.' ${./checks/node3-spike.sh}
            grep -q 'incus image alias show' ${./checks/node3-spike.sh}
            grep -q 'incus image delete node3:spike/desktop-nixos-vm' ${./README.md}
            touch $out
          '';
        }
        // lib.optionalAttrs (system == "x86_64-linux") {
          spike-contract = import ./checks/contract.nix { inherit self pkgs; };
          kyber-smoke =
            (import nixpkgs {
              inherit system;
              overlays = [ self.overlays.kyber ];
            }).kyberScope.smoke;
        }
        // lib.optionalAttrs (system == "x86_64-linux") (import ./checks/desktop.nix { inherit self pkgs; })
        // lib.optionalAttrs (system == "x86_64-linux") (import ./checks/session.nix { inherit self pkgs; })
        // lib.optionalAttrs (system == "x86_64-linux") (removeAttrs (import ./checks/edges.nix { inherit self pkgs; }) [ "idp-stress" "halt-stress" ])
      );
    };
}
