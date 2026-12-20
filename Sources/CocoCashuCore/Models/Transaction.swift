import Foundation

public enum TransactionType: String, Codable, Sendable {
    case mint        // Incoming (Lightning -> Cashu)
    case melt        // Outgoing (Cashu -> Lightning)
    case sendEcash   // Outgoing (Cashu -> Ecash token)
    case receiveEcash // Incoming (Ecash token -> Cashu)
}

public struct CashuTransaction: Codable, Sendable, Identifiable {
    public let id: UUID
    public let type: TransactionType
    public let amount: Int64
    public let fee: Int64
    public let memo: String?
    public let timestamp: Date
    public var status: TransactionStatus

    public enum TransactionStatus: String, Codable, Sendable {
        case pending, success, failed
    }

    /// The same entry (same ID and time) with its final result filled in.
    func settled(status: TransactionStatus, fee: Int64, memo: String?) -> CashuTransaction {
        CashuTransaction(id: id, type: type, amount: amount, fee: fee, memo: memo, timestamp: timestamp, status: status)
    }

    private init(id: UUID, type: TransactionType, amount: Int64, fee: Int64, memo: String?, timestamp: Date, status: TransactionStatus) {
        self.id = id
        self.type = type
        self.amount = amount
        self.fee = fee
        self.memo = memo
        self.timestamp = timestamp
        self.status = status
    }

    public init(type: TransactionType, amount: Int64, fee: Int64 = 0, memo: String? = nil, status: TransactionStatus = .pending) {
        self.id = UUID()
        self.type = type
        self.amount = amount
        self.fee = fee
        self.memo = memo
        self.timestamp = Date()
        self.status = status
    }
}
