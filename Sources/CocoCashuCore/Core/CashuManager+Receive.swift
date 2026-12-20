import Foundation

/// What a token says about itself, read without contacting any mint.
public struct TokenSummary: Sendable, Equatable {
    public let mint: URL
    public let amount: Int64
}

/// Receiving ecash: a pasted or scanned token is swapped at its own mint for
/// fresh proofs that only this wallet knows.
///
/// There is no DLEQ check on the incoming proofs, on purpose: the swap happens
/// at once and the mint itself decides whether they are good. The signatures
/// the mint returns ARE checked (`unblind`). A DLEQ check on incoming proofs
/// would only matter for holding a token without swapping it, which this wallet
/// never does.
public extension CashuManager {

    // MARK: - Receive (Swap) Logic

    /// Read a token's mint and face value without receiving it, so the user can
    /// be asked before ecash from an unfamiliar mint is accepted. Throws for
    /// anything `receive` would refuse to parse.
    func summary(ofToken token: String) throws -> TokenSummary {
        let (proofs, mintUrl) = try TokenParser.parse(token)
        var total: Int64 = 0
        for p in proofs {
            guard p.amount > 0 else { throw CashuError.invalidToken }
            let (sum, overflow) = total.addingReportingOverflow(p.amount)
            guard !overflow else { throw CashuError.invalidToken }
            total = sum
        }
        return TokenSummary(mint: MintSelection.canonical(mintUrl), amount: total)
    }

