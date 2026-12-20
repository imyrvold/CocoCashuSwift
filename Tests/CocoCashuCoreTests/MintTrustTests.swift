import XCTest
@testable import CocoCashuCore
@testable import CocoCashuTestSupport

/// What the mint sends back is checked, not assumed: signatures, fee rates,
/// units and the change from a payment.
final class MintTrustTests: XCTestCase {

    // MARK: Signatures (2.3)

    private func signedOutputs(_ wallet: TestWallet, parts: [Int64]) async throws -> ([BlindedOutput], [BlindSignatureDTO]) {
        let total = parts.reduce(0, +)
        let quote = try await wallet.mint.requestMintQuote(mint: wallet.url, amount: total)
        await wallet.mint.payMintQuote(quote.quoteId!)
        let outputs = try await wallet.manager.blinding.blind(parts: parts, mint: wallet.url)
        let signatures = try await wallet.mint.requestTokens(quoteId: quote.quoteId!, blindedMessages: outputs, mint: wallet.url)
        return (outputs, signatures)
    }

    func testGoodSignaturesAllBecomeProofs() async throws {
        let wallet = try makeWallet()
        let (outputs, signatures) = try await signedOutputs(wallet, parts: [8, 2])
        let proofs = try await wallet.manager.blinding.unblind(signatures: signatures, for: outputs, mint: wallet.url)
        XCTAssertEqual(proofs.map(\.amount), [8, 2])
    }

    func testOneBadSignatureFailsTheWholeBatch() async throws {
        let wallet = try makeWallet()
        let (outputs, signatures) = try await signedOutputs(wallet, parts: [8, 2])

        // Not a point on the curve.
        var tampered = signatures
        tampered[1] = BlindSignatureDTO(amount: 2, C_: "02" + String(repeating: "00", count: 32), id: signatures[1].id)
        await assertThrows(try await wallet.manager.blinding.unblind(signatures: tampered, for: outputs, mint: wallet.url)) { _ in }

        // An amount the keyset has no key for.
        tampered = signatures
        tampered[0] = BlindSignatureDTO(amount: 7, C_: signatures[0].C_, id: signatures[0].id)
        await assertThrows(try await wallet.manager.blinding.unblind(signatures: tampered, for: outputs, mint: wallet.url)) { _ in }

        // A negative amount.
        tampered[0] = BlindSignatureDTO(amount: -8, C_: signatures[0].C_, id: signatures[0].id)
        await assertThrows(try await wallet.manager.blinding.unblind(signatures: tampered, for: outputs, mint: wallet.url)) { _ in }
    }

    func testDLEQProofThatCannotBeReadIsRejected() async throws {
        let wallet = try makeWallet()
        let (outputs, signatures) = try await signedOutputs(wallet, parts: [8])
        let unreadable = [BlindSignatureDTO(amount: 8, C_: signatures[0].C_, id: signatures[0].id,
                                            dleq: DLEQProof(e: "not hex", s: "not hex"))]
        await assertThrows(try await wallet.manager.blinding.unblind(signatures: unreadable, for: outputs, mint: wallet.url)) { _ in }

        let wrong = [BlindSignatureDTO(amount: 8, C_: signatures[0].C_, id: signatures[0].id,
                                       dleq: DLEQProof(e: String(repeating: "11", count: 32), s: String(repeating: "22", count: 32)))]
        await assertThrows(try await wallet.manager.blinding.unblind(signatures: wrong, for: outputs, mint: wallet.url)) { _ in }
    }

    func testSignatureCountIsChecked() async throws {
        let wallet = try makeWallet()
        let (outputs, signatures) = try await signedOutputs(wallet, parts: [8, 2])

        // More signatures than outputs: nothing to pair the extra one with.
        await assertThrows(try await wallet.manager.blinding.unblind(signatures: signatures + [signatures[0]], for: outputs, mint: wallet.url)) { _ in }
        await assertThrows(try await wallet.manager.blinding.unblind(signatures: signatures, for: [], mint: wallet.url)) { _ in }

        // Fewer is allowed (melt change): the ones returned pair up in order.
        let first = try await wallet.manager.blinding.unblind(signatures: [signatures[0]], for: outputs, mint: wallet.url)
        XCTAssertEqual(first.map(\.amount), [8])
        let none = try await wallet.manager.blinding.unblind(signatures: [], for: outputs, mint: wallet.url)
        XCTAssertTrue(none.isEmpty)
    }

    /// The mint rotated its keyset between the request and the moment its
    /// signatures are unblinded (a lost reply recovered after a restart, say).
    /// The signatures belong to the OLD keyset and must be unblinded with its
    /// keys, not with the keys the mint serves now.
    func testSignaturesAreUnblindedWithTheirOwnKeysetAfterARotation() async throws {
        let wallet = try makeWallet()
        let (outputs, signatures) = try await signedOutputs(wallet, parts: [8])
        let old = try await wallet.mint.fetchKeyset(mint: wallet.url)
        // What the mint serves now: another keyset, with other keys.
        var otherKeys = old.keys
        otherKeys[8] = old.keys[4]
        let rotated = Keyset(id: "00ffffffffffffff", keys: otherKeys)
        XCTAssertNotEqual(old.keys[8], rotated.keys[8])

        // A new engine, as after a restart: nothing cached.
        let withLookup = CocoBlindingEngine(
            seed: Data(repeating: 7, count: 64), counterRepo: InMemoryCounterRepository(),
            fetchKeyset: { _ in rotated },
            fetchKeysetById: { _, id in
                guard id == old.id else { throw CashuError.protocolError("unknown keyset") }
                return old
            })
        let proofs = try await withLookup.unblind(signatures: signatures, for: outputs, mint: wallet.url)
        XCTAssertEqual(proofs.map(\.amount), [8])
        XCTAssertEqual(proofs.first?.keysetId, old.id)

        // Without a way to get the old keys it refuses, rather than unblind
        // with the wrong ones.
        let withoutLookup = CocoBlindingEngine(
            seed: Data(repeating: 7, count: 64), counterRepo: InMemoryCounterRepository(),
            fetchKeyset: { _ in rotated })
        await assertThrows(try await withoutLookup.unblind(signatures: signatures, for: outputs, mint: wallet.url)) { _ in }
    }

