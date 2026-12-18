# desktop-images

The desktop images of a cloud enclave: remote Linux desktops streamed to a browser by
[Kyber](https://gitlab.com/kyber), one sandboxed VM per session, run by our session operator
(windbreak). This repository holds what the desktops are built from, and the source the licence
of the streaming software asks us to offer.

| Image | Folder | Contents |
|-------|--------|----------|
| `ghcr.io/blizter/desktop-work` | `work/` | KDE Plasma on a virtual screen, Firefox ESR, LibreOffice (Writer, Calc, Impress), VLC, the Nextcloud client, Element (Matrix), Dolphin, Konsole, KWrite; the Kyber 0.29.0 server and web client |

Built by `.github/workflows/images.yml` on our own runners, tagged `0.1.0-dev.<run>.g<short sha>`;
pushes to `main` publish. The container images are private packages; the VM disk attached to
each `vm-<tag>` release (below) is public, like this repository. Neither holds a secret: the
session's settings, account and keys arrive at start (in a pod from the session operator, in a
VM through cloud-init). Both are configured for our lab, so they show its names (e.g.
`work/element/config.json` names its Matrix server).

The Plasma panel pins Dolphin, Firefox, Element, Nextcloud and VLC, in that order. The
`windbreak-taskbar-order.js` update sets that list once in each home, replacing existing pins;
afterwards the user can re-pin applications without the image applying the list again.

## VM disks

`ghcr.io/blizter/desktop-work-vm`: the same desktop as a bootable VM disk (qcow2), for sessions
that will run as full VMs, for hardware a container's VM can't pass through (a GPU, a camera).
[mkosi](https://github.com/systemd/mkosi) (`vm/mkosi.conf`) takes the published work image's
files and adds a kernel, systemd and systemd-boot. Published as an OCI artifact holding
`disk.qcow2` (zstd-compressed clusters): `oras pull ghcr.io/blizter/desktop-work-vm:<tag>`.
The same file is attached to the release `vm-<tag>` (`desktop-work-vm-<tag>.qcow2`, its sha256 in
the notes), for a hypervisor that downloads its images over plain HTTPS.

In a VM the desktop starts as it does in a pod, from the same contract (`vm/mkosi.extra/`):
cloud-init writes the session's settings (`/etc/windbreak/session.env`) and the account and
keyring files, as the session operator's VM runtime hands them over; `windbreak-home` mounts
the user's home disk (the VM's second disk, formatted when new) at `/home/user`;
`windbreak-desktop.service` runs `start-desktop` as uid 1000 on a read-only system. When the
desktop exits, the VM powers off. Booted by hand, with no settings, it stays at its console.
Not yet run on a hypervisor.

Built by the `vm` job on pushes to `main`, from the image the `work` job just pushed, or by hand
(Actions, Images, Run workflow) from a published tag given as `work_tag`.

## What an image may rely on

The desktop contract of the session operator: uid 1000, a read-only root, `HOME` (`/home/user`,
the user's volume) and `/tmp` (per session) the only writable paths, the desktop in the
foreground. The Kyber settings come from environment variables the operator sets;
`work/start-desktop` lists them. Login is OIDC only: basic logins, Kyber's JWT backend (on by
default, with a public development key), a second viewer and the clipboard are all off, set
explicitly.

## NixOS build (work in progress)

The W0 NixOS spike is beside the existing Dockerfile/mkosi path; it does not replace or change it.
It has no desktop, Kyber, Xfce, CI, or release publishing yet. The first Linux builder run produced
the spike qcow2 and metadata; no NixOS image has booted on a hypervisor yet. The flake pins
`nixos-26.11` and exports:

- `nixosModules.{appliance, session, image-incus-vm}`;
- `nixosConfigurations.{spike, nix-builder}`;
- `packages.x86_64-linux.{kyber, kymedia, kynput, kyber-web, kyber-source}` and `overlays.kyber`
  (see "Kyber package" below);
- `packages.x86_64-linux.spike-vm`, producing `desktop-spike-vm.qcow2`,
  `desktop-spike-vm-metadata.tar.xz`, and both sha256 files;
- host-independent evaluation and settings-parser checks, plus the Linux/KVM-only
  `checks.x86_64-linux.spike-contract` VM test.

