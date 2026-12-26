import Foundation
import idevice

struct LocationEngineError: LocalizedError {
    enum Kind {
        case invalidIP
        case pairingRead
        /// LocalDevVPN isn't connected, so there's no route to the device.
        case vpnOff
        /// The tunnel couldn't be reached (network, VPN, or the device's service is down).
        case tunnelUnreachable
        /// The device answered but refused the pairing record (often after an iOS update).
        case pairingRejected
        /// VPN-free route: no Wi‑Fi or Personal Hotspot address to connect over.
        case hotspotNeeded
        /// VPN-free route: there's an address, but the connection failed.
        case directFailed
        /// VPN-free route: the computer's pairing record is unreadable or no longer trusted.
        case computerRecordRejected
        case remoteServer
        case simulationCreate
        case locationSet
        case locationClear
        /// No open session, and the caller didn't allow opening one.
        case notActive
    }

    let kind: Kind
    /// idevice's own message, shown in small print so a failure can be diagnosed.
    let detail: String?

    init(_ kind: Kind, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }

    /// One-line cause for the status bar and notifications.
    var summary: String {
        switch kind {
        case .invalidIP: return String(localized: "Tunnel IP is invalid. Check Settings → Tunnel IP (usually 10.7.0.1).", bundle: .appLanguage)
        case .pairingRead: return String(localized: "Could not read the RPPairing file. Generate one with idevice_pair in RPPairing mode.", bundle: .appLanguage)
        case .vpnOff: return String(localized: "LocalDevVPN is off. Turn it on, then try again.", bundle: .appLanguage)
        case .tunnelUnreachable:
            if ConnectionMode.current == .cellular {
                return String(localized: "Could not open the developer tunnel. iOS allows it only while mobile data is off: keep LocalDevVPN on, turn mobile data off, then tap Connect again.", bundle: .appLanguage)
            }
            return String(localized: "Could not open the developer tunnel. Is LocalDevVPN connected? Without Wi‑Fi, turn mobile data off and try again.", bundle: .appLanguage)
        case .pairingRejected: return String(localized: "This iPhone rejected the pairing file. It may be out of date after an iOS update: pair again in Settings.", bundle: .appLanguage)
        case .hotspotNeeded: return String(localized: "Turn on Personal Hotspot (mobile data can stay on) or join Wi‑Fi, then try again.", bundle: .appLanguage)
        case .directFailed: return String(localized: "Couldn't connect without the VPN. Turn Personal Hotspot off and on and try again, or turn off “Connect without VPN” in Settings to use LocalDevVPN.", bundle: .appLanguage)
        case .computerRecordRejected: return String(localized: "This iPhone rejected the computer pairing file. Connect it to the computer, tap Trust, then import the file again.", bundle: .appLanguage)
        case .remoteServer: return String(localized: "Connected to the tunnel but RemoteXPC handshake failed.", bundle: .appLanguage)
        case .simulationCreate: return String(localized: "Could not open Apple’s location simulation service.", bundle: .appLanguage)
        case .locationSet: return String(localized: "Failed to set simulated coordinates.", bundle: .appLanguage)
        case .locationClear: return String(localized: "Failed to clear simulated location.", bundle: .appLanguage)
        case .notActive: return String(localized: "No active simulation session.", bundle: .appLanguage)
        }
    }

    var errorDescription: String? {
        guard let detail, !detail.isEmpty else { return summary }
        return "\(summary)\n\n(\(detail))"
    }

    var needsPairing: Bool { [.pairingRead, .pairingRejected, .computerRecordRejected].contains(kind) }
}

/// Thin Swift wrapper around idevice’s DVT location simulation (injects into locationd).
/// Every call blocks on a serial queue, so call it off the main thread.
enum LocationEngine {
    private static let queue = DispatchQueue(label: "com.chrismack.locus.location", qos: .userInitiated)

