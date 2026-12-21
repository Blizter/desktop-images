# Stale connections (work/patches/kyctl-port-release.patch keeps the data-plane endpoint for
# kycontroller's life, so it no longer closes every connection when the last session ends): when the
# server ends a session, that session's own WebTransport connection must still close. A headless
# Chromium on a second VM (checks/takeover_probe.py) streams on page A, then
#   - logout: A logs out with its own cookie: A's connection closes within 2 s and A is given no
#     further video chunks on it;
#   - takeover: page B, the same user in a second window, opens the web client and takes the seat
#     (kyctl-seat-takeover.patch): A's connection closes at B's sign-in (between 10 s before and 2 s
#     after B's own connection), A is given no further chunks, and B keeps playing.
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


      def stale_check(scenario, trigger, limit_ms):
          """A's connection that was open before `trigger` (page ms) closes within limit_ms of it, and
          gets no chunk from 0.5 s after its close until A opens a connection of its own again."""
          samples = a_samples(scenario)
          before = [s for s in samples if s["now"] <= trigger]
          active = before[-1]["wt"]["created"] if before else 0
          closed = [c for s in samples for c in s["wt"]["closed"] if c["n"] == active]
          closed_at = closed[0]["at"] if closed else None
          if closed_at is None:
              result(f"{scenario}: page A's WebTransport connection closes", False, f"connection {active} never closed")
              return
          delay = closed_at - trigger
          detail = f"connection {active} closed {delay} ms after the trigger" + (f" ({closed[0]['error']})" if closed[0]["error"] else "")
          result(f"{scenario}: page A's WebTransport connection closes within {limit_ms} ms", 0 <= delay <= limit_ms, detail)
          created_at = samples[-1]["wt"]["createdAt"]
          until = created_at[active] if len(created_at) > active else samples[-1]["now"]
          window = [s for s in samples if closed_at + 500 <= s["now"] <= until]
          if len(window) < 2:
              result(f"{scenario}: page A is given no video after its connection closed", False, "too few samples to tell")
              return
          first, last = window[0]["dec"]["decode"], window[-1]["dec"]["decode"]
          result(f"{scenario}: page A is given no video after its connection closed", first == last,
                 f"chunks {first} -> {last} over {(window[-1]['now'] - window[0]['now']) / 1000:.1f} s"
                 + (f", until A opened connection {active + 1}" if len(created_at) > active else ", until the end of the watch"))


      result("logout: A streamed", out["logout"]["streaming"])
      if out["logout"]["streaming"]:
          result("logout: the page's POST /session/logout answers 200", out["logout"].get("status") == 200, str(out["logout"].get("status")))
          stale_check("logout", out["logout"]["at"], 2000)
      result("takeover: A streamed", out["takeover"]["streaming"])
      if out["takeover"]["streaming"]:
          b = [s for s in out["takeover"]["samples"] if s["page"] == "B"]
          b_plays = [s for s in b if s["dec"] and s["dec"]["output"] > 0]
          result("takeover: B plays", bool(b_plays), f"first frame {(b_plays[0]['now'] - out['takeover']['at']) / 1000:.1f} s after B opened" if b_plays else "never")
          # The takeover happens at B's sign-in, a few seconds before B opens its own connection: A's must
          # close between 10 s before and 2 s after B's.
          b_connected = next((s["wt"]["createdAt"][0] for s in b if s["wt"] and s["wt"]["createdAt"]), None)
          result("takeover: B opens a WebTransport connection", b_connected is not None)
          if b_connected is not None:
              stale_check("takeover", b_connected - 10000, 12000)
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
