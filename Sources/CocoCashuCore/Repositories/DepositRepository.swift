import Foundation

/// Storage for Lightning deposits (mint quotes). `save` must be durable before it
/// returns: the record is what lets a paid invoice be claimed after a restart.
public protocol DepositRepository: Sendable {
    func save(_ deposit: Deposit) async throws
    func fetch(quoteId: String) async throws -> Deposit?
    func fetchAll() async throws -> [Deposit]
    func delete(quoteId: String) async throws
}

public actor InMemoryDepositRepository: DepositRepository {
    private var store: [String: Deposit] = [:]
    public init() {}
    public func save(_ deposit: Deposit) async throws { store[deposit.quoteId] = deposit }
    public func fetch(quoteId: String) async throws -> Deposit? { store[quoteId] }
    public func fetchAll() async throws -> [Deposit] { Array(store.values) }
    public func delete(quoteId: String) async throws { store[quoteId] = nil }
}

/// Disk-backed deposits: one JSON file, written atomically with complete file
/// protection on iOS.
///
/// Unlike the older file repositories, this one fails CLOSED. A file that exists
/// but cannot be read or decoded is not treated as "no deposits" — every call
/// throws instead, and the file is left untouched. Treating it as empty would let
/// the next save overwrite the only record of a paid invoice. Write failures are
/// reported to the caller too, so an invoice is never shown for a deposit that
/// was not saved.
public actor FileDepositRepository: DepositRepository {
    private let url: URL
    private let gate: StorageGate
    private var store: [String: Deposit] = [:]
    /// Why the deposits file could not be loaded, or nil.
    public nonisolated let loadFailure: String?

    public init(url: URL, gate: StorageGate = StorageGate()) {
        self.url = url
        self.gate = gate
        do {
            let data = try Data(contentsOf: url)
            let deposits = try Self.decoder.decode([Deposit].self, from: data)
            store = Dictionary(deposits.map { ($0.quoteId, $0) }, uniquingKeysWith: { _, latest in latest })
            loadFailure = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            loadFailure = nil   // first run: nothing saved yet
        } catch {
            loadFailure = error.localizedDescription
        }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    private func requireLoaded() throws {
        if let loadFailure {
            throw CashuError.storage("The deposits file could not be read (\(loadFailure)). It has been left untouched.")
        }
    }

    public func save(_ deposit: Deposit) async throws {
        try requireLoaded()
        let previous = store[deposit.quoteId]
        store[deposit.quoteId] = deposit
        do {
            try persist()
        } catch {
            store[deposit.quoteId] = previous   // keep memory and disk in step
            throw error
        }
    }

    public func fetch(quoteId: String) async throws -> Deposit? {
        try requireLoaded()
        return store[quoteId]
    }

    public func fetchAll() async throws -> [Deposit] {
        try requireLoaded()
        return Array(store.values)
    }

    public func delete(quoteId: String) async throws {
        try requireLoaded()
        guard let previous = store.removeValue(forKey: quoteId) else { return }
        do {
            try persist()
        } catch {
            store[quoteId] = previous
            throw error
        }
    }

    private func persist() throws {
        let data = try Self.encoder.encode(store.values.sorted { $0.createdAt < $1.createdAt })
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try gate.write { try data.write(to: url, options: options) }
    }
}
