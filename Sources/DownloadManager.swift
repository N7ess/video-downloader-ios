import Foundation
import Photos
import UIKit

@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    @Published var status: String = ""
    @Published var progress: Double = 0
    @Published var busy = false

    var backgroundCompletion: (() -> Void)?
    private var pendingKind: MediaKind = .video
    private var pendingName = "video"

    private lazy var bgSession: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: "com.n7ess.videodownloader.bg")
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.allowsCellularAccess = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    func download(_ variant: MediaVariant, title: String) {
        guard !busy else { status = "正在下载，等这个下完"; return }
        busy = true
        progress = 0
        pendingKind = variant.kind
        pendingName = sanitize(title)
        if variant.kind == .hls {
            status = "正在下载分片…"
            Task { await downloadHLS(variant) }
        } else {
            status = "后台下载中，可以切走或锁屏…"
            var req = URLRequest(url: variant.url)
            req.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
            if let r = variant.referer { req.setValue(r, forHTTPHeaderField: "Referer") }
            bgSession.downloadTask(with: req).resume()
        }
    }

    func downloadAllImages(_ images: [MediaVariant], title: String) {
        guard !busy else { return }
        busy = true
        progress = 0
        Task {
            var ok = 0
            for (i, img) in images.enumerated() {
                status = "保存图片 \(i + 1)/\(images.count)…"
                do {
                    let (data, _) = try await httpGet(img.url, referer: img.referer)
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("img-\(UUID().uuidString).jpg")
                    try data.write(to: tmp)
                    try await saveToPhotos(file: tmp, kind: .image)
                    ok += 1
                } catch { }
                progress = Double(i + 1) / Double(images.count)
            }
            status = "已保存 \(ok)/\(images.count) 张到相册"
            busy = false
        }
    }

    // MARK: HLS (parallel segments, concat)
    private func downloadHLS(_ variant: MediaVariant) async {
        do {
            let (data, _) = try await httpGet(variant.url, referer: variant.referer)
            let text = String(decoding: data, as: UTF8.self)
            var segments: [URL] = []
            var initSegment: URL?
            for line in text.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("#EXT-X-MAP:") {
                    if let uri = regexFirst(#"URI="([^"]+)""#, in: t) {
                        initSegment = URL(string: uri, relativeTo: variant.url)?.absoluteURL
                    }
                } else if !t.isEmpty && !t.hasPrefix("#") {
                    if let u = URL(string: t, relativeTo: variant.url)?.absoluteURL { segments.append(u) }
                }
            }
            guard !segments.isEmpty else { throw ParseError.msg("没找到视频分片") }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let total = segments.count + (initSegment == nil ? 0 : 1)
            var done = 0
            if let initSegment {
                let (d, _) = try await httpGet(initSegment, referer: variant.referer)
                try d.write(to: dir.appendingPathComponent("seg-init"))
                done += 1
            }
            // 16-way parallel segment fetch
            let referer = variant.referer
            try await withThrowingTaskGroup(of: Void.self) { group in
                var next = 0
                func addTask(_ idx: Int) {
                    group.addTask {
                        var attempt = 0
                        while true {
                            do {
                                let (d, _) = try await httpGet(segments[idx], referer: referer)
                                try d.write(to: dir.appendingPathComponent("seg-\(idx)"))
                                return
                            } catch {
                                attempt += 1
                                if attempt >= 4 { throw error }
                                try await Task.sleep(nanoseconds: 1_000_000_000)
                            }
                        }
                    }
                }
                while next < min(16, segments.count) { addTask(next); next += 1 }
                for try await _ in group {
                    done += 1
                    progress = Double(done) / Double(total)
                    status = "下载分片 \(done)/\(total)…"
                    if next < segments.count { addTask(next); next += 1 }
                }
            }
            status = "拼接中…"
            let isTS = segments.first?.pathExtension.lowercased() == "ts"
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent(pendingName + ".mp4")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            if initSegment != nil {
                try handle.write(contentsOf: Data(contentsOf: dir.appendingPathComponent("seg-init")))
            }
            for i in segments.indices {
                try handle.write(contentsOf: Data(contentsOf: dir.appendingPathComponent("seg-\(i)")))
            }
            try handle.close()
            try? FileManager.default.removeItem(at: dir)
            if isTS {
                status = "这个源是 TS 格式，相册可能不收，正在尝试保存…"
            }
            try await saveToPhotos(file: out, kind: .video)
            status = "已保存到相册"
        } catch {
            status = "下载失败：\(error.localizedDescription)"
        }
        busy = false
    }

    // MARK: Photos
    func saveToPhotos(file: URL, kind: MediaKind) async throws {
        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else {
            throw ParseError.msg("没给相册权限，去设置里打开")
        }
        try await PHPhotoLibrary.shared().performChanges {
            if kind == .image {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: file)
            } else {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
            }
        }
    }

    private func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        let clean = s.components(separatedBy: bad).joined(separator: "_")
        return String(clean.prefix(60)).isEmpty ? "video" : String(clean.prefix(60))
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let mb = Double(totalBytesWritten) / 1_048_576
        let totalMB = Double(totalBytesExpectedToWrite) / 1_048_576
        Task { @MainActor in
            self.progress = p
            self.status = String(format: "后台下载中 %.0f / %.0f MB（%.0f%%）", mb, totalMB, p * 100)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let ext = downloadTask.response?.suggestedFilename.flatMap { ($0 as NSString).pathExtension }
        // Must move the file synchronously before this delegate call returns
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl-\(UUID().uuidString)")
        let moved = (try? FileManager.default.moveItem(at: location, to: staged)) != nil
        Task { @MainActor in
            let kind = self.pendingKind
            let extName = (ext?.isEmpty == false) ? ext! : (kind == .image ? "jpg" : "mp4")
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(self.pendingName + "." + extName)
            try? FileManager.default.removeItem(at: dest)
            do {
                guard moved else { throw ParseError.msg("文件移动失败") }
                try FileManager.default.moveItem(at: staged, to: dest)
                self.status = "下载完，保存到相册…"
                try await self.saveToPhotos(file: dest, kind: kind)
                self.progress = 1
                self.status = "已保存到相册"
            } catch {
                self.status = "保存失败：\(error.localizedDescription)"
            }
            self.busy = false
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            Task { @MainActor in
                self.status = "下载失败：\(error.localizedDescription)"
                self.busy = false
            }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}
