import Foundation

/// Finishing requests whose reply never arrived.
extension MintService {

    /// How long a receive is left alone before it is looked at here. The request
    /// itself gives up after 15 seconds, so anything older is not in flight.
    static let receiveSettleTime: TimeInterval = 120

    // MARK: - Notes

    /// Note a request that is about to be sent. Returns nil — and the request
    /// simply goes ahead without a note — when the outputs carry no derivation
    /// indices or the note cannot be saved; a seed scan still covers that case.
    func noteOperation(kind: PendingOperation.Kind, mint: MintURL, outputs: [BlindedOutput],
                       inputs: [Proof] = [], tokenOutputCount: Int = 0, amount: Int64,
                       meltQuoteId: String? = nil) async -> PendingOperation? {
        let indices = outputs.compactMap(\.index)
        guard indices.count == outputs.count else { return nil }
        guard !outputs.isEmpty || kind == .melt else { return nil }
        let operation = PendingOperation(
            kind: kind, mint: mint, keysetId: outputs.first?.id ?? "",
            indices: indices, amounts: outputs.map(\.amount),
            inputIds: inputs.map(\.id), inputTotal: inputs.map(\.amount).reduce(0, +),
            tokenOutputCount: tokenOutputCount, amount: amount, meltQuoteId: meltQuoteId)
        do {
            try await operations.save(operation)
            return operation
        } catch {
            cocoLog("⚠️ Could not note the operation (a restore scan still covers it): \(error)")
            return nil
        }
    }

    func forget(_ operation: PendingOperation?) async {
        guard let operation else { return }
        try? await operations.delete(id: operation.id)
    }

    /// Note a received token's swap before it is sent. Pass the returned ID to
    /// `endOperation` once the new proofs are stored, or when the mint refused.
    public func beginReceive(mint: MintURL, outputs: [BlindedOutput], amount: Int64) async -> UUID? {
        await noteOperation(kind: .receive, mint: mint, outputs: outputs, amount: amount)?.id
    }

    public func endOperation(id: UUID?) async {
        guard let id else { return }
        try? await operations.delete(id: id)
    }