`windbreak-seed` mounts the NoCloud disc read-only by label `cidata`, accepts JSON and the YAML
form emitted by windbreak's `yaml.Marshal`, rejects unknown keys, and applies only `write_files`
with base64 content, owner `root:user`, and modes. It writes networkd configuration for v2
`ethernets` with `match.macaddress`, one static IPv4 address/prefix, one `0.0.0.0/0` route, and DNS
(which may differ from the gateway). Each allow-listed path has one pinned mode, and the reader
accepts at most six entries of at most 64 KiB each.
If a real Incus boot shows that this disc contract differs, the design's fallback is a cloud-init
module, not an operator change. `windbreak-identity` validates the seeded passwd/group lines and
runs `systemd-sysusers` for uid/gid 1000, defaulting to `user` without a disc. Seed and home wait up
to `windbreak.session.deviceTimeout` (30 seconds by default) for udev to initialize their devices.
No settings disc is a logged, successful seed result and leaves the desktop disabled. The operator
names the home device `home`, so Incus gives it serial `incus_home`; `windbreak.session.homeDeviceName`
controls that name. The home script accepts both
`/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_home` and
`/dev/disk/by-id/virtio-incus_home` (virtio-blk truncates longer serials to 20 characters). It only
formats that blank whole disk; an existing filesystem must be ext4 labelled `windbreak-home`.
A missing home is fatal by default, never a silent fallback to the system disk;
`windbreak.session.homeRequired = false` is only for disc-contract tests.

Evaluate without a Linux builder:

```sh
nix flake check --no-build --all-systems
nix build .#checks.aarch64-darwin.seed-parser  # on an Apple Silicon Mac
nix build --dry-run .#packages.x86_64-linux.spike-vm
```

The eval assertions cover no sshd, Nix, Incus agent, sudo, console getty, or declared uid 1000, and
forbid the usual network clients in the system path. The build-time closure walk remains required:
a store path can be reachable without being on `PATH`.

### Kyber package (`pkgs/kyber`)

`nix build .#kyber` builds Kyber 0.29.0 from source: the same pinned commits and the same five
patches as `work/Dockerfile` (`kyber-patches`, a flake check, fails if the two copies differ), every source a fixed-output download pinned in
`pkgs/kyber/sources.json`, so the build runs offline in the sandbox. Outputs:
`packages.x86_64-linux.{kyber,kymedia,kynput,kyber-web,kyber-source,fixedOutputs}`,
`overlays.kyber` (adds `pkgs.kyber`), and `checks.x86_64-linux.kyber-smoke`. How it is built, the
toolchain table and how to update it: [pkgs/kyber/README.md](pkgs/kyber/README.md).

#### Sources and pins

Written by `pkgs/kyber/update.sh` from the commits the `0.29.0` tags name (read 2026-12-01, as in the
Dockerfile). VLC and libvlcjni are left out (client only), as there.

