# Not a gate. Kyber's start-up hang (txproto's lost wake-up, work/patches/txproto-lost-wakeup.patch):
# in a loop of WebSocket sessions on one boot of the office VM, how many get no first video or
# audio message within 10 s. Stock Kyber 0.29.0: 24 of 150 without video, 9 without audio; with the
# patch: 0 and 0 (README, "Known limits"). `nix build .#kyber-hang-probe` prints the counts
# (RESULT line, in the build log: use -L); `.#kyber-hang-probe-gdb` is the same with gdb and strace
# in the TEST VM only (never in the image), taking a backtrace of the video and audio processes of
# any session that got nothing, into the build output.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv mkNetwork idp;
  lib = pkgs.lib;

  # Test only: backtraces of every kyavserver, as the session sits without video.
  hook = pkgs.writeShellScript "hang-evidence" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gawk pkgs.procps pkgs.gdb pkgs.strace pkgs.gnused ]}
    d=/tmp/ev/$1
    mkdir -p "$d"
    for p in /proc/[0-9]*; do
      case "$(readlink "$p/exe" 2>/dev/null)" in */kyavserver) ;; *) continue ;; esac
      o=$d/''${p#/proc/}
      mkdir -p "$o"
      for t in "$p"/task/*; do
        echo "tid=''${t##*/} comm=$(cat "$t/comm") state=$(awk '{print $3}' "$t/stat") wchan=$(cat "$t/wchan")"
      done > "$o/threads"
      timeout 90 gdb -p "''${p#/proc/}" -batch -ex 'set pagination off' -ex 'thread apply all bt' > "$o/gdb.txt" 2>&1
    done
  '';

  probe = pkgs.linkFarm "kyber-hang-probe-files" [
    { name = "kyber_cycles.py"; path = ./kyber_cycles.py; }
    { name = "hang_cycles.py"; path = ./hang_cycles.py; }
  ];

  mk = { name, cycles ? 150, gdb ? false }:
    pkgs.testers.nixosTest {
      inherit name;
      skipTypeCheck = true;
      globalTimeout = 7200;
      nodes.desktop = { lib, ... }: {
        imports = [
          (mkNodeWith {
            persistentHome = false;
            seedDisc = seedWithEnv "${name}-seed" "KYBER_LOG_LEVEL=info\n" (mkNetwork {
              address = "10.0.2.15/24";
              gateway = "10.0.2.2";
              dns = "10.0.2.3";
            });
          })
        ];
        environment.systemPackages = lib.optionals gdb [ pkgs.gdb pkgs.strace ];
        services.journald.settings.Journal.ForwardToConsole = lib.mkForce "no";
      };
      testScript = ''
        import json
        import os
        from datetime import timedelta

        out = os.environ["out"]
        start_all()
        desktop.wait_for_unit("windbreak-desktop.service")
        desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
        desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
        desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
        desktop.succeed("mkdir -p /tmp/hc /tmp/ev && cp ${probe}/*.py /tmp/hc/")
        res = desktop.execute(
            "cd /tmp/hc && ${pkgs.python3}/bin/python3 hang_cycles.py ${idp}/token ${toString cycles} ${if gdb then hook else "-"}",
            timeout=None,
        )[1]
        print(res, flush=True)
        summary = json.loads([l for l in res.splitlines() if '"summary"' in l][-1])
        print(f"RESULT ${name}: {summary['no_video']} of {summary['cycles']} sessions without video, {summary['no_audio']} without audio", flush=True)
        desktop.execute("cd /tmp && tar czf ev.tgz ev")
        desktop.copy_from_machine("/tmp/ev.tgz", "")
        open(f"{out}/summary.json", "w").write(json.dumps(summary))
      '';
    };
in
{
  kyber-hang-probe = mk { name = "kyber-hang-probe"; };
  kyber-hang-probe-gdb = mk { name = "kyber-hang-probe-gdb"; gdb = true; };
}
