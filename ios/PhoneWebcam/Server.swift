import Darwin
import Foundation

let PORT: UInt16 = 27183 // must match receiver.py

/// TCP server. Over USB the PC arrives through Apple's usbmuxd on loopback. In Wi-Fi mode (off by default)
/// it also listens on the local network and advertises itself over Bonjour (_phonewebcam._tcp); network
/// clients must first send the 6-digit code shown in the app, and get one byte back: 1 = accepted, 0 = wrong.
/// Packets are [4-byte big-endian length][Annex-B H.264], same as the Android app.
final class Server: NSObject {
    /// Called on a background thread when a PC connects or disconnects.
    var onConnect: (() -> Void)?
    var onChange: (() -> Void)?

    let code: String = {
        if let c = UserDefaults.standard.string(forKey: "code") { return c }
        let c = String(format: "%06d", Int.random(in: 0..<1_000_000))
        UserDefaults.standard.set(c, forKey: "code")
        return c
    }()

    private let lock = NSLock()
    private var client: Int32 = -1 // guarded by lock
    private var clientIsWifi = false // guarded by lock
    private var needKey = true // guarded by lock; a freshly (re)connected decoder must start on a keyframe
    private var listener: Int32 = -1 // guarded by lock
    private var wifiOn = false // guarded by lock
    private let authLock = NSLock() // serializes network logins so guessing the code is slow
    private var bonjour: NetService? // main thread only

    var wifi: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wifiOn
    }

    /// nil, "USB" or "Wi-Fi".
    var connection: String? {
        lock.lock()
        defer { lock.unlock() }
        return client < 0 ? nil : clientIsWifi ? "Wi-Fi" : "USB"
    }

    func start(wifi: Bool) {
        lock.lock()
        wifiOn = wifi
        lock.unlock()
        advertise(wifi)
        let t = Thread { [weak self] in
            // Runs again after a Wi-Fi toggle, or when iOS tore the socket down while the app was suspended.
            while let self {
                self.serve()
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        t.name = "server"
        t.start()
    }

    /// Main thread.
    func setWifi(_ on: Bool) {
        lock.lock()
        wifiOn = on
        let l = listener
        if !on && clientIsWifi && client >= 0 {
            Darwin.close(client)
            client = -1
        }
        lock.unlock()
        if l >= 0 { shutdown(l, SHUT_RDWR) } // wakes accept(); serve() binds again on the new address
        advertise(on)
        onChange?()
    }

    private func advertise(_ on: Bool) {
        DispatchQueue.main.async {
            self.bonjour?.stop()
            self.bonjour = nil
            guard on else { return }
            let s = NetService(domain: "local.", type: "_phonewebcam._tcp.", name: "Phone Webcam (iPhone)", port: Int32(PORT))
            s.publish()
            self.bonjour = s
        }
    }

    private func serve() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        let intSize = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, intSize)

        lock.lock()
        let wifi = wifiOn
        listener = fd
        lock.unlock()
        defer {
            lock.lock()
            if listener == fd { listener = -1 }
            lock.unlock()
            Darwin.close(fd)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = PORT.bigEndian
        addr.sin_addr.s_addr = wifi ? in_addr_t(0) : inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else { return }

        while true {
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &peerLen) }
            }
            if c < 0 {
                if errno == EINTR { continue }
                return
            }
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &yes, intSize)
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &yes, intSize) // a dropped PC must not kill the app
            let isWifi = peer.sin_addr.s_addr != inet_addr("127.0.0.1")
            // Off the accept thread, so a slow network client can't hold up a USB one.
            Thread.detachNewThread { [weak self] in self?.admit(c, wifi: isWifi) }
        }
    }

    private func admit(_ c: Int32, wifi isWifi: Bool) {
        if isWifi {
            guard wifi, login(c) else { return }
        }
        lock.lock()
        let old = client
        client = c
        clientIsWifi = isWifi
        needKey = true
        lock.unlock()
        if old >= 0 { Darwin.close(old) }
        onConnect?()
        onChange?()
    }

    /// Reads the 6-digit code and answers 1 / 0. Closes the socket when it fails.
    private func login(_ c: Int32) -> Bool {
        authLock.lock()
        defer { authLock.unlock() }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var got = [UInt8](repeating: 0, count: 6)
        var n = 0
        while n < 6 {
            let r = got.withUnsafeMutableBytes { read(c, $0.baseAddress! + n, 6 - n) }
            if r <= 0 { break }
            n += r
        }
        let ok = n == 6 && String(decoding: got, as: UTF8.self) == code
        var reply: UInt8 = ok ? 1 : 0
        _ = write(c, &reply, 1)
        if !ok {
            Darwin.close(c)
            Thread.sleep(forTimeInterval: 2)
            return false
        }
        timeout = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return true
    }

    /// Called from the encoder's output thread.
    func send(_ payload: Data, key: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard client >= 0, key || !needKey else { return }
        needKey = false

        var packet = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { packet.append(contentsOf: $0) }
        packet.append(payload)
        let fd = client
        let ok = packet.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress! + off, buf.count - off)
                if n > 0 {
                    off += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        if !ok {
            Darwin.close(fd)
            client = -1
            onChange?()
        }
    }

    /// The phone's Wi-Fi IPv4 address, for the status line.
    static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }
}
