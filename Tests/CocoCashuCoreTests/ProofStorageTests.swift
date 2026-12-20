import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// Proof bookkeeping (who may spend what, and when) and the wallet files that
/// must never be mistaken for empty.
final class ProofStorageTests: XCTestCase {

    private let mint = URL(string: "https://mint.test")!

    private func proof(_ amount: Int64, _ c: String, state: ProofState = .unspent, until: Date? = nil) -> Proof {
        Proof(amount: amount, mint: mint, secret: Data("secret-\(c)".utf8), C: c,
              keysetId: "009a1f293253e41e", state: state, reservedUntil: until)
    }

    private func tempURL(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("coco-\(name)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: State rules

    func testSpentIsFinal() {
        var store = ProofStore([proof(8, "a", state: .spent)])
        let id = store.byC["a"]!.id

        for target in [ProofState.unspent, .pending, .reserved, .spent] {
            let changed = store.updateState(ids: [id], to: target)
            XCTAssertTrue(changed.isEmpty, "spent → \(target) must be refused")
            XCTAssertEqual(store.byC["a"]?.state, .spent)
        }
    }

    func testReleaseOnlyAppliesToReservedAndPending() throws {
        var store = ProofStore([proof(8, "a"), proof(4, "b", state: .pending), proof(2, "c", state: .spent)])
        let reserved = try store.reserve(amount: 8, mint: mint, until: Date().addingTimeInterval(60))
        XCTAssertEqual(reserved.map(\.C), ["a"])

        let all = store.byC.values.map(\.id)
        store.updateState(ids: all, to: .unspent)

        XCTAssertEqual(store.byC["a"]?.state, .unspent)
        XCTAssertNil(store.byC["a"]?.reservedUntil)
        XCTAssertEqual(store.byC["b"]?.state, .unspent)
        XCTAssertEqual(store.byC["c"]?.state, .spent, "a release must never resurrect a spent proof")
    }

    /// The race the reviewer described: a swap wins and marks a proof spent, then
    /// a melt that had (wrongly) picked the same proof fails and releases it.
    func testLateReleaseCannotResurrectAProofAnotherOperationSpent() throws {
        var store = ProofStore([proof(64, "a")])
        let reserved = try store.reserve(amount: 10, mint: mint, until: Date().addingTimeInterval(60))
        store.updateState(ids: reserved.map(\.id), to: .spent)

        store.updateState(ids: reserved.map(\.id), to: .unspent)   // the loser's cleanup

        XCTAssertEqual(store.byC["a"]?.state, .spent)
    }

    func testReserveTakesLargestFirstAndFailsWithoutSideEffects() throws {
        var store = ProofStore([proof(1, "a"), proof(8, "b"), proof(4, "c")])

        XCTAssertThrowsError(try store.reserve(amount: 14, mint: mint, until: Date())) { error in
            guard case CashuError.insufficientFunds = error else { return XCTFail("wrong error: \(error)") }
        }
        XCTAssertEqual(store.proofs(state: .unspent, mint: mint).count, 3, "a failed reserve changes nothing")

        let chosen = try store.reserve(amount: 9, mint: mint, until: Date().addingTimeInterval(60))
        XCTAssertEqual(chosen.map(\.amount), [8, 4])
        XCTAssertTrue(chosen.allSatisfy { $0.state == .reserved })
        XCTAssertEqual(store.proofs(state: .unspent, mint: mint).map(\.amount), [1])
    }

    func testRestoreRevivesSpentButLeavesProofsInFlightAlone() throws {
        var store = ProofStore([proof(8, "spent", state: .spent), proof(4, "pending", state: .pending), proof(2, "busy")])
        _ = try store.reserve(amount: 2, mint: mint, until: Date().addingTimeInterval(60))

        // A restore scan re-finds all three and reports them unspent at the mint.
        store.insertMany([proof(8, "spent"), proof(4, "pending"), proof(2, "busy")])

        XCTAssertEqual(store.byC["spent"]?.state, .unspent, "the mint says it is unspent: bring it back")
        XCTAssertEqual(store.byC["pending"]?.state, .pending, "an operation in flight still owns it")
        XCTAssertEqual(store.byC["busy"]?.state, .reserved, "an operation in flight still owns it")
    }

    func testExpiredReservationBecomesPendingNotSpendable() {
        let past = Date().addingTimeInterval(-10)
        let future = Date().addingTimeInterval(600)
        var store = ProofStore([proof(8, "old", state: .reserved, until: past), proof(4, "live", state: .reserved, until: future)])

        XCTAssertTrue(store.expireReservations(now: Date()))

        XCTAssertEqual(store.byC["old"]?.state, .pending, "outcome unknown: ask the mint, do not re-spend")
        XCTAssertEqual(store.byC["live"]?.state, .reserved)
        XCTAssertFalse(store.expireReservations(now: Date()))
    }

    // MARK: Concurrency

    /// Many operations reserving at once: each proof goes to exactly one of them.
    func testConcurrentReservationsNeverShareAProof() async throws {
        let repo = InMemoryProofRepository()
        try await repo.insertMany((0..<5).map { proof(8, "p\($0)") })
        let service = ProofService(proofs: repo, events: EventBus())
        let mint = self.mint

        let results = await withTaskGroup(of: [Proof]?.self) { group in
            for _ in 0..<40 {
                group.addTask { try? await service.reserve(amount: 8, mint: mint) }
            }
            var collected: [[Proof]?] = []
            for await result in group { collected.append(result) }
            return collected
        }

        let winners = results.compactMap { $0 }
        XCTAssertEqual(winners.count, 5, "five proofs, five reservations, the rest refused")
        let ids = winners.flatMap { $0.map(\.id) }
        XCTAssertEqual(Set(ids).count, ids.count, "no proof handed to two operations")
    }

    /// Two sends at once from a wallet holding one proof: one succeeds, the other
    /// is refused locally, and the mint is never offered the same proof twice.
    func testConcurrentSendsFromOneProofDoNotDoubleSubmit() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        let service = wallet.manager.mintService
        let url = wallet.url

        async let first: String? = try? service.createToken(amount: 10, from: url, tokenVersion: .v4)
        async let second: String? = try? service.createToken(amount: 10, from: url, tokenVersion: .v4)
        let tokens = await [first, second].compactMap { $0 }

        XCTAssertEqual(tokens.count, 1)
        let swaps = await wallet.mint.callCount(.swap)
        XCTAssertEqual(swaps, 1)
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 54)
        let pending = try await wallet.pending()
        XCTAssertTrue(pending.isEmpty)
    }

