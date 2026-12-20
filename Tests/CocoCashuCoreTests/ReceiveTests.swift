import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// Receiving a token end to end: one wallet creates it, another swaps it in.
final class ReceiveTests: XCTestCase {

    /// A sender holding `funded` sats and an empty receiver on the same mint,
    /// with different seeds.
    private func pair(funded: Int64 = 64) async throws -> (sender: TestWallet, receiver: TestWallet) {
        let sender = try makeWallet(seedByte: 7)
        try await sender.fund(funded)
        let receiver = try makeWallet(mint: sender.mint, seedByte: 9)
        return (sender, receiver)
    }

    private func history(_ wallet: TestWallet) async -> [CashuTransaction] {
        await wallet.manager.history.fetchAll()
    }

    func testReceiveBothTokenFormats() async throws {
        let (sender, receiver) = try await pair()
        let v4 = try await sender.manager.mintService.createToken(amount: 10, from: sender.url, tokenVersion: .v4)
        let v3 = try await sender.manager.mintService.createToken(amount: 5, from: sender.url, tokenVersion: .v3)
        XCTAssertTrue(v4.hasPrefix("cashuB"))
        XCTAssertTrue(v3.hasPrefix("cashuA"))

        XCTAssertEqual(try receiver.manager.summary(ofToken: v4), TokenSummary(mint: sender.url, amount: 10))
        let first = try await receiver.manager.receive(token: v4)
        let second = try await receiver.manager.receive(token: v3)

        XCTAssertEqual(first, 10)
        XCTAssertEqual(second, 5)
        let balance = try await receiver.balance()
        XCTAssertEqual(balance, 15)
        let entries = await history(receiver)
        XCTAssertEqual(entries.map(\.type), [.receiveEcash, .receiveEcash])
        // The mint is remembered, and nothing is left to recover.
        let known = await receiver.manager.hasUsedMint(sender.url)
        XCTAssertTrue(known)
        let notes = await receiver.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
    }

    /// The received proofs are new ones: the sender's copy of the token is
    /// worthless afterwards.
    func testReceivedTokenCannotBeReceivedTwice() async throws {
        let (sender, receiver) = try await pair()
        let token = try await sender.manager.mintService.createToken(amount: 10, from: sender.url, tokenVersion: .v4)
        try await receiver.manager.receive(token: token)

        await assertThrows(try await receiver.manager.receive(token: token)) { error in
            XCTAssertEqual(error.mintErrorCode, 11001)
        }
        let balance = try await receiver.balance()
        XCTAssertEqual(balance, 10)
        let notes = await receiver.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty, "a refused swap leaves nothing to recover")
    }

    func testSwapFeeIsTakenFromTheReceivedAmount() async throws {
        let (sender, receiver) = try await pair()
        let token = try await sender.manager.mintService.createToken(amount: 10, from: sender.url, tokenVersion: .v4)
        let inputs = Int64(try TokenParser.parse(token).0.count)
        await sender.mint.setInputFeePPK(1000)   // 1 sat per input

        let received = try await receiver.manager.receive(token: token)

        XCTAssertEqual(received, 10 - inputs)
        let balance = try await receiver.balance()
        XCTAssertEqual(balance, 10 - inputs)
        let entries = await history(receiver)
        XCTAssertEqual(entries.first?.fee, inputs)
    }

    /// The swap ran at the mint but the reply was lost: the token is spent, and
    /// the wallet must still end up with the money.
    func testLostReplyIsRecoveredByReconciling() async throws {
        let (sender, receiver) = try await pair()
        let token = try await sender.manager.mintService.createToken(amount: 10, from: sender.url, tokenVersion: .v4)
        await sender.mint.inject(.dropResponse, on: .swap)

        await assertThrows(try await receiver.manager.receive(token: token)) { error in
            XCTAssertFalse(error.provesRequestNotExecuted)
        }
        var balance = try await receiver.balance()
        XCTAssertEqual(balance, 0)

        // Receive notes are left alone while the swap could still be in flight.
        try await receiver.manager.mintService.reconcilePending(mint: sender.url, now: Date().addingTimeInterval(600))
        balance = try await receiver.balance()
        XCTAssertEqual(balance, 10)
    }

    func testUnreachableMintLeavesTheTokenUsable() async throws {
        let (sender, receiver) = try await pair()
        let token = try await sender.manager.mintService.createToken(amount: 10, from: sender.url, tokenVersion: .v4)
        await sender.mint.inject(.unreachable, on: .swap)

        await assertThrows(try await receiver.manager.receive(token: token)) { error in
            XCTAssertTrue(error.provesRequestNotExecuted)
        }
        let received = try await receiver.manager.receive(token: token)
        XCTAssertEqual(received, 10)
    }

    // MARK: Tokens that must be refused before any request is made

    private func v3Token(mint: String = "https://fake.mint", unit: String? = "sat",
                         amounts: [Int64] = [8]) -> String {
        let proofs = amounts.enumerated().map { index, amount in
            #"{"amount":\#(amount),"secret":"s\#(index)","C":"02\#(String(repeating: "ab", count: 32))","id":"009a1f293253e41e"}"#
        }.joined(separator: ",")
        let unitField = unit.map { #","unit":"\#($0)""# } ?? ""
        let json = #"{"token":[{"mint":"\#(mint)","proofs":[\#(proofs)]}]\#(unitField)}"#
        return "cashuA" + Data(json.utf8).base64EncodedString()
    }

    func testCraftedTokensAreRefusedWithoutContactingTheMint() async throws {
        let wallet = try makeWallet()
        let refused = [
            "",
            "cashu",
            "not a token at all",
            "cashuA!!!!",
            v3Token(mint: "http://fake.mint"),                 // not HTTPS
            v3Token(unit: "usd"),                               // not sats
            v3Token(amounts: [8, -8]),                          // negative amount
            v3Token(amounts: [0]),                              // zero amount
            v3Token(amounts: [Int64.max, Int64.max]),           // total overflows
            v3Token(amounts: Array(repeating: 1, count: 513)),  // too many proofs
            "cashuA" + String(repeating: "A", count: 100_001),  // too long
        ]
        for token in refused {
            await assertThrows(try await wallet.manager.receive(token: token)) { _ in }
            XCTAssertThrowsError(try wallet.manager.summary(ofToken: token), token.prefix(40).description)
        }
        let swaps = await wallet.mint.callCount(.swap)
        let keyFetches = await wallet.mint.callCount(.keys)
        XCTAssertEqual(swaps, 0)
        XCTAssertEqual(keyFetches, 0)
        let notes = await wallet.manager.mintService.pendingOperations()
        XCTAssertTrue(notes.isEmpty)
    }

    func testSummaryReadsMintAndAmountInTheStoredSpelling() throws {
        let wallet = try makeWallet()
        let summary = try wallet.manager.summary(ofToken: v3Token(mint: "https://Fake.Mint/", amounts: [8, 2]))
        XCTAssertEqual(summary, TokenSummary(mint: URL(string: "https://fake.mint")!, amount: 10))
    }

    /// A token worth no more than the swap fee is refused before the swap.
    func testTokenNotWorthItsFeeIsRefused() async throws {
        let (sender, receiver) = try await pair()
        let token = try await sender.manager.mintService.createToken(amount: 1, from: sender.url, tokenVersion: .v4)
        await sender.mint.setInputFeePPK(1000)

        await assertThrows(try await receiver.manager.receive(token: token)) { _ in }
        let swaps = await sender.mint.callCount(.swap)
        XCTAssertEqual(swaps, 1, "only the sender's own swap")
    }
}
