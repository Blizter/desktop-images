#!/usr/bin/env python3
"""WebSocket sessions in a loop; counts those that get no video or no audio message.

Usage: hang_cycles.py TOKEN_FILE COUNT [HOOK] [WAIT_S]
Imports the protocol classes of kyber_cycles.py (same directory).

One JSON line per cycle, then a summary line. A cycle with no first video message within WAIT_S
(default 10) runs HOOK hang-<n> while the session is still attached (HOOK "-" runs nothing), then
logs out. The hook is how a backtrace of the stuck process is taken (hang.nix, the gdb variant).
"""
import json
import socket
import subprocess
import sys
import threading
import time

import kyber_cycles as k


def cycle(token, wait, hook, tag):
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
    result = {}

    def watch(name, path):
        ws = k.WebSocket(path, client.cookie)
        ws.sock.settimeout(wait)
        try:
            ws.receive()
            result[name] = round(time.monotonic() - started, 2)
        except (EOFError, socket.timeout, OSError):
            result[name] = None

    threads = [threading.Thread(target=watch, args=("video", "/websocket/video")), threading.Thread(target=watch, args=("audio", "/websocket/audio"))]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    out["first_video_s"], out["first_audio_s"] = result["video"], result["audio"]
    if (result["video"] is None or result["audio"] is None) and hook != "-":
        subprocess.run([hook, tag], check=False)
        out["evidence"] = tag
    else:
        time.sleep(1)
    out["logout"] = client.request("POST", "/session/logout")[0]
    control.sock.close()
    return out


def main():
    token = open(sys.argv[1]).read().strip()
    count = int(sys.argv[2])
    hook = sys.argv[3] if len(sys.argv) > 3 else "-"
    wait = float(sys.argv[4]) if len(sys.argv) > 4 else 10
    no_video = no_audio = 0
    for index in range(count):
        result = cycle(token, wait, hook, f"hang-{no_video + no_audio}")
        result["cycle"] = index
        print(json.dumps(result), flush=True)
        no_video += result.get("first_video_s") is None
        no_audio += result.get("first_audio_s") is None
        time.sleep(3)
    print(json.dumps({"summary": True, "cycles": count, "no_video": no_video, "no_audio": no_audio}), flush=True)


if __name__ == "__main__":
    main()
