import Foundation

/// A wallet file exists but could not be read. The wallet must not start on it:
/// running with an empty proof store would hide the balance and overwrite the
/// file, and running with reset counters would re-derive used secrets.
public enum WalletStorageError: Error, LocalizedError, Sendable {
    case unreadable(file: URL, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let file, let reason):
            return "The wallet file \(file.lastPathComponent) could not be read: \(reason)"
        }
    }

    public var file: URL {
        switch self { case .unreadable(let file, _): return file }
    }
}
