import XCTest
@testable import CocoCashuCore

/// End-to-end tests of the paths that move money — send, pay, restore — run
/// against `FakeMint`, with the failures that matter injected: the mint
/// unreachable, the mint refusing, and the mint executing while the reply is lost.
final class MoneyFlowTests: XCTestCase {

    // MARK: Harness

    private struct TestWallet {
        let mint: FakeMint
        let manager: CashuManager
        let counter: InMemoryCounterRepository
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

    /// A wallet on `mint` (a fresh one by default). Passing the same `seedByte` and
    /// `mint` with new repositories models restoring the seed on another device.
    private func makeWallet(mint: FakeMint? = nil, seedByte: UInt8 = 7) throws -> TestWallet {
        let fake = try mint ?? FakeMint()
        let counter = InMemoryCounterRepository()
        let engine = CocoBlindingEngine(seed: Data(repeating: seedByte, count: 64), counterRepo: counter) { url in
            try await fake.fetchKeyset(mint: url)
        }
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-history-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: historyURL) }
        let manager = CashuManager(
            proofRepo: InMemoryProofRepository(),
            mintRepo: InMemoryMintRepository(),
            quoteRepo: InMemoryQuoteRepository(),
            counterRepo: counter,
            api: fake,
            blinding: engine,
            historyURL: historyURL
        )
        return TestWallet(mint: fake, manager: manager, counter: counter)
    }

    /// Decode a V4 token back into proofs so the mint can be asked about them.
    private func proofs(inToken token: String, wallet: TestWallet) throws -> [Proof] {
        try TokenV4Helper.deserialize(token).proofs.map {
            Proof(amount: $0.amount, mint: wallet.url, secret: Data($0.secret.utf8), C: $0.C, keysetId: $0.keysetId)
        }
    }

    private func assertThrows<T>(_ body: @autoclosure () async throws -> T,
                                 file: StaticString = #filePath, line: UInt = #line,
                                 _ check: (Error) -> Void) async {
        do {
            _ = try await body()
            XCTFail("expected an error", file: file, line: line)
        } catch {
            check(error)
        }
    }

    // MARK: Send (createToken)

    func testSendProducesSpendableTokenAndKeepsChange() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)

        let token = try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)

        let tokenProofs = try proofs(inToken: token, wallet: wallet)
        XCTAssertEqual(tokenProofs.map(\.amount).reduce(0, +), 10)
        for proof in tokenProofs {
            let spendable = await wallet.mint.isSpendable(proof)
            XCTAssertTrue(spendable, "the recipient must be able to redeem every proof in the token")
        }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 54)
        let pending = try await wallet.pending()
        let reserved = try await wallet.reserved()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(reserved.isEmpty)
    }

    /// The old Send path submitted every proof the wallet held. A send must only
    /// put at risk (and pay input fees on) the proofs it needs.
    func testSendSubmitsOnlyTheInputsItNeeds() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64, parts: [32, 16, 8, 4, 2, 1, 1])

        _ = try await wallet.manager.mintService.createToken(amount: 3, from: wallet.url, tokenVersion: .v4)

        let submitted = await wallet.mint.lastSwapInputCount
        XCTAssertEqual(submitted, 1, "one 32-sat proof covers a 3-sat send")
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 61)
    }

    /// THE fund-safety case: the mint executes the swap but the reply never
    /// arrives. The inputs are spent at the mint, so they must not stay spendable
    /// locally; reconciliation finalises them, and a seed scan recovers the outputs.
    func testSendWithLostReplyParksInputsThenRecovers() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64, parts: [32, 16, 16])
        await wallet.mint.inject(.dropResponse, on: .swap)

        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)) { error in
            XCTAssertFalse(error.provesRequestNotExecuted)
        }

        // The 32-sat input is out of the spendable balance and parked.
        var balance = try await wallet.balance()
        XCTAssertEqual(balance, 32)
        var pending = try await wallet.pending()
        XCTAssertEqual(pending.map(\.amount), [32])
        let spentAtMint = await wallet.mint.isSpent(pending[0])
        XCTAssertTrue(spentAtMint)

        // NUT-07 reconciliation learns it was spent and finalises it.
        try await wallet.manager.mintService.reconcilePending(mint: wallet.url)
        pending = try await wallet.pending()
        XCTAssertTrue(pending.isEmpty)
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 32, "a spent input must never return to the balance")

        // The swap's outputs (the 10-sat token that was never handed over, and the
        // 22 sats of change) are deterministic, so a seed scan brings them back.
        let restored = try await WalletRestorationService(manager: wallet.manager).restoreFunds(mintURL: wallet.url)
        XCTAssertGreaterThan(restored, 0)
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 64, "nothing is lost once the outputs are restored")
        for proof in try await wallet.unspent() {
            let spendable = await wallet.mint.isSpendable(proof)
            XCTAssertTrue(spendable)
        }
    }

    /// Offline: the request never left, so the funds must stay available — not
    /// disappear into "pending" until the next launch.
    func testSendWhileMintUnreachableReleasesInputs() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.inject(.unreachable, on: .swap)

        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url)) { error in
            guard case CashuError.mintUnreachable = error else { return XCTFail("wrong error: \(error)") }
        }

        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
        let pending = try await wallet.pending()
        let reserved = try await wallet.reserved()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(reserved.isEmpty)
    }

    func testSendRefusedByMintReleasesInputs() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.inject(.reject(code: 11002, detail: "transaction is not balanced"), on: .swap)

        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url)) { error in
            XCTAssertEqual(error.mintErrorCode, 11002)
        }

        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
        let pending = try await wallet.pending()
        XCTAssertTrue(pending.isEmpty)
    }

    /// A 502 looks the same as a lost reply, so the inputs are parked — and when
    /// the mint turns out not to have executed anything, reconciliation gives them
    /// back.
    func testSendWithAmbiguousFailureReconcilesBackToSpendable() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.inject(.serverError, on: .swap)

        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url)) { _ in }

        var balance = try await wallet.balance()
        XCTAssertEqual(balance, 0, "outcome unknown: the input is not spendable yet")
        let pending = try await wallet.pending()
        XCTAssertEqual(pending.map(\.amount), [64])

        try await wallet.manager.mintService.reconcilePending(mint: wallet.url)
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
    }

    func testSendMoreThanBalanceFailsCleanly() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(8)

        await assertThrows(try await wallet.manager.mintService.createToken(amount: 9, from: wallet.url)) { error in
            guard case CashuError.insufficientFunds = error else { return XCTFail("wrong error: \(error)") }
        }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 8)
        let swaps = await wallet.mint.callCount(.swap)
        XCTAssertEqual(swaps, 0)
    }

    // MARK: Pay (melt)

    func testMeltPaidSpendsInputsAndKeepsChange() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setFeeReserve(2)
        await wallet.mint.setMeltOutcome(.paid(actualFee: 2))

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")

        guard case .paid(let feePaid) = result else { return XCTFail("expected paid, got \(result)") }
        XCTAssertEqual(feePaid, 2)
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 52, "64 in, 10 paid, 2 fee")
        for proof in try await wallet.unspent() {
            let spendable = await wallet.mint.isSpendable(proof)
            XCTAssertTrue(spendable, "change proofs must be genuine")
        }
        let pending = try await wallet.pending()
        XCTAssertTrue(pending.isEmpty)
    }

    func testMeltExplicitlyUnpaidReleasesInputs() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setMeltOutcome(.unpaid)

        await assertThrows(try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")) { error in
            guard case CashuError.meltUnpaid = error else { return XCTFail("wrong error: \(error)") }
        }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
    }

    /// With the mint down there is no quote in flight to poll: the inputs are
    /// released at once instead of after a 90-second polling window.
    func testMeltWhileMintUnreachableReleasesInputsWithoutPolling() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.inject(.unreachable, on: .melt)

        let started = Date()
        await assertThrows(try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")) { error in
            guard case CashuError.mintUnreachable = error else { return XCTFail("wrong error: \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        let checks = await wallet.mint.callCount(.checkMelt)
        XCTAssertEqual(checks, 0)
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
    }

    /// The payment goes through but the reply is lost: polling the quote resolves
    /// it as paid and the change is still collected.
    func testMeltWithLostReplyResolvesByPolling() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setMeltOutcome(.paid(actualFee: 2))
        await wallet.mint.inject(.dropResponse, on: .melt)

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")

        guard case .paid = result else { return XCTFail("expected paid, got \(result)") }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 52)
        let pending = try await wallet.pending()
        XCTAssertTrue(pending.isEmpty)
    }

    func testMeltPendingThenPaidSettlesInSession() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setMeltOutcome(.pendingThenPaid(afterChecks: 1, actualFee: 2))

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")

        guard case .paid = result else { return XCTFail("expected paid, got \(result)") }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 52)
    }

    func testMeltPendingThenUnpaidReleasesInputs() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setMeltOutcome(.pendingThenUnpaid(afterChecks: 1))

        await assertThrows(try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")) { error in
            guard case CashuError.meltUnpaid = error else { return XCTFail("wrong error: \(error)") }
        }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
        let spendable = await wallet.mint.isSpendable(try await wallet.unspent()[0])
        XCTAssertTrue(spendable)
    }

    // MARK: Restore

    /// A wallet that has used 130 derivation indices, the first 100 of them spent.
    /// The old scan stopped at index 119 at best — and here at index 60, because it
    /// counted three all-spent batches as "empty" — so it found nothing and left
    /// the counter where new secrets would collide with signed ones.
    func testRestoreScansPastSpentStretchesAndOldIndexCap() async throws {
        let original = try makeWallet()
        for _ in 0..<130 { try await original.fund(1) }
        let all = try await original.unspent().sorted { $0.createdAt < $1.createdAt }
        XCTAssertEqual(all.count, 130)
        try await original.mint.forceSpend(Array(all.prefix(100)))

        // Same seed, same mint, empty storage: a restore on a new device.
        let restoredWallet = try makeWallet(mint: original.mint)
        let found = try await WalletRestorationService(manager: restoredWallet.manager).restoreFunds(mintURL: restoredWallet.url)

        XCTAssertEqual(found, 30)
        let balance = try await restoredWallet.balance()
        XCTAssertEqual(balance, 30)

        // The counter must sit past every index the mint has signed, so the next
        // operation derives fresh secrets.
        let keysetId = await original.mint.keysetId
        let next = try await restoredWallet.counter.current(key: keysetId)
        XCTAssertEqual(next, 130)
        try await restoredWallet.fund(4)
        let after = try await restoredWallet.balance()
        XCTAssertEqual(after, 34, "minting after a restore must not collide with signed outputs")
    }

    // MARK: Typed errors

    func testHTTPErrorsAreClassified() {
        let body = Data(#"{"detail":"Blinded message has already been signed","code":10002}"#.utf8)
        let rejected = CashuError.fromHTTP(status: 400, body: body, endpoint: "mint/v1/swap")
        XCTAssertEqual(rejected.mintErrorCode, 10002)
        XCTAssertTrue(rejected.provesRequestNotExecuted)
        XCTAssertEqual(rejected.errorDescription?.contains("already been signed"), true)

        // A 4xx with no NUT body is still a refusal.
        let bare = CashuError.fromHTTP(status: 429, body: Data("slow down".utf8), endpoint: "mint/v1/swap")
        XCTAssertNil(bare.mintErrorCode)
        XCTAssertTrue(bare.provesRequestNotExecuted)

        // A 5xx may come from a proxy after the mint acted: ambiguous.
        let gateway = CashuError.fromHTTP(status: 502, body: Data(), endpoint: "mint/v1/swap")
        XCTAssertFalse(gateway.provesRequestNotExecuted)
        guard case .noResponse = gateway else { return XCTFail("wrong case: \(gateway)") }
    }

    func testTransportErrorsAreClassified() {
        for code in [URLError.Code.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet, .secureConnectionFailed] {
            let error = CashuError.fromTransport(URLError(code), endpoint: "mint/v1/swap")
            XCTAssertTrue(error.provesRequestNotExecuted, "\(code) happens before the request is delivered")
        }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .badServerResponse] {
            let error = CashuError.fromTransport(URLError(code), endpoint: "mint/v1/swap")
            XCTAssertFalse(error.provesRequestNotExecuted, "\(code) may follow delivery")
        }
        // Non-Cashu errors (e.g. a reply that fails to decode) are ambiguous too.
        XCTAssertFalse((DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "")) as Error).provesRequestNotExecuted)
    }

    func testInsecureMintURLIsRefusedBeforeSending() {
        XCTAssertThrowsError(try RealMintAPI.requireSecure(URL(string: "http://mint.example")!)) { error in
            guard case CashuError.insecureMint = error else { return XCTFail("wrong error: \(error)") }
            XCTAssertTrue(error.provesRequestNotExecuted)
        }
        XCTAssertNoThrow(try RealMintAPI.requireSecure(URL(string: "https://mint.example")!))
        XCTAssertNoThrow(try RealMintAPI.requireSecure(URL(string: "http://localhost:3338")!))
    }

    /// Only a STATED "unpaid" may release melt inputs. A missing or unknown state
    /// used to be read as unpaid.
    func testMeltReplyIsOnlyUnpaidWhenItSaysSo() throws {
        func decode(_ json: String) throws -> RealMintAPI.MeltResponse {
            try JSONDecoder().decode(RealMintAPI.MeltResponse.self, from: Data(json.utf8))
        }
        var reply = try decode(#"{"state":"PAID"}"#)
        XCTAssertTrue(reply.paid); XCTAssertFalse(reply.isExplicitlyUnpaid)

        reply = try decode(#"{"state":"UNPAID"}"#)
        XCTAssertFalse(reply.paid); XCTAssertTrue(reply.isExplicitlyUnpaid)

        reply = try decode(#"{"state":"PENDING","paid":false}"#)
        XCTAssertFalse(reply.paid); XCTAssertFalse(reply.isExplicitlyUnpaid, "state wins over the legacy flag")

        reply = try decode(#"{"state":"SOMETHING_NEW"}"#)
        XCTAssertFalse(reply.paid); XCTAssertFalse(reply.isExplicitlyUnpaid)

        reply = try decode("{}")
        XCTAssertFalse(reply.paid); XCTAssertFalse(reply.isExplicitlyUnpaid)

        reply = try decode(#"{"paid":false}"#)
        XCTAssertFalse(reply.paid); XCTAssertTrue(reply.isExplicitlyUnpaid, "legacy mints state it with the flag alone")

        reply = try decode(#"{"paid":true}"#)
        XCTAssertTrue(reply.paid); XCTAssertFalse(reply.isExplicitlyUnpaid)
    }
}
