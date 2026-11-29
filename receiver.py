"""PC side of Phone Webcam: pulls the phone's H.264 stream over USB and feeds it to the OBS Virtual
Camera, which Discord / Zoom / Teams / etc. can select as a webcam.
Android goes through adb; iPhone goes through Apple's usbmuxd (installed with Apple Devices / iTunes)."""
import os
import plistlib
import shutil
import socket
import struct
import subprocess
import sys
import time

import av

PORT = 27183  # must match MainActivity.kt and Server.swift
# Apple's USB multiplexer: a TCP port on Windows, a unix socket on macOS / Linux.
USBMUX = ("127.0.0.1", 27015) if sys.platform == "win32" else "/var/run/usbmuxd"
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)  # under pythonw, adb would flash a console every second


def find_adb():
    sdks = [os.environ.get("ANDROID_SDK_ROOT"), os.environ.get("ANDROID_HOME"),
            os.path.expandvars(r"%LOCALAPPDATA%\Android\Sdk")]
    for path in [shutil.which("adb")] + [os.path.join(d, "platform-tools", "adb.exe") for d in sdks if d]:
        if path and os.path.isfile(path):
            return path
    return None


def android_connect(adb):
    """Returns (socket, None) or (None, why not)."""
    if not adb:
        return None, "adb not installed (winget install Google.PlatformTools)"
    r = subprocess.run([adb, "forward", f"tcp:{PORT}", f"tcp:{PORT}"], capture_output=True, text=True,
                       creationflags=NO_WINDOW)
    if r.returncode != 0:
        return None, (r.stderr.strip().splitlines() or ["adb forward failed"])[-1]
    try:
        return socket.create_connection(("127.0.0.1", PORT)), None
    except OSError as e:
        return None, str(e)


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("usbmuxd closed the connection")
        buf += chunk
    return buf


def usbmux_request(s, msg):
    """usbmuxd plist protocol: [length, version=1, type=8 (plist), tag] little-endian, then an XML plist."""
    body = plistlib.dumps({"ClientVersionString": "phone-webcam", "ProgName": "receiver", **msg})
    s.sendall(struct.pack("<4I", 16 + len(body), 1, 8, 1) + body)
    length = struct.unpack("<4I", recv_exact(s, 16))[0]
    return plistlib.loads(recv_exact(s, length - 16))


def usbmux_open():
    if isinstance(USBMUX, tuple):
        return socket.create_connection(USBMUX, timeout=3)
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(3)
    s.connect(USBMUX)
    return s


def iphone_connect(_adb=None):
    """Tunnels to the app's port on the first USB iPhone. Returns (socket, None) or (None, why not)."""
    try:
        with usbmux_open() as s:
            devices = usbmux_request(s, {"MessageType": "ListDevices"}).get("DeviceList", [])
    except OSError:
        return None, "Apple USB driver not found (install 'Apple Devices' from the Microsoft Store, or iTunes)"
    usb = [d["DeviceID"] for d in devices if d.get("Properties", {}).get("ConnectionType") == "USB"]
    if not usb:
        return None, "none plugged in"
    s = None
    try:
        s = usbmux_open()
        r = usbmux_request(s, {"MessageType": "Connect", "DeviceID": usb[0], "PortNumber": socket.htons(PORT)})
        if r.get("Number") == 0:
            s.settimeout(None)  # from here on the socket is a raw tunnel to the phone
            return s, None
    except OSError:
        pass
    if s:
        s.close()
    return None, "plugged in; open the Phone Webcam app (and tap Trust on the iPhone)"


def frames(stream):
    """Decode the phone's packets ([4-byte big-endian length][H.264 Annex-B]) into video frames."""
    codec = av.CodecContext.create("h264", "r")
    codec.flags |= av.codec.context.Flags.low_delay  # show each frame as soon as it arrives
    while len(header := stream.read(4)) == 4:
        packet = stream.read(int.from_bytes(header, "big"))
        try:
            yield from codec.decode(av.Packet(packet))
        except av.error.InvalidDataError:
            pass  # one corrupt frame; the next keyframe recovers


def main():
    import pyvirtualcam  # imported here so test_receiver.py runs without OBS

    adb = find_adb()
    cam, last = None, None
    while True:
        waiting = []
        for name, connect in (("Android", android_connect), ("iPhone", iphone_connect)):
            s, why = connect(adb)
            if s is None:
                waiting.append(f"{name}: {why}")
                continue
            got = False
            try:
                with s:
                    for frame in frames(s.makefile("rb")):
                        got = True
                        if cam is None or (cam.width, cam.height) != (frame.width, frame.height):
                            if cam:
                                cam.close()
                            # fps=60 so 60 fps streams pass through; 30 fps streams just repeat frames.
                            try:
                                cam = pyvirtualcam.Camera(frame.width, frame.height, 60,
                                                          fmt=pyvirtualcam.PixelFormat.I420)
                            except RuntimeError as e:
                                sys.exit(f"{e}\n\nOBS Virtual Camera is busy: receiver.py is probably already running "
                                         "in the background (login shortcut), or OBS has 'Start Virtual Camera' on.")
                            print(f"Streaming {name} {frame.width}x{frame.height} to '{cam.device}'")
                            last = None
                        cam.send(frame.to_ndarray(format="yuv420p"))
            except OSError:
                pass
            if not got:
                # adb accepts the forward even when the app is closed, then drops the connection.
                waiting.append(f"{name}: plugged in; open the Phone Webcam app")
        msg = "Waiting for a phone.  " + "  |  ".join(waiting)
        if msg != last:
            print(msg)
            last = msg
        time.sleep(1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
