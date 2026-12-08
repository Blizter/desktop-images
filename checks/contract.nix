{ self, pkgs }:

let
  seed = pkgs.runCommand "windbreak-spike-seed" {
    nativeBuildInputs = [
      pkgs.cdrkit
      pkgs.openssl
      pkgs.python3
    ];
  } ''
    mkdir -p $out/iso
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -pkeyopt ec_param_enc:named_curve -nodes -days 1 -subj /CN=spike \
      -keyout $out/tls.key -out $out/tls.crt 2>/dev/null
    cp $out/tls.crt $out/iso/tls.crt
    cp $out/tls.key $out/iso/tls.key
    printf 'test-key\n' >$out/key
    printf 'lab-admin:x:1000:1000:Lab Admin:/home/user:/bin/bash\n' >$out/passwd
    printf 'lab-admin:x:1000:\n' >$out/group
    cat >$out/session.env <<'EOF'
    HOME=/home/user
    KYBER_OIDC_ISSUER=https://id.invalid/realms/test
    KYBER_OIDC_CLIENT_ID=windbreak-desktop
    KYBER_OIDC_ALLOWED_IDENTIFIERS=test-subject
    KYBER_TLS_CERT=/run/kyber-tls/tls.crt
    KYBER_TLS_KEY=/run/kyber-tls/tls.key
    EOF
    python3 - "$out" <<'PY'
    import base64, json, pathlib, sys
    out = pathlib.Path(sys.argv[1])
    def cloud_file(path, source, mode):
        return {"path": path, "encoding": "b64", "owner": "root:user",
                "permissions": mode,
                "content": base64.b64encode((out / source).read_bytes()).decode()}
    files = [
        cloud_file("/etc/windbreak/session.env", "session.env", "0440"),
        cloud_file("/run/windbreak/identity/passwd", "passwd", "0444"),
        cloud_file("/run/windbreak/identity/group", "group", "0444"),
        cloud_file("/run/windbreak/keyring/key", "key", "0440"),
        cloud_file("/run/kyber-tls/tls.crt", "tls.crt", "0440"),
        cloud_file("/run/kyber-tls/tls.key", "tls.key", "0440"),
    ]
    (out / "iso/user-data").write_text("#cloud-config\n" + json.dumps({"write_files": files}))
    PY
    cat >$out/iso/meta-data <<'EOF'
    instance-id: iid-windbreak-spike
    local-hostname: spike
    EOF
    cat >$out/iso/network-config <<'EOF'
    version: 2
    ethernets:
      lan:
        match:
          macaddress: '52:54:00:12:34:56'
        addresses: [192.168.1.10/24]
        routes:
          - to: 0.0.0.0/0
            via: 192.168.1.2
        nameservers:
          addresses: [192.168.1.3]
    EOF
    genisoimage -quiet -volid cidata -joliet -rock -o $out/seed.iso $out/iso
  '';

  invalidSeed = pkgs.runCommand "windbreak-spike-invalid-seed" {
    nativeBuildInputs = [ pkgs.cdrkit ];
  } ''
    mkdir -p $out/iso
    cp ${seed}/iso/meta-data ${seed}/iso/network-config $out/iso/
    printf '#cloud-config\nwrite_files: []\n' >$out/iso/user-data
    genisoimage -quiet -volid cidata -joliet -rock -o $out/seed.iso $out/iso
  '';

  spikeNode = {
    imports = with self.nixosModules; [
      appliance
      session
      image-incus-vm
      ../profiles/spike.nix
    ];
    virtualisation.graphics = false;
  };
