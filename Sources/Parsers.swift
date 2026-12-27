import Foundation

enum Parsers {
    static func parse(_ input: String) async throws -> ParseResult {
        guard let url = extractURL(from: input) else { throw ParseError.msg("链接不对") }
        let host = (url.host ?? "").lowercased()
        if host.contains("twitter.com") || host.contains("x.com") { return try await twitter(url) }
        if host.contains("pornhub") { return try await pornhub(url) }
        if host.contains("douyin") || host.contains("iesdouyin") { return try await douyin(url) }
        if host.contains("tiktok") { return try await tiktok(url) }
        if host.contains("instagram") { return try await instagram(url) }
        if host.contains("youtube") || host.contains("youtu.be") { return try await youtube(url) }
        throw ParseError.msg("暂不支持这个链接。支持推特、Pornhub、抖音、TikTok、IG、YouTube")
    }

    // MARK: Twitter / X (fxtwitter)
    static func twitter(_ url: URL) async throws -> ParseResult {
        guard let id = regexFirst(#"status/(\d+)"#, in: url.absoluteString) else {
            throw ParseError.msg("推特链接里没找到推文 ID")
        }
        let api = URL(string: "https://api.fxtwitter.com/status/\(id)")!
        let json = try await httpJSON(api)
        guard let root = json as? [String: Any], let tweet = root["tweet"] as? [String: Any] else {
            throw ParseError.msg("推特解析失败")
        }
        let author = (tweet["author"] as? [String: Any])?["name"] as? String ?? ""
        let text = tweet["text"] as? String ?? "推特视频"
        let media = tweet["media"] as? [String: Any] ?? [:]
        var variants: [MediaVariant] = []
        var images: [MediaVariant] = []
        var thumb: URL?
        if let videos = media["videos"] as? [[String: Any]] {
            for v in videos {
                if thumb == nil, let t = v["thumbnail_url"] as? String { thumb = URL(string: t) }
                let w = v["width"] as? Int ?? 0
                let h = v["height"] as? Int ?? 0
                if let vars = v["variants"] as? [[String: Any]] {
                    for va in vars where (va["content_type"] as? String) == "video/mp4" {
                        guard let u = va["url"] as? String, let link = URL(string: u) else { continue }
                        let bitrate = va["bitrate"] as? Int ?? 0
                        let label = h > 0 ? "\(min(w, h))p" : "MP4"
                        variants.append(MediaVariant(label: label, url: link, kind: .video,
                                                     detail: bitrate > 0 ? "\(bitrate / 1000) kbps" : ""))
                    }
                } else if let u = v["url"] as? String, let link = URL(string: u) {
                    variants.append(MediaVariant(label: h > 0 ? "\(min(w, h))p" : "MP4", url: link, kind: .video))
                }
            }
        }
        if let photos = media["photos"] as? [[String: Any]] {
            for (i, p) in photos.enumerated() {
                if let u = p["url"] as? String, let link = URL(string: u) {
                    images.append(MediaVariant(label: "图片 \(i + 1)", url: link, kind: .image))
                    if thumb == nil { thumb = link }
                }
            }
        }
        variants = dedupe(variants)
        if variants.isEmpty && images.isEmpty { throw ParseError.msg("这条推文没找到视频或图片") }
        return ParseResult(title: text, author: author, platform: "推特/X", thumbnail: thumb,
                           variants: variants, images: images)
    }

