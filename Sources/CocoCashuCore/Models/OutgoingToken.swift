import Foundation

/// An ecash token this wallet created and has not yet been told was handed over.
///
/// Once the swap that produced it has run, the token string is the only handle on
/// that money: the inputs are spent and the token's proofs are in nobody's
/// balance. The record is saved before `createToken` returns, so closing the app
/// (or the app being killed) cannot lose it. It is removed when the user says the
/// token was shared, or after taking it back into the wallet.
public struct OutgoingToken: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let token: String
    public let amount: Int64
    public let mint: MintURL
    public let memo: String?
    public let createdAt: Date
    /// The `PendingOperation` of the swap that produced this token, if it was noted.
    public let operationId: UUID?

    public init(id: UUID = UUID(), token: String, amount: Int64, mint: MintURL,
                memo: String? = nil, createdAt: Date = Date(), operationId: UUID? = nil) {
        self.operationId = operationId
        self.id = id
        self.token = token
        self.amount = amount
        self.mint = mint
        self.memo = memo
        self.createdAt = createdAt
    }
}
