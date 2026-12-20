import XCTest
@testable import CocoCashuCore

/// A wallet wired to a `FakeMint`, with in-memory storage unless told otherwise.
struct TestWallet {
    let mint: FakeMint
    let manager: CashuManager
    let counter: CounterRepository
    let url = URL(string: "https://fake.mint")!

    func unspent() async throws -> [Proof] { try await manager.proofService.getUnspent(mint: url) }
    func balance() async throws -> Int64 { try await unspent().map(\.amount).reduce(0, +) }
    func pending() async throws -> [Proof] { try await manager.proofService.pendingProofs(mint: url) }
    func reserved() async throws -> [Proof] { try await manager.proofService.reservedProofs(mint: url) }

    /// Deposit `amount` through the real blind → sign → unblind path. `parts`
    /// forces specific denominations (default: the binary split of `amount`).
    func fund(_ amount: Int64, parts: [Int64]? = nil) async throws {
        let quote = try await mint.requestMintQuote(mint: url, amount: amount)
        await mint.payMintQuote(quote.quoteId!)
        let split: [Int64]
        if let parts { split = parts } else { split = try await manager.blinding.planOutputs(amount: amount, mint: url) }
        let outputs = try await manager.blinding.blind(parts: split, mint: url)
        let signatures = try await mint.requestTokens(quoteId: quote.quoteId!, blindedMessages: outputs, mint: url)
        let proofs = try await manager.blinding.unblind(signatures: signatures, for: outputs, mint: url)
        XCTAssertEqual(proofs.count, split.count)
        try await manager.proofService.addNew(proofs)
    }
}

extension XCTestCase {
    /// A wallet on `mint` (a fresh one by default).
    ///
    /// Passing the same `seedByte` and `mint` with new repositories models
    /// restoring the seed on another device. Passing the same `counter` and
    /// `depositRepo` as an earlier wallet models restarting the app: the things
    /// that are on disk carry over, everything in memory is new.
    func makeWallet(mint: FakeMint? = nil, seedByte: UInt8 = 7,
                    counter: CounterRepository? = nil,
                    proofRepo: ProofRepository? = nil,
                    depositRepo: DepositRepository? = nil,
                    outgoingRepo: OutgoingTokenRepository? = nil,
                    operationRepo: PendingOperationRepository? = nil) throws -> TestWallet {
        let fake = try mint ?? FakeMint()
        let counterRepo = counter ?? InMemoryCounterRepository()
        let engine = CocoBlindingEngine(seed: Data(repeating: seedByte, count: 64), counterRepo: counterRepo) { url in
            try await fake.fetchKeyset(mint: url)
        }
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-history-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: historyURL) }
        let manager = CashuManager(
            proofRepo: proofRepo ?? InMemoryProofRepository(),
            mintRepo: InMemoryMintRepository(),
            quoteRepo: InMemoryQuoteRepository(),
            counterRepo: counterRepo,
            api: fake,
            blinding: engine,
            historyURL: historyURL,
            depositRepo: depositRepo ?? InMemoryDepositRepository(),
            outgoingRepo: outgoingRepo ?? InMemoryOutgoingTokenRepository(),
            operationRepo: operationRepo ?? InMemoryPendingOperationRepository()
        )
        return TestWallet(mint: fake, manager: manager, counter: counterRepo)
    }

    func assertThrows<T>(_ body: @autoclosure () async throws -> T,
                         file: StaticString = #filePath, line: UInt = #line,
                         _ check: (Error) -> Void) async {
        do {
            _ = try await body()
            XCTFail("expected an error", file: file, line: line)
        } catch {
            check(error)
        }
    }
}