    private static var adapter: OpaquePointer?
    private static var handshake: OpaquePointer?
    private static var remoteServer: OpaquePointer?
    private static var locationSimulation: OpaquePointer?
    /// Set while the session runs over the VPN-free route.
    private static var directLink: DirectLink?
    /// Message of the last idevice error, attached to the next returned error.
    private static var lastMessage: String?

    /// Every network step (TCP connect, handshake, request) gives up after 5 s. Without it a connect that
    /// never answers (e.g. while LocalDevVPN re-routes as mobile data turns off) blocks the engine queue,
    /// and with it the Teleport button, forever. On the loopback tunnel a healthy step takes well under 1 s.
    private static let configured: Void = idevice_set_global_timeout(5)

    static var isSessionActive: Bool { locationSimulation != nil }

    /// `canOpen: false` only reuses an open session (heartbeats) and never dials the tunnel.
    static func set(latitude: Double, longitude: Double, access: DeviceAccess, canOpen: Bool = true) -> Result<Void, LocationEngineError> {
        run { setLocked(latitude: latitude, longitude: longitude, access: access, canOpen: canOpen) }
    }

    /// Opens the tunnel and location service without moving the GPS. An existing session is
    /// probed first, so a dead one is replaced instead of reported as ready.
    static func connect(_ access: DeviceAccess) -> Result<Void, LocationEngineError> {
        run {
            if locationSimulation != nil, probeLocked() { return nil }
            return openLocked(access)
        }
    }

    /// Checks an idle session is still alive. Clears the simulated fix, so only call it while not spoofing.
    static func probe() -> Bool {
        var alive = false
        queue.sync {
            _ = configured
            alive = probeLocked()
        }
        return alive
    }

    /// `keepSession` leaves the tunnel open so the next teleport needs no network. With
    /// `reopenWith`, a lost session is reopened first, so a pending Stop can finish after a drop.
    static func clear(keepSession: Bool = false, reopenWith access: DeviceAccess? = nil) -> Result<Void, LocationEngineError> {
        run {
            if locationSimulation == nil, let access {
                if let failure = openLocked(access) { return failure }
            }
            return clearLocked(keepSession: keepSession)
        }
    }

    static func disconnect() {
        queue.sync { cleanup() }
    }

    // MARK: - Locked (engine queue)

    private static func run(_ work: () -> LocationEngineError.Kind?) -> Result<Void, LocationEngineError> {
        var result: Result<Void, LocationEngineError> = .success(())
        queue.sync {
            _ = configured
            lastMessage = nil
            if let kind = work() {
                result = .failure(LocationEngineError(kind, detail: lastMessage))
            }
        }
        return result
    }

    /// Records idevice's message, then frees the error.
    private static func take(_ error: UnsafeMutablePointer<IdeviceFfiError>) {
        if let message = error.pointee.message {
            lastMessage = String(cString: message)
        }
        idevice_error_free(error)
    }

    private static func cleanup() {
        if let locationSimulation {
            location_simulation_free(locationSimulation)
            self.locationSimulation = nil
        }
        if let remoteServer {
            remote_server_free(remoteServer)
            self.remoteServer = nil
        }
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
        directLink?.close()
        directLink = nil
    }

    /// A call on the open session. The VPN-free link gets cut if the device stops answering, so a hotspot that
    /// was turned off can't block the engine queue (and with it the Teleport button).
    private static func limited<T>(_ body: () -> T) -> T {
        guard let directLink else { return body() }
        return directLink.limited(body)
    }

    private static func setLocked(latitude: Double, longitude: Double, access: DeviceAccess, canOpen: Bool) -> LocationEngineError.Kind? {
        var sessionFailure: LocationEngineError.Kind?
        if let locationSimulation {
            if let err = limited({ location_simulation_set(locationSimulation, latitude, longitude) }) {
                take(err)
                cleanup()
                sessionFailure = .locationSet
            } else {
                return nil
            }
        }
        guard canOpen else { return sessionFailure ?? .notActive }

        if let failure = openLocked(access) { return failure }

        if let setError = limited({ location_simulation_set(locationSimulation, latitude, longitude) }) {
            take(setError)
            cleanup()
            return .locationSet
        }
        return nil
    }

