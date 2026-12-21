# pkgs/kyber: Kyber 0.29.0 from source

Kyber (the remote-desktop streaming stack, AGPL-3.0) built from the same pinned commits and with
the same eight patches as `work/Dockerfile`. Every source is a fixed-output download pinned in
`sources.json`, so the builds themselves run offline in the Nix sandbox.

| Attribute (`packages.x86_64-linux.`) | What |
|---|---|
| `kyber` | `bin/{kycontroller,kyavserver,kynputserver,jwt-gen}`, `share/kyber/webclient/` (the page `kycontroller` serves) |
| `kymedia`, `kynput`, `kyber-web` | the parts, built separately so a change in one rebuilds only it |
| `kyber-source` | `kyber-source-<version>.tar.zst`: the corresponding source (AGPL §6/§13) |
| `fixedOutputs` | every fixed-output download, to print the hash of one that moved |
| `checks.x86_64-linux.kyber-smoke` | programs start; libx264 and libopus in libavcodec; the wasm validates; `kycontroller` serves `/webclient/` over https on localhost (`watchdog = false`); `ldd` finds nothing missing |

For other flakes and for the session module: `overlays.kyber` adds `pkgs.kyber` (and
`pkgs.kyberScope` with the parts).

`kycontroller` starts `kyavserver` and `kynputserver` by name through `PATH`; its wrapper puts
`$out/bin` on it. The web client is at `$out/share/kyber/webclient`: set `webclient =` in the
`[kycontroller]` section to that path (`work/start-desktop` says `/opt/kyber/webclient`).
There is no `LD_LIBRARY_PATH`: rpaths come from the Nix toolchain. No GStreamer plugin is built:
`work/Dockerfile` builds none (libavconv's GStreamer grab provider is off when the GStreamer dev
packages are absent, as there), so the session needs no `GST_PLUGIN_PATH` for Kyber.

## Derivations

```text
kyber-src  (kysdk + submodules)  ──┬─> kymedia  (meson: FFmpeg "libavconv", x264, opus, txproto, libplacebo,
                                   │             Vulkan/SPIRV/glslang wraps; cargo: kyaudioreg, kyavserver)
kyber-web source ──────────────────┼─> kyber-web (cargo wasm32, wasm-bindgen, wasm-opt, pnpm + esbuild)
                                   ├─> kynput   (cargo-c libkynput, kynputserver; SDL2 from ./sdl2.nix)
                                   └─> kyber    (kycontroller + the three above assembled)
```

The full source and pin table, the deviations from the Dockerfile, what is not hermetic and the build
times and sizes are in the top-level README, section "Kyber package".

## Toolchain: the Dockerfile's pins against what builds here

| Tool | `work/Dockerfile` | This build | Verdict |
|---|---|---|---|
| Rust | 1.89.0 | nixpkgs' 1.99.1 | builds all four workspaces; no `rust-overlay` needed |
| meson | 1.10.0 | nixpkgs' 1.12.1 | kymedia's `meson_version : '>=1.10.0'` is met |
| cargo-c | 0.10.15 | 0.10.26 | |
| wasm-bindgen | 0.2.100 | `wasm-bindgen-cli_0_2_100` | the same: it must match the crate in `Cargo.lock` |
| wasm-opt | Binaryen 116 (crate 0.116.1) | nixpkgs' Binaryen 133 | `-Os -g` as in `build-wasm.sh`; not run in a browser (top-level README, "Not hermetic, or not verified") |
| pnpm | 10.33.4 (corepack) | nixpkgs' `pnpm_10` 10.34.7 | the lock file is read as is (`--frozen-lockfile`) |
| Node | distro's | nixpkgs' 24 | esbuild 0.25.4 comes from the pnpm store |
| SDL2 | 2.32.8 built by `contrib/build-linux.sh` | the same, `./sdl2.nix` | |

## Updating Kyber

1. Find the new commits: `git ls-remote https://gitlab.com/kyber/core/kysdk.git 'refs/tags/<v>^{}'`
   and the same for `apps/kyber-web`.
2. From the repository (it runs the same on macOS and Linux):

   ```sh
   KYBER_VERSION=<v> KYSDK_COMMIT=<sha> KYBER_WEB_COMMIT=<sha> pkgs/kyber/update.sh
   ```

   It checks that the tags name those commits, walks the submodules (VLC left out), reads the meson
   wraps and rewrites the git and wrap entries of `sources.json`. A cargo or pnpm hash whose lock
   file changed is emptied.
3. `nix build .#fixedOutputs --keep-going` prints `got: sha256-…` for each emptied hash: put it in
   `vendorHashes`. (Any git entry the build reports as a mismatch is fixed the same way.)
4. Rebase `patches/*.patch` (copies of `work/patches`: keep both in step until `work/` goes). A
   patch that no longer applies fails the build at `patch`.
5. `nix build .#kyber .#checks.x86_64-linux.kyber-smoke`, then read the chart.js check in
   `web.nix`: a Kyber naming another version fails there.

`sources.json`'s `chartjs` entry is kept by hand (the file is not in Kyber's tree).
