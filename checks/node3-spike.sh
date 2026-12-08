#!/bin/sh
# W0 node3 spike. Run only after the NixOS artifact is built and imported.
# Creates one VM and one reusable home volume; no other instance or volume is touched.

R=node3
P=desktops
VM=spike-nixos-1
VOL=spike-nixos-home
POOL=homes
ALIAS=spike/desktop-nixos-vm
ROOTSIZE=40GiB
IP=10.30.3.100
MAC=10:66:6a:53:50:4b
GW=10.30.0.1
SUB=6504f9b8-a2d5-4259-b286-f86225676044
CERT=${TMPDIR:-/tmp}/spike-nixos-tls.crt

say() { printf '%s\n' "$*"; }
die() { say "STOP: $*" >&2; exit 1; }
command -v incus >/dev/null 2>&1 || die "incus is not on PATH: run inside infrastructure's nix develop"
command -v openssl >/dev/null 2>&1 || die "openssl is not on PATH"
command -v python3 >/dev/null 2>&1 || die "python3 is not on PATH"
exists() { incus query "$R:/1.0/instances/$VM?project=$P" >/dev/null 2>&1; }

case "${1:-}" in
create)
  exists && die "$VM already exists on $R; run 'delete' first"
  incus query "$R:/1.0/images/aliases/$ALIAS?project=$P" >/dev/null 2>&1 || die "image alias $ALIAS not found in project $P"
  W=$(mktemp -d) || die "no temp dir"
  trap 'rm -rf "$W"' EXIT
  umask 077
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -pkeyopt ec_param_enc:named_curve -nodes -days 3 \
    -subj /CN=spike -addext subjectAltName=DNS:spike.windbreak.svc \
    -keyout "$W/tls.key" -out "$W/tls.crt" 2>/dev/null || die "could not make the TLS pair"
  head -c 32 /dev/urandom | base64 >"$W/key"
  printf 'HOME=/home/user\nKYBER_OIDC_ISSUER=https://id.wewindemo.com/realms/lab\nKYBER_OIDC_CLIENT_ID=windbreak-desktop\nKYBER_OIDC_ALLOWED_IDENTIFIERS=%s\nKYBER_DATAPLANE_PORT=20999\nKYBER_TLS_CERT=/run/kyber-tls/tls.crt\nKYBER_TLS_KEY=/run/kyber-tls/tls.key\nWINDBREAK_SPIKE_STOP_AFTER=600\n' "$SUB" >"$W/session.env"
  printf 'lab-admin:x:1000:1000:Lab Admin:/home/user:/bin/bash\n' >"$W/passwd"
  printf 'lab-admin:x:1000:\n' >"$W/group"

  python3 -I -c '
import base64, json, sys
w = sys.argv[1]
def f(path, src, mode):
    return {"path": path, "encoding": "b64", "owner": "root:user", "permissions": mode,
            "content": base64.b64encode(open(w + "/" + src, "rb").read()).decode()}
files = [f("/etc/windbreak/session.env", "session.env", "0440"),
         f("/run/windbreak/identity/passwd", "passwd", "0444"),
         f("/run/windbreak/identity/group", "group", "0444"),
         f("/run/windbreak/keyring/key", "key", "0440"),
         f("/run/kyber-tls/tls.crt", "tls.crt", "0440"),
         f("/run/kyber-tls/tls.key", "tls.key", "0440")]
print("#cloud-config\n" + json.dumps({"write_files": files}))
' "$W" >"$W/user-data" || die "could not build user data"
  printf 'version: 2\nethernets:\n  lan:\n    match:\n      macaddress: %s\n    addresses: [%s/16]\n    routes:\n      - to: 0.0.0.0/0\n        via: %s\n    nameservers:\n      addresses: [%s]\n' "$MAC" "$IP" "$GW" "$GW" >"$W/network-config"

  incus init "$R:$ALIAS" "$R:$VM" --vm --project "$P" -p session -d root,size="$ROOTSIZE" \
    -c limits.cpu=6 -c limits.memory=16GiB -c security.secureboot=false \
    -c user.windbreak.owner=spike -c user.windbreak.session="$VM" -c user.windbreak.user=spike-nixos \
    -c cloud-init.user-data="$(cat "$W/user-data")" \
    -c cloud-init.network-config="$(cat "$W/network-config")" || die "incus init failed"
  incus config device override "$R:$VM" eth0 ipv4.address="$IP" hwaddr="$MAC" --project "$P" || die "could not set the NIC"
  incus config device add "$R:$VM" cloud-init disk source=cloud-init:config --project "$P" || die "could not add the settings disc"
  if ! incus query "$R:/1.0/storage-pools/$POOL/volumes/custom/$VOL?project=$P" >/dev/null 2>&1; then
    incus storage volume create "$R:$POOL" "$VOL" --type=block size=20GiB --project "$P" || die "could not create the home volume"
  else
    say "Reusing $VOL (home persistence case)."
  fi
  incus config device add "$R:$VM" home disk pool="$POOL" source="$VOL" --project "$P" || die "could not attach the home"
  cp "$W/tls.crt" "$CERT"
  date -u '+started at %H:%M:%S UTC'
  incus start "$R:$VM" --project "$P" || die "start failed: run 'status', then 'console'"
  say "Certificate for the throwaway Gateway: $CERT"
  ;;

status)
  exists || die "$VM does not exist"
  incus query "$R:/1.0/instances/$VM?project=$P" | python3 -I -c '
import json, sys
i = json.load(sys.stdin)
print("state:", i["status"], "(code %s)" % i["status_code"])
print("address:", i["expanded_devices"].get("eth0", {}).get("ipv4.address"))
print("MAC:", i["expanded_devices"].get("eth0", {}).get("hwaddr"))
print("devices:", ", ".join(sorted(i["expanded_devices"])))
'
  ;;

watch)
  exists || die "$VM does not exist"
  OUT=${TMPDIR:-/tmp}/spike-nixos-console.log
  say "Watching for 6 minutes; console log: $OUT"
  i=0
  while [ "$i" -lt 36 ]; do
    i=$((i+1))
    incus console "$R:$VM" --project "$P" --show-log >"$OUT.new" 2>/dev/null
    if [ -s "$OUT.new" ]; then mv "$OUT.new" "$OUT"; else rm -f "$OUT.new"; fi
    st=$(incus query "$R:/1.0/instances/$VM?project=$P" 2>/dev/null | python3 -I -c "import json,sys; print(json.load(sys.stdin)[\"status\"])" 2>/dev/null)
    say "$(date -u +%H:%M:%S) state=$st"
    [ "$st" = Stopped ] && break
    sleep 10
  done
  ;;

console)
  exists || die "$VM does not exist"
  say "Leave the console with ctrl+a then q."
  incus console "$R:$VM" --project "$P"
  ;;

log)
  exists || die "$VM does not exist"
  incus console "$R:$VM" --project "$P" --show-log | tail -n 100
  ;;

delete)
  exists || die "$VM does not exist"
  incus delete "$R:$VM" --force --project "$P" || die "delete failed"
  say "VM deleted; home volume $VOL remains."
  ;;

purge)
  if exists; then incus delete "$R:$VM" --force --project "$P" || die "delete failed"; fi
  if incus query "$R:/1.0/storage-pools/$POOL/volumes/custom/$VOL?project=$P" >/dev/null 2>&1; then
    incus storage volume delete "$R:$POOL" "$VOL" --project "$P" || die "could not delete $VOL"
  fi
  rm -f "$CERT"
  say "Removed $VM and $VOL."
  ;;

*)
  say "usage: sh $0 create|status|watch|console|log|delete|purge"
  ;;
esac
