import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class ConfirmedWriteDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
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
