import Darwin
import Foundation
import idevice

/// An address this iPhone can reach itself on: Wi‑Fi, or the bridge iOS creates for Personal Hotspot.
/// Mobile data alone has none (its interface is point-to-point), which is why hotspot mode exists.
struct LocalInterface {
    enum Kind { case wifi, hotspot, other }

    let name: String
    let address: in_addr
    /// 169.254.x.x: worth a try, but not something to promise the user.
    let isLinkLocal: Bool

    var kind: Kind {
        if name == "en0" { return .wifi }
        return name.hasPrefix("bridge") ? .hotspot : .other
    }

    private var rank: Int {
        let base: Int
        switch kind {
        case .wifi: base = 0
        case .hotspot: base = 1
        case .other: base = 2
        }
        return isLinkLocal ? base + 10 : base
    }

    /// Best first.
    static func all() -> [LocalInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }

        var found: [LocalInterface] = []
        var next = list
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let namePointer = entry.ifa_name else { continue }
            let flags = Int32(bitPattern: entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0 else { continue }
            let name = String(cString: namePointer)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let isLinkLocal = UInt32(bigEndian: ip.s_addr) >> 16 == 0xA9FE
            found.append(LocalInterface(name: name, address: ip, isLinkLocal: isLinkLocal))
        }
        return found.sorted { $0.rank < $1.rank }
    }

    /// The one hotspot mode expects to work on, if there is one right now.
    static var ready: LocalInterface? { all().first { !$0.isLinkLocal } }
}

/// Reaches this iPhone's own developer services without a VPN.
///
/// iOS blocks an app from dialling its own `lockdownd` in the obvious ways, and `lockdownd` drops callers that
/// don't look like they're on a local network. A dual-stack socket pinned to the loopback interface, dialling
/// from and to the phone's own Wi‑Fi or hotspot address, satisfies both. From there it's the route a computer
/// takes: lockdown session → CoreDeviceProxy → RSD. It needs the pairing record a computer made.
///
/// idevice puts no time limit on these calls, so every step runs under `LinkSocket.limited`.
final class DirectLink {
    enum Step: String { case connect, session, service, tunnel }

    struct Failure: Error {
        let step: Step
        let message: String
    }

    struct Opened {
        let link: DirectLink
        /// Owned by the caller, like the pair `tunnel_create_rppairing` returns.
        let adapter: OpaquePointer
        let handshake: OpaquePointer
    }

    private struct Service {
        let port: UInt16
        let ssl: Bool
    }

    private static let label = "Mocus"
    private static let lockdownPort: UInt16 = 62078

    private let socket: LinkSocket
    private let heartbeat: LinkHeartbeat

    private init(socket: LinkSocket, heartbeat: LinkHeartbeat) {
        self.socket = socket
        self.heartbeat = heartbeat
    }

    /// Runs a call that uses this link, and cuts the link if it hasn't answered in time.
    func limited<T>(_ body: () -> T) -> T {
        socket.limited(8, body)
    }

    func close() {
        socket.cut()
        socket.close()
        heartbeat.stop()
    }

    /// `record` stays owned by the caller.
    static func open(record: OpaquePointer, over interface: LocalInterface) throws -> Opened {
        let control = try LinkSocket(to: interface, port: lockdownPort)
        defer { control.close() }
        let services = try control.limited(8) { try startServices(on: control, record: record) }

        let beat = try attach(to: services.heartbeat, over: interface, record: record)
        let heartbeat = try LinkHeartbeat(socket: beat.socket, device: beat.device)
        do {
            let proxy = try attach(to: services.proxy, over: interface, record: record)
            let tunnel = try proxy.socket.limited(10) { try openTunnel(on: proxy.device) }
            return Opened(
                link: DirectLink(socket: proxy.socket, heartbeat: heartbeat),
                adapter: tunnel.adapter,
                handshake: tunnel.handshake
            )
        } catch {
            heartbeat.stop()
            throw error
        }
    }

    // MARK: - Steps

    private static func startServices(on control: LinkSocket, record: OpaquePointer) throws -> (heartbeat: Service, proxy: Service) {
        var device: OpaquePointer?
        try check(.connect, idevice_from_fd(control.fd, label, &device))
        var client: OpaquePointer?
        // Takes over `device`.
        try check(.connect, lockdownd_new(device, &client))
        defer { lockdownd_client_free(client) }
        try check(.session, lockdownd_start_session(client, record))
        return (
            try startService("com.apple.mobile.heartbeat", client: client),
            try startService("com.apple.internal.devicecompute.CoreDeviceProxy", client: client)
        )
    }

