# The web client: kyclient-wasm (cargo, wasm-bindgen, wasm-opt), then the JavaScript bundle.
# build-wasm.sh's steps with its dependencies from fixed-output downloads (pnpm store, cargo
# vendor). Our changes (work/patches/kyber-web-*.patch) apply before the bundle is made, and
# chart.js is served from the bundle instead of a CDN (patches/README.md).
{
  lib,
  stdenv,
  rustPlatform,
  fetchPnpmDeps,
  pnpmConfigHook,
  pnpm_10,
  nodejs,
  nodejs-slim_26,
  src,
  webSrc,
  sources,
  version,
  cargoDeps,
  chartjs,
  patches,
  keycodeFix,
  cargo,
  rustc,
  wasm-bindgen-cli_0_2_100,
  binaryen,
  gnupatch,
  lld,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "kyber-web";
  inherit version;
  src = webSrc;

  cargoDeps = cargoDeps.web;
  pnpmDeps = fetchPnpmDeps {
    inherit (finalAttrs) pname src;
    pnpm = pnpm_10;
    fetcherVersion = 3;
    hash = sources.vendorHashes.pnpm;
  };

  nativeBuildInputs = [
    nodejs
    pnpm_10
    pnpmConfigHook
    cargo
    rustc
    rustPlatform.cargoSetupHook
    wasm-bindgen-cli_0_2_100
    binaryen
    gnupatch
    lld # rustc links wasm32 with it
  ];

  env = {
    CARGO_NET_OFFLINE = "true";
    VERGEN_GIT_DESCRIBE = version;
    RUSTFLAGS = "--cfg=web_sys_unstable_apis";
  };

  postPatch = ''
    ${keycodeFix}
    patch -p1 < ${patches.webPortalLogin}
    patch -p1 < ${patches.webAudioBuffer}
    patch -p1 < ${patches.webSoftKeyboard}
    # the kysdk submodule is the tree already pinned for the native build
    rm -rf kysdk
    cp -r --no-preserve=mode ${src} kysdk
    # the client's keyboard and mouse keep their queue to the network when it is full for a moment
    patch -d kysdk/kynput -p1 < ${patches.kynput}
  '';

  # package.json's test script (node --test, offline): the portal handoff parser and the soft
  # keyboard's map and diff (kyber-web-soft-keyboard.patch). Node 26: upstream's handoff tests use
  # Uint8Array.toBase64 (Node 25 and later); the build itself keeps nodejs. work/Dockerfile runs no tests.
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    ${nodejs-slim_26}/bin/node --test "test/**/*.test.js"
    runHook postCheck
  '';

  buildPhase = ''
    runHook preBuild

    cargo build --target wasm32-unknown-unknown -p kyclient-wasm --release
    wasm-bindgen --target web --no-typescript --out-dir html \
      target/wasm32-unknown-unknown/release/kyclient_wasm.wasm
    wasm-opt html/kyclient_wasm_bg.wasm -o html/kyclient_wasm_bg.wasm -Os -g

    # what kysdk/kyctl/build-wasm.sh -j packages
    cp kysdk/kyctl/kywebplayer/js/audio_worklet.js kysdk/kyctl/kywebplayer/js/spinlock.js html/

    pnpm run build

    # chart.js 4.5.1 from the bundle, not from the CDN; a Kyber naming another version fails here
    url=https://cdn.jsdelivr.net/npm/chart.js@4.5.1/dist/chart.umd.min.js
    grep -q "src=\"$url\"" html/index.html
    cp ${chartjs} html/chart.umd.min.js
    sed -i "s|src=\"$url\"|src=\"./chart.umd.min.js\"|" html/index.html

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/share/kyber
    cp -r html $out/share/kyber/webclient
    runHook postInstall
  '';

  meta = {
    description = "Kyber's web client";
    license = lib.licenses.agpl3Plus;
    platforms = [ "x86_64-linux" ];
  };
})
