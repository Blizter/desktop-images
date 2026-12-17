# kyber-source-<version>.tar.zst: everything the Kyber build compiles, for the AGPL source offer
# (Kyber's trees, the meson wraps incl. FFmpeg and x264, the vendored crates, the pnpm store, the
# chart.js file, our patches and these Nix files).
{
  lib,
  runCommand,
  gnutar,
  zstd,
  version,
  sources,
  src,
  webSrc,
  fetchRepo,
  cargoDeps,
  kyber-web,
  chartjs,
  fetchurl,
  sdl2,
}:
runCommand "kyber-source-${version}.tar.zst"
  {
    nativeBuildInputs = [
      gnutar
      zstd
    ];
  }
  ''
    root=kyber-source-${version}
    mkdir -p $root/meson-wraps/packagecache $root/meson-wraps/git $root/cargo-vendor
    cp -r --no-preserve=mode ${src} $root/kysdk
    cp -r --no-preserve=mode ${webSrc} $root/kyber-web
    ${lib.concatMapStrings (w: ''
      cp ${
        fetchurl {
          name = w.filename;
          urls = w.urls;
          inherit (w) sha256;
        }
      } $root/meson-wraps/packagecache/${w.filename}
    '') sources.wrapFiles}
    ${lib.concatMapStrings (w: ''
      cp -r --no-preserve=mode ${fetchRepo w} $root/meson-wraps/git/${w.directory}
    '') sources.wrapGit}
    ${lib.concatStrings (
      lib.mapAttrsToList (n: v: "cp -rL --no-preserve=mode ${v} $root/cargo-vendor/${n}\n") cargoDeps
    )}
    cp ${kyber-web.pnpmDeps}/pnpm-store.tar.zst $root/pnpm-store.tar.zst
    cp ${chartjs} $root/chart.umd.min.js
    cp ${sdl2.src} $root/${sdl2.src.name}
    cp -r --no-preserve=mode ${./patches} $root/patches
    mkdir $root/nix
    cp ${./sources.json} ${./default.nix} ${./kymedia.nix} ${./kynput.nix} ${./sdl2.nix} ${./web.nix} \
      ${./kyber.nix} ${./source.nix} ${./smoke.nix} ${./update.sh} ${./update.py} $root/nix/
    cat > $root/README <<EOT
    Kyber ${version} (AGPL-3.0-or-later) as built by Blizter/desktop-images: the sources, the
    dependencies they were built with, and the patches. nix/ holds the build recipe.
    EOT
    tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner -cf - $root \
      | zstd -T0 -10 > $out
  ''
