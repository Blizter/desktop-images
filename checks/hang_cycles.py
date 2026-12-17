#!/usr/bin/env python3
"""Spike: WebSocket sessions in a loop until (or while) one gets no video; evidence from the hung one.

Usage: hang_cycles.py TOKEN_FILE COUNT HOOK [WAIT_S] [PRE_DELAY_S] [MAX_HANGS] [HEALTHY_EVIDENCE]
Imports the protocol classes of kyber_cycles.py (same directory).

One JSON line per cycle. A cycle without a first video message within WAIT_S runs HOOK hang-<n> while
the session is still attached, then logs out. The first HEALTHY_EVIDENCE cycles that did get video run
HOOK ok-<n> 5 s after the first message (for comparison).
"""
import json
import os
import socket
import subprocess
import sys
import threading
import time

import kyber_cycles as k


def cycle(token, wait, pre_delay, hook, tag_hang, tag_ok, want_ok_evidence):
    client = k.Http()
    out = {}
    status, body = client.request("POST", "/session/login?auth=oidc", headers={"Authorization": f"Bearer {token}"})
    out["login"] = status
    if status != 200:
        return out
    websocket_token = json.loads(body)["websocket"]
    display_id = json.loads(client.request("GET", "/enumerate_displays")[1])[0]["id"]
    control = k.WebSocket("/ws", client.cookie)
    control.send_text(json.dumps({"token": websocket_token}))
    control.sock.settimeout(10)
    control.receive()
    if pre_delay:
        time.sleep(pre_delay)
    request = {
        "bitrate": 8_000_000,
        "kymux_config": "KyWebSocket",
        "video": [{"display_id": display_id, "codec": "H264", "yuv444": False}],
        "audio": True,
        "inputs": {"cursor_format": "Raw"},
        "metrics": False,
    }
    out["start_session"] = client.request("POST", "/kymux/start_session", request)[0]
    started = time.monotonic()
    out["wall_start"] = time.time()
    result = {}

    def watch(name, path):
        ws = k.WebSocket(path, client.cookie)
        ws.sock.settimeout(wait)
        try:
            ws.receive()
            result[name] = round(time.monotonic() - started, 2)
        except (EOFError, socket.timeout, OSError):
            result[name] = None
        if name == "video" and result[name] is not None and want_ok_evidence:
            time.sleep(5)
            hook != '-' and subprocess.run([hook, tag_ok], check=False)

    threads = [threading.Thread(target=watch, args=("video", "/websocket/video")), threading.Thread(target=watch, args=("audio", "/websocket/audio"))]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    out["first_video_s"], out["first_audio_s"] = result["video"], result["audio"]
    if result["video"] is None and os.environ.get("HANG_SECOND_START"):
        # What a client that stays logged in sees after the watchdog killed the video process:
        # the control plane's messages, then a second start_session on the same login.
        events = []
        control.sock.settimeout(2)
        for _ in range(6):
            try:
                events.append(control.receive()[1].decode(errors="replace")[:120])
            except (EOFError, socket.timeout, OSError):
                break
        out["control_events_after"] = events
        status, body = client.request("POST", "/kymux/start_session", request)
        out["second_start_session"] = [status, body[:120]]
        if status == 200:
            second = {}
            began = time.monotonic()

            def watch2():
                ws = k.WebSocket("/websocket/video", client.cookie)
                ws.sock.settimeout(wait)
                try:
                    ws.receive()
                    second["video"] = round(time.monotonic() - began, 2)
                except (EOFError, socket.timeout, OSError):
                    second["video"] = None

            thread = threading.Thread(target=watch2)
            thread.start()
            thread.join()
            out["second_video_s"] = second["video"]
    if result["video"] is None:
        hook != '-' and subprocess.run([hook, tag_hang], check=False)
        out["hang_evidence"] = tag_hang
    else:
        time.sleep(1)
    out["logout"] = client.request("POST", "/session/logout")[0]
    control.sock.close()
    return out


def retry_cycle(token, retry_after, max_attempts):
    """What a client-side retry costs: give up on a session without video after RETRY_AFTER seconds,
    log out and start a new one. Returns attempts and the seconds from the first start to the first video."""
    began = time.monotonic()
    for attempt in range(1, max_attempts + 1):
        out = cycle(token, retry_after, 0, "-", "x", "x", False)
        if out.get("first_video_s") is not None:
            return {"attempts": attempt, "seconds_to_video": round(time.monotonic() - began - 1, 2), "first_video_s": out["first_video_s"]}
        time.sleep(1)
    return {"attempts": max_attempts, "seconds_to_video": None}


def main():
    token = open(sys.argv[1]).read().strip()
    if os.environ.get("HANG_RETRY_AFTER"):
        count = int(sys.argv[2])
        for index in range(count):
            result = retry_cycle(token, float(os.environ["HANG_RETRY_AFTER"]), 8)
            result["cycle"] = index
            print(json.dumps(result), flush=True)
            time.sleep(3)
        print(json.dumps({"summary": True, "cycles": count, "hangs": sum(1 for _ in [])}), flush=True)
        return

    count = int(sys.argv[2])
    hook = sys.argv[3]
    wait = float(sys.argv[4]) if len(sys.argv) > 4 else 10
    pre_delay = float(sys.argv[5]) if len(sys.argv) > 5 else 0
    max_hangs = int(sys.argv[6]) if len(sys.argv) > 6 else 1000
    healthy = int(sys.argv[7]) if len(sys.argv) > 7 else 2
    hangs = oks = 0
    for index in range(count):
        result = cycle(token, wait, pre_delay, hook, f"hang-{hangs}", f"ok-{oks}", oks < healthy)
        result["cycle"] = index
        print(json.dumps(result), flush=True)
        if result.get("first_video_s") is None:
            hangs += 1
            if hangs >= max_hangs:
                break
        else:
            oks += 1
        time.sleep(3)
    print(json.dumps({"summary": True, "cycles": index + 1, "hangs": hangs}), flush=True)


if __name__ == "__main__":
    main()
