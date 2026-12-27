import Foundation

/// The favorite state a caller wants an item to end up in.
public enum FavoriteState: Equatable, Sendable {
    case favorite
    case notFavorite
}

/// The server answered with a favorite flag that disagrees with what was asked for.
public enum FavoriteActionError: Error, Equatable {
    case oppositeState(requested: FavoriteState, confirmed: FavoriteState)
}

public extension VeleClient {
    /// Puts `itemId` into the `target` favorite state for the session's user and returns the state
    /// the server confirmed in its JSON answer.
    ///
    /// The request is chosen by `target` alone: POST to favorite, DELETE to clear. The item's current
    /// state is never read or guessed, so repeating a target sends the same request again and
    /// nothing is ever toggled. A non-2xx response throws the `VeleError` raised by `confirmedWrite`, and
    /// an id that is not exactly one path segment throws `VeleError.badURL` before anything is sent.
    /// Only the JSON literals `true` and `false` in `IsFavorite` confirm a state. An answer that
    /// confirms the opposite of `target` throws `FavoriteActionError.oppositeState`. An answer that
    /// confirms nothing (field missing, a number or another type, empty body, damaged JSON) throws
    /// `VeleError.decoding`. Neither is ever reported as `target`. A transport failure is rethrown
    /// as `confirmedWrite` threw it.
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
        let payload: Any
        do {
            payload = try await confirmedWrite(method, path)
        } catch let error as NSError where isDamagedJSON(error) {
            throw VeleError.decoding("收藏响应无法解析")
        }
        let confirmed = try favoriteStateConfirmed(by: payload)
        guard confirmed == target else {
            throw FavoriteActionError.oppositeState(requested: target, confirmed: confirmed)
        }
        return confirmed
    }
}

private func favoriteStateConfirmed(by payload: Any) throws -> FavoriteState {
    guard let object = payload as? [String: Any] else {
        throw VeleError.decoding("收藏响应不是 JSON 对象")
    }
    guard let value = object["IsFavorite"] else {
        throw VeleError.decoding("收藏响应缺少 IsFavorite")
    }
    guard let isFavorite = jsonBoolean(value) else {
        throw VeleError.decoding("收藏响应 IsFavorite 不是布尔值")
    }
    return isFavorite ? .favorite : .notFavorite
}

/// JSONSerialization hands `true` and `1` back as the same bridged number type, so `as? Bool`
/// would take 1 and 0 for booleans. Writing the value back out shows which JSON literal it was.
private func jsonBoolean(_ value: Any) -> Bool? {
    guard JSONSerialization.isValidJSONObject([value]),
          let data = try? JSONSerialization.data(withJSONObject: [value]) else { return nil }
    switch String(decoding: data, as: UTF8.self) {
    case "[true]": return true
    case "[false]": return false
    default: return nil
    }
}

/// `confirmedWrite` reads a 2xx body with JSONSerialization, which reports a body that is not JSON as
/// this Cocoa error. Whatever else it throws, such as a transport failure, is left as thrown.
private func isDamagedJSON(_ error: NSError) -> Bool {
    error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.propertyListReadCorrupt.rawValue
}

private func isSinglePathSegment(_ value: String) -> Bool {
    !value.isEmpty && value != "." && value != ".." && !value.unicodeScalars.contains("/")
}
