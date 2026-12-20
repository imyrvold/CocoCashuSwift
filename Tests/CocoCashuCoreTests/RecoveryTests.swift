import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// Requests whose reply never arrived are finished by reconciliation: the mint
/// is asked for the signatures over exactly the outputs that were sent.
final class RecoveryTests: XCTestCase {

    /// A notes store that keeps everything, modelling an app killed before it
    /// could remove a note.
    private actor StickyOperations: PendingOperationRepository {
        private var store: [UUID: PendingOperation] = [:]
        func save(_ operation: PendingOperation) async throws { store[operation.id] = operation }
        func fetchAll() async throws -> [PendingOperation] { Array(store.values) }
        func delete(id: UUID) async throws {}
    }

    private actor FailingTokens: OutgoingTokenRepository {
        func save(_ token: OutgoingToken) async throws { throw CashuError.storage("disk full") }
        func fetchAll() async throws -> [OutgoingToken] { [] }
        func delete(id: UUID) async throws {}
    }

    private func proofs(in token: String, mint: URL) throws -> [Proof] {
        try TokenV4Helper.deserialize(token).proofs.map {
            Proof(amount: $0.amount, mint: mint, secret: Data($0.secret.utf8), C: $0.C, keysetId: $0.keysetId)
        }
    }

    private func assertAllSpendable(_ wallet: TestWallet, file: StaticString = #filePath, line: UInt = #line) async throws {
        for proof in try await wallet.unspent() {
            let spendable = await wallet.mint.isSpendable(proof)
            XCTAssertTrue(spendable, "the balance holds a proof the mint would refuse", file: file, line: line)
        }
    }

    // MARK: Send

    /// The reply is lost and the app is closed. The next launch (new objects,
    /// same files) brings the money back without a seed scan.
    func testLostSendReplyIsRecoveredAfterRestart() async throws {
        let proofRepo = InMemoryProofRepository()
        let counter = InMemoryCounterRepository()
        let notes = InMemoryPendingOperationRepository()
        let first = try makeWallet(counter: counter, proofRepo: proofRepo, operationRepo: notes)
        try await first.fund(64, parts: [32, 16, 16])
        await first.mint.inject(.dropResponse, on: .swap)
        await assertThrows(try await first.manager.mintService.createToken(amount: 10, from: first.url, tokenVersion: .v4)) { _ in }

        let relaunched = try makeWallet(mint: first.mint, counter: counter, proofRepo: proofRepo, operationRepo: notes)
        await relaunched.manager.reconcileAllPending()

        let balance = try await relaunched.balance()
        XCTAssertEqual(balance, 64)
        try await assertAllSpendable(relaunched)
        let restoreCalls = await relaunched.mint.callCount(.restore)
        XCTAssertEqual(restoreCalls, 1, "one targeted request, not a scan")
    }

