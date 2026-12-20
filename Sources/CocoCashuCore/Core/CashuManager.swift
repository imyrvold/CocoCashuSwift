// CashuManager.swift
import Foundation

// Sendable weak box to avoid capturing `self` in Sendable closures
private final class WeakManagerBox: @unchecked Sendable {
  weak var value: CashuManager?
  init(_ value: CashuManager?) { self.value = value }
}

public final class CashuManager: @unchecked Sendable {
  public let events: EventBus
  public let proofService: ProofService
  public let quoteService: QuoteService
  public let mintService: MintService
  /// Lightning deposits: invoices saved to disk and turned into ecash once paid.
  public let deposits: DepositService
  public let blinding: BlindingEngine
  public let counterRepo: CounterRepository
  public let mintRepo: MintRepository
  private var plugins: [CashuPlugin] = []
  public let history: HistoryService
  /// Shared by this wallet's file repositories; see `close()`.
  public let storageGate: StorageGate

  public init(
    proofRepo: ProofRepository,
    mintRepo: MintRepository,
    quoteRepo: QuoteRepository,
    counterRepo: CounterRepository,
    api: MintAPI,
    blinding: BlindingEngine,
    historyURL: URL? = nil,
    depositRepo: DepositRepository = InMemoryDepositRepository(),
    outgoingRepo: OutgoingTokenRepository = InMemoryOutgoingTokenRepository(),
    operationRepo: PendingOperationRepository = InMemoryPendingOperationRepository(),
    storageGate: StorageGate = StorageGate()
  ) {
    events = EventBus()
    self.storageGate = storageGate
    history = HistoryService(events: events, fileURL: historyURL, gate: storageGate)
    self.blinding = blinding
    self.counterRepo = counterRepo
    self.mintRepo = mintRepo
    let ps = ProofService(proofs: proofRepo, events: events)
    proofService = ps
    quoteService = QuoteService(quotes: quoteRepo, events: events)
      mintService = MintService(mints: mintRepo, proofs: ps, events: events, api: api, blinding: blinding, history: history, outgoing: outgoingRepo, operations: operationRepo)
    deposits = DepositService(repo: depositRepo, api: api, blinding: blinding, proofs: ps, mints: mintRepo, history: history, events: events)
  }

  public func use(_ plugin: CashuPlugin) async {
    self.plugins.append(plugin)
    await plugin.onManagerReady(manager: self)

    let box = WeakManagerBox(self)
    events.subscribe { evt in
      Task {
        if let plugins = box.value?.plugins {
          for plugin in plugins {
            await plugin.onEvent(evt)
          }
        }
      }
    }
  }

  /// Stop this wallet writing to its files, for good. Call before the files
  /// are reset or handed to a new wallet. Returns once no write is in
  /// progress. Work still in flight fails with a storage error instead of
  /// saving; nothing it holds can reach the disk afterwards.
  public func close() {
    storageGate.close()
  }

  public func dispose() {
    self.plugins.removeAll()
    // nothing else to tear down for now
  }

  /// Create an ecash token for `amount` from `mint`. A thin wrapper over
  /// `MintService.createToken`, which selects and reserves its own inputs and
  /// handles a lost or refused swap safely. (The previous implementation here
  /// released the inputs on ANY error, including ones where the mint had already
  /// spent them.)
  public func send(amount: Int64, mint: MintURL, tokenVersion: TokenVersion = .v3) async throws -> String {
    try await mintService.createToken(amount: amount, from: mint, tokenVersion: tokenVersion)
  }
}
