import Foundation

/// Owns the wallet's on-disk layout: one directory containing the proof store,
/// NUT-13 counters, transaction history, and the mint registry. Centralizing it
/// here (instead of each layer computing its own paths) keeps the security
/// properties in one place — the directory is created once and excluded from
/// iCloud/iTunes backups, so bearer proofs and derivation counters can't be
/// exfiltrated via a backup or restored onto another device.
public struct WalletStorage: Sendable {
    public let directory: URL

    public var proofsURL: URL { directory.appendingPathComponent("proofs.json") }
    public var countersURL: URL { directory.appendingPathComponent("counters.json") }
    public var historyURL: URL { directory.appendingPathComponent("history.json") }
    public var mintsURL: URL { directory.appendingPathComponent("mints.json") }
    public var depositsURL: URL { directory.appendingPathComponent("deposits.json") }
    /// Tokens created but not yet marked as shared.
    public var outgoingTokensURL: URL { directory.appendingPathComponent("outgoing-tokens.json") }

    /// Notes of requests whose reply has not been dealt with.
    public var pendingOperationsURL: URL { directory.appendingPathComponent("pending-operations.json") }

    public init(directory: URL) {
        self.directory = directory
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }

    /// The standard location: Application Support/CocoCashuWallet (temporary
    /// directory as a last resort when Application Support is unavailable).
    public static func standard() -> WalletStorage {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory,
                                in: .userDomainMask,
                                appropriateFor: nil,
                                create: true)) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return WalletStorage(directory: base.appendingPathComponent("CocoCashuWallet", isDirectory: true))
    }

    // MARK: - Damaged files

    /// Marker left when a damaged proofs or counters file was set aside: the next
    /// launch must scan the mints from the seed before the wallet is used, to
    /// restore the proofs and move the derivation counters past every index the
    /// mints have already signed.
    public var needsScanURL: URL { directory.appendingPathComponent("needs-scan") }

    public var needsScan: Bool { FileManager.default.fileExists(atPath: needsScanURL.path) }

    /// Ask for a scan of the mints at the next open (see `needsScan`).
    public func markNeedsScan() {
        try? Data().write(to: needsScanURL, options: [.atomic])
    }

    public func clearNeedsScan() {
        try? FileManager.default.removeItem(at: needsScanURL)
    }

    /// Move an unreadable wallet file out of the way, keeping it (renamed with a
    /// `.damaged-<timestamp>` suffix) so nothing is destroyed. Setting aside the
    /// proofs or counters file also leaves the needs-scan marker. Returns where
    /// the file went.
    @discardableResult
    public func setAside(_ file: URL) throws -> URL {
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = file.deletingLastPathComponent()
            .appendingPathComponent("\(file.lastPathComponent).damaged-\(stamp)")
        try FileManager.default.moveItem(at: file, to: destination)
        if file.lastPathComponent == proofsURL.lastPathComponent
            || file.lastPathComponent == countersURL.lastPathComponent {
            try Data().write(to: needsScanURL, options: [.atomic])
        }
        return destination
    }

    // MARK: - Resets

    /// Remove stored proofs only. Keeps the seed and the NUT-13 counter, so
    /// future derivations continue forward and never reuse blinded outputs.
    public func clearBalance() {
        try? FileManager.default.removeItem(at: proofsURL)
    }

    /// Remove every wallet file, for a full reset to a brand-new seed (the
    /// caller deletes the seed from the Keychain). History must go too —
    /// amounts/timestamps surviving a "full" reset would leak the old wallet's
    /// activity onto the supposedly clean one.
    public func resetForNewSeed() {
        try? FileManager.default.removeItem(at: proofsURL)
        try? FileManager.default.removeItem(at: countersURL)
        try? FileManager.default.removeItem(at: historyURL)
        try? FileManager.default.removeItem(at: mintsURL)
        try? FileManager.default.removeItem(at: depositsURL)
        try? FileManager.default.removeItem(at: outgoingTokensURL)
        try? FileManager.default.removeItem(at: pendingOperationsURL)
    }

    /// Remove state belonging to the OLD seed after a different seed was
    /// imported: proofs, counters, and history. The mint registry is KEPT —
    /// mints aren't seed-specific, and the imported seed's funds are most
    /// likely at those same mints, so the post-import scan finds them without
    /// the user re-entering mint URLs.
    public func resetForImportedSeed() {
        try? FileManager.default.removeItem(at: proofsURL)
        try? FileManager.default.removeItem(at: countersURL)
        try? FileManager.default.removeItem(at: historyURL)
        // Deposits record outputs derived from the old seed; they cannot be
        // claimed under the new one.
        try? FileManager.default.removeItem(at: depositsURL)
        // So do the notes of unfinished requests.
        try? FileManager.default.removeItem(at: pendingOperationsURL)
        // Unshared tokens are KEPT: a token is redeemable by whoever holds it,
        // whatever the seed, so it can still be shared or taken back.
    }
}
