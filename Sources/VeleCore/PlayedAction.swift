import CoreFoundation
import Foundation

public enum PlayedActionError: LocalizedError, Equatable {
    case stateMismatch(requested: Bool, confirmed: Bool)

    public var errorDescription: String? {
        switch self {
        case .stateMismatch(let requested, let confirmed):
            return "请求标记为\(requested ? "已看" : "未看")，服务器确认为\(confirmed ? "已看" : "未看")。"
        }
    }
}

extension VeleClient {
    /// 仅在服务器明确确认所请求的已看状态时返回。
    public func setPlayed(itemId: String, played: Bool) async throws -> Bool {
        guard isPlayedPathSegment(session.userId), isPlayedPathSegment(itemId) else {
            throw VeleError.badURL("用户或条目标识无效")
        }

        let path = "/Users/\(session.userId)/PlayedItems/\(itemId)"
        let response: Any
        do {
            response = try await confirmedWrite(played ? "POST" : "DELETE", path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == CocoaError.propertyListReadCorrupt.rawValue {
            // JSONSerialization 用此错误报告损坏的 JSON 和顶层标量。
            throw VeleError.decoding("已看状态响应不是有效的 JSON 对象")
        }

        // NSNumber 的 0 和 1 也能桥接成 Bool，必须先核对 JSON 的实际类型。
        guard let object = response as? [String: Any],
              let value = object["Played"] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else {
            throw VeleError.decoding("响应缺少布尔类型的 Played 字段")
        }
        let confirmed = value.boolValue
        guard confirmed == played else {
            throw PlayedActionError.stateMismatch(requested: played, confirmed: confirmed)
        }
        return confirmed
    }
}

private func isPlayedPathSegment(_ id: String) -> Bool {
    !id.isEmpty && id != "." && id != ".." && !id.unicodeScalars.contains("/")
}
