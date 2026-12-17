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
}:
runCommand "kyber-smoke-${kyber.version}"
  {
    nativeBuildInputs = [ stdenv.cc.libc.bin ];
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
    # over IPC. Alone, each loads every library, reads its configuration and stops at the missing
    # controller. That is the proof they start (a loader error would say so instead).
    for prog in kyavserver kynputserver; do
      out=$($k/bin/$prog 2>&1 || true)
      echo "$out" | head -n 4
      echo "$out" | grep -q "INFO $prog - Using configuration file\|INFO $prog - No configuration file" \
        || { echo "FAIL: $prog did not start"; exit 1; }
      echo "$out" | grep -q 'IpcAddressUnavailable' || { echo "FAIL: $prog stopped for another reason"; exit 1; }
    done
    echo "programs start: ok"

    w=$k/share/kyber/webclient
    for f in index.html bundle.js kyclient_wasm.js kyclient_wasm_bg.wasm chart.umd.min.js \
      audio_worklet.js spinlock.js; do
      test -s $w/$f || { echo "FAIL: web client lacks $f"; exit 1; }
    done
    [ "$(head -c 4 $w/kyclient_wasm_bg.wasm | od -An -tx1 | tr -d ' ')" = 0061736d ] \
      || { echo "FAIL: kyclient_wasm_bg.wasm is not a wasm module"; exit 1; }
    ! grep -q 'cdn\.jsdelivr' $w/index.html || { echo "FAIL: index.html still names the CDN"; exit 1; }
    grep -q 'src="./chart.umd.min.js"' $w/index.html
    echo "web client bundle: ok"

    missing=0
    for out in ${kyber} ${kymedia} ${kynput}; do
      while IFS= read -r f; do
        report=$(ldd "$f" 2>/dev/null | grep 'not found' || true)
        if [ -n "$report" ]; then echo "$f:"; echo "$report"; missing=1; fi
      done < <(find $out -type f \( -perm -u+x -o -name '*.so*' \) ! -type l)
    done
    [ $missing = 0 ] || { echo "FAIL: missing libraries"; exit 1; }
    echo "ldd: no missing libraries"

    echo "kyber-smoke: all checks passed" | tee $out
  ''
