// MintService.swift
import Foundation

public protocol MintAPI: Sendable {
    func requestMintQuote(mint: MintURL, amount: Int64) async throws -> (invoice: String, expiresAt: Date?, quoteId: String?)
    func checkQuoteStatus(mint: MintURL, invoice: String) async throws -> QuoteStatus
    /// NUT-04: the state of a mint quote (unpaid / paid / issued) at `mint`.
    func checkMintQuote(mint: MintURL, quoteId: String) async throws -> MintQuoteState
    func requestTokens(mint: MintURL, for invoice: String) async throws -> [Proof]
    func requestTokens(quoteId: String, blindedMessages: [BlindedOutput], mint: MintURL) async throws -> [BlindSignatureDTO]
    func requestMeltQuote(mint: MintURL, amount: Int64, destination: String) async throws -> (quoteId: String, feeReserve: Int64, quotedAmount: Int64?)
    func executeMelt(mint: MintURL, quoteId: String, inputs: [Proof], outputs: [BlindedOutput]) async throws -> (preimage: String, change: [BlindSignatureDTO]?)
    func checkMeltQuote(mint: MintURL, quoteId: String) async throws -> (state: MeltState, change: [BlindSignatureDTO]?)
    func swap(mint: MintURL, inputs: [Proof], outputs: [BlindedOutput]) async throws -> [BlindSignatureDTO]
    func mint(quoteId: String, outputs: [BlindedOutput]) async throws -> [BlindSignatureDTO]
    /// NUT-09 restore. Returns the mint's echoed `outputs` (the matched blinded
    /// messages, in response order) alongside the `promises` (blind signatures).
    /// `outputs[i].B_` identifies which submitted output `promises[i]` belongs to,
    /// so callers can pair each signature to the exact secret/r that produced it
    /// instead of guessing.
    func restore(mint: URL, outputs: [BlindedOutput]) async throws -> (outputs: [BlindedOutput], promises: [BlindSignatureDTO])
    func check(mint: URL, proofs: [ProofDTO]) async throws -> [CheckStateDTO]
    func fetchKeysetIds(mint: URL) async throws -> [String]
    func fetchKeyset(mint: URL, id: String) async throws -> Keyset

    /// NUT-02: Fetch the active keyset (incl. fee info) from a SPECIFIC mint.
    /// Cross-mint flows (receiving a foreign token) must use this, not the
    /// default-mint variant below.
    func fetchKeyset(mint: URL) async throws -> Keyset

    /// NUT-02: Fetch the active keyset including fee information
    func fetchKeyset() async throws -> Keyset
    
    /// NUT-02: Check the fee for a specific number of inputs
    func checkFees(forInputCount numInputs: Int) async throws -> Int64
}

