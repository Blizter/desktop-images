{ pkgs, ... }:

let
  report = pkgs.writeShellScript "windbreak-spike-report" ''
    exec > /dev/ttyS0 2>&1
    echo "SPIKE-BEGIN $(cut -d' ' -f1 /proc/uptime)s"
    systemctl status windbreak-desktop.service --no-pager -l
    echo SPIKE-NET
    ip -br addr
    ip route
    resolvectl status
    ss -ltnup
    echo SPIKE-FILES
    ls -l /etc/windbreak /run/windbreak/identity /run/windbreak/keyring /run/kyber-tls
    getent passwd 0
    getent passwd 1000
    getent group 1000
    echo SPIKE-MOUNTS
    findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS /
    findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS /home/user
    echo SPIKE-END
  '';
in
{
  windbreak.session.enable = true;
  windbreak.image.name = "desktop-spike-vm";
  system.stateVersion = "26.11";

  systemd.services.windbreak-spike-report = {
    description = "Print W0 contract evidence to the serial console";
    after = [
      "windbreak-desktop.service"
      "network-online.target"
    ];
    requires = [ "windbreak-desktop.service" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = "/etc/windbreak/session.env";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = report;
      Environment = "PATH=${pkgs.lib.makeBinPath [
        pkgs.coreutils
        pkgs.gawk
        pkgs.getent
        pkgs.gnugrep
        pkgs.iproute2
        pkgs.procps
        pkgs.shadow
        pkgs.systemd
        pkgs.util-linux
      ]}";
    };
  };
}
