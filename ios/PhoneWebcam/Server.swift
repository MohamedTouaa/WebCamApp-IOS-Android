import Darwin
import Foundation

let PORT: UInt16 = 27183 // must match receiver.py

/// Loopback-only TCP server. The PC reaches it through Apple's usbmuxd over the USB cable, never
/// from the network. Packets are [4-byte big-endian length][Annex-B H.264], same as the Android app.
final class Server {
    /// Called on a background thread when a PC connects or disconnects.
    var onConnect: (() -> Void)?
    var onChange: (() -> Void)?

    private let lock = NSLock()
    private var client: Int32 = -1 // guarded by lock
    private var needKey = true // a freshly (re)connected decoder must start on a keyframe

    var connected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return client >= 0
    }

    func start() {
        let t = Thread { [weak self] in
            // iOS can tear down the listening socket while the app is suspended; listen again when that happens.
            while let self {
                self.serve()
                Thread.sleep(forTimeInterval: 1)
            }
        }
        t.name = "server"
        t.start()
    }

    private func serve() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        let intSize = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, intSize)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = PORT.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else { return }

        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                return
            }
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &yes, intSize)
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &yes, intSize) // a dropped PC must not kill the app
            lock.lock()
            let old = client
            client = c
            needKey = true
            lock.unlock()
            if old >= 0 { Darwin.close(old) }
            onConnect?()
            onChange?()
        }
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
}
