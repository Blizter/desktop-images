# What the Kyber package must keep doing: its three programs start, the web client bundle is
# whole and serves chart.js from itself, and nothing in the closure links a missing library.
{
  lib,
  runCommand,
  stdenv,
  kyber,
  kymedia,
  kynput,
  kyber-web,
  openssl,
  curl,
  binutils-unwrapped,
  wabt,
}:
runCommand "kyber-smoke-${kyber.version}"
  {
    nativeBuildInputs = [
      stdenv.cc.libc.bin
      openssl
      curl
      binutils-unwrapped
      wabt
    ];
  }
  ''
    export HOME=$TMPDIR
    k=${kyber}

    for prog in kycontroller kyavserver kynputserver jwt-gen; do
      test -x $k/bin/$prog || { echo "FAIL: no $prog in bin"; exit 1; }
    done
    $k/bin/kycontroller --help | head -n 5
    $k/bin/kycontroller --help | grep -q 'Usage: kycontroller'
    $k/bin/jwt-gen --help > /dev/null
    # kyavserver and kynputserver take no options: kycontroller starts them and they talk to it
    # over IPC. Alone, each loads every library, finds no configuration file (it says so) and stops
    # at the missing controller. That is the proof they start (a loader error would say so instead).
    for prog in kyavserver kynputserver; do
      log=$($k/bin/$prog 2>&1 || true)
      echo "$log" | head -n 4
      echo "$log" | grep -q "INFO $prog - Using configuration file\|INFO $prog - No configuration file" \
        || { echo "FAIL: $prog did not start"; exit 1; }
      echo "$log" | grep -q 'IpcAddressUnavailable' || { echo "FAIL: $prog stopped for another reason"; exit 1; }
    done
    echo "programs start: ok"

    # the patched txproto source (work/patches/txproto-lost-wakeup.patch) is what kymedia compiled
    grep -q '^txproto-lost-wakeup.patch applied; txproto src/utils.c sha256 [0-9a-f]\{64\}$' \
      ${kymedia}/share/kymedia/patches-applied \
      || { echo "FAIL: kymedia does not record the txproto patch"; exit 1; }
    echo "txproto patch recorded: ok"

    # the encoders the session uses are in FFmpeg
    strings ${kymedia}/lib/libavcodec.so > avcodec.strings
    for enc in libx264 libopus; do
      grep -qx $enc avcodec.strings \
        || { echo "FAIL: libavcodec lacks $enc"; exit 1; }
    done
    echo "libavcodec has libx264 and libopus: ok"

    w=$k/share/kyber/webclient
    for f in index.html bundle.js kyclient_wasm.js kyclient_wasm_bg.wasm chart.umd.min.js \
      audio_worklet.js spinlock.js; do
      test -s $w/$f || { echo "FAIL: web client lacks $f"; exit 1; }
    done
    [ "$(head -c 4 $w/kyclient_wasm_bg.wasm | od -An -tx1 | tr -d ' ')" = 0061736d ] \
      || { echo "FAIL: kyclient_wasm_bg.wasm is not a wasm module"; exit 1; }
    ! grep -q 'cdn\.jsdelivr' $w/index.html || { echo "FAIL: index.html still names the CDN"; exit 1; }
    grep -q 'src="./chart.umd.min.js"' $w/index.html
    wasm-validate $w/kyclient_wasm_bg.wasm
    echo "web client bundle: ok"

    # kycontroller serves the bundle over https. With the watchdog on it starts kyavserver, which
    # needs an X server and PulseAudio and takes the controller down with it; `watchdog = false`
    # turns audio and video off and leaves the web server, which is what is checked here.
    openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 2 \
      -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 2>/dev/null
    cat > kyber.toml <<EOT
    [kycontroller]
    port = 18443
    listen_mode = "ipv4"
    tls_cert = "$PWD/cert.pem"
    tls_key = "$PWD/key.pem"
    webclient = "$w"
    watchdog = false
    tray = false
    [kycontroller.auth.basic]
    enabled = false
    [kycontroller.auth.jwt]
    enabled = false
    EOT
    $k/bin/kycontroller -c $PWD/kyber.toml > controller.log 2>&1 &
    controller=$!
    ok=
    for _ in $(seq 50); do
      if curl -sk --fail https://127.0.0.1:18443/webclient/ -o index.out; then ok=1; break; fi
      sleep 0.2
    done
    if [ -z "$ok" ]; then cat controller.log; kill $controller; echo "FAIL: kycontroller does not serve /webclient/"; exit 1; fi
    cmp index.out $w/index.html
    curl -sk --fail https://127.0.0.1:18443/webclient/bundle.js | cmp - $w/bundle.js
    # the built-in default (next to the executable) finds the same bundle
    kill $controller
    test "$(readlink -f $k/webclient)" = "$(readlink -f $w)"
    echo "kycontroller serves /webclient/ over https: ok"

    missing=0
    for dir in ${kyber} ${kymedia} ${kynput}; do
      while IFS= read -r f; do
        report=$(ldd "$f" 2>/dev/null | grep 'not found' || true)
        if [ -n "$report" ]; then echo "$f:"; echo "$report"; missing=1; fi
      done < <(find $dir -type f \( -perm -u+x -o -name '*.so*' \) ! -type l)
    done
    [ $missing = 0 ] || { echo "FAIL: missing libraries"; exit 1; }
    echo "ldd: no missing libraries"

    echo "kyber-smoke: all checks passed" | tee $out
  ''
