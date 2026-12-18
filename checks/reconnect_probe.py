#!/usr/bin/env python3
"""Drive a headless Chromium (DevTools protocol) on Kyber's web client and open it again on command.

Usage: reconnect_probe.py URL

Every 0.25 s it prints one JSON sample to stderr (the canvas sizes and the page's first text), then
the console events seen since, as `EVENT <unix time> ...` lines. Commands come as JSON lines appended
to /tmp/probe.cmd; each answer is a JSON line appended to /tmp/probe.ack:

  {"id": 1, "op": "open", "url": "...", "blank": 1}   about:blank for `blank` seconds (the old page
                                                       closes), then the URL: a new Kyber session
  {"id": 2, "op": "stop"}                             prints the events as JSON on stdout and exits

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

# Read-only: touching a canvas's context would stop the client from taking it over (offscreen).
SCRIPT = """
(() => JSON.stringify({
  canvases: [...document.querySelectorAll('canvas')].map(c => ({w: c.width, h: c.height})),
  text: document.body ? document.body.innerText.slice(0, 120) : '',
}))()
"""


def evaluate(cdp, expression):
    try:
        answer = cdp.call("Runtime.evaluate", expression=expression, returnByValue=True)
    except socket.timeout:  # a page busy decoding can take long to answer; its late answer is skipped
        return None
    value = answer.get("result", {}).get("result", {}).get("value")
    return json.loads(value) if value else None


def main():
    url = sys.argv[1]
    connection = http.client.HTTPConnection("127.0.0.1", 9222, timeout=30)
    connection.request("GET", "/json/list")
    pages = [page for page in json.loads(connection.getresponse().read()) if page.get("type") == "page"]
    cdp = Cdp(pages[0]["webSocketDebuggerUrl"].split("9222", 1)[1])
    for method in ["Page.enable", "Runtime.enable", "Log.enable", "Network.enable"]:
        cdp.call(method)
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
            answer = {"id": command["id"]}
            try:
                if command["op"] == "open":
                    cdp.call("Page.navigate", url="about:blank")
                    time.sleep(command.get("blank", 1))
                    answer["at"] = round(time.time(), 3)
                    answer["navigate"] = cdp.call("Page.navigate", url=command["url"]).get("result")
            except Exception as error:  # the test must get an answer, whatever happened
                answer["error"] = repr(error)
            answer.setdefault("at", round(time.time(), 3))
            with open("/tmp/probe.ack", "a") as handle:
                handle.write(json.dumps(answer) + "\n")


if __name__ == "__main__":
    main()
