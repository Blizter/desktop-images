# kymedia: FFmpeg ("libavconv") with x264 and Opus, txproto's capture, the watermark's Vulkan
# stack (libplacebo, glslang, SPIRV, Vulkan loader), kyaudioreg, and kyavserver. The steps of
# work/Dockerfile's `kymedia` stage, with the client (VLC) off.
#
# Meson runs with --wrap-mode=forcefallback, as there: every library comes from kymedia's own
# wraps. Their sources are put in place before meson starts, so it needs no network:
# wrap-file archives in subprojects/packagecache (meson checks their hashes), wrap-git
# checkouts (x264, nv-codec-headers) in subprojects/<directory> with their patch directory
# copied over, which is what meson does itself after a clone.
{
  lib,
  stdenv,
  fetchurl,
  rustPlatform,
  src,
  patches,
  sources,
  version,
  fetchRepo,
  cargoDeps,
  meson,
  ninja,
  pkg-config,
  cmake,
  cargo,
  rustc,
  cargo-c,
  git,
  gnupatch,
  python3,
  nasm,
  autoconf,
  automake,
  libtool,
  lua5_4,
  gettext,
  bison,
  flex,
  ragel,
  help2man,
  perl,
  wayland-scanner,
  wayland-protocols,
  wayland,
  libdrm,
  libgbm,
  lcms2,
  libpulseaudio,
  libxcb,
  libx11,
  libxrandr,
  libxkbcommon,
  libva,
  libvdpau,
  libv4l,
  alsa-lib,
  libcap,
  libedit,
  libGL,
  openssl,
  udev,
  libevdev,
  libinput,
  zlib,
}:
let
  python = python3.withPackages (
    p: with p; [
      jinja2
      mako
      markupsafe
      setuptools
    ]
  );
  wrapFile = w: fetchurl {
    name = w.filename;
    urls = w.urls;
    inherit (w) sha256;
  };