    private static func probeLocked() -> Bool {
        guard let locationSimulation else { return false }
        if let err = limited({ location_simulation_clear(locationSimulation) }) {
            take(err)
            cleanup()
            return false
        }
        return true
    }

    /// Opens the device connection, then the location service on it. Leaves `locationSimulation` set on success.
    ///
    /// With a computer pairing record the VPN-free route goes first. LocalDevVPN stays as the way out if that
    /// fails while it's connected; when it isn't, trying it would only add a long timeout.
    private static func openLocked(_ access: DeviceAccess) -> LocationEngineError.Kind? {
        guard let recordPath = access.computerRecordPath else {
            guard let pairingPath = access.pairingPath else { return .pairingRead }
            return openTunnel(pairingPath: pairingPath, deviceIP: access.tunnelIP) ?? openServices()
        }

        guard let directFailure = openDirect(recordPath: recordPath) else { return openServices() }
        guard let pairingPath = access.pairingPath, LocalDevVPN.isConnected else { return directFailure }

        let directMessage = lastMessage
        guard openTunnel(pairingPath: pairingPath, deviceIP: access.tunnelIP) != nil else { return openServices() }
        lastMessage = [directMessage, lastMessage].compactMap { $0 }.joined(separator: "\n")
        return directFailure
    }

    /// Location simulation over whichever route is open.
    private static func openServices() -> LocationEngineError.Kind? {
        if let remoteServerError = limited({ remote_server_connect_rsd(adapter, handshake, &remoteServer) }) {
            take(remoteServerError)
            cleanup()
            return .remoteServer
        }

        if let simError = limited({ location_simulation_new(remoteServer, &locationSimulation) }) {
            take(simError)
            cleanup()
            return .simulationCreate
        }
        // location_simulation_new consumes/owns remote server lifecycle alongside handle
        remoteServer = nil
        return nil
    }

    // MARK: - VPN-free route

    private static func openDirect(recordPath: String) -> LocationEngineError.Kind? {
        lastMessage = nil
        var record: OpaquePointer?
        if let error = idevice_pairing_file_read(recordPath, &record) {
            take(error)
            return .computerRecordRejected
        }
        guard let record else { return .computerRecordRejected }
        defer { idevice_pairing_file_free(record) }

        var kind = LocationEngineError.Kind.hotspotNeeded
        var notes: [String] = []
        for interface in LocalInterface.all() {
            do {
                let opened = try DirectLink.open(record: record, over: interface)
                adapter = opened.adapter
                handshake = opened.handshake
                directLink = opened.link
                lastMessage = nil
                return nil
            } catch {
                guard let failure = error as? DirectLink.Failure else { continue }
                notes.append("\(interface.name) \(failure.step.rawValue): \(failure.message)")
                if failure.step == .session, refusesRecord(failure.message) {
                    // The answer is the same on every interface.
                    kind = .computerRecordRejected
                    break
                }
                // Failing on a link-local address says nothing: the user still has no Wi‑Fi or hotspot.
                if !interface.isLinkLocal { kind = .directFailed }
            }
        }
        lastMessage = notes.isEmpty ? nil : notes.joined(separator: "\n")
        return kind
    }

    private static func refusesRecord(_ message: String) -> Bool {
        let m = message.lowercased()
        return ["hostid", "host id", "pair", "trust", "certificate", "denied"].contains { m.contains($0) }
    }

    // MARK: - LocalDevVPN route

    private enum TunnelPort: Equatable {
        /// `_remotepairing._tcp`: the pairing service itself.
        case pairing(UInt16)
        /// `_remoted._tcp`: the service directory, which leads to the pairing service.
        case directory(UInt16)

        var number: UInt16 {
            switch self {
            case .pairing(let port), .directory(let port): return port
            }
        }
    }

