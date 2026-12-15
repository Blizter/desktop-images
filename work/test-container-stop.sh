#!/bin/bash
# Smoke-test the published entrypoint and clean stop with only container-runtime facilities.
set -euo pipefail

image=$1
runtime=${CONTAINER_RUNTIME:-docker}
work=$(mktemp -d)
name="desktop-stop-test-$$"
server_pid=
cleanup() {
	"$runtime" rm -f "$name" >/dev/null 2>&1 || true
	[ -z "$server_pid" ] || kill "$server_pid" >/dev/null 2>&1 || true
	rm -rf "$work"
}
trap cleanup EXIT

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
	-subj /CN=desktop-stop-test-ca -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
	-pkeyopt ec_param_enc:named_curve -nodes -subj /CN=desktop.test \
	-keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null
openssl x509 -req -in "$work/tls.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial \
	-days 1 -out "$work/tls.crt" -extfile <(printf 'basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:127.0.0.1\n') 2>/dev/null
chmod 755 "$work"
chmod 644 "$work/tls.key" "$work/tls.crt"
cat /etc/ssl/certs/ca-certificates.crt "$work/ca.crt" >"$work/ca-certificates.crt"

python3 - "$work" <<'PY' &
import json
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

work = Path(sys.argv[1])
issuer = "https://127.0.0.1:9443"

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, body):
        body = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/.well-known/openid-configuration":
            self.reply(json.dumps({
                "issuer": issuer,
                "authorization_endpoint": issuer + "/authorize",
                "token_endpoint": issuer + "/token",
                "jwks_uri": issuer + "/keys",
                "userinfo_endpoint": issuer + "/userinfo",
                "response_types_supported": ["code"],
                "subject_types_supported": ["public"],
                "id_token_signing_alg_values_supported": ["RS256"],
            }))
        elif self.path == "/keys":
            self.reply('{"keys":[]}')
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, fmt, *args):
        pass

server = ThreadingHTTPServer(("127.0.0.1", 9443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(work / "tls.crt", work / "tls.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
server_pid=$!

# The update names exactly the five installed applications, and no older append update remains.
"$runtime" run --rm --entrypoint /usr/bin/python3 "$image" - <<'PY'
import re
from pathlib import Path

updates = Path("/usr/share/plasma/shells/org.kde.plasma.desktop/contents/updates")
script = (updates / "windbreak-taskbar-order.js").read_text()
match = re.search(r"\bconst pins = \[(.*?)\];", script, re.DOTALL)
assert match, "pins list not found"
launchers = re.findall(r'"([^"]+)"', match.group(1))
expected = [
    "applications:org.kde.dolphin.desktop",
    "applications:firefox-esr.desktop",
    "applications:element-desktop.desktop",
    "applications:com.nextcloud.desktopclient.nextcloud.desktop",
    "applications:vlc.desktop",
]
assert launchers == expected, launchers
assert not (updates / "windbreak-pin-apps.js").exists()
for launcher in launchers:
    desktop = Path("/usr/share/applications") / launcher.removeprefix("applications:")
    assert desktop.is_file(), desktop
print("taskbar launchers:", ", ".join(launchers))
PY

# Every external command used by stop_desktop must exist in the work image.
# shellcheck disable=SC2016 # the loop runs inside the container
"$runtime" run --rm --entrypoint /bin/bash "$image" -c \
	'for command in awk dbus-send sleep timeout; do command -v "$command"; done'

"$runtime" run -d --name "$name" --network host \
	-e KYBER_OIDC_ISSUER=https://127.0.0.1:9443 \
	-e KYBER_OIDC_CLIENT_ID=desktop \
	-e KYBER_OIDC_ALLOWED_IDENTIFIERS=test-subject \
	-e KYBER_TLS_CERT=/test/tls.crt -e KYBER_TLS_KEY=/test/tls.key \
	-v "$work/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt:ro" \
	-v "$work/tls.crt:/test/tls.crt:ro" -v "$work/tls.key:/test/tls.key:ro" \
	"$image" >/dev/null

for _ in $(seq 90); do
	if curl -k -fsS -o /dev/null https://127.0.0.1:8443/webclient/ 2>/dev/null; then
		break
	fi
	if [ "$("$runtime" inspect -f '{{.State.Running}}' "$name")" != true ]; then
		"$runtime" logs "$name" >&2
		exit 1
	fi
	sleep 1
done
curl -k -fsS -o /dev/null https://127.0.0.1:8443/webclient/

# A process outside Plasma verifies that the container's whole cgroup is signalled.
"$runtime" exec --user 1000:1000 -d "$name" python3 -c \
	'import os, signal, time
def stop(_, __):
    print("CONTAINER TEST APP: SIGTERM", flush=True)
    fd = os.open("/home/user/container-clean", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    os.write(fd, b"clean\n")
    os.close(fd)
    os._exit(0)
signal.signal(signal.SIGTERM, stop)
with open("/home/user/container-app.pid", "w") as stream:
    stream.write(str(os.getpid()))
print("CONTAINER TEST APP: ready", flush=True)
while True:
    time.sleep(1)'
app_pid=$("$runtime" exec --user 1000:1000 "$name" cat /home/user/container-app.pid)
"$runtime" exec --user 1000:1000 "$name" kill -0 "$app_pid"

start=$(date +%s)
"$runtime" stop -t 30 "$name" >/dev/null
elapsed=$(($(date +%s) - start))
"$runtime" logs "$name" >"$work/container.log" 2>&1
cat "$work/container.log"
"$runtime" cp "$name:/home/user/container-clean" "$work/container-clean" >/dev/null
ls -l "$work/container-clean"
cat "$work/container-clean"
grep -q clean "$work/container-clean"
exit_code=$("$runtime" inspect -f '{{.State.ExitCode}}' "$name")
echo "container exit code: $exit_code; stop time: ${elapsed}s"
[ "$exit_code" = 0 ]
[ "$elapsed" -lt 30 ]

python3 - "$work/container.log" <<'PY'
import sys

lines = open(sys.argv[1]).readlines()
app = next((i for i, line in enumerate(lines, 1) if "SIGTERM application" in line), None)
bus = next((i for i, line in enumerate(lines, 1) if "SIGTERM session D-Bus" in line), None)
python_app = any("SIGTERM application" in line and "(python3)" in line for line in lines)
print(f"stop log order: application={app}, session D-Bus={bus}; python={python_app}")
assert python_app and app is not None and bus is not None and app < bus
PY
echo "container clean stop: ${elapsed}s"