    private static func startService(_ name: String, client: OpaquePointer?) throws -> Service {
        var port: UInt16 = 0
        var ssl = false
        try check(.service, lockdownd_start_service(client, name, &port, &ssl))
        return Service(port: port, ssl: ssl)
    }

    private static func attach(to service: Service, over interface: LocalInterface, record: OpaquePointer) throws -> (socket: LinkSocket, device: OpaquePointer) {
        let socket = try LinkSocket(to: interface, port: service.port)
        let device = try socket.limited(8) { () throws -> OpaquePointer in
            var device: OpaquePointer?
            try check(.service, idevice_from_fd(socket.fd, label, &device))
            guard let device else { throw Failure(step: .service, message: "no device handle") }
            if service.ssl {
                do {
                    try check(.service, idevice_start_session(device, record, false))
                } catch {
                    idevice_free(device)
                    throw error
                }
            }
            return device
        }
        return (socket, device)
    }

    private static func openTunnel(on device: OpaquePointer) throws -> (adapter: OpaquePointer, handshake: OpaquePointer) {
        var proxy: OpaquePointer?
        // Takes over `device`, even when it fails.
        try check(.tunnel, core_device_proxy_new(device, &proxy))
        var port: UInt16 = 0
        do {
            try check(.tunnel, core_device_proxy_get_server_rsd_port(proxy, &port))
        } catch {
            core_device_proxy_free(proxy)
            throw error
        }
        var adapter: OpaquePointer?
        // Takes over `proxy`, even when it fails.
        try check(.tunnel, core_device_proxy_create_tcp_adapter(proxy, &adapter))
        do {
            var stream: OpaquePointer?
            try check(.tunnel, adapter_connect(adapter, port, &stream))
            var handshake: OpaquePointer?
            // Takes over `stream`, even when it fails.
            try check(.tunnel, rsd_handshake_new(stream, &handshake))
            guard let adapter, let handshake else { throw Failure(step: .tunnel, message: "no tunnel handle") }
            return (adapter, handshake)
        } catch {
            adapter_free(adapter)
            throw error
        }
    }

    /// Turns an idevice error into a thrown `Failure`, and frees it.
    fileprivate static func check(_ step: Step, _ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
        guard let error else { return }
        let text: String
        if let message = error.pointee.message {
            text = String(cString: message)
        } else {
            text = "code \(error.pointee.code)"
        }
        idevice_error_free(error)
        throw Failure(step: step, message: text)
    }
}

/// `lockdownd` treats us like a computer on the network, and drops computers that stop answering its heartbeat.
private final class LinkHeartbeat {
    private let socket: LinkSocket

    init(socket: LinkSocket, device: OpaquePointer) throws {
        self.socket = socket
        var client: OpaquePointer?
        // Takes over `device`.
        try DirectLink.check(.service, heartbeat_new(device, &client))
        guard let client else { throw DirectLink.Failure(step: .service, message: "no heartbeat handle") }
        let thread = Thread { Self.run(client: client, socket: socket) }
        thread.name = "mocus.heartbeat"
        thread.start()
    }

    /// The thread owns `client`; cutting the socket is what ends it.
    func stop() {
        socket.cut()
    }

    private static func run(client: OpaquePointer, socket: LinkSocket) {
        var wait: UInt64 = 15
        var quietRounds = 0
        while !socket.isCut {
            var next: UInt64 = 0
            if let error = heartbeat_get_marco(client, wait, &next) {
                let text = error.pointee.message.map { String(cString: $0).lowercased() } ?? ""
                idevice_error_free(error)
                // "Going to sleep" and a late beat both leave the connection usable.
                quietRounds += 1
                guard text.contains("sleep") || text.contains("heartbeat timeout"), quietRounds < 5 else { break }
                continue
            }
            quietRounds = 0
            wait = next + 5
            if let error = heartbeat_send_polo(client) {
                idevice_error_free(error)
                break
            }
        }
        heartbeat_client_free(client)
        socket.close()
    }
}