in
pkgs.testers.nixosTest {
  name = "windbreak-spike-contract";

  nodes = {
    spike = {
      imports = [ spikeNode ];
      virtualisation.emptyDiskImages = [ 1024 ];
      virtualisation.qemu.options = [ "-cdrom ${seed}/seed.iso" ];
    };
    noDisc = {
      imports = [ spikeNode ];
    };
    invalidDisc = {
      imports = [ spikeNode ];
      virtualisation.qemu.options = [ "-cdrom ${invalidSeed}/seed.iso" ];
    };
  };

  testScript = ''
    from datetime import timedelta

    noDisc.wait_for_unit("multi-user.target")
    noDisc.succeed("test $(id -u user) = 1000")
    noDisc.succeed("test $(systemctl show -p ActiveState --value windbreak-desktop) = inactive")

    # A malformed disc fails visibly without starting the desktop or stopping the VM.
    invalidDisc.wait_for_unit("multi-user.target")
    invalidDisc.succeed("systemctl is-failed windbreak-seed.service")
    invalidDisc.succeed("test $(systemctl show -p ActiveState --value windbreak-desktop) = inactive")
    invalidDisc.succeed("journalctl -b -u windbreak-seed.service | grep -q 'windbreak-seed:'")
    invalidDisc.succeed("systemctl is-active multi-user.target")

    spike.wait_for_unit("windbreak-seed.service")
    spike.wait_for_unit("windbreak-identity.service")
    spike.wait_for_unit("windbreak-desktop.service")
    spike.wait_until_succeeds("hostname | grep -qx spike")

    # Exact operator write_files paths, modes, owners, and identity.
    spike.succeed("test $(stat -c '%a:%u:%g' /etc/windbreak/session.env) = 440:0:1000")
    for path in ("/run/windbreak/identity/passwd", "/run/windbreak/identity/group"):
        spike.succeed(f"test $(stat -c '%a:%u:%g' {path}) = 444:0:1000")
    for path in ("/run/windbreak/keyring/key", "/run/kyber-tls/tls.crt", "/run/kyber-tls/tls.key"):
        spike.succeed(f"test $(stat -c '%a:%u:%g' {path}) = 440:0:1000")
    spike.succeed("getent passwd 0 | grep -q '^root:'")
    spike.succeed("getent passwd 1000 | grep -q '^lab-admin:'")
    spike.succeed("getent group 1000 | grep -q '^lab-admin:'")

    # MAC-matched static address, default route, and nameserver.
    spike.succeed("ip -4 addr show | grep -q '192.168.1.10/24'")
    spike.succeed("ip route | grep -q '^default via 192.168.1.2'")
    spike.succeed("resolvectl status | grep -q '192.168.1.3'")

    # A blank whole disk is formatted once and mounted with the contract flags.
    spike.succeed("test $(blkid -o value -s LABEL /dev/vdb) = windbreak-home")
    spike.succeed("findmnt -n -o FSTYPE /home/user | grep -qx ext4")
    spike.succeed("findmnt -n -o OPTIONS /home/user | grep -q nosuid")
    spike.succeed("findmnt -n -o OPTIONS /home/user | grep -q nodev")
    spike.succeed("test $(stat -c '%u:%g' /home/user) = 1000:1000")
    spike.succeed("test $(ps -o uid= -p $(systemctl show -p MainPID --value windbreak-desktop) | tr -d ' ') = 1000")
    pid = "$(systemctl show -p MainPID --value windbreak-desktop)"
    for path in ("/etc", "/usr", "/nix"):
        spike.fail(f"nsenter -t {pid} -m touch {path}/read-only-test")

    # The placeholder serves the disc's certificate and the readiness agent.
    spike.succeed("${pkgs.python3}/bin/python3 - <<'PY'\nimport http.client, json, ssl\nctx = ssl.create_default_context(cafile='/run/kyber-tls/tls.crt')\nctx.check_hostname = False\npage = http.client.HTTPSConnection('127.0.0.1', 8443, context=ctx, timeout=5)\npage.request('GET', '/webclient/')\nresponse = page.getresponse()\nassert response.status == 200\nassert b'NixOS spike' in response.read()\nagent = http.client.HTTPConnection('127.0.0.1', 8444, timeout=5)\nagent.request('GET', '/state')\nresponse = agent.getresponse()\nassert response.status == 200\nassert json.loads(response.read()) == {'attached': False}\nPY")
    import re
    listeners = spike.succeed("ss -lntupH")
    ports = {
        int(port)
        for line in listeners.splitlines()
        if "127.0.0." not in line and "[::1]" not in line
        for port in re.findall(r":(\d+)\s", line)
    }
    assert ports == {8443, 8444}, listeners

    # The same second disk survives a reboot without being formatted again.
    spike.succeed("echo persisted >/home/user/w0-persistence")
    spike.reboot()
    spike.wait_for_unit("windbreak-desktop.service")
    spike.succeed("grep -qx persisted /home/user/w0-persistence")

    # Losing the desktop process ends the VM within the operator's stop budget.
    spike.succeed("kill -TERM $(systemctl show -p MainPID --value windbreak-desktop)")
    spike.wait_for_shutdown(timeout=timedelta(seconds=90))
  '';
}
