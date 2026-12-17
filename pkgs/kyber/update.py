"""Writes pkgs/kyber/sources.json. Run through update.sh, which sets the environment and the clones."""

import configparser
import hashlib
import json
import os
import posixpath
import re
import subprocess
import sys
from pathlib import Path

URL_RE = re.compile(r"^https://[A-Za-z0-9._/~-]+$")
REV_RE = re.compile(r"^[0-9a-f]{40}$")

work = Path(os.environ["KYBER_WORK"])
old_path = Path(os.environ["KYBER_OLD_JSON"])
old = json.loads(old_path.read_text()) if old_path.exists() else {}

# Wraps only the client side (VLC) asks for: kymedia is configured with -Dbuild_client=disabled.
CLIENT_ONLY_WRAPS = {"ogg", "samplerate"}
# Submodules left out, as in work/Dockerfile.
SKIPPED = {"subprojects/vlc", "subprojects/libvlcjni"}


def run(*args, cwd=None):
    return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True).stdout


def old_hash(url, rev):
    for entry in old.get("git", []) + old.get("wrapGit", []) + [old.get("web", {})]:
        if entry.get("url") == url and entry.get("rev") == rev and entry.get("hash"):
            return entry["hash"]
    return None


def prefetch(url, rev):
    """The hash fetchgit (nixpkgs as pinned by flake.lock) gives: nix-prefetch-git does not agree
    on repositories that have submodules. url and rev come from upstream files: checked, and
    passed as arguments, never pasted into the expression."""
    if not URL_RE.match(url) or not REV_RE.match(rev):
        sys.exit(f"refusing url {url!r} rev {rev!r}: not an https URL and a 40-hex commit")
    cached = None if os.environ.get("KYBER_REFETCH") else old_hash(url, rev)
    if cached:
        return cached
    expr = (
        "{ url, rev, root }: let f = builtins.getFlake root; pkgs = import f.inputs.nixpkgs { }; "
        'in pkgs.fetchgit { name = "kyber-prefetch-src"; inherit url rev; fetchSubmodules = false; hash = ""; }'
    )
    res = subprocess.run(
        ["nix", "build", "--no-link", "--impure", "--expr", expr,
         "--argstr", "url", url, "--argstr", "rev", rev, "--argstr", "root", os.environ["KYBER_REPO_ROOT"]],
        capture_output=True, text=True,
    )
    m = re.search(r"got:\s+(sha256-\S+)", res.stderr)
    if not m:
        sys.exit(f"prefetch {url} {rev} failed:\n{res.stderr}")
    return m.group(1)


def resolve(base, rel):
    if re.match(r"^[a-z]+://", rel):
        return rel
    scheme, rest = base.split("://", 1)
    return scheme + "://" + posixpath.normpath(posixpath.join(rest, rel))


def submodules(repo, repo_url):
    """(path, url, commit) of each submodule of a checkout, skipping the client-only ones."""
    gm = repo / ".gitmodules"
    if not gm.exists():
        return []
    cp = configparser.ConfigParser()
    cp.read(gm)
    found = []
    for section in cp.sections():
        path = cp[section]["path"]
        if path in SKIPPED:
            continue
        tree = run("git", "ls-tree", "HEAD", path, cwd=repo).split()
        found.append((path, resolve(repo_url, cp[section]["url"]), tree[2]))
    return found


git = []
kysdk_url = "https://gitlab.com/kyber/core/kysdk.git"
kysdk = work / "kysdk"
root = {"name": "kysdk", "path": ".", "url": kysdk_url, "rev": os.environ["KYSDK_COMMIT_PIN"]}
git.append(root)


def walk(repo, repo_url, prefix):
    for path, url, commit in submodules(repo, repo_url):
        name = f"{prefix}{path}"
        git.append({"name": name, "path": name, "url": url, "rev": commit})
        # a submodule that was not initialised has no checkout: nothing to walk
        if (repo / path / ".gitmodules").exists():
            walk(repo / path, url, f"{name}/")


walk(kysdk, kysdk_url, "")

web = {
    "name": "kyber-web",
    "url": "https://gitlab.com/kyber/apps/kyber-web.git",
    "rev": os.environ["WEB_COMMIT_PIN"],
}

