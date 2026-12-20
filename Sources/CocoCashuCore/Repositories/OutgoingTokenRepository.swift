import Foundation

/// Storage for tokens created but not yet marked as shared. `save` must be
/// durable before it returns.
public protocol OutgoingTokenRepository: Sendable {
    func save(_ token: OutgoingToken) async throws
    func fetchAll() async throws -> [OutgoingToken]
    func delete(id: UUID) async throws
}

public actor InMemoryOutgoingTokenRepository: OutgoingTokenRepository {
    private var store: [UUID: OutgoingToken] = [:]
    public init() {}
    public func save(_ token: OutgoingToken) async throws { store[token.id] = token }
    public func fetchAll() async throws -> [OutgoingToken] { Array(store.values) }
    public func delete(id: UUID) async throws { store[id] = nil }
}

/// Disk-backed outgoing tokens: one JSON file, written atomically with complete
/// file protection on iOS (the tokens in it are spendable by anyone who reads
/// them).
///
/// Fails CLOSED, like the deposits file: a file that exists but cannot be read is
/// not treated as "no tokens" — every call throws and the file is left untouched,
/// because the next save would otherwise overwrite the only copy of a token.
public actor FileOutgoingTokenRepository: OutgoingTokenRepository {
    private let url: URL
    private let gate: StorageGate
    private var store: [UUID: OutgoingToken] = [:]
    /// Why the file could not be loaded, or nil.
    public nonisolated let loadFailure: String?

    public init(url: URL, gate: StorageGate = StorageGate()) {
        self.url = url
        self.gate = gate
        do {
            let data = try Data(contentsOf: url)
            let tokens = try Self.decoder.decode([OutgoingToken].self, from: data)
            store = Dictionary(tokens.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            loadFailure = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            loadFailure = nil   // nothing saved yet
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
            throw CashuError.storage("The file of unshared tokens could not be read (\(loadFailure)). It has been left untouched.")
        }
    }

    public func save(_ token: OutgoingToken) async throws {
        try requireLoaded()
        let previous = store[token.id]
        store[token.id] = token
        do {
            try persist()
        } catch {
            store[token.id] = previous   // keep memory and disk in step
            throw error
        }
    }

    public func fetchAll() async throws -> [OutgoingToken] {
        try requireLoaded()
        return Array(store.values)
    }

    public func delete(id: UUID) async throws {
        try requireLoaded()
        guard let previous = store.removeValue(forKey: id) else { return }
        do {
            try persist()
        } catch {
            store[id] = previous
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
