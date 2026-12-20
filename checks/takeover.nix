# Stale connections (work/patches/kyctl-port-release.patch keeps the data-plane endpoint for
# kycontroller's life, so it no longer closes every connection when the last session ends): when the
# server ends a session, that session's own WebTransport connection must still close. A headless
# Chromium on a second VM (checks/takeover_probe.py) streams on page A, then
#   - logout: A logs out with its own cookie: A's connection closes within 2 s and A is given no
#     further video chunks on it;
#   - takeover: page B, the same user in a second window, opens the web client and takes the seat
#     (kyctl-seat-takeover.patch): A's connection closes before B plays, A is given no further
#     chunks, and B keeps playing.
# Any miss fails the build.
{ self, pkgs }:

let
  inherit (import ./nodes.nix { inherit self pkgs; }) mkNodeWith seedWithEnv mkNetwork idp;

  test = pkgs.testers.nixosTest {
    name = "windbreak-kyber-takeover";
    globalTimeout = 1800;

    nodes.desktop = { lib, ... }: {
      imports = [ (mkNodeWith {
        persistentHome = false;
        seedDisc = seedWithEnv "windbreak-takeover-seed" "KYBER_LOG_LEVEL=info\n" (mkNetwork {
          address = "10.0.2.15/24";
          gateway = "10.0.2.2";
          dns = "10.0.2.3";
        });
      }) ];
      services.journald.settings.Journal.ForwardToConsole = lib.mkForce "no";
    };
    nodes.client = {
      virtualisation.memorySize = 3072;
      virtualisation.cores = 4;
      environment.systemPackages = [ pkgs.chromium pkgs.python3 ];
    };

    testScript = { nodes, ... }: ''
      import json
      from datetime import timedelta

      address = "${nodes.desktop.networking.primaryIPAddress}"
      failures = []


      def result(label, ok, detail=""):
          print(f"RESULT {'PASS' if ok else 'FAIL'} {label}" + (f": {detail}" if detail else ""), flush=True)
          if not ok:
              failures.append(label)


      start_all()
      desktop.wait_for_unit("windbreak-desktop.service")
      desktop.wait_until_succeeds("test -s /run/windbreak-desktop/session.env", timeout=timedelta(seconds=120))
      desktop.wait_until_succeeds("as-desktop xdotool search --class xfce4-panel", timeout=timedelta(seconds=180))
      desktop.wait_until_succeeds("fetch https://127.0.0.1:8443/webclient/ | grep -qx 200", timeout=timedelta(seconds=120))
      client.wait_for_unit("multi-user.target")
      token = open("${idp}/token").read().strip()
      client.copy_from_host("${./browser_probe.py}", "/tmp/browser_probe.py")
      client.copy_from_host("${./takeover_probe.py}", "/tmp/takeover_probe.py")
      client.execute(
          "chromium --headless=new --no-sandbox --disable-gpu --ignore-certificate-errors "
          "--autoplay-policy=no-user-gesture-required --window-size=1280,720 "
          "--remote-debugging-port=9222 --user-data-dir=/tmp/chrome about:blank >/tmp/chromium.log 2>&1 &"
      )
      client.wait_until_succeeds("python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:9222/json/version')\"", timeout=timedelta(seconds=120))
      mark = desktop.succeed("date '+%Y-%m-%d %H:%M:%S.%N'").strip()[:23]
      url = f"https://{address}:8443/webclient/#kyber={token}"
      client.succeed(f"timeout 900 python3 /tmp/takeover_probe.py '{url}' >/tmp/takeover.json 2>/tmp/takeover.err")
      print("PROBE progress\n" + client.succeed("cat /tmp/takeover.err"))
      out = json.loads(client.succeed("tail -n 1 /tmp/takeover.json"))
      kyber = desktop.succeed(f"journalctl -u windbreak-desktop.service --since '{mark}' --no-pager -o cat | grep kycontroller | cut -c1-240")


      def a_samples(scenario):
          return [s for s in out[scenario]["samples"] if s["page"] == "A"]


      def stale_check(scenario, limit_ms, before_ms=None):
          """A's connection that was open at the scenario's moment closes; no chunk comes after."""
          at = out[scenario]["at"]
          samples = a_samples(scenario)
          before = [s for s in samples if s["now"] <= at]
          active = before[-1]["wt"]["created"] if before else 0
          closed = [c for s in samples for c in s["wt"]["closed"] if c["n"] == active]
          closed_at = closed[0]["at"] if closed else None
          detail = f"connection {active} closed {closed_at - at} ms after the trigger" if closed_at else f"connection {active} never closed"
          if closed_at and closed[0]["error"]:
              detail += f" ({closed[0]['error']})"
          ok = closed_at is not None and closed_at - at <= limit_ms and (before_ms is None or closed_at <= before_ms)
          result(f"{scenario}: page A's WebTransport connection closes", ok, detail)
          if closed_at is None:
              return
          # Chunks A was given from 1 s after the close until the end of the watch (or a new connection of its own).
          window = [s for s in samples if s["now"] >= closed_at + 1000 and s["wt"]["created"] == active]
          if len(window) < 2:
              result(f"{scenario}: page A is given no video after its connection closed", False, "too few samples to tell")
              return
          first, last = window[0]["dec"]["decode"], window[-1]["dec"]["decode"]
          result(f"{scenario}: page A is given no video after its connection closed", first == last,
                 f"chunks {first} -> {last} over {(window[-1]['now'] - window[0]['now']) / 1000:.1f} s; A opened {samples[-1]['wt']['created']} connections in all")


      result("logout: A streamed", out["logout"]["streaming"])
      if out["logout"]["streaming"]:
          result("logout: the page's POST /session/logout answers 200", out["logout"].get("status") == 200, str(out["logout"].get("status")))
          stale_check("logout", 2000)
      result("takeover: A streamed", out["takeover"]["streaming"])
      if out["takeover"]["streaming"]:
          b = [s for s in out["takeover"]["samples"] if s["page"] == "B"]
          b_plays = [s for s in b if s["dec"] and s["dec"]["output"] > 0]
          result("takeover: B plays", bool(b_plays), f"first frame {(b_plays[0]['now'] - out['takeover']['at']) / 1000:.1f} s after B opened" if b_plays else "never")
          stale_check("takeover", 30000, b_plays[0]["now"] if b_plays else None)
          tail = [s for s in b if s["now"] >= b[-1]["now"] - 10000]
          result("takeover: B keeps getting video", len(tail) >= 2 and tail[-1]["dec"]["decode"] > tail[0]["dec"]["decode"],
                 f"chunks {tail[0]['dec']['decode']} -> {tail[-1]['dec']['decode']}" if len(tail) >= 2 else "no samples")
          result("takeover: kycontroller logged the takeover", "takes over their own session" in kyber)
      print("KYBER kycontroller lines\n" + "\n".join(l for l in kyber.splitlines() if any(k in l for k in ["Kymux", "Session", "takes over", "Logging in", "Refusing"]))[-5000:])
      print("BROWSER A events (last 30)\n" + "\n".join(out["events_a"][-30:]))
      assert not failures, failures
    '';
  };
in
{
  kyber-takeover = test;
}
