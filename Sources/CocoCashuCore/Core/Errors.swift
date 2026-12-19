import Foundation

public enum CashuError: Error, LocalizedError {
  case mintNotFound
  case insufficientFunds
  case invalidQuote
  case network(String)
  case protocolError(String)
  case cryptoError(String)
  case invalidToken
  /// The mint definitively reported the Lightning payment did NOT happen, so the
  /// melt inputs were not consumed and are safe to return to spendable.
  case meltUnpaid
  /// The melt outcome is unknown (mint reported PENDING, or the request timed out /
  /// failed to decode). Inputs may already be spent; they must be reconciled.
  case meltPending(String)
  /// The mint answered and refused the request (HTTP 4xx). `code` is the NUT error
  /// code from the response body when the mint supplied one (e.g. 10002 "blinded
  /// message already signed", 11001 "token already spent"). The request was NOT
  /// executed, so any inputs sent with it are untouched at the mint.
  case mintRejected(status: Int, code: Int?, detail: String)
  /// The request never reached the mint: DNS failure, connection refused, no
  /// internet, TLS failure. Nothing was executed.
  case mintUnreachable(String)
  /// The request was sent but no usable answer came back: timeout, dropped
  /// connection, HTTP 5xx, or a reply that could not be read. The mint MAY have
  /// executed it — inputs must be reconciled, never assumed untouched.
  case noResponse(String)
  /// Refused locally before sending: the mint URL is not HTTPS.
  case insecureMint(String)
  /// The wallet's own files could not be read or written.
  case storage(String)

    public var errorDescription: String? {
        switch self {
        case .mintNotFound: return "Mint not found."
        case .insufficientFunds: return "Insufficient funds."
        case .invalidQuote: return "Invalid quote."
        case .network(let msg): return "Network error: \(msg)"
        case .protocolError(let msg): return "Protocol error: \(msg)"
        case .cryptoError(let msg): return "Crypto error: \(msg)"
        case .invalidToken: return "Invalid token."
        case .meltUnpaid: return "The Lightning payment did not go through."
        case .meltPending(let msg): return "Payment pending, verifying: \(msg)"
        case .mintRejected(_, let code, let detail):
            if let code { return "The mint refused the request: \(detail) (code \(code))" }
            return "The mint refused the request: \(detail)"
        case .mintUnreachable(let msg): return "Could not reach the mint: \(msg)"
        case .noResponse(let msg): return "No answer from the mint: \(msg)"
        case .insecureMint(let url): return "Refusing insecure mint URL '\(url)' — mints must use https."
        case .storage(let msg): return msg
        }
    }

    /// The NUT error code the mint returned, when this is a rejection that carried one.
    public var mintErrorCode: Int? {
        if case .mintRejected(_, let code, _) = self { return code }
        return nil
    }

    /// True when this error PROVES the mint did not execute the request, so inputs
    /// submitted with it are still unspent at the mint and safe to release. False
    /// for everything ambiguous — a timeout, a 5xx, an unreadable reply — where the
    /// mint may have consumed the inputs.
    public var provesRequestNotExecuted: Bool {
        switch self {
        case .mintRejected, .mintUnreachable, .insecureMint: return true
        default: return false
        }
    }
}

public extension Error {
    /// See `CashuError.provesRequestNotExecuted`. Any non-Cashu error (decoding
    /// failure, cancellation, unknown) is treated as ambiguous.
    var provesRequestNotExecuted: Bool {
        (self as? CashuError)?.provesRequestNotExecuted ?? false
    }

    /// NUT error code if this is a mint rejection that carried one.
    var mintErrorCode: Int? { (self as? CashuError)?.mintErrorCode }
}

extension CashuError {
    /// Classify a transport failure. Only failures that happen before the request
    /// can have been delivered count as "unreachable"; everything else is
    /// "no response" (ambiguous).
    static func fromTransport(_ error: Error, endpoint: String) -> CashuError {
        guard let urlError = error as? URLError else {
            return .noResponse("\(endpoint): \(error.localizedDescription)")
        }
        switch urlError.code {
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed,
             .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .appTransportSecurityRequiresSecureConnection, .unsupportedURL, .badURL:
            return .mintUnreachable("\(endpoint): \(urlError.localizedDescription)")
        default:
            // .timedOut, .networkConnectionLost, .cancelled, … — the request may
            // have been delivered.
            return .noResponse("\(endpoint): \(urlError.localizedDescription)")
        }
    }

    /// Classify a non-2xx HTTP reply. 4xx is a definitive refusal; 5xx (and
    /// anything else) may come from a proxy or a half-finished handler, so it is
    /// ambiguous.
    static func fromHTTP(status: Int, body: Data, endpoint: String) -> CashuError {
        struct NUTError: Decodable { let detail: String?; let code: Int? }
        let parsed = try? JSONDecoder().decode(NUTError.self, from: body)
        let text = parsed?.detail
            ?? String(String(data: body, encoding: .utf8)?.prefix(280) ?? "<binary>")
        if (400..<500).contains(status) {
            return .mintRejected(status: status, code: parsed?.code, detail: text.isEmpty ? "HTTP \(status)" : text)
        }
        return .noResponse("HTTP \(status) from \(endpoint): \(text)")
    }
}
