# SPIKE (kyber-hang): reproduce the start-up hang of Kyber's video process in a test VM, with the
# WebSocket probe in a loop, and take evidence (gdb, /proc, strace) from the hung process.
# gdb and strace are in this test node only. Variants change one thing each.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv mkNetwork idp;
  lib = pkgs.lib;
  realKyber = self.nixosConfigurations.office.config.windbreak.kyber.package;

  # SPIKE: the same Kyber with the one-hunk txproto patch (checks/txproto-signal-under-lock.patch).
  fixedKyber = realKyber.override {
    kymedia = realKyber.kymedia.overrideAttrs (old: {
      postPatch = old.postPatch + ''
        patch -d kymedia/subprojects/txproto -p1 < ${./txproto-signal-under-lock.patch}
      '';
    });
  };

  # kycontroller with `sed` expressions applied to its configuration file first (test only: the
  # module's guardrail options are read-only, a variant such as multi_client = true needs this).
  wrapKyber = base: sedExprs: pkgs.runCommand "kyber-spike-wrapped" { } ''
    mkdir -p $out/bin
    for f in ${base}/bin/*; do ln -s $f $out/bin/; done
    rm $out/bin/kycontroller
    ln -s ${base}/share $out/share
    cat > $out/bin/kycontroller <<'EOF'
    #!${pkgs.runtimeShell}
    ${lib.concatMapStrings (e: "${pkgs.gnused}/bin/sed -i ${lib.escapeShellArg e} \"$2\"\n") sedExprs}
    exec ${base}/bin/kycontroller "$@"
    EOF
    chmod +x $out/bin/kycontroller
  '';

  gdbDispatch = pkgs.writeText "dispatch.gdb" ''
    python
    for th in gdb.selected_inferior().threads():
        th.switch()
        f = gdb.newest_frame()
        while f is not None:
            if f.name() == 'sp_eventlist_dispatch':
                f.select()
                print("== THREAD", th.num, th.name, "frame", f.level())
                for expr in ['event->id', 'event->type', 'event->dep_done', 'event->dep_ctx', 'type', 'i', 'list->entries_num']:
                    try:
                        print(expr, '=', gdb.parse_and_eval(expr))
                    except Exception as e:
                        print(expr, 'ERR', e)
                try:
                    gdb.execute('info locals')
                except Exception as e:
                    print('locals ERR', e)
            f = f.older()
    end
  '';

  hook = pkgs.writeShellScript "hang-evidence" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gawk pkgs.procps pkgs.gdb pkgs.strace pkgs.systemd pkgs.gnused ]}
    tag=$1
    d=/tmp/ev/$tag
    mkdir -p "$d"
    date +%s.%N > "$d/time"
    ps -eo pid,ppid,etimes,stat,wchan:20,args | grep -E 'ky|pulse' | grep -v grep > "$d/ps"
    for p in /proc/[0-9]*; do
      pid=''${p#/proc/}
      case "$(readlink "$p/exe" 2>/dev/null)" in
        */kyavserver) ;;
        *) continue ;;
      esac
      o=$d/$pid
      mkdir -p "$o"
      tr '\0' ' ' < "$p/cmdline" > "$o/cmdline"
      echo "etimes=$(ps -o etimes= -p "$pid")" >> "$o/cmdline"
      for t in "$p"/task/*; do
        echo "tid=''${t##*/} comm=$(cat "$t/comm") state=$(awk '{print $3}' "$t/stat") utime=$(awk '{print $14}' "$t/stat") syscall=$(cut -d' ' -f1-2 "$t/syscall" 2>&1) wchan=$(cat "$t/wchan")"
        sed 's/^/    kstack /' "$t/stack" 2>&1
      done > "$o/threads" 2>&1
      timeout 90 gdb -p "$pid" -batch -ex 'set pagination off' -ex 'info threads' -ex 'thread apply all bt' > "$o/gdb.txt" 2>&1
      timeout 90 gdb -p "$pid" -batch -ex 'set pagination off' -ex 'thread apply all bt full' > "$o/gdb-full.txt" 2>&1
      timeout 90 gdb -p "$pid" -batch -x ${gdbDispatch} > "$o/gdb-dispatch.txt" 2>&1
      args=""
      for t in $(ls "$p/task"); do args="$args -p $t"; done
      timeout 6 strace -f -tt -s 100 $args -o "$o/strace.txt" > "$o/strace.err" 2>&1
    done
    date +%s.%N >> "$d/time"
  '';

  # SPIKE watchdog (the session module would do this with the unit's journal): a video process that
  # logged "Start Kymux Video" and, N seconds later, no "Send config packet" is killed.
  watchdog = pkgs.writeShellScript "spike-watchdog" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.procps pkgs.systemd ]}
    n=$1
    while true; do
      for p in /proc/[0-9]*; do
        pid=''${p#/proc/}
        case "$(readlink "$p/exe" 2>/dev/null)" in */kyavserver) ;; *) continue ;; esac
        age=$(ps -o etimes= -p "$pid" | tr -d ' ')
        [ "''${age:-0}" -ge "$n" ] || continue
        log=$(journalctl -u windbreak-desktop.service --since "-120s" --no-pager -o cat 2>/dev/null | grep -a "\[$pid\]")
        echo "$log" | grep -q "Start Kymux Video" || continue
        echo "$log" | grep -q "Send config packet" && continue
        echo "$(date +%s.%N) kill $pid age=$age" >> /tmp/watchdog.log
        kill -9 "$pid"
      done
      sleep 1
    done
  '';

  probe = pkgs.linkFarm "hang-probe" [
    { name = "kyber_cycles.py"; path = ./kyber_cycles.py; }
    { name = "hang_cycles.py"; path = ./hang_cycles.py; }
  ];

  mk =
    { name
    , cycles ? 60
    , wait ? 10
    , preDelay ? 0
    , maxHangs ? 1000
    , healthy ? 2
    , logLevel ? "info"
    , sed ? [ ]
    , cores ? 4
    , evidence ? true
    , activity ? false
    , boots ? 1
    , kyber ? realKyber
    , retryAfter ? null
    , watchdogAfter ? null
    , secondStart ? false
    }:
    pkgs.testers.nixosTest {
      inherit name;
      skipTypeCheck = true;
      globalTimeout = 14400;
      nodes.desktop = { lib, ... }: {
        imports = [
          (mkNodeWith {
            persistentHome = false;
            inherit cores;
            seedDisc = seedWithEnv "${name}-seed" "KYBER_LOG_LEVEL=${logLevel}\n" (mkNetwork {
              address = "10.0.2.15/24";
              gateway = "10.0.2.2";
              dns = "10.0.2.3";
            });
          })
        ];
        windbreak.kyber.package = lib.mkForce (if sed == [ ] then kyber else wrapKyber kyber sed);
        environment.systemPackages = [ pkgs.gdb pkgs.strace ];
        services.journald.settings.Journal = {
          ForwardToConsole = lib.mkForce "no";
          RateLimitIntervalSec = 0;
          RateLimitBurst = 0;
          RuntimeMaxUse = "2G";
        };
      };
      testScript = ''
        import json
        import os
        from datetime import timedelta

        out = os.environ["out"]
        token = open("${idp}/token").read().strip()
        summary = []
        start_all()
        for boot in range(${toString boots}):
            if boot:
                desktop.shutdown()
                desktop.start()
            desktop.wait_for_unit("windbreak-desktop.service")
            desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
            desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
            desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
            desktop.succeed("mkdir -p /tmp/hc && cp ${probe}/*.py /tmp/hc/ && mkdir -p /tmp/ev")
            if ${if activity then "True" else "False"}:
                desktop.execute("as-desktop-unit bash -c 'while true; do for x in 100 300 500 700; do wmctrl -r Nextcloud -e 0,$x,150,900,600; sleep 0.15; done; done >/dev/null 2>&1 &'")
            if ${if watchdogAfter == null then "False" else "True"}:
                desktop.execute("nohup ${watchdog} ${toString watchdogAfter} >/tmp/watchdog.out 2>&1 &")
            res = desktop.execute(
                "cd /tmp/hc && ${if secondStart then "HANG_SECOND_START=1 " else ""}${if retryAfter == null then "" else "HANG_RETRY_AFTER=${toString retryAfter} "}${pkgs.python3}/bin/python3 hang_cycles.py ${idp}/token ${toString cycles} ${if evidence then hook else "-"} ${toString wait} ${toString preDelay} ${toString maxHangs} ${if evidence then toString healthy else "0"}",
                timeout=None,
            )[1]
            print(f"BOOT {boot} CYCLES\n" + res, flush=True)
            rows = [json.loads(l) for l in res.splitlines() if l.startswith("{") and "summary" not in l]
            if ${if retryAfter == null then "False" else "True"}:
                attempts = [r["attempts"] for r in rows]
                times = [float(r["seconds_to_video"]) for r in rows if r["seconds_to_video"] is not None]
                summary.append({"boot": boot, "cycles": len(rows), "no_video": len([a for a in attempts if a > 1]), "attempts_hist": {str(a): attempts.count(a) for a in sorted(set(attempts))}, "mean_seconds_to_video": round(sum(times, 0.0) / max(len(times), 1), 2), "max_seconds_to_video": max(times) if times else None})
            else:
                summary.append({"boot": boot, "cycles": len(rows), "no_video": sum(1 for r in rows if r.get("first_video_s") is None), "no_audio": sum(1 for r in rows if r.get("first_audio_s") is None)})
            print("BOOT SUMMARY " + json.dumps(summary[-1]), flush=True)
        print("SUMMARY " + json.dumps(summary), flush=True)
        total = 0
        bad = 0
        for entry in summary:
            total += int(entry["cycles"])
            bad += int(entry["no_video"])
        print(f"RESULT ${name}: {bad} of {total} sessions without video", flush=True)
        desktop.execute("cp /tmp/watchdog.log /tmp/ev/ 2>/dev/null")
        desktop.execute("cd /tmp && tar czf ev.tgz ev; journalctl -u windbreak-desktop.service --no-pager -o short-precise | grep -v 'quinn\\|h2::' | gzip > journal.gz")
        desktop.copy_from_machine("/tmp/ev.tgz", "")
        desktop.copy_from_machine("/tmp/journal.gz", "")
        os.makedirs(out, exist_ok=True)
        open(f"{out}/summary.json", "w").write(json.dumps({"summary": summary}))
      '';
    };
