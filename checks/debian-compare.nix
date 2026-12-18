# Investigation (not a gate): the same first-picture measurement against the lab-proven Debian VM
# image (same Kyber 0.29.0 pins, built by work/Dockerfile and vm/mkosi.conf), booted under QEMU/KVM on
# the builder with the same kind of settings disc and the same stand-in identity provider (on the host,
# reached through QEMU's user network as https://10.0.2.2:9443). A headless Chromium on the builder
# opens the web client through port forwards (TCP and UDP 8443) and `kyber_cycles.py` times sessions
# over WebSocket. The Debian image has no shell for us: the browser's console is the evidence.
#
# Run: debian-compare QCOW2 ITERATIONS CYCLES [debian|nix]   (on a machine with /dev/kvm; writes one JSON line per iteration)
{ self, pkgs }:

let
  inherit (import ./fixtures.nix { inherit pkgs; }) mkSeedWith mkNetwork mkIdp idpServer;
  idp = mkIdp { host = "10.0.2.2"; ip = "10.0.2.2"; };
  seed = mkSeedWith {
    name = "debian-compare-seed";
    networkConfig = mkNetwork { address = "10.0.2.15/24"; gateway = "10.0.2.2"; dns = "10.0.2.3"; };
    extraFiles = [ { path = "/etc/windbreak/idp-ca.crt"; source = "${idp}/ca.crt"; mode = "0444"; } ];
    sessionEnv = ''
      HOME=/home/user
      KYBER_OIDC_ISSUER=https://10.0.2.2:9443/realms/test
      KYBER_OIDC_CLIENT_ID=windbreak-desktop
      KYBER_OIDC_ALLOWED_IDENTIFIERS=test-subject
      KYBER_TLS_CERT=/run/kyber-tls/tls.crt
      KYBER_TLS_KEY=/run/kyber-tls/tls.key
      SSL_CERT_FILE=/etc/windbreak/idp-ca.crt
      KYBER_LOG_LEVEL=info
    '';
  };
  seedNix = mkSeedWith {
    name = "debian-compare-seed-nix";
    networkConfig = mkNetwork { address = "10.0.2.15/24"; gateway = "10.0.2.2"; dns = "10.0.2.3"; };
    sessionEnv = ''
      HOME=/home/user
      KYBER_OIDC_ISSUER=https://10.0.2.2:9443/realms/test
      KYBER_OIDC_CLIENT_ID=windbreak-desktop
      KYBER_OIDC_ALLOWED_IDENTIFIERS=test-subject
      KYBER_TLS_CERT=/run/kyber-tls/tls.crt
      KYBER_TLS_KEY=/run/kyber-tls/tls.key
      KYBER_LOG_LEVEL=info
    '';
  };
  python = pkgs.python3;
in
{
  debian-compare = pkgs.writeShellScriptBin "debian-compare" ''
    set -eu
    export PATH=${pkgs.lib.makeBinPath [ pkgs.qemu_kvm pkgs.coreutils pkgs.chromium python pkgs.procps pkgs.gnugrep ]}:$PATH
    qcow=$1
    iterations=''${2:-10}
    cycles=''${3:-30}
    kind=''${4:-debian}
    if [ "$kind" = nix ]; then seed=${seedNix}; else seed=${seed}; fi
    work=$(mktemp -d /var/tmp/debian-compare.XXXXXX)
    ${python}/bin/python3 ${idpServer} ${idp} &
    idp_pid=$!
    trap 'kill $idp_pid 2>/dev/null || true; pkill -f "qemu-system-x86_64.*debian-compare" 2>/dev/null || true' EXIT
    token=$(cat ${idp}/token)
    for i in $(seq 0 $((iterations - 1))); do
      rm -f $work/overlay.qcow2 $work/home.raw
      qemu-img create -q -f qcow2 -b "$qcow" -F qcow2 $work/overlay.qcow2
      truncate -s 2G $work/home.raw
      qemu-system-x86_64 -name debian-compare -enable-kvm -cpu host -machine q35 -m 6144 -smp 4 \
        -drive if=pflash,format=raw,readonly=on,file=${pkgs.OVMF.fd}/FV/OVMF_CODE.fd \
        -drive if=pflash,format=raw,file=$(cp ${pkgs.OVMF.fd}/FV/OVMF_VARS.fd $work/vars.fd && chmod u+w $work/vars.fd && echo $work/vars.fd) \
        -drive file=$work/overlay.qcow2,if=virtio,format=qcow2 \
        -device virtio-scsi-pci,id=scsi0 \
        -drive file=$work/home.raw,if=none,id=home,format=raw -device scsi-hd,drive=home,serial=incus_home,bus=scsi0.0 \
        -drive file=$seed/seed.iso,if=none,id=seed,media=cdrom,readonly=on,format=raw -device scsi-cd,drive=seed,bus=scsi0.0 \
        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:8443-:8443,hostfwd=udp:127.0.0.1:8443-:8443,hostfwd=tcp:127.0.0.1:8444-:8444 \
        -device virtio-net-pci,netdev=n0,mac=52:54:00:12:34:56 \
        -display none -serial file:$work/serial.log -monitor none &
      vm=$!
      ok=
      for _ in $(seq 300); do
        if python3 -c "
import ssl, urllib.request
c = ssl.create_default_context(); c.check_hostname = False; c.verify_mode = ssl.CERT_NONE
urllib.request.urlopen('https://127.0.0.1:8443/webclient/', context=c, timeout=3)" 2>/dev/null; then ok=1; break; fi
        sleep 1
      done
      echo "ITERATION $i web client served: ''${ok:-no}"
      if [ -n "$ok" ]; then
        sleep 20 # the desktop settles, as in the Nix test (which waits for the panel)
        chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors \
          --autoplay-policy=no-user-gesture-required --window-size=1920,1080 \
          --remote-debugging-port=9222 --user-data-dir=$work/chrome about:blank >$work/chromium.log 2>&1 &
        chrome=$!
        for _ in $(seq 60); do python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')" 2>/dev/null && break; sleep 1; done
        rm -f /tmp/probe.stop
        python3 ${./browser_probe.py} "https://127.0.0.1:8443/webclient/#kyber=$token" 50 - >$work/probe.json 2>$work/probe.err || true
        grep -a '^EVENT' $work/probe.err | grep -a -i -E 'video|codec|keyframe|canvas|webtransport|Session started|Streaming|first|skipped' | cut -c1-200 | sed "s/^/ITERATION $i CLIENT /"
        first=$(grep -a '^{"at"' $work/probe.err | grep -a -m1 '"w": 1920, "h": 1080' | sed 's/^{"at": \([0-9]*\).*/\1/')
        echo "RESULT {\"iteration\": $i, \"browser_first_picture_s\": ''${first:-null}}"
        kill $chrome 2>/dev/null || true
        python3 ${./kyber_cycles.py} ${idp}/token $cycles 20000000 2>&1 | grep -a '^{' | sed "s/^/ITERATION $i WS /" || true
      fi
      kill $vm 2>/dev/null || true
      wait $vm 2>/dev/null || true
    done
  '';
}
