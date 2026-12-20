import Foundation
import CocoCashuCore

/// Assembles a complete, production-configured wallet. The host app supplies
/// only the two genuinely app-level choices — the default mint and where to
/// store wallet files — and gets back a ready `ObservableWallet`: disk-backed
/// repositories, seed loaded from (or created in) the Keychain, blinding engine,
/// launch-time NUT-07 reconciliation across all mints.
public enum CashuWalletFactory {

    /// Throws when the wallet cannot be opened safely: the SEED could not be
    /// established (keychain unreadable, entropy failure), or a wallet file
    /// exists but is unreadable (`WalletStorageError`). Callers must fail closed
    /// — show the error and let the user retry — never proceed with a new seed
    /// or an empty store.
    @MainActor
    public static func makeWallet(
        defaultMint: URL,
        storage: WalletStorage = .standard()
    ) async throws -> ObservableWallet {
        // 1. Disk-backed repositories in the shared wallet directory.
        // One gate for all of them, so the wallet can be closed as a whole.
        let gate = StorageGate()
        let proofRepo = FileProofRepository(url: storage.proofsURL, gate: gate)
        let mintRepo = FileMintRepository(url: storage.mintsURL, gate: gate)
        // Lightning deposits survive restarts: a paid invoice can only be claimed
        // with its quote ID, so the record must outlive the process.
        let depositRepo = FileDepositRepository(url: storage.depositsURL, gate: gate)
        // A created token is the only handle on its money until it is handed
        // over, so it is kept on disk until then.
        let outgoingRepo = FileOutgoingTokenRepository(url: storage.outgoingTokensURL, gate: gate)
        // Persistent NUT-13 derivation counter: survives restarts so
        // deterministic secrets are never reused and minted proofs stay
        // restorable from the seed.
        let counterRepo = FileCounterRepository(url: storage.countersURL, gate: gate)

        // Stop here if any of them could not be read. Carrying on would show an
        // empty wallet and overwrite the proofs, or restart the counters at zero
        // and re-derive secrets the mints have already signed.
        if let reason = proofRepo.loadFailure {
            throw WalletStorageError.unreadable(file: storage.proofsURL, reason: reason)
        }
        if let reason = counterRepo.loadFailure {
            throw WalletStorageError.unreadable(file: storage.countersURL, reason: reason)
        }
        if let reason = depositRepo.loadFailure {
            throw WalletStorageError.unreadable(file: storage.depositsURL, reason: reason)
        }
        if let reason = outgoingRepo.loadFailure {
            throw WalletStorageError.unreadable(file: storage.outgoingTokensURL, reason: reason)
        }

        let api = RealMintAPI(baseURL: defaultMint)

        // 2. Seed: retrieveFromKeychain returns nil ONLY on a positive "no item
        // exists"; any other keychain failure throws through to the caller —
        // generating a new seed on a transient keychain error would overwrite
        // and permanently destroy the real one.
        let seedData: Data
        if let phrase = try SeedManager.shared.retrieveFromKeychain() {
            seedData = try SeedManager.shared.seed(from: phrase)
        } else {
            let newPhrase = try SeedManager.shared.generateNewMnemonic()
            try SeedManager.shared.saveToKeychain(phrase: newPhrase)
            seedData = try SeedManager.shared.seed(from: newPhrase)
        }

        // 3. Blinding engine bound to the seed and the persistent counter.
        let engine = CocoBlindingEngine(
            seed: seedData, counterRepo: counterRepo,
            fetchKeyset: { mintURL in try await RealMintAPI(baseURL: mintURL).fetchKeyset() },
            fetchKeysetById: { mintURL, id in try await RealMintAPI(baseURL: mintURL).fetchKeyset(mint: mintURL, id: id) }
        )

        // 4. Manager + observable wallet.
        let manager = CashuManager(
            proofRepo: proofRepo,
            mintRepo: mintRepo,
            counterRepo: counterRepo,
            api: api,
            blinding: engine,
            historyURL: storage.historyURL,
            depositRepo: depositRepo,
            outgoingRepo: outgoingRepo,
            operationRepo: FilePendingOperationRepository(url: storage.pendingOperationsURL, gate: gate),
            storageGate: gate
        )
        let wallet = ObservableWallet(manager: manager)
        await wallet.refreshAll()

        // 5. Register the default mint, then reconcile any proofs left
        // `.pending` by a prior ambiguous failure or app kill (NUT-07) at every
        // mint that holds them. Best-effort: unreachable mints leave their
        // proofs pending for a later pass.
        await manager.registerMint(defaultMint)

        // A damaged proofs or counters file was set aside: rebuild from the seed
        // before anything else derives a secret. The marker is removed only when
        // every mint was scanned, so an unreachable mint is retried next launch.
        if storage.needsScan {
            let outcomes = await manager.scanAllMints()
            if outcomes.allSatisfy({ $0.errorDescription == nil }) { storage.clearNeedsScan() }
        }

        await manager.reconcileAllPending()
        // Finish any deposit whose invoice was paid while the app was closed.
        await manager.deposits.resumeAll()
        await wallet.refreshAll()

        return wallet
    }
}
