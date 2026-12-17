# SDL2 2.32.8 as kynput's contrib/build-linux.sh builds it (same archive, hash and plain
# ./configure). nixpkgs' SDL2 is sdl2-compat over SDL3, which would put PipeWire, GTK and
# GStreamer in kynputserver's closure for a gamepad feature a server never uses.
{
  lib,
  stdenv,
  fetchurl,
  sources,
  pkg-config,
  udev,
}:
stdenv.mkDerivation {
  pname = "sdl2";
  inherit (sources.sdl2) version;
  src = fetchurl { inherit (sources.sdl2) url sha256; };
  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ udev ];
  meta = {
    description = "SDL2 for kynput";
    license = lib.licenses.zlib;
    platforms = [ "x86_64-linux" ];
  };
}
