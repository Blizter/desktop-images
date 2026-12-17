# Fixtures shared by the VM tests: a settings disc in windbreak's exact format and a blank home disk.
{ pkgs }:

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

  emptyHome = pkgs.runCommand "windbreak-spike-empty-home" { } ''
    dd if=/dev/zero of=$out bs=1M count=16 status=none
  '';
in
{
  inherit seed emptyHome;
}
