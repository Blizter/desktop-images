# The office desktop: the session contract, Xfce on a virtual screen, Kyber streaming, the laptop
# device class and the office application set. A composition: the logic is in the modules.
{ ... }:

{
  windbreak.session.enable = true;
  windbreak.desktop.enable = true;
  windbreak.kyber.enable = true;
  windbreak.apps.office.enable = true;
  windbreak.image.name = "desktop-office-vm";
  system.stateVersion = "26.11";
}