    /// Swap `token` into the wallet. Returns the amount received, after the
    /// mint's swap fee.
    @discardableResult
    func receive(token: String) async throws -> Int64 {
        let api = mintService.api
        cocoLog("📥 RECEIVE: Processing token...")
        
        // 1. Parse the Token
        // We decode the string to get the proofs and the Mint URL.
        let (parsedProofs, parsedMint) = try TokenParser.parse(token)
        // One spelling per mint from here on (see `MintSelection.canonical`).
        let mintUrl = MintSelection.canonical(parsedMint)
        let proofs = parsedProofs.map { proof -> Proof in
            var p = proof
            p.mint = mintUrl
            return p
        }

        // Every proof amount must be positive, and the total must not overflow —
        // a crafted token with a negative or Int64.max amount would otherwise
        // corrupt fee math or trap the app.
        var totalAmount: Int64 = 0
        for p in proofs {
            guard p.amount > 0 else { throw CashuError.invalidToken }
            let (sum, overflow) = totalAmount.addingReportingOverflow(p.amount)
            guard !overflow else { throw CashuError.invalidToken }
            totalAmount = sum
        }

        // NUT-02: the swap fee is dictated by the keyset's input_fee_ppk, not a fixed
        // guess. Hardcoding 1 made outputs short by 1 on zero-fee mints (e.g. cashu.cz),
        // so the mint rejected the swap as "not balanced" (code 11000).
        // Fetch it from the TOKEN's mint — the fee keyset, blinding keyset, and swap
        // endpoint must all be the same mint or a foreign token's receive derives
        // outputs against one server and submits proofs to another.
        let keyset = try await api.fetchKeyset(mint: mintUrl)
        let estimatedFee = keyset.calculateFee(forInputCount: proofs.count)
        let amountToReceive = totalAmount - estimatedFee

        guard amountToReceive > 0 else {
            throw CashuError.cryptoError("Fee (\(estimatedFee)) exceeds token value (\(totalAmount))")
        }

        cocoLog("📥 RECEIVE: Input \(totalAmount) - Fee \(estimatedFee) = \(amountToReceive) sats")
        
        // 4. Split into powers of 2 (Standard Cashu Logic)
        // e.g. If amountToReceive is 3, this returns [1, 2]
        let outputAmounts = TokenParser.splitIntoPowersOf2(amountToReceive)

        // 5-7. Blind → Swap → Unblind, with self-healing on output collisions.
        // If the mint reports our blinded outputs as already-signed/pending (NUT-13
        // index reuse, e.g. after a counter reset), re-derive with fresh indices and
        // retry — each blind() reserves a new counter range, so the outputs differ.
        let maxAttempts = 8
        var lastError: Error?
        for attempt in 1...maxAttempts {
            do {
                let blindedOutputs = try await blinding.blind(parts: outputAmounts, mint: mintUrl)
                // Noted before the swap leaves: if the reply is lost, the token is
                // spent at the mint and these outputs are the only way to the
                // money. Reconciliation fetches their signatures later.
                let note = await mintService.beginReceive(mint: mintUrl, outputs: blindedOutputs, amount: amountToReceive)
                let signatures: [BlindSignatureDTO]
                do {
                    signatures = try await api.swap(mint: mintUrl, inputs: proofs, outputs: blindedOutputs)
                } catch {
                    // Refused or never sent: nothing to recover. Anything else
                    // (timeout, dropped reply) keeps the note.
                    if error.provesRequestNotExecuted { await mintService.endOperation(id: note) }
                    throw error
                }
                let newProofs = try await blinding.unblind(signatures: signatures, for: blindedOutputs, mint: mintUrl)
                // The mint must sign exactly what was asked for. If it did not,
                // nothing is recorded as received; the note stays, and
                // reconciliation collects whatever does verify.
                guard newProofs.map(\.amount) == outputAmounts else {
                    throw CashuError.protocolError("The mint did not sign the amounts that were requested")
                }

                try await proofService.addNew(newProofs)
                await mintService.endOperation(id: note)
                // Remember this mint: multi-mint operations (scan-all,
                // reconcile-all, balance breakdown) must find it later even if
                // these proofs get spent.
                await registerMint(mintUrl)
                await history.add(CashuTransaction(type: .receiveEcash, amount: amountToReceive, fee: estimatedFee, memo: "Received Ecash", status: .success))
                events.emit(.proofsUpdated(mint: mintUrl))
                cocoLog("✅ CLAIM COMPLETE: Added \(amountToReceive) sats to wallet.")
                return amountToReceive
            } catch {
                lastError = error
                if TokenParser.isOutputCollision(error), attempt < maxAttempts {
                    cocoLog("⚠️ RECEIVE: outputs collided (attempt \(attempt)/\(maxAttempts)) — retrying with fresh derivation indices…")
                    continue
                }
                throw error
            }
        }
        throw lastError ?? CashuError.network("Receive failed after \(maxAttempts) attempts")
    }
}

/// Reading untrusted token text.
enum TokenParser {
    /// True when the mint rejects our *outputs* as already-signed or pending
    /// (NUT-13 index reuse), which a fresh re-derivation can recover from.
    static func isOutputCollision(_ error: Error) -> Bool {
        // Prefer the mint's typed NUT error code; the text match below is only a
        // fallback for mints that omit `code` from the error body.
        if let code = error.mintErrorCode { return code == 11004 || code == 10002 }
        let s = String(describing: error).lowercased()
        return s.contains("11004")               // outputs are pending
            || s.contains("10002")               // blinded message already signed
            || s.contains("outputs are pending")
            || s.contains("already signed")
            || s.contains("already been signed")
    }
    
    // MARK: - Token Parsing Helper

    /// Bounds on untrusted pasted/scanned tokens: without them a crafted blob with
    /// millions of proofs is fully decoded and then drives a keyset-fetch/blind/swap
    /// loop — a memory-and-network DoS from one paste.
    private static let maxTokenLength = 100_000
    private static let maxProofCount = 512

