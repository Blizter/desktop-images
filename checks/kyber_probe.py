#!/usr/bin/env python3
"""A headless Kyber client for the VM test: signs in with a token, opens the control plane,
starts a session over Kyber's WebSocket transport and reads what the server sends.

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

    def send_binary(self, payload):
        mask = os.urandom(4)
        header = bytes([0x82, 0x80 | len(payload)]) if len(payload) < 126 else bytes([0x82, 0x80 | 126]) + struct.pack(">H", len(payload))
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


def nal_types(data):
    """H.264 NAL unit types after Annex B start codes (00 00 01 or 00 00 00 01)."""
    types, index = collections.Counter(), 0
    while True:
        index = data.find(b"\x00\x00\x01", index)
        if index < 0 or index + 3 >= len(data):
            return types
        types[data[index + 3] & 0x1F] += 1
        index += 3


def read_stream(path, cookie, seconds, result):
    socket_ = WebSocket(path, cookie)
    result["status"] = socket_.status
    if " 101 " not in socket_.status:
        return
    started = time.monotonic()
    messages, size, types, first = 0, 0, collections.Counter(), None
    sample = b""
    socket_.sock.settimeout(5)
    while time.monotonic() - started < seconds:
        try:
            opcode, data = socket_.receive()
        except (EOFError, socket.timeout, OSError):
            break
        if first is None:
            first = time.monotonic() - started
            sample = data[:48]
        messages += 1
        size += len(data)
        types.update(nal_types(data))
    elapsed = time.monotonic() - started
    result.update(
        messages=messages,
        bytes=size,
        first_message_s=None if first is None else round(first, 2),
        seconds=round(elapsed, 1),
        kbit_per_s=round(size * 8 / 1000 / max(elapsed, 0.001)),
        nal_types=dict(types),
        first_bytes=sample.hex(),
    )


def main():
    token = open(sys.argv[1]).read().strip()
    seconds = float(sys.argv[2]) if len(sys.argv) > 2 else 8
    client = Http()
    out = {}

    status, body = client.request("POST", "/session/login?auth=oidc", headers={"Authorization": f"Bearer {token}"})
    out["login"] = status
    log("login", status, body[:120])
    if status != 200:
        print(json.dumps(out))
        return 1
    websocket_token = json.loads(body)["websocket"]

    status, body = client.request("GET", "/enumerate_displays")
    out["displays"] = (status, json.loads(body))
    display_id = out["displays"][1][0]["id"]

    control = WebSocket("/ws", client.cookie)
    out["control_status"] = control.status
    control.send_text(json.dumps({"token": websocket_token}))
    control.sock.settimeout(10)
    try:
        out["control_first"] = control.receive()[1].decode(errors="replace")[:120]
    except (EOFError, socket.timeout, OSError) as error:
        out["control_first"] = f"none: {error!r}"
    log("control", out["control_status"], out["control_first"])

    if "mux" in sys.argv[3:]:
        status, body = client.request("POST", "/kymux/start_mux", {"public_streamer_port": PORT})
        out["start_mux"] = (status, json.loads(body).get("certificate_hash") if status == 200 else body[:100])
        log("start_mux", status, body[:200])
        time.sleep(seconds)
        out["logout"] = client.request("POST", "/session/logout")[0]
        control.sock.close()
        print(json.dumps(out))
        return 0

    request = {
        "bitrate": 8_000_000,
        "kymux_config": "KyWebSocket",
        "video": [{"display_id": display_id, "codec": "H264", "yuv444": False}],
        "audio": True,
        # The client asks for the clipboard: the session must refuse it (clipboard_allow_* = false).
        "inputs": {"cursor_format": "Raw", "clipboard": True},
        "metrics": False,
    }
    status, body = client.request("POST", "/kymux/start_session", request)
    out["start_session"] = (status, body[:300])
    log("start_session", status, body[:300])
    if status == 200:
        out["clipboard_granted"] = json.loads(body).get("input", {}).get("clipboard")
    if status != 200:
        print(json.dumps(out))
        return 1

    # Control-plane messages keep arriving: drain them on the side so the server does not block.
    events = []

    def drain():
        control.sock.settimeout(1)
        while not done.is_set():
            try:
                events.append(control.receive()[1].decode(errors="replace")[:100])
            except socket.timeout:
                continue
            except (EOFError, OSError):
                return

    done = threading.Event()
    threading.Thread(target=drain, daemon=True).start()

    video, audio = {}, {}
    threads = [
        threading.Thread(target=read_stream, args=("/websocket/video", client.cookie, seconds, video)),
        threading.Thread(target=read_stream, args=("/websocket/audio", client.cookie, seconds, audio)),
    ]
    for thread in threads:
        thread.start()
    # While the client is attached, `state` is what the operator's agent would answer: first with no
    # input (idle grows), then after input sent over Kyber's input path (a mouse position, type 2:
    # display id u32, x i16, y i16), when it must have dropped.
    def agent_state():
        connection = http.client.HTTPConnection(HOST, 8444, timeout=5)
        connection.request("GET", "/state")
        return json.loads(connection.getresponse().read().decode())

    inputs = WebSocket("/websocket/inputs", client.cookie)
    out["inputs_status"] = inputs.status
    time.sleep(seconds / 2)
    before = agent_state()
    for step in range(4):
        inputs.send_binary(bytes([2]) + struct.pack(">Ihh", display_id, 300 + 40 * step, 300 + 25 * step))
        time.sleep(0.2)
    time.sleep(1)
    after = agent_state()
    out["agent_state_while_attached"] = json.dumps(before)
    out["idle_before_input"], out["idle_after_input"] = before.get("idle"), after.get("idle")
    for thread in threads:
        thread.join()
    done.set()
    out["video"], out["audio"] = video, audio
    out["control_events"] = events[:10]
    # Leave the way the portal's page does: log out, which gives the seat back.
    out["logout"] = client.request("POST", "/session/logout")[0]
    control.sock.close()
    time.sleep(3)
    connection = http.client.HTTPConnection(HOST, 8444, timeout=5)
    connection.request("GET", "/state")
    out["agent_state_after"] = connection.getresponse().read().decode()
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
