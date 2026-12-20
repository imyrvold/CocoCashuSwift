// RepositoryInterfaces.swift
import Foundation

public protocol ProofRepository: Sendable {
  func insert(_ proof: Proof) async throws
  func insertMany(_ proofs: [Proof]) async throws
  func fetchUnspent(mint: MintURL?) async throws -> [Proof]
  func fetchPending(mint: MintURL?) async throws -> [Proof]
  func fetchReserved(mint: MintURL?) async throws -> [Proof]
  /// Move proofs to `state` where the state rules allow it (see `ProofStore`):
  /// a spent proof never changes, and only reserved or pending proofs can be
  /// released to unspent. Proofs the rules exclude are left as they are.
  func updateState(ids: [ProofId], to state: ProofState) async throws
  /// Select unspent proofs at `mint` covering `amount` and mark them reserved in
  /// ONE step, so two concurrent operations can never be handed the same proof.
  /// Throws `CashuError.insufficientFunds` when the unspent proofs fall short.
  func reserve(amount: Int64, mint: MintURL, until: Date) async throws -> [Proof]
  func delete(ids: [ProofId]) async throws
}

public protocol MintRepository: Sendable {
  func upsert(_ mint: Mint) async throws
  func fetchAll() async throws -> [Mint]
  func fetch(by url: MintURL) async throws -> Mint?
  func remove(_ url: MintURL) async throws
}

public protocol QuoteRepository: Sendable {
  func insert(_ q: Quote) async throws
  func update(_ q: Quote) async throws
  func fetch(id: QuoteId) async throws -> Quote?
  func fetchPending(mint: MintURL?) async throws -> [Quote]
}

/// Tracks the NUT-13 deterministic-secret derivation index per keyset scope.
/// Indices start at 0 and must NEVER be reused, otherwise the same secret is
/// derived twice and the mint rejects the duplicate (or funds become ambiguous).
/// Implementations must persist the advance durably before returning from `reserve`.
public protocol CounterRepository: Sendable {
  /// The next unused derivation index for a scope (0 if the scope is new).
  func current(key: String) async throws -> Int64
  /// Atomically reserve `count` consecutive indices and return the first one,
  /// persisting the advance before returning.
  func reserve(key: String, count: Int) async throws -> Int64
  /// Fast-forward the counter to at least `minimum` (a no-op if it is already
  /// there or beyond — this can only move the counter FORWARD, never back).
  /// Called after a seed restore so the next derivation lands past every index
  /// the mint has already signed; without this, a restored wallet re-derives
  /// index 0 and reuses secrets. Must persist before returning.
  func advance(key: String, to minimum: Int64) async throws
}
