#!/usr/bin/env python3
"""The web client's audio buffer target in every way a page starts or restarts a stream, read from
headless Chromium (DevTools). Prints one JSON object on the last line.

Usage: browser_audio_flows.py HANDOFF_URL
Chromium must run with --remote-debugging-port=9222 (browser_probe.py's setup). The page's
AudioWorkletNode and WebSocket are wrapped before it loads: the worklet is given the player's
target buffer (`targetBuffering`) and a SharedArrayBuffer whose fields count underflows.
Flows: portal handoff; the page's own reconnect after the control connection dropped; the tab frozen
and resumed (sleep); a plain reload (no handoff: no stream starts) and then the sidebar's Connect
(updateConfig(), as Restart and the settings apply); a reload through the portal (a handoff again);
updateStreamingConfig() called directly.
Standard library only (the DevTools client is browser_probe.py's)."""
import http.client
import json
import sys
import time

sys.path.insert(0, "/tmp")
from browser_probe import Cdp  # noqa: E402

INJECT = """
(() => {
  const ka = window.__ka = { nodes: [], sockets: [], cfg: [] };
  // every value the page's updateStreamingConfig() hands the (wasm) config builder
  const reflectSet = Reflect.set;
  Reflect.set = function (target, key, value, ...rest) {
    if (typeof key === "string") ka.cfg.push([key, typeof value === "number" && isNaN(value) ? "NaN" : value]);
    return reflectSet.call(Reflect, target, key, value, ...rest);
  };
  const OrigNode = window.AudioWorkletNode;
  window.AudioWorkletNode = class extends OrigNode {
    constructor(context, name, options) {
      super(context, name, options);
      const o = (options && options.processorOptions) || {};
      ka.nodes.push({ at: Math.round(performance.now()), sampleRate: o.sampleRate, target: o.targetBuffering, alloc: o.allocSize, sab: o.sab });
    }
  };
  const OrigSocket = window.WebSocket;
  window.WebSocket = class extends OrigSocket {
    constructor(...args) { super(...args); ka.sockets.push(this); }
  };
})();
"""

STATE = """
(() => {
  const ka = window.__ka || { nodes: [], sockets: [], cfg: [] };
  return JSON.stringify({
    nodes: ka.nodes.map(n => {
      let f = null;
      try { f = Array.from(new Int32Array(n.sab, 0, 6)); } catch (e) {}
      return { at: n.at, sampleRate: n.sampleRate, target: n.target, alloc: n.alloc, fields: f };
    }),
    sockets: ka.sockets.map(s => [s.url, s.readyState]),
    cfg: ka.cfg,
    text: document.body ? document.body.innerText.slice(0, 120) : "",
  });
})()
"""


