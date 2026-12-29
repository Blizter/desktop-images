#!/usr/bin/env bash
# publish-copy.sh <layout:tag> <registry image:tag> <registry config>: copies the manifest built into the
# OCI layout to the registry, with the same bytes (so the same digest). The one place the publish
# flags live: branch runs call it too (see "Exercise the publish copy" in nix.yml).
set -euo pipefail

oras cp --from-oci-layout "$1" --to-registry-config "$3" "$2"
