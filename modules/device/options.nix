{ lib, ... }:

{
  options.windbreak.device = {
    name = lib.mkOption {
      type = lib.types.str;
      description = "The device class this image is built for (a preset module sets it).";
    };
    geometry = lib.mkOption {
      type = lib.types.strMatching "[0-9]+x[0-9]+";
      description = "Size of the virtual screen, WIDTHxHEIGHT. Fixed per session: Kyber cannot resize it.";
    };
    dpi = lib.mkOption {
      type = lib.types.ints.positive;
      description = "Xft.dpi of the session.";
    };
    panelSize = lib.mkOption {
      type = lib.types.ints.positive;
      description = "Height of the desktop's panel, in pixels.";
    };
  };
}