    // MARK: Proofs file

    func testMissingProofsFileIsAnEmptyWallet() async throws {
        let repo = FileProofRepository(url: tempURL("proofs"))
        XCTAssertNil(repo.loadFailure)
        let unspent = try await repo.fetchUnspent(mint: nil)
        XCTAssertTrue(unspent.isEmpty)
    }

    /// The old behaviour: an unreadable file loaded as an empty wallet, and the
    /// next save replaced it. Now nothing is readable or writable through the
    /// repository, and the bytes on disk are untouched.
    func testUnreadableProofsFileFailsClosedAndIsNotOverwritten() async throws {
        let url = tempURL("proofs")
        let damaged = Data(#"[{"amount": 8, "this is not a proof"#.utf8)
        try damaged.write(to: url)

        let repo = FileProofRepository(url: url)

        XCTAssertNotNil(repo.loadFailure)
        await assertThrows(try await repo.fetchUnspent(mint: nil)) { error in
            guard case CashuError.storage = error else { return XCTFail("wrong error: \(error)") }
        }
        await assertThrows(try await repo.insert(self.proof(8, "new"))) { _ in }
        await assertThrows(try await repo.reserve(amount: 1, mint: self.mint, until: Date())) { _ in }
        await assertThrows(try await repo.updateState(ids: [], to: .spent)) { _ in }
        await assertThrows(try await repo.flush()) { _ in }
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    /// A directory the test can switch between writable and read-only.
    private func lockableDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("coco-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func setWritable(_ writable: Bool, _ directory: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: directory.path)
    }

    /// A save that fails is reported, and memory keeps the truth so the next
    /// successful save writes it.
    func testFailedSaveIsReportedAndRetriedOnTheNextSave() async throws {
        let directory = try lockableDirectory()
        let url = directory.appendingPathComponent("proofs.json")
        let repo = FileProofRepository(url: url)
        XCTAssertNil(repo.loadFailure)

        try setWritable(false, directory)
        await assertThrows(try await repo.insert(self.proof(8, "a"))) { error in
            guard case CashuError.storage = error else { return XCTFail("wrong error: \(error)") }
        }
        let unsaved = await repo.hasUnsavedChanges
        XCTAssertTrue(unsaved)
        let inMemory = try await repo.fetchUnspent(mint: nil)
        XCTAssertEqual(inMemory.map(\.C), ["a"], "the proof is not dropped because the disk refused it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // The obstacle goes away; the next save writes everything.
        try setWritable(true, directory)
        try await repo.insert(proof(4, "b"))
        let stillUnsaved = await repo.hasUnsavedChanges
        XCTAssertFalse(stillUnsaved)
        let reopened = try await FileProofRepository(url: url).fetchUnspent(mint: nil)
        XCTAssertEqual(Set(reopened.map(\.C)), ["a", "b"])
    }

    /// If the reservation cannot be written, the operation is refused and the
    /// proofs stay spendable (they were never submitted).
    func testReserveIsRefusedWhenItCannotBeSaved() async throws {
        let directory = try lockableDirectory()
        let repo = FileProofRepository(url: directory.appendingPathComponent("proofs.json"))
        try await repo.insert(proof(8, "a"))

        try setWritable(false, directory)
        await assertThrows(try await repo.reserve(amount: 8, mint: self.mint, until: Date().addingTimeInterval(60))) { error in
            guard case CashuError.storage = error else { return XCTFail("wrong error: \(error)") }
        }

        let unspent = try await repo.fetchUnspent(mint: nil)
        XCTAssertEqual(unspent.map(\.C), ["a"])
        let reserved = try await repo.fetchReserved(mint: nil)
        XCTAssertTrue(reserved.isEmpty)
    }

    // MARK: Counters file

    /// Counters silently restarting at zero means deriving secrets the mint has
    /// already signed.
    func testUnreadableCountersFileFailsClosedAndIsNotOverwritten() async throws {
        let url = tempURL("counters")
        let damaged = Data("{ not json".utf8)
        try damaged.write(to: url)

        let repo = FileCounterRepository(url: url)

        XCTAssertNotNil(repo.loadFailure)
        await assertThrows(try await repo.reserve(key: "k", count: 1)) { error in
            guard case CashuError.storage = error else { return XCTFail("wrong error: \(error)") }
        }
        await assertThrows(try await repo.current(key: "k")) { _ in }
        await assertThrows(try await repo.advance(key: "k", to: 10)) { _ in }
        XCTAssertEqual(try Data(contentsOf: url), damaged)

        let fresh = FileCounterRepository(url: tempURL("counters"))
        XCTAssertNil(fresh.loadFailure)
        let start = try await fresh.reserve(key: "k", count: 3)
        XCTAssertEqual(start, 0)
    }

    // MARK: Setting a damaged file aside

    func testSetAsideKeepsTheFileAndRequestsAScan() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("coco-wallet-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let storage = WalletStorage(directory: directory)
        let damaged = Data("damaged".utf8)
        try damaged.write(to: storage.proofsURL)
        try damaged.write(to: storage.depositsURL)
        XCTAssertFalse(storage.needsScan)

        // Deposits hold no derivable money: no scan needed.
        let depositsCopy = try storage.setAside(storage.depositsURL)
        XCTAssertFalse(storage.needsScan)
        XCTAssertEqual(try Data(contentsOf: depositsCopy), damaged)

        let proofsCopy = try storage.setAside(storage.proofsURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.proofsURL.path))
        XCTAssertEqual(try Data(contentsOf: proofsCopy), damaged, "set aside, not deleted")
        XCTAssertTrue(storage.needsScan)

        // With the file out of the way the wallet opens empty.
        XCTAssertNil(FileProofRepository(url: storage.proofsURL).loadFailure)

        storage.clearNeedsScan()
        XCTAssertFalse(storage.needsScan)
    }
}