    // MARK: Fees and amounts (2.7)

    func testAbsurdFeeRateDoesNotOverflow() {
        let keyset = Keyset(id: "00ab", keys: [:], inputFeePPK: Int64.max)
        XCTAssertGreaterThan(keyset.calculateFee(forInputCount: 3), 1_000_000_000)
        XCTAssertThrowsError(try keyset.requireAcceptableFee())
        XCTAssertThrowsError(try Keyset(id: "00ab", keys: [:], inputFeePPK: -1).requireAcceptableFee())
        XCTAssertNoThrow(try Keyset(id: "00ab", keys: [:], inputFeePPK: 100).requireAcceptableFee())
        XCTAssertEqual(Keyset(id: "00ab", keys: [:], inputFeePPK: 100).calculateFee(forInputCount: 3), 1)
        XCTAssertEqual(Keyset(id: "00ab", keys: [:], inputFeePPK: 100).calculateFee(forInputCount: 0), 0)
    }

    func testMintWithAbsurdFeeRateIsRefusedWithoutTouchingFunds() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await wallet.mint.setInputFeePPK(50_000_000)

        await assertThrows(try await wallet.manager.mintService.createToken(amount: 10, from: wallet.url, tokenVersion: .v4)) { _ in }
        await assertThrows(try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")) { _ in }

        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
        let swaps = await wallet.mint.callCount(.swap)
        XCTAssertEqual(swaps, 0)
    }

    func testNonPositiveAmountsAreErrorsNotCrashes() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64)
        await assertThrows(try await wallet.manager.blinding.planOutputs(amount: 0, mint: wallet.url)) { _ in }
        await assertThrows(try await wallet.manager.mintService.createToken(amount: 0, from: wallet.url)) { _ in }
        await assertThrows(try await wallet.manager.mintService.createToken(amount: -5, from: wallet.url)) { _ in }
        await assertThrows(try await wallet.manager.mintService.createToken(amount: .max, from: wallet.url)) { _ in }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 64)
    }

    // MARK: Units (2.4)

    func testOnlyASatKeysetIsChosen() {
        let a = "00aaaaaaaaaaaaaa", b = "00bbbbbbbbbbbbbb"
        XCTAssertEqual(Keyset.chooseSatKeyset([(a, "usd", true), (b, "sat", true)]), 1)
        XCTAssertEqual(Keyset.chooseSatKeyset([(a, "sat", false), (b, "SAT", true)]), 1, "the active one")
        XCTAssertEqual(Keyset.chooseSatKeyset([(a, nil, nil)]), 0, "no unit given means sats")
        XCTAssertEqual(Keyset.chooseSatKeyset([(a, "sat", nil), (b, "sat", nil)]), 0)
        XCTAssertNil(Keyset.chooseSatKeyset([(a, "usd", true), (b, "eur", true)]))
        XCTAssertNil(Keyset.chooseSatKeyset([]))
    }

    // MARK: Change from a payment (2.5)

    /// The mint reserved 10 sats for Lightning fees and used none. All of it has
    /// to come back, which takes more outputs than the expected change needed.
    func testAllChangeComesBackWhenTheFeeIsLowerThanReserved() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64, parts: [32, 16, 8, 8])
        await wallet.mint.setFeeReserve(10)
        await wallet.mint.setMeltOutcome(.paid(actualFee: 0))

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")

        guard case .paid(let fee) = result else { return XCTFail("expected paid, got \(result)") }
        XCTAssertEqual(fee, 0)
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 54, "64 minus the 10 paid; nothing kept by the mint")
        for proof in try await wallet.unspent() {
            let spendable = await wallet.mint.isSpendable(proof)
            XCTAssertTrue(spendable)
        }
    }

    /// Exactly enough for the amount and the reserve: no margin on top is needed.
    func testWholeBalanceCanBePaidOut() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(12, parts: [8, 4])
        await wallet.mint.setFeeReserve(2)
        await wallet.mint.setMeltOutcome(.paid(actualFee: 2))

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")
        guard case .paid = result else { return XCTFail("expected paid, got \(result)") }
        let balance = try await wallet.balance()
        XCTAssertEqual(balance, 0)
    }

    func testPaymentAtAMintThatChargesInputFees() async throws {
        let wallet = try makeWallet()
        try await wallet.fund(64, parts: [16, 16, 16, 16])
        await wallet.mint.setInputFeePPK(1000)   // 1 sat per input
        await wallet.mint.setMeltOutcome(.paid(actualFee: 2))

        let result = try await wallet.manager.mintService.spend(amount: 10, from: wallet.url, to: "lnbc100n1fake")
        guard case .paid = result else { return XCTFail("expected paid, got \(result)") }
        let pending = try await wallet.pending()
        XCTAssertTrue(pending.isEmpty)
    }
}
