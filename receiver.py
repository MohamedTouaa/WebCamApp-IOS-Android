"""PC side of Phone Webcam: pulls the phone's H.264 stream and feeds it to the OBS Virtual Camera,
which Discord / Zoom / Teams / etc. can select as a webcam.
USB: Android goes through adb; iPhone goes through Apple's usbmuxd (installed with Apple Devices / iTunes).
Wi-Fi: phones with Wi-Fi mode on are found over mDNS (pip install zeroconf), or pass their IP addresses:
    python receiver.py 192.168.1.23
"""
import functools
import json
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
SERVICE = "_phonewebcam._tcp.local."  # mDNS service the apps advertise in Wi-Fi mode
CODES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "wifi-codes.json")  # phone name -> code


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


class WifiPhones:
    """Phones with Wi-Fi mode on: found over mDNS, plus any IP addresses given on the command line."""

    def __init__(self, manual=()):
        self.found = {ip: (ip, PORT) for ip in manual}
        self.error = None
        try:
            from zeroconf import ServiceBrowser, Zeroconf
        except ImportError:
            self.error = "pip install zeroconf to find phones by itself (or pass the phone's IP address)"
            return
        self.zeroconf = Zeroconf()
        self.browser = ServiceBrowser(self.zeroconf, SERVICE, handlers=[self._changed])

    def _changed(self, zeroconf, service_type, name, state_change):
        from zeroconf import IPVersion, ServiceStateChange
        if state_change is ServiceStateChange.Removed:
            self.found.pop(name, None)
            return
        info = zeroconf.get_service_info(service_type, name, timeout=3000)
        addresses = info.parsed_addresses(IPVersion.V4Only) if info else []
        if addresses:
            self.found[name] = (addresses[0], info.port)

    def phones(self):
        return list(self.found.items())  # snapshot: the browser thread updates it


def load_codes():
    try:
        with open(CODES) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_codes(codes):
    with open(CODES, "w") as f:
        json.dump(codes, f, indent=1)


def wifi_connect(key, address):
    """Logs in with the phone's 6-digit code (asked once, then remembered). Returns (socket, None) or (None, why not)."""
    label = key.removesuffix("." + SERVICE)
    codes = load_codes()
    code = codes.get(key)
    if code is None:
        if not (sys.stdin and sys.stdin.isatty()):
            return None, f"{label} found; run receiver.py in a console once to type its code"
        code = input(f"\nFound {label} on Wi-Fi. Type the 6-digit code shown in the phone app: ").strip()
    try:
        s = socket.create_connection(address, timeout=5)
    except OSError as e:
        return None, f"{label}: {e.strerror or e}"
    try:
        s.sendall(code.encode("ascii", "replace")[:6].ljust(6, b" "))
        answer = recv_exact(s, 1)
    except OSError as e:
        s.close()
        return None, f"{label}: {e}"
    if answer != b"\x01":
        s.close()
        codes.pop(key, None)
        save_codes(codes)
        return None, f"{label}: wrong code, it will ask again"
    codes[key] = code
    save_codes(codes)
    s.settimeout(5)  # a phone that drops off Wi-Fi ends the stream instead of hanging it
    return s, None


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
    wifi = WifiPhones(sys.argv[1:])
    cam, last = None, None
    while True:
        waiting = []
        # USB first: when the cable is in, it's the faster and steadier link.
        sources = [("Android", functools.partial(android_connect, adb)), ("iPhone", iphone_connect)]
        sources += [("Wi-Fi", functools.partial(wifi_connect, key, address)) for key, address in wifi.phones()]
        if not wifi.phones():
            waiting.append("Wi-Fi: " + (wifi.error or "no phone found (turn on Wi-Fi in the phone app)"))
        for name, connect in sources:
            s, why = connect()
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
                waiting.append(f"{name}: " + ("connected, but no video came (is the app open?)" if name == "Wi-Fi"
                                              else "plugged in; open the Phone Webcam app"))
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