| Source | Kind | Where | Pin | Fetched by |
|---|---|---|---|---|
| `kysdk` | git | `gitlab.com/kyber/core/kysdk.git` | `ebca32a08f64` | fetchgit, no submodules |
| `kyctl` | git | `gitlab.com/kyber/core/kyctl.git` | `92c632f9e889` | fetchgit, no submodules |
| `kymedia` | git | `gitlab.com/kyber/core/kymedia.git` | `b0efdfa251a1` | fetchgit, no submodules |
| `kymedia/subprojects/txproto` | git | `gitlab.com/kyber/deps/txproto.git` | `7f84b9e76bab` | fetchgit, no submodules |
| `kymedia/subprojects/vlc-rs` | git | `gitlab.com/kyber/deps/vlc-rs.git` | `7cbfc51313b4` | fetchgit, no submodules |
| `kymedia/subprojects/libavconv` | git | `gitlab.com/avconv/avconv.git` | `5ca80cca5057` | fetchgit, no submodules |
| `kymux` | git | `gitlab.com/kyber/core/kymux.git` | `af10dbb3ea01` | fetchgit, no submodules |
| `kynput` | git | `gitlab.com/kyber/core/kynput.git` | `729244364151` | fetchgit, no submodules |
| `kynput/external/libudev-sys` | git | `gitlab.com/kyber/deps/libudev-sys.git` | `ce4f263551bc` | fetchgit, no submodules |
| `kynput/external/rust-sdl2` | git | `gitlab.com/kyber/deps/rust-sdl2.git` | `38ad0da9ff7b` | fetchgit, no submodules |
| `kynput/external/rust-sdl2/sdl2-sys/SDL` | git | `github.com/libsdl-org/SDL` | `a1e992b110b9` | fetchgit, no submodules |
| `kynput/external/vigem-client` | git | `gitlab.com/kyber/deps/vigem-client.git` | `874ab2aed14d` | fetchgit, no submodules |
| `kyutil` | git | `gitlab.com/kyber/core/kyutil.git` | `1ae6ee42ac1b` | fetchgit, no submodules |
| `kyber-web` | git | `gitlab.com/kyber/apps/kyber-web.git` | `02b32fa0c748` | fetchgit. Its `kysdk` submodule is the `kysdk` tree above (same commit) |
| meson wrap `nv-codec-headers` | git | `github.com/FFmpeg/nv-codec-headers.git` | `1889e62e2d35` (tag n12.1.14.0) | fetchgit, put in `subprojects/nv-codec-headers` |
| meson wrap `x264` | git | `code.videolan.org/videolan/x264.git` | `a8b68ebfaa68` | fetchgit, put in `subprojects/x264` |
| meson wrap `amf` | archive | `github.com/GPUOpen-LibrariesAndSDKs/AMF/archive/refs/tags/v1.5.0.tar.gz` | sha256 `bf80ee4a77a7` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `ffmpeg` | archive | `github.com/FFmpeg/FFmpeg/archive/refs/tags/n8.1.tar.gz` | sha256 `dd308201bb12` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `glslang` | archive | `github.com/KhronosGroup/glslang/archive/refs/tags/16.0.0.tar.gz` | sha256 `172385478520` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `libplacebo` | archive | `github.com/haasn/libplacebo/archive/refs/tags/v7.351.0.tar.gz` | sha256 `716954501d9b` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `lua` | archive | `www.lua.org/ftp/lua-5.4.6.tar.gz` | sha256 `7d5ea1b9cb6a` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `opus` | archive | `downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz` | sha256 `6ffcb593207b` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `spirv-cross` | archive | `github.com/KhronosGroup/SPIRV-Cross/archive/refs/tags/vulkan-sdk-1.4.313.0.tar.gz` | sha256 `7d1de24918be` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `spirv-headers` | archive | `codeload.github.com/KhronosGroup/SPIRV-Headers/tar.gz/refs/tags/vulkan-sdk-1.4.313.0` | sha256 `f68be549d74a` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `spirv-tools` | archive | `github.com/KhronosGroup/SPIRV-Tools/archive/refs/tags/vulkan-sdk-1.4.313.0.tar.gz` | sha256 `6b60f723345c` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `vpl` | archive | `github.com/intel/libvpl/archive/refs/tags/v2.10.1.tar.gz` | sha256 `524299a7b920` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `vulkan-headers` | archive | `github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/v1.4.313.tar.gz` | sha256 `f3298b8dc620` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `vulkan-loader` | archive | `github.com/KhronosGroup/Vulkan-Loader/archive/refs/tags/v1.4.313.tar.gz` | sha256 `0c2436993597` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `zlib` | archive | `zlib.net/fossils/zlib-1.3.2.tar.gz` | sha256 `bb329a0a2cd0` | fetchurl into `subprojects/packagecache`, with the wrap's own hash |
| meson wrap `ogg`, `samplerate` | | | | not fetched: client only (`-Dbuild_client=disabled`). With the 15 above, the 17 wraps |
| `vlc`, `libvlcjni` | | | | left out, as in the Dockerfile: empty directories in `kyber-src` |
| SDL2 2.32.8 | archive | `github.com/libsdl-org/SDL/archive/refs/tags/release-2.32.8.tar.gz` | sha256 `dd35e05644ae` | fetchurl |
| chart.js 4.5.1 | file | `cdn.jsdelivr.net/npm/chart.js@4.5.1/dist/chart.umd.min.js` | sha256 `48444a82d4ed` | fetchurl |

#### Deviations from `work/Dockerfile`

