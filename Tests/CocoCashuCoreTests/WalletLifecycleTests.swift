import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// Closing a wallet for good, and adding and removing mints.
final class WalletLifecycleTests: XCTestCase {

    private let mint = URL(string: "https://mint.test")!

    private func proof(_ amount: Int64, _ c: String) -> Proof {
        Proof(amount: amount, mint: mint, secret: Data("secret-\(c)".utf8), C: c,
              keysetId: "009a1f293253e41e", state: .unspent, reservedUntil: nil)
    }

    private func tempURL(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("coco-\(name)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: Closing

    /// The case the gate exists for: the wallet is reset while the app runs,
    /// and work the old wallet still had in flight then tries to save. Without
    /// the gate that save would put the old proofs back on disk, under whatever
    /// seed the wallet has by then.
    func testClosedWalletCannotWriteItsFilesBack() async throws {
        let gate = StorageGate()
        let proofsURL = tempURL("proofs"), countersURL = tempURL("counters")
        let mintsURL = tempURL("mints"), historyURL = tempURL("history")
        let proofs = FileProofRepository(url: proofsURL, gate: gate)
        let counters = FileCounterRepository(url: countersURL, gate: gate)
        let mints = FileMintRepository(url: mintsURL, gate: gate)
        let history = HistoryService(events: EventBus(), fileURL: historyURL, gate: gate)

        try await proofs.insert(proof(8, "a"))
        _ = try await counters.reserve(key: "k", count: 3)
        try await mints.upsert(Mint(base: mint))
        await history.add(CashuTransaction(type: .mint, amount: 8, memo: "before"))
        for url in [proofsURL, countersURL, mintsURL, historyURL] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }

        gate.close()
        XCTAssertTrue(gate.isClosed)
        for url in [proofsURL, countersURL, mintsURL, historyURL] {
            try FileManager.default.removeItem(at: url)
        }

        await assertThrows(try await proofs.insert(self.proof(4, "b"))) { error in
            guard case CashuError.storage = error else { return XCTFail("wrong error: \(error)") }
        }
        await assertThrows(try await counters.reserve(key: "k", count: 1)) { _ in }
        try await mints.upsert(Mint(base: URL(string: "https://other.test")!))
        await history.add(CashuTransaction(type: .mint, amount: 4, memo: "after"))

        for url in [proofsURL, countersURL, mintsURL, historyURL] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) was written after close")
        }
    }

    func testManagerCloseClosesItsGate() throws {
        let wallet = try makeWallet()
        XCTAssertFalse(wallet.manager.storageGate.isClosed)
        wallet.manager.close()
        XCTAssertTrue(wallet.manager.storageGate.isClosed)
    }

    // MARK: Demo wallet

    /// The wallet an app's UI tests run on: funded, and able to deposit, send
    /// and pay without anything outside the process.
    func testDemoWalletWorksEndToEnd() async throws {
        let (manager, _) = try await DemoWallet.make(funded: 1000)
        func balance() async throws -> Int64 {
            try await manager.proofService.getUnspent(mint: DemoWallet.mintURL).map(\.amount).reduce(0, +)
        }
        var total = try await balance()
        XCTAssertEqual(total, 1000)

        let deposit = try await manager.deposits.create(amount: 21, mint: DemoWallet.mintURL)
        let outcome = try await manager.deposits.checkAndMint(quoteId: deposit.quoteId)
        guard case .completed = outcome else { return XCTFail("deposit not paid automatically: \(outcome)") }

        let token = try await manager.mintService.createToken(amount: 10, from: DemoWallet.mintURL, tokenVersion: .v4)
        total = try await balance()
        XCTAssertEqual(total, 1011)
        try await manager.receive(token: token)

        _ = try await manager.mintService.spend(amount: 10, from: DemoWallet.mintURL, to: "lnbc100n1demo")
        total = try await balance()
        XCTAssertEqual(total, 1021 - 10 - 1, "10 paid, 1 fee, the rest of the reserve returned")
    }

    // MARK: Recovery phrase

    /// The seed a recovery phrase turns into must never change: it is the
    /// wallet. Pinned so that an update of the BIP39 dependency cannot quietly
    /// give existing users a different (empty) wallet. Expected values computed
    /// independently with Python's hashlib (PBKDF2-HMAC-SHA512, salt
    /// "mnemonic", 2048 rounds).
    func testRecoveryPhraseStillGivesTheSameSeed() throws {
        let vectors = [
            (Array(repeating: "abandon", count: 11) + ["about"],
             "5eb00bbddcf069084889a8ab9155568165f5c453ccb85e70811aaed6f6da5fc19a5ac40b389cd370d086206dec8aa6c43daea6690f20ad3d8d48b2d2ce9e38e4"),
            ("legal winner thank year wave sausage worth useful legal winner thank yellow".components(separatedBy: " "),
             "878386efb78845b3355bd15ea4d39ef97d179cb712b77d5c12b6be415fffeffe5f377ba02bf3f8544ab800b955e51fbff09828f682052a20faa6addbbddfb096"),
        ]
        for (phrase, expected) in vectors {
            XCTAssertTrue(SeedManager.shared.isValid(phrase))
            let seed = try SeedManager.shared.seed(from: phrase)
            XCTAssertEqual(seed.map { String(format: "%02x", $0) }.joined(), expected)
        }
    }

    func testBadRecoveryPhrasesAreRefused() {
        let good = Array(repeating: "abandon", count: 11) + ["about"]
        XCTAssertFalse(SeedManager.shared.isValid(Array(repeating: "abandon", count: 12)), "bad checksum")
        XCTAssertFalse(SeedManager.shared.isValid(Array(good.dropLast())), "11 words")
        XCTAssertFalse(SeedManager.shared.isValid(Array(good.dropLast()) + ["notaword"]))
        XCTAssertFalse(SeedManager.shared.isValid([]))
        XCTAssertThrowsError(try SeedManager.shared.seed(from: Array(repeating: "abandon", count: 12)))
    }

    // MARK: Mint addresses

    func testParseMintAddress() throws {
        XCTAssertEqual(try MintSelection.parse("  cashu.example \n").absoluteString, "https://cashu.example")
        XCTAssertEqual(try MintSelection.parse("HTTPS://Mint.Example/Bitcoin/").absoluteString, "https://mint.example/Bitcoin")
        XCTAssertEqual(try MintSelection.parse("http://localhost:3338").absoluteString, "http://localhost:3338")

        XCTAssertThrowsError(try MintSelection.parse("   "))
        XCTAssertThrowsError(try MintSelection.parse("https://"))
        XCTAssertThrowsError(try MintSelection.parse("http://mint.example")) { error in
            guard case CashuError.insecureMint = error else { return XCTFail("wrong error: \(error)") }
        }
    }

    // MARK: Adding and removing

    func testAddMintStoresItOnlyWhenTheMintAnswers() async throws {
        let wallet = try makeWallet()

        await wallet.mint.inject(.unreachable, on: .keys)
        await assertThrows(try await wallet.manager.addMint("new.mint")) { _ in }
        var listed = await wallet.manager.registeredMints()
        XCTAssertTrue(listed.isEmpty)

        let stored = try await wallet.manager.addMint("New.Mint/")
        XCTAssertEqual(stored.absoluteString, "https://new.mint")
        listed = await wallet.manager.registeredMints()
        XCTAssertEqual(listed.map(\.absoluteString), ["https://new.mint"])
    }

    func testForgetMintIsRefusedWhileItHoldsFunds() async throws {
        let wallet = try makeWallet()
        await wallet.manager.registerMint(wallet.url)
        try await wallet.fund(8)

        await assertThrows(try await wallet.manager.forgetMint(wallet.url)) { error in
            XCTAssertEqual(error as? MintRemovalError, .holdsFunds(8))
        }
        let listed = await wallet.manager.registeredMints()
        XCTAssertEqual(listed, [wallet.url])
    }

    func testForgetMintIsRefusedWhileADepositIsOpen() async throws {
        let wallet = try makeWallet()
        await wallet.manager.registerMint(wallet.url)
        _ = try await wallet.manager.deposits.create(amount: 8, mint: wallet.url)

        await assertThrows(try await wallet.manager.forgetMint(wallet.url)) { error in
            XCTAssertEqual(error as? MintRemovalError, .hasOpenDeposit)
        }
    }

    func testForgetMintRemovesAnEmptyMintUnderAnySpelling() async throws {
        let wallet = try makeWallet()
        await wallet.manager.registerMint(URL(string: "https://empty.mint")!)
        await wallet.manager.registerMint(wallet.url)

        try await wallet.manager.forgetMint(URL(string: "https://Empty.Mint/")!)

        let listed = await wallet.manager.registeredMints()
        XCTAssertEqual(listed, [wallet.url])
        let known = await wallet.manager.hasUsedMint(URL(string: "https://empty.mint")!)
        XCTAssertFalse(known)
    }
}
