"""Self-check for receiver.frames(): packets framed like the phone sends them, including a
mid-stream resolution change, must decode to every frame at the right size with no lag."""
import io
import os
import plistlib
import socket
import struct
import tempfile
import threading
import time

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


def fake_wifi_phone(server, code, stream, logins):
    """Like the apps in Wi-Fi mode: read 6 bytes, answer 1 / 0, then stream if the code was right."""
    for _ in range(logins):
        conn = server.accept()[0]
        with conn:
            ok = receiver.recv_exact(conn, 6) == code
            conn.sendall(b"\x01" if ok else b"\x00")
            if ok:
                conn.sendall(stream)


tmp = tempfile.mkdtemp()
receiver.CODES = os.path.join(tmp, "codes.json")
with socket.create_server(("127.0.0.1", 0)) as server:
    address = server.getsockname()
    threading.Thread(target=fake_wifi_phone, args=(server, b"123456", phone_stream(320, 240, 3), 3), daemon=True).start()
    receiver.save_codes({"phone": "999999"})  # a stale code: refused and forgotten
    s, why = receiver.wifi_connect("phone", address)
    assert s is None and "wrong code" in why and receiver.load_codes() == {}, why
    receiver.save_codes({"phone": "123456"})
    s, why = receiver.wifi_connect("phone", address)
    assert s, why
    with s:
        assert len(list(frames(s.makefile("rb")))) == 3
    s, why = receiver.wifi_connect("phone", address)  # remembered code still works
    assert s, why
    s.close()
print("ok: Wi-Fi code login")

from zeroconf import ServiceInfo, Zeroconf  # noqa: E402

name = "Phone Webcam (test)." + receiver.SERVICE
zc = Zeroconf(interfaces=["127.0.0.1"])
zc.register_service(ServiceInfo(receiver.SERVICE, name, port=receiver.PORT, addresses=[socket.inet_aton("127.0.0.1")]))
phones = receiver.WifiPhones()
for _ in range(50):
    if phones.phones():
        break
    time.sleep(0.1)
assert phones.phones() == [(name, ("127.0.0.1", receiver.PORT))], phones.phones()
zc.close()
phones.zeroconf.close()
print("ok: Wi-Fi discovery (mDNS)")
