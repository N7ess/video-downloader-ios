import SwiftUI
import UIKit
import AVFoundation

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            DownloadManager.shared.backgroundCompletion = completionHandler
        }
    }
}

@main
struct VideoDownloaderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
        try? AVAudioSession.sharedInstance().setActive(true)
    }
    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView()
                    .tabItem { Label("视频下载", systemImage: "arrow.down.circle") }
                VoicePlayerView()
                    .tabItem { Label("语音播放", systemImage: "speaker.wave.2") }
            }
        }
    }
}
