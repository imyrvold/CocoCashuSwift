import Foundation

/// A note of a request that was sent to a mint: which outputs it asked the mint
/// to sign, and which proofs it spent.
///
/// It is written before the request leaves and removed once the reply has been
/// dealt with. If the reply is lost (timeout, dropped connection, app killed),
/// the note is what lets `MintService.reconcilePending` ask the mint for exactly
/// those signatures (NUT-09) instead of leaving the money to a full seed scan.
///
/// It holds no secrets: the outputs are named by their NUT-13 derivation indices
/// and are re-derived from the seed when needed.
public struct PendingOperation: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// `createToken`: the first `tokenOutputCount` outputs are the token, the
        /// rest are change.
        case send
        /// `spend`: the outputs are the blank change outputs (NUT-08).
        case melt
        /// A received token being swapped into this wallet. No inputs of ours.
        case receive
    }

    public let id: UUID
    public let kind: Kind
    public let mint: MintURL
    public let keysetId: String
    public let indices: [UInt32]
    public let amounts: [Int64]
    /// The wallet's own proofs submitted with the request (empty for a receive).
    public let inputIds: [ProofId]
    public let inputTotal: Int64
    public let tokenOutputCount: Int
    /// The amount the user asked to send, pay or receive.
    public let amount: Int64
    public let meltQuoteId: String?
    /// The "Payment processing" history entry to settle, for a pending melt.
    public var historyId: UUID?
    public let createdAt: Date

    public init(id: UUID = UUID(), kind: Kind, mint: MintURL, keysetId: String,
                indices: [UInt32], amounts: [Int64], inputIds: [ProofId] = [], inputTotal: Int64 = 0,
                tokenOutputCount: Int = 0, amount: Int64, meltQuoteId: String? = nil,
                historyId: UUID? = nil, createdAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.mint = mint
        self.keysetId = keysetId
        self.indices = indices
        self.amounts = amounts
        self.inputIds = inputIds
        self.inputTotal = inputTotal
        self.tokenOutputCount = tokenOutputCount
        self.amount = amount
        self.meltQuoteId = meltQuoteId
        self.historyId = historyId
        self.createdAt = createdAt
    }
}
