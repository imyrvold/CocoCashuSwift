// CashuManager.swift
import Foundation

public final class CashuManager: @unchecked Sendable {
  public let events: EventBus
  public let proofService: ProofService
  public let mintService: MintService
  /// Lightning deposits: invoices saved to disk and turned into ecash once paid.
  public let deposits: DepositService
  public let blinding: BlindingEngine
  public let counterRepo: CounterRepository
  public let mintRepo: MintRepository
  public let history: HistoryService
  /// Shared by this wallet's file repositories; see `close()`.
  public let storageGate: StorageGate

  public init(
    proofRepo: ProofRepository,
    mintRepo: MintRepository,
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
      mintService = MintService(mints: mintRepo, proofs: ps, events: events, api: api, blinding: blinding, history: history, outgoing: outgoingRepo, operations: operationRepo)
    deposits = DepositService(repo: depositRepo, api: api, blinding: blinding, proofs: ps, mints: mintRepo, history: history, events: events)
  }

  /// Stop this wallet writing to its files, for good. Call before the files
  /// are reset or handed to a new wallet. Returns once no write is in
  /// progress. Work still in flight fails with a storage error instead of
  /// saving; nothing it holds can reach the disk afterwards.
  public func close() {
    storageGate.close()
  }

}