public actor MintService {
    let mints: MintRepository
    let proofs: ProofService
    private let events: EventBus
    public let api: MintAPI
    let blinding: BlindingEngine
    let history: HistoryService
    private let outgoing: OutgoingTokenRepository
    /// Notes of requests whose reply has not been dealt with (see MintService+Recovery).
    let operations: PendingOperationRepository
    
    public init(mints: MintRepository, proofs: ProofService, events: EventBus, api: MintAPI, blinding: BlindingEngine, history: HistoryService,
                outgoing: OutgoingTokenRepository = InMemoryOutgoingTokenRepository(),
                operations: PendingOperationRepository = InMemoryPendingOperationRepository()) {
        self.mints = mints; self.proofs = proofs; self.events = events; self.api = api; self.blinding = blinding
        self.history = history
        self.outgoing = outgoing
        self.operations = operations
    }
    public func syncMints() async throws {
        // hook for fetching/updating mint metadata if needed
        for mint in try await mints.fetchAll() { events.emit(.mintSynced(mint.base)) }
    }
    
    /// After invoice is paid, fetch minted proofs (receive tokens).
    
    /// Ceiling on the melt fee reserve this wallet will sign inputs for without
    /// refusing: the larger of 10 sats or 2% of the amount (Lightning routing
    /// fees are typically ≤1%). The mint dictates `fee_reserve`, but accepting it
    /// unbounded let a malicious mint quote e.g. 50,000 sats of "fee" on a
    /// 100-sat invoice and silently keep the difference.
    public static func maxAcceptableFeeReserve(forAmount amount: Int64) -> Int64 {
        max(10, amount / 50)
    }

    /// Spend tokens (melt) with Change handling.
    /// Returns `.paid` when the Lightning payment settles, or `.pending` when the
    /// mint accepted the melt but the payment is still in flight after polling
    /// (inputs parked for later reconciliation — the caller should present this as
    /// "processing", not an error). Throws only on genuine failures: bad quote,
    /// excessive fee, insufficient funds, or a definitive `meltUnpaid`.
    @discardableResult
    public func spend(amount: Int64, from mint: MintURL, to destination: String) async throws -> MeltResult {
        guard amount > 0 else { throw CashuError.protocolError("Melt amount must be positive") }

        // 1. Get Quote & Fee Reserve
        let (quoteId, feeReserve, quotedAmount) = try await api.requestMeltQuote(mint: mint, amount: amount, destination: destination)

        // The mint decodes the invoice itself; if its quoted amount disagrees with
        // what the caller parsed client-side, one of the two is wrong (buggy local
        // parser, or a mint quoting more than the invoice asks). Refuse rather than
        // reserve/spend an amount the user never saw.
        if let quoted = quotedAmount, quoted != amount {
            throw CashuError.protocolError("Mint quoted \(quoted) sats for this invoice but the wallet expected \(amount) — aborting")
        }

        // Validate the mint-dictated fee before signing anything over: reject
        // negative values, values that would overflow the sum, and values above
        // the sanity ceiling.
        guard feeReserve >= 0 else {
            throw CashuError.protocolError("Mint quoted a negative fee reserve (\(feeReserve))")
        }
        let feeCap = Self.maxAcceptableFeeReserve(forAmount: amount)
        guard feeReserve <= feeCap else {
            throw CashuError.protocolError("Mint quoted an excessive fee reserve of \(feeReserve) sats for a \(amount) sat payment (max acceptable: \(feeCap)). Refusing to proceed.")
        }

        let (estimatedNeeded, overflowed) = amount.addingReportingOverflow(feeReserve)
        guard !overflowed else {
            throw CashuError.protocolError("Melt amount + fee overflows")
        }

        // 2. Reserve inputs covering the amount, the Lightning fee reserve and the
        // mint's own per-input fee (NUT-02). The input fee depends on how many
        // proofs get picked, so it is estimated for five and checked afterwards.
        let keyset = try await api.fetchKeyset(mint: mint)
        try keyset.requireAcceptableFee()
        let (toReserve, tooLarge) = estimatedNeeded.addingReportingOverflow(keyset.calculateFee(forInputCount: 5))
        guard !tooLarge else { throw CashuError.insufficientFunds }
        let inputs = try await proofs.reserve(amount: toReserve, mint: mint)
        let totalInput = inputs.map(\.amount).reduce(0, +)
        let inputFee = keyset.calculateFee(forInputCount: inputs.count)

        // PHASE A — Prepare change outputs. Any failure here happens BEFORE the melt
        // is submitted, so the inputs are untouched at the mint and safe to release.
        let outputs: [BlindedOutput]
        var changeParts: [Int64] = []
        do {
            guard totalInput - inputFee >= estimatedNeeded else { throw CashuError.insufficientFunds }
            // NUT-08: the change is whatever is left once the real Lightning fee
            // is known, which can be anything up to the whole reserve. Send
            // enough blank outputs for the largest change possible (the fee
            // turning out to be zero): the mint fills in the amounts. Planning
            // them from the expected change (the old code) gave the mint too few
            // outputs when the fee came in lower, and the difference was lost.
            let largestChange = totalInput - inputFee - amount
            if largestChange > 0 {
                let count = Int64.bitWidth - largestChange.leadingZeroBitCount
                changeParts = Array(repeating: 1, count: count)
                outputs = try await blinding.blind(parts: changeParts, mint: mint)
            } else {
                outputs = []
            }
        } catch {
            try? await proofs.unreserve(inputs.map(\.id), mint: mint)
            throw error
        }

        // PHASE B — Submit the melt. Once this request leaves, the mint may consume
        // the inputs even if we never see a clean response. The ONLY case where we
        // return inputs to spendable is a definitive "unpaid"; a PENDING/ambiguous
        // outcome goes to polling (below), never silently spendable.
        var changeSigs: [BlindSignatureDTO]? = nil
        var settled = false
        // Noted before the request leaves, so that a payment still unsettled
        // when this call gives up (or the app is closed) can be finished later:
        // its change collected and its history entry settled.
        var note = await noteOperation(kind: .melt, mint: mint, outputs: outputs, inputs: inputs,
                                       amount: amount, meltQuoteId: quoteId)
        do {
            (_, changeSigs) = try await api.executeMelt(mint: mint, quoteId: quoteId, inputs: inputs, outputs: outputs)
            settled = true   // mint returned PAID synchronously
        } catch CashuError.meltUnpaid {
            try? await proofs.unreserve(inputs.map(\.id), mint: mint)
            await forget(note)
            throw CashuError.meltUnpaid
        } catch where error.provesRequestNotExecuted {
            // The mint refused the melt outright, or the request never reached it.
            // Nothing was executed, so release the inputs now instead of polling a
            // quote that was never started.
            try? await proofs.unreserve(inputs.map(\.id), mint: mint)
            await forget(note)
            throw error
        } catch {
            // PENDING, timeout, or decode failure — the payment may be in flight.
            // Fall through to polling the melt quote to resolve it in-session.
            cocoLog("melt not settled synchronously (\(error)); polling melt quote…")
        }

        // PHASE B2 — Poll the NUT-05 melt quote until it settles. A small Lightning
        // payment routinely reports PENDING on the first call, so we give it a
        // window rather than surfacing that as a failure.
        if !settled {
            let outcome = await pollMeltUntilSettled(mint: mint, quoteId: quoteId)
            switch outcome {
            case .paid(let polledChange):
                changeSigs = polledChange
                settled = true
            case .unpaid:
                // Mint now reports the payment did not happen → safe to release.
                try? await proofs.unreserve(inputs.map(\.id), mint: mint)
                await forget(note)
                throw CashuError.meltUnpaid
            case .stillPending:
                // Genuinely unresolved after the window. Park the inputs and let the
                // next reconcilePending finish the job. This is NOT a
                // failure — the payment may still complete.
                try? await proofs.markPending(inputs.map(\.id), mint: mint)
                let entry = CashuTransaction(type: .melt, amount: amount, fee: 0, memo: "Payment processing", status: .pending)
                await history.add(entry)
                if note != nil {
                    note?.historyId = entry.id
                    if let note { try? await operations.save(note) }
                }
                return .pending
            }
        }

        // PHASE C — Payment settled PAID, so the inputs ARE spent. Finalize that
        // first; only then attempt change recovery. A change-processing failure must
        // never resurrect the spent inputs, so it is caught and logged, not thrown.
        //
        // A storage error here is logged, not thrown: the payment HAS been made,
        // and reporting it as failed would invite paying the invoice twice. The
        // repository keeps the new state in memory and writes it on its next save.
        do {
            try await proofs.markSpent(inputs.map(\.id), mint: mint)
        } catch {
            cocoLog("⚠️ Melt paid, but saving the spent inputs failed (will retry on next save): \(error)")
        }

        if let sigs = changeSigs, !sigs.isEmpty, !changeParts.isEmpty {
            do {
                // Unblind against the SAME outputs we sent to the mint — re-blinding
                // here would derive different secrets and corrupt the change proofs.
                let changeProofs = try await blinding.unblind(signatures: sigs, for: outputs, mint: mint)
                try await proofs.addNew(changeProofs)
                await forget(note)
            } catch {
                // The note stays, so the next reconciliation asks the mint for
                // the change signatures again.
                cocoLog("⚠️ Melt paid but the change could not be stored yet: \(error)")
            }
        } else {
            await forget(note)
        }

        // RECORD HISTORY — Fee is roughly (Inputs - Change - Sent Amount)
        let totalChange = (changeSigs?.map(\.amount).reduce(0, +) ?? 0)
        let actualFee = totalInput - totalChange - amount
        await history.add(CashuTransaction(type: .melt, amount: amount, fee: actualFee, memo: "Paid Lightning Invoice", status: .success))
        return .paid(feePaid: max(0, actualFee))
    }

    /// How long `spend` waits for a payment to settle before returning `.pending`,
    /// and how often it asks. Adjustable so tests need not wait 90 seconds.
    private var meltPollTimeout: TimeInterval = 90
    private var meltPollInterval: UInt64 = 2_000_000_000
    func setMeltPolling(timeout: TimeInterval, intervalNanoseconds: UInt64) {
        meltPollTimeout = timeout
        meltPollInterval = intervalNanoseconds
    }

    private enum MeltPollOutcome { case paid([BlindSignatureDTO]?); case unpaid; case stillPending }

    /// Poll the melt quote state until it resolves to PAID/UNPAID or the window
    /// elapses. Transient poll errors (network blips) are ignored and retried —
    /// only a definitive PAID/UNPAID ends the loop early. Runs on the actor, so a
    /// concurrent operation still can't touch the reserved inputs meanwhile.
    private func pollMeltUntilSettled(mint: MintURL, quoteId: String) async -> MeltPollOutcome {
        let interval = meltPollInterval
        let deadline = Date().addingTimeInterval(meltPollTimeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: interval)
            do {
                let (state, change) = try await api.checkMeltQuote(mint: mint, quoteId: quoteId)
                switch state {
                case .paid: return .paid(change)
                case .unpaid: return .unpaid
                case .pending, .unknown: continue
                }
            } catch {
                cocoLog("melt-quote poll error (will retry): \(error)")
                continue
            }
        }
        return .stillPending
    }

    /// Reconcile proofs parked as `.pending` by an ambiguous melt (NUT-07). For each,
    /// ask the mint its state: SPENT → the payment went through, finalize as spent;
    /// UNSPENT → the payment failed, return to spendable; PENDING → still in flight,
    /// leave for a later pass. Safe to call on launch and after network recovery.
    public func reconcilePending(mint: MintURL, now: Date = Date()) async throws {
        let pending = try await proofs.pendingProofs(mint: mint)
        var spentIds: [ProofId] = []
        var releaseIds: [ProofId] = []
        if !pending.isEmpty {
            (spentIds, releaseIds) = try await settlePendingProofs(pending, mint: mint)
        }
        // Then finish the requests those proofs belonged to: collect the change
        // (and, for a send, the token) the mint signed but never delivered.
        try await recoverOperations(mint: mint, spent: Set(spentIds), released: Set(releaseIds), now: now)
    }

    private func settlePendingProofs(_ pending: [Proof], mint: MintURL) async throws -> (spent: [ProofId], released: [ProofId]) {
        // A proof whose secret cannot be sent as text is skipped on its own; it
        // must not stop the others from being settled.
        let dtos: [ProofDTO] = pending.compactMap { p in
            guard let secretStr = String(data: p.secret, encoding: .utf8) else { return nil }
            return ProofDTO(amount: p.amount, secret: secretStr, C: p.C, id: p.keysetId)
        }
        guard !dtos.isEmpty else { return ([], []) }

        // NUT-07 checkstate identifies proofs by Y = hash_to_curve(secret) —
        // match the response BY Y, never positionally (a reordering mint must
        // not finalize the wrong proof).
        let states = try await api.check(mint: mint, proofs: dtos)
        let stateByY = Dictionary(states.map { ($0.Y.lowercased(), $0.state) },
                                  uniquingKeysWith: { first, _ in first })

        var spentIds: [ProofId] = []
        var releaseIds: [ProofId] = []
        for proof in pending {
            guard let y = try? cashu_Y_hex(secret: proof.secret),
                  let state = stateByY[y] else { continue }
            switch state {
            case .spent:   spentIds.append(proof.id)
            case .unspent: releaseIds.append(proof.id)
            case .pending: break
            }
        }
        if !spentIds.isEmpty { try await proofs.markSpent(spentIds, mint: mint) }
        if !releaseIds.isEmpty { try await proofs.unreserve(releaseIds, mint: mint) }
        return (spentIds, releaseIds)
    }
    
    // MARK: - Ecash Operations
    
    /// Create a token string for a specific amount.
    /// This effectively "spends" the funds from your wallet and returns them as a token string.
    public func createToken(amount: Int64, from mint: MintURL, memo: String? = nil, tokenVersion: TokenVersion = .v3) async throws -> String {
        // NUT-02: Fetch keyset to get dynamic fee info — from the mint we are
        // actually spending at, not the default mint (their fees can differ).
        guard amount > 0 else { throw CashuError.protocolError("Token amount must be positive") }
        let keyset = try await api.fetchKeyset(mint: mint)
        try keyset.requireAcceptableFee()
        
        // Estimate fee for ~5 inputs as initial guess (will be refined after reserve)
        let estimatedFee = keyset.calculateFee(forInputCount: 5)
        let (toReserve, tooLarge) = amount.addingReportingOverflow(estimatedFee)
        guard !tooLarge else { throw CashuError.insufficientFunds }
        let inputs = try await proofs.reserve(amount: toReserve, mint: mint)

        // PHASE A — Everything before the swap request leaves the device. A failure
        // here means the mint never saw the inputs, so releasing them is safe.
        let tokenParts: [Int64]
        let allParts: [Int64]
        let allOutputs: [BlindedOutput]
        let actualFee: Int64
        do {
            let totalInput = inputs.map(\.amount).reduce(0, +)

            // NUT-02: Calculate actual fee based on number of inputs and keyset fee
            actualFee = keyset.calculateFee(forInputCount: inputs.count)

            // Calculate change so everything balances EXACTLY
            // Available = Input - Fee. Token = amount. Change = Remainder.
            let changeAmt = totalInput - actualFee - amount

            guard changeAmt >= 0 else {
                // If our initial estimate was too low and we picked too many small
                // inputs, we might be short. Fail and let the user retry.
                throw CashuError.insufficientFunds
            }

            tokenParts = try await blinding.planOutputs(amount: amount, mint: mint)
            let changeParts = (changeAmt > 0) ? try await blinding.planOutputs(amount: changeAmt, mint: mint) : []
            allParts = tokenParts + changeParts

            // Blind ONCE (blinding twice would derive a second, different set of
            // secrets and unblind against the wrong factors, producing invalid proofs).
            allOutputs = try await blinding.blind(parts: allParts, mint: mint)
        } catch {
            try? await proofs.unreserve(inputs.map(\.id), mint: mint)
            throw error
        }

        // PHASE B — Submit the swap. Two kinds of failure:
        //  • The mint refused, or the request never reached it: nothing was
        //    executed, so the inputs are released straight away (an offline send
        //    must not hide funds until the next launch).
        //  • Anything else (timeout, dropped connection, 5xx, unreadable reply):
        //    the mint may have consumed the inputs, so they are parked `.pending`
        //    for NUT-07 reconciliation — never returned to spendable.
        //    The note written here is what lets reconciliation then fetch the
        //    signatures for exactly these outputs.
        let note = await noteOperation(kind: .send, mint: mint, outputs: allOutputs, inputs: inputs,
                                       tokenOutputCount: tokenParts.count, amount: amount)
        let signatures: [BlindSignatureDTO]
        do {
            signatures = try await api.swap(mint: mint, inputs: inputs, outputs: allOutputs)
        } catch where error.provesRequestNotExecuted {
            try? await proofs.unreserve(inputs.map(\.id), mint: mint)
            await forget(note)
            throw error
        } catch {
            try? await proofs.markPending(inputs.map(\.id), mint: mint)
            throw error
        }

        // PHASE C — The mint answered: the swap happened and the inputs are spent.
        // Failures past this point must not resurrect them.
        let allProofs: [Proof]
        do {
            allProofs = try await blinding.unblind(signatures: signatures, for: allOutputs, mint: mint)
            guard allProofs.map(\.amount) == allParts else {
                throw CashuError.protocolError("The mint did not sign the amounts that were requested")
            }
        } catch {
            // Inputs are spent at the mint; the swapped-for proofs are recoverable
            // via a seed restore scan. Marking spent keeps local state truthful.
            try? await proofs.markSpent(inputs.map(\.id), mint: mint)
            throw error
        }

        let tokenCount = tokenParts.count
        let tokenProofs = Array(allProofs.prefix(tokenCount))
        let changeProofs = Array(allProofs.suffix(from: tokenCount))

        // The token comes first: from here on it is the only handle on this
        // money, so it is written to disk before anything else can fail or the
        // app can be closed. If it cannot be built (a keyset ID the chosen
        // format cannot carry), the proofs go back into this wallet instead of
        // being dropped.
        let token: String
        do {
            token = try TokenHelper.serialize(tokenProofs, mint: mint, memo: memo, version: tokenVersion)
        } catch {
            try? await proofs.addNew(tokenProofs + changeProofs)
            await forget(note)
            try? await proofs.markSpent(inputs.map(\.id), mint: mint)
            throw error
        }
        do {
            // Linked to the note: if the app dies before the note is removed,
            // recovery sees the token is already saved and collects only the change.
            try await outgoing.save(OutgoingToken(token: token, amount: amount, mint: mint, memo: memo, operationId: note?.id))
            events.emit(.outgoingTokensUpdated)
        } catch {
            // Still returned below — the caller holds it for this session. The
            // note goes now, while the inputs are still reserved, so recovery can
            // never put this token's proofs into the balance as well.
            cocoLog("⚠️ Token created, but it could not be saved to disk: \(error)")
            await forget(note)
        }

        // Store change, mark inputs spent. The swap has happened, so a storage
        // error must not stop the token from being returned — it exists nowhere
        // else. The repository keeps the new state in memory and writes it on its
        // next save; the change is also recoverable from the seed.
        do {
            if !changeProofs.isEmpty { try await proofs.addNew(changeProofs) }
            try await proofs.markSpent(inputs.map(\.id), mint: mint)
        } catch {
            cocoLog("⚠️ Token created, but saving the wallet failed (will retry on next save): \(error)")
            try? await proofs.markSpent(inputs.map(\.id), mint: mint)
        }
        await forget(note)

        await history.add(CashuTransaction(
            type: .sendEcash,
            amount: amount,
            fee: actualFee,
            memo: "Created Token",
            status: .success
        ))

        return token
    }

    // MARK: - Tokens not yet handed over

    /// Tokens created and not yet marked as shared, oldest first.
    public func outgoingTokens() async throws -> [OutgoingToken] {
        try await outgoing.fetchAll().sorted { $0.createdAt < $1.createdAt }
    }

    /// Forget a saved token: the user confirmed it was handed over, or it has
    /// been taken back into the wallet. This does not move any money.
    public func removeOutgoingToken(id: UUID) async throws {
        try await outgoing.delete(id: id)
        events.emit(.outgoingTokensUpdated)
    }
}
