# Kyber (the remote-desktop streaming stack), built from source as five derivations:
# kyber-src (the pinned trees), kymedia (FFmpeg and friends, kyavserver), kynput (kynputserver),
# kyber-web (the web client) and kyber (kycontroller, with the other four assembled).
#
# Everything the builds fetch is pinned by hash in sources.json, written by update.sh from the
# commits the Kyber release tags name. The same eight patches as work/Dockerfile are applied
# (patches/, copied from work/patches). README.md says how to update it.
{
  lib,
  newScope,
  fetchgit,
  fetchurl,
  runCommand,
  linkFarm,
  rustPlatform,
}:
lib.makeScope newScope (
  self:
  let
    sources = lib.importJSON ./sources.json;
    inherit (sources) version;

    # One pinned git repository, without its submodules (they are pinned entries of their own).
    fetchRepo =
      entry:
      fetchgit {
        name = "${lib.replaceStrings [ "/" ] [ "-" ] entry.name}-${lib.substring 0 8 entry.rev}-src";
        inherit (entry) url rev hash;
        # kysdk's submodules would include VLC (163 MiB): each one is a pinned entry of its own
        fetchSubmodules = false;
      };

    byName = name: lib.findFirst (e: e.name == name) (throw "kyber: no ${name} in sources.json") sources.git;
    vendor =
      name: src: hash:
      rustPlatform.fetchCargoVendor {
        name = "kyber-${name}-${version}";
        inherit src hash;
      };
  in
  {
    inherit sources version fetchRepo;

    # kysdk with its submodules in place (VLC and its Android binding left out, as in
    # work/Dockerfile): the tree every Rust workspace and meson project below builds in.
    src =
      let
        root = lib.findFirst (e: e.path == ".") null sources.git;
        subs = lib.filter (e: e.path != ".") sources.git; # parents come before their children
      in
      runCommand "kyber-src-${version}" { } ''
        cp -r --preserve=mode ${fetchRepo root} $out
        chmod -R u+w $out
        ${lib.concatMapStrings (e: ''
          rm -rf $out/${e.path}
          cp -r --preserve=mode ${fetchRepo e} $out/${e.path}
          chmod -R u+w $out/${e.path}
        '') subs}
      '';

    webSrc = fetchRepo sources.web;

    # Fixed-output downloads of the Cargo.lock and pnpm-lock.yaml files.
    cargoDeps = {
      kymedia = vendor "kymedia" (fetchRepo (byName "kymedia")) sources.vendorHashes.kymedia;
      kynput = vendor "kynput" (fetchRepo (byName "kynput")) sources.vendorHashes.kynput;
      kyctl = vendor "kyctl" (fetchRepo (byName "kyctl")) sources.vendorHashes.kyctl;
      web = vendor "web" (fetchRepo sources.web) sources.vendorHashes.web;
    };

    chartjs = fetchurl {
      inherit (sources.chartjs) url sha256;
      name = "chart.umd.min.js";
    };

    # keycode_macro (a proc macro of the keycode crates) writes its tables in HashSet order, which
    # is random per process: two builds of libkynput.so and of the wasm differed. Sorting by
    # variant name makes the output the same every time. Runs in postPatch, on the vendored copy
    # (its checksum file lists no files, so cargo does not mind).
    keycodeFix = ''
      n=0
      for f in $(find "$NIX_BUILD_TOP" -path '*-vendor/source-registry-*/keycode_macro-*/src/generate.rs'); do
        chmod u+w "$f"
        sed -i 's|key_maps\.iter()\.fold(|{ let mut sorted: Vec<\&KeyMap> = key_maps.iter().collect(); sorted.sort_by(\|a, b\| a.variant.cmp(\&b.variant)); sorted }.into_iter().fold(|' "$f"
        grep -q 'sorted.sort_by' "$f" || { echo "keycodeFix: $f not patched"; exit 1; }
        n=$((n + 1))
      done
      echo "keycodeFix: patched $n keycode_macro copies"
    '';

    patches = {
      kynput = ./patches/kynput-xtest-input.patch;
      kyctl = ./patches/kyctl-seat-takeover.patch;
      kyctlPortRelease = ./patches/kyctl-port-release.patch;
      kymux = ./patches/kymux-server-certificate.patch;
      webPortalLogin = ./patches/kyber-web-portal-login.patch;
      webAudioBuffer = ./patches/kyber-web-audio-buffer.patch;
      webSoftKeyboard = ./patches/kyber-web-soft-keyboard.patch;
      txproto = ./patches/txproto-lost-wakeup.patch;
    };

    kymedia = self.callPackage ./kymedia.nix { };
    sdl2 = self.callPackage ./sdl2.nix { };
    kynput = self.callPackage ./kynput.nix { };
    kyber-web = self.callPackage ./web.nix { };
    kyber = self.callPackage ./kyber.nix { };
    # Test only (checks/renewal.nix): the certificate renewal delay comes from an env var.
    kyber-test-renewal = self.callPackage ./kyber.nix { extraFeatures = [ "test-cert-renewal" ]; };
    kyber-source = self.callPackage ./source.nix { };
    smoke = self.callPackage ./smoke.nix { };

    # Every fixed-output download, for `nix build` to print the hash of one that moved.
    fixedOutputs = linkFarm "kyber-fixed-outputs-${version}" (
      lib.mapAttrsToList (name: path: { inherit name path; }) (
        lib.mapAttrs' (n: v: lib.nameValuePair "cargo-${n}" v) self.cargoDeps
        // {
          pnpm = self.kyber-web.pnpmDeps;
          src = self.src;
          webSrc = self.webSrc;
        }
      )
    );
  }
)
