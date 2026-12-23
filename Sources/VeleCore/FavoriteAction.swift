import Foundation

/// The favorite state a caller wants an item to end up in.
public enum FavoriteState: Equatable, Sendable {
    case favorite
    case notFavorite
}

public extension VeleClient {
    /// Puts `itemId` into the `target` favorite state for the session's user and returns the state
    /// that was reached.
    ///
    /// The request is chosen by `target` alone: POST to favorite, DELETE to clear. The item's current
    /// state is never read or guessed, so repeating a target sends the same request again and
    /// nothing is ever toggled. A non-2xx response throws the `VeleError` raised by `request`, and
    /// an id that is not exactly one path segment throws `VeleError.badURL` before anything is sent.
    func setFavorite(itemId: String, to target: FavoriteState) async throws -> FavoriteState {
        let path = "/Users/\(session.userId)/FavoriteItems/\(itemId)"
        // The transport sends the path as given, so such an id would address some other resource.
        guard isSinglePathSegment(session.userId), isSinglePathSegment(itemId) else {
            throw VeleError.badURL(path)
        }
        let method: String
        switch target {
        case .favorite: method = "POST"
        case .notFavorite: method = "DELETE"
        }
        _ = try await request(method, path)
        return target
    }
}

private func isSinglePathSegment(_ value: String) -> Bool {
    !value.isEmpty && value != "." && value != ".." && !value.contains("/")
}
