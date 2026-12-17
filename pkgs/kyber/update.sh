#!/usr/bin/env bash
# Re-derive pkgs/kyber/sources.json after a Kyber pin moves (see pkgs/kyber/README.md).
#
#   pkgs/kyber/update.sh                      # same pins: re-check tags and recompute the git/wrap hashes
#   KYBER_REFETCH=1 pkgs/kyber/update.sh      # also recompute the hashes it already has
#   KYSDK_COMMIT=<40 hex> KYBER_WEB_COMMIT=<40 hex> KYBER_VERSION=0.30.0 pkgs/kyber/update.sh
#
# It checks that the version's tags name the two commits (as work/Dockerfile does), walks the
# submodules at those commits (vlc and libvlcjni left out: client only), reads the meson wraps of
# kymedia, and prefetches every git repository. The cargo vendor and pnpm hashes cannot be
# computed here (they need a Linux build): it empties them, and `nix build` prints the new ones
# (README, "Updating Kyber").
set -euo pipefail

# The fetchgit hashes are those of a Linux checkout: a macOS one gave three different ones.
[ "$(uname -s)" = Linux ] || { echo "update.sh: run it on Linux (the builder), not $(uname -s)" >&2; exit 1; }

if [ -z "${KYBER_UPDATE_IN_SHELL:-}" ]; then
	export KYBER_UPDATE_IN_SHELL=1
	exec nix shell nixpkgs#git nixpkgs#jq nixpkgs#nix-prefetch-git nixpkgs#python3 nixpkgs#curl \
		-c "$0" "$@"
fi

here=$(cd "$(dirname "$0")" && pwd)
json=$here/sources.json
old() { jq -r "$1" "$json" 2>/dev/null || true; }

version=${KYBER_VERSION:-$(old .version)}
kysdk_commit=${KYSDK_COMMIT:-$(old .roots.kysdk)}
web_commit=${KYBER_WEB_COMMIT:-$(old .roots.kyber_web)}
[ -n "$version" ] && [ -n "$kysdk_commit" ] && [ -n "$web_commit" ] || {
	echo "update.sh: give KYBER_VERSION, KYSDK_COMMIT and KYBER_WEB_COMMIT" >&2
	exit 1
}

# Upstream leaves its tags unprotected: a tag that names another commit stops here.
for pin in "core/kysdk $kysdk_commit" "apps/kyber-web $web_commit"; do
	repo=${pin% *} commit=${pin#* }
	got=$(git ls-remote "https://gitlab.com/kyber/$repo.git" "refs/tags/$version^{}" | cut -f1)
	[ -n "$got" ] || got=$(git ls-remote "https://gitlab.com/kyber/$repo.git" "refs/tags/$version" | cut -f1)
	[ "$got" = "$commit" ] || { echo "$repo $version is '$got', pinned $commit" >&2; exit 1; }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export KYBER_WORK=$work KYBER_VERSION_PIN=$version KYSDK_COMMIT_PIN=$kysdk_commit WEB_COMMIT_PIN=$web_commit
export KYBER_OLD_JSON=$json

# Clone the roots and walk the submodules; vlc and libvlcjni are client-only.
git init -q "$work/kysdk"
git -C "$work/kysdk" remote add origin https://gitlab.com/kyber/core/kysdk.git
git -C "$work/kysdk" fetch -q --depth 1 "https://gitlab.com/kyber/core/kysdk.git" "$kysdk_commit"
git -C "$work/kysdk" checkout -q FETCH_HEAD
for m in kyctl kymedia kymux kynput kyutil; do
	git -C "$work/kysdk" -c protocol.file.allow=always submodule update --init --depth 1 "$m"
done
git -C "$work/kysdk/kymedia" submodule update --init --depth 1 \
	subprojects/txproto subprojects/vlc-rs subprojects/libavconv
git -C "$work/kysdk/kynput" submodule update --init --depth 1
git init -q "$work/kyber-web"
git -C "$work/kyber-web" remote add origin https://gitlab.com/kyber/apps/kyber-web.git
git -C "$work/kyber-web" fetch -q --depth 1 "https://gitlab.com/kyber/apps/kyber-web.git" "$web_commit"
git -C "$work/kyber-web" checkout -q FETCH_HEAD
# kyber-web's own kysdk submodule must be the commit already pinned: the build reuses the tree.
sub=$(git -C "$work/kyber-web" ls-tree HEAD kysdk | awk '{print $3}')
[ "$sub" = "$kysdk_commit" ] || { echo "kyber-web's kysdk is $sub, not $kysdk_commit" >&2; exit 1; }

exec python3 -I "$here/update.py"
