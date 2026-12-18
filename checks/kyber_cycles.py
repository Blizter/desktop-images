#!/usr/bin/env python3
"""Repeated Kyber sessions over WebSocket, timing the first video and audio message of each.

Usage: kyber_cycles.py TOKEN_FILE COUNT [BITRATE]

One JSON line per cycle. (Same protocol code as kyber_probe.py.)

Usage: kyber_probe.py TOKEN_FILE [SECONDS] [mux]

With `mux` it only starts Kyber's QUIC data plane (the UDP listener), holds the session for SECONDS
and logs out. Without it, the session streams over WebSocket for SECONDS (the two data planes
exclude each other in one session).

Prints one JSON object on the last line: what each step answered, and for the video and audio
streams the number of messages and bytes, the H.264 NAL unit types found (Annex B start codes),
the time to the first message and the rate over the window. Everything else goes to stderr.
Standard library only: TLS is not verified (the test compares the certificate itself).
"""

import base64
import collections
import http.client
import json
import os
import socket
import ssl
import struct
import sys
import threading
import time

HOST, PORT = "127.0.0.1", 8443
CONTEXT = ssl.create_default_context()
CONTEXT.check_hostname = False
CONTEXT.verify_mode = ssl.CERT_NONE


def log(*parts):
    print(*parts, file=sys.stderr, flush=True)


class Http:
    """One cookie, kept by hand (the name starts with __HOST-, which cookie jars do not like)."""

    def __init__(self):
        self.cookie = None

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPSConnection(HOST, PORT, context=CONTEXT, timeout=20)
        headers = dict(headers or {})
        if self.cookie:
            headers["Cookie"] = self.cookie
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        connection.request(method, path, body=data, headers=headers)
        answer = connection.getresponse()
        payload = answer.read()
        for name, value in answer.getheaders():
            if name.lower() == "set-cookie":
                self.cookie = value.split(";", 1)[0]
        connection.close()
        return answer.status, payload.decode(errors="replace")


class WebSocket:
    """A minimal RFC 6455 client: text and binary messages, no fragmentation of what it sends."""

    def __init__(self, path, cookie=None):
        raw = socket.create_connection((HOST, PORT), timeout=20)
        self.sock = CONTEXT.wrap_socket(raw, server_hostname=HOST)
        key = base64.b64encode(os.urandom(16)).decode()
        lines = [
            f"GET {path} HTTP/1.1",
            f"Host: {HOST}:{PORT}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {key}",
            "Sec-WebSocket-Version: 13",
        ]
        if cookie:
            lines.append(f"Cookie: {cookie}")
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(1)
            if not chunk:
                break
            head += chunk
        self.status = head.split(b"\r\n", 1)[0].decode(errors="replace")
        self.buffer = b""

    def _read(self, count):
        while len(self.buffer) < count:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError
            self.buffer += chunk
        data, self.buffer = self.buffer[:count], self.buffer[count:]
        return data

    def send_text(self, text):
        payload = text.encode()
        mask = os.urandom(4)
        header = bytes([0x81])
        if len(payload) < 126:
            header += bytes([0x80 | len(payload)])
        else:
            header += bytes([0x80 | 126]) + struct.pack(">H", len(payload))
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        self.sock.sendall(header + mask + masked)

    def receive(self):
        """The next data message as (opcode, bytes); pings are answered, a close ends it."""
        message, opcode = b"", None
        while True:
            first, second = self._read(2)
            code, final = first & 0x0F, first & 0x80
            length = second & 0x7F
            if length == 126:
                length = struct.unpack(">H", self._read(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", self._read(8))[0]
            payload = self._read(length)
            if code == 0x8:
                raise EOFError
            if code == 0x9:
                self.sock.sendall(bytes([0x8A, 0x80]) + os.urandom(4))
                continue
            if code == 0xA:
                continue
            if code != 0x0:
                opcode = code
            message += payload
            if final:
                return opcode, message




def cycle(token, bitrate, wait):
    client = Http()
    out = {}
    began = time.monotonic()
    status, body = client.request("POST", "/session/login?auth=oidc", headers={"Authorization": f"Bearer {token}"})
    out["login"] = status
    if status != 200:
        return out
    websocket_token = json.loads(body)["websocket"]
    display_id = json.loads(client.request("GET", "/enumerate_displays")[1])[0]["id"]
    control = WebSocket("/ws", client.cookie)
    control.send_text(json.dumps({"token": websocket_token}))
    control.sock.settimeout(10)
    control.receive()
    request = {
        "bitrate": bitrate,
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
        ws = WebSocket(path, client.cookie)
        ws.sock.settimeout(wait)
        try:
            opcode, data = ws.receive()
            result[name] = round(time.monotonic() - started, 2)
        except (EOFError, socket.timeout, OSError):
            result[name] = None

    threads = [threading.Thread(target=watch, args=("video", "/websocket/video")), threading.Thread(target=watch, args=("audio", "/websocket/audio"))]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    out["first_video_s"], out["first_audio_s"] = result["video"], result["audio"]
    time.sleep(2)
    out["logout"] = client.request("POST", "/session/logout")[0]
    control.sock.close()
    return out


def main():
    token = open(sys.argv[1]).read().strip()
    count = int(sys.argv[2])
    bitrate = int(sys.argv[3]) if len(sys.argv) > 3 else 20_000_000
    for index in range(count):
        result = cycle(token, bitrate, 30)
        result["cycle"] = index
        print(json.dumps(result), flush=True)
        time.sleep(3)


if __name__ == "__main__":
    main()