    // MARK: Pornhub
    // 页面里是 flashvars JSON: "mediaDefinitions":[...]（不是 mediaDefinitions = [...]）。
    // 站点会间歇给拦截页/跳首页：先访首页拿 cookie，cn/www 轮换重试。
    static func pornhub(_ url: URL) async throws -> ParseResult {
        let viewkey = regexFirst(#"viewkey=([\w]+)"#, in: url.absoluteString) ?? ""
        let hosts = ["cn.pornhub.com", "www.pornhub.com"]
        var lastError = "Pornhub 解析失败，可能需要重试或链接失效"
        for attempt in 0..<6 {
            let host = hosts[attempt % hosts.count]
            let page = viewkey.isEmpty ? url
                : URL(string: "https://\(host)/view_video.php?viewkey=\(viewkey)")!
            do {
                _ = try? await httpGet(URL(string: "https://\(host)/")!, referer: "https://\(host)/")
                let (data, _) = try await httpGet(page, referer: "https://\(host)/")
                let html = String(decoding: data, as: UTF8.self)
                if let result = try await parsePornhubHTML(html, host: host) { return result }
                lastError = "Pornhub 被站点拦截，正在重试"
            } catch let e as ParseError {
                lastError = e.errorDescription ?? lastError
            } catch {
                lastError = "Pornhub 网络失败，正在重试"
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        throw ParseError.msg(lastError + "，请再点一次解析")
    }

    static func parsePornhubHTML(_ html: String, host: String) async throws -> ParseResult? {
        guard let arr = extractMediaDefinitions(html) else { return nil }
        let title = regexFirst(#"property="og:title" content="([^"]+)""#, in: html) ?? "Pornhub 视频"
        let thumb = regexFirst(#"property="og:image" content="([^"]+)""#, in: html)
            .flatMap { URL(string: unescapeJSON($0)) }
        var mp4: [MediaVariant] = []
        var hls: [MediaVariant] = []
        for item in arr {
            guard let u = item["videoUrl"] as? String, !u.isEmpty,
                  let link = URL(string: unescapeJSON(u)) else { continue }
            let format = (item["format"] as? String ?? "").lowercased()
            if format == "mp4" {
                if (item["remote"] as? Bool) == true || u.contains("get_media") {
                    // remote mp4 入口返回 JSON 数组，里面才是各清晰度直链
                    if let (d, _) = try? await httpGet(link, referer: "https://\(host)/"),
                       let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
                        for sub in list { if let v = pornhubVariant(sub, host: host) { mp4.append(v) } }
                    }
                } else if let v = pornhubVariant(item, host: host) {
                    mp4.append(v)
                }
            } else if format == "hls", let v = pornhubVariant(item, host: host, kind: .hls) {
                hls.append(v)
            }
        }
        // MP4 直链优先，同清晰度不重复列 HLS；按清晰度从高到低
        var seen = Set<String>()
        var variants: [MediaVariant] = []
        for v in (mp4 + hls).sorted(by: { qualityNum($0.label) > qualityNum($1.label) }) {
            if seen.insert(v.label).inserted { variants.append(v) }
        }
        if variants.isEmpty { return nil }
        return ParseResult(title: unescapeJSON(title), author: "", platform: "Pornhub",
                           thumbnail: thumb, variants: variants, images: [])
    }

    static func pornhubVariant(_ item: [String: Any], host: String,
                               kind: MediaKind = .video) -> MediaVariant? {
        guard let u = item["videoUrl"] as? String, !u.isEmpty,
              let link = URL(string: unescapeJSON(u)) else { return nil }
        let h = item["height"] as? Int ?? 0
        let w = item["width"] as? Int ?? 0
        let q = item["quality"] as? String ?? ""
        let label = !q.isEmpty ? "\(q)p" : (h > 0 ? "\(h)p" : "视频")
        return MediaVariant(label: label, url: link, kind: kind,
                            detail: w > 0 ? "\(w)×\(h) \(kind == .hls ? "HLS" : "直链")" : "",
                            referer: "https://\(host)/")
    }

    static func qualityNum(_ label: String) -> Int {
        Int(label.filter { $0.isNumber }) ?? 0
    }

    // 平衡括号提取 "mediaDefinitions":[...] 或 mediaDefinitions = [...]
    static func extractMediaDefinitions(_ html: String) -> [[String: Any]]? {
        guard let keyRange = html.range(of: "mediaDefinitions") else { return nil }
        let rest = html[keyRange.upperBound...]
        guard let open = rest.firstIndex(of: "[") else { return nil }
        var depth = 0, inString = false, escaped = false
        var idx = open
        while idx < rest.endIndex {
            let c = rest[idx]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else if c == "\"" { inString = true }
            else if c == "[" || c == "{" { depth += 1 }
            else if c == "]" || c == "}" {
                depth -= 1
                if depth == 0 {
                    let raw = String(rest[open...idx])
                    return try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]
                }
            }
            idx = rest.index(after: idx)
        }
        return nil
    }

    static func hlsVariants(master: URL, referer: String?) async throws -> [MediaVariant] {
        let (data, _) = try await httpGet(master, referer: referer)
        let text = String(decoding: data, as: UTF8.self)
        if !text.contains("#EXT-X-STREAM-INF") {
            return [MediaVariant(label: "HLS", url: master, kind: .hls, referer: referer)]
        }
        var out: [MediaVariant] = []
        let lines = text.components(separatedBy: .newlines)
        for i in lines.indices where lines[i].hasPrefix("#EXT-X-STREAM-INF") {
            let res = regexFirst(#"RESOLUTION=(\d+x\d+)"#, in: lines[i]) ?? ""
            let bw = Int(regexFirst(#"BANDWIDTH=(\d+)"#, in: lines[i]) ?? "") ?? 0
            var j = i + 1
            while j < lines.count && lines[j].trimmingCharacters(in: .whitespaces).isEmpty { j += 1 }
            guard j < lines.count else { continue }
            let rel = lines[j].trimmingCharacters(in: .whitespaces)
            guard let link = URL(string: rel, relativeTo: master)?.absoluteURL else { continue }
            let h = res.split(separator: "x").last.map(String.init) ?? ""
            out.append(MediaVariant(label: h.isEmpty ? "HLS" : "\(h)p", url: link, kind: .hls,
                                    detail: bw > 0 ? "\(bw / 1000) kbps" : "", referer: referer))
        }
        return out.sorted { $0.label > $1.label }
    }

    // MARK: Douyin
    static func douyin(_ url: URL) async throws -> ParseResult {
        let (_, final) = try await httpGet(url)
        let s = final.absoluteString
        guard let id = regexFirst(#"(?:video|note)/(\d+)"#, in: s) ?? regexFirst(#"modal_id=(\d+)"#, in: s) else {
            throw ParseError.msg("抖音链接没解析出作品 ID")
        }
        // Share page carries _ROUTER_DATA with aweme detail
        let share = URL(string: "https://www.iesdouyin.com/share/video/\(id)/")!
        let (data, _) = try await httpGet(share, referer: "https://www.douyin.com/")
        let html = String(decoding: data, as: UTF8.self)
        var root: Any?
        if let raw = regexFirst(#"window\._ROUTER_DATA\s*=\s*(\{.*?\})</script>"#, in: html) {
            root = try? JSONSerialization.jsonObject(with: Data(raw.utf8))
        }
        guard let root else { throw ParseError.msg("抖音解析失败，稍后重试") }
        let title = findString(root, key: "desc") ?? "抖音作品"
        let author = findNestedString(root, parent: "author", key: "nickname") ?? ""
        var variants: [MediaVariant] = []
        var images: [MediaVariant] = []
        // images (note) - url_list without watermark
        if let imgs = findArray(root, key: "images") {
            for (i, img) in imgs.enumerated() {
                if let urls = findStringArray(img, key: "url_list"), let first = urls.first,
                   let link = URL(string: first) {
                    images.append(MediaVariant(label: "图片 \(i + 1)", url: link, kind: .image,
                                               referer: "https://www.douyin.com/"))
                }
            }
        }
        // video play_addr variants
        if let addrs = findAllDicts(root, key: "play_addr") {
            for addr in addrs {
                if let urls = addr["url_list"] as? [String], let first = urls.first {
                    let clean = first.replacingOccurrences(of: "playwm", with: "play")
                    if let link = URL(string: clean) {
                        let h = addr["height"] as? Int ?? 0
                        variants.append(MediaVariant(label: h > 0 ? "\(h)p" : "无水印视频",
                                                     url: link, kind: .video,
                                                     referer: "https://www.douyin.com/"))
                    }
                }
            }
        }
        variants = dedupe(variants)
        if variants.isEmpty && images.isEmpty { throw ParseError.msg("抖音没找到可下载内容") }
        let thumb = images.first?.url
        return ParseResult(title: title, author: author, platform: "抖音", thumbnail: thumb,
                           variants: images.isEmpty ? variants : [], images: images)
    }

    // MARK: TikTok (tikwm)
    static func tiktok(_ url: URL) async throws -> ParseResult {
        var comps = URLComponents(string: "https://www.tikwm.com/api/")!
        comps.queryItems = [URLQueryItem(name: "url", value: url.absoluteString),
                            URLQueryItem(name: "hd", value: "1")]
        let json = try await httpJSON(comps.url!)
        guard let root = json as? [String: Any], let d = root["data"] as? [String: Any] else {
            throw ParseError.msg("TikTok 解析失败")
        }
        var variants: [MediaVariant] = []
        var images: [MediaVariant] = []
        if let hd = d["hdplay"] as? String, let link = URL(string: hd) {
            variants.append(MediaVariant(label: "高清无水印", url: link, kind: .video,
                                         detail: fmtBytes(Int64(d["hd_size"] as? Int ?? 0))))
        }
        if let play = d["play"] as? String, let link = URL(string: play) {
            variants.append(MediaVariant(label: "无水印", url: link, kind: .video,
                                         detail: fmtBytes(Int64(d["size"] as? Int ?? 0))))
        }
        if let imgs = d["images"] as? [String] {
            for (i, u) in imgs.enumerated() {
                if let link = URL(string: u) {
                    images.append(MediaVariant(label: "图片 \(i + 1)", url: link, kind: .image))
                }
            }
        }
        if variants.isEmpty && images.isEmpty { throw ParseError.msg("TikTok 没找到可下载内容") }
        let author = (d["author"] as? [String: Any])?["nickname"] as? String ?? ""
        let thumb = (d["cover"] as? String).flatMap { URL(string: $0) }
        return ParseResult(title: d["title"] as? String ?? "TikTok", author: author, platform: "TikTok",
                           thumbnail: thumb, variants: variants, images: images)
    }

    // MARK: Instagram
    // embed 页里数据是双重转义的 JSON: \"video_url\":\"https:\\\/...\"，
    // 直接按 "video_url":"..." 找永远找不到（旧版必失败的原因）。
    // 先还原转义再提取；embed 拿不到时走 Cobalt 社区实例兜底（空间同款路线）。
    static func instagram(_ url: URL) async throws -> ParseResult {
        guard let code = regexFirst(#"/(?:p|reel|reels|tv)/([\w-]+)"#, in: url.absoluteString) else {
            throw ParseError.msg("IG 链接不对")
        }
        if let result = try? await instagramEmbed(code: code) { return result }
        if let result = try? await instagramCobalt(url) { return result }
        throw ParseError.msg("IG 解析失败（私密账号或被限制），可在空间里下")
    }

    static func instagramEmbed(code: String) async throws -> ParseResult {
        let embed = URL(string: "https://www.instagram.com/p/\(code)/embed/captioned/")!
        let (data, _) = try await httpGet(embed, referer: "https://www.instagram.com/")
        let html = String(decoding: data, as: UTF8.self)
        let norm = html
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\/", with: "/")
            .replacingOccurrences(of: "\\/", with: "/")
        var seen = Set<String>()
        var variants: [MediaVariant] = []
        for v in regexAll(#""video_url":"([^"]+)""#, in: norm) {
            let clean = unescapeJSON(v).replacingOccurrences(of: "\\", with: "")
            guard seen.insert(clean).inserted, let link = URL(string: clean) else { continue }
            variants.append(MediaVariant(label: variants.isEmpty ? "视频" : "视频 \(variants.count + 1)",
                                         url: link, kind: .video,
                                         referer: "https://www.instagram.com/"))
        }
        var displays: [URL] = []
        for img in regexAll(#""display_url":"([^"]+)""#, in: norm) {
            let clean = unescapeJSON(img).replacingOccurrences(of: "\\", with: "")
            guard seen.insert(clean).inserted, let link = URL(string: clean) else { continue }
            displays.append(link)
        }
        if variants.isEmpty && displays.isEmpty {
            throw ParseError.msg("IG embed 没拿到媒体")
        }
        let author = regexFirst(#""username":"([^"]+)""#, in: norm) ?? ""
        // 有视频时 display_url 是封面；纯图片帖才把 display_url 当图片列出
        let images = variants.isEmpty
            ? displays.enumerated().map { i, link in
                MediaVariant(label: "图片 \(i + 1)", url: link, kind: .image,
                             referer: "https://www.instagram.com/")
              }
            : []
        return ParseResult(title: author.isEmpty ? "Instagram" : "@\(author) 的 IG 帖子",
                           author: author, platform: "IG",
                           thumbnail: displays.first, variants: variants, images: images)
    }

    // Cobalt 社区实例兜底（空间同款路线，实例可能失效，逐个试）
    static func instagramCobalt(_ url: URL) async throws -> ParseResult {
        let instances = [
            "https://cobaltapi.squair.xyz",
            "https://api.cobalt.liubquanti.click",
            "https://cobaltapi.cjs.nz",
            "https://cobaltapi.kittycat.boo",
        ]
        for base in instances {
            guard let api = URL(string: base + "/") else { continue }
            var req = URLRequest(url: api)
            req.httpMethod = "POST"
            req.timeoutInterval = 8
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["url": url.absoluteString])
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            var variants: [MediaVariant] = []
            var images: [MediaVariant] = []
            if let u = root["url"] as? String, let link = URL(string: u) {
                variants.append(MediaVariant(label: "视频", url: link, kind: .video))
            }
            if let picker = root["picker"] as? [[String: Any]] {
                for item in picker {
                    guard let u = item["url"] as? String, let link = URL(string: u) else { continue }
                    if (item["type"] as? String) == "photo" {
                        images.append(MediaVariant(label: "图片 \(images.count + 1)", url: link, kind: .image))
                    } else {
                        variants.append(MediaVariant(label: "视频 \(variants.count + 1)", url: link, kind: .video))
                    }
                }
            }
            if !variants.isEmpty || !images.isEmpty {
                return ParseResult(title: "Instagram", author: "", platform: "IG",
                                   thumbnail: images.first?.url, variants: variants, images: images)
            }
        }
        throw ParseError.msg("IG Cobalt 兜底也没拿到")
    }

    // MARK: YouTube (innertube, muxed formats)
    static func youtube(_ url: URL) async throws -> ParseResult {
        let vid = regexFirst(#"(?:v=|youtu\.be/|shorts/|embed/)([\w-]{6,})"#, in: url.absoluteString)
        guard let vid else { throw ParseError.msg("YouTube 链接不对") }
        let api = URL(string: "https://www.youtube.com/youtubei/v1/player?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8")!
        var req = URLRequest(url: api)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "videoId": vid,
            "context": ["client": ["clientName": "ANDROID", "clientVersion": "19.09.37",
                                   "androidSdkVersion": 30, "hl": "zh-CN"]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError.msg("YouTube 解析失败")
        }
        let details = root["videoDetails"] as? [String: Any] ?? [:]
        let title = details["title"] as? String ?? "YouTube 视频"
        let author = details["author"] as? String ?? ""
        let streaming = root["streamingData"] as? [String: Any] ?? [:]
        var variants: [MediaVariant] = []
        if let formats = streaming["formats"] as? [[String: Any]] {
            for f in formats {
                guard let u = f["url"] as? String, let link = URL(string: u) else { continue }
                let label = f["qualityLabel"] as? String ?? "MP4"
                let size = Int64(f["contentLength"] as? String ?? "") ?? 0
                variants.append(MediaVariant(label: label, url: link, kind: .video,
                                             detail: fmtBytes(size) + " 有声"))
            }
        }
        if variants.isEmpty {
            throw ParseError.msg("YouTube 这个视频在软件里解析不到有声直链，可在空间里下 1080p")
        }
        let thumb = URL(string: "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg")
        return ParseResult(title: title, author: author, platform: "YouTube", thumbnail: thumb,
                           variants: dedupe(variants), images: [])
    }

    static func dedupe(_ v: [MediaVariant]) -> [MediaVariant] {
        var seen = Set<String>()
        return v.filter { seen.insert($0.label + $0.url.host! + $0.url.path).inserted }
    }
}

// MARK: - recursive JSON helpers
func findString(_ obj: Any, key: String) -> String? {
    if let d = obj as? [String: Any] {
        if let s = d[key] as? String, !s.isEmpty { return s }
        for v in d.values { if let r = findString(v, key: key) { return r } }
    } else if let a = obj as? [Any] {
        for v in a { if let r = findString(v, key: key) { return r } }
    }
    return nil
}
func findNestedString(_ obj: Any, parent: String, key: String) -> String? {
    if let d = obj as? [String: Any] {
        if let p = d[parent] as? [String: Any], let s = p[key] as? String { return s }
        for v in d.values { if let r = findNestedString(v, parent: parent, key: key) { return r } }
    } else if let a = obj as? [Any] {
        for v in a { if let r = findNestedString(v, parent: parent, key: key) { return r } }
    }
    return nil
}
func findArray(_ obj: Any, key: String) -> [Any]? {
    if let d = obj as? [String: Any] {
        if let a = d[key] as? [Any], !a.isEmpty { return a }
        for v in d.values { if let r = findArray(v, key: key) { return r } }
    } else if let a = obj as? [Any] {
        for v in a { if let r = findArray(v, key: key) { return r } }
    }
    return nil
}
func findStringArray(_ obj: Any, key: String) -> [String]? {
    if let d = obj as? [String: Any] {
        if let a = d[key] as? [String], !a.isEmpty { return a }
        for v in d.values { if let r = findStringArray(v, key: key) { return r } }
    }
    return nil
}
func findAllDicts(_ obj: Any, key: String) -> [[String: Any]]? {
    var out: [[String: Any]] = []
    func walk(_ o: Any) {
        if let d = o as? [String: Any] {
            if let hit = d[key] as? [String: Any] { out.append(hit) }
            for v in d.values { walk(v) }
        } else if let a = o as? [Any] {
            for v in a { walk(v) }
        }
    }
    walk(obj)
    return out.isEmpty ? nil : out
}
