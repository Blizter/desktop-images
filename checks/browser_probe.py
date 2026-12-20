#!/usr/bin/env python3
"""Drive a headless Chromium (DevTools protocol) to open Kyber's web client against a desktop and
report what it shows.

Usage: browser_probe.py URL MAX_SECONDS SCREENSHOT.png

Runs until MAX_SECONDS or until the file /tmp/probe.stop exists, then takes the screenshot.
Meanwhile, a JSON list of steps written to /tmp/probe.cmd (write it elsewhere and rename it in) is
run in order and answered in /tmp/probe.cmd.out (one result per step), then the command is removed:
  {"eval": JS}           Runtime.evaluate (awaits a promise, returns the value)
  {"click": SELECTOR}    a mouse click in the middle of that element (Input.dispatchMouseEvent)
  {"compose": TEXT}      Input.imeSetComposition: TEXT as the IME's composition, caret at its end
  {"insert": TEXT}       Input.insertText: TEXT committed, replacing any composition
  {"key": CODE, "text": T, "name": KEY}  Input.dispatchKeyEvent keyDown (with T) and keyUp, as a hardware key
  {"keydown": CODE, "text": T, "repeat": BOOL}, {"keyup": CODE}  the two halves (repeat: autoRepeat)
  {"sleep": SECONDS}
  {"events": N}          the last N console and network events collected so far

Chromium must already run with --remote-debugging-port=9222. Prints one JSON object on the last
line: the page's text and canvas sizes at intervals, and the console and network events.
Standard library only.
"""

import base64
import http.client
import json
import os
import socket
import struct
import sys
import time


