# Fixtures shared by the VM tests: a settings disc in windbreak's exact format and a blank home disk.
{ pkgs }:

let
  # The operator's settings disc. `sessionEnv` is the content of /etc/windbreak/session.env.
  mkSeed = name: sessionEnv: networkConfig: mkSeedWith { inherit name sessionEnv networkConfig; };
  mkSeedWith = { name, sessionEnv, networkConfig, tls ? true, extraFiles ? [ ] }: pkgs.runCommand name {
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
    ${sessionEnv}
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
    ]
    for path, source, mode in ${builtins.toJSON (map (f: [ f.path (toString f.source) f.mode ]) extraFiles)}:
        files.append(cloud_file(path, source, mode))
    if ${if tls then "True" else "False"}:
        files += [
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
    ${networkConfig}
    EOF
    genisoimage -quiet -volid cidata -joliet -rock -o $out/seed.iso $out/iso
  '';

  defaultEnv = ''
    HOME=/home/user
    KYBER_OIDC_ISSUER=https://id.invalid/realms/test
    KYBER_OIDC_CLIENT_ID=windbreak-desktop
    KYBER_OIDC_ALLOWED_IDENTIFIERS=test-subject
    KYBER_TLS_CERT=/run/kyber-tls/tls.crt
    KYBER_TLS_KEY=/run/kyber-tls/tls.key
  '';
  # The operator's network settings: v2, one MAC match, a static address, a default route and DNS.
  mkNetwork = { address, gateway, dns }: ''
    version: 2
    ethernets:
      lan:
        match:
          macaddress: '52:54:00:12:34:56'
        addresses: [${address}]
        routes:
          - to: 0.0.0.0/0
            via: ${gateway}
        nameservers:
          addresses: [${dns}]
  '';
  defaultNetwork = mkNetwork { address = "192.168.1.10/24"; gateway = "192.168.1.2"; dns = "192.168.1.3"; };
  seed = mkSeed "windbreak-spike-seed" defaultEnv defaultNetwork;

  emptyHome = pkgs.runCommand "windbreak-spike-empty-home" { } ''
    dd if=/dev/zero of=$out bs=1M count=16 status=none
  '';

  # A stand-in for the realm's identity provider, for a session that starts Kyber with OIDC (it
  # fetches the realm's keys over https when it starts): a CA, a certificate for localhost, a
  # signing key, the discovery and key documents under /realms/test, and one token for the subject
  # the session lets in (what a signed-in client presents), and the tokens it must refuse: another
  # subject, another audience, one that has expired.
  mkIdp = { host ? "localhost", ip ? null }: pkgs.runCommand "windbreak-test-idp-${host}" {
    nativeBuildInputs = [ (pkgs.python3.withPackages (python: [ python.cryptography ])) ];
    IDP_HOST = host;
    IDP_IP = if ip == null then "" else ip;
  } ''
    mkdir -p $out/www/realms/test/.well-known
    python3 - $out <<'PY'
    import base64, datetime, json, os, pathlib, sys
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
    from cryptography.x509.oid import NameOID

    out = pathlib.Path(sys.argv[1])
    import ipaddress
    issuer = f"https://{os.environ['IDP_HOST']}:9443/realms/test"
    b64 = lambda data: base64.urlsafe_b64encode(data).rstrip(b"=").decode()
    before = datetime.datetime(2020, 1, 1)
    after = datetime.datetime(2099, 1, 1)

    def name(common):
        return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common)])

    def pem_key(key):
        return key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())

    ca_key = ec.generate_private_key(ec.SECP256R1())
    ca = (x509.CertificateBuilder().subject_name(name("windbreak test CA")).issuer_name(name("windbreak test CA"))
          .public_key(ca_key.public_key()).serial_number(1).not_valid_before(before).not_valid_after(after)
          .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
          .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
          .sign(ca_key, hashes.SHA256()))
    server_key = ec.generate_private_key(ec.SECP256R1())
    server = (x509.CertificateBuilder().subject_name(name(os.environ["IDP_HOST"])).issuer_name(ca.subject)
              .public_key(server_key.public_key()).serial_number(2).not_valid_before(before).not_valid_after(after)
              .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address(os.environ["IDP_IP"]))] if os.environ["IDP_IP"] else [x509.DNSName(os.environ["IDP_HOST"])]), critical=False)
              .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
              .sign(ca_key, hashes.SHA256()))
    (out / "ca.crt").write_bytes(ca.public_bytes(serialization.Encoding.PEM))
    (out / "server.crt").write_bytes(server.public_bytes(serialization.Encoding.PEM))
    (out / "server.key").write_bytes(pem_key(server_key))

    signing = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    numbers = signing.public_key().public_numbers()
    jwk = {"kty": "RSA", "kid": "test", "use": "sig", "alg": "RS256",
           "n": b64(numbers.n.to_bytes(256, "big")), "e": b64(numbers.e.to_bytes(3, "big"))}
    www = out / "www/realms/test"
    (www / "jwks.json").write_text(json.dumps({"keys": [jwk]}))
    (www / ".well-known/openid-configuration").write_text(json.dumps({"issuer": issuer, "jwks_uri": issuer + "/jwks.json"}))
    header = b64(json.dumps({"alg": "RS256", "typ": "JWT", "kid": "test"}).encode())

    def mint(sub, aud, exp):
        claims = b64(json.dumps({"iss": issuer, "sub": sub, "aud": aud, "azp": aud, "iat": 1767225600, "exp": exp}).encode())
        signature = signing.sign(f"{header}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
        return f"{header}.{claims}.{b64(signature)}"

    (out / "token").write_text(mint("test-subject", "windbreak-desktop", 4070908800))
    (out / "token-other-subject").write_text(mint("someone-else", "windbreak-desktop", 4070908800))
    (out / "token-other-audience").write_text(mint("test-subject", "another-client", 4070908800))
    (out / "token-expired").write_text(mint("test-subject", "windbreak-desktop", 1767225601))

    # Tokens a verifier must refuse: another issuer (signed with the right key), no signature at all
    # (alg none), an HMAC made with the public key's modulus as the secret (the classic confusion), and
    # a signature by a foreign key that carries the right key id.
    import hashlib, hmac
    def claims_for(iss):
        return b64(json.dumps({"iss": iss, "sub": "test-subject", "aud": "windbreak-desktop", "azp": "windbreak-desktop", "iat": 1767225600, "exp": 4070908800}).encode())

    def sign_with(key, head, iss):
        c = claims_for(iss)
        return f"{head}.{c}.{b64(key.sign(f'{head}.{c}'.encode(), padding.PKCS1v15(), hashes.SHA256()))}"

    (out / "token-wrong-issuer").write_text(sign_with(signing, header, "https://localhost:9443/realms/other"))
    none_header = b64(json.dumps({"alg": "none", "typ": "JWT"}).encode())
    (out / "token-alg-none").write_text(f"{none_header}.{claims_for(issuer)}.")
    hs_header = b64(json.dumps({"alg": "HS256", "typ": "JWT", "kid": "test"}).encode())
    hs_body = f"{hs_header}.{claims_for(issuer)}"
    secret = signing.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
    (out / "token-hs256").write_text(f"{hs_body}.{b64(hmac.new(secret, hs_body.encode(), hashlib.sha256).digest())}")
    foreign = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    (out / "token-foreign-key").write_text(sign_with(foreign, header, issuer))
    PY
  '';

  idp = mkIdp { };

  idpServer = pkgs.writeText "windbreak-test-idp.py" ''
    import http.server, ssl, sys
    root = sys.argv[1]
    class Handler(http.server.SimpleHTTPRequestHandler):
        # HTTP/1.1 with Content-Length: the connection stays open until the client closes it, as a real
        # provider's does. (HTTP/1.0 made this server close every connection itself.)
        protocol_version = "HTTP/1.1"
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=root + "/www", **kwargs)
        def setup(self):
            # The handshake happens here, in the connection's own thread: a peer that connects and says
            # nothing must not block the accept loop.
            self.request.settimeout(10)
            self.request.do_handshake()
            super().setup()
        def guess_type(self, path):
            return "application/json"
    class Server(http.server.ThreadingHTTPServer):
        daemon_threads = True
        def shutdown_request(self, request):
            # Send TLS close_notify before the socket closes: Kyber's key fetch fails without it.
            try:
                request.settimeout(2)
                request.unwrap()
            except Exception:
                pass
            super().shutdown_request(request)
    server = Server(("127.0.0.1", 9443), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(root + "/server.crt", root + "/server.key")
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    server.serve_forever()
  '';
in
{
  inherit seed emptyHome mkSeed mkSeedWith mkNetwork defaultNetwork idp mkIdp idpServer;
}