in
stdenv.mkDerivation {
  pname = "kymedia";
  inherit version src;

  cargoRoot = "kymedia";
  cargoDeps = cargoDeps.kymedia;

  nativeBuildInputs = [
    meson
    ninja
    pkg-config
    cmake
    cargo
    rustc
    cargo-c
    rustPlatform.cargoSetupHook
    rustPlatform.bindgenHook
    git
    gnupatch
    python
    nasm
    autoconf
    automake
    libtool
    lua5_4 # its luac: the lua wrap builds one only when none is on PATH, and that one does not link
    gettext
    bison
    flex
    ragel
    help2man
    perl
    wayland-scanner
  ];

  buildInputs = [
    wayland
    wayland-protocols
    libdrm
    libgbm
    lcms2
    libpulseaudio
    libxcb
    libx11
    libxrandr
    libxkbcommon
    libva
    libvdpau
    libv4l
    alsa-lib
    libcap
    libedit
    libGL
    openssl
    udev
    libevdev
    libinput
    zlib # ffmpeg's .pc files say -lz
  ];

  # The build steps are ours (below), not the meson and cmake hooks'.
  dontUseMesonConfigure = true;
  dontUseCmakeConfigure = true;
  dontUseNinjaBuild = true;
  dontUseNinjaInstall = true;
  dontUseNinjaCheck = true;
  dontConfigure = true;
  doCheck = false;

  env = {
    CARGO_NET_OFFLINE = "true";
    # libplacebo's generators run in meson's own python: give it jinja2 and mako
    PYTHONPATH = "${python}/${python.sitePackages}";
  };

  # work/patches/txproto-lost-wakeup.patch: txproto (a subproject of kymedia, built by meson from
  # this tree) signals a dependency under the event's lock. --fuzz=0 and the grep make a Kyber
  # bump that moves the code fail here instead of silently dropping the fix.
  postPatch = ''
    patchShebangs kymedia
    patch --fuzz=0 -d kymedia/subprojects/txproto -p1 < ${patches.txproto}
    grep -q 'dependency signal under event->lock' kymedia/subprojects/txproto/src/utils.c
    echo "kymedia: txproto-lost-wakeup.patch applied"
    # work/patches/txproto-resize.patch (spike): the filter graph is rebuilt on a frame-size change.
    patch --fuzz=0 -d kymedia/subprojects/txproto -p1 < ${patches.txprotoResize}
    grep -q 'rebuilding the graph' kymedia/subprojects/txproto/src/filter.c
  '';

  buildPhase = ''
    runHook preBuild

    cd kymedia

    # kyaudioreg, a shared library that meson's pkg-config lookup finds (build-kyaudioreg.sh).
    (cd kyaudioreg && cargo cinstall --release --library-type=cdylib \
      --prefix=$out --libdir=$out/lib)

    # Sources of the wraps, in place of what meson would download.
    mkdir -p subprojects/packagecache
    ${lib.concatMapStrings (w: ''
      cp ${wrapFile w} subprojects/packagecache/${w.filename}
    '') sources.wrapFiles}
    ${lib.concatMapStrings (w: ''
      cp -r --preserve=mode ${fetchRepo w} subprojects/${w.directory}
      chmod -R u+w subprojects/${w.directory}
      cp -r --preserve=mode subprojects/packagefiles/${w.patchDirectory}/. subprojects/${w.directory}/
    '') sources.wrapGit}

    # libavconv is a submodule that meson's own wrap does not patch (build-linux.sh does this).
    cp -a subprojects/packagefiles/libavconv/. subprojects/libavconv/

    # Unpack and patch the wrap archives now (meson would at setup), to fix their /bin/bash and
    # /usr/bin/env shebangs: the sandbox has neither.
    meson subprojects download ${lib.concatMapStringsSep " " (w: w.name) sources.wrapFiles}
    patchShebangs subprojects

    # x264's configure takes $AS (stdenv sets it to binutils' as) over nasm
    unset AS
    # the zlib wrap installs in lib64, as the Dockerfile's PKG_CONFIG_PATH allowed for
    export PKG_CONFIG_PATH=$out/lib/pkgconfig:$out/lib64/pkgconfig:$PKG_CONFIG_PATH
    meson setup build --prefix=$out --libdir=lib --buildtype=release \
      --wrap-mode=forcefallback -Dbuild_server=enabled -Dbuild_client=disabled \
      || {
        # the sub-project configure logs are what says why
        for log in build/meson-logs/*-configure.log; do echo "== $log"; tail -n 40 "$log"; done
        exit 1
      }
    meson compile -C build --ninja-args=-k0
    meson install -C build

    AVCONV_INCLUDE_DIR=$out/include AVCONV_LIB_DIR=$out/lib \
      cargo build -p kyavserver --release
    install -D target/release/kyavserver $out/bin/kyavserver

    # What the smoke check asserts: the patched txproto source is what was compiled.
    mkdir -p $out/share/kymedia
    echo "txproto-lost-wakeup.patch applied; txproto src/utils.c sha256 $(sha256sum subprojects/txproto/src/utils.c | cut -d' ' -f1)" \
      > $out/share/kymedia/patches-applied

    # Only what runs, as the Dockerfile left it: no headers, pkg-config files or static libraries.
    # (The zlib wrap's lib64 is merged first; nixpkgs' fixup cannot merge a non-empty one.)
    if [ -d $out/lib64 ]; then cp -an $out/lib64/. $out/lib/ && rm -rf $out/lib64; fi
    rm -rf $out/include $out/share/doc $out/share/man $out/lib/pkgconfig
    find $out/lib -name '*.a' -delete
    # Vulkan's registry scripts (python): not for running, and they would pull python in
    rm -rf $out/share/vulkan
    # CMake config and libtool files are for building against it; liblua.so is not one of those:
    # libtxproto links it
    rm -rf $out/lib/cmake
    find $out/lib -name '*.la' -delete

    runHook postBuild
  '';

  dontInstall = true;

  meta = {
    description = "Kyber's media stack: FFmpeg, capture, encoders and kyavserver";
    # FFmpeg is configured --enable-gpl (x264)
    license = with lib.licenses; [
      agpl3Plus
      gpl2Plus
    ];
    platforms = [ "x86_64-linux" ];
  };
}