class Cdp:
    """DevTools over a plain WebSocket: one request, one answer, events skipped."""

    def __init__(self, ws_path):
        self.sock = socket.create_connection(("127.0.0.1", 9222), timeout=60)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall(
            (
                f"GET {ws_path} HTTP/1.1\r\nHost: 127.0.0.1:9222\r\nUpgrade: websocket\r\n"
                f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
            ).encode()
        )
        head = b""
        while b"\r\n\r\n" not in head:
            head += self.sock.recv(1)
        self.buffer = b""
        self.counter = 0
        self.events = []

    def _read(self, count):
        while len(self.buffer) < count:
            chunk = self.sock.recv(1 << 20)
            if not chunk:
                raise EOFError
            self.buffer += chunk
        data, self.buffer = self.buffer[:count], self.buffer[count:]
        return data

    def _message(self):
        message = b""
        while True:
            first, second = self._read(2)
            length = second & 0x7F
            if length == 126:
                length = struct.unpack(">H", self._read(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", self._read(8))[0]
            message += self._read(length)
            if first & 0x80:
                return message

    def send(self, method, **params):
        self.counter += 1
        payload = json.dumps({"id": self.counter, "method": method, "params": params}).encode()
        mask = os.urandom(4)
        header = bytes([0x81])
        if len(payload) < 126:
            header += bytes([0x80 | len(payload)])
        elif len(payload) < 65536:
            header += bytes([0x80 | 126]) + struct.pack(">H", len(payload))
        else:
            header += bytes([0x80 | 127]) + struct.pack(">Q", len(payload))
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        self.sock.sendall(header + mask + masked)
        return self.counter

    def call(self, method, **params):
        waiting = self.send(method, **params)
        while True:
            answer = json.loads(self._message())
            if answer.get("id") == waiting:
                return answer
            method = answer.get("method", "")
            params = answer.get("params", {})
            if method == "Runtime.consoleAPICalled":
                text = " ".join(str(arg.get("value", arg.get("description", ""))) for arg in params.get("args", []))
                if "[Audio] Buffering" not in text:
                    self.events.append(f"{time.time():.3f} console.{params.get('type')}: {text}"[:400])
            elif method == "Runtime.exceptionThrown":
                details = params.get("exceptionDetails", {})
                self.events.append(f"{time.time():.3f} exception: {details.get('text')} {details.get('exception', {}).get('description', '')}"[:400])
            elif method == "Log.entryAdded":
                entry = params.get("entry", {})
                self.events.append(f"{time.time():.3f} log.{entry.get('level')}: {entry.get('text')} {entry.get('url', '')}"[:400])
            elif method == "Page.javascriptDialogOpening":
                # A dialog blocks the page's script (and every Runtime.evaluate): note it and close it.
                self.events.append(f"{time.time():.3f} dialog {params.get('type')}: {params.get('message')}"[:400])
                self.send("Page.handleJavaScriptDialog", accept=True)
            elif method == "Network.webSocketCreated" or method == "Network.webTransportCreated":
                self.events.append(f"{time.time():.3f} {method}: {params.get('url')}")
            elif method == "Network.webTransportClosed":
                self.events.append(f"{method}: {params}")
            elif method == "Network.loadingFailed":
                self.events.append(f"loadingFailed: {params.get('errorText')} {params.get('blockedReason', '')}"[:300])


SCRIPT = """
(() => {
  // Read-only: touching a canvas's context would stop the client from taking it over (offscreen).
  const canvases = [...document.querySelectorAll('canvas')].map(c => ({w: c.width, h: c.height}));
  return JSON.stringify({text: document.body.innerText.slice(0, 400), canvases,
    webtransport: typeof WebTransport, videodecoder: typeof VideoDecoder});
})()
"""


COMMAND = os.environ.get("PROBE_DIR", "/tmp") + "/probe.cmd"


def run_step(cdp, step):
    if "eval" in step:
        answer = cdp.call("Runtime.evaluate", expression=step["eval"], returnByValue=True, awaitPromise=True)
        result = answer.get("result", {})
        if "exceptionDetails" in result:
            return {"error": result["exceptionDetails"].get("exception", {}).get("description", "exception")}
        return {"value": result.get("result", {}).get("value")}
    if "click" in step:
        where = cdp.call("Runtime.evaluate", returnByValue=True, expression=(
            f"(() => {{ const r = document.querySelector({json.dumps(step['click'])}).getBoundingClientRect();"
            " return [r.left + r.width / 2, r.top + r.height / 2]; })()"))
        x, y = where["result"]["result"]["value"]
        for kind in ("mousePressed", "mouseReleased"):
            cdp.call("Input.dispatchMouseEvent", type=kind, x=x, y=y, button="left", clickCount=1)
        return {"at": [x, y]}
    if "compose" in step:
        size = len(step["compose"])
        return cdp.call("Input.imeSetComposition", text=step["compose"], selectionStart=size, selectionEnd=size)
    if "insert" in step:
        return cdp.call("Input.insertText", text=step["insert"])
    if "key" in step:
        text = step.get("text", "")
        key = step.get("name") or text or step["key"]
        down = cdp.call("Input.dispatchKeyEvent", type="keyDown", code=step["key"], key=key, text=text,
                        windowsVirtualKeyCode=step.get("keyCode", 0))
        cdp.call("Input.dispatchKeyEvent", type="keyUp", code=step["key"], key=key, windowsVirtualKeyCode=step.get("keyCode", 0))
        return down
    if "keydown" in step:
        text = step.get("text", "")
        return cdp.call("Input.dispatchKeyEvent", type="keyDown", code=step["keydown"], key=text or step["keydown"],
                        text=text, autoRepeat=bool(step.get("repeat")))
    if "keyup" in step:
        return cdp.call("Input.dispatchKeyEvent", type="keyUp", code=step["keyup"], key=step.get("text") or step["keyup"])
    if "events" in step:
        cdp.call("Runtime.evaluate", expression="1")
        return {"events": cdp.events[-step["events"]:]}
    if "sleep" in step:
        time.sleep(step["sleep"])
        return {}
    return {"error": f"unknown step {step}"}


def run_command(cdp):
    try:
        steps = json.load(open(COMMAND))
    except (OSError, ValueError):
        return
    results = []
    for step in steps:
        try:
            results.append(run_step(cdp, step))
        except Exception as error:  # reported to the test, which decides
            results.append({"error": repr(error)})
    with open(COMMAND + ".out.tmp", "w") as handle:
        json.dump(results, handle)
    os.rename(COMMAND + ".out.tmp", COMMAND + ".out")
    os.remove(COMMAND)


def main():
    url, seconds, shot = sys.argv[1], float(sys.argv[2]), sys.argv[3]
    connection = http.client.HTTPConnection("127.0.0.1", 9222, timeout=30)
    connection.request("GET", "/json/list")
    pages = [page for page in json.loads(connection.getresponse().read()) if page.get("type") == "page"]
    cdp = Cdp(pages[0]["webSocketDebuggerUrl"].split("9222", 1)[1])
    out = {"samples": []}
    cdp.call("Page.enable")
    cdp.call("Runtime.enable")
    cdp.call("Log.enable")
    cdp.call("Network.enable")
    out["navigate"] = cdp.call("Page.navigate", url=url).get("result")
    started = time.monotonic()
    printed = 0
    while time.monotonic() - started < seconds and not os.path.exists("/tmp/probe.stop"):
        for _ in range(8):
            if os.path.exists(COMMAND):
                run_command(cdp)
            time.sleep(0.25)
        try:
            answer = cdp.call("Runtime.evaluate", expression=SCRIPT, returnByValue=True)
            value = answer.get("result", {}).get("result", {}).get("value")
            out["samples"].append({"at": round(time.monotonic() - started), "page": json.loads(value) if value else answer})
            print(json.dumps(out["samples"][-1]), file=sys.stderr, flush=True)
            # Events arrive while a call is waiting for its answer: collect them with a cheap call.
            cdp.call("Runtime.evaluate", expression="1")
        except socket.timeout:  # a page busy decoding video can answer late: the answer is skipped
            print("EVENT sample timed out", file=sys.stderr, flush=True)
        for event in cdp.events[printed:]:
            print("EVENT", event, file=sys.stderr, flush=True)
        printed = len(cdp.events)
    out["events"] = cdp.events[:400]
    if shot == "-":
        print(json.dumps(out))
        return
    try:
        cdp.sock.settimeout(90)
        image = cdp.call("Page.captureScreenshot", format="png")
        with open(shot, "wb") as handle:
            handle.write(base64.b64decode(image["result"]["data"]))
        out["screenshot"] = "ok"
    except (OSError, EOFError, KeyError) as error:  # a page busy decoding video can be slow to paint
        out["screenshot"] = f"failed: {error!r}"
    print(json.dumps(out))


if __name__ == "__main__":
    main()
