import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// One mint written two ways is one mint.
final class MintIdentityTests: XCTestCase {

    private func proof(_ amount: Int64, mint: String, c: String) -> Proof {
        Proof(amount: amount, mint: URL(string: mint)!, secret: Data(c.utf8), C: c, keysetId: "00ab")
    }

    func testCanonicalSpelling() {
        func canonical(_ s: String) -> String { MintSelection.canonical(URL(string: s)!).absoluteString }
        XCTAssertEqual(canonical("https://Mint.Example/"), "https://mint.example")
        XCTAssertEqual(canonical("HTTPS://mint.example"), "https://mint.example")
        XCTAssertEqual(canonical("https://mint.example//"), "https://mint.example")
        XCTAssertEqual(canonical("https://mint.minibits.cash/Bitcoin/"), "https://mint.minibits.cash/Bitcoin",
                       "the path keeps its case")
        XCTAssertEqual(canonical("https://mint.example:3338/"), "https://mint.example:3338")
        XCTAssertEqual(canonical("https://mint.example"), "https://mint.example")
    }

    func testTwoSpellingsAreOneBalance() async throws {
        let wallet = try makeWallet()
        try await wallet.manager.proofService.addNew([proof(8, mint: "https://Mint.Example/", c: "c1")])
        try await wallet.manager.proofService.addNew([proof(4, mint: "https://mint.example", c: "c2")])

        let balances = await wallet.manager.balances()
        XCTAssertEqual(balances.count, 1)
        XCTAssertEqual(balances.first?.balance, 12)
        XCTAssertEqual(balances.first?.mint.absoluteString, "https://mint.example")

        // Asked for under either spelling, the same proofs come back.
        let a = try await wallet.manager.proofService.getUnspent(mint: URL(string: "https://MINT.example/")!)
        XCTAssertEqual(a.map(\.amount).reduce(0, +), 12)
        XCTAssertEqual(Set(a.map(\.mint.absoluteString)), ["https://mint.example"])

        // And both can be spent together.
        let reserved = try await wallet.manager.proofService.reserve(amount: 12, mint: URL(string: "https://mint.example")!)
        XCTAssertEqual(reserved.count, 2)
    }

    func testProofsSavedUnderAnOldSpellingAreBroughtIntoLineOnLoad() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("coco-proofs-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode([proof(8, mint: "https://Mint.Example/", c: "c1"),
                                  proof(4, mint: "https://mint.example", c: "c2")]).write(to: url)

        let repo = FileProofRepository(url: url)
        XCTAssertNil(repo.loadFailure)
        let all = try await repo.fetchUnspent(mint: nil)
        XCTAssertEqual(Set(all.map(\.mint.absoluteString)), ["https://mint.example"])
        XCTAssertEqual(all.map(\.amount).reduce(0, +), 12)
    }

    func testKnownMints() async throws {
        let wallet = try makeWallet()
        var known = await wallet.manager.hasUsedMint(URL(string: "https://mint.example")!)
        XCTAssertFalse(known)

        await wallet.manager.registerMint(URL(string: "https://Mint.Example/")!)
        known = await wallet.manager.hasUsedMint(URL(string: "https://mint.example")!)
        XCTAssertTrue(known)
        let registered = await wallet.manager.knownMints()
        XCTAssertEqual(registered.map(\.absoluteString), ["https://mint.example"])

        known = await wallet.manager.hasUsedMint(URL(string: "https://other.example")!)
        XCTAssertFalse(known)
    }
}
