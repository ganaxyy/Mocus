import dnssd
import Foundation

/// Asks Bonjour which ports the pairing service is on. It's usually 49152, but iOS doesn't promise that, and the
/// wrong port looks exactly like a tunnel that's down.
///
/// Other Apple devices on the network answer too. That's harmless: their ports are only ever tried on this
/// iPhone's own tunnel address.
final class PairingPortFinder {
    private let queue = DispatchQueue(label: "com.chrismack.locus.port-finder")
    /// Touched on `queue` only.
    private var refs: [DNSServiceRef] = []
    private var ports: [UInt16] = []

    /// Blocks for up to `timeout`; never call it on the main thread.
    static func ports(for type: String, timeout: TimeInterval = 2) -> [UInt16] {
        let finder = PairingPortFinder()
        finder.browse(type)
        Thread.sleep(forTimeInterval: timeout)
        return finder.finish()
    }

    private var context: UnsafeMutableRawPointer {
        Unmanaged.passUnretained(self).toOpaque()
    }

    private func browse(_ type: String) {
        queue.sync {
            var ref: DNSServiceRef?
            let status = DNSServiceBrowse(&ref, 0, 0, type, "local.", { _, flags, interface, error, name, type, domain, context in
                guard error == DNSServiceErrorType(kDNSServiceErr_NoError),
                      flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                      let name, let type, let domain, let context else { return }
                Unmanaged<PairingPortFinder>.fromOpaque(context).takeUnretainedValue()
                    .resolve(interface: interface, name: name, type: type, domain: domain)
            }, context)
            keep(ref, status)
        }
    }

    /// Runs on `queue`, from the browse callback.
    private func resolve(interface: UInt32, name: UnsafePointer<CChar>, type: UnsafePointer<CChar>, domain: UnsafePointer<CChar>) {
        var ref: DNSServiceRef?
        let status = DNSServiceResolve(&ref, 0, interface, name, type, domain, { _, _, _, error, _, _, port, _, _, context in
            guard error == DNSServiceErrorType(kDNSServiceErr_NoError), let context else { return }
            let finder = Unmanaged<PairingPortFinder>.fromOpaque(context).takeUnretainedValue()
            let port = UInt16(bigEndian: port)
            if port != 0, !finder.ports.contains(port) { finder.ports.append(port) }
        }, context)
        keep(ref, status)
    }

    private func keep(_ ref: DNSServiceRef?, _ status: DNSServiceErrorType) {
        guard status == DNSServiceErrorType(kDNSServiceErr_NoError), let ref else { return }
        refs.append(ref)
        DNSServiceSetDispatchQueue(ref, queue)
    }

    /// Deallocating on the callback queue guarantees no callback runs afterwards.
    private func finish() -> [UInt16] {
        queue.sync {
            refs.forEach { DNSServiceRefDeallocate($0) }
            refs.removeAll()
            return ports
        }
    }
}
