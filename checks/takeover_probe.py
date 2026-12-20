#!/usr/bin/env python3
"""Does a session's WebTransport connection close when the server ends the session? Drives a
headless Chromium (DevTools protocol) on Kyber's web client in two scenarios:

  logout:   page A streams, then logs out with its own cookie (POST /session/logout from the page);
  takeover: page A streams, then page B (same user, a second window) opens the web client and takes
            the seat over (work/patches/kyctl-seat-takeover.patch).

Each page wraps WebTransport (when its `closed` promise settles) and VideoDecoder (chunks given,
frames out), read-only. Usage: takeover_probe.py URL. Prints one JSON object on stdout:
per scenario the page states sampled over time (unix ms, the page's clock); progress on stderr.

Chromium must already run with --remote-debugging-port=9222. Standard library only; the DevTools
client is browser_probe.py's, which must sit beside this file.
"""

import http.client
import json
import os
import socket
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from browser_probe import Cdp  # noqa: E402

OBSERVER = """
window.__probeWT = {created: 0, createdAt: [], closed: []};
if (window.WebTransport) {
  const Real = window.WebTransport;
  window.WebTransport = class extends Real {
    constructor(...args) {
      super(...args);
      const r = window.__probeWT;
      const n = ++r.created;
      r.createdAt.push(Date.now());
      const done = e => r.closed.push({n, at: Date.now(), error: e ? String(e) : null});
      this.closed.then(() => done(null), done);
    }
  };
}
window.__probeDecoder = {decode: 0, output: 0, lastDecodeAt: null};
if (window.VideoDecoder) {
  const Real = window.VideoDecoder;
  window.VideoDecoder = class extends Real {
    constructor(init) {
      const d = window.__probeDecoder;
      super({output: f => { d.output++; init.output(f); }, error: e => init.error(e)});
    }
    decode(chunk) {
      const d = window.__probeDecoder;
      d.decode++; d.lastDecodeAt = Date.now();
      return super.decode(chunk);
    }
  };
}
"""

STATE = """
(() => JSON.stringify({now: Date.now(), wt: window.__probeWT || null, dec: window.__probeDecoder || null,
                       text: document.body ? document.body.innerText.slice(0, 80) : ''}))()
"""


def log(*parts):
    print(*parts, file=sys.stderr, flush=True)


def get(path):
    connection = http.client.HTTPConnection("127.0.0.1", 9222, timeout=30)
    connection.request("GET", path)
    return json.loads(connection.getresponse().read())


def ws_path(url):
    return url.split("9222", 1)[1]


def prepare(cdp):
    for method in ["Page.enable", "Runtime.enable", "Log.enable", "Network.enable"]:
        cdp.call(method)
    cdp.call("Page.addScriptToEvaluateOnNewDocument", source=OBSERVER)
    cdp.sock.settimeout(30)


def state(cdp):
    try:
        answer = cdp.call("Runtime.evaluate", expression=STATE, returnByValue=True)
    except (socket.timeout, OSError):  # a page busy decoding can be slow to answer
        return None
    value = answer.get("result", {}).get("result", {}).get("value")
    return json.loads(value) if value else None


def wait(cdp, condition, seconds, samples, name):
    """Samples the page every 0.5 s until condition(state) or the time is up; returns the last state."""
    end = time.monotonic() + seconds
    last = None
    while time.monotonic() < end:
        current = state(cdp)
        if current:
            samples.append({"page": name, **current})
            last = current
            if condition(current):
                return current
        time.sleep(0.5)
    return last


def streaming(current):
    return bool(current and current["dec"] and current["dec"]["output"] > 0)


def open_stream(cdp, url, samples, name):
    cdp.call("Page.navigate", url="about:blank")
    time.sleep(1)
    cdp.call("Page.navigate", url=url)
    current = wait(cdp, streaming, 120, samples, name)
    log(f"{name}: streaming {streaming(current)}")
    return streaming(current)


def main():
    url = sys.argv[1]
    out = {}
    pages = [page for page in get("/json/list") if page.get("type") == "page"]
    a = Cdp(ws_path(pages[0]["webSocketDebuggerUrl"]))
    prepare(a)

    # Logout: the server ends A's session; A's connection must close.
    samples = []
    out["logout"] = {"streaming": open_stream(a, url, samples, "A"), "samples": samples}
    if out["logout"]["streaming"]:
        wait(a, lambda s: False, 3, samples, "A")
        # The page's clock when it sends the request: the trigger.
        answer = a.call("Runtime.evaluate", awaitPromise=True, returnByValue=True,
                        expression="(() => { const at = Date.now(); return fetch('/session/logout', {method: 'POST', credentials: 'same-origin'}).then(r => JSON.stringify({at, status: r.status})); })()")
        sent = json.loads(answer.get("result", {}).get("result", {}).get("value") or "{}")
        out["logout"]["status"] = sent.get("status")
        out["logout"]["at"] = sent.get("at")
        log("A: logged out", out["logout"]["status"])
        wait(a, lambda s: bool(s["wt"]["closed"]), 15, samples, "A")
        wait(a, lambda s: False, 8, samples, "A")

    # Takeover: B (same user, its own window) takes the seat; A's connection must close.
    samples = []
    out["takeover"] = {"streaming": open_stream(a, url, samples, "A"), "samples": samples}
    if out["takeover"]["streaming"]:
        wait(a, lambda s: False, 3, samples, "A")
        browser = Cdp(ws_path(get("/json/version")["webSocketDebuggerUrl"]))
        target = browser.call("Target.createTarget", url="about:blank", newWindow=True)["result"]["targetId"]
        b_page = next(p for p in get("/json/list") if p.get("id") == target)
        b = Cdp(ws_path(b_page["webSocketDebuggerUrl"]))
        prepare(b)
        out["takeover"]["at"] = int(time.time() * 1000)
        b.call("Page.navigate", url=url)
        log("B: opened")
        end = time.monotonic() + 120
        while time.monotonic() < end:
            sa, sb = state(a), state(b)
            if sa:
                samples.append({"page": "A", **sa})
            if sb:
                samples.append({"page": "B", **sb})
            if streaming(sb) and sa and sa["wt"]["closed"]:
                break
            time.sleep(0.5)
        # Watch both for a while more: A must stay silent, B must keep playing.
        end = time.monotonic() + 12
        while time.monotonic() < end:
            for cdp, name in ((a, "A"), (b, "B")):
                current = state(cdp)
                if current:
                    samples.append({"page": name, **current})
            time.sleep(0.5)
        out["takeover"]["events_b"] = b.events[-40:]
    out["events_a"] = a.events[-60:]
    print(json.dumps(out))


if __name__ == "__main__":
    main()
