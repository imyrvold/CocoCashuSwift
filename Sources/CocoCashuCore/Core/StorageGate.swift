import Foundation

/// Lets a wallet be closed for good. Every file repository of one wallet shares
/// one gate and writes through it; once the gate is closed nothing more reaches
/// the disk.
///
/// This is what makes it safe to reset or replace a wallet while the app keeps
/// running: work the old wallet still had in flight (a reconcile pass, a deposit
/// check) finishes against memory only, and cannot write the old wallet's proofs
/// or counters over the files of the new one.
public final class StorageGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    public init() {}

    public var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    /// Close the gate. Returns only when no write is in progress, so the caller
    /// may delete or replace the files straight away.
    public func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
    }

    /// Run one file write, or throw if the wallet has been closed.
    public func write(_ body: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else {
            throw CashuError.storage("This wallet has been closed.")
        }
        try body()
    }
}