    static func parse(_ token: String) throws -> ([Proof], URL) {
        // 1. Basic Validation
        guard token.count > 6, token.count <= Self.maxTokenLength else {
            throw CashuError.invalidToken
        }

        // 2. Dispatch by NUT-00 version: cashuA = V3 (base64 JSON),
        //    cashuB = V4 (base64 CBOR — what Minibits/cashu.me send by default).
        if token.hasPrefix("cashuB") {
            return try parseTokenV4(token)
        }
        guard token.lowercased().hasPrefix("cashu") else {
            throw CashuError.invalidToken
        }
        return try parseTokenV3(token)
    }

    private static func parseTokenV4(_ token: String) throws -> ([Proof], URL) {
        let decoded = try TokenV4Helper.deserialize(token)
        guard decoded.proofs.count <= Self.maxProofCount,
              let url = URL(string: decoded.mint) else {
            throw CashuError.invalidToken
        }
        // V4 tokens carry a unit; this wallet only handles sats.
        if let unit = decoded.unit, unit.lowercased() != "sat" {
            throw CashuError.protocolError("Unsupported token unit '\(unit)' — only sat is supported")
        }
        try RealMintAPI.requireSecure(url)

        let proofs: [Proof] = decoded.proofs.compactMap { p in
            guard let secretData = p.secret.data(using: .utf8) else { return nil }
            return Proof(
                amount: p.amount,
                mint: url,
                secret: secretData,
                C: p.C,
                keysetId: p.keysetId
            )
        }
        guard !proofs.isEmpty else { throw CashuError.invalidToken }
        return (proofs, url)
    }

    private static func parseTokenV3(_ token: String) throws -> ([Proof], URL) {
        // Remove Prefix & Base64 Decode
        let idx = token.index(token.startIndex, offsetBy: 6) // Skip "cashuA"
        let b64 = String(token[idx...])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        // Add padding if needed
        let padded = b64.padding(toLength: ((b64.count + 3) / 4) * 4, withPad: "=", startingAt: 0)

        guard let data = Data(base64Encoded: padded) else {
            throw CashuError.invalidToken
        }

        // Decode JSON (NUT-00 standard)
        struct TokenV3: Decodable {
            struct TokenEntry: Decodable {
                let mint: String?
                let proofs: [DecodeProof]
            }
            let token: [TokenEntry]
            let unit: String?
        }

        // Temporary struct to decode proofs safely
        struct DecodeProof: Decodable {
            let amount: Int64
            let secret: String // Secret comes as a string in JSON
            let C: String
            let id: String?
        }

        let root = try JSONDecoder().decode(TokenV3.self, from: data)
        guard let entry = root.token.first, let mintString = entry.mint, let url = URL(string: mintString) else {
            throw CashuError.invalidToken
        }
        guard entry.proofs.count <= Self.maxProofCount else {
            throw CashuError.invalidToken
        }
        // Like V4: this wallet only handles sats.
        if let unit = root.unit, unit.lowercased() != "sat" {
            throw CashuError.protocolError("Unsupported token unit '\(unit)' — only sat is supported")
        }
        // A token naming an http:// mint is either broken or a downgrade attempt;
        // refuse it explicitly instead of failing later with an opaque error.
        try RealMintAPI.requireSecure(url)

        // Convert to your App's Proof Model. NUT-00 secrets are plain UTF-8
        // strings — do NOT try base64 first: a 64-char hex secret is coincidentally
        // valid base64 and would silently decode into garbage bytes, making the
        // proof unspendable at the mint.
        let proofs = entry.proofs.compactMap { p -> Proof? in
            guard let secretData = p.secret.data(using: .utf8) else { return nil }
            return Proof(
                amount: p.amount,
                mint: url,
                secret: secretData,
                C: p.C,
                keysetId: p.id ?? ""
            )
        }

        return (proofs, url)
    }
    
    static func splitIntoPowersOf2(_ amount: Int64) -> [Int64] {
        var parts: [Int64] = []
        var v = amount
        var power: Int64 = 1
        while v > 0 {
            if (v & 1) == 1 { parts.append(power) }
            v >>= 1
            power <<= 1
        }
        return parts
    }
    
}
