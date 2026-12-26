import Foundation
import idevice
import UniformTypeIdentifiers
import UIKit

@MainActor
final class PairingStore: ObservableObject {
    @Published private(set) var hasPairingFile = false
    /// The pairing record a computer keeps for this iPhone, which the VPN-free route needs.
    @Published private(set) var hasComputerRecord = false
    /// "Connect without VPN" in Settings. On by default, and only does something with a computer record.
    @Published var prefersDirectRoute = UserDefaults.standard.object(forKey: PairingStore.directRouteKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(prefersDirectRoute, forKey: Self.directRouteKey) }
    }
    @Published var lastError: String?

    enum Imported {
        case pairingFile
        case computerRecord
    }

    static let fileName = "rp_pairing_file.plist"
    static let computerRecordName = "computer_pairing_record.plist"
    private static let directRouteKey = "locus.directRoute"
    static let supportedTypes: [UTType] = {
        var types: [UTType] = [
            .item,          // anything — sideloaded plists often lack a proper UTI
            .data,
            .propertyList,
            .xml,
        ]
        for ext in ["plist", "mobiledevicepairing", "mobiledevicepair"] {
            if let t = UTType(filenameExtension: ext) {
                types.append(t)
            }
        }
        if let custom = UTType("com.chrismack.locus.rppairing") {
            types.append(custom)
        }
        return types
    }()

    private var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pairing", isDirectory: true)
    }

    var pairingURL: URL {
        directoryURL.appendingPathComponent(Self.fileName)
    }

    private var computerRecordURL: URL {
        directoryURL.appendingPathComponent(Self.computerRecordName)
    }

    var usesDirectRoute: Bool { hasComputerRecord && prefersDirectRoute }

    var canConnect: Bool { hasPairingFile || usesDirectRoute }

    /// What the engine may use right now.
    var access: DeviceAccess {
        DeviceAccess(
            pairingPath: hasPairingFile ? pairingURL.path : nil,
            computerRecordPath: usesDirectRoute ? computerRecordURL.path : nil,
            tunnelIP: TunnelConfig.targetIP
        )
    }

    init() {
        refresh()
    }

    func refresh() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        hasPairingFile = FileManager.default.fileExists(atPath: pairingURL.path)
        hasComputerRecord = FileManager.default.fileExists(atPath: computerRecordURL.path)
    }

    /// Picks up a computer record that iTunes / Apple Devices file sharing put in Mocus's folder, and moves it out
    /// of there: it's a private key, and that folder shows in the Files app.
    func adoptSharedComputerRecord() -> Bool {
        let manager = FileManager.default
        let documents = manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let files = (try? manager.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []
        var adopted = false
        for file in files where ["plist", "mobiledevicepairing", "mobiledevicepair"].contains(file.pathExtension.lowercased()) {
            guard let data = try? Data(contentsOf: file), Self.isComputerRecord(data),
                  (try? installComputerRecord(data)) != nil else { continue }
            try? manager.removeItem(at: file)
            adopted = true
        }
        return adopted
    }

    /// Validated pairing data waiting for the user to confirm it may replace the current file.
    @Published private(set) var pendingReplacement: Data?

    @discardableResult
    func importPairing(from sourceURL: URL) throws -> Imported {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: sourceURL)
        return try stage(data)
    }

    /// LiveContainer / broken pickers: copy the plist text (or file) then paste here.
    func importPairingFromClipboard() throws {
        let board = UIPasteboard.general

        if let url = board.url ?? board.urls?.first {
            if url.isFileURL {
                try importPairing(from: url)
                return
            }
        }

        let candidates: [Data?] = [
            board.data(forPasteboardType: "com.apple.property-list"),
            board.data(forPasteboardType: UTType.propertyList.identifier),
            board.data(forPasteboardType: UTType.xml.identifier),
            board.data(forPasteboardType: UTType.data.identifier),
            board.string?.data(using: .utf8),
        ]

        guard let data = candidates.compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
            throw PairingImportError.emptyClipboard
        }
        try stage(data)
        // The pairing record is a credential for this iPhone; don't leave it on the clipboard.
        board.items = []
    }

    func confirmReplacement() throws {
        guard let data = pendingReplacement else { return }
        pendingReplacement = nil
        try install(data)
    }

    func cancelReplacement() {
        pendingReplacement = nil
    }

    func removeComputerRecord() throws {
        if FileManager.default.fileExists(atPath: computerRecordURL.path) {
            try FileManager.default.removeItem(at: computerRecordURL)
        }
        hasComputerRecord = false
    }

    func removePairing() throws {
        if FileManager.default.fileExists(atPath: pairingURL.path) {
            try FileManager.default.removeItem(at: pairingURL)
        }
        hasPairingFile = false
    }

    /// Validates first, so a wrong file never touches a working one; replacing asks first.
    /// Some tools export both kinds in one file; then each half is kept where it belongs.
    @discardableResult
    private func stage(_ data: Data) throws -> Imported {
        if Self.isComputerRecord(data) {
            try installComputerRecord(data)
            if (try? validate(data)) == nil { return .computerRecord }
        }
        try validate(data)
        if hasPairingFile {
            pendingReplacement = data
        } else {
            try install(data)
        }
        return .pairingFile
    }

    private static func isComputerRecord(_ data: Data) -> Bool {
        let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let record = plist as? [String: Any] else { return false }
        return record["HostID"] != nil && record["HostPrivateKey"] != nil
    }

    /// No question before replacing: a computer can always hand out its record again.
    private func installComputerRecord(_ data: Data) throws {
        var record: OpaquePointer?
        let error = data.withUnsafeBytes { bytes in
            idevice_pairing_file_from_bytes(bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count), &record)
        }
        if let error {
            idevice_error_free(error)
            throw PairingImportError.invalidComputerRecord
        }
        idevice_pairing_file_free(record)
        try write(data, to: computerRecordURL)
        hasComputerRecord = true
        lastError = nil
    }

    /// A plist isn't enough: idevice itself must be able to read it as an RPPairing record.
    private func validate(_ data: Data) throws {
        guard looksLikePairingPlist(data) else {
            throw PairingImportError.invalidContents
        }
        let probe = FileManager.default.temporaryDirectory.appendingPathComponent("rp-check-\(UUID().uuidString).plist")
        try data.write(to: probe, options: .atomic)
        defer { try? FileManager.default.removeItem(at: probe) }
        var handle: OpaquePointer?
        if let error = probe.path.withCString({ rp_pairing_file_read($0, &handle) }) {
            idevice_error_free(error)
            throw PairingImportError.invalidContents
        }
        guard let handle else { throw PairingImportError.invalidContents }
        rp_pairing_file_free(handle)
    }

    private func install(_ data: Data) throws {
        try write(data, to: pairingURL)
        hasPairingFile = true
        lastError = nil
    }

    /// Writes next to the old file, then swaps it in, so a failed write can't leave no file at all.
    private func write(_ data: Data, to destination: URL) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let incoming = directoryURL.appendingPathComponent("incoming-\(UUID().uuidString).plist")
        try data.write(to: incoming, options: .atomic)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: incoming)
        } else {
            try FileManager.default.moveItem(at: incoming, to: destination)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        // Device-specific credential: keep it out of iCloud/computer backups.
        var url = destination
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func looksLikePairingPlist(_ data: Data) -> Bool {
        if let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            return obj is [AnyHashable: Any] || obj is [Any]
        }
        // XML plist often starts with these markers when copied as text.
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return text.hasPrefix("<?xml") || text.hasPrefix("bplist") || text.contains("<plist")
    }
}

enum PairingImportError: LocalizedError {
    case emptyClipboard
    case invalidContents
    case invalidComputerRecord

    var errorDescription: String? {
        switch self {
        case .emptyClipboard:
            return String(localized: "Clipboard is empty. Copy your RPPairing plist text (or the file), then try Paste again.", bundle: .appLanguage)
        case .invalidContents:
            return String(localized: "That doesn’t look like an RPPairing plist. Copy the full pairing file contents and try again.", bundle: .appLanguage)
        case .invalidComputerRecord:
            return String(localized: "That computer pairing file is incomplete. Copy it from the computer again.", bundle: .appLanguage)
        }
    }
}
