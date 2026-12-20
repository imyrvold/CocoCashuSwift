import XCTest
@testable import CocoCashuCore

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