    private static let usualPort = TunnelPort.pairing(49152)
    private static var lastGoodPort = usualPort
    private static var nextPortSearch = Date.distantPast

    /// Tries the port that worked last and the usual one, then asks Bonjour for others.
    private static func openTunnel(pairingPath: String, deviceIP: String) -> LocationEngineError.Kind? {
        lastMessage = nil
        var target = in_addr()
        guard deviceIP.withCString({ inet_pton(AF_INET, $0, &target) }) == 1 else { return .invalidIP }

        var pairingHandle: OpaquePointer?
        if let pairingError = pairingPath.withCString({ rp_pairing_file_read($0, &pairingHandle) }) {
            take(pairingError)
            return .pairingRead
        }
        guard let pairingHandle else { return .pairingRead }
        defer { rp_pairing_file_free(pairingHandle) }

        var tried: [TunnelPort] = []
        var notes: [String] = []
        var kind = LocationEngineError.Kind.tunnelUnreachable

        /// True when there's nothing left to try: connected, or the device answered and said no.
        func settles(_ port: TunnelPort) -> Bool {
            guard !tried.contains(port) else { return false }
            tried.append(port)
            guard let message = dialTunnel(target, port: port, pairing: pairingHandle) else {
                lastGoodPort = port
                notes = []
                return true
            }
            notes.append("\(port.number): \(message)")
            kind = classifyTunnelFailure(message)
            return kind == .pairingRejected
        }

        let settled = settles(lastGoodPort) || settles(usualPort) || otherPorts().contains(where: settles)
        guard !(settled && notes.isEmpty) else { return nil }
        lastMessage = notes.joined(separator: "\n")
        return kind
    }

    /// The search takes 2 s, and Mocus retries every 2 s while it waits for mobile data to go off, so space it out.
    private static func otherPorts() -> [TunnelPort] {
        guard Date() >= nextPortSearch else { return [] }
        defer { nextPortSearch = Date().addingTimeInterval(20) }
        return PairingPortFinder.ports(for: "_remotepairing._tcp").map(TunnelPort.pairing)
            + [.directory(58783)]
    }

    /// idevice's message when it fails, nil when the tunnel is open.
    private static func dialTunnel(_ target: in_addr, port: TunnelPort, pairing: OpaquePointer) -> String? {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.number.bigEndian
        address.sin_addr = target
        let size = socklen_t(MemoryLayout<sockaddr_in>.stride)

        let error: UnsafeMutablePointer<IdeviceFfiError>? = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                switch port {
                case .pairing:
                    return tunnel_create_rppairing($0, size, "LocusLocation", pairing, nil, nil, &adapter, &handshake)
                case .directory:
                    return tunnel_create_remotexpc($0, size, "LocusLocation", pairing, nil, nil, &adapter, &handshake)
                }
            }
        }
        guard let error else { return nil }
        lastMessage = nil
        take(error)
        cleanup()
        return lastMessage ?? "no details"
    }

    private static func clearLocked(keepSession: Bool) -> LocationEngineError.Kind? {
        guard let locationSimulation else { return .locationClear }
        let err = limited { location_simulation_clear(locationSimulation) }
        if let err {
            take(err)
            cleanup()
            return .locationClear
        }
        if !keepSession { cleanup() }
        return nil
    }

    /// Network failures read as "unreachable"; a refused pair-verify means the pairing file is stale.
    private static func classifyTunnelFailure(_ message: String?) -> LocationEngineError.Kind {
        let m = (message ?? "").lowercased()
        let network = ["connect", "refused", "timed out", "timeout", "unreachable", "no route", "network", "broken pipe", "reset", "eof"]
        if network.contains(where: { m.contains($0) }) { return .tunnelUnreachable }
        let pairing = ["pair", "verify", "srp", "auth", "decrypt", "signature", "key"]
        if pairing.contains(where: { m.contains($0) }) { return .pairingRejected }
        return .tunnelUnreachable
    }
}
