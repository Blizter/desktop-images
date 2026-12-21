# kycontroller (and jwt-gen) from kyctl, with kymedia's, kynput's and the web client's outputs
# assembled beside it, as /opt/kyber was: bin/{kycontroller,kyavserver,kynputserver},
# share/kyber/webclient. kycontroller starts the other two by name, so its wrapper puts this
# package's bin first on the PATH (work/start-desktop did it with the image's ENV).
# work/patches/kyctl-seat-takeover.patch: a user takes over their own seat.
# work/patches/kyctl-port-release.patch (with kymux-server-certificate.patch): one data-plane
# endpoint for kycontroller's life, so a new session never finds the UDP port still bound.
{
  lib,
  stdenv,
  rustPlatform,
  makeWrapper,
  src,
  version,
  cargoDeps,
  patches,
  keycodeFix,
  kymedia,
  kynput,
  kyber-web,
  cargo,
  rustc,
  gnupatch,
  pkg-config,
  # Test-only builds (checks/renewal.nix): extra kycontroller features, e.g. test-cert-renewal.
  extraFeatures ? [ ],
}:
let
  features = lib.concatStringsSep "," ([ "auth-jwt" "auth-oidc" "cli" "kyhub" ] ++ extraFeatures);
in
stdenv.mkDerivation {
  pname = if extraFeatures == [ ] then "kyber" else "kyber-test";
  inherit version src;

  cargoRoot = "kyctl";
  cargoDeps = cargoDeps.kyctl;

  nativeBuildInputs = [
    cargo
    rustc
    gnupatch
    pkg-config
    makeWrapper
    rustPlatform.cargoSetupHook
    rustPlatform.bindgenHook
  ];

  env = {
    CARGO_NET_OFFLINE = "true";
    VERGEN_GIT_DESCRIBE = version;
  };

  # kycontroller compiles kynput's crates from this tree too (work/Dockerfile applies it here)
  postPatch = ''
    ${keycodeFix}
    patch -d kynput -p1 < ${patches.kynput}
    patch -d kyctl -p1 < ${patches.kyctl}
    patch --fuzz=0 -d kyctl -p1 < ${patches.kyctlPortRelease}
    patch --fuzz=0 -d kymux -p1 < ${patches.kymux}
  '';

  dontConfigure = true;
  # Only kyctl-port-release.patch's unit tests (the certificate renewal).
  doCheck = true;

  buildPhase = ''
    runHook preBuild
    cd kyctl
    cargo build -p kycontroller --features=${features} --release
    runHook postBuild
  '';

  checkPhase = ''
    runHook preCheck
    cargo test -p kycontroller --features=${features} --release --bin kycontroller -- kymux_controller::tests
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -D target/release/kycontroller $out/libexec/kycontroller
    install -D target/release/jwt-gen $out/bin/jwt-gen
    mkdir -p $out/bin $out/share/kyber
    ln -s ${kymedia}/bin/kyavserver $out/bin/kyavserver
    ln -s ${kynput}/bin/kynputserver $out/bin/kynputserver
    ln -s ${kyber-web}/share/kyber/webclient $out/share/kyber/webclient
    # where kycontroller looks when its configuration names no webclient (next to bin/)
    ln -s share/kyber/webclient $out/webclient
    makeWrapper $out/libexec/kycontroller $out/bin/kycontroller --prefix PATH : $out/bin
    runHook postInstall
  '';

  passthru = { inherit kymedia kynput kyber-web; };

  meta = {
    description = "Kyber remote-desktop streaming: server, media, input and web client";
    homepage = "https://gitlab.com/kyber";
    license = lib.licenses.agpl3Plus;
    platforms = [ "x86_64-linux" ];
    mainProgram = "kycontroller";
  };
}