    /// Requests sent to a mint whose reply has not been dealt with.
    public func pendingOperations() async -> [PendingOperation] {
        ((try? await operations.fetchAll()) ?? []).sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: - Recovery

    /// For every noted request at `mint` whose own inputs are no longer in doubt,
    /// ask the mint whether it signed the request's outputs and collect what it
    /// did sign. `spent` and `released` are the inputs the NUT-07 pass has just
    /// settled, used to tell a paid melt from a failed one.
    func recoverOperations(mint: MintURL, spent: Set<ProofId>, released: Set<ProofId>, now: Date) async throws {
        let all = await pendingOperations().filter { MintSelection.key($0.mint) == MintSelection.key(mint) }
        guard !all.isEmpty else { return }

        // Inputs still reserved belong to a request running right now; inputs
        // still pending have not been settled by the mint. Either way: not yet.
        let undecided = Set(try await (proofs.pendingProofs(mint: mint) + proofs.reservedProofs(mint: mint)).map(\.id))

        for operation in all {
            if operation.inputIds.contains(where: undecided.contains) { continue }
            let age = now.timeIntervalSince(operation.createdAt)
            if operation.kind == .receive, age < Self.receiveSettleTime { continue }

            // Which outputs to bring back. A send whose token was saved already
            // has its token: only the change is this wallet's.
            var wanted = Array(zip(operation.indices, operation.amounts))
            if operation.kind == .send {
                let saved = (try? await outgoingTokens()) ?? []
                if saved.contains(where: { $0.operationId == operation.id }) {
                    wanted = Array(wanted.dropFirst(operation.tokenOutputCount))
                }
            }

            var recovered: [Proof] = []
            var signedCount = 0
            if !wanted.isEmpty {
                (recovered, signedCount) = try await collectSigned(
                    mint: mint, keysetId: operation.keysetId,
                    indices: wanted.map(\.0), amounts: wanted.map(\.1))
                if !recovered.isEmpty { try await proofs.addNew(recovered) }
            }
            let total = recovered.map(\.amount).reduce(0, +)

            switch operation.kind {
            case .send:
                if total > 0 { cocoLog("Recovered \(total) sats from a send whose reply was lost") }
            case .receive:
                if total > 0 {
                    try? await mints.upsert(Mint(base: mint))
                    await history.add(CashuTransaction(type: .receiveEcash, amount: total, fee: 0, memo: "Received Ecash", status: .success))
                }
            case .melt:
                await settleMeltHistory(operation, change: total, changeSigned: signedCount > 0,
                                        spent: spent, released: released)
            }
            await forget(operation)
        }
    }

    /// Turn the "Payment processing" entry of a melt into its final result.
    private func settleMeltHistory(_ operation: PendingOperation, change: Int64, changeSigned: Bool,
                                   spent: Set<ProofId>, released: Set<ProofId>) async {
        guard let historyId = operation.historyId else { return }
        var paid: Bool?
        if changeSigned || operation.inputIds.contains(where: spent.contains) {
            paid = true
        } else if !operation.inputIds.isEmpty, operation.inputIds.allSatisfy(released.contains) {
            paid = false
        } else if let quoteId = operation.meltQuoteId,
                  let state = try? await api.checkMeltQuote(mint: operation.mint, quoteId: quoteId).state {
            if state == .paid { paid = true }
            if state == .unpaid { paid = false }
        }
        switch paid {
        case true?:
            let fee = max(0, operation.inputTotal - operation.amount - change)
            await history.settle(id: historyId, status: .success, fee: fee, memo: "Paid Lightning Invoice")
        case false?:
            await history.settle(id: historyId, status: .failed, fee: 0, memo: "Payment failed, funds returned")
        case nil:
            break
        }
    }

    /// NUT-09: re-derive the outputs at `indices`, ask the mint for any
    /// signatures it made over them, and return the resulting proofs the mint
    /// still considers unspent, with how many outputs it had signed at all.
    private func collectSigned(mint: MintURL, keysetId: String, indices: [UInt32], amounts: [Int64]) async throws -> (proofs: [Proof], signed: Int) {
        let derived = try await blinding.deriveForRestore(indices: indices, mint: mint, keysetID: keysetId)
        guard derived.outputs.count == indices.count else {
            throw CashuError.cryptoError("Could not re-derive the outputs of an unfinished operation")
        }
        var byB: [String: BlindedOutput] = [:]
        for (offset, index) in indices.enumerated() {
            guard let (secret, r) = derived.secrets[index] else { continue }
            let B_ = derived.outputs[offset].B_
            byB[B_] = BlindedOutput(amount: amounts[offset], B_: B_, id: keysetId, secret: secret, r: r, index: index)
        }

        let (echoed, promises) = try await api.restore(
            mint: mint,
            outputs: derived.outputs.enumerated().map { BlindedOutput(amount: amounts[$0.offset], B_: $0.element.B_, id: keysetId) })
        guard !promises.isEmpty else { return ([], 0) }

        var found: [Proof] = []
        for (echo, promise) in zip(echoed, promises) {
            guard let output = byB[echo.B_] else { continue }
            // One signature that does not verify must not hide the others.
            if let proofs = try? await blinding.unblind(signatures: [promise], for: [output], mint: mint) {
                found += proofs
            }
        }
        guard !found.isEmpty else { return ([], promises.count) }

        let dtos = found.compactMap { proof -> ProofDTO? in
            guard let secret = String(data: proof.secret, encoding: .utf8) else { return nil }
            return ProofDTO(amount: proof.amount, secret: secret, C: proof.C, id: proof.keysetId)
        }
        let states = try await api.check(mint: mint, proofs: dtos)
        let stateByY = Dictionary(states.map { ($0.Y.lowercased(), $0.state) }, uniquingKeysWith: { first, _ in first })
        let unspent = found.filter { proof in
            guard let y = try? cashu_Y_hex(secret: proof.secret) else { return false }
            return stateByY[y] == .unspent
        }
        return (unspent, promises.count)
    }
}
