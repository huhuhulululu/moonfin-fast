import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

let veleHTTPSRequiredMessage = "服务器要求使用 HTTPS，请输入以 https:// 开头的地址"

final class WriteRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let allowGETRedirects: Bool

    init(allowGETRedirects: Bool) {
        self.allowGETRedirects = allowGETRedirects
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if allowGETRedirects,
           task.originalRequest?.httpMethod?.uppercased() == "GET" {
            completionHandler(request)
            return
        }
        completionHandler(nil)
    }
}

func allowedWriteHTTPSUpgradeURL(from originalURL: URL, response: HTTPURLResponse) -> URL? {
    guard response.statusCode == 307 || response.statusCode == 308,
          let rawLocation = response.value(forHTTPHeaderField: "Location")?
              .trimmingCharacters(in: .whitespacesAndNewlines),
          !rawLocation.isEmpty,
          let original = URLComponents(url: originalURL, resolvingAgainstBaseURL: false),
          original.scheme?.lowercased() == "http",
          original.port == nil || original.port == 80,
          let originalHost = original.host, !originalHost.isEmpty,
          let target = URLComponents(string: rawLocation),
          target.scheme?.lowercased() == "https",
          target.port == nil || target.port == 443,
          target.user == nil, target.password == nil,
          target.percentEncodedUser == nil, target.percentEncodedPassword == nil,
          let targetHost = target.host, !targetHost.isEmpty,
          originalHost.lowercased() == targetHost.lowercased(),
          original.percentEncodedPath == target.percentEncodedPath,
          original.percentEncodedQuery == target.percentEncodedQuery,
          original.percentEncodedFragment == target.percentEncodedFragment else {
        return nil
    }
    return target.url
}

func isSameHostHTTPSLocation(from requestURL: URL, response: HTTPURLResponse) -> Bool {
    guard let rawLocation = response.value(forHTTPHeaderField: "Location")?
              .trimmingCharacters(in: .whitespacesAndNewlines),
          !rawLocation.isEmpty,
          let requestComponents = URLComponents(url: requestURL, resolvingAgainstBaseURL: false),
          requestComponents.scheme?.lowercased() == "http",
          let requestHost = requestComponents.host, !requestHost.isEmpty,
          let targetComponents = URLComponents(string: rawLocation),
          targetComponents.scheme?.lowercased() == "https",
          let targetHost = targetComponents.host, !targetHost.isEmpty else {
        return false
    }
    return requestHost.lowercased() == targetHost.lowercased()
}

func writeHTTPErrorMessage(for requestURL: URL, response: HTTPURLResponse, bodyData: Data) -> String {
    if (300..<400).contains(response.statusCode),
       isSameHostHTTPSLocation(from: requestURL, response: response) {
        return veleHTTPSRequiredMessage
    }
    return String(data: bodyData.prefix(300), encoding: .utf8) ?? ""
}

func performWriteRequest(
    _ request: URLRequest,
    using session: URLSession
) async throws -> (Data, HTTPURLResponse, URL) {
    let (data, response) = try await session.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse else {
        throw VeleError.http(-1, "无响应")
    }
    guard let requestURL = request.url else {
        throw VeleError.http(-1, "无响应")
    }
    guard let upgradedURL = allowedWriteHTTPSUpgradeURL(from: requestURL, response: httpResponse) else {
        return (data, httpResponse, requestURL)
    }

    var upgradedRequest = URLRequest(url: upgradedURL)
    upgradedRequest.httpMethod = request.httpMethod
    upgradedRequest.allHTTPHeaderFields = request.allHTTPHeaderFields
    upgradedRequest.httpBody = request.httpBody
    upgradedRequest.timeoutInterval = request.timeoutInterval

    let (secondData, secondResponse) = try await session.data(for: upgradedRequest)
    guard let secondHTTPResponse = secondResponse as? HTTPURLResponse else {
        throw VeleError.http(-1, "无响应")
    }
    return (secondData, secondHTTPResponse, upgradedURL)
}

func decodeConfirmedWrite(_ data: Data) throws -> Any {
    // 无 BOM 的 UTF-16/32 可能也是合法 UTF-8 字节序列，但 JSON 不能包含未转义的 NUL。
    guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
        throw VeleError.decoding("写入响应不是 UTF-8 JSON")
    }
    let payload = try JSONSerialization.jsonObject(with: data)

    // JSONSerialization 已检查结构，但字典丢失了重复键。回看原文中冒号前的字符串，
    // 为每个对象单独记录键。数组里的各个对象也会各自入栈。
    var objects: [Set<Data>] = []
    let decoder = JSONDecoder()
    var remaining = data
    var lastString: Range<Data.Index>?
    var afterComma = false
    while let byte = remaining.popFirst() {
        switch byte {
        case 0x20, 0x09, 0x0a, 0x0d:
            continue
        case UInt8(ascii: "{"):
            objects.append([])
        case UInt8(ascii: "}"), UInt8(ascii: "]"):
            // Foundation 也接受尾随逗号，标准 JSON 不允许。
            guard !afterComma else { throw VeleError.decoding("写入响应含多余的逗号") }
            if byte == UInt8(ascii: "}") { objects.removeLast() }
        case UInt8(ascii: "\""):
            let start = remaining.startIndex - 1
            while let character = remaining.popFirst() {
                if character == UInt8(ascii: "\"") { break }
                if character == UInt8(ascii: "\\") { _ = remaining.popFirst() }
            }
            lastString = start..<remaining.startIndex
        case UInt8(ascii: ":"):
            guard let lastString, !objects.isEmpty,
                  let key = try? decoder.decode(String.self, from: data[lastString]) else {
                throw VeleError.decoding("写入响应的 JSON 键无效")
            }
            guard objects[objects.count - 1].insert(Data(key.utf8)).inserted else {
                throw VeleError.decoding("写入响应含重复的 JSON 键")
            }
        default:
            break
        }
        afterComma = byte == UInt8(ascii: ",")
    }
    return payload
}
