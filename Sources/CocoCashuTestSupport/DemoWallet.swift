#if DEBUG
import Foundation
import CocoCashuCore

/// A complete wallet that lives in memory and talks to a `FakeMint`: no
/// Keychain, no files except a throwaway history file, no network. For an
/// app's UI tests, where a real seed and live mints have no place.
public enum DemoWallet {
    public static let mintURL = URL(string: "https://fake.mint")!

    /// A wallet holding `funded` sats at `mintURL`. Deposit invoices at the fake
    /// mint count as paid at once, and Lightning payments settle with a fee of
    /// 1 sat out of a reserve of 2.
    public static func make(funded: Int64 = 1000) async throws -> (manager: CashuManager, mint: FakeMint) {
        let mint = try FakeMint()
        await mint.setAutoPay(true)
        await mint.setMeltOutcome(.paid(actualFee: 1))

        let counters = InMemoryCounterRepository()
        let engine = CocoBlindingEngine(
            seed: Data(repeating: 42, count: 64), counterRepo: counters,
            fetchKeyset: { url in try await mint.fetchKeyset(mint: url) },
            fetchKeysetById: { url, id in try await mint.fetchKeyset(mint: url, id: id) })
        let history = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-wallet-history-\(UUID().uuidString).json")
        let manager = CashuManager(
            proofRepo: InMemoryProofRepository(),
            mintRepo: InMemoryMintRepository(),
            counterRepo: counters,
            api: mint,
            blinding: engine,
            historyURL: history)
        await manager.registerMint(mintURL)

        if funded > 0 {
            let deposit = try await manager.deposits.create(amount: funded, mint: mintURL)
            _ = try await manager.deposits.checkAndMint(quoteId: deposit.quoteId)
        }
        return (manager, mint)
    }
}
#endif
