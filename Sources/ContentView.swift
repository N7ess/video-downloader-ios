import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var dm = DownloadManager.shared
    @State private var input = ""
    @State private var parsing = false
    @State private var result: ParseResult?
    @State private var errorText = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("粘贴视频链接")
                        .font(.headline)
                    HStack {
                        TextField("推特 / Pornhub / 抖音 / TikTok / IG / YouTube", text: $input)
                            .textFieldStyle(.roundedBorder)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Button(parsing ? "解析中" : "解析") { parse() }
                            .buttonStyle(.borderedProminent)
                            .disabled(parsing || input.isEmpty)
                    }
                    Button {
                        if let s = UIPasteboard.general.string {
                            input = s
                            parse()
                        }
                    } label: {
                        Label("粘贴剪贴板并解析", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.bordered)

                    Text("支持推特、Pornhub、抖音、TikTok、IG、YouTube。下载完直接存相册，可后台下载。YouTube 软件里只有有声直链档，1080p 用空间下。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if !errorText.isEmpty {
                        Text(errorText).foregroundStyle(.red).font(.callout)
                    }

                    if dm.busy || !dm.status.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            if dm.busy { ProgressView(value: dm.progress) }
                            Text(dm.status).font(.callout)
                        }
                        .padding()
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    if let result {
                        resultView(result)
                    }
                }
                .padding()
            }
            .navigationTitle("视频链接下载")
        }
    }

    @ViewBuilder
    func resultView(_ r: ParseResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let thumb = r.thumbnail {
                    AsyncImage(url: thumb) { img in
                        img.resizable().scaledToFill()
                    } placeholder: { Color.secondary.opacity(0.2) }
                    .frame(width: 96, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .clipped()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.title).font(.subheadline).lineLimit(3)
                    Text([r.author, r.platform].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(r.variants) { v in
                HStack {
                    VStack(alignment: .leading) {
                        Text(v.label).font(.headline)
                        if !v.detail.isEmpty {
                            Text(v.detail).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        dm.download(v, title: r.title)
                    } label: {
                        Label("下载存相册", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(dm.busy)
                }
                .padding(.vertical, 4)
                Divider()
            }
            if !r.images.isEmpty {
                Button {
                    dm.downloadAllImages(r.images, title: r.title)
                } label: {
                    Label("全部图片无水印存相册（\(r.images.count) 张）", systemImage: "photo.stack")
                }
                .buttonStyle(.borderedProminent)
                .disabled(dm.busy)
                ForEach(r.images) { img in
                    HStack {
                        Text(img.label)
                        Spacer()
                        Button("下载") { dm.download(img, title: r.title) }
                            .buttonStyle(.bordered)
                            .disabled(dm.busy)
                    }
                }
            }
        }
    }

    func parse() {
        parsing = true
        errorText = ""
        result = nil
        let text = input
        Task {
            do {
                result = try await Parsers.parse(text)
            } catch {
                errorText = error.localizedDescription
            }
            parsing = false
        }
    }
}
