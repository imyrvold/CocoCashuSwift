import Foundation

/// Pure, I/O-free proof bookkeeping shared by the in-memory and file-backed
/// repositories, so the two can't drift apart. Keyed by signature `C`, which
/// structurally dedupes proofs (the same signature can only exist once).
///
/// State rules, enforced here so no caller can break them:
///
///   unspent ──reserve──▶ reserved ──release──▶ unspent
///                           │
///                           ├──────────▶ pending ──release──▶ unspent
///                           │               │
///                           ▼               ▼
///                         spent ◀───────────┘        (spent is final)
///
/// - A proof is reserved only from `unspent`, and selection plus reservation is
///   one step, so two operations can never pick the same proof.
/// - `spent` is terminal for every state change. The one way back is
///   `insertMany` being handed the same proof as unspent, which callers only do
///   after the mint itself confirmed it unspent (NUT-07) during a restore.
/// - Releasing to `unspent` only applies to `reserved` and `pending` proofs.
struct ProofStore {
    private(set) var byC: [String: Proof] = [:]

    /// Every proof is stored under the canonical spelling of its mint URL, so
    /// one mint written two ways cannot become two balances. Proofs loaded from
    /// an older file are brought into line here.
    init(_ proofs: [Proof] = []) {
        for p in proofs { byC[p.C] = Self.canonical(p) }
    }

    private static func canonical(_ proof: Proof) -> Proof {
        var p = proof
        p.mint = MintSelection.canonical(proof.mint)
        return p
    }

    private static func sameMint(_ a: URL, _ b: URL) -> Bool {
        MintSelection.canonical(a) == MintSelection.canonical(b)
    }

    mutating func insert(_ proof: Proof) {
        byC[proof.C] = Self.canonical(proof)
    }

    mutating func insertMany(_ proofs: [Proof]) {
        for p in proofs.map(Self.canonical) {
            if var existing = byC[p.C] {
                // Known proof: refresh metadata. Revive it only from `spent`
                // (a restore found the mint still considers it unspent). A proof
                // that is `reserved` or `pending` belongs to an operation in
                // flight — flipping it to unspent here would let a second
                // operation submit the same proof.
                existing.mint = p.mint
                existing.keysetId = p.keysetId
                if existing.state == .spent && p.state == .unspent {
                    existing.state = .unspent
                    existing.reservedUntil = nil
                }
                byC[p.C] = existing
            } else {
                byC[p.C] = p
            }
        }
    }

    /// A reservation whose timeout has passed belongs to an operation that died
    /// without cleaning up. Whether it had already submitted the proofs is
    /// unknown, so they become `pending` — to be resolved by asking the mint
    /// (NUT-07) — and not `unspent`, which could put spent proofs back in the
    /// balance. Returns whether anything changed.
    @discardableResult
    mutating func expireReservations(now: Date) -> Bool {
        var changed = false
        for (key, proof) in byC where proof.state == .reserved {
            if let until = proof.reservedUntil, until < now {
                var p = proof
                p.state = .pending
                p.reservedUntil = nil
                byC[key] = p
                changed = true
            }
        }
        return changed
    }

    func proofs(state: ProofState, mint: MintURL?) -> [Proof] {
        byC.values.filter { p in
            p.state == state && (mint == nil || Self.sameMint(p.mint, mint!))
        }
    }

    /// Pick unspent proofs at `mint` covering `amount` (largest first) and mark
    /// them reserved, as ONE step. Throws `insufficientFunds`, changing nothing,
    /// when the unspent proofs do not cover the amount.
    mutating func reserve(amount: Int64, mint: MintURL, until: Date) throws -> [Proof] {
        var total: Int64 = 0
        var chosen: [Proof] = []
        // Ties broken by signature so the choice is deterministic.
        let candidates = proofs(state: .unspent, mint: mint)
            .sorted { ($0.amount, $0.C) > ($1.amount, $1.C) }
        for proof in candidates where total < amount {
            chosen.append(proof)
            total += proof.amount
        }
        guard total >= amount else { throw CashuError.insufficientFunds }
        for proof in chosen {
            var p = proof
            p.state = .reserved
            p.reservedUntil = until
            byC[p.C] = p
        }
        return chosen.map { var p = $0; p.state = .reserved; p.reservedUntil = until; return p }
    }

    private static func allows(from current: ProofState, to target: ProofState) -> Bool {
        switch (current, target) {
        case (.spent, _): return false                    // final
        case (_, .spent): return true
        case (.reserved, .unspent), (.pending, .unspent): return true
        case (.reserved, .pending), (.unspent, .pending): return true
        default: return false   // no-op moves, and unspent → reserved (only `reserve` does that)
        }
    }

    /// Move proofs to `state` where the rules above allow it; others are left as
    /// they are. Returns the ids that actually changed.
    @discardableResult
    mutating func updateState(ids: [ProofId], to state: ProofState) -> [ProofId] {
        let idSet = Set(ids)
        var changed: [ProofId] = []
        for (key, proof) in byC where idSet.contains(proof.id) {
            guard Self.allows(from: proof.state, to: state) else { continue }
            var p = proof
            p.state = state
            if state != .reserved { p.reservedUntil = nil }
            byC[key] = p
            changed.append(p.id)
        }
        return changed
    }

    mutating func delete(ids: [ProofId]) {
        let idSet = Set(ids)
        for (key, proof) in byC where idSet.contains(proof.id) {
            byC.removeValue(forKey: key)
        }
    }

    /// Proofs worth persisting: everything except spent. Spent proofs are only
    /// needed in-session for dedupe/revive; persisting them would grow the file
    /// without bound.
    var persistable: [Proof] {
        byC.values.filter { $0.state != .spent }
    }
}