1. **Toolchain versions**: see the table above. Nothing needed a pinned older version.
2. **Layout**: libraries in `lib/` (CMake files and `.la` files dropped; `liblua.so` stays, libtxproto links it) (the Dockerfile's Debian had `lib/x86_64-linux-gnu`). The zlib
   wrap installs in `lib64`: it is merged into `lib`, and `PKG_CONFIG_PATH` names both while meson
   runs (the Dockerfile's did too). Headers, pkg-config files, static libraries, docs and Vulkan's
   registry scripts are removed after the build, like the Dockerfile's last `rm`.
3. **kyaudioreg**: `cargo cinstall` is run with the arguments of `build-kyaudioreg.sh` plus
   `--libdir`, instead of the script (it has no libdir option).
4. **Wraps are unpacked before `meson setup`** (`meson subprojects download`, offline, from
   `packagecache`) so their `#!/bin/bash` shebangs can be rewritten: the sandbox has no `/bin/bash`.
   Meson would have unpacked them itself at setup. wrap-git checkouts (x264, nv-codec-headers) are put
   in place with their `patch_directory` copied over, as meson does after a clone.
5. **Build environment**: `AS` unset (stdenv sets it to binutils' `as`, which x264's `configure`
   prefers to nasm), nixpkgs' `lua` for `luac` (Debian's `lua5.4` package provided it; the lua wrap
   builds its own only when none is on `PATH`, and that one does not link), jinja2 and mako on
   meson's `PYTHONPATH` for libplacebo's generators, system zlib for the `-lz` in FFmpeg's `.pc` files.
6. **kynput**: the examples (`--examples`) are not built, and its headers, `.pc` file and
   `libkynput.a` are dropped (nothing builds against them: kycontroller compiles kynput's crates
   from source). SDL2 is the Dockerfile's, built by
   `sdl2.nix` with its plain `./configure`. nixpkgs' `SDL2` is `sdl2-compat` over SDL3 and brought
   PipeWire, GTK 4 and GStreamer into the closure (1.1 GiB against 339 MiB now).
7. **Version string**: with no git history in the sandbox, `VERGEN_GIT_DESCRIBE=0.29.0` is set
   (Kyber's build scripts honour it); `kycontroller` logs `Revision 0.29.0`.
8. **Patches** apply with `patch -p1` (as `git apply` does there), in the same trees and before
   the same builds: kynput's (kynput and kyber), kyctl's (kyber), the two web ones (kyber-web).
9. **chart.js** is a fixed-output download (the Dockerfile's `curl` plus `sha256sum -c`), and the
   `grep` that fails the build when Kyber names another version is kept.
10. **Programs**: `bin/kycontroller` is a wrapper (`PATH` gets `$out/bin`; the real binary is in
    `libexec/`, so its default TLS pair, which it looks for next to itself, does not exist: set
    `tls_cert` and `tls_key`, as `start-desktop` does). `kyavserver` and `kynputserver` are
    symlinks into their derivations. Their rpaths point at their own stores.
11. **Web client path**: `share/kyber/webclient` instead of `/opt/kyber/webclient`, with a
    symlink `$out/webclient` where kycontroller looks when its configuration names none. The session
    module must still pass `tls_cert` and `tls_key`.
12. **No ccache**: the Dockerfile's cache mounts have no equivalent in a derivation.
13. **Sources**: nixpkgs' `fetchgit` fetches submodules by default, which here would pull VLC and
    libvlcjni; every fetch sets `fetchSubmodules = false` and each submodule (also rust-sdl2's
    nested `sdl2-sys/SDL`) is its own pinned entry, assembled by `kyber-src` (14 MiB). Upstream's
    `vlc` and `libvlcjni` stay empty, as in the Dockerfile. `kyber-web` reuses the `kyber-src`
    tree for its `kysdk` instead of fetching it again.
14. **Reproducibility fix**: `keycode_macro` (a proc macro under `keycode`) writes its tables in
    `HashSet` order, random per process; its `generate.rs` is patched in the vendored copy to sort by
    variant name. Without it `libkynput.so` and the wasm differed on every build.
15. **License**: `kymedia` is `agpl3Plus` and `gpl2Plus` (FFmpeg is configured `--enable-gpl`
    with x264).
16. **Stages**: the Dockerfile's `kyber` stage copies kymedia's and kynput's installs to link
    kycontroller against them. `kycontroller` links neither (it needs only their crates from the
    source tree), so `kyber` builds from `kyber-src` alone and only assembles the other three.

#### Not hermetic, or not verified

- **Build time is offline; fetch time is not.** The fixed-output downloads need gitlab.com,
  github.com, code.videolan.org, zlib.net (the wrap's second URL is github.com), lua.org,
  downloads.xiph.org, crates.io, registry.npmjs.org and cdn.jsdelivr.net once. If an upstream
  deletes a file, only a store that has it (the builder's, or `kyber-source`) can still build.
- **GitHub archive tarballs** (most wraps) are not byte-stable by contract. Kyber pins them by
  hash, so a changed one fails loudly.
- **The cargo and pnpm hashes depend on nixpkgs' fetchers**, not only on the lock files: a nixpkgs
  bump that changes `fetchCargoVendor`'s layout, or `pnpm_10`'s store format (`fetcherVersion`),
  changes them. `nix build .#fixedOutputs` says which.
- **Git hashes are fetchgit's.** `update.sh` gets them by running `fetchgit` from the pinned nixpkgs
  with `fetchSubmodules = false`, the code the build runs. (`nix-prefetch-git` agrees now; the first
  mismatch was fetchgit's default `fetchSubmodules = true`.)
- **Reproducibility** (`nix build --rebuild`, on the builder): all five derivations (`sdl2`, `kymedia`, `kynput`, `kyber-web`, `kyber`) rebuild bit for bit,
  after the `keycode_macro` fix (deviation 14). Before it, `kynput` and `kyber-web` did not: the
  generated key tables came out in a different order, so `libkynput.so` and the wasm differed in
  code and in function numbering. The `kyber-source` tarball and the smoke check were not
  rebuilt. `reproduce` can be switched on for these derivations.
- **Not verified**: the web client in
  a browser, with Binaryen 133's `wasm-opt` instead of 116 (the module has the wasm magic number and
  all files are there; nothing loaded it); `kycontroller` serving the page together with a running `kyavserver` (the smoke check serves
  it with `watchdog = false`, which turns audio and video off; `kyavserver` needs an X server and
  PulseAudio: the session's job, W1 P3); the Vulkan
  watermark and every GPU encoder, none used by the session (software x264, `xcb` grab).

#### Build times and size

Builder `node2:nix-builder` (8 vCPU, 32 GiB), **shared** with another build while these ran, so
read them as upper bounds. Docker's cold build was 14 min 39 s on 24 cores.

| Step | Time |
|---|---|
| Cold, everything (`checks.x86_64-linux.kyber-smoke`; fixed-output downloads already in the store) | 22 min 53 s, the parts in parallel |
| `kymedia` (meson, FFmpeg, x264, libplacebo, …; kyavserver) | 19 min 47 s of build phase: the critical path |
| `sdl2` / `kynput` / `kyber-web` / `kyber` (kycontroller) | 3 min 33 s / 3 min 1 s / 2 min 51 s / 2 min 36 s |
| Fixed-output downloads (git, wraps, crates, pnpm) | not timed separately; once |
| Warm: `nix build .#kyber` again | 2 s (nothing is rebuilt) |
| `kyber-source` tarball | about 40 s (480.1 MiB) |

Sizes (`nix path-info -Sh`; closure sizes include every dependency):

| Output | Closure |
|---|---|
| `kyber` | 318.1 MiB (no rustc, python or compiler: only libgcc and libstdc++) |
| `kymedia` | 278.5 MiB |
| `kynput` | 93.5 MiB |
| `kyber-web` | 3.1 MiB (the bundle: 3.2 MiB on disk) |
| `kyber-source-0.29.0.tar.zst` | 480.1 MiB (was 527.5 with kysdk and VLC in twice; now mostly the four cargo vendors) |

### Checklist B: build and boot after `nix-builder` exists

Start the builder on node2 only for this work. Run these commands in its checkout of this branch.
Infrastructure supplies a 40 GiB ext4 root labelled `nixos` and a separate 260 GiB ext4 store volume
labelled `nix`. The bootstrap copies and verifies the running closure on the latter. The flake mounts
`/nix` with `neededForBoot=true`, so stage 1 mounts that populated volume before switching root to
the init path and `/run/current-system`, both of which live in its store. Nix substitutes only from
`cache.nixos.org` with its pinned public key; SSH and all inbound firewall ports stay closed.

The first run at `6551b04` built `desktop-spike-vm.qcow2` (463,536,128 bytes) and its metadata
(328 bytes), but the contract test exposed three defects. This profile's udev rule changed systemd's
normal `/dev/kvm` mode from 0666 to 0660, locking `nixbld*` out and making QEMU fall back to TCG.
The seed's one-shot label condition ran before the CD-ROM was probed, and home discovery could
silently use the root disk before the second disk appeared. Rebuild and reboot the builder from
this branch before rerunning the test. Its KVM rule is back at 0666; both readers now wait for udev,
and the test forces KVM and hotplugs both devices after their readers start waiting. The residual is
intentional: any build can open KVM inside this single-purpose builder VM.

```sh
incus start node2:nix-builder
incus exec node2:nix-builder -- test -c /dev/kvm
incus exec node2:nix-builder -- nix --extra-experimental-features 'nix-command flakes' config show | grep -E 'sandbox|system-features'

# Inside nix-builder, in /root/src/desktop-images:
git clone https://github.com/Blizter/desktop-images.git /root/src/desktop-images
cd /root/src/desktop-images
git switch fix/nixos-w0-first-run
nixos-rebuild switch --flake .#nix-builder
reboot

# After the reboot, in the same checkout: mode must be 666, not 660.
stat -c %a /dev/kvm
/usr/bin/time -p nix build .#spike-vm --no-link --print-out-paths  # cold build: record it
OUT=$(nix build .#spike-vm --no-link --print-out-paths)             # warm build: record it
set -o pipefail
nix build .#checks.x86_64-linux.spike-contract --print-build-logs 2>&1 | tee /var/tmp/w0-contract.log
! grep -q 'falling back to tcg' /var/tmp/w0-contract.log
DISK="$OUT/desktop-spike-vm.qcow2"
META="$OUT/desktop-spike-vm-metadata.tar.xz"
du -h "$DISK" "$META"
qemu-img check "$DISK"
(cd "$OUT" && sha256sum -c desktop-spike-vm.qcow2.sha256 desktop-spike-vm-metadata.tar.xz.sha256)
qemu-img info --output=json "$DISK" | python3 -c \
  'import json,sys; n=json.load(sys.stdin)["virtual-size"]; assert n % 2**30 == 0, n; print(n // 2**30, "GiB")'
tar -tJvf "$META"
qemu-img convert -O raw "$DISK" /var/tmp/w0-incus.raw
truncate -s +12288 /var/tmp/w0-incus.raw
sgdisk --move-second-header /var/tmp/w0-incus.raw
sgdisk --verify /var/tmp/w0-incus.raw
rm /var/tmp/w0-incus.raw

# Build-time closure policy; investigate every unallowlisted hit.
TOP=$(nix build .#nixosConfigurations.spike.config.system.build.toplevel --no-link --print-out-paths)
nix path-info -r "$TOP" | while read -r path; do
  find "$path" -type f -perm /111 -printf '%f %p\n'
done | sort -u | grep -E '^(curl|wget|nc|ncat|socat|ssh|scp|sftp|busybox|sudo|nix|telnet|ftp) ' && exit 1
```

The VM test asserts file contents/modes/owners, uid/gid 0 and 1000, static address/route/DNS, the
read-only desktop namespace, both placeholder answers and certificate trust, external listeners,
home persistence across reboot, no-disc behaviour, invalid-disc and missing-home failures, late
CD-ROM and SCSI-home hotplug, boot-time SCSI and virtio-blk home paths, foreign-filesystem and
wrong-label rejection with unchanged disk checksums, and power-off within 90 seconds after the
placeholder dies. Record cold/warm build times, compressed and installed sizes, and create-to-agent
boot time. Measure the Debian image's boot time the same day for comparison.

First Linux run: check whether the contract-test node boots through BIOS. If it does, the image
module's `/boot` mount by label `ESP` may fail there; fix the test's boot setup and record the result
without weakening the Incus image's UEFI boot contract.

Copy `$OUT` from the builder to the operator machine with `incus file pull` (substitute its value):

```sh
incus file pull "node2:nix-builder${OUT}/desktop-spike-vm.qcow2" .
incus file pull "node2:nix-builder${OUT}/desktop-spike-vm-metadata.tar.xz" .
incus image import desktop-spike-vm-metadata.tar.xz desktop-spike-vm.qcow2 node3: \
  --project desktops --alias spike/desktop-nixos-vm
```

Then use `checks/node3-spike.sh`, the W0 adaptation of `docs/spike/spike.sh`; it has no `runcmd`
and uses the operator's MAC match. It touches only `spike-nixos-1`, `spike-nixos-home`, and the throwaway image alias.
The VM deliberately has no `user.windbreak.*` keys. The operator's `UnmanagedInstance` warning event
is expected. Never add those keys back: `user.windbreak.owner` makes the five-minute sweep treat
the VM as operator-managed and delete it as an orphan.

```sh
sh checks/node3-spike.sh create
sh checks/node3-spike.sh watch
sh checks/node3-spike.sh log
sh checks/node3-spike.sh status
# Home reuse: delete, create again, and inspect the mount/identity report on the console.
sh checks/node3-spike.sh delete
sh checks/node3-spike.sh create
sh checks/node3-spike.sh log
# Final cleanup:
sh checks/node3-spike.sh purge
incus image delete node3:spike/desktop-nixos-vm --project desktops
incus stop node2:nix-builder
```

The session ACL is on the profile NIC and the router fences VLAN 30. The placeholder is **not**
reachable directly from the Mac. Put the generated certificate from `checks/node3-spike.sh` into a
throwaway copy of `docs/spike/s2.yaml`, apply that copy, and open
`https://spike-desktops.wewindemo.com/webclient/`. Add the equivalent throwaway plain-HTTP Gateway
route on 8444 for `GET /state`, or make that request from the permitted gateway network namespace.
Remove both routes after the spike. The node3 script sets a test-only 600-second self-SIGTERM;
`watch` must end with Incus reporting `Stopped`, proving the desktop's power-off action. The
`nixosTest` also kills the placeholder directly. The VM has no Incus agent, so `incus exec` is not
available.

W0 still needs these boot answers:

- **Disc label and names:** on node3, inspect the ISO attached to `cloud-init:config`, expected at
  `/var/lib/incus/virtual-machines/spike-nixos-1/config.iso` (locate it under that VM's directory if
  different): `isoinfo -d -i <iso>` and `isoinfo -f -i <iso>`. Expect `cidata`, `user-data`,
  `meta-data`, and `network-config`.
- **sysusers uid 1000:** `nix build .#checks.x86_64-linux.spike-contract` checks `getent`; the node3
  serial report also prints uid/gid 0 and 1000.
- **Nested KVM:** after rebuilding and rebooting the builder, `stat -c %a /dev/kvm` must print `666`;
  the contract log must contain no `falling back to tcg`. The test forces KVM, so inaccessible KVM
  now fails the run instead of silently slowing every node.

No Nix CI workflow is added yet. The later `.github/workflows/nix.yml` will run secret/prek/eval
checks on a hosted runner; build, `nixosTest`, real-qcow2 boot, and closure/SBOM scans on the
self-hosted `nix` builder; publish release/OCI assets only from `main`; and reproduce Kyber builds
weekly. The existing images workflow stays unchanged.

## NixOS office desktop (Xfce, laptop class)

`profiles/office.nix` composes the session contract, `modules/desktop/xfce.nix`,
`modules/device/laptop.nix` and `modules/apps/office.nix`. Outputs: `nixosConfigurations.office`,
`packages.x86_64-linux.desktop-office-vm` (the Incus artefact), and the checks
`desktop-office` (a three-VM `nixosTest`, KVM) and `desktop-office-closure` (the closure policy).

- **Desktop:** Xfce 4.20 on Xorg's dummy driver at the device class's size (laptop: 1920x1080,
  `Xft.dpi` 96, 32 px panel), software rendering (llvmpipe), no display manager, no login screen,
  xfwm4 with its compositor off. One entry point, `windbreak-desktop-session`
  (`config.windbreak.desktop.sessionCommand`), starts X, a session bus and `xfce4-session` as uid 1000
  and returns when the session ends. `windbreak-desktop-logout` (`logoutCommand`) asks Xfce to log
  out. Until P2 replaces the W0 placeholder, the module points the `windbreak-desktop` unit at the
  entry point (`RuntimeDirectory=windbreak-desktop`; `session.env` there holds `DISPLAY` and the
  bus address for programs started beside the session).
- **Panel:** Start (Whisker) menu, then the launchers in this order: Thunar (shown with a folder
  icon), Firefox, Element, Nextcloud, VLC; then the task list, an expanding spacer, the tray and the
  clock at the right edge. Applications: LibreOffice (Writer, Calc, Impress), Firefox ESR (policies of
  the Debian image), Element (its config, **with** the Electron sandbox, no `--no-sandbox`), Nextcloud
  client (autostart), VLC (without samba and without libbluray's Java), Evince (default for PDF),
  Mousepad, Ristretto. Default handlers for docx/xlsx/pptx, pdf, http(s) and directories, and
  `xdg-open` of a PDF, are in the test.
- **Lockdown:** every channel the layout depends on is locked in xfconf's system layer
  (`unlocked="root"`, so the daemon refuses writes and ignores the home's copy), and the session
  deletes the home's copies at each start. The shortcut channel holds only `Super+E` and the window
  manager's own keys. No terminal emulator, run dialog (appfinder), screen locker, screensaver, power
  manager, suspend or switch user; the Start menu has no search actions and shows only "Log Out"; the
  `xfce4-session` lock command is empty and locked. A kiosk file refuses shutdown, restart, suspend and
  hibernate. The display never blanks (`xset q`: timeout 0, no blanking; the dummy driver has no DPMS
  extension).
- **Ending a session is allowed, by design.** A user who logs out (Start menu, or
  `xfce4-session-logout --logout --fast`) ends their own session. A refused shutdown
  (`--halt`, D-Bus `Shutdown`) falls back to the same log-out. The desktop unit then exits and the VM
  powers off, as the contract says; the operator ends the Session. Measured in the test (shared
  builder): `--logout` 7.6 s from the request to power-off, `--halt` 7.5 s, `systemctl stop` of the
  desktop unit (it logs out through `windbreak-desktop-logout`) 7.5 s; earlier runs 6.6 to 20 s.
- **Unsaved work is lost on a log-out.** Observed, with Writer started inside the session
  (`SESSION_MANAGER` set) and "Unsaved text" typed into it (modified marker set): the session manager's
  client list does not grow (5 clients before and after) and the window has no `SM_CLIENT_ID`, so
  LibreOffice (its gtk3 front end) is **not** an XSMP session client under Xfce and receives no save
  request. The log-out is not held by any dialog (the VM stops answering within 7 s and powers off),
  no `~/.config/libreoffice/4/user/backup` exists afterwards, and at the next start of Writer, on the
  same home disk, there is no Document Recovery window. The text is gone. What the user has is the 10
  and 1 minute warnings (`notify-send` through xfce4-notifyd) and, if wanted later, a short LibreOffice
  autosave interval as an image default (not set here). Only Writer was tested.

### Hooks left for the next packages

`windbreak.desktop.hooks.keyring` (P2: runs after the bus is up, before Xfce), `hooks.sessionEnd`
(P2: the end-of-session warnings), Kyber streaming, PulseAudio's null sink, the clipboard policy and
the infrastructure DesktopProfile. The design's P3 acceptance "keyring round-trip with `secret-tool`"
moves to P2. Element shows its "No encryption support" dialog until the keyring exists: the test pins
that window title behind `EXPECT_ELEMENT_KEYRING_DIALOG`, which P2 must flip.

### Known limits

- **The image is not free of network-capable programs.** The network fence is the control, not the
  package list. In the image's toplevel (`sw/bin`, 845 programs): `nextcloudcmd`, `vlc`/`cvlc`, `dig`,
  `host`, `nslookup`, `ping`, `ip`, `bash`/`sh`. In the closure, reachable by store path:
  `python3`, `perl` and libwww-perl's `lwp-request` and `lwp-download` (kept off the deny list: cutting
  libwww-perl out of xdg-utils needed overrides of XML::Parser and XML::Twig that broke xdg-utils'
  build, and perl stays anyway), and `gio`. The deny list (`modules/appliance.nix`) now also holds
  `rsync`, `git`, `smbclient`, `rpcclient` and `openssl`; the closure passes it after VLC is built
  without samba and libbluray's JRE (`desktop-office-closure`: none of the denied executables, no
  terminal emulator). The test logs these names (`REACHABLE`), counted in the image's toplevel and its
  closure, not in the test VM.
- **A user can bind a key to a command (xfconf 4.20).** xfconf locks the properties a system file
  defines, not new ones. The test creates `/commands/custom/<Super>t` as uid 1000 through the
  session bus, presses the key, and the command runs (`KNOWN-LIMIT` lines in the log). Accepted: the
  command has to exist in the image, as the user, in their own VM; see the previous point for what
  exists, and the fence is at the network. `xfsettingsd` has no switch to turn its shortcut handling
  off, and no stock setting stops new properties. What would close it: an upstream xfconf that refuses
  new properties in a locked channel, or a small patch to `xfconfd/xfconf-backend-perchannel-xml.c`
  that does so for the shortcut channel (the diff is in the pull request description, not in this
  tree: one more upstream patch to re-check at each Xfce update, and applied to every locked channel it
  broke Xfce's own start-up). If a later xfconf refuses new shortcuts, `checks/desktop.nix` fails at
  the `KNOWN-LIMIT` assertions: change them and this section together.
- Stray `xfce4-panel` properties (a plugin, a second panel) can also be created and do nothing: the
  panel's plugin list is a locked property. The test compares the panel before and after (pixels of
  the Start button and launchers, and exactly one `xfce4-panel` dock window).
- Other ways to run a program of the image remain: Thunar's "Open With" and "Configure custom
  actions", a LibreOffice macro, Firefox helper applications.
- `nextcloud-client` 35.0.3 does not compile in the flake's nixpkgs pin (Qt 6.12, missing
  `<QFileInfo>`); `modules/apps/office.nix` adds the include. Remove that when nixpkgs builds it.
- Evince kept a store reference to `appstream` and through it to ImageMagick's `curl`; the module
  removes the reference (nothing uses it), so the closure has no `curl`.
- Applications were tested only as far as "starts and shows a window" (plus Writer's log-out above).
  A new LibreOffice profile no longer shows its Welcome dialog (`ooSetupLastVersion` in the profile
  defaults; the test records whether it appears).

### Measurements (builder VM, `nix-builder`, shared with other builds; test VM 4 vCPU, KVM)

| | |
|---|---|
| Image (`desktop-office-vm.qcow2`, zstd) | 2.32 GiB (2,493,513,728 bytes); 2.45 GiB before the VLC and xfce4-settings cuts |
| Closure of the system (`nix path-info -S`, 964 store paths) | 6.3 GiB (uncompressed NAR) |
| Idle memory after 60 s, panel and Nextcloud only | 500 to 571 MiB used of 5923 MiB (`free -m`); `top`: every process at 0 %; vmstat 99 % idle; load average 0.4 to 1.0 in the runs |
| With Writer, Firefox, Evince and Element open | 1234 MiB used |
| Boot to the panel (test VM) | 52 to 102 s; to a complete session 58 to 104 s |
| Closure policy (`desktop-office-closure`) | none of the denied executables, no terminal emulator |

The biggest closures: LibreOffice 2.7 GiB, Element 1.7 GiB (Electron), Firefox 1.5 GiB. `mate-panel`
(through xfce4-settings' xapp) is gone from the closure; KDE's `kio` still comes in through the
Nextcloud client. The qcow2 is above 2 GiB, the limit the design assumes for release assets (risk 8
there); the release path will change.

## Licence

AGPL-3.0, the whole repository ([LICENSE](LICENSE)), the same as Kyber.

The Dockerfile and scripts are written from Kyber's public build instructions (kyber-desktop's and
kyber-web's READMEs) and the session operator's contract; they copy no third party's files. Kyber
is built from its release tag with the patches in `work/patches/` ([what each does and
why](work/patches/README.md)). Whoever uses one of these desktops over the network, or receives an
image, is owed the source of the Kyber it runs (AGPL section 13): upstream's release tag plus those
patches, built as `work/Dockerfile` builds it. This repository is that offer.

### Keyboard and mouse: through XTEST

Kyber as released sends keys and buttons through `/dev/uinput`, and only the absolute mouse
position through XTEST. A Kata VM's kernel has no uinput and loads no modules, so
`work/patches/kynput-xtest-input.patch` sends them through XTEST too when uinput is missing.
Gamepads still need uinput: none here.