# kymedia's meson wraps
wraps_dir = kysdk / "kymedia" / "subprojects"
wrap_files, wrap_git = [], []
for wrap in sorted(wraps_dir.glob("*.wrap")):
    name = wrap.stem
    if name in CLIENT_ONLY_WRAPS:
        continue
    cp = configparser.ConfigParser()
    cp.read(wrap)
    if "wrap-file" in cp:
        w = cp["wrap-file"]
        urls = [w["source_url"]] + ([w["source_fallback_url"]] if "source_fallback_url" in w else [])
        wrap_files.append(
            {
                "name": name,
                "filename": w["source_filename"],
                "urls": urls,
                "sha256": w["source_hash"],
                "patchDirectory": w.get("patch_directory"),
            }
        )
    elif "wrap-git" in cp:
        w = cp["wrap-git"]
        revision = w["revision"]
        url = w["url"]
        if not URL_RE.match(url):
            sys.exit(f"refusing url {url!r}")
        if not re.fullmatch(r"[0-9a-f]{40}", revision):
            # a tag: pin the commit it names
            out = run("git", "ls-remote", "--", url, f"refs/tags/{revision}^{{}}", f"refs/tags/{revision}")
            lines = [line.split("\t") for line in out.splitlines()]
            peeled = [commit for commit, ref in lines if ref.endswith("^{}")]
            revision = (peeled or [commit for commit, _ in lines])[0]
        wrap_git.append(
            {
                "name": name,
                "directory": w["directory"],
                "url": url,
                "rev": revision,
                "tag": w["revision"] if w["revision"] != revision else None,
                "patchDirectory": w.get("patch_directory"),
            }
        )
    else:
        sys.exit(f"{wrap}: unknown wrap type")

for entry in git + wrap_git + [web]:
    entry["hash"] = prefetch(entry["url"], entry["rev"])


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


locks = {
    "kymedia": sha(kysdk / "kymedia/Cargo.lock"),
    "kynput": sha(kysdk / "kynput/Cargo.lock"),
    "kyctl": sha(kysdk / "kyctl/Cargo.lock"),
    "web": sha(work / "kyber-web/Cargo.lock"),
    "pnpm": sha(work / "kyber-web/pnpm-lock.yaml"),
}
old_locks = old.get("locks", {})
old_hashes = old.get("vendorHashes", {})
# A hash is kept only while its lock file is the one it was computed for.
vendor = {k: (old_hashes.get(k, "") if old_locks.get(k) == v else "") for k, v in locks.items()}

# chart.js: copied into the web client, which would otherwise load it from a CDN (work/Dockerfile).
chartjs = old.get(
    "chartjs",
    {
        "url": "https://cdn.jsdelivr.net/npm/chart.js@4.5.1/dist/chart.umd.min.js",
        "sha256": "48444a82d4edcb5bec0f1965faacdde18d9c17db3063d042abada2f705c9f54a",
    },
)

# SDL2: kynput's contrib/build-linux.sh builds its own; the same version and hash go in the Nix build.
contrib = (kysdk / "kynput/contrib/build-linux.sh").read_text()
sdl_version = re.search(r'local version="([^"]+)"', contrib).group(1)
sdl_hash = re.search(r'local sha256="([0-9a-f]{64})"', contrib).group(1)
assert "libsdl-org/SDL/archive/refs/tags/release-$version.tar.gz" in contrib
sdl2 = {
    "version": sdl_version,
    "url": f"https://github.com/libsdl-org/SDL/archive/refs/tags/release-{sdl_version}.tar.gz",
    "sha256": sdl_hash,
}

doc = {
    "version": os.environ["KYBER_VERSION_PIN"],
    "roots": {"kysdk": os.environ["KYSDK_COMMIT_PIN"], "kyber_web": os.environ["WEB_COMMIT_PIN"]},
    "git": git,
    "web": web,
    "wrapFiles": wrap_files,
    "wrapGit": wrap_git,
    "chartjs": chartjs,
    "sdl2": sdl2,
    "locks": locks,
    "vendorHashes": vendor,
}
old_path.write_text(json.dumps(doc, indent=2) + "\n")
empty = [k for k, v in vendor.items() if not v]
if empty:
    print(f"vendorHashes to fill with `nix build` (see README): {', '.join(empty)}")
