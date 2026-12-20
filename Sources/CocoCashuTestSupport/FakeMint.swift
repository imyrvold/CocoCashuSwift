// Compiled in debug builds only: it reaches into CocoCashuCore's internals
// (`@testable`), which a release build does not allow, and a shipping app has
// no use for a mint that signs with publicly known keys.
#if DEBUG
import Foundation
@testable import CocoCashuCore

/// An in-memory Cashu mint for tests, and for running the app without a real
/// mint (UI tests).
///
/// It does the real cryptography — one secp256k1 signing key per denomination,
/// blind signatures `C_ = k·B_`, and proof verification `C == k·hash_to_curve(secret)`
/// — so proofs the wallet unblinds are genuinely valid or invalid, and a proof the
/// wallet mishandles (double-spend, wrong blinding factor) is rejected exactly as a
/// real mint would reject it. It also tracks spent proofs (NUT-07), remembers every
/// signature it issued (NUT-09 restore), and holds mint and melt quotes.
///
/// Faults can be queued per operation to reproduce the situations the wallet's
/// fund-safety logic exists for: the request never arriving, the mint refusing it,
/// and — the important one — the mint EXECUTING the request while the reply is lost.
public actor FakeMint: MintAPI {

    // MARK: Fault injection

    enum Op: Hashable { case swap, mint, mintQuote, checkMint, melt, meltQuote, checkMelt, restore, check, keys }

    enum Fault {
        /// The request never reaches the mint. Nothing is executed.
        case unreachable
        /// The mint answers with an HTTP 4xx and a NUT error code. Nothing is executed.
        case reject(code: Int, detail: String)
        /// The mint executes the request, then the reply is lost.
        case dropResponse
        /// No usable reply AND nothing executed (e.g. a proxy 502). The wallet
        /// cannot tell this apart from `dropResponse`.
        case serverError
    }

    enum MeltOutcome {
        /// Payment settles; `actualFee` of the fee reserve is consumed.
        case paid(actualFee: Int64)
        /// Payment does not happen; inputs are not consumed.
        case unpaid
        /// Reports PENDING on the melt call, then PAID after this many quote checks.
        case pendingThenPaid(afterChecks: Int, actualFee: Int64)
        /// Reports PENDING on the melt call, then UNPAID after this many quote checks.
        case pendingThenUnpaid(afterChecks: Int)
    }

    private var faults: [Op: [Fault]] = [:]

    func inject(_ fault: Fault, on op: Op) { faults[op, default: []].append(fault) }

    /// Consume the next queued fault for `op`. Throws for faults that prevent
    /// execution; returns true when the reply must be dropped AFTER executing.
    private func begin(_ op: Op) throws -> Bool {
        calls[op, default: 0] += 1
        guard var queue = faults[op], !queue.isEmpty else { return false }
        let fault = queue.removeFirst()
        faults[op] = queue
        switch fault {
        case .unreachable:
            throw CashuError.mintUnreachable("fake mint: connection refused")
        case .reject(let code, let detail):
            throw CashuError.mintRejected(status: 400, code: code, detail: detail)
        case .serverError:
            throw CashuError.noResponse("fake mint: HTTP 502")
        case .dropResponse:
            return true
        }
    }

    private func finish(_ dropReply: Bool) throws {
        if dropReply { throw CashuError.noResponse("fake mint: reply lost") }
    }

    // MARK: Observation

    private(set) var calls: [Op: Int] = [:]
    private(set) var lastSwapInputCount = 0
    private(set) var lastMeltOutputCount = 0

    func callCount(_ op: Op) -> Int { calls[op] ?? 0 }

    // MARK: Keys

    let keysetId: String
    private let privateKeys: [Int64: Data]
    private let publicKeys: [Int64: String]
    var inputFeePPK: Int64 = 0
    var feeReserve: Int64 = 2
    var meltOutcome: MeltOutcome = .paid(actualFee: 2)

    public func setInputFeePPK(_ value: Int64) { inputFeePPK = value }
    public func setFeeReserve(_ value: Int64) { feeReserve = value }
    func setMeltOutcome(_ outcome: MeltOutcome) { meltOutcome = outcome }

    public init() throws {
        var priv: [Int64: Data] = [:]
        var pub: [Int64: String] = [:]
        var raw: [String: String] = [:]
        for exponent in 0...20 {
            let amount = Int64(1) << Int64(exponent)
            let k = sha256(Data("fake-mint-signing-key-\(amount)".utf8))
            var point = try ec_pubkey_from_scalar(k)
            let hex = try ec_serialize_pubkey(&point).hexString
            priv[amount] = k
            pub[amount] = hex
            raw[String(amount)] = hex
        }
        privateKeys = priv
        publicKeys = pub
        // A genuine version-00 keyset ID, so NUT-13 derivation takes its real path.
        keysetId = Keyset.deriveV00Id(rawKeys: raw)!
    }

    private var keyset: Keyset { Keyset(id: keysetId, keys: publicKeys, inputFeePPK: inputFeePPK) }

    // MARK: State

    private var spentY: Set<String> = []
    private var pendingY: Set<String> = []
    /// Every blind signature ever issued, by blinded message. NUT-09 restore reads it.
    private var issued: [String: (output: BlindedOutput, signature: BlindSignatureDTO)] = [:]

    private struct MintQuote { var amount: Int64; var invoice: String; var paid: Bool; var issued: Bool }
    private var mintQuotes: [String: MintQuote] = [:]
    /// Lifetime given to new mint quotes; nil means no expiry is reported.
    var quoteLifetime: TimeInterval?
    func setQuoteLifetime(_ lifetime: TimeInterval?) { quoteLifetime = lifetime }

    private struct MeltQuote {
        var amount: Int64
        var state: MeltState
        var change: [BlindSignatureDTO]?
        var checksRemaining: Int?
        var settlesPaid = false
        var actualFee: Int64 = 0
        var inputs: [Proof] = []
        var outputs: [BlindedOutput] = []
    }
    private var meltQuotes: [String: MeltQuote] = [:]

    // MARK: Crypto

    private func rejected(_ code: Int, _ detail: String) -> CashuError {
        .mintRejected(status: 400, code: code, detail: detail)
    }

    private func sign(_ output: BlindedOutput, amount: Int64) throws -> BlindSignatureDTO {
        guard let k = privateKeys[amount] else { throw rejected(11005, "unsupported amount \(amount)") }
        guard let bytes = Data(hex: output.B_) else { throw rejected(10000, "bad B_") }
        var B = try ec_parse_pubkey(bytes)
        var C = try ec_tweak_mul_pubkey(&B, k)
        let hex = try ec_serialize_pubkey(&C).hexString
        let signature = BlindSignatureDTO(amount: amount, C_: hex, id: keysetId)
        issued[output.B_] = (BlindedOutput(amount: amount, B_: output.B_, id: keysetId), signature)
        return signature
    }

    private func y(_ secret: Data) throws -> String { try cashu_Y_hex(secret: secret) }

    /// A proof is valid when its unblinded signature is `k·hash_to_curve(secret)`
    /// for this mint's key at that amount.
    private func isGenuine(_ proof: Proof) -> Bool {
        guard proof.keysetId == keysetId, let k = privateKeys[proof.amount],
              var Y = try? cashu_hash_to_curve(proof.secret),
              var expected = try? ec_tweak_mul_pubkey(&Y, k),
              let hex = try? ec_serialize_pubkey(&expected).hexString else { return false }
        return hex == proof.C.lowercased()
    }

    private func validateInputs(_ inputs: [Proof]) throws {
        var seen: Set<String> = []
        for proof in inputs {
            guard isGenuine(proof) else { throw rejected(10003, "proof could not be verified") }
            let key = try y(proof.secret)
            guard !spentY.contains(key) else { throw rejected(11001, "token already spent") }
            guard !pendingY.contains(key) else { throw rejected(11002, "proofs are pending") }
            guard seen.insert(key).inserted else { throw rejected(11001, "duplicate input") }
        }
    }

    private func requireUnsigned(_ outputs: [BlindedOutput]) throws {
        for output in outputs where issued[output.B_] != nil {
            throw rejected(10002, "blinded message has already been signed")
        }
    }

    private func fee(forInputs count: Int) -> Int64 {
        inputFeePPK > 0 ? (Int64(count) * inputFeePPK + 999) / 1000 : 0
    }

    // MARK: Test helpers

    /// Mark a mint quote paid, as if the Lightning invoice had been settled.
    public func payMintQuote(_ quoteId: String) { mintQuotes[quoteId]?.paid = true }

    /// When set, every new deposit invoice counts as paid at once, as at a
    /// test mint. For running the app against this mint with nobody to pay.
    public func setAutoPay(_ on: Bool) { autoPay = on }
    private var autoPay = false

    /// Spend proofs out from under the wallet (as if another device spent them).
    func forceSpend(_ proofs: [Proof]) throws {
        for proof in proofs { spentY.insert(try y(proof.secret)) }
    }

    /// True when the mint would accept this proof as a spendable input right now.
    func isSpendable(_ proof: Proof) -> Bool {
        guard isGenuine(proof), let key = try? y(proof.secret) else { return false }
        return !spentY.contains(key) && !pendingY.contains(key)
    }

    func isSpent(_ proof: Proof) -> Bool {
        guard let key = try? y(proof.secret) else { return false }
        return spentY.contains(key)
    }

    var issuedSignatureCount: Int { issued.count }

    // MARK: MintAPI — keys

    public func fetchKeysetIds(mint: URL) async throws -> [String] {
        _ = try begin(.keys)
        return [keysetId]
    }

    public func fetchKeyset(mint: URL, id: String) async throws -> Keyset {
        _ = try begin(.keys)
        guard id == keysetId else { throw rejected(12001, "keyset is not known") }
        return keyset
    }

    public func fetchKeyset(mint: URL) async throws -> Keyset {
        _ = try begin(.keys)
        return keyset
    }

    public func fetchKeyset() async throws -> Keyset {
        _ = try begin(.keys)
        return keyset
    }

    // MARK: MintAPI — deposit (NUT-04)

    public func requestMintQuote(mint: MintURL, amount: Int64) async throws -> (invoice: String, expiresAt: Date?, quoteId: String?) {
        _ = try begin(.mintQuote)
        let id = "mq-\(mintQuotes.count + 1)"
        let invoice = "lnbc\(amount)n1fake\(id)"
        mintQuotes[id] = MintQuote(amount: amount, invoice: invoice, paid: autoPay, issued: false)
        return (invoice, quoteLifetime.map { Date().addingTimeInterval($0) }, id)
    }

    public func checkMintQuote(mint: MintURL, quoteId: String) async throws -> MintQuoteState {
        _ = try begin(.checkMint)
        guard let quote = mintQuotes[quoteId] else { throw rejected(20000, "quote not found") }
        return quote.issued ? .issued : (quote.paid ? .paid : .unpaid)
    }

    public func requestTokens(quoteId: String, blindedMessages: [BlindedOutput], mint: MintURL) async throws -> [BlindSignatureDTO] {
        try await self.mint(quoteId: quoteId, outputs: blindedMessages)
    }

    func mint(quoteId: String, outputs: [BlindedOutput]) async throws -> [BlindSignatureDTO] {
        let dropReply = try begin(.mint)
        guard var quote = mintQuotes[quoteId] else { throw rejected(20000, "quote not found") }
        guard quote.paid else { throw rejected(20001, "quote not paid") }
        guard !quote.issued else { throw rejected(20002, "quote already issued") }
        try requireUnsigned(outputs)
        guard outputs.map(\.amount).reduce(0, +) == quote.amount else {
            throw rejected(11000, "outputs do not match the quote amount")
        }
        let signatures = try outputs.map { try sign($0, amount: $0.amount) }
        quote.issued = true
        mintQuotes[quoteId] = quote
        try finish(dropReply)
        return signatures
    }

    // MARK: MintAPI — swap (NUT-03)

    public func swap(mint: MintURL, inputs: [Proof], outputs: [BlindedOutput]) async throws -> [BlindSignatureDTO] {
        let dropReply = try begin(.swap)
        lastSwapInputCount = inputs.count
        try validateInputs(inputs)
        try requireUnsigned(outputs)
        let inputTotal = inputs.map(\.amount).reduce(0, +)
        let outputTotal = outputs.map(\.amount).reduce(0, +)
        guard inputTotal - fee(forInputs: inputs.count) == outputTotal else {
            throw rejected(11002, "transaction is not balanced: inputs \(inputTotal), outputs \(outputTotal)")
        }
        for proof in inputs { spentY.insert(try y(proof.secret)) }
        let signatures = try outputs.map { try sign($0, amount: $0.amount) }
        try finish(dropReply)
        return signatures
    }

    // MARK: MintAPI — melt (NUT-05 / NUT-08)

    public func requestMeltQuote(mint: MintURL, amount: Int64, destination: String) async throws -> (quoteId: String, feeReserve: Int64, quotedAmount: Int64?) {
        _ = try begin(.meltQuote)
        let id = "melt-\(meltQuotes.count + 1)"
        meltQuotes[id] = MeltQuote(amount: amount, state: .unpaid)
        return (id, feeReserve, amount)
    }

    /// NUT-08: return the overpaid amount over the wallet's blank outputs, largest
    /// denomination first. With too few blank outputs the remainder is not returned
    /// — which is what a real mint does.
    private func signChange(total: Int64, amount: Int64, actualFee: Int64, outputs: [BlindedOutput]) throws -> [BlindSignatureDTO] {
        var remaining = total - amount - actualFee
        var denominations: [Int64] = []
        var bit = Int64(1) << 20
        while bit > 0 {
            if remaining >= bit { denominations.append(bit); remaining -= bit }
            bit >>= 1
        }
        return try zip(outputs, denominations).map { try sign($0, amount: $1) }
    }

    private func settlePaid(_ quoteId: String) throws {
        guard var quote = meltQuotes[quoteId] else { return }
        for proof in quote.inputs {
            let key = try y(proof.secret)
            pendingY.remove(key)
            spentY.insert(key)
        }
        let total = quote.inputs.map(\.amount).reduce(0, +)
        quote.change = try signChange(total: total, amount: quote.amount, actualFee: quote.actualFee, outputs: quote.outputs)
        quote.state = .paid
        meltQuotes[quoteId] = quote
    }

    private func settleUnpaid(_ quoteId: String) throws {
        guard var quote = meltQuotes[quoteId] else { return }
        for proof in quote.inputs { pendingY.remove(try y(proof.secret)) }
        quote.state = .unpaid
        meltQuotes[quoteId] = quote
    }

    public func executeMelt(mint: MintURL, quoteId: String, inputs: [Proof], outputs: [BlindedOutput]) async throws -> (preimage: String, change: [BlindSignatureDTO]?) {
        let dropReply = try begin(.melt)
        lastMeltOutputCount = outputs.count
        guard var quote = meltQuotes[quoteId] else { throw rejected(20000, "quote not found") }
        guard quote.state == .unpaid else { throw rejected(20005, "quote is pending or already paid") }
        try validateInputs(inputs)
        let total = inputs.map(\.amount).reduce(0, +)
        guard total >= quote.amount + feeReserve + fee(forInputs: inputs.count) else {
            throw rejected(11002, "not enough inputs provided for melt")
        }
        quote.inputs = inputs
        quote.outputs = outputs

        switch meltOutcome {
        case .unpaid:
            meltQuotes[quoteId] = quote
            try finish(dropReply)
            throw CashuError.meltUnpaid

        case .paid(let actualFee):
            quote.actualFee = actualFee
            meltQuotes[quoteId] = quote
            try settlePaid(quoteId)
            try finish(dropReply)
            return ("fake-preimage", meltQuotes[quoteId]?.change)

        case .pendingThenPaid(let checks, let actualFee):
            quote.state = .pending
            quote.checksRemaining = checks
            quote.settlesPaid = true
            quote.actualFee = actualFee
            for proof in inputs { pendingY.insert(try y(proof.secret)) }
            meltQuotes[quoteId] = quote
            try finish(dropReply)
            throw CashuError.meltPending("fake mint: PENDING")

        case .pendingThenUnpaid(let checks):
            quote.state = .pending
            quote.checksRemaining = checks
            quote.settlesPaid = false
            for proof in inputs { pendingY.insert(try y(proof.secret)) }
            meltQuotes[quoteId] = quote
            try finish(dropReply)
            throw CashuError.meltPending("fake mint: PENDING")
        }
    }

    public func checkMeltQuote(mint: MintURL, quoteId: String) async throws -> (state: MeltState, change: [BlindSignatureDTO]?) {
        _ = try begin(.checkMelt)
        guard var quote = meltQuotes[quoteId] else { throw rejected(20000, "quote not found") }
        if quote.state == .pending, let remaining = quote.checksRemaining {
            if remaining <= 1 {
                quote.checksRemaining = nil
                meltQuotes[quoteId] = quote
                if quote.settlesPaid { try settlePaid(quoteId) } else { try settleUnpaid(quoteId) }
            } else {
                quote.checksRemaining = remaining - 1
                meltQuotes[quoteId] = quote
            }
        }
        let current = meltQuotes[quoteId]
        return (current?.state ?? .unknown, current?.change)
    }

    // MARK: MintAPI — restore (NUT-09) and state check (NUT-07)

    public func restore(mint: URL, outputs: [BlindedOutput]) async throws -> (outputs: [BlindedOutput], promises: [BlindSignatureDTO]) {
        _ = try begin(.restore)
        var echoed: [BlindedOutput] = []
        var promises: [BlindSignatureDTO] = []
        for output in outputs {
            if let record = issued[output.B_] {
                echoed.append(record.output)
                promises.append(record.signature)
            }
        }
        return (echoed, promises)
    }

    public func check(mint: URL, proofs: [ProofDTO]) async throws -> [CheckStateDTO] {
        _ = try begin(.check)
        return try proofs.map { dto in
            let key = try y(Data(dto.secret.utf8))
            let state: CheckStateDTO.CoinState =
                spentY.contains(key) ? .spent : (pendingY.contains(key) ? .pending : .unspent)
            return CheckStateDTO(Y: key, state: state)
        }
    }
}
#endif
