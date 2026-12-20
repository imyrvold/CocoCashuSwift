import Foundation

/// Lightning deposits (NUT-04): request an invoice, and once it is paid turn the
/// quote into ecash — surviving app restarts, slow payments and lost replies.
///
/// Three rules keep a paid invoice from being lost:
///
/// 1. The deposit is saved before the invoice is handed to the caller.
/// 2. The blinded outputs are chosen once and their derivation indices are saved
///    before the mint request is sent. Every retry uses those same outputs.
/// 3. Before sending a mint request for outputs that were sent before, the wallet
///    asks the mint (NUT-09 restore) whether it already signed them. If it did,
///    the earlier reply was lost and the signatures are collected instead.
public actor DepositService {
    private let repo: DepositRepository
    private let api: MintAPI
    private let blinding: BlindingEngine
    private let proofs: ProofService
    private let mints: MintRepository
    private let history: HistoryService
    private let events: EventBus

    /// One check per quote at a time. A second caller (the poll loop and the
    /// "I've paid" button, say) joins the check already running instead of racing
    /// it into a second mint request.
    private var inFlight: [String: Task<DepositOutcome, Error>] = [:]

    public init(repo: DepositRepository, api: MintAPI, blinding: BlindingEngine,
                proofs: ProofService, mints: MintRepository, history: HistoryService, events: EventBus) {
        self.repo = repo
        self.api = api
        self.blinding = blinding
        self.proofs = proofs
        self.mints = mints
        self.history = history
        self.events = events
    }

    // MARK: - Creating and listing

    /// Ask `mint` for an invoice for `amount` sats. The deposit is on disk before
    /// this returns; if it cannot be saved this throws and no invoice is returned,
    /// so the user is never shown an invoice the wallet could not later claim.
    public func create(amount: Int64, mint: MintURL) async throws -> Deposit {
        guard amount > 0 else { throw CashuError.protocolError("Deposit amount must be positive") }
        let quote = try await api.requestMintQuote(mint: mint, amount: amount)
        guard let quoteId = quote.quoteId, !quoteId.isEmpty else {
            throw CashuError.protocolError("The mint returned an invoice without a quote ID")
        }
        let deposit = Deposit(
            quoteId: quoteId,
            mint: mint,
            amount: amount,
            invoice: quote.invoice.trimmingCharacters(in: .whitespacesAndNewlines),
            expiresAt: quote.expiresAt
        )
        try await repo.save(deposit)
        events.emit(.depositsUpdated)
        return deposit
    }

    /// Deposits that still need attention (unpaid, or paid but not minted), newest first.
    public func openDeposits() async throws -> [Deposit] {
        try await repo.fetchAll().filter(\.isOpen).sorted { $0.createdAt > $1.createdAt }
    }

    public func deposit(quoteId: String) async throws -> Deposit? {
        try await repo.fetch(quoteId: quoteId)
    }

    /// Forget a deposit. Refused once the invoice has been seen paid or a mint
    /// request has been sent for it — at that point the record is the only route
    /// to the money.
    public func discard(quoteId: String) async throws {
        guard let deposit = try await repo.fetch(quoteId: quoteId) else { return }
        if deposit.status == .paid || (deposit.isOpen && deposit.outputs != nil) {
            throw CashuError.protocolError("This deposit has been paid and cannot be discarded until its tokens are received")
        }
        try await repo.delete(quoteId: quoteId)
        events.emit(.depositsUpdated)
    }

    // MARK: - Checking and minting

    /// Check one deposit and, if its invoice has been paid, mint the tokens.
    /// Safe to call repeatedly and concurrently. Throws when the mint cannot be
    /// asked or the mint request fails; the deposit stays open and the next call
    /// picks up where this one stopped.
    public func checkAndMint(quoteId: String) async throws -> DepositOutcome {
        if let running = inFlight[quoteId] { return try await running.value }
        let task = Task { try await self.process(quoteId: quoteId) }
        inFlight[quoteId] = task
        defer { inFlight[quoteId] = nil }
        return try await task.value
    }

    /// Check every open deposit. Call at launch and when the app returns to the
    /// foreground. Best-effort: a deposit whose mint is unreachable stays open.
    /// Returns the number of deposits completed by this pass.
    @discardableResult
    public func resumeAll() async -> Int {
        guard let open = try? await openDeposits() else { return 0 }
        var completed = 0
        for deposit in open {
            if case .completed? = try? await checkAndMint(quoteId: deposit.quoteId) { completed += 1 }
        }
        return completed
    }

    private func save(_ deposit: Deposit) async throws {
        try await repo.save(deposit)
        events.emit(.depositsUpdated)
    }

    private static func outcome(for status: Deposit.Status, amount: Int64) -> DepositOutcome? {
        switch status {
        case .completed: return .completed(amount: amount)
        case .expired: return .expired
        case .issuedElsewhere: return .issuedElsewhere
        case .awaitingPayment, .paid: return nil
        }
    }

    /// Fresh outputs can collide with ones the mint has signed before when the
    /// derivation counter is behind (a wallet restored without a scan). Each
    /// round moves the counter on, so a few rounds get past the used stretch.
    private static let maxRounds = 8

    private func process(quoteId: String) async throws -> DepositOutcome {
        guard var deposit = try await repo.fetch(quoteId: quoteId) else { throw CashuError.invalidQuote }
        if let done = Self.outcome(for: deposit.status, amount: deposit.amount) { return done }

        var lastError: Error = CashuError.protocolError("Deposit could not be completed")
        var mustReplaceOutputs = false

        for _ in 0..<Self.maxRounds {
            // 1. If outputs were sent before with an unknown result, ask the mint
            //    whether it already signed them — before sending anything again.
            //    Any still-unspent proofs found are stored right away.
            var alreadySigned = 0
            if let plan = deposit.outputs {
                alreadySigned = try await collectExistingSignatures(for: deposit, plan: plan)
            }

            // 2. Where does the quote stand?
            switch try await api.checkMintQuote(mint: deposit.mint, quoteId: quoteId) {
            case .unpaid:
                if let expiry = deposit.expiresAt, expiry < .now, deposit.outputs == nil {
                    deposit.status = .expired
                    try await save(deposit)
                    return .expired
                }
                return .awaitingPayment
            case .unknown:
                return .awaitingPayment
            case .issued:
                if alreadySigned > 0 {
                    // The quote is issued and this deposit's outputs are signed:
                    // an earlier reply was lost, and step 1 has collected it.
                    return try await complete(&deposit)
                }
                // Issued, but to outputs this record does not know about.
                deposit.status = .issuedElsewhere
                deposit.outputs = nil
                try await save(deposit)
                return .issuedElsewhere
            case .paid:
                break
            }

            // Paid and not issued. If the planned outputs are signed anyway, those
            // signatures belong to something else (the derivation counter was
            // behind, e.g. a seed imported without a scan) and the mint will
            // refuse them — this deposit needs outputs of its own.
            if deposit.outputs != nil, alreadySigned > 0 || mustReplaceOutputs {
                deposit.outputs = nil
            }
            mustReplaceOutputs = false
            if deposit.status != .paid || deposit.outputs == nil {
                deposit.status = .paid
                try await save(deposit)
            }

            // 3. Mint, with the planned outputs if there are any.
            let outputs: [BlindedOutput]
            if let plan = deposit.outputs {
                outputs = try await rebuildOutputs(plan, mint: deposit.mint)
            } else {
                let parts = try await blinding.planOutputs(amount: deposit.amount, mint: deposit.mint)
                outputs = try await blinding.blind(parts: parts, mint: deposit.mint)
                let indices = outputs.compactMap(\.index)
                if indices.count == outputs.count, let keysetId = outputs.first?.id {
                    // Saved BEFORE the request leaves: after this point the reply
                    // may be lost and the outputs must be reproducible.
                    deposit.outputs = Deposit.OutputPlan(keysetId: keysetId, indices: indices, amounts: outputs.map(\.amount))
                    try await save(deposit)
                }
            }

            do {
                let signatures = try await api.requestTokens(quoteId: quoteId, blindedMessages: outputs, mint: deposit.mint)
                let minted = try await blinding.unblind(signatures: signatures, for: outputs, mint: deposit.mint)
                guard minted.count == outputs.count, minted.map(\.amount).reduce(0, +) == deposit.amount else {
                    // The mint signed, but something did not verify. The plan stays
                    // saved, so the next check re-fetches the signatures.
                    throw CashuError.protocolError("The mint's signatures for this deposit could not all be verified")
                }
                try await proofs.addNew(minted)
                return try await complete(&deposit)
            } catch where Self.isOutputCollision(error) {
                // "Already signed" for outputs that are not this quote's. Go round
                // again with different outputs.
                lastError = error
                mustReplaceOutputs = true
                continue
            }
            // Any other failure — refused, unreachable, or no answer — is thrown
            // with the plan still saved, so the next check resumes from step 1.
        }
        throw lastError
    }

    private static func isOutputCollision(_ error: Error) -> Bool {
        if let code = error.mintErrorCode { return code == 10002 || code == 11004 }
        return false
    }

    private func complete(_ deposit: inout Deposit) async throws -> DepositOutcome {
        deposit.status = .completed
        deposit.outputs = nil
        try await save(deposit)
        try? await mints.upsert(Mint(base: deposit.mint))
        await history.add(CashuTransaction(type: .mint, amount: deposit.amount, fee: 0, memo: "Minted via Lightning", status: .success))
        return .completed(amount: deposit.amount)
    }

    // MARK: - Outputs

    /// Re-derive the exact outputs a plan describes (same B_, secret and r).
    private func rebuildOutputs(_ plan: Deposit.OutputPlan, mint: MintURL) async throws -> [BlindedOutput] {
        guard plan.indices.count == plan.amounts.count else {
            throw CashuError.protocolError("Deposit output plan is inconsistent")
        }
        let derived = try await blinding.deriveForRestore(indices: plan.indices, mint: mint, keysetID: plan.keysetId)
        guard derived.outputs.count == plan.indices.count else {
            throw CashuError.cryptoError("Could not re-derive the deposit's outputs")
        }
        return try zip(plan.indices, plan.amounts).enumerated().map { offset, pair in
            let (index, amount) = pair
            guard let (secret, r) = derived.secrets[index] else {
                throw CashuError.cryptoError("Could not re-derive the deposit's outputs")
            }
            return BlindedOutput(amount: amount, B_: derived.outputs[offset].B_, id: plan.keysetId,
                                 secret: secret, r: r, index: index)
        }
    }

    /// NUT-09: fetch any signatures the mint already made over the planned
    /// outputs and store the resulting proofs that are still unspent. Returns how
    /// many of the planned outputs the mint has signed (zero: none).
    private func collectExistingSignatures(for deposit: Deposit, plan: Deposit.OutputPlan) async throws -> Int {
        let outputs = try await rebuildOutputs(plan, mint: deposit.mint)
        let byB = Dictionary(outputs.map { ($0.B_, $0) }, uniquingKeysWith: { first, _ in first })

        let (echoed, promises) = try await api.restore(
            mint: deposit.mint,
            outputs: outputs.map { BlindedOutput(amount: $0.amount, B_: $0.B_, id: $0.id) }
        )
        guard !promises.isEmpty else { return 0 }

        // Pair each signature with the output it was made for by the echoed B_.
        var found: [Proof] = []
        for (echo, promise) in zip(echoed, promises) {
            guard let output = byB[echo.B_] else { continue }
            // One signature that does not verify must not hide the others.
            if let proofs = try? await blinding.unblind(signatures: [promise], for: [output], mint: deposit.mint) {
                found += proofs
            }
        }
        guard !found.isEmpty else { return 0 }

        // Only proofs the mint still considers unspent are money. (When the
        // counter was behind, these can be old proofs spent long ago.)
        let dtos = found.compactMap { proof -> ProofDTO? in
            guard let secret = String(data: proof.secret, encoding: .utf8) else { return nil }
            return ProofDTO(amount: proof.amount, secret: secret, C: proof.C, id: proof.keysetId)
        }
        let states = try await api.check(mint: deposit.mint, proofs: dtos)
        let stateByY = Dictionary(states.map { ($0.Y.lowercased(), $0.state) }, uniquingKeysWith: { first, _ in first })
        let unspent = found.filter { proof in
            guard let y = try? cashu_Y_hex(secret: proof.secret) else { return false }
            return stateByY[y] == .unspent
        }
        if !unspent.isEmpty { try await proofs.addNew(unspent) }
        return found.count
    }
}
