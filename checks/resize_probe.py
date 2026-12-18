#!/usr/bin/env python3
"""Drive a headless Chromium (DevTools protocol) on Kyber's web client while the test resizes the
desktop's X screen, and take commands from the test.

Usage: resize_probe.py URL

Every 0.25 s it prints one JSON sample to stderr: the canvas sizes, the canvas's place in the page,
and the size changes a MutationObserver saw (with the page's clock). Commands come as JSON lines
appended to /tmp/probe.cmd; each answer is a JSON line appended to /tmp/probe.ack:

  {"id": 1, "op": "move", "x": 960, "y": 540, "w": 1920, "h": 1080, "click": false}
      moves the browser's mouse to that desktop pixel (mapped through the canvas's place in the page)
  {"id": 2, "op": "shot", "path": "/tmp/shot.png"}   a screenshot of the page
  {"id": 3, "op": "open"}                            opens the web client again: a new Kyber session
  {"id": 4, "op": "stop"}                            prints the events as JSON on stdout and exits

Chromium must already run with --remote-debugging-port=9222. Standard library only; the DevTools
client is browser_probe.py's, which must sit beside this file.
"""

import base64
import http.client
import json
import os
import socket
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from browser_probe import Cdp  # noqa: E402

# Read-only: touching a canvas's context would stop the client from taking it over (offscreen).
# The client sets the canvas's CSS size on "canvas_resized": that is the moment a user sees the change.
OBSERVER = """
window.__probeResizes = [];
// Decoder counters (read-only wrapper): configures, chunks given, frames out and their size, errors.
window.__probeDecoder = {configure: 0, decode: 0, key: 0, output: 0, error: 0, last: null, codec: null, thrown: null};
if (window.VideoDecoder) {
  const Real = window.VideoDecoder;
  window.VideoDecoder = class extends Real {
    constructor(init) {
      const d = window.__probeDecoder;
      super({
        output: f => { d.output++; d.last = f.codedWidth + 'x' + f.codedHeight + '@' + Date.now(); init.output(f); },
        error: e => { d.error++; d.thrown = String(e); init.error(e); },
      });
    }
    configure(c) { window.__probeDecoder.configure++; window.__probeDecoder.codec = c.codec; return super.configure(c); }
    decode(chunk) {
      const d = window.__probeDecoder;
      d.decode++; if (chunk.type === 'key') d.key++;
      try { return super.decode(chunk); } catch (e) { d.thrown = String(e); throw e; }
    }
  };
}
new MutationObserver(() => {
  const c = document.getElementById('canvas');
  if (!c) return;
  const last = window.__probeResizes[window.__probeResizes.length - 1];
  const now = {w: c.width, h: c.height, css: c.style.width + 'x' + c.style.height};
  if (!last || last.w !== now.w || last.h !== now.h || last.css !== now.css) {
    window.__probeResizes.push(Object.assign({t: Date.now()}, now));
  }
}).observe(document, {subtree: true, childList: true, attributes: true, attributeFilter: ['style', 'width', 'height']});
"""

SCRIPT = """
(() => {
  const c = document.getElementById('canvas');
  const r = c ? c.getBoundingClientRect() : null;
  return JSON.stringify({
    canvases: [...document.querySelectorAll('canvas')].map(c => ({w: c.width, h: c.height})),
    rect: r ? [r.left, r.top, r.width, r.height] : null,
    resizes: (window.__probeResizes || []).slice(-3),
    decoder: window.__probeDecoder || null,
    text: document.body.innerText.slice(0, 120),
  });
})()
"""


def evaluate(cdp, expression):
    try:
        answer = cdp.call("Runtime.evaluate", expression=expression, returnByValue=True)
    except socket.timeout:  # a page busy decoding can take long to answer; its late answer is skipped
        return None
    value = answer.get("result", {}).get("result", {}).get("value")
    return json.loads(value) if value else None


def run(cdp, command):
    op = command["op"]
    if op == "move":
        page = evaluate(cdp, SCRIPT)
        if not page or not page["rect"]:
            return {"error": f"no canvas: {page}"}
        left, top, width, height = page["rect"]
        x = left + (command["x"] + 0.5) * width / command["w"]
        y = top + (command["y"] + 0.5) * height / command["h"]
        cdp.call("Input.dispatchMouseEvent", type="mouseMoved", x=x, y=y)
        if command.get("click"):
            cdp.call("Input.dispatchMouseEvent", type="mousePressed", x=x, y=y, button="left", clickCount=1)
            time.sleep(0.1)
            cdp.call("Input.dispatchMouseEvent", type="mouseReleased", x=x, y=y, button="left", clickCount=1)
        return {"css": [round(x, 1), round(y, 1)], "rect": page["rect"]}
    if op == "shot":
        cdp.sock.settimeout(30)
        try:
            image = cdp.call("Page.captureScreenshot", format="png")
            with open(command["path"], "wb") as handle:
                handle.write(base64.b64decode(image["result"]["data"]))
            return {"shot": "ok"}
        except (OSError, EOFError, KeyError) as error:  # a page busy decoding video can be slow to paint
            return {"shot": f"failed: {error!r}"}
        finally:
            cdp.sock.settimeout(10)
    if op == "open":
        cdp.call("Page.navigate", url="about:blank")
        time.sleep(1)
        return {"navigate": cdp.call("Page.navigate", url=command["url"]).get("result")}
    return {}


def main():
    url = sys.argv[1]
    connection = http.client.HTTPConnection("127.0.0.1", 9222, timeout=30)
    connection.request("GET", "/json/list")
    pages = [page for page in json.loads(connection.getresponse().read()) if page.get("type") == "page"]
    cdp = Cdp(pages[0]["webSocketDebuggerUrl"].split("9222", 1)[1])
    for method in ["Page.enable", "Runtime.enable", "Log.enable", "Network.enable"]:
        cdp.call(method)
    cdp.call("Page.addScriptToEvaluateOnNewDocument", source=OBSERVER)
    cdp.call("Page.navigate", url=url)
    cdp.sock.settimeout(10)
    done, printed = 0, 0
    while True:
        time.sleep(0.25)
        page = evaluate(cdp, SCRIPT)
        print(json.dumps({"at": round(time.time(), 3), "page": page}), file=sys.stderr, flush=True)
        for event in cdp.events[printed:]:
            print("EVENT", event, file=sys.stderr, flush=True)
        printed = len(cdp.events)
        try:
            with open("/tmp/probe.cmd") as handle:
                commands = [json.loads(line) for line in handle if line.strip()]
        except FileNotFoundError:
            commands = []
        for command in commands[done:]:
            done += 1
            if command["op"] == "stop":
                print(json.dumps({"events": cdp.events}))
                return
            try:
                answer = {"id": command["id"], "at": round(time.time(), 3), **run(cdp, command)}
            except Exception as error:  # the test must get an answer, whatever happened
                answer = {"id": command["id"], "at": round(time.time(), 3), "error": repr(error)}
            with open("/tmp/probe.ack", "a") as handle:
                handle.write(json.dumps(answer) + "\n")


if __name__ == "__main__":
    main()
