#!/usr/bin/env bash
# tag-guard.sh <image:tag> <manifest digest> [oras options]: a published tag never moves.
# Prints `absent` (the tag does not exist: publish) or `same` (it already holds this manifest: skip)
# and exits 0. Exits 1 when the tag holds another manifest, and 2 when the registry could not be
# read for any other reason (denied, network): an unknown state never publishes.
set -uo pipefail

ref=$1
digest=$2
shift 2

if ! out=$(oras manifest fetch --descriptor "$@" "$ref" 2>&1); then
  if grep -q 'not found' <<<"$out"; then
    echo absent
    exit 0
  fi
  echo "::error::cannot read $ref: $out" >&2
  exit 2
fi
remote=$(jq -r .digest <<<"$out")
if [ "$remote" = "$digest" ]; then
  echo same
  exit 0
fi
echo "::error::$ref already holds $remote, not $digest: a published tag is immutable. Re-run only a run that published nothing, or push a new commit." >&2
exit 1
