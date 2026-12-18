# The edges of the operator's contract that the main session test does not reach:
#
# - `session-dataplane`: the lab operator gives every exposed session its own UDP port for the stream
#   (windbreak --stream-ports 20000-20999, KYBER_DATAPLANE_PORT in session.env, written with the TLS
#   pair). Kyber listens on it, the image's firewall accepts exactly that port and nothing else new, and a
#   browser on a second VM streams through it (QUIC to UDP 20000).
# - `session-failclosed`: with no TLS pair, with the identity provider unreachable, and with a data-plane
#   port the firewall will not open, nothing listens on 8443, the unit does not restart in a loop, and
#   (where the desktop started at all) the VM powers off.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv sessionEnv idp;
  inherit (import ./fixtures.nix { inherit pkgs; }) mkSeedWith mkNetwork;

  userNet = mkNetwork {
    address = "10.0.2.15/24";
    gateway = "10.0.2.2";
    dns = "10.0.2.3";
  };
  seedFor = name: extraEnv: tls: mkSeedWith { inherit name tls; sessionEnv = sessionEnv + extraEnv; networkConfig = userNet; };

  dataplane = pkgs.testers.nixosTest {
    name = "windbreak-session-dataplane";
    nodes.desktop = mkNodeWith { persistentHome = false; seedDisc = seedFor "dataplane-seed" "KYBER_DATAPLANE_PORT=20000\n" true; };
    nodes.client = {
      virtualisation.memorySize = 3072;
      virtualisation.cores = 4;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };
    testScript = { nodes, ... }: ''
      import re
      import time
      from datetime import timedelta

      failures = []


      def check(label, condition, detail=""):
          print(f"CHECK {'ok  ' if condition else 'FAIL'} {label}" + (f": {detail}" if detail else ""), flush=True)
          if not condition:
              failures.append(label)


      start_all()
      desktop.wait_for_unit("windbreak-dataplane-port.service")
      desktop.wait_for_unit("windbreak-desktop.service")
      desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=180))
      print("UNIT windbreak-dataplane-port:", desktop.succeed("journalctl -u windbreak-dataplane-port.service --no-pager -o cat"))

      def accepted_ports():
          rules = desktop.succeed("iptables -S nixos-fw")
          return rules, sorted(set(re.findall(r"-p (tcp|udp) .*--dport (\d+) -j nixos-fw-accept", rules)))

      rules, ports = accepted_ports()
      print("FIREWALL nixos-fw\n" + rules)
      check("the firewall accepts exactly TCP 8443 and 8444, UDP 8443 and the session's UDP 20000", ports == [("tcp", "8443"), ("tcp", "8444"), ("udp", "20000"), ("udp", "8443")], str(ports))

      address = "${nodes.desktop.networking.primaryIPAddress}"
      token = open("${idp}/token").read().strip()
      client.wait_for_unit("multi-user.target")
      client.copy_from_host("${./browser_probe.py}", "/tmp/browser_probe.py")
      client.execute(
          "chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors "
          "--autoplay-policy=no-user-gesture-required --window-size=1920,1080 "
          "--remote-debugging-port=9222 --user-data-dir=/tmp/chrome about:blank >/tmp/chromium.log 2>&1 &"
      )
      client.wait_until_succeeds("python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')\"", timeout=timedelta(seconds=120))
      client.execute(f"python3 /tmp/browser_probe.py 'https://{address}:8443/webclient/#kyber={token}' 40 - >/tmp/probe.json 2>/tmp/probe.err &")
      desktop.wait_until_succeeds("fetch http://127.0.0.1:8444/state | grep -q '\"attached\": true'", timeout=timedelta(seconds=90))

      udp = desktop.succeed("ss -Hlunp")
      print("LISTENERS UDP while the browser streams\n" + udp)
      kyber_udp = sorted(set(re.findall(r":(\d+)\s.*kycontroller", udp)))
      check("Kyber listens on UDP 20000 and on no other UDP port", kyber_udp == ["20000"], str(kyber_udp))
      tcp = desktop.succeed("ss -Hltn")
      outside = sorted({line.split()[3].rsplit(":", 1)[1] for line in tcp.splitlines() if not line.split()[3].startswith(("127.", "[::1]", "127.0.0.53"))})
      check("TCP listens on 8443 and 8444 only, outside the loopback", set(outside) <= {"8443", "8444"}, str(outside))

      time.sleep(25)  # the stream runs: packets pass the rule
      counters = desktop.succeed("iptables -nvx -L nixos-fw")
      line = [l for l in counters.splitlines() if "dpt:20000" in l]
      print("FIREWALL counters\n" + counters)
      packets = int(line[0].split()[0]) if line else 0
      check("packets passed through the UDP 20000 rule", packets > 100, str(packets))
      client.succeed("touch /tmp/probe.stop")
      client.wait_until_succeeds("test -s /tmp/probe.json", timeout=timedelta(seconds=120))
      events = client.succeed("grep -a '^EVENT' /tmp/probe.err | cut -c1-200")
      print("CLIENT events\n" + events)
      check("the client was told port 20000 and connected over WebTransport", "Port: 20000" in events and "Session started" in events, events[-400:])
      check("the page reached Streaming", "Streaming started" in events, events[-300:])
      assert not failures, failures
    '';
  };

  mkFail = { name, tls ? true, extra ? "", withIdp ? true }: { lib, ... }: {
    imports = [ (mkNodeWith {
      persistentHome = false;
      memory = 3072;
      cores = 2;
      inherit withIdp;
      seedDisc = seedFor "${name}-seed" extra tls;
    }) ];
    # Test only: the VM powers off within seconds of the failure, faster than a poll can ask, so a
    # service records what happened into the directory shared with the host.
    systemd.services.windbreak-test-recorder = {
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.systemd pkgs.iproute2 pkgs.gnugrep pkgs.coreutils ];
      script = ''
        journalctl -f -n all -o cat -u windbreak-desktop.service -u windbreak-dataplane-port.service >>/tmp/shared/${name}.journal &
        while true; do
          ss -Hltn | grep -q ':8443 ' && echo LISTENING >>/tmp/shared/${name}.events
          systemctl show -p InvocationID --value windbreak-desktop.service >>/tmp/shared/${name}.events
          sleep 0.2
        done
      '';
    };
  };

  failclosed = pkgs.testers.nixosTest {
    name = "windbreak-session-failclosed";
    nodes.notls = mkFail { name = "notls"; tls = false; };
    nodes.noidp = mkFail { name = "noidp"; withIdp = false; };
    nodes.badport = mkFail { name = "badport"; extra = "KYBER_DATAPLANE_PORT=30000\n"; };
    nodes.longport = mkFail { name = "longport"; extra = "KYBER_DATAPLANE_PORT=1234567\n"; };
    testScript = ''
      import time

      failures = []


      def check(label, condition, detail=""):
          print(f"CHECK {'ok  ' if condition else 'FAIL'} {label}" + (f": {detail}" if detail else ""), flush=True)
          if not condition:
              failures.append(label)


      def watch_until_off(machine, limit):
          """Wait for the VM to be gone; read what the recorder wrote: was 8443 ever open, how many unit invocations, the journal."""
          started = time.monotonic()
          while time.monotonic() - started < limit:
              try:
                  machine.execute("true", timeout=5)
              except Exception:
                  break
              time.sleep(0.5)
          else:
              return None, limit
          took = time.monotonic() - started
          events = (machine.shared_dir / f"{machine.name}.events").read_text() if (machine.shared_dir / f"{machine.name}.events").exists() else ""
          journal = (machine.shared_dir / f"{machine.name}.journal").read_text() if (machine.shared_dir / f"{machine.name}.journal").exists() else ""
          starts = {line for line in events.splitlines() if re.fullmatch(r"[0-9a-f]{32}", line)}
          return {"listened": "LISTENING" in events, "starts": starts, "journal": journal}, took


      import re
      start_all()
      # (node, text the journal must hold, how often the desktop unit may have started)
      cases = [
          (notls, "cannot read", 1),
          (noidp, "Failed to fetch OpenID configuration", 1),
          (badport, "outside 20000-20999", 0),
          (longport, "not a port number (1 to 5 digits)", 0),
      ]
      for machine, needle, starts in cases:
          seen, took = watch_until_off(machine, 150)
          if seen:
              print(f"{machine.name}: end of the VM after {took:.1f} s; the lines that say why:\n" + "\n".join(l for l in seen["journal"].splitlines() if re.search("windbreak-kyber|windbreak-dataplane|OpenID|nvalid|exited|the session is down|cannot|stopp", l)))
          else:
              print(f"{machine.name}: the VM was still up after {took:.1f} s")
          check(f"{machine.name}: the VM powers off by itself", seen is not None, f"{took:.1f}")
          if seen is not None:
              check(f"{machine.name}: nothing ever listened on 8443", not seen["listened"])
              check(f"{machine.name}: the desktop unit started {starts} time(s) (no restart loop)", len(seen["starts"]) == starts, str(seen["starts"]))
              check(f"{machine.name}: the unit said why ({needle})", needle in seen["journal"], seen["journal"][-300:])

      # They powered off by themselves: tell the driver, which would otherwise talk to them at the end.
      for machine, _, _ in cases:
          machine.wait_for_shutdown()
      assert not failures, failures
    '';
  };

  # A home that already holds a LibreOffice profile whose registrymodifications.xcu is broken (a power
  # cut in the middle of its write leaves one): empty, or not XML.
  brokenHome = name: content: pkgs.runCommand "windbreak-home-${name}" {
    nativeBuildInputs = [ pkgs.e2fsprogs pkgs.fakeroot ];
  } ''
    mkdir -p tree/.config/libreoffice/4/user
    printf '%s' ${pkgs.lib.escapeShellArg content} >tree/.config/libreoffice/4/user/registrymodifications.xcu
    truncate -s 256M $out
    fakeroot sh -c 'chown -R 1000:1000 tree && mke2fs -q -t ext4 -L windbreak-home -E root_owner=1000:1000 -d tree $out'
  '';

  xcu = pkgs.testers.nixosTest {
    name = "windbreak-session-xcu";
    nodes = pkgs.lib.genAttrs [ "empty" "garbage" ] (kind: { lib, ... }: {
      imports = [ (mkNodeWith {
        persistentHome = false;
        memory = 4096;
        cores = 2;
        seedDisc = seedFor "xcu-seed" "" true;
        homeImage = brokenHome kind (if kind == "empty" then "" else "garbage: a power cut, not xml <<<");
      }) ];
    });
    testScript = ''
      from datetime import timedelta
      start_all()
      for machine in [empty, garbage]:
          machine.wait_for_unit("windbreak-desktop.service")
          machine.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=240))
          xcu = machine.succeed("cat /home/user/.config/libreoffice/4/user/registrymodifications.xcu")
          print(machine.name, "profile:\n" + xcu)
          assert 'oor:name="Enabled"' in xcu and "AutoSave" in xcu, xcu
          assert '<prop oor:name="TimeIntervall" oor:op="fuse"><value>1</value>' in xcu, xcu
          machine.succeed("test -e /home/user/.config/libreoffice/4/user/registrymodifications.xcu.broken")
          print(machine.name, "moved aside:", machine.succeed("ls -l /home/user/.config/libreoffice/4/user/"))
          machine.succeed("systemctl is-active windbreak-desktop.service")
          journal = machine.succeed("journalctl -u windbreak-desktop.service --no-pager -o cat | grep windbreak-xcu-defaults")
          print(machine.name, "said:", journal)
          assert "moved to" in journal, journal
    '';
  };
  # Investigation: Kyber fetches the identity provider's keys at every start; restart the desktop many
  # times and see whether one fetch ever fails (it would power the VM off).
  idpStress = pkgs.testers.nixosTest {
    name = "windbreak-idp-stress";
    nodes = pkgs.lib.genAttrs (map (n: "n${toString n}") (pkgs.lib.range 1 8)) (_: mkNodeWith {
      persistentHome = false;
      memory = 2560;
      cores = 1;
      seedDisc = seedFor "stress-seed" "" true;
    });
    testScript = ''
      from datetime import timedelta
      start_all()
      failed = []
      for machine in machines:
          try:
              machine.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=240))
              print(f"STRESS {machine.name}: Kyber is serving", flush=True)
          except Exception as error:
              print(f"STRESS {machine.name}: FAILED ({type(error).__name__})", flush=True)
              failed.append(machine.name)
      print(f"STRESS done: {len(machines) - len(failed)} of {len(machines)} nodes served; failed: {failed}")
      assert not failed, failed
    '';
  };
  # Investigation: `xfce4-session-logout --halt --fast` did not return in 900 s once in three runs of
  # desktop-office. Eight nodes, one call each, with a timeout and what the session says if it hangs.
  haltStress = pkgs.testers.nixosTest {
    name = "windbreak-halt-stress";
    nodes = pkgs.lib.genAttrs (map (n: "n${toString n}") (pkgs.lib.range 1 8)) (_: mkNodeWith {
      persistentHome = false;
      memory = 2560;
      cores = 1;
      seedDisc = seedFor "halt-seed" "" true;
    });
    testScript = ''
      import time
      from datetime import timedelta
      start_all()
      for machine in machines:
          machine.wait_for_unit("windbreak-desktop.service")
          machine.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=240))
          machine.wait_until_succeeds("as-desktop wmctrl -m | grep -q Xfwm4", timeout=timedelta(seconds=120))
      hung = []
      for machine in machines:
          t = time.monotonic()
          machine.execute("(as-desktop timeout 40 xfce4-session-logout --halt --fast; echo exit=$? >/tmp/halt.exit) >/tmp/halt.out 2>&1 &")
      for machine in machines:
          try:
              machine.wait_for_shutdown(timeout=timedelta(seconds=120))
              print(f"HALT {machine.name}: powered off", flush=True)
          except Exception as error:
              print(f"HALT {machine.name}: still up after 120 s ({type(error).__name__})", flush=True)
              hung.append(machine.name)
              print(machine.execute("cat /tmp/halt.exit /tmp/halt.out; systemctl is-active windbreak-desktop.service; journalctl -u windbreak-desktop.service --no-pager -o cat | tail -25; ps -eo pid,etimes,stat,wchan:20,args | grep -E 'xfce4-session|logout|xfwm|dbus' | head -20")[1])
      print(f"HALT done: {len(machines) - len(hung)} of {len(machines)} powered off; hung: {hung}")
      assert not hung, hung
    '';
  };
in
{
  halt-stress = haltStress;
  idp-stress = idpStress;
  session-xcu = xcu;
  session-failclosed = failclosed;
  session-dataplane = dataplane;
}
