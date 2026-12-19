import Foundation

/// NUT-04 mint quote state as the mint reports it.
public enum MintQuoteState: String, Codable, Sendable {
    /// Invoice not paid.
    case unpaid
    /// Invoice paid; tokens not issued yet.
    case paid
    /// Tokens have been issued for this quote (by this wallet or another).
    case issued
    /// A state this wallet does not recognise.
    case unknown
}

/// A Lightning deposit: an invoice the mint issued, to be turned into ecash once
/// it is paid.
///
/// The record is written to disk BEFORE the invoice is shown, because once the
/// user pays, the quote ID is the only way to claim the sats: nothing has been
/// signed yet, so a seed scan cannot find them. Keeping it only in view state
/// (the previous behaviour) lost the deposit whenever the app was closed, or the
/// payment took longer than the polling window.
public struct Deposit: Codable, Sendable, Identifiable, Hashable {

    public enum Status: String, Codable, Sendable {
        /// Waiting for the invoice to be paid.
        case awaitingPayment
        /// The mint reports the invoice paid; the tokens are not in the wallet yet.
        case paid
        /// Tokens received and stored.
        case completed
        /// The invoice expired without being paid.
        case expired
        /// The mint says tokens were issued for this quote, but not to outputs
        /// this record knows about (e.g. minted on another device with the same
        /// seed). A seed scan will find them.
        case issuedElsewhere
    }

    /// The blinded outputs chosen for this deposit, identified by their NUT-13
    /// derivation indices. Saved before the mint request is sent, so that after a
    /// lost reply (or an app kill) the SAME outputs can be re-derived — to fetch
    /// the signatures the mint already made, or to resubmit unchanged. Retrying
    /// with new outputs instead would be refused ("quote already issued") while
    /// the first outputs' signatures sat unclaimed.
    public struct OutputPlan: Codable, Sendable, Hashable {
        public let keysetId: String
        public let indices: [UInt32]
        public let amounts: [Int64]

        public init(keysetId: String, indices: [UInt32], amounts: [Int64]) {
            self.keysetId = keysetId
            self.indices = indices
            self.amounts = amounts
        }
    }

    public var id: String { quoteId }
    public let quoteId: String
    public let mint: MintURL
    public let amount: Int64
    public let invoice: String
    public let createdAt: Date
    public let expiresAt: Date?
    public var status: Status
    public var outputs: OutputPlan?

    public init(quoteId: String, mint: MintURL, amount: Int64, invoice: String,
                createdAt: Date = .now, expiresAt: Date? = nil,
                status: Status = .awaitingPayment, outputs: OutputPlan? = nil) {
        self.quoteId = quoteId
        self.mint = mint
        self.amount = amount
        self.invoice = invoice
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.status = status
        self.outputs = outputs
    }

    /// Still needs attention: unpaid, or paid but not yet turned into tokens.
    public var isOpen: Bool { status == .awaitingPayment || status == .paid }
}

/// Result of checking a deposit.
public enum DepositOutcome: Sendable, Equatable {
    case awaitingPayment
    case completed(amount: Int64)
    case expired
    case issuedElsewhere
}
