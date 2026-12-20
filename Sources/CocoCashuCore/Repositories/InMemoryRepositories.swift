// InMemoryRepositories.swift
import Foundation

/// In-memory proof repository (tests, previews). Production wallets should use
/// `FileProofRepository` so balances survive relaunch. All bookkeeping lives in
/// the shared `ProofStore` so the two repositories cannot diverge.
public actor InMemoryProofRepository: ProofRepository {
    private var store = ProofStore()

    public init() {}

    public func insert(_ proof: Proof) async throws { store.insert(proof) }
    public func insertMany(_ proofs: [Proof]) async throws { store.insertMany(proofs) }

    public func fetchUnspent(mint: MintURL?) async throws -> [Proof] {
        store.expireReservations(now: Date())
        return store.proofs(state: .unspent, mint: mint)
    }
    public func fetchPending(mint: MintURL?) async throws -> [Proof] {
        store.expireReservations(now: Date())
        return store.proofs(state: .pending, mint: mint)
    }
    public func fetchReserved(mint: MintURL?) async throws -> [Proof] { store.proofs(state: .reserved, mint: mint) }

    public func reserve(amount: Int64, mint: MintURL, until: Date) async throws -> [Proof] {
        store.expireReservations(now: Date())
        return try store.reserve(amount: amount, mint: mint, until: until)
    }
    public func updateState(ids: [ProofId], to state: ProofState) async throws { store.updateState(ids: ids, to: state) }
    public func delete(ids: [ProofId]) async throws { store.delete(ids: ids) }
}

/// Disk-backed proof repository: the single source of truth for stored money.
/// Loads on init and persists after every mutation, atomically and with complete
/// file protection on iOS.
///
/// Two rules protect against silent loss:
///
/// - **Fails closed on load.** Only "no file yet" means an empty wallet. A file
///   that exists but cannot be read or decoded leaves `loadFailure` set, makes
///   every call throw, and is never written to. Treating it as empty (the old
///   behaviour) showed a zero balance and let the next save overwrite every
///   stored proof.
/// - **Write errors are reported.** A failed save throws. The in-memory state is
///   kept, because it is the truth about what happened (a proof the mint has
///   spent stays spent in memory), and every later mutation writes the whole
///   store again, so a transient failure heals itself.
public actor FileProofRepository: ProofRepository {
    private let url: URL
    private let gate: StorageGate
    private var store: ProofStore
    /// Why the proofs file could not be loaded, or nil if it loaded (or does not
    /// exist yet). Check this at startup and stop: the wallet must not run on an
    /// unreadable store.
    public nonisolated let loadFailure: String?
    /// True when the last write failed and memory is ahead of disk.
    public private(set) var hasUnsavedChanges = false

    public init(url: URL, gate: StorageGate = StorageGate()) {
        self.url = url
        self.gate = gate
        do {
            self.store = try Self.load(from: url)
            self.loadFailure = nil
        } catch {
            self.store = ProofStore()
            self.loadFailure = error.localizedDescription
        }
    }

    // MARK: Loading & migration

    private static func load(from url: URL) throws -> ProofStore {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ProofStore()   // first run
        }
        // Current format: an array of Proof.
        do {
            return ProofStore(recover(try JSONDecoder().decode([Proof].self, from: data)))
        } catch let currentFormatError {
            // Legacy format written by the app's StoredProof/WalletStoredProof.
            // Decode and convert so an upgrading user's balance is preserved (the
            // two JSON shapes are mutually exclusive, so this only triggers on
            // real old files).
            if let legacy = try? JSONDecoder().decode([LegacyStoredProof].self, from: data) {
                return ProofStore(recover(legacy.compactMap { $0.toProof() }))
            }
            throw currentFormatError
        }
    }

    /// A proof persisted as `.reserved` belonged to an operation the app died
    /// mid-way through; its outcome is unknown, so load it as `.pending` for
    /// NUT-07 reconciliation rather than treating it as spendable.
    private static func recover(_ proofs: [Proof]) -> [Proof] {
        proofs.map { p in
            guard p.state == .reserved else { return p }
            var c = p
            c.state = .pending
            c.reservedUntil = nil
            return c
        }
    }

    private func requireLoaded() throws {
        if let loadFailure {
            throw CashuError.storage("The stored proofs could not be read (\(loadFailure)). The file has been left untouched.")
        }
    }

    // MARK: Persistence

    private func persist() throws {
        do {
            let data = try JSONEncoder().encode(store.persistable)
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtection)
            #endif
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try gate.write { try data.write(to: url, options: options) }
            hasUnsavedChanges = false
        } catch {
            hasUnsavedChanges = true
            throw CashuError.storage("The wallet could not be saved (\(error.localizedDescription)).")
        }
    }

    /// Write the current state to disk. Use to retry after a failed save.
    public func flush() async throws {
        try requireLoaded()
        try persist()
    }

    // MARK: ProofRepository

    public func insert(_ proof: Proof) async throws {
        try requireLoaded()
        store.insert(proof)
        try persist()
    }

    public func insertMany(_ proofs: [Proof]) async throws {
        try requireLoaded()
        store.insertMany(proofs)
        try persist()
    }

    public func fetchUnspent(mint: MintURL?) async throws -> [Proof] {
        try requireLoaded()
        if store.expireReservations(now: Date()) { try? persist() }
        return store.proofs(state: .unspent, mint: mint)
    }

    public func fetchPending(mint: MintURL?) async throws -> [Proof] {
        try requireLoaded()
        if store.expireReservations(now: Date()) { try? persist() }
        return store.proofs(state: .pending, mint: mint)
    }

    public func fetchReserved(mint: MintURL?) async throws -> [Proof] {
        try requireLoaded()
        return store.proofs(state: .reserved, mint: mint)
    }

    public func reserve(amount: Int64, mint: MintURL, until: Date) async throws -> [Proof] {
        try requireLoaded()
        store.expireReservations(now: Date())
        let reserved = try store.reserve(amount: amount, mint: mint, until: until)
        // The reservation must be on disk before the proofs are submitted: if the
        // app dies mid-operation they reload as `pending` and get reconciled. If
        // it cannot be saved, give the proofs back and refuse the operation.
        do {
            try persist()
        } catch {
            store.updateState(ids: reserved.map(\.id), to: .unspent)
            throw error
        }
        return reserved
    }

    public func updateState(ids: [ProofId], to state: ProofState) async throws {
        try requireLoaded()
        store.updateState(ids: ids, to: state)
        try persist()
    }

    public func delete(ids: [ProofId]) async throws {
        try requireLoaded()
        store.delete(ids: ids)
        try persist()
    }
}

