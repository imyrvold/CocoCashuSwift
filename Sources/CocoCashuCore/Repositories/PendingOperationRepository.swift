import Foundation

/// Storage for notes of requests whose reply has not been dealt with yet.
public protocol PendingOperationRepository: Sendable {
    func save(_ operation: PendingOperation) async throws
    func fetchAll() async throws -> [PendingOperation]
    func delete(id: UUID) async throws
}

public actor InMemoryPendingOperationRepository: PendingOperationRepository {
    private var store: [UUID: PendingOperation] = [:]
    public init() {}
    public func save(_ operation: PendingOperation) async throws { store[operation.id] = operation }
    public func fetchAll() async throws -> [PendingOperation] { Array(store.values) }
    public func delete(id: UUID) async throws { store[id] = nil }
}

/// Disk-backed notes: one JSON file, written atomically.
///
/// Unlike the proofs, counters, deposits and token files, this one does NOT stop
/// the wallet when it cannot be read: it starts empty instead. The notes are a
/// shortcut, not the only record — everything they point at can still be found
/// by a restore scan from the seed — so an unreadable file must not lock the
/// user out of their wallet.
public actor FilePendingOperationRepository: PendingOperationRepository {
    private let url: URL
    private let gate: StorageGate
    private var store: [UUID: PendingOperation] = [:]

    public init(url: URL, gate: StorageGate = StorageGate()) {
        self.url = url
        self.gate = gate
        if let data = try? Data(contentsOf: url),
           let operations = try? Self.decoder.decode([PendingOperation].self, from: data) {
            store = Dictionary(operations.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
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

    public func save(_ operation: PendingOperation) async throws {
        let previous = store[operation.id]
        store[operation.id] = operation
        do {
            try persist()
        } catch {
            store[operation.id] = previous
            throw error
        }
    }

    public func fetchAll() async throws -> [PendingOperation] { Array(store.values) }

    public func delete(id: UUID) async throws {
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
