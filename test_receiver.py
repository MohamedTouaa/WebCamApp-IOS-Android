"""Self-check for receiver.frames(): packets framed like the phone sends them, including a
mid-stream resolution change, must decode to every frame at the right size with no lag."""
import io
import plistlib
import socket
import struct
import threading

import av
import numpy as np

import receiver
from receiver import frames


def phone_stream(w, h, n):
    enc = av.CodecContext.create("libx264", "w")
    enc.width, enc.height, enc.pix_fmt, enc.framerate = w, h, "yuv420p", 30
    enc.options = {"tune": "zerolatency"}  # no B-frames, like Android's encoder
    out = b""
    for i in range(n):
        f = av.VideoFrame.from_ndarray(np.full((h, w, 3), i * 20, np.uint8), format="rgb24").reformat(format="yuv420p")
        f.pts = i
        for p in enc.encode(f):
            out += len(bytes(p)).to_bytes(4, "big") + bytes(p)
    return out


data = phone_stream(320, 240, 5) + phone_stream(640, 360, 5)
got = [(f.width, f.height, f.to_ndarray(format="yuv420p").shape) for f in frames(io.BytesIO(data))]
assert got == [(320, 240, (360, 320))] * 5 + [(640, 360, (540, 640))] * 5, got
print("ok: decoder")


def fake_usbmuxd(server, stream):
    """Answers ListDevices, then a Connect, then acts as the iPhone app's socket."""
    def reply(conn, msg):
        body = plistlib.dumps(msg)
        conn.sendall(struct.pack("<4I", 16 + len(body), 1, 8, 1) + body)

    def request(conn):
        length, version, kind, _ = struct.unpack("<4I", receiver.recv_exact(conn, 16))
        assert (version, kind) == (1, 8)
        return plistlib.loads(receiver.recv_exact(conn, length - 16))

    with server.accept()[0] as conn:
        assert request(conn)["MessageType"] == "ListDevices"
        reply(conn, {"DeviceList": [{"DeviceID": 7, "Properties": {"ConnectionType": "USB"}}]})
    with server.accept()[0] as conn:
        msg = request(conn)
        assert (msg["MessageType"], msg["DeviceID"], msg["PortNumber"]) == ("Connect", 7, socket.htons(27183)), msg
        reply(conn, {"MessageType": "Result", "Number": 0})
        conn.sendall(stream)  # right behind the reply, as a real phone may


with socket.create_server(("127.0.0.1", 0)) as server:
    receiver.USBMUX = server.getsockname()
    threading.Thread(target=fake_usbmuxd, args=(server, phone_stream(320, 240, 3)), daemon=True).start()
    s, why = receiver.iphone_connect()
    assert s, why
    with s:
        assert len(list(frames(s.makefile("rb")))) == 3
print("ok: iPhone usbmux tunnel")
