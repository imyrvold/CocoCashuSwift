import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// A created token is the only handle on its money until it is handed over, so
/// it has to be on disk before `createToken` returns.
final class OutgoingTokenTests: XCTestCase {

    private func tempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("coco-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    /// The proofs inside a V4 token, as the mint would be handed them.
    private func proofs(in token: String, mint: URL) throws -> [Proof] {
        try TokenV4Helper.deserialize(token).proofs.map {
            Proof(amount: $0.amount, mint: mint, secret: Data($0.secret.utf8), C: $0.C, keysetId: $0.keysetId)
        }
    }

    /// The app is killed right after the swap: the token is found again at the
    /// next launch, and it is still worth its amount at the mint.
    func testCreatedTokenIsOnDiskWhenCreateTokenReturns() async throws {
        let url = try tempDirectory().appendingPathComponent("outgoing-tokens.json")
        let wallet = try makeWallet(outgoingRepo: FileOutgoingTokenRepository(url: url))
        try await wallet.fund(64)

        let token = try await wallet.manager.mintService.createToken(amount: 20, from: wallet.url, tokenVersion: .v4)

        // A new repository on the same file is what the next launch sees.
        let afterRestart = FileOutgoingTokenRepository(url: url)
        XCTAssertNil(afterRestart.loadFailure)
        let saved = try await afterRestart.fetchAll()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.token, token)
        XCTAssertEqual(saved.first?.amount, 20)
        XCTAssertEqual(saved.first?.mint, wallet.url)

        let tokenProofs = try proofs(in: saved[0].token, mint: wallet.url)
        XCTAssertEqual(tokenProofs.map(\.amount).reduce(0, +), 20)
        for proof in tokenProofs {
            let spendable = await wallet.mint.isSpendable(proof)
            XCTAssertTrue(spendable, "the saved token must still be redeemable")
        }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 44)
    }

    /// The swap ran but the disk refuses the write: the token must still reach
    /// the caller, since it exists nowhere else.
    func testTokenIsStillReturnedWhenItCannotBeSaved() async throws {
        let directory = try tempDirectory()
        let url = directory.appendingPathComponent("outgoing-tokens.json")
        let wallet = try makeWallet(outgoingRepo: FileOutgoingTokenRepository(url: url))
        try await wallet.fund(64)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        let token = try await wallet.manager.mintService.createToken(amount: 20, from: wallet.url, tokenVersion: .v4)

        XCTAssertEqual(try proofs(in: token, mint: wallet.url).map(\.amount).reduce(0, +), 20)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let listed = try await wallet.manager.mintService.outgoingTokens()
        XCTAssertTrue(listed.isEmpty, "memory must not claim a token the disk does not have")
    }

    /// A swap the mint refused, or that got no answer, produced no token.
    func testNoTokenIsSavedWhenTheSwapFails() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)

        await wallet.mint.inject(.reject(code: 11000, detail: "refused"), on: .swap)
        await assertThrows(try await wallet.manager.mintService.createToken(amount: 20, from: wallet.url, tokenVersion: .v4)) { _ in }
        await wallet.mint.inject(.dropResponse, on: .swap)
        await assertThrows(try await wallet.manager.mintService.createToken(amount: 20, from: wallet.url, tokenVersion: .v4)) { _ in }

        let listed = try await wallet.manager.mintService.outgoingTokens()
        XCTAssertTrue(listed.isEmpty)
    }

    func testTokensAreListedOldestFirstAndRemovalIsDurable() async throws {
        let url = try tempDirectory().appendingPathComponent("outgoing-tokens.json")
        let wallet = try makeWallet(outgoingRepo: FileOutgoingTokenRepository(url: url))
        try await wallet.fund(64)

        let first = try await wallet.manager.mintService.createToken(amount: 5, from: wallet.url, tokenVersion: .v4)
        let second = try await wallet.manager.mintService.createToken(amount: 9, from: wallet.url, tokenVersion: .v4)
        let listed = try await wallet.manager.mintService.outgoingTokens()
        XCTAssertEqual(listed.map(\.token), [first, second])

        try await wallet.manager.mintService.removeOutgoingToken(id: listed[0].id)

        let afterRestart = try await FileOutgoingTokenRepository(url: url).fetchAll()
        XCTAssertEqual(afterRestart.map(\.token), [second])
    }

    /// An unreadable file is not "no tokens": nothing is listed, nothing is
    /// written over it.
    func testUnreadableTokenFileFailsClosedAndIsNotOverwritten() async throws {
        let url = try tempDirectory().appendingPathComponent("outgoing-tokens.json")
        let damaged = Data("{ not json".utf8)
        try damaged.write(to: url)

        let repo = FileOutgoingTokenRepository(url: url)
        XCTAssertNotNil(repo.loadFailure)
        await assertThrows(try await repo.fetchAll()) { error in
            guard case CashuError.storage = error else { return XCTFail("wrong error: \(error)") }
        }
        await assertThrows(try await repo.save(OutgoingToken(token: "cashuBx", amount: 1, mint: URL(string: "https://fake.mint")!))) { error in
            guard case CashuError.storage = error else { return XCTFail("wrong error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    /// Importing another seed wipes that seed's proofs, but a token is redeemable
    /// whatever the seed, so it is kept. A full reset removes it.
    func testImportingASeedKeepsUnsharedTokensAndAFullResetRemovesThem() throws {
        let storage = WalletStorage(directory: try tempDirectory())
        try Data("[]".utf8).write(to: storage.outgoingTokensURL)

        storage.resetForImportedSeed()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.outgoingTokensURL.path))

        storage.resetForNewSeed()
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.outgoingTokensURL.path))
    }
}