/// Our copy of a socket idevice also uses (it duplicates the descriptor). Shutting ours down ends both, which is
/// how a call that never returns gets unstuck.
final class LinkSocket {
    let fd: Int32

    private let lock = NSLock()
    private var cutOff = false
    private var closed = false

    /// The pinned-and-bound socket is the one that works on current iOS. The others only run if it's refused,
    /// and their errors are reported too, so one failed attempt says what this iOS version objects to.
    private enum Plan: String, CaseIterable {
        case pinnedAndBound = "a"
        case pinned = "b"
        case bound = "c"

        var pins: Bool { self != .bound }
        var binds: Bool { self != .pinned }
    }

    init(to interface: LocalInterface, port: UInt16) throws {
        var opened: Int32?
        var notes: [String] = []
        for plan in Plan.allCases {
            let result = Self.dial(interface.address, port: port, plan: plan)
            if result.error == 0 {
                opened = result.fd
                break
            }
            notes.append("\(plan.rawValue): \(String(cString: strerror(result.error)))")
            if result.error == ETIMEDOUT { break }
        }
        guard let opened else {
            throw DirectLink.Failure(step: .connect, message: "\(interface.name):\(port) \(notes.joined(separator: ", "))")
        }
        fd = opened
    }

    deinit { close() }

    var isCut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cutOff
    }

    func cut() {
        lock.lock()
        defer { lock.unlock() }
        guard !cutOff else { return }
        cutOff = true
        if !closed { _ = Darwin.shutdown(fd, SHUT_RDWR) }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        _ = Darwin.close(fd)
    }

    func limited<T>(_ seconds: Double, _ body: () throws -> T) rethrows -> T {
        let watchdog = DispatchWorkItem { [weak self] in self?.cut() }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds, execute: watchdog)
        defer { watchdog.cancel() }
        return try body()
    }

    /// `error` is 0 on success, otherwise an errno.
    private static func dial(_ address: in_addr, port: UInt16, plan: Plan) -> (fd: Int32, error: Int32) {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return (-1, errno) }

        func fail(_ code: Int32) -> (fd: Int32, error: Int32) {
            _ = Darwin.close(fd)
            return (-1, code == 0 ? EIO : code)
        }
        func set(_ level: Int32, _ option: Int32, _ value: Int32) -> Bool {
            var value = value
            return setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
        }

        guard set(IPPROTO_IPV6, IPV6_V6ONLY, 0) else { return fail(errno) }
        // Writing to a socket the watchdog cut must be an error, not a signal that kills the app.
        guard set(SOL_SOCKET, SO_NOSIGPIPE, 1) else { return fail(errno) }
        if plan.pins {
            guard set(IPPROTO_IPV6, IPV6_BOUND_IF, Int32(if_nametoindex("lo0"))) else { return fail(errno) }
        }
        if plan.binds {
            var source = mapped(address, port: 0)
            guard withSockaddr(&source, { Darwin.bind(fd, $0, $1) }) == 0 else { return fail(errno) }
        }

        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK) == 0 else { return fail(errno) }
        var destination = mapped(address, port: port)
        if withSockaddr(&destination, { Darwin.connect(fd, $0, $1) }) != 0 {
            guard errno == EINPROGRESS else { return fail(errno) }
            var waiter = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var ready: Int32
            repeat { ready = poll(&waiter, 1, 3000) } while ready < 0 && errno == EINTR
            guard ready != 0 else { return fail(ETIMEDOUT) }
            guard ready > 0 else { return fail(errno) }
            var code: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 else { return fail(errno) }
            guard code == 0 else { return fail(code) }
        }
        return (fd, 0)
    }

    /// `::ffff:a.b.c.d`
    private static func mapped(_ address: in_addr, port: UInt16) -> sockaddr_in6 {
        var result = sockaddr_in6()
        result.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        result.sin6_family = sa_family_t(AF_INET6)
        result.sin6_port = port.bigEndian
        withUnsafeMutableBytes(of: &result.sin6_addr) { bytes in
            bytes[10] = 0xFF
            bytes[11] = 0xFF
            withUnsafeBytes(of: address.s_addr) { ip in
                for index in 0..<4 { bytes[12 + index] = ip[index] }
            }
        }
        return result
    }

    private static func withSockaddr(_ address: inout sockaddr_in6, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
    }
}
