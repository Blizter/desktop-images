# kynput: libkynput (cargo-c, installed so kynput-sys finds it with pkg-config) and kynputserver.
# build-linux.sh's steps (SDL2 as its contrib script builds it: ./sdl2.nix), without the examples.
# work/patches/kynput-xtest-input.patch: keys and buttons through XTEST when there is no uinput.
{
  lib,
  stdenv,
  rustPlatform,
  src,
  version,
  cargoDeps,
  patches,
  pkg-config,
  cargo,
  rustc,
  cargo-c,
  gnupatch,
  sdl2,
  udev,
  libevdev,
  libinput,
  libxcb,
  libx11,
  libxkbcommon,
}:
stdenv.mkDerivation {
  pname = "kynput";
  inherit version src;

  cargoRoot = "kynput";
  cargoDeps = cargoDeps.kynput;

  nativeBuildInputs = [
    pkg-config
    cargo
    rustc
    cargo-c
    gnupatch
    rustPlatform.cargoSetupHook
    rustPlatform.bindgenHook
  ];
  buildInputs = [
    sdl2
    udev
    libevdev
    libinput
    libxcb
    libx11
    libxkbcommon
  ];

  env = {
    CARGO_NET_OFFLINE = "true";
    # one codegen unit: with several, two builds of libkynput.so differed in code and layout
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "1";
    # no git checkout in the sandbox: vergen takes the release name from here
    VERGEN_GIT_DESCRIBE = version;
  };

  postPatch = ''
    patch -d kynput -p1 < ${patches.kynput}
  '';

  dontConfigure = true;
  doCheck = false;

  buildPhase = ''
    runHook preBuild
    cd kynput
    cargo cinstall -p kynput --release --prefix=$out --libdir=$out/lib --features sdl2
    export PKG_CONFIG_PATH=$out/lib/pkgconfig:$PKG_CONFIG_PATH
    cargo build --release --bins --features sdl2
    install -D target/release/kynputserver $out/bin/kynputserver
    # libkynput.so is what kynputserver loads; the rest is for building against it
    rm -rf $out/include $out/lib/pkgconfig $out/lib/libkynput.a
    runHook postBuild
  '';
  dontInstall = true;

  meta = {
    description = "Kyber's input server and library";
    license = lib.licenses.agpl3Plus;
    platforms = [ "x86_64-linux" ];
  };
}