def main():
    url = sys.argv[1]
    connection = http.client.HTTPConnection("127.0.0.1", 9222, timeout=30)
    connection.request("GET", "/json/list")
    pages = [page for page in json.loads(connection.getresponse().read()) if page.get("type") == "page"]
    cdp = Cdp(pages[0]["webSocketDebuggerUrl"].split("9222", 1)[1])
    cdp.sock.settimeout(180)
    for domain in ("Page", "Runtime", "Log"):
        cdp.call(f"{domain}.enable")
    cdp.call("Page.addScriptToEvaluateOnNewDocument", source=INJECT)

    def state():
        value = cdp.call("Runtime.evaluate", expression=STATE, returnByValue=True).get("result", {}).get("result", {}).get("value")
        return json.loads(value) if value else {"nodes": [], "sockets": [], "text": ""}

    def wait_for_nodes(count, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            current = state()
            if len(current["nodes"]) >= count:
                return current
            time.sleep(2)
        return state()

    def summary(node, settle):
        sample_rate = node.get("sampleRate") or 48000
        target = node.get("target")
        return {
            "target_raw": target,
            "sample_rate": sample_rate,
            # the worklet's target is in samples (frames); a small number would be milliseconds
            "target_ms": None if target is None else round(target / sample_rate * 1000) if target > 1000 else target,
            "fields_after_settle": settle,
        }

    flows = {}

    def audio_buffer_values(cfg, since):
        return [value for key, value in cfg[since:] if key == "audio_buffer"]

    def run(name, count_before, action, observe=15, wait=150):
        cfg_before = len(state()["cfg"])
        action()
        current = wait_for_nodes(count_before + 1, wait)
        # What updateStreamingConfig() gave the config builder during this flow: audio_buffer values, and
        # how many parameters were set (no audio_buffer among them means the player's own default, 50 ms).
        cfg_note = {"config_audio_buffer": audio_buffer_values(current["cfg"], cfg_before), "config_params_set": len(current["cfg"]) - cfg_before}
        if len(current["nodes"]) <= count_before:
            flows[name] = {"node": None, "note": "no new audio player within %d s" % wait, **cfg_note}
            print("FLOW", name, flows[name], file=sys.stderr, flush=True)
            return current
        time.sleep(observe)
        current = state()
        flows[name] = {**summary(current["nodes"][count_before], current["nodes"][count_before]["fields"]), **cfg_note}
        print("FLOW", name, flows[name], file=sys.stderr, flush=True)
        return current

    def navigate(target):
        cdp.call("Page.navigate", url="about:blank")
        time.sleep(1)
        cdp.call("Page.navigate", url=target)

    # 1. the portal's handoff
    current = run("handoff", 0, lambda: navigate(url))
    n = len(current["nodes"])
    # 2. the control connection drops: the page's own reconnect (auto reconnect is on by default)
    current = run("reconnect_after_drop", n, lambda: cdp.call("Runtime.evaluate", expression="__ka.sockets.filter(s => /[/]ws$/.test(s.url) && s.readyState === 1).forEach(s => s.close())"))
    n = len(current["nodes"])
    # 3. the tab sleeps (frozen by the browser) and wakes
    def sleep_tab():
        cdp.call("Page.setWebLifecycleState", state="frozen")
        time.sleep(20)
        cdp.call("Page.setWebLifecycleState", state="active")
    current = run("tab_frozen_20s", n, sleep_tab, wait=60)
    n = len(current["nodes"])
    # 5. a plain reload: no handoff, so no stream starts (the page sends the user back to the portal)
    cdp.call("Page.reload")
    time.sleep(25)
    after = state()
    flows["plain_reload"] = {"players_started": len(after["nodes"]), "page": after["text"]}
    print("FLOW plain_reload", flows["plain_reload"], file=sys.stderr, flush=True)
    # 5b. on that page the sidebar is built: its Connect runs updateConfig() before it signs in (the
    # sign-in itself needs the identity provider, which this browser cannot reach, so no stream follows)
    cfg_before = len(after["cfg"])
    cdp.call("Runtime.evaluate", expression="document.getElementById('connect').click()")
    time.sleep(8)
    now = state()
    flows["sidebar_connect"] = {"config_audio_buffer": audio_buffer_values(now["cfg"], cfg_before), "config_params_set": len(now["cfg"]) - cfg_before}
    print("FLOW sidebar_connect", flows["sidebar_connect"], file=sys.stderr, flush=True)
    # 6. a reload through the portal: a handoff again
    run("reload_through_portal", 0, lambda: navigate(url))
    # 7. the one place every flow passes through, called as the sidebar's flows call it: an empty sidebar,
    # a cleared number field, a value the user gave, and zero (a value too)
    direct = {}
    for label, argument in (("empty", "{}"), ("NaN", "{audio_buffer: NaN}"), ("user_80", "{audio_buffer: 80}"), ("user_0", "{audio_buffer: 0}")):
        before = len(state()["cfg"])
        cdp.call("Runtime.evaluate", expression="import(new URL('script.js', location.href.split('#')[0]).href).then(m => m.updateStreamingConfig(%s))" % argument, awaitPromise=True)
        direct[label] = audio_buffer_values(state()["cfg"], before)
    flows["updateStreamingConfig_direct"] = direct
    print("FLOW updateStreamingConfig_direct", direct, file=sys.stderr, flush=True)
    cdp.call("Page.navigate", url="about:blank")
    print(json.dumps(flows))


main()
