import Foundation

/// Why a mint could not be removed from the wallet's list.
public enum MintRemovalError: Error, LocalizedError, Equatable {
    case holdsFunds(Int64)
    case hasUnsettledProofs
    case hasOpenDeposit
    case hasUnsharedToken
    case hasUnfinishedRequest

    public var errorDescription: String? {
        switch self {
        case .holdsFunds(let amount):
            return "This mint still holds \(amount) sats of yours. Spend or move them first."
        case .hasUnsettledProofs:
            return "A send or payment at this mint has not been settled yet. Try again later."
        case .hasOpenDeposit:
            return "A deposit at this mint is still in progress. Finish or discard it first."
        case .hasUnsharedToken:
            return "You have an unshared token from this mint. Share it or take it back first."
        case .hasUnfinishedRequest:
            return "A request to this mint has not been settled yet. Try again later."
        }
    }
}

public extension MintSelection {
    /// Turn what a user typed into a mint URL: surrounding space removed,
    /// `https://` assumed when no scheme was given, stored spelling applied.
    /// Throws for anything that is not an HTTPS address with a host.
    static func parse(_ text: String) throws -> URL {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw CashuError.protocolError("Enter the mint's address.")
        }
        if !raw.contains("://") { raw = "https://" + raw }
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty else {
            throw CashuError.protocolError("'\(text)' is not a valid mint address.")
        }
        try RealMintAPI.requireSecure(url)
        return canonical(url)
    }
}

public extension CashuManager {
    /// Add a mint the user typed in. The mint is contacted first and must offer
    /// an active sat keyset with an acceptable fee, so a mistyped address or a
    /// server that is not a mint is never stored. Returns the stored URL.
    @discardableResult
    func addMint(_ text: String) async throws -> URL {
        let url = try MintSelection.parse(text)
        _ = try await mintService.api.fetchKeyset(mint: url)
        try await mintRepo.upsert(Mint(base: url))
        return url
    }

    /// Mints in the wallet's list (without those known only from stored proofs).
    func registeredMints() async -> [URL] {
        ((try? await mintRepo.fetchAll()) ?? []).map(\.base)
            .sorted { $0.absoluteString < $1.absoluteString }
    }

    /// Take a mint off the wallet's list. Refused while anything of value still
    /// depends on it: the list is how scans and reconciliation find a mint, so
    /// forgetting one that holds funds or unfinished work could strand them.
    func forgetMint(_ url: URL) async throws {
        let key = MintSelection.key(url)
        func here(_ other: URL) -> Bool { MintSelection.key(other) == key }

        let unspent = try await proofService.getUnspent(mint: nil).filter { here($0.mint) }
        if !unspent.isEmpty { throw MintRemovalError.holdsFunds(unspent.map(\.amount).reduce(0, +)) }
        let pending = try await proofService.pendingProofs(mint: nil)
        let reserved = try await proofService.reservedProofs(mint: nil)
        if (pending + reserved).contains(where: { here($0.mint) }) { throw MintRemovalError.hasUnsettledProofs }
        if try await deposits.openDeposits().contains(where: { here($0.mint) }) { throw MintRemovalError.hasOpenDeposit }
        if try await mintService.outgoingTokens().contains(where: { here($0.mint) }) { throw MintRemovalError.hasUnsharedToken }
        if await mintService.pendingOperations().contains(where: { here($0.mint) }) { throw MintRemovalError.hasUnfinishedRequest }

        for mint in try await mintRepo.fetchAll() where here(mint.base) {
            try await mintRepo.remove(mint.base)
        }
    }
}
