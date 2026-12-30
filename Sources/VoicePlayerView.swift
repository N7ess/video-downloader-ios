import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

struct VoiceItem: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    let bundled: Bool
}

final class VoicePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var status = ""
    @Published var countdown = 0
    @Published var playingName = ""
    private var audioPlayer: AVAudioPlayer?
    private var timer: Timer?
    private var watchdog: Timer?
    private var shouldBePlaying = false
    private var currentItem: VoiceItem?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification, object: nil)
    }

    static func configureSession() {
        let session = AVAudioSession.sharedInstance()
        // playAndRecord + mixWithOthers: 微信录音抢会话时尽量不被中断/压停
        try? session.setCategory(.playAndRecord, mode: .default,
                                 options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true, options: [])
        try? session.overrideOutputAudioPort(.speaker)
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            // 被微信等打断：稍等后尝试恢复，不等 ended（ended 时录音已结束）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.resumeIfNeeded()
            }
        } else if type == .ended {
            resumeIfNeeded()
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        if shouldBePlaying { resumeIfNeeded() }
    }

    private func resumeIfNeeded() {
        guard shouldBePlaying, let player = audioPlayer, !player.isPlaying else { return }
        Self.configureSession()
        player.volume = 1.0
        player.play()
        if player.isPlaying {
            DispatchQueue.main.async { self.status = "播放中（已恢复）：\(self.playingName)" }
        }
    }

    func playAfterCountdown(_ item: VoiceItem) {
        // playAndRecord 需要录音权限，先请求（只弹一次）
        AVAudioSession.sharedInstance().requestRecordPermission { _ in }
        Self.configureSession()
        stop()
        currentItem = item
        countdown = 3
        status = "3秒后播放，切到微信按住录音"
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.countdown -= 1
            if self.countdown <= 0 {
                t.invalidate()
                self.start(item)
            } else {
                self.status = "\(self.countdown)秒后播放，切到微信按住录音"
            }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    private func start(_ item: VoiceItem) {
        do {
            Self.configureSession()
            audioPlayer = try AVAudioPlayer(contentsOf: item.url)
            audioPlayer?.delegate = self
            audioPlayer?.volume = 1.0
            audioPlayer?.prepareToPlay()
            shouldBePlaying = true
            audioPlayer?.play()
            startWatchdog()
            playingName = item.name
            status = "播放中：\(item.name)"
        } catch {
            status = "播放失败：\(error.localizedDescription)"
        }
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.resumeIfNeeded()
        }
        if let watchdog { RunLoop.main.add(watchdog, forMode: .common) }
    }

    func stop() {
        shouldBePlaying = false
        watchdog?.invalidate(); watchdog = nil
        timer?.invalidate(); timer = nil
        countdown = 0
        audioPlayer?.stop(); audioPlayer = nil
        playingName = ""
        if !status.isEmpty { status = "已停止" }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            self.shouldBePlaying = false
            self.watchdog?.invalidate(); self.watchdog = nil
            self.playingName = ""; self.status = "播放完"
        }
    }
}

struct VoicePlayerView: View {
    @StateObject private var player = VoicePlayer()
    @State private var items: [VoiceItem] = []
    @State private var showImporter = false

    var voicesDir: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voices", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("点一条，3秒后后台播放。切到微信按住语音录制，扬声器声音会被录成语音条。音量开最大，地方安静点。若切微信后没声：先按住微信录音，再切回来点播放。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if player.countdown > 0 {
                    Text("\(player.countdown)").font(.system(size: 64, weight: .bold))
                }
                if !player.status.isEmpty {
                    Text(player.status).font(.callout)
                }
                Button(role: .destructive) { player.stop() } label: {
                    Label("停止播放", systemImage: "stop.circle.fill")
                }.buttonStyle(.borderedProminent)

                List {
                    ForEach(items) { item in
                        Button { player.playAfterCountdown(item) } label: {
                            HStack {
                                Image(systemName: player.playingName == item.name ? "speaker.wave.3.fill" : "play.circle.fill")
                                VStack(alignment: .leading) {
                                    Text(item.name).foregroundStyle(.primary)
                                    Text(item.bundled ? "内置语音" : "导入语音")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for i in offsets where !items[i].bundled {
                            try? FileManager.default.removeItem(at: items[i].url)
                        }
                        reload()
                    }
                }
                .listStyle(.plain)
            }
            .padding()
            .navigationTitle("语音播放")
            .toolbar {
                Button { showImporter = true } label: {
                    Label("导入语音", systemImage: "plus")
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.audio, .mp3, .mpeg4Audio, .wav],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    for url in urls {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let dest = voicesDir.appendingPathComponent(url.lastPathComponent)
                        try? FileManager.default.removeItem(at: dest)
                        try? FileManager.default.copyItem(at: url, to: dest)
                    }
                    reload()
                }
            }
            .onAppear { installBundled(); reload() }
        }
    }

    func installBundled() {
        let names = ["bb-mode-20261230", "bb-call2-20261230", "mugou-tangbin-20261230"]
        for name in names {
            let dest = voicesDir.appendingPathComponent(name + ".mp3")
            if FileManager.default.fileExists(atPath: dest.path) { continue }
            guard let text = BundledVoices.data[name],
                  let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters)
            else { continue }
            try? data.write(to: dest)
        }
    }

    func reload() {
        let bundledNames: Set<String> = ["bb-mode-20261230.mp3", "bb-call2-20261230.mp3", "mugou-tangbin-20261230.mp3"]
        let files = (try? FileManager.default.contentsOfDirectory(at: voicesDir, includingPropertiesForKeys: nil)) ?? []
        items = files
            .filter { ["mp3", "m4a", "wav", "aac", "caf"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { VoiceItem(name: $0.deletingPathExtension().lastPathComponent,
                             url: $0,
                             bundled: bundledNames.contains($0.lastPathComponent)) }
    }
}
