#!/usr/bin/env bash
# tag-guard-test.sh: the three outcomes of tag-guard.sh (plus an unreadable registry), against a public
# tag that exists. Reads only, never pushes. Needs oras and jq.
set -uo pipefail

dir=$(dirname "$0")
ref=ghcr.io/oras-project/oras:v1.3.6
real=$(oras manifest fetch --descriptor "$ref" | jq -r .digest)
wrong=sha256:0000000000000000000000000000000000000000000000000000000000000000
failed=0

expect() { # expect <label> <exit> <output> <command...>
  local label=$1 want_status=$2 want_out=$3 out status
  shift 3
  out=$("$@" 2>/dev/null)
  status=$?
  if [ "$status" = "$want_status" ] && [ "$out" = "$want_out" ]; then
    echo "ok    $label (exit $status, '$out')"
  else
    echo "FAIL  $label: exit $status '$out', wanted $want_status '$want_out'"
    failed=1
  fi
}

expect "absent tag" 0 absent "$dir/tag-guard.sh" ghcr.io/oras-project/oras:no-such-tag "$real"
expect "same digest" 0 same "$dir/tag-guard.sh" "$ref" "$real"
expect "other digest" 1 "" "$dir/tag-guard.sh" "$ref" "$wrong"
expect "unreadable (denied)" 2 "" "$dir/tag-guard.sh" ghcr.io/oras-project/no-such-repo-zz:v1 "$real"
exit "$failed"
