# Device class "laptop" (design 2.4): a full-HD screen at the usual 96 dpi, a 32 px panel.
{ ... }:

{
  imports = [ ./options.nix ];

  windbreak.device = {
    name = "laptop";
    geometry = "1920x1080";
    dpi = 96;
    panelSize = 32;
  };
}
