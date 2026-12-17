#!/usr/bin/env python3
"""Drive a headless Chromium (DevTools protocol) to open Kyber's web client against a desktop and
report what it shows.

Usage: browser_probe.py URL SECONDS SCREENSHOT.png

Chromium must already run with --remote-debugging-port=9222. Prints one JSON object on the last
line: the page's text at intervals and, from the page's canvases, how much of each is not black.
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

    def call(self, method, **params):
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
        while True:
            answer = json.loads(self._message())
            if answer.get("id") == self.counter:
                return answer
            method = answer.get("method", "")
            params = answer.get("params", {})
            if method == "Runtime.consoleAPICalled":
                text = " ".join(str(arg.get("value", arg.get("description", ""))) for arg in params.get("args", []))
                self.events.append(f"console.{params.get('type')}: {text}"[:400])
            elif method == "Runtime.exceptionThrown":
                details = params.get("exceptionDetails", {})
                self.events.append(f"exception: {details.get('text')} {details.get('exception', {}).get('description', '')}"[:400])
            elif method == "Log.entryAdded":
                entry = params.get("entry", {})
                self.events.append(f"log.{entry.get('level')}: {entry.get('text')} {entry.get('url', '')}"[:400])
            elif method == "Network.webSocketCreated" or method == "Network.webTransportCreated":
                self.events.append(f"{method}: {params.get('url')}")
            elif method == "Network.webTransportClosed":
                self.events.append(f"{method}: {params}")
            elif method == "Network.loadingFailed":
                self.events.append(f"loadingFailed: {params.get('errorText')} {params.get('blockedReason', '')}"[:300])


SCRIPT = """
(() => {
  const canvases = [...document.querySelectorAll('canvas')].map(c => {
    let lit = null;
    try {
      const ctx = c.getContext('2d');
      if (ctx && c.width > 0 && c.height > 0) {
        const data = ctx.getImageData(0, 0, c.width, c.height).data;
        let n = 0;
        for (let i = 0; i < data.length; i += 4 * 97) if (data[i] + data[i + 1] + data[i + 2] > 30) n++;
        lit = n / (data.length / (4 * 97));
      }
    } catch (e) { lit = 'unreadable: ' + e.message; }
    return {w: c.width, h: c.height, lit};
  });
  return JSON.stringify({text: document.body.innerText.slice(0, 400), canvases,
    webtransport: typeof WebTransport, videodecoder: typeof VideoDecoder});
})()
"""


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
    while time.monotonic() - started < seconds:
        time.sleep(5)
        answer = cdp.call("Runtime.evaluate", expression=SCRIPT, returnByValue=True)
        value = answer.get("result", {}).get("result", {}).get("value")
        out["samples"].append({"at": round(time.monotonic() - started), "page": json.loads(value) if value else answer})
        print(json.dumps(out["samples"][-1]), file=sys.stderr, flush=True)
        # Events arrive while a call is waiting for its answer: collect them with a cheap call.
        cdp.call("Runtime.evaluate", expression="1")
    image = cdp.call("Page.captureScreenshot", format="png")
    with open(shot, "wb") as handle:
        handle.write(base64.b64decode(image["result"]["data"]))
    out["events"] = cdp.events[:80]
    for event in out["events"]:
        print("EVENT", event, file=sys.stderr, flush=True)
    print(json.dumps(out))


if __name__ == "__main__":
    main()