    /// While the mint cannot be asked, nothing is decided and the note is kept.
    func testNoteIsKeptWhileTheMintCannotBeReached() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64, parts: [32, 16, 16])
        await wallet.mint.inject(.dropResponse, on: .swap)
        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)) { _ in }

        await wallet.mint.inject(.unreachable, on: .check)
        await wallet.manager.reconcileAllPending()
        var notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertEqual(notes.count, 1)
        var balance = try await wallet.balance()
        XCTAssertEqual(balance, 32)

        // Inputs settled, but the restore request fails: still kept.
        await wallet.mint.inject(.unreachable, on: .restore)
        await wallet.manager.reconcileAllPending()
        notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertEqual(notes.count, 1)

        await wallet.manager.reconcileAllPending()
        notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
    }

    /// The swap never ran (the mint failed before executing it): the inputs come
    /// back and nothing else is added.
    func testSendThatNeverRanLeavesNothingBehind() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64, parts: [32, 16, 16])
        await wallet.mint.inject(.serverError, on: .swap)
        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)) { _ in }

        await wallet.manager.reconcileAllPending()
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
        let notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
        try await assertAllSpendable(wallet)
    }

    /// The token was saved but the app died before the note was removed. The
    /// token's proofs belong to whoever holds the token: recovery must not put
    /// them in this wallet's balance as well.
    func testRecoveryDoesNotTakeBackATokenThatWasSaved() async throws {
        let wallet = try makeWallet(operationRepo: StickyOperations())
        try await wallet.fund(64, parts: [32, 16, 16])
        let token = try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)

        try await wallet.manager.mintService.reconcilePending(mint: wallet.url)

        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 54)
        let held = Set(try await wallet.unspent().map(\.C))
        for proof in try proofs(in: token, mint: wallet.url) {
            XCTAssertFalse(held.contains(proof.C))
        }
    }

    /// The token could not be saved and is only held by the caller: its note is
    /// gone by the time `createToken` returns, so recovery cannot duplicate it.
    func testNoNoteIsLeftWhenTheTokenCouldNotBeSaved() async throws {
        let wallet = try makeWallet(outgoingRepo: FailingTokens())
        try await wallet.fund(64, parts: [32, 16, 16])
        _ = try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)

        let notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
        await wallet.manager.reconcileAllPending()
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 54)
    }

    // MARK: Pay

    /// A payment still in flight when `spend` gives up: later it settles, and
    /// reconciliation collects the change and completes the history entry.
    func testPaymentThatSettlesLaterGetsItsChangeAndHistory() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setMeltOutcome(.pendingThenPaid(afterChecks: 2, actualFee: 2))
        await wallet.manager.mintService.setMeltPolling(timeout: 0, intervalNanoseconds: 1_000_000)

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")
        guard case .pending = result else { return XCTFail("expected pending, got \(result)") }
        var balance = try await wallet.balance()
        XCTAssertEqual(balance, 0)

        // Still in flight: nothing changes.
        await wallet.manager.reconcileAllPending()
        var notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertEqual(notes.count, 1)
        var entries = await wallet.manager.history.fetchAll()
        XCTAssertEqual(entries.first?.status, .pending)

        // The Lightning payment completes at the mint.
        let quoteId = try XCTUnwrap(notes.first?.meltQuoteId)
        _ = try await wallet.mint.checkMeltQuote(mint: wallet.url, quoteId: quoteId)
        _ = try await wallet.mint.checkMeltQuote(mint: wallet.url, quoteId: quoteId)

        await wallet.manager.reconcileAllPending()
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 52, "64 in, 10 paid, 2 fee")
        try await assertAllSpendable(wallet)
        notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
        entries = await wallet.manager.history.fetchAll()
        XCTAssertEqual(entries.filter { $0.type == .melt }.count, 1)
        XCTAssertEqual(entries.first?.status, .success)
        XCTAssertEqual(entries.first?.fee, 2)
    }

    func testPaymentThatFailsLaterReturnsTheFundsAndSaysSo() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setMeltOutcome(.pendingThenUnpaid(afterChecks: 1))
        await wallet.manager.mintService.setMeltPolling(timeout: 0, intervalNanoseconds: 1_000_000)

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")
        guard case .pending = result else { return XCTFail("expected pending, got \(result)") }
        let notes = await wallet.manager.mintService.pendingOperations()
        let quoteId = try XCTUnwrap(notes.first?.meltQuoteId)
        _ = try await wallet.mint.checkMeltQuote(mint: wallet.url, quoteId: quoteId)

        await wallet.manager.reconcileAllPending()
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
        let entries = await wallet.manager.history.fetchAll()
        XCTAssertEqual(entries.first?.status, .failed)
        let left = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(left.isEmpty)
    }

    // MARK: Receive

    /// A token is swapped into the wallet and the reply is lost. The token is
    /// now spent at the mint; the wallet's noted outputs are the way to the money.
    func testLostReceiveReplyIsRecovered() async throws {
        let sender = try makeWallet(seedByte: 1)
        try await sender.fund(64, parts: [32, 16, 16])
        let token = try await sender.manager.mintService.createToken(amount: 10, from: sender.url, tokenVersion: .v4)
        let incoming = try proofs(in: token, mint: sender.url)

        let wallet = try makeWallet(mint: sender.mint, seedByte: 2)
        let outputs = try await wallet.manager.blinding.blind(parts: [8, 2], mint: wallet.url)
        let note = await wallet.manager.mintService.beginReceive(mint: wallet.url, outputs: outputs, amount: 10)
        XCTAssertNotNil(note)
        await wallet.mint.inject(.dropResponse, on: .swap)
        await assertThrows(try await wallet.mint.swap(mint: wallet.url, inputs: incoming, outputs: outputs)) { _ in }

        // Too soon: the request could still be running.
        try await wallet.manager.mintService.reconcilePending(mint: wallet.url)
        var balance = try await wallet.balance()
        XCTAssertEqual(balance, 0)

        try await wallet.manager.mintService.reconcilePending(mint: wallet.url, now: Date().addingTimeInterval(300))
        balance = try await wallet.balance()
        XCTAssertEqual(balance, 10)
        try await assertAllSpendable(wallet)
        let entries = await wallet.manager.history.fetchAll()
        XCTAssertEqual(entries.first?.type, .receiveEcash)
        XCTAssertEqual(entries.first?.amount, 10)
        let notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
    }

    /// A receive the mint never executed leaves a note that is dropped once it
    /// can no longer be in flight, adding nothing.
    func testReceiveThatNeverRanIsForgotten() async throws {
        let wallet = try makeWallet()
        let outputs = try await wallet.manager.blinding.blind(parts: [8, 2], mint: wallet.url)
        _ = await wallet.manager.mintService.beginReceive(mint: wallet.url, outputs: outputs, amount: 10)

        try await wallet.manager.mintService.reconcilePending(mint: wallet.url, now: Date().addingTimeInterval(300))
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 0)
        let notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
    }

    // MARK: One bad proof

    /// A pending proof that cannot be sent to the mint must not stop the others
    /// from being settled.
    func testOneUnreadablePendingProofDoesNotBlockTheRest() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64, parts: [32, 16, 16])
        await wallet.mint.inject(.serverError, on: .swap)
        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)) { _ in }
        try await wallet.manager.proofService.addNew([
            Proof(amount: 4, mint: wallet.url, secret: Data([0xff, 0xfe, 0xfd]), C: "02" + String(repeating: "ab", count: 32),
                  keysetId: "00", state: .pending)
        ])

        try await wallet.manager.mintService.reconcilePending(mint: wallet.url)

        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64, "the readable pending proof was released")
        let pending = try await wallet.pending()
        XCTAssertEqual(pending.map(\.amount), [4], "the unreadable one is left alone")
    }

    // MARK: Storage

    func testNotesSurviveARestartAndAnUnreadableFileStartsEmpty() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("coco-notes-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("pending-operations.json")
        let note = PendingOperation(kind: .send, mint: URL(string: "https://fake.mint")!, keysetId: "00ab",
                                    indices: [4, 5], amounts: [8, 2], inputIds: [UUID()], inputTotal: 16,
                                    tokenOutputCount: 1, amount: 8)
        try await FilePendingOperationRepository(url: url).save(note)
        let reloaded = try await FilePendingOperationRepository(url: url).fetchAll()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.first?.indices, [4, 5])
        XCTAssertEqual(reloaded.first?.inputIds, note.inputIds)

        try Data("not json".utf8).write(to: url)
        let afterDamage = try await FilePendingOperationRepository(url: url).fetchAll()
        XCTAssertTrue(afterDamage.isEmpty)
    }
}