in
{
  inherit fixedKyber;
  # evidence and statistics
  hang-repro = mk { name = "hang-repro"; cycles = 80; maxHangs = 3; logLevel = "info"; };
  # statistics: evidence hook off, 10 s to wait for the first video message
  stat-base = mk { name = "stat-base"; cycles = 150; evidence = false; };
  stat-fixed = mk { name = "stat-fixed"; cycles = 150; evidence = false; kyber = fixedKyber; };
  stat-multi = mk { name = "stat-multi"; cycles = 60; evidence = false; sed = [ "s/multi_client = false/multi_client = true/" ]; };
  stat-libavconv = mk { name = "stat-libavconv"; cycles = 60; evidence = false; sed = [ "/^\\[kyavserver\\]/a backend = \"libavconv\"" ]; };
  stat-predelay = mk { name = "stat-predelay"; cycles = 60; evidence = false; preDelay = 3; };
  stat-debuglog = mk { name = "stat-debuglog"; cycles = 60; evidence = false; logLevel = "debug,txproto=debug"; };
  stat-2cpu = mk { name = "stat-2cpu"; cycles = 60; evidence = false; cores = 2; };
  # workarounds
  wa-watchdog = mk { name = "wa-watchdog"; cycles = 80; evidence = false; wait = 25; watchdogAfter = 6; };
  wa-watchdog-same-login = mk { name = "wa-watchdog-same-login"; cycles = 50; evidence = false; wait = 15; watchdogAfter = 6; secondStart = true; };
  wa-retry = mk { name = "wa-retry"; cycles = 80; evidence = false; retryAfter = 5; };
  hang-repro-log = mk { name = "hang-repro-log"; cycles = 80; maxHangs = 2; logLevel = "debug,txproto=trace,ffmpeg=debug"; };
}
