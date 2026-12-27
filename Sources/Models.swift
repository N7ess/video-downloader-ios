import Foundation

enum MediaKind: String { case video, image, hls }

struct MediaVariant: Identifiable, Hashable {
    var id: String { label + url.absoluteString }
    let label: String
    let url: URL
    let kind: MediaKind
    var detail: String = ""
    var referer: String? = nil
}

struct ParseResult {
    let title: String
    let author: String
    let platform: String
    let thumbnail: URL?
    let variants: [MediaVariant]
    let images: [MediaVariant]
}

enum ParseError: LocalizedError {
    case msg(String)
    var errorDescription: String? { if case .msg(let s) = self { return s }; return nil }
}

let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

func httpGet(_ url: URL, referer: String? = nil, ua: String = mobileUA) async throws -> (Data, URL) {
    var req = URLRequest(url: url)
    req.setValue(ua, forHTTPHeaderField: "User-Agent")
    req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
    req.setValue("text/html,application/xhtml+xml,application/json,*/*;q=0.8", forHTTPHeaderField: "Accept")
    if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
    req.timeoutInterval = 30
    let (data, resp) = try await URLSession.shared.data(for: req)
    if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
        throw ParseError.msg("请求失败 HTTP \(http.statusCode)")
    }
    return (data, resp.url ?? url)
}

func httpJSON(_ url: URL, referer: String? = nil) async throws -> Any {
    let (data, _) = try await httpGet(url, referer: referer)
    return try JSONSerialization.jsonObject(with: data)
}

func regexFirst(_ pattern: String, in text: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let m = re.firstMatch(in: text, range: range), m.numberOfRanges > 1,
          let r = Range(m.range(at: 1), in: text) else { return nil }
    return String(text[r])
}

func regexAll(_ pattern: String, in text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return re.matches(in: text, range: range).compactMap {
        guard $0.numberOfRanges > 1, let r = Range($0.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}

func unescapeJSON(_ s: String) -> String {
    var t = s.replacingOccurrences(of: "\\/", with: "/")
        .replacingOccurrences(of: "\\u0026", with: "&")
        .replacingOccurrences(of: "&amp;", with: "&")
    if let data = "\"\(t)\"".data(using: .utf8),
       let decoded = try? JSONSerialization.jsonObject(with: data) as? String {
        t = decoded
    }
    return t
}

func extractURL(from text: String) -> URL? {
    let pattern = #"https?://[^\s，。；、）】"']+"#
    if let s = regexFirst("(" + pattern + ")", in: text) {
        return URL(string: s)
    }
    return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
}

func fmtBytes(_ n: Int64) -> String {
    if n <= 0 { return "" }
    let mb = Double(n) / 1_048_576
    if mb >= 1024 { return String(format: "约 %.2f GB", mb / 1024) }
    return String(format: "约 %.1f MB", mb)
}
