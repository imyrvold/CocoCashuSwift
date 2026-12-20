import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// Lightning deposits: the invoice must stay claimable across restarts, slow
/// payments, lost replies and repeated checks.
final class DepositTests: XCTestCase {

    private func tempURL(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("coco-\(name)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: The ordinary path

    func testDepositIsSavedBeforeTheInvoiceIsReturned() async throws {
        let wallet = try makeWallet()

        let deposit = try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)

        XCTAssertEqual(deposit.amount, 100)
        XCTAssertEqual(deposit.status, .awaitingPayment)
        XCTAssertFalse(deposit.invoice.isEmpty)
        let open = try await wallet.manager.deposits.openDeposits()
        XCTAssertEqual(open.map(\.quoteId), [deposit.quoteId])
    }

    func testUnpaidDepositKeepsWaitingThenMintsOncePaid() async throws {
        let wallet = try makeWallet()
        let deposit = try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)

        var outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)
        XCTAssertEqual(outcome, .awaitingPayment)
        var balance = try await wallet.balance()
        XCTAssertEqual(balance, 0)

        await wallet.mint.payMintQuote(deposit.quoteId)
        outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)

        XCTAssertEqual(outcome, .completed(amount: 100))
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 100)
        for proof in try await wallet.unspent() {
            let spendable = await wallet.mint.isSpendable(proof)
            XCTAssertTrue(spendable)
        }
        let open = try await wallet.manager.deposits.openDeposits()
        XCTAssertTrue(open.isEmpty)
        let history = await wallet.manager.history.fetchAll()
        XCTAssertEqual(history.first?.type, .mint)
        XCTAssertEqual(history.first?.amount, 100)

        // Checking a finished deposit again changes nothing.
        outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)
        XCTAssertEqual(outcome, .completed(amount: 100))
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 100)
        let mintRequests = await wallet.mint.callCount(.mint)
        XCTAssertEqual(mintRequests, 1)
    }

    // MARK: Restarts

    /// The case the old code lost money on: the invoice is paid while the app is
    /// not running. The deposit is on disk, so the next launch claims it.
    func testDepositPaidWhileAppClosedIsClaimedAtNextLaunch() async throws {
        let depositsFile = tempURL("deposits")
        let counter = InMemoryCounterRepository()
        let mint = try FakeMint()

        let before = try makeWallet(mint: mint, counter: counter, depositRepo: FileDepositRepository(url: depositsFile))
        let deposit = try await before.manager.deposits.create(amount: 64, mint: before.url)

        // App closed. The user pays from another wallet.
        await mint.payMintQuote(deposit.quoteId)

        // Next launch: new objects, same files.
        let proofs = InMemoryProofRepository()
        let after = try makeWallet(mint: mint, counter: counter, proofRepo: proofs,
                                   depositRepo: FileDepositRepository(url: depositsFile))
        let completed = await after.manager.deposits.resumeAll()

        XCTAssertEqual(completed, 1)
        let balance = try await after.balance()
        XCTAssertEqual(balance, 64)
    }

    /// The mint signs, the reply is lost, and the app is then closed. After the
    /// restart the SAME outputs are re-derived from the saved plan and their
    /// signatures collected — without a second mint request, which the mint would
    /// refuse ("quote already issued").
    func testLostMintReplyIsRecoveredAfterRestart() async throws {
        let depositsFile = tempURL("deposits")
        let counter = InMemoryCounterRepository()
        let mint = try FakeMint()

        let before = try makeWallet(mint: mint, counter: counter, depositRepo: FileDepositRepository(url: depositsFile))
        let deposit = try await before.manager.deposits.create(amount: 100, mint: before.url)
        await mint.payMintQuote(deposit.quoteId)
        await mint.inject(.dropResponse, on: .mint)

        await assertThrows(try await before.manager.deposits.checkAndMint(quoteId: deposit.quoteId)) { error in
            XCTAssertFalse(error.provesRequestNotExecuted)
        }
        let balanceBefore = try await before.balance()
        XCTAssertEqual(balanceBefore, 0)
        let saved = try await before.manager.deposits.deposit(quoteId: deposit.quoteId)
        XCTAssertEqual(saved?.status, .paid)
        XCTAssertNotNil(saved?.outputs, "the output plan must be on disk before the request is sent")

        let after = try makeWallet(mint: mint, counter: counter, depositRepo: FileDepositRepository(url: depositsFile))
        let outcome = try await after.manager.deposits.checkAndMint(quoteId: deposit.quoteId)

        XCTAssertEqual(outcome, .completed(amount: 100))
        let balance = try await after.balance()
        XCTAssertEqual(balance, 100)
        let mintRequests = await mint.callCount(.mint)
        XCTAssertEqual(mintRequests, 1, "recovered through restore, not by minting again")
    }

    /// No answer, and nothing was executed (a proxy error). The retry must send
    /// the same outputs, not burn new ones.
    func testFailedMintRequestIsRetriedWithTheSameOutputs() async throws {
        let wallet = try makeWallet()
        let deposit = try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)
        await wallet.mint.payMintQuote(deposit.quoteId)
        await wallet.mint.inject(.serverError, on: .mint)

        await assertThrows(try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)) { _ in }
        let planned = try await wallet.manager.deposits.deposit(quoteId: deposit.quoteId)?.outputs

        let outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)

        XCTAssertEqual(outcome, .completed(amount: 100))
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 100)
        let keysetId = await wallet.mint.keysetId
        let nextIndex = try await wallet.counter.current(key: keysetId)
        XCTAssertEqual(Int(nextIndex), planned?.indices.count, "the retry reused the planned outputs")
        let signed = await wallet.mint.issuedSignatureCount
        XCTAssertEqual(signed, planned?.indices.count)
    }

    func testMintUnreachableLeavesDepositOpen() async throws {
        let wallet = try makeWallet()
        let deposit = try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)
        await wallet.mint.payMintQuote(deposit.quoteId)
        await wallet.mint.inject(.unreachable, on: .checkMint)

        await assertThrows(try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)) { error in
            guard case CashuError.mintUnreachable = error else { return XCTFail("wrong error: \(error)") }
        }
        let open = try await wallet.manager.deposits.openDeposits()
        XCTAssertEqual(open.count, 1)

        let outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)
        XCTAssertEqual(outcome, .completed(amount: 100))
    }

    // MARK: Repeated and concurrent checks

    /// The poll loop and the "I've paid" button checking at the same moment must
    /// produce one mint request, not two.
    func testConcurrentChecksMintOnce() async throws {
        let wallet = try makeWallet()
        let deposit = try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)
        await wallet.mint.payMintQuote(deposit.quoteId)
        let deposits = wallet.manager.deposits

        async let first = deposits.checkAndMint(quoteId: deposit.quoteId)
        async let second = deposits.checkAndMint(quoteId: deposit.quoteId)
        async let third = deposits.checkAndMint(quoteId: deposit.quoteId)
        let outcomes = try await [first, second, third]

        XCTAssertEqual(outcomes, Array(repeating: .completed(amount: 100), count: 3))
        let mintRequests = await wallet.mint.callCount(.mint)
        XCTAssertEqual(mintRequests, 1)
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 100)
    }

    // MARK: Derivation counter behind (seed imported without a scan)

    /// A second device with the same seed and a counter at zero plans outputs the
    /// mint has already signed — for an earlier deposit of the SAME amount. Those
    /// signatures must not be mistaken for this deposit's: the earlier proofs are
    /// picked up (they belong to this seed), and this deposit is minted with
    /// outputs of its own.
    func testOutputsAlreadySignedForAnotherDepositAreNotMistakenForThisOne() async throws {
        let mint = try FakeMint()
        let first = try makeWallet(mint: mint)
        try await first.fund(8)

        let second = try makeWallet(mint: mint)   // same seed, counter and storage empty
        let deposit = try await second.manager.deposits.create(amount: 8, mint: second.url)
        await mint.payMintQuote(deposit.quoteId)

        let outcome = try await second.manager.deposits.checkAndMint(quoteId: deposit.quoteId)

        XCTAssertEqual(outcome, .completed(amount: 8))
        let state = try await mint.checkMintQuote(mint: second.url, quoteId: deposit.quoteId)
        XCTAssertEqual(state, .issued, "the new invoice's sats must actually have been minted")
        let balance = try await second.balance()
        XCTAssertEqual(balance, 16, "8 found from the earlier deposit plus 8 newly minted")
        for proof in try await second.unspent() {
            let spendable = await mint.isSpendable(proof)
            XCTAssertTrue(spendable)
        }
    }

    // MARK: Terminal states

    func testExpiredUnpaidInvoiceClosesTheDeposit() async throws {
        let wallet = try makeWallet()
        await wallet.mint.setQuoteLifetime(-60)
        let deposit = try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)

        let outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)

        XCTAssertEqual(outcome, .expired)
        let open = try await wallet.manager.deposits.openDeposits()
        XCTAssertTrue(open.isEmpty)
    }

    /// Paid just before expiry: the mint says PAID, so the date is irrelevant.
    func testPaidInvoiceIsMintedEvenAfterItsExpiryDate() async throws {
        let wallet = try makeWallet()
        await wallet.mint.setQuoteLifetime(-60)
        let deposit = try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)
        await wallet.mint.payMintQuote(deposit.quoteId)

        let outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)
        XCTAssertEqual(outcome, .completed(amount: 100))
    }

    func testQuoteIssuedToUnknownOutputsIsReportedNotRetried() async throws {
        let mint = try FakeMint()
        let wallet = try makeWallet(mint: mint)
        let deposit = try await wallet.manager.deposits.create(amount: 8, mint: wallet.url)
        await mint.payMintQuote(deposit.quoteId)

        // Another device (different seed here, so its outputs are unrelated) mints the quote.
        let other = try makeWallet(mint: mint, seedByte: 9)
        let outputs = try await other.manager.blinding.blind(parts: [8], mint: other.url)
        _ = try await mint.requestTokens(quoteId: deposit.quoteId, blindedMessages: outputs, mint: other.url)

        let outcome = try await wallet.manager.deposits.checkAndMint(quoteId: deposit.quoteId)

        XCTAssertEqual(outcome, .issuedElsewhere)
        let open = try await wallet.manager.deposits.openDeposits()
        XCTAssertTrue(open.isEmpty)
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 0)
    }

    func testDiscardIsAllowedOnlyBeforePayment() async throws {
        let wallet = try makeWallet()
        let unpaid = try await wallet.manager.deposits.create(amount: 10, mint: wallet.url)
        try await wallet.manager.deposits.discard(quoteId: unpaid.quoteId)
        var open = try await wallet.manager.deposits.openDeposits()
        XCTAssertTrue(open.isEmpty)

        let paid = try await wallet.manager.deposits.create(amount: 10, mint: wallet.url)
        await wallet.mint.payMintQuote(paid.quoteId)
        await wallet.mint.inject(.serverError, on: .mint)
        await assertThrows(try await wallet.manager.deposits.checkAndMint(quoteId: paid.quoteId)) { _ in }

        await assertThrows(try await wallet.manager.deposits.discard(quoteId: paid.quoteId)) { _ in }
        open = try await wallet.manager.deposits.openDeposits()
        XCTAssertEqual(open.map(\.quoteId), [paid.quoteId], "a paid deposit is the only route to its money")
    }

    func testNoInvoiceIsReturnedWhenTheDepositCannotBeSaved() async throws {
        // A deposits file that exists but is not readable as deposits.
        let file = tempURL("deposits")
        try Data("not json".utf8).write(to: file)
        let wallet = try makeWallet(depositRepo: FileDepositRepository(url: file))

        await assertThrows(try await wallet.manager.deposits.create(amount: 100, mint: wallet.url)) { _ in }

        let contents = try Data(contentsOf: file)
        XCTAssertEqual(contents, Data("not json".utf8), "an unreadable file is left untouched, never overwritten")
    }

    // MARK: Storage and decoding

    func testFileDepositRepositoryRoundTripsAcrossReopen() async throws {
        let file = tempURL("deposits")
        let plan = Deposit.OutputPlan(keysetId: "009a1f293253e41e", indices: [4, 5, 6], amounts: [4, 32, 64])
        let deposit = Deposit(quoteId: "q1", mint: URL(string: "https://mint.test")!, amount: 100,
                              invoice: "lnbc1", expiresAt: Date(timeIntervalSince1970: 1_800_000_000),
                              status: .paid, outputs: plan)

        try await FileDepositRepository(url: file).save(deposit)
        let reopened = try await FileDepositRepository(url: file).fetch(quoteId: "q1")

        XCTAssertEqual(reopened?.status, .paid)
        XCTAssertEqual(reopened?.outputs, plan)
        XCTAssertEqual(reopened?.expiresAt, deposit.expiresAt)
        XCTAssertEqual(reopened?.amount, 100)

        try await FileDepositRepository(url: file).delete(quoteId: "q1")
        let all = try await FileDepositRepository(url: file).fetchAll()
        XCTAssertTrue(all.isEmpty)
    }

    func testMintQuoteStateDecoding() throws {
        func state(_ json: String) throws -> MintQuoteState {
            try JSONDecoder().decode(RealMintAPI.MintQuoteStateResponse.self, from: Data(json.utf8)).state
        }
        XCTAssertEqual(try state(#"{"state":"UNPAID"}"#), .unpaid)
        XCTAssertEqual(try state(#"{"state":"PAID"}"#), .paid)
        XCTAssertEqual(try state(#"{"state":"ISSUED"}"#), .issued)
        XCTAssertEqual(try state(#"{"state":"paid","paid":false}"#), .paid, "state wins over the legacy flag")
        XCTAssertEqual(try state(#"{"state":"NEW_THING"}"#), .unknown)
        XCTAssertEqual(try state(#"{"paid":true}"#), .paid)
        XCTAssertEqual(try state(#"{"paid":true,"issued":true}"#), .issued)
        XCTAssertEqual(try state(#"{"paid":false}"#), .unpaid)
        XCTAssertEqual(try state("{}"), .unknown)
    }

    func testMintQuoteExpiryDecoding() throws {
        func quote(_ json: String) throws -> RealMintAPI.QuoteResponse {
            try JSONDecoder().decode(RealMintAPI.QuoteResponse.self, from: Data(json.utf8))
        }
        let modern = try quote(#"{"quote":"abc","request":"lnbc1","state":"UNPAID","expiry":1800000000}"#)
        XCTAssertEqual(modern.quoteId, "abc")
        XCTAssertEqual(modern.invoice, "lnbc1")
        XCTAssertEqual(modern.expiresAt, Date(timeIntervalSince1970: 1_800_000_000))

        let noExpiry = try quote(#"{"quote":"abc","request":"lnbc1","expiry":null}"#)
        XCTAssertNil(noExpiry.expiresAt)
    }
}