/// Legacy on-disk proof shape written by earlier app builds (CashuBootstrap's
/// `StoredProof` / ObservableWallet's `WalletStoredProof`). Kept only to migrate
/// existing wallets to the `[Proof]` format on first launch of a new build.
struct LegacyStoredProof: Decodable {
    let amount: Int64
    let mint: String
    let secretBase64: String
    let C: String
    let keysetId: String
    var state: ProofState?

    func toProof() -> Proof? {
        guard let mintURL = URL(string: mint), let secret = Data(base64Encoded: secretBase64) else { return nil }
        return Proof(amount: amount, mint: mintURL, secret: secret, C: C, keysetId: keysetId, state: state ?? .unspent)
    }
}

public actor InMemoryMintRepository: MintRepository {
  private var store: [String: Mint] = [:]
  public init() {}
  public func upsert(_ mint: Mint) async throws { store[mint.id] = mint }
  public func fetchAll() async throws -> [Mint] { Array(store.values) }
  public func fetch(by url: MintURL) async throws -> Mint? { store[url.absoluteString] }
  public func remove(_ url: MintURL) async throws { store[url.absoluteString] = nil }
}

/// Disk-backed mint registry: remembers every mint the wallet has interacted
/// with, so multi-mint features (scan-all, reconcile-all, balance breakdown)
/// don't depend on proofs happening to exist at a mint right now. Same
/// persistence guarantees as the other file repositories.
public actor FileMintRepository: MintRepository {
  private let url: URL
  private let gate: StorageGate
  private var store: [String: Mint]

  public init(url: URL, gate: StorageGate = StorageGate()) {
    self.url = url
    self.gate = gate
    if let data = try? Data(contentsOf: url),
       let mints = try? JSONDecoder().decode([Mint].self, from: data) {
      self.store = Dictionary(mints.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    } else {
      self.store = [:]
    }
  }

  public func upsert(_ mint: Mint) async throws {
    store[mint.id] = mint
    persist()
  }
  public func fetchAll() async throws -> [Mint] { Array(store.values) }
  public func fetch(by url: MintURL) async throws -> Mint? { store[url.absoluteString] }
  public func remove(_ url: MintURL) async throws {
    store[url.absoluteString] = nil
    persist()
  }

  private func persist() {
    guard let data = try? JSONEncoder().encode(Array(store.values)) else { return }
    var options: Data.WritingOptions = [.atomic]
    #if os(iOS)
    options.insert(.completeFileProtection)
    #endif
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? gate.write { try data.write(to: url, options: options) }
  }
}

public actor InMemoryQuoteRepository: QuoteRepository {
  private var store: [QuoteId: Quote] = [:]
  public init() {}
  public func insert(_ q: Quote) async throws { store[q.id] = q }
  public func update(_ q: Quote) async throws { store[q.id] = q }
  public func fetch(id: QuoteId) async throws -> Quote? { store[id] }
  public func fetchPending(mint: MintURL?) async throws -> [Quote] {
    store.values.filter { $0.status == .pending && (mint == nil || $0.mint == mint!) }
  }
}

/// In-memory NUT-13 counter — **for tests only**. It resets to 0 every launch, so
/// using it in production GUARANTEES derivation-index reuse (same secret + blinding
/// factor derived twice → the mint rejects the duplicate, or funds become
/// ambiguous). Production code must use `FileCounterRepository`.
public actor InMemoryCounterRepository: CounterRepository {
  private var counters: [String: Int64] = [:]
  public init() {}
  public func current(key: String) async throws -> Int64 { counters[key] ?? 0 }
  public func reserve(key: String, count: Int) async throws -> Int64 {
    let start = counters[key] ?? 0
    counters[key] = start + Int64(count)
    return start
  }
  public func advance(key: String, to minimum: Int64) async throws {
    counters[key] = max(counters[key] ?? 0, minimum)
  }
}

/// Disk-backed counter repository that persists derivation indices atomically.
/// Use this in production so NUT-13 indices survive app restarts and are never reused.
///
/// Fails closed on load: only "no file yet" means counters start at zero. If the
/// file exists but cannot be read, `loadFailure` is set, every call throws and
/// the file is not written. Starting from zero instead (the old behaviour) would
/// re-derive secrets the mint has already signed.
public actor FileCounterRepository: CounterRepository {
  private let url: URL
  private let gate: StorageGate
  private var counters: [String: Int64]
  /// Why the counters file could not be loaded, or nil.
  public nonisolated let loadFailure: String?

  public init(url: URL, gate: StorageGate = StorageGate()) {
    self.url = url
    self.gate = gate
    do {
      let data = try Data(contentsOf: url)
      self.counters = try JSONDecoder().decode([String: Int64].self, from: data)
      self.loadFailure = nil
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      self.counters = [:]
      self.loadFailure = nil
    } catch {
      self.counters = [:]
      self.loadFailure = error.localizedDescription
    }
  }

  private func requireLoaded() throws {
    if let loadFailure {
      throw CashuError.storage("The derivation counters could not be read (\(loadFailure)). The file has been left untouched.")
    }
  }

  public func current(key: String) async throws -> Int64 {
    try requireLoaded()
    return counters[key] ?? 0
  }

  public func reserve(key: String, count: Int) async throws -> Int64 {
    try requireLoaded()
    let start = counters[key] ?? 0
    counters[key] = start + Int64(count)
    // If this throws, the indices stay consumed in memory and the caller never
    // uses them: burning indices is harmless, reusing them is not.
    try persist()
    return start
  }

  public func advance(key: String, to minimum: Int64) async throws {
    try requireLoaded()
    let current = counters[key] ?? 0
    guard minimum > current else { return }
    counters[key] = minimum
    try persist()
  }

  private func persist() throws {
    let data = try JSONEncoder().encode(counters)
    var options: Data.WritingOptions = [.atomic]
    #if os(iOS)
    options.insert(.completeFileProtection)
    #endif
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try gate.write { try data.write(to: url, options: options) }
  }
}
