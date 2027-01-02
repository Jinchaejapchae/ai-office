import AVFoundation
import AVKit
import AppKit
import Foundation
import SwiftUI
import WebKit

struct HTMLPreviewWebView: NSViewRepresentable {
    let renderKey: String
    let htmlString: String?
    let pdfData: Data?

    final class Coordinator {
        var lastKey: String = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.lastKey != renderKey else { return }
        context.coordinator.lastKey = renderKey
        if let pdf = pdfData {
            webView.load(pdf, mimeType: "application/pdf", characterEncodingName: "utf-8", baseURL: URL(string: "about:blank")!)
        } else if let html = htmlString {
            webView.loadHTMLString(html, baseURL: nil)
        }
    }
}

struct NativeMediaPlayerView: NSViewRepresentable {
    let renderKey: String
    let filename: String
    let data: Data
    var isAudio: Bool = false

    final class Coordinator {
        var lastKey: String = ""
        var player: AVPlayer? = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = !isAudio
        view.showsSharingServiceButton = false
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        guard context.coordinator.lastKey != renderKey else { return }
        context.coordinator.lastKey = renderKey
        context.coordinator.player?.pause()

        let ext = (filename as NSString).pathExtension.lowercased()
        let safeExt = ext.isEmpty ? (isAudio ? "m4a" : "mp4") : ext
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let safeKey = String(renderKey.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ai-office-media-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("\(safeKey).\(safeExt)")
        let existingSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? -1
        if existingSize != data.count {
            try? data.write(to: fileURL, options: .atomic)
        }

        let player = AVPlayer(url: fileURL)
        context.coordinator.player = player
        nsView.player = player
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.player?.pause()
        coordinator.player = nil
        nsView.player = nil
    }
}

struct InlineMediaPreviewView: View {
    @EnvironmentObject var store: OfficeStore
    let attachment: AttachmentMeta
    let artifact: WorkspaceArtifact?
    let isAudio: Bool

    @State private var isExpanded: Bool = false
    @State private var mediaData: Data? = nil
    @State private var isLoading: Bool = false
    @State private var loadFailed: Bool = false

    var body: some View {
        let title = attachment.filename ?? (isAudio ? "오디오" : "영상")
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(OfficeMotion.snappy) {
                        isExpanded.toggle()
                    }
                    if isExpanded && mediaData == nil && !isLoading {
                        loadMedia()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down.circle.fill" : (isAudio ? "play.circle.fill" : "play.rectangle.fill"))
                            .font(.system(size: 15))
                            .foregroundStyle(Color.accentColor)
                        Text(title)
                            .font(.caption.bold())
                            .lineLimit(1)
                        Text(isExpanded ? "접기" : (isAudio ? "재생" : "영상 재생"))
                            .font(.caption2.bold())
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.11), in: Capsule())
                }
                .buttonStyle(.plain)

                if let artifact {
                    Button {
                        store.selectArtifact(artifact)
                    } label: {
                        Label("큰 화면", systemImage: "rectangle.righthalf.inset.filled")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("오른쪽 워크스페이스에서 크게 재생")

                    Button {
                        store.downloadArtifact(artifact)
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("파일 다운로드")
                }
            }

            if isExpanded {
                if isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(isAudio ? "오디오 불러오는 중…" : "영상 불러오는 중…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: isAudio ? 340 : 440, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
                } else if let data = mediaData {
                    NativeMediaPlayerView(
                        renderKey: "inline-\(attachment.id)",
                        filename: title,
                        data: data,
                        isAudio: isAudio
                    )
                    .frame(width: isAudio ? 340 : 440, height: isAudio ? 56 : 256)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                } else if loadFailed {
                    Text("미디어를 불러오지 못했습니다. 다운로드해서 재생해 주세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            }
        }
    }

    private func loadMedia() {
        guard let path = attachment.url else { loadFailed = true; return }
        isLoading = true
        loadFailed = false
        Task {
            let fetched = await store.fetchAttachmentData(path: path)
            isLoading = false
            if let fetched, !fetched.isEmpty {
                mediaData = fetched
            } else {
                loadFailed = true
            }
        }
    }
}
