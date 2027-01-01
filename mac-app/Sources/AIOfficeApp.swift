import AppKit
import AVFoundation
import AVKit
import CryptoKit
import Foundation
import UserNotifications
import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum WorkspaceTab: String, CaseIterable {
    case preview = "시각화"
    case files = "파일"
    case board = "협업 보드"
}

enum ArtifactKind: Equatable {
    case html
    case svg
    case mermaid
    case markdownDoc
    case code
    case image
    case video
    case audio
    case pdf
    case zip
    case attachmentFile
}

struct WorkspaceArtifact: Identifiable, Equatable {
    let id: String
    let title: String
    let filename: String
    let language: String
    let kind: ArtifactKind
    let source: String
    let createdAt: String?
    let inlineContent: String?
    let attachmentPath: String?

    var iconName: String {
        switch kind {
        case .html, .svg, .mermaid: return "sparkles.rectangle.stack"
        case .markdownDoc: return "doc.text.magnifyingglass"
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .zip: return "archivebox"
        case .code: return "doc.text"
        case .attachmentFile: return "doc"
        }
    }

    var isVisualWeb: Bool {
        kind == .html || kind == .svg || kind == .mermaid || kind == .markdownDoc
    }
}

enum ArtifactExtractor {
    private static let fenceOpenRegex = try? NSRegularExpression(
        pattern: #"^\s*(`{3,})\s*([A-Za-z0-9_+.-]*)(?:[:\s]+([^\n`]+))?\s*$"#,
        options: []
    )
    private static let fenceCloseRegex = try? NSRegularExpression(
        pattern: #"^\s*(`{3,})\s*$"#,
        options: []
    )
    private static let htmlTitleRegex = try? NSRegularExpression(
        pattern: #"<title[^>]*>([\s\S]*?)</title>"#,
        options: [.caseInsensitive]
    )

    private struct ParsedFence {
        let lang: String
        let filename: String
        let body: String
        let isVisual: Bool
    }

    private static func isVisualBlock(lang: String, body: String) -> Bool {
        if lang == "html" || lang == "htm" || lang == "svg" || lang == "mermaid" {
            return true
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lang.isEmpty && (trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html") || trimmed.hasPrefix("<svg")) {
            return true
        }
        return false
    }

    private static func repairTruncatedVisual(lang: String, body: String) -> String {
        let lower = body.lowercased()
        var out = body
        if lang == "html" || lang == "htm" || lower.contains("<!doctype html") || lower.contains("<html") {
            let lastScriptOpen = lower.range(of: "<script", options: .backwards)?.lowerBound
            let lastScriptClose = lower.range(of: "</script", options: .backwards)?.lowerBound
            if let so = lastScriptOpen, (lastScriptClose == nil || so > lastScriptClose!) {
                out += "\n</script>"
            }
            let lastStyleOpen = lower.range(of: "<style", options: .backwards)?.lowerBound
            let lastStyleClose = lower.range(of: "</style", options: .backwards)?.lowerBound
            if let so = lastStyleOpen, (lastStyleClose == nil || so > lastStyleClose!) {
                out += "\n</style>"
            }
            if !lower.contains("</body>") { out += "\n</body>" }
            if !lower.contains("</html>") { out += "\n</html>" }
        } else if lang == "svg" || lower.contains("<svg") {
            if !lower.contains("</svg>") { out += "\n</svg>" }
        }
        return out
    }

    private static func extractHTMLTitleFilename(_ html: String) -> String? {
        guard let re = htmlTitleRegex else { return nil }
        let ns = html as NSString
        guard let m = re.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)),
              m.range(at: 1).location != NSNotFound else { return nil }
        let rawTitle = ns.substring(with: m.range(at: 1))
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if rawTitle.isEmpty { return nil }
        let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|")
        let cleaned = rawTitle.components(separatedBy: forbidden).joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let shortened = cleaned.count > 40 ? String(cleaned.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
        return shortened.lowercased().hasSuffix(".html") ? shortened : "\(shortened).html"
    }

    private static func parseFences(in text: String) -> (fences: [ParsedFence], strippedText: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var fences: [ParsedFence] = []
        var keptLines: [String] = []

        var inFence = false
        var openTickCount = 3
        var openLang = ""
        var openFilename = ""
        var openHeaderLine = ""
        var buffer: [String] = []

        for line in lines {
            if !inFence {
                if let re = fenceOpenRegex {
                    let ns = line as NSString
                    if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                        let ticks = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : "```"
                        let lang = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)).lowercased() : ""
                        let fname = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
                        inFence = true
                        openTickCount = ticks.count
                        openLang = lang
                        openFilename = fname
                        openHeaderLine = line
                        buffer = []
                        continue
                    }
                }
                keptLines.append(line)
            } else {
                var isClosing = false
                if let re = fenceCloseRegex {
                    let ns = line as NSString
                    if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                       m.range(at: 1).location != NSNotFound {
                        let closeTicks = ns.substring(with: m.range(at: 1))
                        if closeTicks.count >= openTickCount {
                            isClosing = true
                        }
                    }
                }
                if isClosing {
                    let body = buffer.joined(separator: "\n")
                    let visual = isVisualBlock(lang: openLang, body: body)
                    if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        fences.append(ParsedFence(lang: openLang, filename: openFilename, body: body, isVisual: visual))
                    }
                    if !visual {
                        keptLines.append(openHeaderLine)
                        keptLines.append(contentsOf: buffer)
                        keptLines.append(line)
                    }
                    inFence = false
                    openLang = ""
                    openFilename = ""
                    openHeaderLine = ""
                    buffer = []
                } else {
                    buffer.append(line)
                }
            }
        }

        // Recover truncated/unclosed trailing visual fence (e.g. HTML/SVG cut off before closing ```)
        if inFence {
            let rawBody = buffer.joined(separator: "\n")
            if isVisualBlock(lang: openLang, body: rawBody),
               !rawBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let repaired = repairTruncatedVisual(lang: openLang, body: rawBody)
                fences.append(ParsedFence(lang: openLang, filename: openFilename, body: repaired, isVisual: true))
            } else {
                keptLines.append(openHeaderLine)
                keptLines.append(contentsOf: buffer)
            }
        }

        var stripped = keptLines.joined(separator: "\n")
        while stripped.contains("\n\n\n") {
            stripped = stripped.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return (fences, stripped.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func isSubstantiveDeliverable(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 120 { return true }
        if trimmed.contains("\n#") || trimmed.hasPrefix("#") || trimmed.contains("\n- ") || trimmed.contains("\n1. ") || trimmed.contains("|") {
            return trimmed.count >= 50
        }
        return false
    }

    static func extract(from items: [ChatItem], includeDocs: Bool = true) -> [WorkspaceArtifact] {
        var list: [WorkspaceArtifact] = []
        var latestByAgent: [String: (item: ChatItem, text: String)] = [:]
        for item in items {
            let text = (item.source == "web" ? item.message : item.reply) ?? ""
            if !text.isEmpty && text.contains("```") {
                let parsed = parseFences(in: text)
                for (idx, block) in parsed.fences.enumerated() {
                    let langRaw = block.lang
                    let nameRaw = block.filename
                    let body = block.body
                    if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }

                    let kind: ArtifactKind
                    let defaultExt: String
                    let lowerBody = body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    switch langRaw {
                    case "html", "htm":
                        kind = .html; defaultExt = "html"
                    case "svg":
                        kind = .svg; defaultExt = "svg"
                    case "mermaid":
                        kind = .mermaid; defaultExt = "mmd"
                    case "md", "markdown":
                        kind = .code; defaultExt = "md"
                    case "csv":
                        kind = .code; defaultExt = "csv"
                    case "json":
                        kind = .code; defaultExt = "json"
                    case "py", "python":
                        kind = .code; defaultExt = "py"
                    case "js", "javascript":
                        kind = .code; defaultExt = "js"
                    case "ts", "typescript":
                        kind = .code; defaultExt = "ts"
                    case "swift":
                        kind = .code; defaultExt = "swift"
                    default:
                        if lowerBody.hasPrefix("<!doctype html") || lowerBody.hasPrefix("<html") {
                            kind = .html; defaultExt = "html"
                        } else if lowerBody.hasPrefix("<svg") {
                            kind = .svg; defaultExt = "svg"
                        } else {
                            kind = .code; defaultExt = langRaw.isEmpty ? "txt" : langRaw
                        }
                    }
                    let titleName = (kind == .html && nameRaw.isEmpty) ? extractHTMLTitleFilename(body) : nil
                    let fallbackName = "\(item.source)-\(kind == .code ? "file" : "visual")-\(idx + 1).\(defaultExt)"
                    let filename = !nameRaw.isEmpty ? nameRaw : (titleName ?? fallbackName)
                    list.append(WorkspaceArtifact(
                        id: "code-\(item.id)-\(idx)",
                        title: filename,
                        filename: filename,
                        language: langRaw.isEmpty ? defaultExt : langRaw,
                        kind: kind,
                        source: item.source,
                        createdAt: item.replied_at ?? item.created_at,
                        inlineContent: body,
                        attachmentPath: nil
                    ))
                }
            }
            if includeDocs && item.source != "web" && item.passed != true {
                if item.kind == "conclusion", let c = item.conclusion {
                    var lines: [String] = ["# 회의 결론 · 통합 요약"]
                    if let d = c.decided, !d.isEmpty {
                        lines.append("\n## 결정된 내용")
                        for row in d { lines.append("- \(row)") }
                    }
                    if let h = c.held, !h.isEmpty {
                        lines.append("\n## 보류 · 추가 확인")
                        for row in h { lines.append("- \(row)") }
                    }
                    if let o = c.owners?.values, !o.isEmpty {
                        lines.append("\n## 담당자\n" + o.joined(separator: ", "))
                    }
                    if let a = c.approval_needed?.text, !a.isEmpty {
                        lines.append("\n## 대표님 확인 필요\n\(a)")
                    }
                    let md = lines.joined(separator: "\n")
                    list.append(WorkspaceArtifact(
                        id: "concl-\(item.id)",
                        title: "결론-요약.html",
                        filename: "결론-요약.html",
                        language: "html",
                        kind: .markdownDoc,
                        source: item.source,
                        createdAt: item.replied_at ?? item.created_at,
                        inlineContent: md,
                        attachmentPath: nil
                    ))
                } else if !text.isEmpty {
                    let clean = stripVisualBlocks(from: text)
                    if isSubstantiveDeliverable(clean) {
                        latestByAgent[item.source] = (item: item, text: clean)
                        let agentName = OfficeCatalog.displayName(for: item.source)
                        list.append(WorkspaceArtifact(
                            id: "doc-\(item.id)",
                            title: "\(agentName)-리포트.html",
                            filename: "\(agentName)-리포트.html",
                            language: "html",
                            kind: .markdownDoc,
                            source: item.source,
                            createdAt: item.replied_at ?? item.created_at,
                            inlineContent: "# \(agentName) 결과물\n\n\(clean)",
                            attachmentPath: nil
                        ))
                    }
                }
            }
            if let files = item.attachments {
                for att in files {
                    guard let path = att.url else { continue }
                    let fname = att.filename ?? "첨부파일"
                    let lower = fname.lowercased()
                    let kind: ArtifactKind
                    if att.kind == "image" || lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".webp") || lower.hasSuffix(".gif") {
                        kind = .image
                    } else if att.kind == "video" || lower.hasSuffix(".mp4") || lower.hasSuffix(".mov") || lower.hasSuffix(".m4v") || lower.hasSuffix(".webm") || lower.hasSuffix(".mkv") {
                        kind = .video
                    } else if att.kind == "audio" || lower.hasSuffix(".mp3") || lower.hasSuffix(".m4a") || lower.hasSuffix(".wav") || lower.hasSuffix(".aac") || lower.hasSuffix(".flac") || lower.hasSuffix(".ogg") {
                        kind = .audio
                    } else if lower.hasSuffix(".pdf") {
                        kind = .pdf
                    } else if lower.hasSuffix(".html") || lower.hasSuffix(".htm") {
                        kind = .html
                    } else if lower.hasSuffix(".svg") {
                        kind = .svg
                    } else if lower.hasSuffix(".zip") {
                        kind = .zip
                    } else {
                        kind = .attachmentFile
                    }
                    list.append(WorkspaceArtifact(
                        id: "att-\(item.id)-\(att.id)",
                        title: fname,
                        filename: fname,
                        language: (fname as NSString).pathExtension.lowercased(),
                        kind: kind,
                        source: item.source,
                        createdAt: item.replied_at ?? item.created_at,
                        inlineContent: nil,
                        attachmentPath: path
                    ))
                }
            }
        }
        let reversed = Array(list.reversed())
        let realFiles = reversed.filter { art in art.kind != .markdownDoc }
        var docFiles = reversed.filter { art in art.kind == .markdownDoc }
        if includeDocs && latestByAgent.count >= 2 {
            var sections: [String] = ["# 비서실 통합 리포트"]
            for agent in OfficeCatalog.agents {
                if let entry = latestByAgent[agent.id] {
                    sections.append("## \(agent.displayName)\n\n\(entry.text)")
                }
            }
            let combinedMD = sections.joined(separator: "\n\n---\n\n")
            let combined = WorkspaceArtifact(
                id: "combined-\(items.last?.id ?? "latest")",
                title: "통합-리포트.html",
                filename: "통합-리포트.html",
                language: "html",
                kind: .markdownDoc,
                source: "muse",
                createdAt: items.last?.replied_at ?? items.last?.created_at,
                inlineContent: combinedMD,
                attachmentPath: nil
            )
            docFiles.insert(combined, at: 0)
        }
        return realFiles + docFiles
    }

    static func stripVisualBlocks(from text: String) -> String {
        guard text.contains("```") else { return text }
        return parseFences(in: text).strippedText
    }

    private static func containsMathSyntax(_ text: String) -> Bool {
        return text.contains("$$") || text.contains("\\(") || text.contains("\\[") || text.contains("$")
    }

    private static let katexAutoInjectSnippet = """
    <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css">
    <script defer src="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.js"></script>
    <script defer src="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/contrib/auto-render.min.js" onload="if(window.renderMathInElement){renderMathInElement(document.body,{delimiters:[{left:'$$',right:'$$',display:true},{left:'\\\\[',right:'\\\\]',display:true},{left:'\\\\(',right:'\\\\)',display:false},{left:'$',right:'$',display:false}],ignoredTags:['script','noscript','style','textarea','pre','code'],throwOnError:false});}"></script>
    """

    static func injectKaTeXIfNeeded(_ html: String) -> String {
        let lower = html.lowercased()
        if lower.contains("katex") || lower.contains("mathjax") {
            return html
        }
        guard containsMathSyntax(html) else { return html }
        if let headRange = html.range(of: "</head>", options: .caseInsensitive) {
            var copy = html
            copy.insert(contentsOf: "\n" + katexAutoInjectSnippet + "\n", at: headRange.lowerBound)
            return copy
        }
        if let bodyRange = html.range(of: "</body>", options: .caseInsensitive) {
            var copy = html
            copy.insert(contentsOf: "\n" + katexAutoInjectSnippet + "\n", at: bodyRange.lowerBound)
            return copy
        }
        return html + "\n" + katexAutoInjectSnippet
    }

    static func wrapHTML(for artifact: WorkspaceArtifact, rawText: String) -> String {
        switch artifact.kind {
        case .html:
            return injectKaTeXIfNeeded(rawText)
        case .svg:
            return """
            <!doctype html><html><head><meta charset="utf-8"><style>
            body{margin:0;padding:16px;background:#ffffff;display:flex;justify-content:center;align-items:center;min-height:100vh;box-sizing:border-box;}
            svg{max-width:100%;height:auto;}
            </style></head><body>\(rawText)</body></html>
            """
        case .mermaid:
            let escaped = rawText
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return """
            <!doctype html><html><head><meta charset="utf-8">
            <script src="https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js"></script>
            <style>body{margin:0;padding:20px;font-family:-apple-system,sans-serif;background:#fff;}</style>
            </head><body><div class="mermaid">\(escaped)</div>
            <script>if(window.mermaid){mermaid.initialize({startOnLoad:true});}</script>
            </body></html>
            """
        case .markdownDoc:
            return renderMarkdownHTML(rawText)
        default:
            return rawText
        }
    }

    static func renderMarkdownHTML(_ md: String) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
             .replacingOccurrences(of: "<", with: "&lt;")
             .replacingOccurrences(of: ">", with: "&gt;")
        }
        func inlineFmt(_ s: String) -> String {
            var out = esc(s)
            if let boldRe = try? NSRegularExpression(pattern: #"\*\*(.+?)\*\*"#) {
                out = boldRe.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "<strong>$1</strong>")
            }
            if let codeRe = try? NSRegularExpression(pattern: #"`([^`]+)`"#) {
                out = codeRe.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "<code>$1</code>")
            }
            return out
        }
        var htmlLines: [String] = []
        var inList = false
        for rawLine in md.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if inList { htmlLines.append("</ul>"); inList = false }
                continue
            }
            if line == "---" || line == "***" {
                if inList { htmlLines.append("</ul>"); inList = false }
                htmlLines.append("<hr/>")
            } else if line.hasPrefix("### ") {
                if inList { htmlLines.append("</ul>"); inList = false }
                htmlLines.append("<h3>\(inlineFmt(String(line.dropFirst(4))))</h3>")
            } else if line.hasPrefix("## ") {
                if inList { htmlLines.append("</ul>"); inList = false }
                htmlLines.append("<h2>\(inlineFmt(String(line.dropFirst(3))))</h2>")
            } else if line.hasPrefix("# ") {
                if inList { htmlLines.append("</ul>"); inList = false }
                htmlLines.append("<h1>\(inlineFmt(String(line.dropFirst(2))))</h1>")
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                if !inList { htmlLines.append("<ul>"); inList = true }
                htmlLines.append("<li>\(inlineFmt(String(line.dropFirst(2))))</li>")
            } else {
                if inList { htmlLines.append("</ul>"); inList = false }
                htmlLines.append("<p>\(inlineFmt(line))</p>")
            }
        }
        if inList { htmlLines.append("</ul>") }
        let body = htmlLines.joined(separator: "\n")
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>
        :root { color-scheme: light dark; }
        body {
            margin: 0; padding: 20px 22px;
            font-family: -apple-system, BlinkMacSystemFont, "Apple SD Gothic Neo", sans-serif;
            font-size: 14px; line-height: 1.65;
            color: #1d1d1f; background: transparent;
        }
        @media (prefers-color-scheme: dark) {
            body { color: #f5f5f7; }
            code { background: rgba(255,255,255,0.12); }
            hr { border-color: rgba(255,255,255,0.14); }
        }
        h1 { font-size: 19px; margin: 0 0 12px; padding-bottom: 8px; border-bottom: 1px solid rgba(128,128,128,0.22); }
        h2 { font-size: 15.5px; margin: 18px 0 8px; color: #0a84ff; }
        h3 { font-size: 14px; margin: 14px 0 6px; }
        p { margin: 0 0 10px; }
        ul { margin: 0 0 12px; padding-left: 20px; }
        li { margin-bottom: 5px; }
        code { font-family: ui-monospace, Menlo, monospace; font-size: 12.5px; padding: 2px 5px; border-radius: 5px; background: rgba(0,0,0,0.06); }
        hr { border: none; border-top: 1px solid rgba(128,128,128,0.22); margin: 18px 0; }
        </style></head><body>\(body)</body></html>
        """
        return injectKaTeXIfNeeded(html)
    }
}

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

// MARK: - Domain & Metadata

struct AgentInfo: Identifiable, Hashable {
    let id: String
    let displayName: String
    let isCore: Bool
    let accent: Color
}

struct MentionCandidate: Identifiable, Equatable {
    let id: String
    let label: String
    let subtitle: String
    let insertText: String
    let keywords: [String]
}

enum OfficeCatalog {
    static let defaultRelayURL = "http://localhost:8000"

    static let agents: [AgentInfo] = [
        AgentInfo(id: "muse", displayName: "뮤즈", isCore: true, accent: Color(red: 0.54, green: 0.36, blue: 0.90)),
        AgentInfo(id: "gemini", displayName: "Gemini", isCore: true, accent: Color(red: 0.22, green: 0.48, blue: 0.95)),
        AgentInfo(id: "claude", displayName: "Claude", isCore: true, accent: Color(red: 0.88, green: 0.44, blue: 0.24)),
        AgentInfo(id: "antigravity", displayName: "Antigravity", isCore: true, accent: Color(red: 0.08, green: 0.62, blue: 0.78)),
        AgentInfo(id: "pickle", displayName: "피클", isCore: false, accent: Color(red: 0.16, green: 0.66, blue: 0.42)),
        AgentInfo(id: "rok", displayName: "록비서", isCore: false, accent: Color(red: 0.18, green: 0.54, blue: 0.86)),
        AgentInfo(id: "click", displayName: "클릭", isCore: false, accent: Color(red: 0.85, green: 0.55, blue: 0.12)),
        AgentInfo(id: "butjjang", displayName: "붓짱", isCore: false, accent: Color(red: 0.90, green: 0.45, blue: 0.58)),
        AgentInfo(id: "bird", displayName: "버드", isCore: false, accent: Color(red: 0.20, green: 0.64, blue: 0.68)),
        AgentInfo(id: "gpt", displayName: "ChatGPT", isCore: false, accent: Color(red: 0.06, green: 0.64, blue: 0.50)),
    ]

    static let coreAgents: [AgentInfo] = agents.filter { $0.isCore }
    static let extraAgents: [AgentInfo] = agents.filter { !$0.isCore }
    static let turnOptions: [Int] = [4, 6, 8, 12, 20, 30]

    static func displayName(for source: String) -> String {
        if source == "web" { return "대표님" }
        if source == "nabdori" { return "납돌이" }
        return agents.first(where: { $0.id == source })?.displayName ?? source
    }

    static func accent(for source: String) -> Color {
        if source == "web" { return Color(red: 0.12, green: 0.22, blue: 0.52) }
        return agents.first(where: { $0.id == source })?.accent ?? .accentColor
    }
}

@MainActor
enum AgentLogoStore {
    private static var cache: [String: NSImage] = [:]

    static func image(for source: String) -> NSImage? {
        if let cached = cache[source] { return cached }
        guard let url = Bundle.main.url(forResource: "agent-\(source)", withExtension: "png"),
              let img = NSImage(contentsOf: url) else {
            return nil
        }
        cache[source] = img
        return img
    }
}

struct AgentAvatarBadge: View {
    let source: String
    var size: CGFloat = 22
    var isBusy: Bool = false
    var alwaysAnimate: Bool = false

    @State private var isHovered: Bool = false
    @State private var pulsePhase: Bool = false
    @State private var spinPhase: Bool = false

    private var isAnimating: Bool { isBusy || alwaysAnimate }

    private var busyOffsetY: CGFloat {
        guard isAnimating && pulsePhase else { return 0 }
        switch source {
        case "muse": return -3.0
        case "antigravity": return -3.5
        case "gpt": return 0
        default: return -2.0
        }
    }

    private var busyRotation: Double {
        if isAnimating {
            switch source {
            case "muse": return pulsePhase ? 7.0 : -6.0
            case "gemini": return pulsePhase ? 14.0 : 0.0
            case "claude": return pulsePhase ? 11.0 : -11.0
            case "antigravity": return pulsePhase ? -5.0 : 3.0
            case "gpt": return 0.0
            default: return pulsePhase ? 5.0 : -5.0
            }
        }
        return isHovered ? -6.0 : 0.0
    }

    private var busyScale: CGFloat {
        if isAnimating {
            switch source {
            case "gemini": return pulsePhase ? 1.11 : 1.0
            case "muse", "claude": return pulsePhase ? 1.08 : 0.98
            default: return pulsePhase ? 1.06 : 1.0
            }
        }
        return isHovered ? 1.12 : 1.0
    }

    var body: some View {
        let accent = OfficeCatalog.accent(for: source)
        let isFullBleed = (source == "muse")
        let img = AgentLogoStore.image(for: source)
        ZStack {
            if isFullBleed {
                Circle().fill(Color.clear)
            } else {
                Circle().fill(accent.opacity(isBusy ? 0.22 : 0.14))
            }
            if let img {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: isFullBleed ? .fill : .fit)
                    .frame(width: isFullBleed ? size : size * 0.68, height: isFullBleed ? size : size * 0.68)
                    .rotationEffect(.degrees(isAnimating && source == "gpt" && spinPhase ? 360 : 0))
            } else {
                Circle()
                    .fill(accent)
                    .frame(width: size * 0.48, height: size * 0.48)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(accent.opacity(isBusy ? 0.65 : 0.38), lineWidth: isBusy ? 1.6 : 1.2)
        )
        .scaleEffect(busyScale)
        .rotationEffect(.degrees(busyRotation))
        .offset(y: busyOffsetY)
        .onHover { hovering in
            withAnimation(.spring(response: 0.22, dampingFraction: 0.62)) {
                isHovered = hovering
            }
        }
        .onAppear {
            if isAnimating { startBusyMotion() }
        }
        .onChange(of: isAnimating) { _, nowAnimating in
            if nowAnimating {
                startBusyMotion()
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    pulsePhase = false
                    spinPhase = false
                }
            }
        }
    }

    private func startBusyMotion() {
        pulsePhase = false
        spinPhase = false
        if source == "gpt" {
            withAnimation(.linear(duration: 2.8).repeatForever(autoreverses: false)) {
                spinPhase = true
            }
        } else {
            let duration: Double = (source == "muse") ? 0.55 : (source == "antigravity" ? 0.75 : 0.80)
            withAnimation(.easeInOut(duration: duration).repeatForever(autoreverses: true)) {
                pulsePhase = true
            }
        }
    }
}

private final class DockTileLiveView: NSView {
    var baseIcon: NSImage?
    var phase: Int = 0
    var active: Bool = false

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
        guard let icon = baseIcon else { return }

        let bounds = self.bounds
        let t = Double(phase) * (.pi / 3.0)
        let bobY: CGFloat = active ? CGFloat(sin(t) * 5.0) : 0
        let angleDeg: CGFloat = active ? CGFloat(sin(t * 0.5) * 5.5) : 0
        let scale: CGFloat = active ? CGFloat(1.0 + sin(t) * 0.03) : 1.0

        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: bounds.midX, yBy: bounds.midY + bobY)
        transform.rotate(byDegrees: angleDeg)
        transform.scale(by: scale)
        transform.translateX(by: -bounds.midX, yBy: -bounds.midY)
        transform.concat()

        let inset: CGFloat = active ? 8 : 2
        let drawRect = bounds.insetBy(dx: inset, dy: inset)
        icon.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        if active {
            let dotSize: CGFloat = max(20, bounds.width * 0.22)
            let dotRect = NSRect(x: bounds.width - dotSize - 10, y: 10, width: dotSize, height: dotSize)
            let halo = NSBezierPath(ovalIn: dotRect.insetBy(dx: -3, dy: -3))
            NSColor.white.withAlphaComponent(0.92).setFill()
            halo.fill()
            let dot = NSBezierPath(ovalIn: dotRect)
            let pulseAlpha: CGFloat = 0.72 + CGFloat((sin(t) + 1.0) * 0.14)
            NSColor.systemGreen.withAlphaComponent(pulseAlpha).setFill()
            dot.fill()
        }
    }
}

@MainActor
final class DockIconAnimator {
    static let shared = DockIconAnimator()

    private var timer: Timer?
    private var liveView: DockTileLiveView?
    private var isBusy: Bool = false

    func setBusy(_ busy: Bool) {
        let wasBusy = isBusy
        isBusy = busy
        if busy {
            startAnimating()
        } else {
            stopAnimating()
            if wasBusy && !NSApp.isActive {
                NSApp.requestUserAttention(.informationalRequest)
            }
        }
    }

    private func startAnimating() {
        if liveView == nil {
            let view = DockTileLiveView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
            view.baseIcon = NSApp.applicationIconImage
            liveView = view
        }
        guard let view = liveView else { return }
        view.active = true
        NSApp.dockTile.contentView = view
        NSApp.dockTile.display()

        guard timer == nil else { return }
        // 0.22초마다 다시 그리면 비서가 길게 일할 때 계속 CPU를 쓴다. 0.5초면 움직임은 보이고 그리기는 절반 아래다.
        let tick = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let view = self.liveView, self.isBusy else { return }
                view.phase = (view.phase + 1) % 24
                view.needsDisplay = true
                NSApp.dockTile.display()
            }
        }
        tick.tolerance = 0.15
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
    }

    private func stopAnimating() {
        timer?.invalidate()
        timer = nil
        if let view = liveView {
            view.active = false
            view.phase = 0
            view.needsDisplay = true
        }
        NSApp.dockTile.contentView = nil
        NSApp.dockTile.display()
    }
}

enum OfficeMotion {
    static let snappy = Animation.spring(response: 0.22, dampingFraction: 0.88, blendDuration: 0.04)
    static let fast = Animation.spring(response: 0.16, dampingFraction: 0.86, blendDuration: 0.03)
    static let gentle = Animation.spring(response: 0.26, dampingFraction: 0.90)
    static let sidebar = Animation.spring(response: 0.30, dampingFraction: 0.88, blendDuration: 0.05)
}

struct SnappyPressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.95
    var elevated: Bool = true

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let base = configuration.label
            .offset(y: configuration.isPressed ? 0.8 : 0.0)
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .brightness(configuration.isPressed ? -0.03 : 0.0)
        if elevated {
            base
                .shadow(
                    color: Color.black.opacity(configuration.isPressed ? 0.04 : 0.10),
                    radius: configuration.isPressed ? 1 : 3,
                    x: 0,
                    y: configuration.isPressed ? 0.5 : 1.5
                )
                .animation(OfficeMotion.fast, value: configuration.isPressed)
        } else {
            base
                .animation(OfficeMotion.fast, value: configuration.isPressed)
        }
    }
}

// MARK: - API Models (Resilient Decoding)

struct FlexibleStringList: Codable, Hashable {
    let values: [String]

    init(_ values: [String] = []) {
        self.values = values
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let arr = try? container.decode([String].self) {
            self.values = arr
        } else if let dict = try? container.decode([String: String].self) {
            self.values = dict.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        } else if let str = try? container.decode(String.self), !str.isEmpty {
            self.values = [str]
        } else {
            self.values = []
        }
    }
}

struct FlexibleApproval: Codable, Hashable {
    let text: String?
    let needed: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let b = try? container.decode(Bool.self) {
            self.needed = b
            self.text = b ? "필요" : nil
        } else if let s = try? container.decode(String.self) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            self.needed = !trimmed.isEmpty && trimmed.lowercased() != "false" && trimmed != "불필요"
            self.text = self.needed ? trimmed : nil
        } else {
            self.needed = false
            self.text = nil
        }
    }
}

struct ReplyQuote: Codable, Hashable {
    let name: String?
    let text: String?
}

struct AttachmentMeta: Codable, Hashable, Identifiable {
    let id: String
    let filename: String?
    let kind: String?
    let url: String?
    let size: Int?
}

struct ConclusionData: Codable, Hashable {
    let decided: [String]?
    let held: [String]?
    let owners: FlexibleStringList?
    let approval_needed: FlexibleApproval?
}

struct ChatItem: Codable, Hashable, Identifiable {
    let id: String
    let seq: Int?
    let display_seq: Int?
    let source: String
    let kind: String?
    let status: String?
    let message: String?
    let reply: String?
    let passed: Bool?
    let mode: String?
    let created_at: String?
    let replied_at: String?
    let acked: Bool?
    let meeting_id: String?
    let turn_index: Int?
    let meeting_turns: Int?
    let reply_to: String?
    let reply_quote: ReplyQuote?
    let agenda_id: String?
    let attachments: [AttachmentMeta]?
    let conclusion: ConclusionData?
}

struct ActiveMeeting: Codable, Hashable, Identifiable {
    var id: String { meeting_id }
    let meeting_id: String
    let topic: String?
    let participants: [String]?
    let mode: String?
    let meeting_turns: Int?
    let speech_count: Int?
    let claim_queue: [String]?
    let mentioned: [String]?
    let ended: Bool?
}

struct AgendaItem: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let status: String
    let created_at: String?
}

struct ChatSession: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let created_at: String?
    let updated_at: String?
    let message_count: Int?
    var archived: Bool? = nil
}

struct SessionMutationResponse: Codable {
    let ok: Bool?
    let session: ChatSession?
    let sessions: [ChatSession]?
    let reset_only: Bool?
    let next_session_id: String?
}

struct FeedResponse: Codable {
    let items: [ChatItem]?
    let active_meetings: [ActiveMeeting]?
    let agendas: [AgendaItem]?
    let sessions: [ChatSession]?
    let local_exec: String?
    let owner_name: String?
    let owner_nickname: String?
    let owner_default_name: String?
    let deleted_artifacts: [String]?
    let agent_status: [String: AgentStatusEntry]?
    let agent_usage: [String: AgentUsageEntry]?
    let has_more: Bool?
    let oldest_seq: Int?
    let newest_seq: Int?
    let delta: Bool?
    let cleared_before_seq: Int?
    let total_session_items: Int?
    let archived_sessions_count: Int?
}

struct AgentStatusEntry: Codable, Equatable {
    let status: String?
    let reset_at: String?
}

struct AgentUsageCounts: Codable, Equatable {
    let calls: Int?
    let input_tokens: Int?
    let output_tokens: Int?
}

struct AgentUsageLimit: Codable, Equatable {
    let window: String?
    let used_percent: Double?
    let resets_at: String?
}

/// 릴레이 피드의 agent_usage: 폴러가 보고한 모델별 사용량과 CLI가 알려 준 한도.
struct AgentUsageEntry: Codable, Equatable {
    let today: AgentUsageCounts?
    let this_month: AgentUsageCounts?
    let limits: [AgentUsageLimit]?
    let via: String?  // 뮤즈가 실제로 답한 모델의 줄 이름(claude·gemini·antigravity·gpt)
}

/// 모델 메뉴 한 줄에 보일 사용량. bar는 남은 %(없으면 막대 없이 숫자만).
struct ModelUsageInfo: Equatable {
    let bar: Double?
    let text: String
    let sub: String
    let low: Bool
}

enum ModelUsageFormat {
    static let windowLabels: [String: String] = [
        "five_hour": "5시간 한도", "seven_day": "주간 한도", "seven_day_opus": "주간 Opus 한도",
        "seven_day_sonnet": "주간 Sonnet 한도", "primary": "짧은 한도", "secondary": "주간 한도",
        "daily": "하루 한도", "monthly": "이달 한도", "other": "한도",
    ]

    static func date(_ iso: String?) -> Date? {
        guard let iso, !iso.isEmpty else { return nil }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: iso) { return d }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return frac.date(from: iso)
    }

    static func countdown(_ iso: String?, now: Date = Date()) -> String? {
        guard let target = date(iso) else { return nil }
        let mins = Int((target.timeIntervalSince(now) / 60).rounded())
        if mins <= 0 { return "초기화 예정 시각 지남" }
        if mins < 60 { return "약 \(mins)분 후 초기화" }
        let hours = mins / 60
        if hours < 48 { return "약 \(hours)시간 \(mins % 60)분 후 초기화" }
        return "약 \(Int((Double(hours) / 24).rounded()))일 후 초기화"
    }

    static func tokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return "\(Int((Double(n) / 1_000).rounded()))K" }
        return "\(n)"
    }

    /// 웹 화면(app.js modelUsageInfo)과 같은 규칙.
    static func info(usage: AgentUsageEntry?, status: AgentStatusEntry?) -> ModelUsageInfo? {
        let limits = (usage?.limits ?? []).filter { $0.used_percent != nil }
        if let worst = limits.max(by: { ($0.used_percent ?? 0) < ($1.used_percent ?? 0) }) {
            let left = max(0, Int((100 - (worst.used_percent ?? 0)).rounded()))
            var parts = [windowLabels[worst.window ?? ""] ?? "한도"]
            if let cd = countdown(worst.resets_at) { parts.append(cd) }
            return ModelUsageInfo(bar: Double(left), text: left <= 0 ? "한도 소진" : "\(left)% 남음",
                                  sub: parts.joined(separator: " · "), low: left <= 15)
        }
        if status?.status == "quota_exceeded" {
            return ModelUsageInfo(bar: 0, text: "한도 소진", sub: countdown(status?.reset_at) ?? "초기화 시각 모름", low: true)
        }
        if let today = usage?.today {
            // 보고가 있으면 아직 답하지 않은 날(0회)도 앱을 열자마자 줄을 보여 준다.
            let calls = today.calls ?? 0
            let tokens = (today.input_tokens ?? 0) + (today.output_tokens ?? 0)
            return ModelUsageInfo(bar: nil, text: "오늘 \(calls)회",
                                  sub: tokens > 0 ? "오늘 토큰 \(self.tokens(tokens))" : "남은 한도는 알려 주지 않는 모델",
                                  low: false)
        }
        return nil
    }
}

/// 모델 메뉴의 사용량 줄: 한도 이름·초기화까지 남은 시간, 남은 %, 막대.
struct ModelUsageRow: View {
    let info: ModelUsageInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(info.sub)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0)
                Spacer(minLength: 6)
                Text(info.text)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(info.low ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
            }
            if let bar = info.bar {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(info.low ? Color.orange : Color.accentColor)
                            .frame(width: geo.size.width * CGFloat((info.low && bar == 0) ? 1 : bar / 100))
                    }
                }
                .frame(height: 5)
                .accessibilityLabel("남은 한도 \(Int(bar))%")
            }
        }
    }
}

struct UploadResponse: Codable {
    let id: String
    let filename: String?
    let kind: String?
    let size: Int?
}

// MARK: - Date Formatting

enum TimeHelper {
    private static let isoWithFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let dayDividerFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy년 M월 d일 (E)"
        return f
    }()

    private static let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let fullTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    static func parse(_ iso: String?) -> Date? {
        guard let iso = iso, !iso.isEmpty else { return nil }
        if let d = isoWithFrac.date(from: iso) { return d }
        if let d = isoBasic.date(from: iso) { return d }
        return nil
    }

    static func dayKey(_ iso: String?) -> String {
        guard let d = parse(iso) else { return "" }
        return dayKeyFormatter.string(from: d)
    }

    static func dayDivider(_ iso: String?) -> String {
        guard let d = parse(iso) else { return "" }
        return dayDividerFormatter.string(from: d)
    }

    static func shortTime(_ iso: String?) -> String {
        guard let d = parse(iso) else { return "" }
        return shortTimeFormatter.string(from: d)
    }

    static func fullTime(_ iso: String?) -> String {
        guard let d = parse(iso) else { return "" }
        return fullTimeFormatter.string(from: d)
    }

    static func bubbleTimeLabel(item: ChatItem, isPending: Bool) -> (label: String, tooltip: String) {
        let created = shortTime(item.created_at)
        let replied = shortTime(item.replied_at)
        if item.source == "web" {
            return (
                created.isEmpty ? "" : "보냄 \(created)",
                item.created_at == nil ? "" : "보낸 시각: \(fullTime(item.created_at))"
            )
        }
        if isPending {
            return (
                created.isEmpty ? "" : "시작 \(created)",
                item.created_at == nil ? "" : "작업 시작(요청): \(fullTime(item.created_at))"
            )
        }
        if !created.isEmpty && !replied.isEmpty && created != replied {
            return (
                "시작 \(created) → 완료 \(replied)",
                "시작: \(fullTime(item.created_at)) / 완료: \(fullTime(item.replied_at))"
            )
        }
        let doneIso = item.replied_at ?? item.created_at
        let doneShort = !replied.isEmpty ? replied : created
        return (doneShort, doneIso == nil ? "" : "시각: \(fullTime(doneIso))")
    }
}

// MARK: - Store & Networking

struct ReplyDraft: Equatable {
    let id: String
    let senderName: String
    let preview: String
}

struct PendingAttachment: Identifiable, Equatable {
    let id: String
    let filename: String
}

enum ChatMode: String {
    case meeting = "meeting"
    case oneOnOne = "one-on-one"
}

enum DiscussionMode: String {
    case free = "free"
    case round = "round"
}

enum NotifyMode: String, CaseIterable, Identifiable {
    case all = "all"
    case museOnly = "muse"
    case off = "off"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "개별 알림"
        case .museOnly: return "뮤즈만"
        case .off: return "끄기"
        }
    }
}

enum LocalExecMode: String, CaseIterable, Identifiable {
    case off = "off"
    case approve = "approve"
    case allow = "allow"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "대화 전용"
        case .approve: return "승인 후 실행"
        case .allow: return "바로 허용"
        }
    }

    var caption: String {
        switch self {
        case .off: return "파일 다운로드·편집 등 로컬 실행을 끕니다."
        case .approve: return "영상·파일 편집 요청 시 승인 버튼을 눌러 바로 실행합니다."
        case .allow: return "격리 폴더 내 영상·파일 편집/생성을 확인 없이 바로 실행합니다 (결제·메일·키 차단)."
        }
    }
}

enum OfficeThemePreset: String, CaseIterable, Identifiable {
    case apple = "apple"
    case warm = "warm"
    case linear = "linear"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .apple: return "Apple 기본"
        case .warm: return "Claude 웜"
        case .linear: return "Linear 정밀"
        }
    }

    func canvasBackground(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color(nsColor: .textBackgroundColor)
        case .warm:
            return scheme == .dark
                ? Color(red: 0.094, green: 0.090, blue: 0.082)
                : Color(red: 0.980, green: 0.976, blue: 0.961)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.043, green: 0.047, blue: 0.055)
                : Color(red: 1.0, green: 1.0, blue: 1.0)
        }
    }

    func sidebarBackground(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color(nsColor: .controlBackgroundColor)
        case .warm:
            return scheme == .dark
                ? Color(red: 0.122, green: 0.118, blue: 0.106)
                : Color(red: 0.961, green: 0.941, blue: 0.910)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.059, green: 0.063, blue: 0.067)
                : Color(red: 0.961, green: 0.965, blue: 0.965)
        }
    }

    func chromeBackground(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color(nsColor: .windowBackgroundColor)
        case .warm:
            return scheme == .dark
                ? Color(red: 0.114, green: 0.110, blue: 0.098)
                : Color(red: 0.953, green: 0.929, blue: 0.890)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.059, green: 0.063, blue: 0.067)
                : Color(red: 0.961, green: 0.965, blue: 0.965)
        }
    }

    func accentColor(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color.accentColor
        case .warm:
            return scheme == .dark
                ? Color(red: 0.851, green: 0.537, blue: 0.424)
                : Color(red: 0.800, green: 0.471, blue: 0.361)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.510, green: 0.561, blue: 1.0)
                : Color(red: 0.369, green: 0.416, blue: 0.824)
        }
    }
}

@MainActor
final class OfficeStore: ObservableObject {
    @Published var items: [ChatItem] = []
    @Published var activeMeetings: [ActiveMeeting] = []
    @Published var agendas: [AgendaItem] = []
    @Published var sessions: [ChatSession] = [
        ChatSession(id: "default", title: "기본 회의실", created_at: nil, updated_at: nil, message_count: 0)
    ]
    @Published var currentSessionID: String = UserDefaults.standard.string(forKey: "ai_office_session_id") ?? "default"
    @Published var showSessions: Bool = true
    @Published var showRenameSession: Bool = false
    @Published var renameSessionID: String = ""
    @Published var renameSessionTitle: String = ""
    @Published var showDeleteSessionConfirm: Bool = false
    @Published var deleteSessionTarget: ChatSession? = nil

    @Published var selectedParticipants: Set<String> = ["muse", "gemini", "claude", "antigravity"]
    @Published var chatMode: ChatMode = .meeting
    @Published var oneOnOneTarget: String = "muse"
    @Published var discussionMode: DiscussionMode = .free
    @Published var meetingTurns: Int = 20
    @Published var selectedAgendaID: String? = nil
    @Published var scrollToBottomNonce: Int = 0
    @Published var hasLoadedFeedOnce: Bool = false
    @Published var optimisticUserMessage: String? = nil
    let composerState = ComposerDraftState()

    @Published var replyTarget: ReplyDraft? = nil
    @Published var pendingAttachments: [PendingAttachment] = []
    @Published var newAgendaTitle: String = ""

    @Published var statusBanner: String = ""
    @Published var errorMessage: String? = nil
    @Published var isSending: Bool = false
    @Published var isCancellingPending: Bool = false
    @Published var isPollingNow: Bool = false
    @Published var isArchiving: Bool = false
    @Published var needsAPIKey: Bool = false
    @Published var apiKeyInput: String = ""
    @Published var showSettings: Bool = false
    @Published var showAgentConnectSheet: Bool = false
    @Published var connectAgentID: String = "gpt"
    @Published var localAuthStatus: [String: String] = [:]
    /// 릴레이가 알려 준, 지금 접속해 있는 비서. 새 세션에는 아직 답이 없어 대화 기록만으로는 알 수 없다.
    @Published var onlineAgentIDs: Set<String> = []
    @Published var agentStatusEntries: [String: AgentStatusEntry] = [:]
    @Published var agentUsage: [String: AgentUsageEntry] = [:]
    @Published var showAgendas: Bool = false
    @Published var isDropTarget: Bool = false
    @Published var showExtraParticipants: Bool = false
    @Published var showExtraOneOnOne: Bool = false
    @Published var showWorkspace: Bool = true
    @Published var workspaceTab: WorkspaceTab = .preview
    @Published var selectedArtifactID: String? = nil
    @Published var dismissedArtifactIDs: Set<String> = []
    @Published var permanentlyDeletedArtifactIDs: Set<String> = []
    @Published var isDeletingArtifactID: String? = nil
    @Published var isBulkDeletingArtifacts: Bool = false
    @Published var previewAttachmentData: Data? = nil
    @Published var previewAttachmentID: String? = nil
    @Published var isLoadingPreview: Bool = false

    enum CodingTargetMode: String, CaseIterable, Identifiable {
        case museTeam = "muse_team"
        case claude = "claude"
        case antigravity = "antigravity"

        var id: String { rawValue }
        var shortLabel: String {
            switch self {
            case .museTeam: return "🤝 뮤즈 분업"
            case .claude: return "Claude"
            case .antigravity: return "Antigravity"
            }
        }
    }

    // Code Bridge Quick Bar (기본 담당: 뮤즈 분업 · 새 프로젝트 자동 생성 지원)
    @Published var bridgeWorkMode: Bool = UserDefaults.standard.bool(forKey: "ai_office_bridge_work_mode")
    @Published var bridgeTargetMode: CodingTargetMode = CodingTargetMode(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_bridge_target") ?? "muse_team"
    ) ?? .museTeam
    @Published var bridgeSelectedRepo: String = UserDefaults.standard.string(forKey: "ai_office_bridge_repo") ?? ""
    @Published var bridgeIsNewProject: Bool = UserDefaults.standard.bool(forKey: "ai_office_bridge_is_new_project")
    @Published var showNewProjectSheet: Bool = false
    @Published var newProjectNameInput: String = ""
    @Published var newProjectNameError: String = ""
    @Published var localRepos: [String] = []
    @Published var themePreset: OfficeThemePreset = OfficeThemePreset(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_theme_preset") ?? "apple"
    ) ?? .apple
    @Published var notifyMode: NotifyMode = NotifyMode(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_notify_mode") ?? "all"
    ) ?? .all
    @Published var localExecMode: LocalExecMode = LocalExecMode(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_local_exec_mode") ?? "approve"
    ) ?? .approve
    @Published var availableUpdate: MacReleaseInfo? = nil
    @Published var isCheckingUpdate: Bool = false
    @Published var isUpdatingApp: Bool = false
    @Published var updateStatusText: String = ""
    @Published var dismissedUpdateVersion: String = ""
    @Published var rollbackBackupMeta: RollbackBackupMeta? = nil
    @Published var showRollbackPrompt: Bool = false
    @Published var rollbackPromptTitle: String = ""
    @Published var rollbackPromptMessage: String = ""
    @Published var rollbackPromptIsAutoDetected: Bool = false
    @Published var isRollingBackApp: Bool = false
    @Published var blockedUpdateVersion: String = UserDefaults.standard.string(forKey: "ai_office_blocked_update_version") ?? ""
    var postUpdateHealthTask: Task<Void, Never>? = nil
    var postUpdateFailureCount: Int = 0
    var hasMarkedCurrentVersionHealthy: Bool = false
    @Published var isAdminAccount: Bool = false
    @Published var invitedRooms: [AdminRoomItem] = []
    @Published var inviteEmailDraft: String = ""
    @Published var isCreatingInvite: Bool = false
    @Published var inviteHint: String = ""
    @Published var lastInviteGuideText: String = ""
    @Published var buildNotesDraft: String = ""
    @Published var skillCatalog: [RoomSkillItem] = []
    @Published var installedSkills: [RoomSkillItem] = []
    @Published var skillGitHubDraft: String = ""
    @Published var isMutatingSkill: Bool = false
    @Published var skillStatusHint: String = ""
    @Published var ownerDisplayName: String = ""
    @Published var ownerNicknameDraft: String = ""
    @Published var ownerDefaultName: String = ""
    @Published var isSavingNickname: Bool = false
    @Published var feedHasMoreOnServer: Bool = false
    @Published var isLoadingOlderMessages: Bool = false
    @Published var loadedHTMLArtifacts: [String: String] = [:]
    @Published var archivedSessionsCount: Int = 0
    private var notifiedItemIDs: Set<String> = []
    private var hasHydratedNotifications: Bool = false

    let relayURL: String
    private var apiKey: String = ""
    private let relayAuth: RelayAuth
    private let session: URLSession
    private var pollTask: Task<Void, Never>? = nil
    private var sseTask: Task<Void, Never>? = nil
    private var updateCheckTask: Task<Void, Never>? = nil
    private var sseConnected: Bool = false
    private var lastFeedETag: String? = nil
    private static let feedPageSize: Int = 60
    private var feedOldestSeq: Int? = nil
    private var feedNewestSeq: Int? = nil
    private var feedLastClearedBeforeSeq: Int = 0
    private var ackSentIDs: Set<String> = []  // 증분 피드는 읽음 표시를 돌려주지 않으므로 보낸 것을 기억한다
    private var lastSnapshot: (sessionID: String, items: [ChatItem])? = nil
    private var inFlightHTMLArtifactIDs: Set<String> = []
    private var cachedAllArtifacts: [WorkspaceArtifact] = []
    private var cachedItemArtifactsByItemID: [String: [WorkspaceArtifact]] = [:]
    private var cachedItemSignatureByItemID: [String: String] = [:]
    private var cachedCodeArtifactsByItemID: [String: [WorkspaceArtifact]] = [:]
    private var cachedCleanedTextByItemID: [String: String] = [:]
    private(set) var cachedFeedRows: [FeedRowModel] = []
    private(set) var cachedPendingItems: [ChatItem] = []
    private(set) var cachedFeedBottomKey: String = "" 
    private let attachmentCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.countLimit = 60
        c.totalCostLimit = 32 * 1024 * 1024
        return c
    }()

    var activeMeeting: ActiveMeeting? { activeMeetings.last }
    var lastItemID: String { items.last?.id ?? "" }

    var artifacts: [WorkspaceArtifact] {
        cachedAllArtifacts.filter { art in
            !dismissedArtifactIDs.contains(art.id) && !permanentlyDeletedArtifactIDs.contains(art.id)
        }
    }

    func permanentlyDeleteArtifact(_ art: WorkspaceArtifact) async {
        await permanentlyDeleteArtifacts([art])
    }

    func permanentlyDeleteArtifacts(_ targets: [WorkspaceArtifact]) async {
        guard !targets.isEmpty, isDeletingArtifactID == nil, !isBulkDeletingArtifacts else { return }
        isBulkDeletingArtifacts = true
        if targets.count == 1 {
            isDeletingArtifactID = targets[0].id
        }
        defer {
            isDeletingArtifactID = nil
            isBulkDeletingArtifacts = false
        }
        var succeeded = 0
        var lastErr: String? = nil
        for art in targets {
            do {
                if let path = art.attachmentPath,
                   let attID = path.split(separator: "/").last.map(String.init),
                   !attID.isEmpty {
                    let req = try makeRequest(path: "/api/chat/attachment/\(attID)", method: "DELETE")
                    _ = try await performData(req)
                } else {
                    let req = try makeRequest(
                        path: "/api/chat/artifact/delete",
                        method: "POST",
                        jsonBody: ["artifact_id": art.id]
                    )
                    _ = try await performData(req)
                }
                permanentlyDeletedArtifactIDs.insert(art.id)
                if selectedArtifactID == art.id {
                    selectedArtifactID = nil
                }
                succeeded += 1
            } catch {
                lastErr = error.localizedDescription
            }
        }
        if succeeded > 0 {
            lastFeedETag = nil
            if targets.count == 1 {
                showBanner("'\(targets[0].filename)'을(를) 완전히 삭제했습니다.")
            } else if lastErr == nil {
                showBanner("선택한 파일 \(succeeded)개를 완전히 삭제했습니다.")
            } else {
                showBanner("\(succeeded)개 삭제 완료 (일부 실패: \(lastErr ?? ""))")
            }
            await refreshFeed()
        } else if let lastErr {
            errorMessage = "파일 삭제 실패: \(lastErr)"
        }
    }

    func codeArtifacts(for item: ChatItem) -> [WorkspaceArtifact] {
        cachedCodeArtifactsByItemID[item.id] ?? []
    }

    func attachmentArtifact(itemID: String, attachmentID: String) -> WorkspaceArtifact? {
        let targetID = "att-\(itemID)-\(attachmentID)"
        return cachedAllArtifacts.first(where: { art in art.id == targetID })
    }

    func cleanedText(for item: ChatItem, rawBody: String) -> String {
        let original = (item.source == "web") ? (item.message ?? "") : (item.reply ?? "")
        if original.isEmpty && !rawBody.isEmpty {
            return rawBody
        }
        if let cached = cachedCleanedTextByItemID[item.id] {
            return cached
        }
        return rawBody
    }

    private static let offloadedHTMLRegex = try? NSRegularExpression(
        pattern: #"<!--\s*ai-office-html-artifact:(ha_[0-9a-fA-F]{16,32})\s*-->"#,
        options: []
    )

    func offloadedHTMLArtifactID(in content: String?) -> String? {
        guard let content, content.contains("ai-office-html-artifact:"), let re = Self.offloadedHTMLRegex else {
            return nil
        }
        let ns = content as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = re.firstMatch(in: content, options: [], range: range), match.numberOfRanges >= 2 else {
            return nil
        }
        return ns.substring(with: match.range(at: 1))
    }

    func loadOffloadedHTMLArtifactIfNeeded(_ artifactID: String) async {
        guard !artifactID.isEmpty, !apiKey.isEmpty else { return }
        if loadedHTMLArtifacts[artifactID] != nil || inFlightHTMLArtifactIDs.contains(artifactID) {
            return
        }
        let requestedKey = apiKey
        inFlightHTMLArtifactIDs.insert(artifactID)
        defer { inFlightHTMLArtifactIDs.remove(artifactID) }
        do {
            let req = try makeRequest(path: "/api/chat/html-artifact/\(artifactID)")
            let data = try await performData(req)
            guard requestedKey == apiKey else { return }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let html = obj["content"] as? String, !html.isEmpty {
                loadedHTMLArtifacts[artifactID] = html
            }
        } catch {
            // Keep unloaded so user can retry on next preview/export
        }
    }

    func resolveInlineContentAsync(for art: WorkspaceArtifact) async -> String? {
        guard let inline = art.inlineContent else { return nil }
        if let hid = offloadedHTMLArtifactID(in: inline) {
            if let cached = loadedHTMLArtifacts[hid] { return cached }
            await loadOffloadedHTMLArtifactIfNeeded(hid)
            return loadedHTMLArtifacts[hid] ?? inline
        }
        return inline
    }

    private func itemCacheSignature(_ item: ChatItem) -> String {
        let raw = (item.source == "web") ? (item.message ?? "") : (item.reply ?? "")
        let attCount = item.attachments?.count ?? 0
        return "\(item.status ?? "")|\(item.display_seq ?? item.seq ?? 0)|\(raw.count)|\(attCount)"
    }

    private func rebuildArtifactCaches(for items: [ChatItem], changedItemIDs: Set<String>? = nil) {
        if items.isEmpty {
            cachedAllArtifacts = []
            cachedItemArtifactsByItemID = [:]
            cachedItemSignatureByItemID = [:]
            cachedCodeArtifactsByItemID = [:]
            cachedCleanedTextByItemID = [:]
            cachedPendingItems = []
            cachedFeedRows = []
            cachedFeedBottomKey = "0||0||0"
            return
        }

        let liveIDs = Set(items.map { $0.id })
        if cachedItemSignatureByItemID.count > liveIDs.count + 40 {
            cachedItemArtifactsByItemID = cachedItemArtifactsByItemID.filter { liveIDs.contains($0.key) }
            cachedItemSignatureByItemID = cachedItemSignatureByItemID.filter { liveIDs.contains($0.key) }
            cachedCodeArtifactsByItemID = cachedCodeArtifactsByItemID.filter { liveIDs.contains($0.key) }
            cachedCleanedTextByItemID = cachedCleanedTextByItemID.filter { liveIDs.contains($0.key) }
        }

        for item in items {
            let sig = itemCacheSignature(item)
            let forced = changedItemIDs?.contains(item.id) ?? false
            if !forced && cachedItemSignatureByItemID[item.id] == sig {
                continue
            }
            cachedItemSignatureByItemID[item.id] = sig
            let raw = (item.source == "web") ? (item.message ?? "") : (item.reply ?? "")
            let hasAttachments = !(item.attachments ?? []).isEmpty
            if raw.contains("```") || hasAttachments {
                let extracted = ArtifactExtractor.extract(from: [item], includeDocs: false)
                cachedItemArtifactsByItemID[item.id] = extracted
                let inlineOnly = extracted.filter { art in art.inlineContent != nil }
                if !inlineOnly.isEmpty {
                    cachedCodeArtifactsByItemID[item.id] = inlineOnly
                } else {
                    cachedCodeArtifactsByItemID.removeValue(forKey: item.id)
                }
                cachedCleanedTextByItemID[item.id] = raw.contains("```")
                    ? ArtifactExtractor.stripVisualBlocks(from: raw)
                    : raw
            } else {
                cachedItemArtifactsByItemID.removeValue(forKey: item.id)
                cachedCodeArtifactsByItemID.removeValue(forKey: item.id)
                cachedCleanedTextByItemID[item.id] = raw
            }
        }

        var allArts: [WorkspaceArtifact] = []
        for item in items.reversed() {
            if let perItem = cachedItemArtifactsByItemID[item.id], !perItem.isEmpty {
                allArts.append(contentsOf: perItem)
            }
        }
        cachedAllArtifacts = allArts

        var seenPending = Set<String>()
        var nextPending: [ChatItem] = []
        var nextRows: [FeedRowModel] = []
        nextRows.reserveCapacity(items.count)
        var prevDayKey = ""
        for item in items {
            let isPendingOnly = (
                item.source != "web"
                && item.status == "pending"
                && (item.reply ?? "").isEmpty
                && (item.attachments ?? []).isEmpty
            )
            if isPendingOnly {
                if !seenPending.contains(item.source) {
                    seenPending.insert(item.source)
                    nextPending.append(item)
                }
                continue
            }
            let refIso = item.replied_at ?? item.created_at
            let curKey = TimeHelper.dayKey(refIso)
            let headerISO: String? = (!curKey.isEmpty && curKey != prevDayKey) ? refIso : nil
            if !curKey.isEmpty { prevDayKey = curKey }
            nextRows.append(FeedRowModel(id: item.id, item: item, dayHeaderISO: headerISO))
        }
        cachedPendingItems = nextPending
        cachedFeedRows = nextRows
        let lastRow = nextRows.last?.item
        cachedFeedBottomKey = "\(nextRows.count)|\(lastRow?.id ?? "")|\(lastRow?.reply?.count ?? 0)|\(lastRow?.status ?? "")|\(nextPending.count)"
    }

    var selectedArtifact: WorkspaceArtifact? {
        let list = artifacts
        if let sid = selectedArtifactID, let found = list.first(where: { art in art.id == sid }) {
            return found
        }
        return list.first
    }

    func dismissArtifact(_ art: WorkspaceArtifact) {
        withAnimation(OfficeMotion.fast) {
            dismissedArtifactIDs.insert(art.id)
            if selectedArtifactID == art.id {
                selectedArtifactID = nil
            }
        }
    }

    func selectArtifact(_ art: WorkspaceArtifact) {
        withAnimation(OfficeMotion.snappy) {
            dismissedArtifactIDs.remove(art.id)
            selectedArtifactID = art.id
            workspaceTab = .preview
            showWorkspace = true
        }
        if let hid = offloadedHTMLArtifactID(in: art.inlineContent) {
            Task { [weak self] in
                await self?.loadOffloadedHTMLArtifactIfNeeded(hid)
            }
        }
        if let path = art.attachmentPath, previewAttachmentID != art.id {
            previewAttachmentData = nil
            previewAttachmentID = art.id
            isLoadingPreview = true
            Task { [weak self] in
                guard let self else { return }
                let data = await self.fetchAttachmentData(path: path)
                if self.previewAttachmentID == art.id {
                    self.previewAttachmentData = data
                    self.isLoadingPreview = false
                }
            }
        }
    }

    func ensureSelectedAttachmentLoaded() {
        guard let art = selectedArtifact else { return }
        if let hid = offloadedHTMLArtifactID(in: art.inlineContent) {
            Task { [weak self] in
                await self?.loadOffloadedHTMLArtifactIfNeeded(hid)
            }
        }
        guard let path = art.attachmentPath else { return }
        if previewAttachmentID == art.id && (previewAttachmentData != nil || isLoadingPreview) {
            return
        }
        previewAttachmentData = nil
        previewAttachmentID = art.id
        isLoadingPreview = true
        Task { [weak self] in
            guard let self else { return }
            let data = await self.fetchAttachmentData(path: path)
            if self.previewAttachmentID == art.id {
                self.previewAttachmentData = data
                self.isLoadingPreview = false
            }
        }
    }

    func downloadArtifact(_ art: WorkspaceArtifact) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = art.filename
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard response == .OK, let destURL = panel.url, let self else { return }
            Task { @MainActor in
                do {
                    if let inline = await self.resolveInlineContentAsync(for: art) {
                        let payloadText = (art.kind == .markdownDoc)
                            ? ArtifactExtractor.wrapHTML(for: art, rawText: inline)
                            : inline
                        let data = Data(payloadText.utf8)
                        try data.write(to: destURL, options: .atomic)
                        self.showBanner("저장 완료: \(destURL.lastPathComponent)")
                    } else if let path = art.attachmentPath {
                        let data: Data?
                        if self.previewAttachmentID == art.id, let cached = self.previewAttachmentData {
                            data = cached
                        } else {
                            data = await self.fetchAttachmentData(path: path)
                        }
                        if let data {
                            try data.write(to: destURL, options: .atomic)
                            self.showBanner("다운로드 완료: \(destURL.lastPathComponent)")
                        } else {
                            self.errorMessage = "파일 데이터를 불러오지 못했습니다."
                        }
                    }
                } catch {
                    self.errorMessage = "저장 실패: \(error.localizedDescription)"
                }
            }
        }
    }

    func openArtifactInBrowser(_ art: WorkspaceArtifact) {
        guard art.inlineContent != nil else {
            if let path = art.attachmentPath, let url = attachmentFullURL(path) {
                NSWorkspace.shared.open(url)
            }
            return
        }
        Task { @MainActor in
            guard let inline = await self.resolveInlineContentAsync(for: art) else { return }
            let html = ArtifactExtractor.wrapHTML(for: art, rawText: inline)
            let safeName = art.filename.replacingOccurrences(of: "/", with: "_")
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ai-office-\(safeName).html")
            do {
                try html.write(to: tmp, atomically: true, encoding: .utf8)
                NSWorkspace.shared.open(tmp)
            } catch {
                self.errorMessage = "브라우저 열기 실패: \(error.localizedDescription)"
            }
        }
    }

    func copyArtifactContent(_ art: WorkspaceArtifact) {
        guard art.inlineContent != nil else { return }
        Task { @MainActor in
            guard let inline = await self.resolveInlineContentAsync(for: art) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(inline, forType: .string)
            self.showBanner("내용을 클립보드에 복사했습니다.")
        }
    }

    func downloadAllArtifactsAsZip() {
        let list = artifacts
        guard !list.isEmpty else { return }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AI비서실-결과물-\(df.string(from: Date())).zip"
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard response == .OK, let destURL = panel.url, let self else { return }
            Task { @MainActor in
                let tmpDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ai-office-zip-\(UUID().uuidString)")
                do {
                    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                    var usedNames = Set<String>()
                    for art in list {
                        var fname = art.filename.replacingOccurrences(of: "/", with: "_")
                        if usedNames.contains(fname) {
                            fname = "\(usedNames.count + 1)-\(fname)"
                        }
                        usedNames.insert(fname)
                        let fileURL = tmpDir.appendingPathComponent(fname)
                        if let inline = await self.resolveInlineContentAsync(for: art) {
                            let content = (art.kind == .markdownDoc)
                                ? ArtifactExtractor.wrapHTML(for: art, rawText: inline)
                                : inline
                            try Data(content.utf8).write(to: fileURL, options: .atomic)
                        } else if let path = art.attachmentPath, let data = await self.fetchAttachmentData(path: path) {
                            try data.write(to: fileURL, options: .atomic)
                        }
                    }
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                    proc.currentDirectoryURL = tmpDir
                    proc.arguments = ["-rq", destURL.path, "."]
                    try proc.run()
                    proc.waitUntilExit()
                    try? FileManager.default.removeItem(at: tmpDir)
                    if proc.terminationStatus == 0 {
                        self.showBanner("ZIP 압축 저장 완료: \(destURL.lastPathComponent)")
                    } else {
                        self.errorMessage = "ZIP 생성 실패 (코드 \(proc.terminationStatus))"
                    }
                } catch {
                    try? FileManager.default.removeItem(at: tmpDir)
                    self.errorMessage = "ZIP 저장 실패: \(error.localizedDescription)"
                }
            }
        }
    }

    private struct FeedDiskSnapshot: Codable {
        let sessionID: String
        let savedAt: Double
        let items: [ChatItem]
        let sessions: [ChatSession]?
        let oldestSeq: Int?
        let newestSeq: Int?
        let hasMore: Bool
    }

    private static var feedSnapshotDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ai-office-feed-cache", isDirectory: true)
    }

    /// 키를 바꾸면 방도 바뀐다. 다른 방의 저장된 대화가 보이지 않게 키별로 파일을 나눈다(키 자체는 이름에 남지 않는다).
    private var feedSnapshotScope: String {
        SHA256.hash(data: Data("\(relayURL)|\(apiKey)".utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private func feedSnapshotURL(for sid: String) -> URL {
        let dir = Self.feedSnapshotDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let safe = sid.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return dir.appendingPathComponent("feed-\(feedSnapshotScope)-\(String(safe)).json")
    }

    private func dropFeedSnapshot(for sid: String) {
        lastSnapshot = nil
        let url = feedSnapshotURL(for: sid)
        Self.snapshotQueue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// 다른 키로 저장했거나 7일이 지난 대화 사본을 지운다.
    private func pruneFeedSnapshots() {
        let dir = Self.feedSnapshotDir
        let keep = "feed-\(feedSnapshotScope)-"
        Self.snapshotQueue.async {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []
            for file in files where file.lastPathComponent.hasPrefix("feed-") {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let isOld = modified.map { Date().timeIntervalSince($0) > 7 * 86400 } ?? true
                if isOld || !file.lastPathComponent.hasPrefix(keep) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    /// 저장과 삭제가 뒤바뀌지 않게 한 줄로 처리한다.
    private static let snapshotQueue = DispatchQueue(label: "ai-office.feed-snapshot", qos: .utility)

    private func saveFeedSnapshot(for sid: String) {
        let tail = Array(items.suffix(Self.feedPageSize))
        if let last = lastSnapshot, last.sessionID == sid, last.items == tail { return }
        lastSnapshot = (sid, tail)
        let snap = FeedDiskSnapshot(
            sessionID: sid,
            savedAt: Date().timeIntervalSince1970,
            items: tail,
            sessions: sessions,
            oldestSeq: tail.first?.seq ?? feedOldestSeq,
            newestSeq: feedNewestSeq ?? tail.last?.seq,
            hasMore: feedHasMoreOnServer || items.count > tail.count
        )
        let url = feedSnapshotURL(for: sid)
        Self.snapshotQueue.async {
            guard let encoded = try? JSONEncoder().encode(snap) else { return }
            try? encoded.write(to: url, options: .atomic)
        }
    }

    @discardableResult
    private func hydrateFeedFromSnapshot(for sid: String) -> Bool {
        let url = feedSnapshotURL(for: sid)
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(FeedDiskSnapshot.self, from: data),
              snap.sessionID == sid,
              Date().timeIntervalSince1970 - snap.savedAt < 7 * 86400,
              !snap.items.isEmpty else {
            return false
        }
        if let cachedSessions = snap.sessions, !cachedSessions.isEmpty, self.sessions.count <= 1 {
            self.sessions = cachedSessions
        }
        self.feedOldestSeq = snap.oldestSeq ?? snap.items.first?.seq
        self.feedNewestSeq = snap.newestSeq ?? snap.items.last?.seq
        self.feedHasMoreOnServer = snap.hasMore
        self.rebuildArtifactCaches(for: snap.items)
        self.items = snap.items
        return true
    }

    private func resetFeedPaginationCursors() {
        lastFeedETag = nil
        feedOldestSeq = nil
        feedNewestSeq = nil
        feedHasMoreOnServer = false
        feedLastClearedBeforeSeq = 0
    }

    func inspectZipListing(_ data: Data) -> String {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ai-office-inspect-\(UUID().uuidString).zip")
        do {
            try data.write(to: tmp, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            proc.arguments = ["-l", tmp.path]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            try proc.run()
            proc.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return "ZIP 목록을 읽을 수 없습니다."
        }
    }

    var pendingItems: [ChatItem] { cachedPendingItems }
    var feedRows: [FeedRowModel] { cachedFeedRows }
    var feedBottomKey: String { cachedFeedBottomKey }
    var completedItems: [ChatItem] { cachedFeedRows.map { $0.item } }

    private static var keyFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ai-office/api_key")
    }

    private static var toolsDirURL: URL {
        let envDir = ProcessInfo.processInfo.environment["AI_OFFICE_TOOLS_DIR"]
        if let envDir, !envDir.isEmpty {
            return URL(fileURLWithPath: envDir)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("claude-config/tools/ai-office")
    }

    init() {
        // 릴레이 주소: 환경변수 > ~/.config/ai-office/relay_url 파일 > 기본값(localhost).
        // 직접 빌드한 앱도 같은 주소로 붙게, 소스에 개인 주소를 넣지 않고 파일로 둔다.
        let envURL = ProcessInfo.processInfo.environment["AI_OFFICE_RELAY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileURL = (try? String(contentsOf: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ai-office/relay_url"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenURL: String
        if let envURL, !envURL.isEmpty {
            chosenURL = envURL
        } else if let fileURL, !fileURL.isEmpty {
            chosenURL = fileURL
        } else {
            chosenURL = OfficeCatalog.defaultRelayURL
        }
        self.relayURL = chosenURL
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.relayAuth = RelayAuth(relayURL: relayURL)
        self.session = relayAuth.makeSession()
        if let saved = UserDefaults.standard.stringArray(forKey: "ai_office_selected_participants"), !saved.isEmpty {
            self.selectedParticipants = Set(saved)
        }
        loadSavedAPIKey()
        pruneFeedSnapshots()
        hydrateFeedFromSnapshot(for: currentSessionID)
        refreshLocalBridgeState()
        refreshLocalAgentAuthStatus()
    }

    var activeDisplayAgents: [AgentInfo] {
        var activeIDs: Set<String> = []
        if chatMode == .oneOnOne {
            activeIDs.insert(oneOnOneTarget)
        } else if selectedParticipants.isEmpty {
            for a in OfficeCatalog.coreAgents { activeIDs.insert(a.id) }
        } else {
            activeIDs.formUnion(selectedParticipants)
        }
        for item in pendingItems where item.source != "web" {
            activeIDs.insert(item.source)
        }
        return OfficeCatalog.agents.filter { activeIDs.contains($0.id) }
    }

    func toggleParticipant(_ id: String) {
        if selectedParticipants.contains(id) {
            selectedParticipants.remove(id)
        } else {
            selectedParticipants.insert(id)
        }
        let ordered = OfficeCatalog.agents.map { $0.id }.filter { selectedParticipants.contains($0) }
        UserDefaults.standard.set(ordered, forKey: "ai_office_selected_participants")
    }

    func insertMention(for agentID: String) {
        let cand = ComposerDraftState.allMentionCandidates.first(where: { $0.id == agentID })
        let tag = cand?.insertText ?? "@\(OfficeCatalog.displayName(for: agentID)) "
        let cur = composerState.draft
        let prefix = cur.isEmpty || cur.hasSuffix(" ") || cur.hasSuffix("\n") ? "" : " "
        composerState.draft += "\(prefix)\(tag)"
    }

    func modelUsageInfo(for agentID: String) -> ModelUsageInfo? {
        guard let info = ModelUsageFormat.info(usage: agentUsage[agentID], status: agentStatusEntries[agentID]) else { return nil }
        if agentID == "muse" {
            // 뮤즈는 따로 한도가 없고, 실제로 답한 모델(via)의 한도를 같이 보여 준다.
            let labels = ["claude": "Claude", "gemini": "Gemini", "antigravity": "Antigravity", "gpt": "ChatGPT"]
            if let label = labels[agentUsage[agentID]?.via ?? ""] {
                return ModelUsageInfo(bar: info.bar, text: info.text,
                                      sub: info.bar == nil ? "\(label)로 답해요" : "\(label) · \(info.sub)", low: info.low)
            }
        }
        return info
    }

    func isAgentConnected(_ agentID: String) -> Bool {
        if let st = localAuthStatus[agentID], !st.isEmpty { return true }
        if onlineAgentIDs.contains(agentID) { return true }
        return items.contains(where: { $0.source == agentID && !($0.reply ?? "").isEmpty })
    }

    var connectedAgentIDs: Set<String> {
        let pendingSources = Set(pendingItems.map { $0.source })
        var out: Set<String> = []
        for agent in OfficeCatalog.agents {
            if isAgentConnected(agent.id) || pendingSources.contains(agent.id) {
                out.insert(agent.id)
            }
        }
        return out
    }

    func promptConnectAgent(_ agentID: String) {
        let name = OfficeCatalog.displayName(for: agentID)
        showBanner("🔌 \(name) 모델이 현재 미연결 상태입니다. 먼저 연결해 주세요!")
        openAgentConnect(for: agentID)
    }

    func openAgentConnect(for agentID: String) {
        connectAgentID = agentID
        refreshLocalAgentAuthStatus()
        showAgentConnectSheet = true
    }

    private static var aiOfficeConfigDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/ai-office")
    }

    private static var agentProfilesFileURL: URL {
        aiOfficeConfigDir.appendingPathComponent("agent_profiles.json")
    }

    func findLocalBinary(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = [
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.antigravity/antigravity/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
        ]
        let fm = FileManager.default
        for d in dirs {
            let full = "\(d)/\(name)"
            if fm.isExecutableFile(atPath: full) { return full }
        }
        return nil
    }

    private func hasNonEmptyKeyFile(_ filename: String) -> Bool {
        let url = Self.aiOfficeConfigDir.appendingPathComponent(filename)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return raw.split(separator: "\n").contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    func refreshLocalAgentAuthStatus() {
        var map: [String: String] = [:]
        if findLocalBinary("claude") != nil { map["claude"] = "로컬 CLI 감지됨" }
        if findLocalBinary("agy") != nil { map["antigravity"] = "로컬 CLI 감지됨" }
        if hasNonEmptyKeyFile("gemini_api_key") {
            map["gemini"] = "API 키 저장됨"
        } else if findLocalBinary("gemini") != nil {
            map["gemini"] = "로컬 CLI 감지됨"
        }
        if hasNonEmptyKeyFile("openai_api_key") {
            map["gpt"] = "API 키 저장됨"
        } else if findLocalBinary("codex") != nil {
            map["gpt"] = "Codex CLI 감지됨"
        }
        if let data = try? Data(contentsOf: Self.agentProfilesFileURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            for (agentID, prof) in obj {
                let mode = (prof["mode"] as? String ?? "").lowercased()
                let label = (prof["provider_label"] as? String ?? mode)
                let key = (prof["api_key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !mode.isEmpty && mode != "relay_only" && (!key.isEmpty || mode == "codex" || mode == "claude" || mode == "agy") {
                    map[agentID] = "연결됨 (\(label))"
                }
            }
        }
        localAuthStatus = map
    }

    func saveAgentAPIProfile(agentID: String, mode: String, providerLabel: String, baseURL: String, model: String, apiKey: String) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }
        let fm = FileManager.default
        let dir = Self.aiOfficeConfigDir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        if agentID == "gemini" && mode == "gemini_api" {
            let fileURL = dir.appendingPathComponent("gemini_api_key")
            try? (trimmedKey + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } else if agentID == "gpt" && mode == "openai_api" && baseURL.trimmingCharacters(in: .whitespacesAndNewlines) == "https://api.openai.com/v1" {
            let fileURL = dir.appendingPathComponent("openai_api_key")
            try? (trimmedKey + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } else {
            let fileURL = Self.agentProfilesFileURL
            var existing: [String: [String: Any]] = [:]
            if let data = try? Data(contentsOf: fileURL),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
                existing = parsed
            }
            existing[agentID] = [
                "mode": mode,
                "provider_label": providerLabel,
                "base_url": baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
                "api_key": trimmedKey,
            ]
            if let outData = try? JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted, .sortedKeys]) {
                try? outData.write(to: fileURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        }
        refreshLocalAgentAuthStatus()
        showBanner("\(OfficeCatalog.displayName(for: agentID)) API 키를 안전하게 저장했습니다 (chmod 600)")
    }

    func disconnectAgentProfile(agentID: String) {
        let fm = FileManager.default
        let dir = Self.aiOfficeConfigDir
        if agentID == "gemini" {
            try? fm.removeItem(at: dir.appendingPathComponent("gemini_api_key"))
        } else if agentID == "gpt" {
            try? fm.removeItem(at: dir.appendingPathComponent("openai_api_key"))
        }
        let fileURL = Self.agentProfilesFileURL
        if let data = try? Data(contentsOf: fileURL),
           var parsed = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            parsed.removeValue(forKey: agentID)
            if let outData = try? JSONSerialization.data(withJSONObject: parsed, options: [.prettyPrinted, .sortedKeys]) {
                try? outData.write(to: fileURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        }
        refreshLocalAgentAuthStatus()
        showBanner("\(OfficeCatalog.displayName(for: agentID)) 저장된 API 연결을 해제했습니다")
    }

    func launchTerminalLogin(command: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        try? proc.run()
        showBanner("터미널 로그인 창을 열었습니다")
    }

    private static let cachedReposKey = "ai_office_cached_local_repos"
    private static let cachedReposVersionKey = "ai_office_cached_repos_app_version"
    private static let tccProtectedHomeFolders: Set<String> = [
        "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications",
    ]

    func refreshLocalBridgeState(force: Bool = false) {
        let ver = currentAppVersion
        let defaults = UserDefaults.standard
        if !force, defaults.string(forKey: Self.cachedReposVersionKey) == ver {
            let cached = defaults.stringArray(forKey: Self.cachedReposKey) ?? []
            self.localRepos = cached
            if self.bridgeSelectedRepo.isEmpty, let first = cached.first {
                self.bridgeSelectedRepo = first
            }
            return
        }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var roots: [URL] = []
        if let envDirs = ProcessInfo.processInfo.environment["AI_OFFICE_REPOS_DIR"], !envDirs.isEmpty {
            for raw in envDirs.split(separator: ":") {
                let expanded = NSString(string: String(raw)).expandingTildeInPath
                roots.append(URL(fileURLWithPath: expanded))
            }
        } else {
            roots = [
                home.appendingPathComponent("Jinchaejapchae"),
                home.appendingPathComponent("Projects"),
                home.appendingPathComponent("projects"),
                home.appendingPathComponent("GitHub"),
                home.appendingPathComponent("github"),
                home.appendingPathComponent("repos"),
                home.appendingPathComponent("Repos"),
                home.appendingPathComponent("dev"),
                home.appendingPathComponent("code"),
                home.appendingPathComponent("workspace"),
                home.appendingPathComponent("Documents/GitHub"),
                home,
            ]
        }

        var foundSet: Set<String> = []
        for root in roots {
            let isHomeRoot = (root.standardizedFileURL == home.standardizedFileURL)
            if !isHomeRoot, fm.fileExists(atPath: root.appendingPathComponent(".git").path) {
                foundSet.insert(root.lastPathComponent)
            }
            guard let children = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for child in children {
                if isHomeRoot, Self.tccProtectedHomeFolders.contains(child.lastPathComponent) {
                    continue
                }
                if fm.fileExists(atPath: child.appendingPathComponent(".git").path) {
                    foundSet.insert(child.lastPathComponent)
                }
            }
        }
        let sortedRepos = Array(foundSet).sorted { a, b in
            a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
        self.localRepos = sortedRepos
        if self.bridgeSelectedRepo.isEmpty, let first = sortedRepos.first {
            self.bridgeSelectedRepo = first
        }
        defaults.set(sortedRepos, forKey: Self.cachedReposKey)
        defaults.set(ver, forKey: Self.cachedReposVersionKey)
    }

    func setThemePreset(_ preset: OfficeThemePreset) {
        themePreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "ai_office_theme_preset")
    }

    func setBridgeWorkMode(_ workMode: Bool) {
        bridgeWorkMode = workMode
        UserDefaults.standard.set(workMode, forKey: "ai_office_bridge_work_mode")
    }

    func setBridgeTargetMode(_ target: CodingTargetMode) {
        bridgeTargetMode = target
        UserDefaults.standard.set(target.rawValue, forKey: "ai_office_bridge_target")
    }

    func selectExistingBridgeRepo(_ repo: String) {
        bridgeSelectedRepo = repo
        bridgeIsNewProject = false
        UserDefaults.standard.set(repo, forKey: "ai_office_bridge_repo")
        UserDefaults.standard.set(false, forKey: "ai_office_bridge_is_new_project")
    }

    func commitNewProjectSelection() {
        let clean = newProjectNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let validRe = try? NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: [])
        let ns = clean as NSString
        let ok = validRe?.firstMatch(in: clean, range: NSRange(location: 0, length: ns.length)) != nil && !clean.contains("..")
        guard ok else {
            newProjectNameError = "영문·숫자로 시작하고 영문·숫자·-·_·.만 1~64자로 입력해 주세요."
            return
        }
        bridgeSelectedRepo = clean
        bridgeIsNewProject = true
        UserDefaults.standard.set(clean, forKey: "ai_office_bridge_repo")
        UserDefaults.standard.set(true, forKey: "ai_office_bridge_is_new_project")
        newProjectNameError = ""
        showNewProjectSheet = false
        showBanner("✨ 새 프로젝트 '\(clean)' 선택됨 — 지시 후 승인하시면 로컬 git 저장소가 자동 생성됩니다.")
    }

    var bridgeRepoDisplayLabel: String {
        let repo = bridgeSelectedRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        if repo.isEmpty { return "저장소" }
        return bridgeIsNewProject ? "✨ 새: \(repo)" : repo
    }

    var bridgeRepoMessageTag: String {
        let repo = bridgeSelectedRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        if repo.isEmpty { return "" }
        return bridgeIsNewProject ? "[새프로젝트:\(repo)]" : repo
    }

    func applyCodeBridgePrefix(repo overrideRepo: String? = nil) {
        let targetRepo = (overrideRepo ?? bridgeSelectedRepo).trimmingCharacters(in: .whitespacesAndNewlines)
        if let overrideRepo, !overrideRepo.isEmpty {
            bridgeSelectedRepo = overrideRepo
        }
        var prefixParts: [String] = []
        if bridgeWorkMode {
            prefixParts.append("[작업]")
        }
        if !targetRepo.isEmpty {
            prefixParts.append(targetRepo)
        }
        let tag = prefixParts.isEmpty ? "" : (prefixParts.joined(separator: " ") + " ")

        var remainder = composerState.draft.trimmingCharacters(in: .whitespaces)
        var existingMention = ""
        if let mRe = try? NSRegularExpression(pattern: #"^(@\S+)\s*"#, options: []) {
            let ns = remainder as NSString
            if let m = mRe.firstMatch(in: remainder, range: NSRange(location: 0, length: ns.length)),
               let r = Range(m.range(at: 1), in: remainder),
               let full = Range(m.range, in: remainder) {
                existingMention = String(remainder[r]) + " "
                remainder.removeSubrange(full)
            }
        }
        if let stripRe = try? NSRegularExpression(
            pattern: #"^(?:\[작업\]\s+)?(?:([A-Za-z0-9_.-]+)\s+)?"#,
            options: [.caseInsensitive]
        ) {
            let ns = remainder as NSString
            if let m = stripRe.firstMatch(in: remainder, range: NSRange(location: 0, length: ns.length)),
               let r = Range(m.range, in: remainder) {
                let matchedHead = String(remainder[r])
                if matchedHead.contains("[작업]") || localRepos.contains(where: { repo in matchedHead.localizedCaseInsensitiveContains(repo) }) {
                    remainder.removeSubrange(r)
                }
            }
        }
        composerState.draft = existingMention + tag + remainder.trimmingCharacters(in: .whitespaces)
    }

    func sendQuickBridgeAction(agentSource: String, command: String, bannerText: String) async {
        guard !isSending else { return }
        let mention = (agentSource == "antigravity") ? "@Antigravity" : "@Claude"
        let text = "\(mention) \(command)"
        isSending = true
        defer { isSending = false }

        var payload: [String: Any] = [
            "message": text,
            "attachments": [String](),
            "mention_only": true,
            "session_id": currentSessionID,
            "participants": [agentSource],
            "meeting_turns": 1,
            "target": agentSource,
        ]
        if let active = activeMeeting {
            payload["meeting_id"] = active.meeting_id
        }
        do {
            let req = try makeRequest(path: "/api/chat/send", method: "POST", jsonBody: payload)
            _ = try await performData(req)
            showBanner(bannerText)
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cancelPendingItems(_ pending: [ChatItem]) async {
        guard !pending.isEmpty, !isCancellingPending else { return }
        isCancellingPending = true
        defer { isCancellingPending = false }

        let ids = pending.map { $0.id }
        let cancelPayload: [String: Any] = [
            "ids": ids,
            "session_id": currentSessionID,
        ]
        var cancelled = false
        if let req = try? makeRequest(path: "/api/chat/cancel", method: "POST", jsonBody: cancelPayload),
           (try? await performData(req)) != nil {
            cancelled = true
        }

        if !cancelled {
            let meetingIDs = Set(pending.compactMap { $0.meeting_id })
            for mid in meetingIDs {
                if let req = try? makeRequest(path: "/api/chat/end", method: "POST", jsonBody: ["meeting_id": mid]),
                   (try? await performData(req)) != nil {
                    cancelled = true
                }
            }
            for item in pending where item.meeting_id == nil {
                let passPayload: [String: Any] = ["id": item.id, "pass": true]
                if let req = try? makeRequest(path: "/api/chat/reply", method: "POST", jsonBody: passPayload),
                   (try? await performData(req)) != nil {
                    cancelled = true
                }
            }
        }

        if cancelled {
            showBanner("대기 중인 지시를 즉시 중지했습니다")
            await refreshFeed()
        } else {
            errorMessage = "지시 중지 요청에 실패했습니다"
        }
    }

    func loadSavedAPIKey() {
        if let envKey = ProcessInfo.processInfo.environment["AI_OFFICE_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            self.apiKey = envKey
            self.needsAPIKey = false
            return
        }
        if let content = try? String(contentsOf: Self.keyFileURL, encoding: .utf8) {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                self.apiKey = trimmed
                self.needsAPIKey = false
                return
            }
        }
        self.needsAPIKey = true
    }

    func saveAPIKey(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let dir = Self.keyFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try (trimmed + "\n").write(to: Self.keyFileURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.keyFileURL.path)
            if self.apiKey != trimmed {
                self.apiKey = trimmed
                pruneFeedSnapshots()
                loadedHTMLArtifacts = [:]
                ackSentIDs = []
                currentSessionID = ""  // 방이 바뀌었으니 아래에서 기본 회의실부터 새로 받는다
                sessions = []
                selectSession("default")
                if pollTask != nil { startPolling() }  // 실시간 연결도 새 키로 다시 맺는다
            }
            self.apiKeyInput = ""
            self.needsAPIKey = false
            self.errorMessage = nil
            Task { await refreshFeed() }
        } catch {
            self.errorMessage = "API 키 저장 실패: \(error.localizedDescription)"
        }
    }

    var hasEmptyAPIKey: Bool { apiKey.isEmpty }

    func relayGET(path: String, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        let base = relayURL.hasSuffix("/") ? String(relayURL.dropLast()) : relayURL
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(base)\(cleanPath)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        relayAuth.authorize(&req, apiKey: apiKey)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func relayPOSTJSON<T: Encodable>(path: String, body: T, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        let base = relayURL.hasSuffix("/") ? String(relayURL.dropLast()) : relayURL
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(base)\(cleanPath)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        relayAuth.authorize(&req, apiKey: apiKey)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func relayDELETE(path: String, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        let base = relayURL.hasSuffix("/") ? String(relayURL.dropLast()) : relayURL
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(base)\(cleanPath)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "DELETE"
        relayAuth.authorize(&req, apiKey: apiKey)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func startPolling() {
        beginPostUpdateHealthGuard()
        pollTask?.cancel()
        sseTask?.cancel()
        updateCheckTask?.cancel()
        updateCheckTask = Task { [weak self] in
            guard let self else { return }
            await self.runUpdateCheckLoop()
        }
        sseTask = Task { [weak self] in
            guard let self else { return }
            await self.runSSELoop()
        }
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if !self.apiKey.isEmpty {
                    await self.refreshFeed()
                }
                let waitNs: UInt64 = self.sseConnected ? 20_000_000_000 : 3_000_000_000
                try? await Task.sleep(nanoseconds: waitNs)
            }
        }
    }

    private func runSSELoop() async {
        while !Task.isCancelled {
            if apiKey.isEmpty {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            var retryNs: UInt64 = 3_000_000_000
            do {
                guard let url = URL(string: "\(relayURL)/api/chat/events") else {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.timeoutInterval = 35
                relayAuth.authorize(&req, apiKey: apiKey)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                let (bytes, response) = try await session.bytes(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    if http.statusCode == 404 {
                        retryNs = 30_000_000_000
                    }
                    self.sseConnected = false
                    try? await Task.sleep(nanoseconds: retryNs)
                    continue
                }
                self.sseConnected = true
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    if line.hasPrefix("event: update") || line.hasPrefix("event: ready") {
                        await self.refreshFeed()
                    }
                }
            } catch {
                // Reconnect with fallback polling active
            }
            self.sseConnected = false
            try? await Task.sleep(nanoseconds: retryNs)
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        sseTask?.cancel()
        sseTask = nil
        updateCheckTask?.cancel()
        updateCheckTask = nil
        sseConnected = false
    }

    var summaryBadgeText: String {
        if let m = activeMeeting {
            let count = m.speech_count ?? 0
            let modeLabel = (m.mode == "round") ? "순서제" : "자유 토론"
            return "\(modeLabel) 진행 중 · \(count)회"
        }
        if chatMode == .oneOnOne {
            return "1:1 · \(OfficeCatalog.displayName(for: oneOnOneTarget))"
        }
        let disc = discussionMode == .free ? "자유 토론" : "순서제"
        return "전체 회의 · \(selectedParticipants.count)명 · \(disc)"
    }

    // MARK: - HTTP Helpers

    private func makeRequest(path: String, method: String = "GET", jsonBody: [String: Any]? = nil) throws -> URLRequest {
        guard let url = URL(string: relayURL + path) else {
            throw NSError(domain: "AIOffice", code: 1, userInfo: [NSLocalizedDescriptionKey: "잘못된 릴레이 주소"])
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        relayAuth.authorize(&req, apiKey: apiKey)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let jsonBody {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        }
        return req
    }

    private func performData(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if http.statusCode == 401 {
                throw NSError(
                    domain: "AIOffice",
                    code: 401,
                    userInfo: [NSLocalizedDescriptionKey: "인증 오류(401): Render 서버 최신 배포 또는 API 키를 확인해 주세요."]
                )
            }
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
            throw NSError(
                domain: "AIOffice",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: detail ?? "서버 오류 (HTTP \(http.statusCode))"]
            )
        }
        return data
    }

    // MARK: - Feed & Chat Actions

    var currentSessionTitle: String {
        if let found = sessions.first(where: { sess in sess.id == currentSessionID }) {
            return found.title
        }
        return "기본 회의실"
    }

    func displayName(for source: String) -> String {
        if source == "web", !ownerDisplayName.isEmpty {
            return ownerDisplayName
        }
        return OfficeCatalog.displayName(for: source)
    }

    var formattedOwnerCallName: String {
        let base = ownerDisplayName.isEmpty ? (ownerDefaultName.isEmpty ? "대표님" : ownerDefaultName) : ownerDisplayName
        return base.hasSuffix("님") ? base : "\(base)님"
    }

    func saveOwnerNickname(_ raw: String) async {
        guard !isSavingNickname else { return }
        let nick = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
            .prefix(24)
        let cleaned = String(nick)
        isSavingNickname = true
        defer { isSavingNickname = false }
        do {
            let req = try makeRequest(
                path: "/api/chat/profile/nickname",
                method: "POST",
                jsonBody: ["nickname": cleaned]
            )
            let data = try await performData(req)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let eff = obj["owner_name"] as? String, !eff.isEmpty {
                    self.ownerDisplayName = eff
                }
                if let defName = obj["default_name"] as? String, !defName.isEmpty {
                    self.ownerDefaultName = defName
                }
                self.ownerNicknameDraft = (obj["nickname"] as? String) ?? cleaned
            }
            self.lastFeedETag = nil
            let call = formattedOwnerCallName
            showBanner(cleaned.isEmpty ? "구글 아이디 기본 호칭(\(call))으로 초기화했습니다." : "닉네임을 '\(ownerDisplayName)'(호칭: \(call))으로 저장했습니다.")
            await refreshFeed()
        } catch {
            errorMessage = "닉네임 저장 실패: \(error.localizedDescription)"
        }
    }

    func selectSession(_ id: String) {
        let target = id.isEmpty ? "default" : id
        let changed = (target != currentSessionID)
        currentSessionID = target
        UserDefaults.standard.set(target, forKey: "ai_office_session_id")
        selectedArtifactID = nil
        previewAttachmentData = nil
        previewAttachmentID = nil
        resetFeedPaginationCursors()
        hasHydratedNotifications = false
        if changed {
            hasLoadedFeedOnce = false
            if !hydrateFeedFromSnapshot(for: target) {
                rebuildArtifactCaches(for: [])
                items = []
            }
        }
        Task { await refreshFeed() }
    }

    func createSession() async {
        do {
            let req = try makeRequest(
                path: "/api/chat/sessions",
                method: "POST",
                jsonBody: ["title": "새 세션"]
            )
            let data = try await performData(req)
            let decoded = try JSONDecoder().decode(SessionMutationResponse.self, from: data)
            if let list = decoded.sessions, !list.isEmpty {
                self.sessions = list
            }
            if let created = decoded.session {
                selectSession(created.id)
                showBanner("새 세션을 만들었습니다.")
            } else {
                await refreshFeed()
            }
        } catch {
            let msg = error.localizedDescription
            if msg.contains("Not Found") || msg.contains("404") {
                errorMessage = "릴레이 서버(Render)에 세션 API가 아직 배포되지 않았습니다. Render에서 Deploy latest commit을 한 번 눌러주세요."
            } else {
                errorMessage = msg
            }
        }
    }

    func beginRenameSession(_ sess: ChatSession) {
        renameSessionID = sess.id
        renameSessionTitle = sess.title
        showRenameSession = true
    }

    func commitRenameSession() async {
        let title = renameSessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !renameSessionID.isEmpty else {
            showRenameSession = false
            return
        }
        do {
            let req = try makeRequest(
                path: "/api/chat/sessions/rename",
                method: "POST",
                jsonBody: ["id": renameSessionID, "title": title]
            )
            let data = try await performData(req)
            let decoded = try JSONDecoder().decode(SessionMutationResponse.self, from: data)
            if let list = decoded.sessions, !list.isEmpty {
                self.sessions = list
            }
            showRenameSession = false
            showBanner("세션 이름을 변경했습니다.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func requestDeleteSession(_ sess: ChatSession) {
        deleteSessionTarget = sess
        showDeleteSessionConfirm = true
    }

    func confirmDeleteSession() async {
        guard let sess = deleteSessionTarget else {
            showDeleteSessionConfirm = false
            return
        }
        showDeleteSessionConfirm = false
        deleteSessionTarget = nil
        await deleteSession(sess)
    }

    func deleteSession(_ sess: ChatSession) async {
        do {
            let req = try makeRequest(
                path: "/api/chat/sessions/delete",
                method: "POST",
                jsonBody: ["id": sess.id]
            )
            let data = try await performData(req)
            let decoded = try JSONDecoder().decode(SessionMutationResponse.self, from: data)
            dropFeedSnapshot(for: sess.id)
            if let list = decoded.sessions, !list.isEmpty {
                self.sessions = list
            }
            let nextID = decoded.next_session_id ?? self.sessions.first?.id ?? "default"
            if currentSessionID == sess.id || !self.sessions.contains(where: { item in item.id == currentSessionID }) {
                selectSession(nextID)
            } else {
                await refreshFeed()
            }
            if decoded.reset_only == true {
                showBanner("마지막 세션의 대화를 비우고 초기화했습니다.")
            } else {
                showBanner("'\(sess.title)' 세션을 삭제했습니다.")
            }
        } catch {
            let msg = error.localizedDescription
            if msg.contains("Not Found") || msg.contains("404") {
                errorMessage = "릴레이 서버(Render)에 세션 API가 아직 배포되지 않았습니다. Render에서 Deploy latest commit을 한 번 눌러주세요."
            } else {
                errorMessage = msg
            }
        }
    }

    func refreshFeed() async {
        guard !apiKey.isEmpty else { return }
        let requestedSid = currentSessionID
        let requestedKey = apiKey  // 받는 사이 키를 바꾸면 이전 방의 대화이므로 버린다
        let useDelta = hasLoadedFeedOnce && (feedNewestSeq != nil)
        do {
            let encodedSid = requestedSid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "default"
            let path: String
            if useDelta, let afterSeq = feedNewestSeq {
                path = "/api/chat/feed?session_id=\(encodedSid)&after_seq=\(afterSeq)&compact_html=1"
            } else {
                path = "/api/chat/feed?session_id=\(encodedSid)&limit=\(Self.feedPageSize)&compact_html=1"
            }
            var req = try makeRequest(path: path)
            if let etag = lastFeedETag {
                req.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            let (data, response) = try await session.data(for: req)
            guard requestedSid == self.currentSessionID, requestedKey == self.apiKey else { return }
            var responseETag: String? = nil
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 304 {
                    if !self.hasLoadedFeedOnce { self.hasLoadedFeedOnce = true }
                    if self.errorMessage != nil { self.errorMessage = nil }
                    self.reportFeedHealthSuccess()
                    return
                }
                if http.statusCode == 401 {
                    throw NSError(
                        domain: "AIOffice",
                        code: 401,
                        userInfo: [NSLocalizedDescriptionKey: "인증 오류(401): Render 서버 최신 배포 또는 API 키를 확인해 주세요."]
                    )
                }
                if !(200...299).contains(http.statusCode) {
                    let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
                    throw NSError(
                        domain: "AIOffice",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: detail ?? "서버 오류 (HTTP \(http.statusCode))"]
                    )
                }
                if let newETag = http.value(forHTTPHeaderField: "ETag"), !newETag.isEmpty {
                    responseETag = newETag
                }
            }
            let decoded = try JSONDecoder().decode(FeedResponse.self, from: data)
            if let rawExec = decoded.local_exec, let parsedExec = LocalExecMode(rawValue: rawExec), self.localExecMode != parsedExec {
                self.localExecMode = parsedExec
                UserDefaults.standard.set(parsedExec.rawValue, forKey: "ai_office_local_exec_mode")
            }
            if let effOwner = decoded.owner_name, !effOwner.isEmpty, self.ownerDisplayName != effOwner {
                self.ownerDisplayName = effOwner
            }
            if let defOwner = decoded.owner_default_name, !defOwner.isEmpty, self.ownerDefaultName != defOwner {
                self.ownerDefaultName = defOwner
            }
            if let srvNick = decoded.owner_nickname, !self.showSettings, self.ownerNicknameDraft != srvNick {
                self.ownerNicknameDraft = srvNick
            }
            if let list = decoded.sessions, !list.isEmpty {
                if self.sessions != list {
                    self.sessions = list
                }
                if requestedSid != "default", !list.contains(where: { sess in sess.id == requestedSid }) {
                    // 보던 세션이 사라졌다. 받은 대화는 그 세션 것이므로 버리고 기본 회의실을 새로 받는다.
                    self.dropFeedSnapshot(for: requestedSid)
                    self.selectSession("default")
                    return
                }
            }
            if let archivedCnt = decoded.archived_sessions_count, self.archivedSessionsCount != archivedCnt {
                self.archivedSessionsCount = archivedCnt
            }
            if let deletedList = decoded.deleted_artifacts {
                let nextDeleted = Set(deletedList)
                if self.permanentlyDeletedArtifactIDs != nextDeleted {
                    self.permanentlyDeletedArtifactIDs = nextDeleted
                }
            }
            let nextOnline = Set((decoded.agent_status ?? [:]).filter { $0.value.status == "ok" }.keys)
            if self.onlineAgentIDs != nextOnline {
                self.onlineAgentIDs = nextOnline
            }
            if let statuses = decoded.agent_status, self.agentStatusEntries != statuses {
                self.agentStatusEntries = statuses
            }
            if let usage = decoded.agent_usage, self.agentUsage != usage {
                self.agentUsage = usage
            }

            if let clearedSeq = decoded.cleared_before_seq, clearedSeq > self.feedLastClearedBeforeSeq {
                self.feedLastClearedBeforeSeq = clearedSeq
                if decoded.delta == true {
                    self.resetFeedPaginationCursors()
                    self.feedLastClearedBeforeSeq = clearedSeq
                    self.hasLoadedFeedOnce = false
                    self.rebuildArtifactCaches(for: [])
                    self.items = []
                    await self.refreshFeed()
                    return
                }
            }

            let prevNewestSeq = self.feedNewestSeq
            var incomingItems = decoded.items ?? []
            if decoded.delta == true, feedHasMoreOnServer, let oldest = feedOldestSeq {
                // 아직 불러오지 않은 옛 대화가 바뀐 것(첨부 삭제 등)은 새 답변으로 알리거나 끼워 넣지 않는다
                let loaded = Set(self.items.map { $0.id })
                incomingItems.removeAll { $0.acked == true && ($0.seq ?? 0) < oldest && !loaded.contains($0.id) }
            }
            if decoded.delta == true {
                if !incomingItems.isEmpty {
                    self.deliverReplyNotifications(for: incomingItems)
                    var mergedByID: [String: ChatItem] = [:]
                    mergedByID.reserveCapacity(self.items.count + incomingItems.count)
                    for existing in self.items { mergedByID[existing.id] = existing }
                    var changedIDs = Set<String>()
                    for inc in incomingItems {
                        mergedByID[inc.id] = inc
                        changedIDs.insert(inc.id)
                    }
                    let merged = mergedByID.values.sorted { a, b in
                        let sa = a.seq ?? 0
                        let sb = b.seq ?? 0
                        if sa != sb { return sa < sb }
                        return a.id < b.id
                    }
                    if self.items != merged {
                        self.rebuildArtifactCaches(for: merged, changedItemIDs: changedIDs)
                        self.items = merged
                    }
                }
                if let srvNewest = decoded.newest_seq {
                    self.feedNewestSeq = max(self.feedNewestSeq ?? 0, srvNewest)
                } else if let maxIncoming = incomingItems.compactMap({ max($0.seq ?? 0, $0.display_seq ?? 0) }).max(), maxIncoming > 0 {
                    self.feedNewestSeq = max(self.feedNewestSeq ?? 0, maxIncoming)
                }
                if self.feedOldestSeq == nil {
                    self.feedOldestSeq = decoded.oldest_seq ?? self.items.first?.seq
                }
            } else {
                self.deliverReplyNotifications(for: incomingItems)
                self.feedHasMoreOnServer = decoded.has_more ?? false
                self.feedOldestSeq = decoded.oldest_seq ?? incomingItems.first?.seq
                self.feedNewestSeq = decoded.newest_seq ?? incomingItems.compactMap({ max($0.seq ?? 0, $0.display_seq ?? 0) }).max()
                if self.items != incomingItems {
                    self.rebuildArtifactCaches(for: incomingItems)
                    self.items = incomingItems
                }
            }

            if self.feedNewestSeq != prevNewestSeq || (!useDelta && self.feedNewestSeq != nil) {
                self.lastFeedETag = nil
            } else if let responseETag {
                self.lastFeedETag = responseETag
            }

            if !self.hasLoadedFeedOnce {
                self.hasLoadedFeedOnce = true
            }
            if !self.items.isEmpty {
                self.saveFeedSnapshot(for: requestedSid)
            } else {
                self.dropFeedSnapshot(for: requestedSid)  // 다른 기기에서 비운 대화가 다음 실행 때 다시 보이지 않게
            }

            let nextMeetings = decoded.active_meetings ?? []
            if self.activeMeetings != nextMeetings {
                self.activeMeetings = nextMeetings
            }
            let nextAgendas = decoded.agendas ?? []
            if self.agendas != nextAgendas {
                self.agendas = nextAgendas
            }
            if let sel = selectedAgendaID, !self.agendas.contains(where: { ag in ag.id == sel && ag.status != "done" }) {
                self.selectedAgendaID = nil
            }
            if self.errorMessage != nil {
                self.errorMessage = nil
            }
            self.reportFeedHealthSuccess()

            let unacked = self.items
                .filter { $0.acked != true && $0.status == "done" && !self.ackSentIDs.contains($0.id) }
                .map { $0.id }
            if !unacked.isEmpty {
                self.ackSentIDs.formUnion(unacked)
                do {
                    _ = try await performData(makeRequest(path: "/api/chat/ack", method: "POST", jsonBody: ["ids": unacked]))
                } catch {
                    self.ackSentIDs.subtract(unacked)  // 다음 새로고침 때 다시 보낸다
                }
            }
        } catch {
            guard requestedKey == self.apiKey else { return }
            self.errorMessage = error.localizedDescription
            self.reportFeedHealthFailure(error.localizedDescription)
        }
    }

    func loadOlderMessages() async {
        guard !apiKey.isEmpty, !isLoadingOlderMessages, feedHasMoreOnServer else { return }
        guard let oldest = feedOldestSeq, oldest > 0 else {
            feedHasMoreOnServer = false
            return
        }
        let requestedSid = currentSessionID
        let requestedKey = apiKey
        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }
        do {
            let encodedSid = requestedSid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "default"
            let req = try makeRequest(
                path: "/api/chat/feed?session_id=\(encodedSid)&limit=\(Self.feedPageSize)&before_seq=\(oldest)&compact_html=1"
            )
            let data = try await performData(req)
            guard requestedSid == self.currentSessionID, requestedKey == self.apiKey else { return }
            let decoded = try JSONDecoder().decode(FeedResponse.self, from: data)
            let olderItems = decoded.items ?? []
            self.feedHasMoreOnServer = decoded.has_more ?? false
            if !olderItems.isEmpty {
                var mergedByID: [String: ChatItem] = [:]
                mergedByID.reserveCapacity(self.items.count + olderItems.count)
                for old in olderItems { mergedByID[old.id] = old }
                for existing in self.items { mergedByID[existing.id] = existing }
                let merged = mergedByID.values.sorted { a, b in
                    let sa = a.seq ?? 0
                    let sb = b.seq ?? 0
                    if sa != sb { return sa < sb }
                    return a.id < b.id
                }
                let changedIDs = Set(olderItems.map { $0.id })
                self.feedOldestSeq = decoded.oldest_seq ?? merged.first?.seq
                if self.items != merged {
                    self.rebuildArtifactCaches(for: merged, changedItemIDs: changedIDs)
                    self.items = merged
                }
            }
        } catch {
            self.errorMessage = "이전 대화 불러오기 실패: \(error.localizedDescription)"
        }
    }

    private func formatOutgoingCodingMessage(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard bridgeWorkMode, !trimmed.isEmpty else { return trimmed }
        if let taggedRe = try? NSRegularExpression(
            pattern: #"(?:^|[\s*_`>(])(?:\[작업\]|\[task\]|\[코딩\]|\[코딩분업\]|\[분업코딩\]|\[coding-team\]|/작업|/work|/코딩|/coding|/code|작업모드\s*:|코딩모드\s*:)(?=[\s*_`.,:!)]|$)"#,
            options: [.caseInsensitive]
        ) {
            let ns = trimmed as NSString
            if taggedRe.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
                // @ 없는 글은 뮤즈에게만 간다. 뮤즈는 코드를 못 고치므로 [작업]은 코딩 비서에게 바로 보낸다.
                if trimmed.hasPrefix("@") || chatMode == .oneOnOne { return trimmed }
                let lower = trimmed.lowercased()
                if lower.contains("[코딩분업]") || lower.contains("[분업코딩]") || lower.contains("[coding-team]") {
                    return "@뮤즈 \(trimmed)"
                }
                return bridgeTargetMode == .antigravity ? "@Antigravity \(trimmed)" : "@Claude \(trimmed)"
            }
        }
        if let ctrlRe = try? NSRegularExpression(
            pattern: #"^(?:(?:@\S+\s+)*(?:승인(?:해|해줘|합니다|할게)?|진행(?:해|해줘|하세요|하자)?|실행(?:해|해줘)?|허용(?:해|해줘|할게)?|바로\s*(?:실행|진행|해줘|고쳐줘)|해줘|고쳐줘|수정해줘|그렇게\s*해|올려(?:줘|주세요)?|푸시(?:해|해줘)?|pr\s*(?:올려|올려줘|올리기|생성|만들어|만들어줘)|올리고\s*머지(?:해|해줘)?|푸시하고\s*머지(?:해|해줘)?|pr\s*올리고\s*머지(?:해|해줘)?|push\s*(?:and|&)\s*merge|머지(?:해|해줘|합니다)?|pr\s*머지(?:해|해줘)?|병합(?:해|해줘)?|취소(?:해|해줘|합니다)?|중단(?:해)?|중지|그만|아니(?:요)?|안\s*(?:할게|해)|하지\s*마|유지(?:해|해줘)?|로컬\s*유지|나중에|닫기|그냥\s*둬|놔둬|응|어|ㅇㅇ|ㅇㅋ|오케이|좋아|ok|okay|yes|y|n|no|go|proceed|run|allow|approve|approved|push|pr|merge|cancel|stop|abort|keep|later))[!.~?\s]*$"#,
            options: [.caseInsensitive]
        ) {
            let ns = trimmed as NSString
            if ctrlRe.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
                return trimmed
            }
        }
        let repoTag = bridgeRepoMessageTag
        let workTag = repoTag.isEmpty ? "[작업]" : "[작업] \(repoTag)"
        let divTag = repoTag.isEmpty ? "[코딩분업]" : "[코딩분업] \(repoTag)"
        if let mentionRe = try? NSRegularExpression(pattern: #"^(@\S+)\s+([\s\S]*)$"#, options: []) {
            let ns = trimmed as NSString
            if let m = mentionRe.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               let r1 = Range(m.range(at: 1), in: trimmed),
               let r2 = Range(m.range(at: 2), in: trimmed) {
                let who = String(trimmed[r1])
                let body = String(trimmed[r2]).trimmingCharacters(in: .whitespaces)
                if who.lowercased() == "@뮤즈" || who.lowercased() == "@muse" {
                    return "\(who) \(divTag) \(body)"
                }
                return "\(who) \(workTag) \(body)"
            }
        }
        if chatMode == .oneOnOne && (oneOnOneTarget == "claude" || oneOnOneTarget == "antigravity") {
            return "\(workTag) \(trimmed)"
        }
        switch bridgeTargetMode {
        case .museTeam:
            return "@뮤즈 \(divTag) \(trimmed)"
        case .claude:
            return "@Claude \(workTag) \(trimmed)"
        case .antigravity:
            return "@Antigravity \(workTag) \(trimmed)"
        }
    }

    @discardableResult
    func sendMessage(draftText: String) async -> Bool {
        let rawText = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty || !pendingAttachments.isEmpty else { return false }
        guard !isSending else { return false }
        let text = formatOutgoingCodingMessage(rawText)

        if chatMode == .meeting && selectedParticipants.isEmpty {
            errorMessage = "참가 비서를 한 명 이상 선택해 주세요."
            return false
        }

        isSending = true
        optimisticUserMessage = text.isEmpty ? "(첨부 파일)" : text
        scrollToBottomNonce &+= 1
        defer {
            isSending = false
            optimisticUserMessage = nil
        }

        var payload: [String: Any] = [
            "message": text,
            "attachments": pendingAttachments.map { $0.id },
            "mention_only": true,
            "session_id": currentSessionID,
        ]
        if let replyTarget {
            payload["reply_to"] = replyTarget.id
        }

        if chatMode == .oneOnOne {
            payload["participants"] = [oneOnOneTarget]
            payload["meeting_turns"] = 1
            payload["target"] = oneOnOneTarget
            if let agendaID = selectedAgendaID {
                payload["agenda_id"] = agendaID
            }
        } else {
            let ordered = OfficeCatalog.agents.map { $0.id }.filter { selectedParticipants.contains($0) }
            payload["participants"] = ordered
            payload["mode"] = discussionMode.rawValue
            if let active = activeMeeting {
                payload["meeting_id"] = active.meeting_id
            } else if let agendaID = selectedAgendaID {
                payload["agenda_id"] = agendaID
            }
        }

        do {
            let req = try makeRequest(path: "/api/chat/send", method: "POST", jsonBody: payload)
            _ = try await performData(req)
            replyTarget = nil
            pendingAttachments = []
            errorMessage = nil
            scrollToBottomNonce &+= 1
            await refreshFeed()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func extendMeeting() async {
        guard let active = activeMeeting else { return }
        do {
            let req = try makeRequest(
                path: "/api/chat/extend",
                method: "POST",
                jsonBody: ["meeting_id": active.meeting_id, "add_turns": 4]
            )
            _ = try await performData(req)
            showBanner("회의를 4턴 연장했습니다.")
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func endMeeting() async {
        guard let active = activeMeeting else { return }
        do {
            let req = try makeRequest(
                path: "/api/chat/end",
                method: "POST",
                jsonBody: ["meeting_id": active.meeting_id]
            )
            _ = try await performData(req)
            showBanner("진행 중인 회의를 종료했습니다.")
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func requestSummary() async {
        do {
            let req = try makeRequest(path: "/api/chat/summarize", method: "POST")
            _ = try await performData(req)
            showBanner("대화 요약을 요청했습니다.")
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearScreen() async {
        do {
            let encodedSid = currentSessionID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "default"
            let req = try makeRequest(path: "/api/chat/clear?session_id=\(encodedSid)", method: "POST")
            _ = try await performData(req)
            dropFeedSnapshot(for: currentSessionID)
            resetFeedPaginationCursors()
            hasLoadedFeedOnce = false
            rebuildArtifactCaches(for: [])
            items = []
            showBanner("화면을 비웠습니다. (원본 기록은 서버에 보존됩니다)")
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Agendas

    func addAgenda() async {
        let title = newAgendaTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let ordered = OfficeCatalog.agents.map { $0.id }.filter { selectedParticipants.contains($0) }
        do {
            let req = try makeRequest(
                path: "/api/chat/agenda",
                method: "POST",
                jsonBody: ["title": title, "invitees": ordered]
            )
            _ = try await performData(req)
            newAgendaTitle = ""
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cycleAgendaStatus(_ agenda: AgendaItem) async {
        let next: String
        switch agenda.status {
        case "waiting": next = "active"
        case "active": next = "done"
        default: next = "waiting"
        }
        do {
            let req = try makeRequest(
                path: "/api/chat/agenda/status",
                method: "POST",
                jsonBody: ["id": agenda.id, "status": next]
            )
            _ = try await performData(req)
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteAgenda(_ agenda: AgendaItem) async {
        do {
            let req = try makeRequest(
                path: "/api/chat/agenda/delete",
                method: "POST",
                jsonBody: ["id": agenda.id]
            )
            _ = try await performData(req)
            if selectedAgendaID == agenda.id { selectedAgendaID = nil }
            await refreshFeed()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Attachments (Multipart Upload)

    func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "첨부"
        if panel.runModal() == .OK {
            let urls = panel.urls
            Task {
                for url in urls {
                    await uploadFile(url: url)
                }
            }
        }
    }

    func uploadFile(url: URL) async {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        do {
            let fileData = try Data(contentsOf: url)
            let filename = url.lastPathComponent
            let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let boundary = "Boundary-\(UUID().uuidString)"

            guard let endpoint = URL(string: relayURL + "/api/chat/upload") else { return }
            var req = URLRequest(url: endpoint, timeoutInterval: 60)
            req.httpMethod = "POST"
            relayAuth.authorize(&req, apiKey: apiKey)
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

            var body = Data()
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
            body.append(fileData)
            body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
            req.httpBody = body

            let respData = try await performData(req)
            let uploaded = try JSONDecoder().decode(UploadResponse.self, from: respData)
            pendingAttachments.append(PendingAttachment(id: uploaded.id, filename: uploaded.filename ?? filename))
            showBanner("첨부 완료: \(uploaded.filename ?? filename)")
        } catch {
            errorMessage = "첨부 실패: \(error.localizedDescription)"
        }
    }

    func attachmentFullURL(_ relativeOrFull: String) -> URL? {
        if relativeOrFull.hasPrefix("http://") || relativeOrFull.hasPrefix("https://") {
            return URL(string: relativeOrFull)
        }
        return URL(string: relayURL + relativeOrFull)
    }

    func fetchAttachmentData(path: String) async -> Data? {
        let key = path as NSString
        if let cached = attachmentCache.object(forKey: key) {
            return cached as Data
        }
        guard let url = attachmentFullURL(path) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        relayAuth.authorize(&req, apiKey: apiKey)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        attachmentCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    // MARK: - Local Mac Helper Scripts (Instant Poll & Vault/Drive Daily Archive)

    func triggerInstantPoll() async {
        guard !isPollingNow else { return }
        isPollingNow = true
        defer { isPollingNow = false }

        let script = Self.toolsDirURL.appendingPathComponent("poller.py").path
        guard FileManager.default.fileExists(atPath: script) else {
            errorMessage = "poller.py를 찾을 수 없습니다: \(script)"
            return
        }
        showBanner("Antigravity · Claude · Gemini 호출 확인 중…")
        let exitCode = await runLocalPython(args: [
            script, "--once", "--sources", "antigravity,claude,gemini",
            "--auto-pass", "--auto-guard", "--auto-reply",
        ])
        await refreshFeed()
        if exitCode == 0 {
            showBanner("즉시 확인을 마쳤습니다.")
        } else {
            errorMessage = "즉시 확인 중 오류가 발생했습니다 (코드 \(exitCode))."
        }
    }

    func runDailyArchive() async {
        guard !isArchiving else { return }
        isArchiving = true
        defer { isArchiving = false }

        let script = Self.toolsDirURL.appendingPathComponent("archive_daily.py").path
        if FileManager.default.fileExists(atPath: script) {
            showBanner("Vault · Google Drive 일일 정리 저장 중…")
            let exitCode = await runLocalPython(args: [script])
            if exitCode == 0 {
                showBanner("오늘 대화 정리를 Vault와 Google Drive에 저장했습니다.")
            } else {
                errorMessage = "일일 정리 저장 실패 (코드 \(exitCode))."
            }
            return
        }

        // Built-in standalone archiver (for MacBooks without Claude-config, e.g. wife's MacBook)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone(identifier: "Asia/Seoul")
        let today = df.string(from: Date())
        var lines: [String] = ["# AI 비서실 일일 정리 (\(today))"]
        for item in items where item.passed != true {
            let who = OfficeCatalog.displayName(for: item.source)
            let body = (item.source == "web" ? (item.message ?? "") : (item.reply ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }
            let t = TimeHelper.shortTime(item.replied_at ?? item.created_at)
            lines.append("## \(who) \(t)\n\n\(body)")
        }
        let html = ArtifactExtractor.renderMarkdownHTML(lines.joined(separator: "\n\n---\n\n"))

        let home = FileManager.default.homeDirectoryForCurrentUser
        let cloudStorage = home.appendingPathComponent("Library/CloudStorage")
        var baseRoot: URL? = nil
        if let entries = try? FileManager.default.contentsOfDirectory(at: cloudStorage, includingPropertiesForKeys: nil) {
            for entry in entries.sorted(by: { a, b in a.lastPathComponent < b.lastPathComponent }) {
                if entry.lastPathComponent.hasPrefix("GoogleDrive-") {
                    for sub in ["내 드라이브", "My Drive"] {
                        let cand = entry.appendingPathComponent(sub)
                        if FileManager.default.fileExists(atPath: cand.path) {
                            baseRoot = cand
                            break
                        }
                    }
                    if baseRoot != nil { break }
                }
            }
        }
        let usedDrive = (baseRoot != nil)
        let targetDir = (baseRoot ?? home.appendingPathComponent("Documents"))
            .appendingPathComponent("AI 비서실 대화기록")
            .appendingPathComponent(today)
        let outFile = targetDir.appendingPathComponent("\(today)-일일정리.html")
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try html.write(to: outFile, atomically: true, encoding: .utf8)
            if usedDrive {
                showBanner("오늘 대화를 Google Drive에 저장했습니다 (\(today)-일일정리.html)")
            } else {
                showBanner("오늘 대화를 문서 폴더에 저장했습니다 (AI 비서실 대화기록/\(today)/)")
            }
        } catch {
            errorMessage = "일일 저장 실패: \(error.localizedDescription)"
        }
    }

    private func runLocalPython(args: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = ["python3"] + args
                var env = ProcessInfo.processInfo.environment
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:\(home)/.antigravity/antigravity/bin:\(home)/.npm-global/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                proc.environment = env
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus)
                } catch {
                    continuation.resume(returning: -1)
                }
            }
        }
    }

    func setNotifyMode(_ mode: NotifyMode) {
        notifyMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "ai_office_notify_mode")
        if mode != .off {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
    }

    func setLocalExecMode(_ mode: LocalExecMode) {
        localExecMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "ai_office_local_exec_mode")
        Task {
            do {
                let req = try makeRequest(
                    path: "/api/chat/room-policy",
                    method: "POST",
                    jsonBody: ["local_exec": mode.rawValue]
                )
                _ = try await performData(req)
                showBanner("로컬 실행 권한을 '\(mode.displayName)'으로 설정했습니다")
            } catch {
                showBanner("로컬 실행 권한 동기화 실패: \(error.localizedDescription)")
            }
        }
    }

    func sendTestNotification() {
        postLocalNotification(
            id: "test-\(UUID().uuidString)",
            title: "AI 비서실 알림 테스트",
            body: notifyMode == .museOnly
                ? "뮤즈 요약이 도착하면 이렇게 맥북 알림을 보내드릴게요."
                : "각 비서(클로드·제미나이·안티그래비티·뮤즈) 답변이 오면 바로 알려드릴게요."
        )
        showBanner("테스트 알림을 보냈습니다")
    }

    private func deliverReplyNotifications(for nextItems: [ChatItem]) {
        let completedReplies = nextItems.filter { item in
            item.source != "web"
                && item.status == "done"
                && item.passed != true
                && !(item.reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !hasHydratedNotifications {
            for item in completedReplies {
                notifiedItemIDs.insert(item.id)
            }
            hasHydratedNotifications = true
            return
        }
        var fresh: [ChatItem] = []
        for item in completedReplies {
            if !notifiedItemIDs.contains(item.id) {
                notifiedItemIDs.insert(item.id)
                fresh.append(item)
            }
        }
        guard notifyMode != .off, !fresh.isEmpty else { return }
        for item in fresh {
            if notifyMode == .museOnly && item.source != "muse" {
                continue
            }
            let sender = OfficeCatalog.displayName(for: item.source)
            let rawReply = item.reply ?? ""
            let cleaned = ArtifactExtractor.stripVisualBlocks(from: rawReply)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = cleaned.isEmpty ? "새 결과물·시각화가 도착했습니다." : String(cleaned.prefix(110))
            postLocalNotification(id: "reply-\(item.id)", title: "\(sender) 답변", body: preview)
        }
    }

    private func postLocalNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            if error != nil {
                let safeTitle = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                let safeBody = body.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                let script = "display notification \"\(safeBody)\" with title \"\(safeTitle)\" sound name \"Glass\""
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                try? proc.run()
            }
        }
    }

    func showBanner(_ message: String) {
        withAnimation(OfficeMotion.snappy) {
            statusBanner = message
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self?.statusBanner == message {
                withAnimation(OfficeMotion.snappy) {
                    self?.statusBanner = ""
                }
            }
        }
    }

}

// MARK: - Views

@MainActor
final class ImageLoader: ObservableObject {
    @Published var image: NSImage? = nil
}

struct AuthenticatedImageView: View {
    @EnvironmentObject var store: OfficeStore
    let urlPath: String
    @StateObject private var loader = ImageLoader()

    var body: some View {
        Group {
            if let image = loader.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 320, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 80, height: 60)
            }
        }
        .task(id: urlPath) {
            if let data = await store.fetchAttachmentData(path: urlPath),
               let img = NSImage(data: data) {
                loader.image = img
            }
        }
    }
}

struct AgentActivityTrayView: View {
    @EnvironmentObject var store: OfficeStore
    let pending: [ChatItem]

    private func phaseText(for item: ChatItem, elapsed: Int) -> String {
        let msg = (item.message ?? "").lowercased()
        let isSearch = msg.contains("검색") || msg.contains("조사") || msg.contains("찾") || msg.contains("자료")
        let stages: [String]
        if item.source == "gemini" || isSearch {
            stages = ["자료 검색 중", "핵심 내용 정리 중", "답변 다듬는 중"]
        } else if item.source == "claude" {
            stages = ["요청 분석 중", "작업 처리 중", "답변 정리 중"]
        } else if item.source == "antigravity" {
            stages = ["구조 파악 중", "기술 검토 · 작업 중", "결과 정리 중"]
        } else if item.source == "muse" {
            stages = ["안건 확인 중", "역할 조율 중", "정리 작성 중"]
        } else {
            stages = ["내용 확인 중", "작업 진행 중", "답변 정리 중"]
        }
        let idx = min(stages.count - 1, max(0, elapsed / 7))
        return stages[idx]
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let uniqueAgents: [ChatItem] = {
                var seen: Set<String> = []
                var out: [ChatItem] = []
                for it in pending {
                    if !seen.contains(it.source) {
                        seen.insert(it.source)
                        out.append(it)
                    }
                }
                return out
            }()
            let primaryItem = uniqueAgents.first
            let started = uniqueAgents.compactMap { TimeHelper.parse($0.created_at) }.min() ?? context.date
            let elapsed = max(0, Int(context.date.timeIntervalSince(started)))
            let accent = primaryItem.map { OfficeCatalog.accent(for: $0.source) } ?? Color.accentColor
            let summaryText: String = {
                if uniqueAgents.count == 1, let first = primaryItem {
                    return "\(OfficeCatalog.displayName(for: first.source)) · \(phaseText(for: first, elapsed: elapsed))"
                }
                let names = uniqueAgents.prefix(3).map { OfficeCatalog.displayName(for: $0.source) }.joined(separator: ", ")
                return "\(names) 작업 중 (\(uniqueAgents.count)명)"
            }()

            HStack(spacing: 8) {
                SmoothWaveDotsView(color: accent)

                HStack(spacing: -4) {
                    ForEach(uniqueAgents.prefix(3)) { item in
                        AgentAvatarBadge(source: item.source, size: 16, isBusy: true)
                    }
                }

                Text(summaryText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if elapsed > 0 {
                    Text("· \(elapsed)초")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                if elapsed >= 30 {
                    Text("· 평소보다 조금 걸리고 있어요")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Button {
                    Task { await store.cancelPendingItems(pending) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(store.isCancellingPending ? "중지 중…" : "중지")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(Color.red.opacity(0.12), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.red.opacity(0.32), lineWidth: 1))
                    .foregroundStyle(Color.red)
                }
                .buttonStyle(SnappyPressButtonStyle(scale: 0.94))
                .disabled(store.isCancellingPending)
                .help("무한 대기 중인 지시를 즉시 중지")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04), in: Capsule())
        }
    }
}

struct MathMessageSegment: Identifiable {
    let id: String
    let isEquation: Bool
    let content: String
}

struct MathFractionParts {
    let prefix: String
    let numerator: String
    let denominator: String
    let suffix: String
}

enum MathFormatter {
    private static let displayMathRegex = try? NSRegularExpression(
        pattern: #"\$\$([\s\S]+?)\$\$|\\\[([\s\S]+?)\\\]"#,
        options: []
    )
    private static let inlineParenMathRegex = try? NSRegularExpression(
        pattern: #"\\\(([^\n]+?)\\\)"#,
        options: []
    )
    private static let inlineDollarMathRegex = try? NSRegularExpression(
        pattern: #"(?<![\\$])\$(?!\s)([^$\n]+?)(?<!\s)\$(?!\d)"#,
        options: []
    )
    private static let currencyOnlyRegex = try? NSRegularExpression(
        pattern: #"^\s*\d[\d,.\s]*(?:[kKmMbB]|원|달러|USD|KRW)?\s*$"#,
        options: []
    )

    private static let latexSymbols: [(String, String)] = [
        ("\\varepsilon", "ε"), ("\\epsilon", "ε"), ("\\varphi", "φ"), ("\\phi", "φ"),
        ("\\vartheta", "θ"), ("\\theta", "θ"), ("\\varrho", "ρ"), ("\\rho", "ρ"),
        ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"),
        ("\\zeta", "ζ"), ("\\eta", "η"), ("\\iota", "ι"), ("\\kappa", "κ"),
        ("\\lambda", "λ"), ("\\mu", "μ"), ("\\nu", "ν"), ("\\xi", "ξ"),
        ("\\pi", "π"), ("\\sigma", "σ"), ("\\tau", "τ"), ("\\upsilon", "υ"),
        ("\\chi", "χ"), ("\\psi", "ψ"), ("\\omega", "ω"),
        ("\\Gamma", "Γ"), ("\\Delta", "Δ"), ("\\Theta", "Θ"), ("\\Lambda", "Λ"),
        ("\\Xi", "Ξ"), ("\\Pi", "Π"), ("\\Sigma", "Σ"), ("\\Phi", "Φ"),
        ("\\Psi", "Ψ"), ("\\Omega", "Ω"),
        ("\\rightleftharpoons", "⇌"), ("\\leftrightarrows", "⇆"),
        ("\\longrightarrow", "⟶"), ("\\longleftarrow", "⟵"),
        ("\\Longleftrightarrow", "⟺"), ("\\Longrightarrow", "⟹"), ("\\Longleftarrow", "⟸"),
        ("\\Leftrightarrow", "⇔"), ("\\Rightarrow", "⇒"), ("\\Leftarrow", "⇐"),
        ("\\implies", "⇒"), ("\\iff", "⇔"),
        ("\\leftrightarrow", "↔"), ("\\rightarrow", "→"), ("\\leftarrow", "←"), ("\\to", "→"),
        ("\\bullet", "•"), ("\\cdot", "·"), ("\\cdots", "⋯"), ("\\ldots", "…"), ("\\dots", "…"),
        ("\\star", "⋆"), ("\\prime", "′"), ("\\dagger", "†"), ("\\ddagger", "‡"),
        ("\\times", "×"), ("\\pm", "±"), ("\\mp", "∓"), ("\\div", "÷"),
        ("\\leq", "≤"), ("\\le", "≤"), ("\\geq", "≥"), ("\\ge", "≥"),
        ("\\neq", "≠"), ("\\ne", "≠"), ("\\approx", "≈"), ("\\equiv", "≡"),
        ("\\propto", "∝"), ("\\simeq", "≃"), ("\\sim", "∼"), ("\\cong", "≅"),
        ("\\infty", "∞"), ("\\partial", "∂"), ("\\nabla", "∇"), ("\\hbar", "ℏ"), ("\\ell", "ℓ"),
        ("\\sum", "∑"), ("\\prod", "∏"), ("\\oint", "∮"), ("\\int", "∫"),
        ("\\notin", "∉"), ("\\in", "∈"), ("\\subseteq", "⊆"), ("\\subset", "⊂"),
        ("\\supseteq", "⊇"), ("\\supset", "⊃"), ("\\cup", "∪"), ("\\cap", "∩"),
        ("\\forall", "∀"), ("\\exists", "∃"), ("\\emptyset", "∅"), ("\\therefore", "∴"), ("\\because", "∵"),
        ("\\degree", "°"), ("\\deg", "°"), ("\\circ", "°"), ("\\angle", "∠"), ("\\perp", "⊥"), ("\\parallel", "∥"),
        ("\\triangle", "△"),
        ("\\mathbb{R}", "ℝ"), ("\\mathbb{C}", "ℂ"), ("\\mathbb{N}", "ℕ"), ("\\mathbb{Z}", "ℤ"), ("\\mathbb{Q}", "ℚ"),
        ("\\qquad", "   "), ("\\quad", "  "),
        ("\\Bigl", ""), ("\\Bigr", ""), ("\\bigl", ""), ("\\bigr", ""),
        ("\\left", ""), ("\\right", ""),
        ("\\,", " "), ("\\;", " "), ("\\:", " "), ("\\!", ""), ("\\ ", " "),
        ("\\%", "%"), ("\\&", "&"), ("\\#", "#"), ("\\_", "_"), ("\\{", "{"), ("\\}", "}")
    ]

    private static let superMap: [Character: String] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "n": "ⁿ", "i": "ⁱ"
    ]

    private static let subMap: [Character: String] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ",
        "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ", "o": "ₒ",
        "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ",
        "v": "ᵥ", "x": "ₓ"
    ]

    static func splitBlocks(_ text: String) -> [MathMessageSegment] {
        guard text.contains("$$") || text.contains("\\["), let re = displayMathRegex else {
            return [MathMessageSegment(id: "seg-0", isEquation: false, content: text)]
        }
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty {
            return [MathMessageSegment(id: "seg-0", isEquation: false, content: text)]
        }
        var segments: [MathMessageSegment] = []
        var cursor = 0
        for (idx, m) in matches.enumerated() {
            if m.range.location > cursor {
                let prefix = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty {
                    segments.append(MathMessageSegment(id: "txt-\(idx)", isEquation: false, content: prefix))
                }
            }
            let eqRaw: String
            if m.range(at: 1).location != NSNotFound {
                eqRaw = ns.substring(with: m.range(at: 1))
            } else if m.range(at: 2).location != NSNotFound {
                eqRaw = ns.substring(with: m.range(at: 2))
            } else {
                eqRaw = ""
            }
            let trimmedEq = eqRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedEq.isEmpty {
                segments.append(MathMessageSegment(id: "eq-\(idx)", isEquation: true, content: trimmedEq))
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                segments.append(MathMessageSegment(id: "txt-tail", isEquation: false, content: tail))
            }
        }
        return segments.isEmpty ? [MathMessageSegment(id: "seg-0", isEquation: false, content: text)] : segments
    }

    static func formatInlineMath(in text: String) -> String {
        var out = text
        if out.contains("\\("), let re = inlineParenMathRegex {
            let ns = out as NSString
            let matches = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var rebuilt = ""
                var cursor = 0
                for m in matches {
                    if m.range.location > cursor {
                        rebuilt += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    }
                    if m.range(at: 1).location != NSNotFound {
                        let inner = ns.substring(with: m.range(at: 1))
                        rebuilt += latexToReadable(inner)
                    } else {
                        rebuilt += ns.substring(with: m.range)
                    }
                    cursor = m.range.location + m.range.length
                }
                if cursor < ns.length {
                    rebuilt += ns.substring(from: cursor)
                }
                out = rebuilt
            }
        }
        if out.contains("$"), let re = inlineDollarMathRegex {
            let ns = out as NSString
            let matches = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var rebuilt = ""
                var cursor = 0
                for m in matches {
                    if m.range.location > cursor {
                        rebuilt += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    }
                    if m.range(at: 1).location != NSNotFound {
                        let inner = ns.substring(with: m.range(at: 1))
                        var isCurrency = false
                        if let curRe = currencyOnlyRegex {
                            let innerNS = inner as NSString
                            isCurrency = curRe.firstMatch(in: inner, range: NSRange(location: 0, length: innerNS.length)) != nil
                        }
                        rebuilt += isCurrency ? ns.substring(with: m.range) : latexToReadable(inner)
                    } else {
                        rebuilt += ns.substring(with: m.range)
                    }
                    cursor = m.range.location + m.range.length
                }
                if cursor < ns.length {
                    rebuilt += ns.substring(from: cursor)
                }
                out = rebuilt
            }
        }
        return out
    }

    private static func readBracedGroup(in chars: [Character], from start: Int) -> (content: String, nextIndex: Int)? {
        var i = start
        while i < chars.count && chars[i] == " " { i += 1 }
        guard i < chars.count else { return nil }
        if chars[i] != "{" {
            if chars[i] == "\\" {
                var j = i + 1
                while j < chars.count && isASCIILetter(chars[j]) { j += 1 }
                if j == i + 1 && j < chars.count { j += 1 }
                return (String(chars[i..<j]), j)
            }
            return (String(chars[i]), i + 1)
        }
        var depth = 0
        var buf: [Character] = []
        var j = i
        while j < chars.count {
            let c = chars[j]
            if c == "{" {
                if depth > 0 { buf.append(c) }
                depth += 1
            } else if c == "}" {
                depth -= 1
                if depth == 0 {
                    return (String(buf), j + 1)
                }
                buf.append(c)
            } else {
                buf.append(c)
            }
            j += 1
        }
        return nil
    }

    private static func mapScript(_ raw: String, map: [Character: String], prefix: String) -> String {
        let converted = latexToReadable(raw)
        var out = ""
        for ch in converted {
            if let mapped = map[ch] {
                out += mapped
            } else {
                return "\(prefix)(\(converted))"
            }
        }
        return out
    }

    private static func isASCIILetter(_ c: Character) -> Bool {
        guard let ascii = c.asciiValue else { return false }
        return (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
    }

    private static func matchesPattern(_ chars: [Character], at index: Int, pattern: [Character]) -> Bool {
        let m = pattern.count
        guard index >= 0, index + m <= chars.count else { return false }
        for k in 0..<m {
            if chars[index + k] != pattern[k] { return false }
        }
        return true
    }

    private static func replaceUnaryCommand(_ text: String, cmd: String, transform: (String) -> String) -> String {
        guard text.contains(cmd) else { return text }
        let pat = Array(cmd)
        let m = pat.count
        guard m > 0 else { return text }
        var chars = Array(text)
        var safety = 0
        var i = 0
        while safety < 24, i + m <= chars.count {
            if !matchesPattern(chars, at: i, pattern: pat) {
                i += 1
                continue
            }
            let afterCmd = i + m
            if afterCmd < chars.count && isASCIILetter(chars[afterCmd]) {
                i = afterCmd
                continue
            }
            guard let group = readBracedGroup(in: chars, from: afterCmd),
                  group.nextIndex >= i,
                  group.nextIndex <= chars.count else {
                i = afterCmd
                continue
            }
            safety += 1
            let replacement = Array(transform(group.content))
            chars.replaceSubrange(i..<group.nextIndex, with: replacement)
            i = 0
        }
        return String(chars)
    }

    private static func replaceBinaryFraction(_ text: String) -> String {
        guard text.contains("\\frac") else { return text }
        let pat = Array("\\frac")
        let m = pat.count
        var chars = Array(text)
        var safety = 0
        var i = 0
        while safety < 24, i + m <= chars.count {
            if !matchesPattern(chars, at: i, pattern: pat) {
                i += 1
                continue
            }
            let afterCmd = i + m
            if afterCmd < chars.count && isASCIILetter(chars[afterCmd]) {
                i = afterCmd
                continue
            }
            guard let num = readBracedGroup(in: chars, from: afterCmd),
                  let den = readBracedGroup(in: chars, from: num.nextIndex),
                  den.nextIndex >= i,
                  den.nextIndex <= chars.count else {
                i = afterCmd
                continue
            }
            safety += 1
            let nStr = latexToReadable(num.content)
            let dStr = latexToReadable(den.content)
            let nWrapped = nStr.contains(" ") || nStr.contains("+") || nStr.contains("-") ? "(\(nStr))" : nStr
            let dWrapped = dStr.contains(" ") || dStr.contains("+") || dStr.contains("-") ? "(\(dStr))" : dStr
            let replacement = Array("\(nWrapped) / \(dWrapped)")
            chars.replaceSubrange(i..<den.nextIndex, with: replacement)
            i = 0
        }
        return String(chars)
    }

    static func splitTopLevelFraction(_ rawLatex: String) -> MathFractionParts? {
        let latex = rawLatex
            .replacingOccurrences(of: "\\dfrac", with: "\\frac")
            .replacingOccurrences(of: "\\tfrac", with: "\\frac")
        guard latex.contains("\\frac") else { return nil }
        let chars = Array(latex)
        let pat = Array("\\frac")
        let m = pat.count
        var fracStart: Int? = nil
        var i = 0
        while i + m <= chars.count {
            if matchesPattern(chars, at: i, pattern: pat) && !(i + m < chars.count && isASCIILetter(chars[i + m])) {
                fracStart = i
                break
            }
            i += 1
        }
        guard let fracStart else { return nil }
        var depth = 0
        for idx in 0..<fracStart {
            if chars[idx] == "{" { depth += 1 }
            else if chars[idx] == "}" { depth -= 1 }
        }
        if depth != 0 { return nil }
        let afterCmd = fracStart + m
        guard let num = readBracedGroup(in: chars, from: afterCmd),
              let den = readBracedGroup(in: chars, from: num.nextIndex),
              den.nextIndex <= chars.count else { return nil }
        let prefix = String(chars[0..<fracStart]).trimmingCharacters(in: .whitespaces)
        let suffix = den.nextIndex < chars.count ? String(chars[den.nextIndex..<chars.count]).trimmingCharacters(in: .whitespaces) : ""
        return MathFractionParts(prefix: prefix, numerator: num.content, denominator: den.content, suffix: suffix)
    }

    private static func replaceSymbolWithBoundary(_ text: String, cmd: String, replacement: String) -> String {
        guard text.contains(cmd) else { return text }
        let needsBoundary = cmd.count > 2 && cmd.last.map(isASCIILetter) == true
        if !needsBoundary {
            return text.replacingOccurrences(of: cmd, with: replacement)
        }
        let chars = Array(text)
        let pat = Array(cmd)
        let rep = Array(replacement)
        let n = chars.count
        let m = pat.count
        guard m > 0, m <= n else { return text }
        var out: [Character] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if matchesPattern(chars, at: i, pattern: pat) {
                let nextIsLetter = (i + m < n) && isASCIILetter(chars[i + m])
                if !nextIsLetter {
                    out.append(contentsOf: rep)
                    i += m
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    static func normalizeLatexCore(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\\begin{aligned}", with: "")
            .replacingOccurrences(of: "\\end{aligned}", with: "")
            .replacingOccurrences(of: "\\begin{align*}", with: "")
            .replacingOccurrences(of: "\\end{align*}", with: "")
            .replacingOccurrences(of: "\\begin{align}", with: "")
            .replacingOccurrences(of: "\\end{align}", with: "")
            .replacingOccurrences(of: "\\dfrac", with: "\\frac")
            .replacingOccurrences(of: "\\tfrac", with: "\\frac")
            .replacingOccurrences(of: "\\widehat", with: "\\hat")
            .replacingOccurrences(of: "\\widetilde", with: "\\tilde")
            .replacingOccurrences(of: "\\displaystyle", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        s = replaceUnaryCommand(s, cmd: "\\ce") { inner in
            inner
                .replacingOccurrences(of: "<=>", with: " ⇌ ")
                .replacingOccurrences(of: "->", with: " → ")
        }
        s = replaceUnaryCommand(s, cmd: "\\text") { $0 }
        s = replaceUnaryCommand(s, cmd: "\\textrm") { $0 }
        s = replaceUnaryCommand(s, cmd: "\\textbf") { $0 }
        s = replaceUnaryCommand(s, cmd: "\\mathrm") { $0 }
        s = replaceUnaryCommand(s, cmd: "\\mathbf") { $0 }
        s = replaceUnaryCommand(s, cmd: "\\mathit") { $0 }
        s = replaceUnaryCommand(s, cmd: "\\operatorname") { $0 }
        s = replaceUnaryCommand(s, cmd: "\\xrightarrow") { inner in inner.isEmpty ? " → " : " —(\(inner))→ " }
        s = replaceUnaryCommand(s, cmd: "\\xleftarrow") { inner in inner.isEmpty ? " ← " : " ←(\(inner))— " }
        s = replaceUnaryCommand(s, cmd: "\\hat") { "\($0)\u{0302}" }
        s = replaceUnaryCommand(s, cmd: "\\bar") { "\($0)\u{0304}" }
        s = replaceUnaryCommand(s, cmd: "\\overline") { "\($0)\u{0304}" }
        s = replaceUnaryCommand(s, cmd: "\\tilde") { "\($0)\u{0303}" }
        s = replaceUnaryCommand(s, cmd: "\\vec") { "\($0)\u{20D7}" }
        s = replaceUnaryCommand(s, cmd: "\\sqrt") { "√(\(latexToReadable($0)))" }
        s = replaceBinaryFraction(s)

        for (cmd, sym) in latexSymbols {
            s = replaceSymbolWithBoundary(s, cmd: cmd, replacement: sym)
        }
        return s
    }

    static func latexToAttributedString(_ raw: String, baseSize: CGFloat = 15, serif: Bool = true) -> AttributedString {
        let s = normalizeLatexCore(raw)
        let design: Font.Design = serif ? .serif : .default
        let baseFont: Font = .system(size: baseSize, design: design)
        let scriptFont: Font = .system(size: max(9.5, baseSize * 0.72), design: design)
        let supOffset: CGFloat = baseSize * 0.34
        let subOffset: CGFloat = -baseSize * 0.22

        var result = AttributedString()
        var plainBuf = ""

        func flushPlain() {
            if plainBuf.isEmpty { return }
            var clean = plainBuf
                .replacingOccurrences(of: "{", with: "")
                .replacingOccurrences(of: "}", with: "")
            while clean.contains("  ") {
                clean = clean.replacingOccurrences(of: "  ", with: " ")
            }
            if !clean.isEmpty {
                var part = AttributedString(clean)
                part.swiftUI.font = baseFont
                result.append(part)
            }
            plainBuf.removeAll(keepingCapacity: true)
        }

        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if (ch == "^" || ch == "_"), i + 1 < chars.count {
                if let g = readBracedGroup(in: chars, from: i + 1) {
                    flushPlain()
                    let innerText = normalizeLatexCore(g.content)
                        .replacingOccurrences(of: "{", with: "")
                        .replacingOccurrences(of: "}", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    if !innerText.isEmpty {
                        var scriptPart = AttributedString(innerText)
                        scriptPart.swiftUI.font = scriptFont
                        scriptPart.swiftUI.baselineOffset = (ch == "^") ? supOffset : subOffset
                        result.append(scriptPart)
                    }
                    i = g.nextIndex
                    continue
                }
            }
            plainBuf.append(ch)
            i += 1
        }
        flushPlain()
        return result
    }

    static func splitEquationLines(_ rawLatex: String) -> [String] {
        let stripped = rawLatex
            .replacingOccurrences(of: "\\begin{aligned}", with: "")
            .replacingOccurrences(of: "\\end{aligned}", with: "")
            .replacingOccurrences(of: "\\begin{align*}", with: "")
            .replacingOccurrences(of: "\\end{align*}", with: "")
            .replacingOccurrences(of: "\\begin{align}", with: "")
            .replacingOccurrences(of: "\\end{align}", with: "")
            .replacingOccurrences(of: " & ", with: " ")
            .replacingOccurrences(of: "&=", with: "=")
            .replacingOccurrences(of: "&", with: " ")
        let lines = stripped
            .components(separatedBy: "\\\\")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? [rawLatex.trimmingCharacters(in: .whitespacesAndNewlines)] : lines
    }

    static func latexToReadable(_ raw: String) -> String {
        let s = normalizeLatexCore(raw)

        // Convert ^{...} / ^x and _{...} / _x
        var chars = Array(s)
        var out = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "^", i + 1 < chars.count {
                if let g = readBracedGroup(in: chars, from: i + 1) {
                    out += mapScript(g.content, map: superMap, prefix: "^")
                    i = g.nextIndex
                    continue
                }
            } else if ch == "_", i + 1 < chars.count {
                if let g = readBracedGroup(in: chars, from: i + 1) {
                    out += mapScript(g.content, map: subMap, prefix: "_")
                    i = g.nextIndex
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        chars = Array(out)
        var clean = String(chars)
            .replacingOccurrences(of: "{", with: "")
            .replacingOccurrences(of: "}", with: "")
        while clean.contains("  ") {
            clean = clean.replacingOccurrences(of: "  ", with: " ")
        }
        return clean.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct EquationBlockView: View {
    let latex: String

    @ViewBuilder
    private func renderEquationLine(_ line: String) -> some View {
        let frac = MathFormatter.splitTopLevelFraction(line)
        HStack(alignment: .center, spacing: 6) {
            if let f = frac {
                if !f.prefix.isEmpty {
                    Text(MathFormatter.latexToAttributedString(f.prefix, baseSize: 15.5, serif: true))
                }
                VStack(spacing: 3) {
                    Text(MathFormatter.latexToAttributedString(f.numerator, baseSize: 14, serif: true))
                        .padding(.horizontal, 4)
                    Rectangle()
                        .fill(Color.primary.opacity(0.65))
                        .frame(height: 1)
                    Text(MathFormatter.latexToAttributedString(f.denominator, baseSize: 14, serif: true))
                        .padding(.horizontal, 4)
                }
                .fixedSize(horizontal: true, vertical: true)
                if !f.suffix.isEmpty {
                    Text(MathFormatter.latexToAttributedString(f.suffix, baseSize: 15.5, serif: true))
                }
            } else {
                Text(MathFormatter.latexToAttributedString(line, baseSize: 15.5, serif: true))
            }
        }
    }

    var body: some View {
        let lines = MathFormatter.splitEquationLines(latex)
        return ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        renderEquationLine(line)
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 9)
                .padding(.leading, 12)
                .padding(.trailing, 32)
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(latex, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .help("원본 LaTeX 수식 복사")
        }
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }
}

struct MessageRowView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.feedContentWidth) private var feedContentWidth
    let item: ChatItem

    /// 비서 답 말풍선 최대 폭: 대화 영역의 85%. 오른쪽 패널을 닫아 대화가 넓어지면 답도 같이 넓어진다.
    /// 아주 넓은 창에서 한 줄이 너무 길어지지 않게 1040pt에서 멈추고, 좁을 때는 예전 720pt 아래로 줄어든다.
    private var agentBubbleMaxWidth: CGFloat {
        guard feedContentWidth > 0 else { return 720 }
        return min(1040, max(360, (feedContentWidth * 0.85).rounded()))
    }

    private var isOwner: Bool { item.source == "web" }
    private var isPending: Bool {
        !isOwner && item.status == "pending" && (item.reply ?? "").isEmpty && (item.attachments ?? []).isEmpty
    }
    private var bodyText: String {
        if isOwner { return item.message ?? "" }
        if isPending { return "답변을 준비하고 있어요…" }
        return item.reply ?? ""
    }



    var body: some View {
        if item.kind == "conclusion", let concl = item.conclusion {
            ConclusionCardView(item: item, conclusion: concl)
        } else if item.kind == "summary" {
            SummaryCardView(item: item)
        } else if item.passed == true {
            HStack {
                Spacer()
                let t = TimeHelper.shortTime(item.replied_at ?? item.created_at)
                Text(t.isEmpty ? "\(OfficeCatalog.displayName(for: item.source)) 패스" : "\(OfficeCatalog.displayName(for: item.source)) 패스 · \(t)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
                Spacer()
            }
        } else {
            chatBubbleRow
        }
    }

    private var chatBubbleRow: some View {
        let timeInfo = TimeHelper.bubbleTimeLabel(item: item, isPending: isPending)

        return HStack(alignment: .top) {
            if isOwner { Spacer(minLength: 48) }

            VStack(alignment: isOwner ? .trailing : .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if !isOwner {
                        AgentAvatarBadge(source: item.source, size: 22)
                    }
                    Text(store.displayName(for: item.source))
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if !timeInfo.label.isEmpty {
                        Text(timeInfo.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .help(timeInfo.tooltip)
                    }

                    if !isPending {
                        Button {
                            let preview = String(bodyText.prefix(70))
                            store.replyTarget = ReplyDraft(
                                id: item.id,
                                senderName: store.displayName(for: item.source),
                                preview: preview
                            )
                        } label: {
                            Text("↩ 답글")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(SnappyPressButtonStyle(scale: 0.92))
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 6) {
                    if let q = item.reply_quote, let qText = q.text, !qText.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("↩ \(q.name ?? "이전 메시지")에게 답글")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            Text(qText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }

                    let codeArtifacts = store.codeArtifacts(for: item)
                    let cleanedText = store.cleanedText(for: item, rawBody: bodyText)
                    let hidePlaceholder = (cleanedText == "(첨부 파일)" && !(item.attachments ?? []).isEmpty)
                    if !hidePlaceholder && !cleanedText.isEmpty {
                        let contentParts = MessageRenderCache.parts(for: cleanedText)
                        ForEach(contentParts) { part in
                            switch part.kind {
                            case .codeBlock(let lang, let code):
                                CodeCardView(lang: lang, code: code)
                                    .environmentObject(store)
                            case .table(let tableData):
                                MarkdownTableView(table: tableData)
                            case .prose(let segments):
                                ForEach(segments) { seg in
                                    if seg.isEquation {
                                        EquationBlockView(latex: seg.rawLatex)
                                    } else {
                                        Text(seg.highlighted)
                                            .font(.system(size: 14))
                                            .foregroundStyle(isPending ? .secondary : .primary)
                                            .italic(isPending)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    } else if cleanedText.isEmpty && !codeArtifacts.isEmpty {
                        Text("시각화 결과물을 생성했습니다. 오른쪽 패널에서 확인하세요.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }

                    if !isOwner && !isPending && (item.source == "claude" || item.source == "antigravity") {
                        BridgeActionRowView(agentSource: item.source, cleanedText: cleanedText)
                    }

                    if !codeArtifacts.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(codeArtifacts) { art in
                                HStack(spacing: 6) {
                                    Button {
                                        store.selectArtifact(art)
                                    } label: {
                                        Label("미리보기 · \(art.filename)", systemImage: art.iconName)
                                            .font(.caption.bold())
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        store.downloadArtifact(art)
                                    } label: {
                                        Image(systemName: "arrow.down.circle.fill")
                                            .font(.system(size: 15))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("파일 다운로드")
                                }
                            }
                        }
                    }

                    if let files = item.attachments, !files.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(files) { att in
                                let attArt = store.attachmentArtifact(itemID: item.id, attachmentID: att.id)
                                if att.kind == "image", let path = att.url {
                                    AuthenticatedImageView(urlPath: path)
                                        .onTapGesture {
                                            if let attArt { store.selectArtifact(attArt) }
                                        }
                                } else if attArt?.kind == .video || attArt?.kind == .audio || att.kind == "video" || att.kind == "audio" {
                                    InlineMediaPreviewView(
                                        attachment: att,
                                        artifact: attArt,
                                        isAudio: (attArt?.kind == .audio || att.kind == "audio")
                                    )
                                    .environmentObject(store)
                                } else {
                                    HStack(spacing: 6) {
                                        Button {
                                            if let attArt {
                                                store.selectArtifact(attArt)
                                            } else if let path = att.url, let url = store.attachmentFullURL(path) {
                                                NSWorkspace.shared.open(url)
                                            }
                                        } label: {
                                            Label(att.filename ?? "첨부 파일", systemImage: "doc")
                                                .font(.caption.bold())
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(Color.primary.opacity(0.07), in: Capsule())
                                        }
                                        .buttonStyle(.plain)

                                        if let attArt {
                                            Button {
                                                store.downloadArtifact(attArt)
                                            } label: {
                                                Image(systemName: "arrow.down.circle.fill")
                                                    .font(.system(size: 15))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                            .help("파일 다운로드")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, isOwner ? 13 : 13)
                .padding(.vertical, isOwner ? 9 : 10)
                .background {
                    // 그림자는 말풍선 모양에만 건다. 글자까지 포함한 뷰 전체에 걸면 말풍선마다 화면 밖 렌더가 한 번 더 돌아
                    // 패널을 여닫거나 스크롤할 때 메시지 수만큼 버벅인다.
                    let accent = store.themePreset.accentColor(colorScheme)
                    if isOwner {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        accent.opacity(colorScheme == .dark ? 0.28 : 0.18),
                                        accent.opacity(colorScheme == .dark ? 0.18 : 0.12),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .shadow(color: accent.opacity(colorScheme == .dark ? 0.20 : 0.11), radius: 8, x: 0, y: 2.5)
                    } else {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.92 : 0.96))
                            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.26 : 0.055), radius: 7, x: 0, y: 2.5)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: isOwner
                                    ? [
                                        Color.white.opacity(colorScheme == .dark ? 0.28 : 0.72),
                                        store.themePreset.accentColor(colorScheme).opacity(0.34),
                                    ]
                                    : [
                                        Color.white.opacity(colorScheme == .dark ? 0.16 : 0.92),
                                        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08),
                                    ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                )
                .padding(.leading, isOwner ? 0 : 28)
            }
            .frame(maxWidth: isOwner ? 580 : agentBubbleMaxWidth, alignment: isOwner ? .trailing : .leading)

            if !isOwner { Spacer(minLength: 24) }
        }
        .padding(.vertical, 3)
    }
}

struct ConclusionCardView: View {
    let item: ChatItem
    let conclusion: ConclusionData

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("결론 카드 · \(OfficeCatalog.displayName(for: item.source))")
                    .font(.headline)
                Spacer()
                Text(TimeHelper.fullTime(item.created_at))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let decided = conclusion.decided, !decided.isEmpty {
                Text("결정: \(decided.joined(separator: " / "))").font(.callout)
            }
            if let held = conclusion.held, !held.isEmpty {
                Text("보류: \(held.joined(separator: " / "))").font(.callout).foregroundStyle(.secondary)
            }
            if let owners = conclusion.owners?.values, !owners.isEmpty {
                Text("담당: \(owners.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
            }
            if let appr = conclusion.approval_needed, appr.needed {
                Text("대표님 승인 필요: \(appr.text ?? "확인 필요")")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
        .padding(.vertical, 4)
    }
}

struct SummaryCardView: View {
    let item: ChatItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("대화 요약")
                    .font(.headline)
                Spacer()
                Text(TimeHelper.fullTime(item.replied_at ?? item.created_at))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(item.reply ?? "요약을 준비하고 있어요…")
                .font(.callout)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 1))
        .padding(.vertical, 4)
    }
}

// MARK: - Settings Popover (Clean Native Checklist)

enum SettingsCategory: String, CaseIterable, Identifiable {
    case chat
    case skills
    case exec
    case notify
    case theme
    case invite
    case connect
    case app

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return "대화 · 참가 비서"
        case .skills: return "스킬 · MCP"
        case .exec: return "실행 권한 · 코드 연동"
        case .notify: return "답변 알림"
        case .theme: return "화면 테마"
        case .invite: return "가족 · 지인 초대"
        case .connect: return "비서 연결 · API 키"
        case .app: return "대화 기록 · 앱 관리"
        }
    }

    var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right.fill"
        case .skills: return "puzzlepiece.extension.fill"
        case .exec: return "bolt.fill"
        case .notify: return "bell.badge.fill"
        case .theme: return "paintbrush.fill"
        case .invite: return "person.2.fill"
        case .connect: return "key.fill"
        case .app: return "wrench.and.screwdriver.fill"
        }
    }
}

struct SettingsPopoverView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.dismiss) var dismiss
    @Environment(\.colorScheme) private var colorScheme
    var onClose: (() -> Void)? = nil

    private func closeSettings() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }
    @State private var activeCategory: SettingsCategory = .chat
    @State private var hoveredCategory: SettingsCategory? = nil
    @Namespace private var settingsNavNS
    @Namespace private var execModeNS
    @Namespace private var notifyModeNS

    private let twoColumns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]

    private var visibleCategories: [SettingsCategory] {
        SettingsCategory.allCases.filter { cat in
            if cat == .invite { return store.isAdminAccount }
            return true
        }
    }

    private func summaryText(for cat: SettingsCategory) -> String {
        switch cat {
        case .chat:
            if store.chatMode == .oneOnOne { return "1:1 대화" }
            let mode = (store.discussionMode == .round) ? "순서" : "자유"
            return "회의 · \(store.selectedParticipants.count)명 · \(mode)"
        case .skills:
            return store.installedSkills.isEmpty ? "GitHub 스킬 설치" : "\(store.enabledSkillsCount)개 활성"
        case .exec:
            let code = store.bridgeWorkMode ? "즉시" : "승인"
            return "\(store.localExecMode.displayName) · 코드 \(code)"
        case .notify:
            return store.notifyMode.displayName
        case .theme:
            return store.themePreset.displayName
        case .invite:
            return "\(store.invitedRooms.count)개 방 · 관리자"
        case .connect:
            return "로그인 · 방 키"
        case .app:
            return "v\(store.currentAppVersion)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("설정")
                    .font(.headline)
                Text("항목에 커서를 올리거나 클릭하세요")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("닫기") { closeSettings() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            Divider()

            HStack(spacing: 0) {
                // 왼쪽 콤팩트 카테고리 목록 (호버 또는 클릭 시 메인과 동일한 스프링 필 이동)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(visibleCategories) { cat in
                        let selected = (activeCategory == cat)
                        let hovered = (hoveredCategory == cat)
                        Button {
                            withAnimation(OfficeMotion.snappy) {
                                activeCategory = cat
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: cat.systemImage)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                    .scaleEffect(selected ? 1.08 : (hovered ? 1.04 : 1.0))
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(cat.title)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.86)
                                    Text(summaryText(for: cat))
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.86)
                                }
                                Spacer(minLength: 2)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(hovered ? 0.85 : 0.55))
                                    .offset(x: selected ? 3 : (hovered ? 1.5 : 0))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 9)
                                        .fill(Color.accentColor.opacity(0.14))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9)
                                                .strokeBorder(Color.accentColor.opacity(0.42), lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "activeSettingsCat", in: settingsNavNS)
                                } else if hovered {
                                    RoundedRectangle(cornerRadius: 9)
                                        .fill(Color.primary.opacity(0.05))
                                }
                            }
                            .contentShape(Rectangle())
                            .animation(OfficeMotion.snappy, value: selected)
                            .animation(OfficeMotion.fast, value: hovered)
                        }
                        .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
                        .onHover { hovering in
                            withAnimation(OfficeMotion.fast) {
                                hoveredCategory = hovering ? cat : (hoveredCategory == cat ? nil : hoveredCategory)
                            }
                            if hovering && activeCategory != cat {
                                withAnimation(OfficeMotion.snappy) {
                                    activeCategory = cat
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(width: 218)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.025))

                Divider()

                // 오른쪽 세부 설정 패널 (메인 피드와 동일한 스프링 슬라이드 + 페이드 전환)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 7) {
                            Image(systemName: activeCategory.systemImage)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(activeCategory.title)
                                .font(.system(size: 13.5, weight: .bold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.88)
                        }
                        Divider()

                        switch activeCategory {
                        case .chat:
                            chatSettingsPane
                        case .skills:
                            SkillsStorePaneView()
                                .environmentObject(store)
                        case .exec:
                            execSettingsPane
                        case .notify:
                            notifySettingsPane
                        case .theme:
                            themeSettingsPane
                        case .invite:
                            FamilyInviteSectionView()
                                .environmentObject(store)
                        case .connect:
                            connectSettingsPane
                        case .app:
                            appSettingsPane
                        }
                    }
                    .id(activeCategory)
                    .transition(
                        .asymmetric(
                            insertion: .opacity
                                .combined(with: .offset(x: 10, y: 3))
                                .combined(with: .scale(scale: 0.985, anchor: .topLeading)),
                            removal: .opacity
                        )
                    )
                    .padding(16)
                }
                .animation(OfficeMotion.snappy, value: activeCategory)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 664, height: 480)
        .onAppear {
            Task {
                await store.loadAdminInvitedRooms()
                await store.loadRoomSkills()
            }
        }
    }

    @ViewBuilder
    private var chatSettingsPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("내 닉네임 (비서 호칭)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField(
                    store.ownerDefaultName.isEmpty ? "기본: 구글 아이디" : "기본: \(store.ownerDefaultName)",
                    text: $store.ownerNicknameDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .onSubmit {
                    Task { await store.saveOwnerNickname(store.ownerNicknameDraft) }
                }
                Button("저장") {
                    Task { await store.saveOwnerNickname(store.ownerNicknameDraft) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isSavingNickname)
                Button("기본값") {
                    store.ownerNicknameDraft = ""
                    Task { await store.saveOwnerNickname("") }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isSavingNickname)
                .help("구글 아이디 기본 호칭으로 초기화")
            }
            Text("현재 비서 호칭: \(store.formattedOwnerCallName) · 닉네임을 변경하면 다음 답변부터 즉시 새 호칭으로 부릅니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Divider()

        VStack(alignment: .leading, spacing: 6) {
            Text("대화 방식")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            LazyVGrid(columns: twoColumns, spacing: 6) {
                radioRow(title: "🤝 전체 회의", selected: store.chatMode == .meeting) {
                    withAnimation(OfficeMotion.snappy) {
                        store.chatMode = .meeting
                    }
                }
                radioRow(title: "1:1 대화", selected: store.chatMode == .oneOnOne) {
                    withAnimation(OfficeMotion.snappy) {
                        store.chatMode = .oneOnOne
                    }
                }
            }
        }

        Group {
            if store.chatMode == .meeting {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("참가 비서")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: twoColumns, spacing: 6) {
                            ForEach(OfficeCatalog.coreAgents) { agent in
                                checkRow(title: agent.displayName, checked: store.selectedParticipants.contains(agent.id)) {
                                    withAnimation(OfficeMotion.fast) {
                                        toggleParticipant(agent.id)
                                    }
                                }
                            }
                        }
                        DisclosureGroup("다른 비서 더 보기 (6명)", isExpanded: $store.showExtraParticipants.animation(OfficeMotion.snappy)) {
                            LazyVGrid(columns: twoColumns, spacing: 6) {
                                ForEach(OfficeCatalog.extraAgents) { agent in
                                    checkRow(title: agent.displayName, checked: store.selectedParticipants.contains(agent.id)) {
                                        withAnimation(OfficeMotion.fast) {
                                            toggleParticipant(agent.id)
                                        }
                                    }
                                }
                            }
                            .padding(.top, 6)
                        }
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("토론 방식")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: twoColumns, spacing: 6) {
                            radioRow(title: "자유 토론", selected: store.discussionMode == .free) {
                                withAnimation(OfficeMotion.fast) {
                                    store.discussionMode = .free
                                }
                            }
                            radioRow(title: "순서제", selected: store.discussionMode == .round) {
                                withAnimation(OfficeMotion.fast) {
                                    store.discussionMode = .round
                                }
                            }
                        }
                    }

                    if store.activeMeeting != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("진행 중 회의")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            Button("회의 종료", role: .destructive) {
                                closeSettings()
                                Task { await store.endMeeting() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1:1 대상 비서")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: twoColumns, spacing: 6) {
                        ForEach(OfficeCatalog.coreAgents) { agent in
                            radioRow(title: agent.displayName, selected: store.oneOnOneTarget == agent.id) {
                                withAnimation(OfficeMotion.fast) {
                                    store.oneOnOneTarget = agent.id
                                }
                            }
                        }
                    }
                    DisclosureGroup("다른 비서 더 보기 (6명)", isExpanded: $store.showExtraOneOnOne.animation(OfficeMotion.snappy)) {
                        LazyVGrid(columns: twoColumns, spacing: 6) {
                            ForEach(OfficeCatalog.extraAgents) { agent in
                                radioRow(title: agent.displayName, selected: store.oneOnOneTarget == agent.id) {
                                    withAnimation(OfficeMotion.fast) {
                                        store.oneOnOneTarget = agent.id
                                    }
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(OfficeMotion.snappy, value: store.chatMode)
    }

    @ViewBuilder
    private var execSettingsPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("로컬 실행 권한 (영상·파일 편집)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(LocalExecMode.allCases) { mode in
                    let selected = (store.localExecMode == mode)
                    Button {
                        withAnimation(OfficeMotion.snappy) {
                            store.setLocalExecMode(mode)
                        }
                    } label: {
                        Text(mode.displayName)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.accentColor.opacity(0.16))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.accentColor.opacity(0.52), lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "execModePill", in: execModeNS)
                                } else {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.primary.opacity(0.04))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                        )
                                }
                            }
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
                }
            }
            Text(store.localExecMode.caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .id(store.localExecMode)
                .transition(.opacity)
                .animation(OfficeMotion.fast, value: store.localExecMode)
        }

        Divider()

        VStack(alignment: .leading, spacing: 8) {
            Text("로컬 코드 연동 (모든 비서 공통)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            LazyVGrid(columns: twoColumns, spacing: 6) {
                radioRow(title: "승인 후 작업", selected: !store.bridgeWorkMode) {
                    withAnimation(OfficeMotion.fast) {
                        store.setBridgeWorkMode(false)
                    }
                }
                radioRow(title: "[작업] 즉시", selected: store.bridgeWorkMode) {
                    withAnimation(OfficeMotion.fast) {
                        store.setBridgeWorkMode(true)
                    }
                }
            }
            HStack(spacing: 6) {
                Menu {
                    if store.localRepos.isEmpty {
                        Text("감지된 로컬 git 저장소 없음")
                    } else {
                        ForEach(store.localRepos, id: \.self) { repo in
                            Button {
                                store.bridgeSelectedRepo = repo
                            } label: {
                                if repo == store.bridgeSelectedRepo {
                                    Label(repo, systemImage: "checkmark")
                                } else {
                                    Text(repo)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("저장소 목록 새로고침") {
                        store.refreshLocalBridgeState(force: true)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                        Text(store.bridgeSelectedRepo.isEmpty ? "저장소 선택" : store.bridgeSelectedRepo)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
                .menuStyle(.borderlessButton)

                Spacer(minLength: 0)

                Button("입력창에 넣기") {
                    store.applyCodeBridgePrefix()
                    closeSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Text("어느 비서와 대화하든 적용됩니다. 기본은 승인 후 작업이며 필요할 때 먼저 승인을 요청합니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var notifySettingsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("알림 받을 범위")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(NotifyMode.allCases) { m in
                    let selected = (store.notifyMode == m)
                    Button {
                        withAnimation(OfficeMotion.snappy) {
                            store.setNotifyMode(m)
                        }
                    } label: {
                        Text(m.displayName)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.accentColor.opacity(0.16))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.accentColor.opacity(0.52), lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "notifyModePill", in: notifyModeNS)
                                } else {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.primary.opacity(0.04))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                        )
                                }
                            }
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
                }
            }
            Button("테스트 알림 보내기") {
                store.sendTestNotification()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private var themeSettingsPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(OfficeThemePreset.allCases) { preset in
                let selected = (store.themePreset == preset)
                let swatch = preset.accentColor(colorScheme)
                Button {
                    withAnimation(OfficeMotion.snappy) {
                        store.setThemePreset(preset)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(swatch)
                            .frame(width: 10, height: 10)
                            .scaleEffect(selected ? 1.18 : 1.0)
                        Text(preset.displayName)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(swatch)
                                .transition(.scale(scale: 0.55).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(selected ? swatch.opacity(0.15) : Color.primary.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(selected ? swatch.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 1)
                    )
                    .animation(OfficeMotion.snappy, value: selected)
                }
                .buttonStyle(SnappyPressButtonStyle(scale: 0.97))
            }
        }
    }

    @ViewBuilder
    private var connectSettingsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                closeSettings()
                store.openAgentConnect(for: store.connectAgentID)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.key.fill")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("비서별 로그인 · API 키 연결 설정")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                        Text("계정 로그인(CLI) · API 키 · 릴레이 지침 선택")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.accentColor.opacity(0.26), lineWidth: 1)
                )
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.98))

            Divider()

            HStack {
                Text("방 API 키")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("API 키 변경") {
                    closeSettings()
                    store.needsAPIKey = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var appSettingsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("대화 기록")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("요약하기") {
                    closeSettings()
                    Task { await store.requestSummary() }
                }
                .buttonStyle(.bordered)
                Button("화면 비우기", role: .destructive) {
                    closeSettings()
                    Task { await store.clearScreen() }
                }
                .buttonStyle(.bordered)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text("앱 버전 v\(store.currentAppVersion)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(store.isCheckingUpdate ? "확인 중..." : "업데이트 확인") {
                        Task { await store.checkForAppUpdate(manual: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isCheckingUpdate || store.isUpdatingApp || store.isRollingBackApp)
                }
                if store.canRollbackToPreviousVersion, let meta = store.rollbackBackupMeta {
                    Button {
                        closeSettings()
                        store.requestManualRollback()
                    } label: {
                        Label("이전 버전(v\(meta.previous_version)) 롤백", systemImage: "arrow.uturn.backward.circle")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isUpdatingApp || store.isRollingBackApp)
                    .help("업데이트 후 문제가 있을 때 바로 이전 정상 버전으로 되돌립니다.")
                }
            }

            if store.canBuildFromLocalRepo {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("앱 빌드 · Oracle 배포 (관리자 맥)")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("변경 메모 (선택)", text: $store.buildNotesDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .onSubmit {
                                closeSettings()
                                store.launchTerminalBuildAndPublish()
                            }
                        Button {
                            closeSettings()
                            store.launchTerminalBuildAndPublish()
                        } label: {
                            Label("빌드 · 배포", systemImage: "terminal.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Text("터미널에서 최신 코드를 받아 맥 앱을 빌드하고 Oracle에 올려 모든 맥에 업데이트 알림을 보냅니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func toggleParticipant(_ id: String) {
        store.toggleParticipant(id)
    }

    private func checkRow(title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(
                        LinearGradient(
                            colors: checked
                                ? [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0.09)]
                                : [Color.white.opacity(0.08), Color.primary.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(
                        LinearGradient(
                            colors: checked
                                ? [Color.accentColor.opacity(0.62), Color.accentColor.opacity(0.30)]
                                : [Color.white.opacity(0.28), Color.primary.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .animation(OfficeMotion.fast, value: checked)
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
    }

    private func radioRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(
                        LinearGradient(
                            colors: selected
                                ? [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0.09)]
                                : [Color.white.opacity(0.08), Color.primary.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(
                        LinearGradient(
                            colors: selected
                                ? [Color.accentColor.opacity(0.62), Color.accentColor.opacity(0.30)]
                                : [Color.white.opacity(0.28), Color.primary.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .animation(OfficeMotion.fast, value: selected)
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
    }
}

// MARK: - Agendas Popover

struct AgendasPopoverView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("안건 목록")
                .font(.headline)

            if store.agendas.isEmpty {
                Text("등록된 안건이 없습니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.agendas) { ag in
                            HStack(spacing: 8) {
                                Button {
                                    Task { await store.cycleAgendaStatus(ag) }
                                } label: {
                                    Text(statusLabel(ag.status))
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(statusColor(ag.status).opacity(0.15), in: Capsule())
                                        .foregroundStyle(statusColor(ag.status))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    store.selectedAgendaID = (store.selectedAgendaID == ag.id) ? nil : ag.id
                                } label: {
                                    Text(ag.title)
                                        .font(.callout)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .foregroundStyle(store.selectedAgendaID == ag.id ? Color.accentColor : .primary)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    Task { await store.deleteAgenda(ag) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            Divider()

            HStack(spacing: 6) {
                TextField("새 안건 제목…", text: $store.newAgendaTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await store.addAgenda() } }
                Button("추가") { Task { await store.addAgenda() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.newAgendaTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func statusLabel(_ raw: String) -> String {
        switch raw {
        case "active": return "진행"
        case "done": return "완료"
        default: return "대기"
        }
    }

    private func statusColor(_ raw: String) -> Color {
        switch raw {
        case "active": return .blue
        case "done": return .green
        default: return .secondary
        }
    }
}

// MARK: - Session Sidebar View

struct SessionSidebarView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("세션")
                    .font(.system(size: 13, weight: .bold))
                Spacer()
                Button {
                    Task { await store.createSession() }
                } label: {
                    Label("새 세션", systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("새 대화 세션 만들기")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(store.themePreset.chromeBackground(colorScheme))

            Divider()

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(store.sessions) { sess in
                        sessionRow(sess)
                    }
                }
                .padding(8)
            }
        }
        .background(store.themePreset.sidebarBackground(colorScheme))
    }

    private func sessionRow(_ sess: ChatSession) -> some View {
        let isSelected = (sess.id == store.currentSessionID)
        let count = sess.message_count ?? 0
        return HStack(spacing: 6) {
            Button {
                store.selectSession(sess.id)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sess.title)
                        .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    Text("메시지 \(count)건")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.97))

            Button {
                store.beginRenameSession(sess)
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.88))
            .help("세션 이름 변경")

            Button {
                store.requestDeleteSession(sess)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.88))
            .help(store.sessions.count <= 1 ? "세션 비우기 · 초기화" : "세션 삭제")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .animation(OfficeMotion.fast, value: isSelected)
        .contextMenu {
            Button("이름 변경") {
                store.beginRenameSession(sess)
            }
            Button(store.sessions.count <= 1 ? "세션 초기화 (대화 비우기)" : "세션 삭제", role: .destructive) {
                store.requestDeleteSession(sess)
            }
        }
    }
}

private struct PaneResizeHandle: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let direction: CGFloat // +1 for left sidebar, -1 for right sidebar
    @State private var dragStartWidth: CGFloat? = nil
    @State private var isHovering: Bool = false

    var body: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(isHovering ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.10))
                .frame(width: isHovering ? 2 : 1)
                .animation(OfficeMotion.fast, value: isHovering)
        }
        .frame(width: 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = width
                    }
                    let base = dragStartWidth ?? width
                    let proposed = base + value.translation.width * direction
                    width = min(range.upperBound, max(range.lowerBound, proposed))
                }
                .onEnded { _ in
                    dragStartWidth = nil
                }
        )
    }
}

// MARK: - Main Room View

struct ContentView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var sessionsWidth: CGFloat = 225
    @State private var workspaceWidth: CGFloat = 440
    @State private var showModelPopover: Bool = false
    @State private var showCodingPopover: Bool = false
    @State private var windowWidth: CGFloat = 0
    /// 창 가장자리를 끄는 중이면 windowWidth를 매 프레임 바꾸지 않는다. 바꿀 때마다 화면 전체를 다시 그려서 버벅인다.
    @State private var isWindowLiveResizing: Bool = false

    /// 사이드바가 다 열리고 닫힌 뒤의 대화 칸 폭. 스프링 중간값이 아니라 끝값이라 토글할 때 한 번만 바뀐다.
    /// 말풍선 폭을 이 값으로 미리 맞춰 두면 사이드바가 움직이는 동안 글자를 다시 줄바꿈하지 않는다.
    private var targetChatWidth: CGFloat {
        guard windowWidth > 0 else { return 0 }
        var w = windowWidth
        if store.showSessions { w -= sessionsWidth + 6 }
        if store.showWorkspace { w -= workspaceWidth + 6 }
        return max(380, w)
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                if store.showSessions {
                    HStack(spacing: 0) {
                        SessionSidebarView()
                            .environmentObject(store)
                            .frame(width: sessionsWidth)
                            .frame(maxHeight: .infinity)
                        PaneResizeHandle(width: $sessionsWidth, range: 190...320, direction: 1)
                    }
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    .zIndex(1)
                }
                chatPane
                    .environment(\.feedTargetWidth, targetChatWidth)
                    .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
                if store.showWorkspace {
                    HStack(spacing: 0) {
                        PaneResizeHandle(width: $workspaceWidth, range: 320...720, direction: -1)
                        WorkspacePanelView()
                            .environmentObject(store)
                            .frame(width: workspaceWidth)
                            .frame(maxHeight: .infinity)
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(1)
                }
            }
            .clipped()
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { windowWidth = geo.size.width }
                        .onChange(of: geo.size.width) { _, w in
                            if !isWindowLiveResizing { windowWidth = w }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { _ in
                            isWindowLiveResizing = true
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { _ in
                            isWindowLiveResizing = false
                            windowWidth = geo.size.width
                        }
                }
            )
            .animation(OfficeMotion.sidebar, value: store.showSessions)
            .animation(OfficeMotion.sidebar, value: store.showWorkspace)

            // 모델 / 코딩 팝오버 외부 클릭 시 부드러운 스프링 닫기
            if showModelPopover || showCodingPopover {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(OfficeMotion.snappy) {
                            showModelPopover = false
                            showCodingPopover = false
                        }
                    }
                    .zIndex(20)
            }

            // 모델 버튼 바로 왼쪽 바깥(세션 사이드바 쪽)으로 부드럽게 열리는 모델 팝오버
            if showModelPopover {
                let leftChatEdge: CGFloat = store.showSessions ? (sessionsWidth + 6) : 0
                let modelLeading: CGFloat = store.showSessions ? max(10, leftChatEdge - 236 + 6) : 14
                let modelBottom: CGFloat = store.showSessions ? 58 : 96
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        modelPopoverCard
                            .padding(.leading, modelLeading)
                            .padding(.bottom, modelBottom)
                        Spacer(minLength: 0)
                    }
                }
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .scale(scale: 0.90, anchor: store.showSessions ? .bottomTrailing : .bottomLeading))
                            .combined(with: .offset(x: store.showSessions ? 12 : 0, y: 6)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.94, anchor: store.showSessions ? .bottomTrailing : .bottomLeading))
                            .combined(with: .offset(x: store.showSessions ? 8 : 0, y: 4))
                    )
                )
                .zIndex(25)
            }

            // 코딩 버튼 바로 오른쪽 바깥(워크스페이스 쪽)으로 부드럽게 열리는 코딩 팝오버
            if showCodingPopover {
                let rightChatInset: CGFloat = store.showWorkspace ? (workspaceWidth + 6) : 0
                let codingTrailing: CGFloat = store.showWorkspace ? max(10, rightChatInset - 276 + 6) : 14
                let codingBottom: CGFloat = store.showWorkspace ? 58 : 96
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        Spacer(minLength: 0)
                        codingPopoverCard
                            .padding(.trailing, codingTrailing)
                            .padding(.bottom, codingBottom)
                    }
                }
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .scale(scale: 0.90, anchor: store.showWorkspace ? .bottomLeading : .bottomTrailing))
                            .combined(with: .offset(x: store.showWorkspace ? -12 : 0, y: 6)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.94, anchor: store.showWorkspace ? .bottomLeading : .bottomTrailing))
                            .combined(with: .offset(x: store.showWorkspace ? -8 : 0, y: 4))
                    )
                )
                .zIndex(25)
            }

            // 설정창: 고불투명 Liquid Glass + 열기/닫기 스프링 애니메이션 모달
            if store.showSettings {
                Color.black.opacity(colorScheme == .dark ? 0.42 : 0.22)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(OfficeMotion.snappy) {
                            store.showSettings = false
                        }
                    }
                    .transition(.opacity)
                    .zIndex(40)

                SettingsPopoverView(onClose: {
                    withAnimation(OfficeMotion.snappy) {
                        store.showSettings = false
                    }
                })
                .environmentObject(store)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.96 : 0.98))
                )
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.20 : 0.92),
                                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.12),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.52 : 0.20), radius: 30, x: 0, y: 14)
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .scale(scale: 0.92))
                            .combined(with: .offset(y: -14)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.95))
                            .combined(with: .offset(y: -8))
                    )
                )
                .zIndex(45)
            }
        }
        .animation(OfficeMotion.snappy, value: showModelPopover)
        .animation(OfficeMotion.snappy, value: showCodingPopover)
        .animation(OfficeMotion.snappy, value: store.showSettings)
        .onExitCommand {
            withAnimation(OfficeMotion.snappy) {
                if store.showSettings {
                    store.showSettings = false
                } else if showModelPopover || showCodingPopover {
                    showModelPopover = false
                    showCodingPopover = false
                }
            }
        }
        .navigationTitle("AI 비서실")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    withAnimation(OfficeMotion.sidebar) {
                        store.showSessions.toggle()
                    }
                } label: {
                    Label("세션", systemImage: "sidebar.left")
                }
                .help("왼쪽 세션 관리 목록 열기/닫기")
                Button {
                    store.showAgendas.toggle()
                } label: {
                    Label("안건", systemImage: "list.bullet.rectangle")
                }
                .popover(isPresented: $store.showAgendas, arrowEdge: .bottom) {
                    AgendasPopoverView().environmentObject(store)
                }
                .help("안건 목록")

                Button {
                    Task { await store.triggerInstantPoll() }
                } label: {
                    Label("즉시 확인", systemImage: store.isPollingNow ? "arrow.triangle.2.circlepath.circle.fill" : "bolt.fill")
                }
                .disabled(store.isPollingNow)
                .help("Antigravity · Claude · Gemini 대기 호출 즉시 확인")

                Button {
                    Task { await store.runDailyArchive() }
                } label: {
                    Label("일일 저장", systemImage: "tray.and.arrow.down")
                }
                .disabled(store.isArchiving)
                .help("오늘 대화 Vault · Google Drive 저장")

                Button {
                    withAnimation(OfficeMotion.snappy) {
                        showModelPopover = false
                        showCodingPopover = false
                        store.showSettings.toggle()
                    }
                } label: {
                    Label("설정", systemImage: "gearshape")
                }
                .help("회의 설정")

                Button {
                    withAnimation(OfficeMotion.sidebar) {
                        store.showWorkspace.toggle()
                    }
                } label: {
                    Label("워크스페이스", systemImage: "sidebar.right")
                }
                .help("오른쪽 시각화 · 파일 미리보기 패널 열기/닫기")
            }
        }
        .sheet(isPresented: $store.showDeleteSessionConfirm) {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.sessions.count <= 1 ? "세션 초기화" : "세션 삭제")
                    .font(.headline)
                Text(
                    store.sessions.count <= 1
                        ? "마지막 남은 세션('\(store.deleteSessionTarget?.title ?? "기본 회의실")')의 화면 대화를 비우고 새로 시작할까요?"
                        : "'\(store.deleteSessionTarget?.title ?? "")' 세션을 목록에서 삭제할까요?"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("취소") {
                        store.showDeleteSessionConfirm = false
                        store.deleteSessionTarget = nil
                    }
                    Button(store.sessions.count <= 1 ? "초기화" : "삭제", role: .destructive) {
                        Task { await store.confirmDeleteSession() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .sheet(isPresented: $store.showRenameSession) {
            VStack(alignment: .leading, spacing: 12) {
                Text("세션 이름 변경")
                    .font(.headline)
                TextField("세션 이름 입력", text: $store.renameSessionTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await store.commitRenameSession() } }
                HStack {
                    Spacer()
                    Button("취소") { store.showRenameSession = false }
                    Button("저장") { Task { await store.commitRenameSession() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.renameSessionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .sheet(isPresented: $store.showNewProjectSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("✨ 새 로컬 프로젝트 만들기")
                    .font(.headline)
                Text("영문·숫자·-·_로 이름을 입력하면 지시 후 승인 시 로컬 git 저장소가 자동 생성됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("예: my-memo-app", text: $store.newProjectNameInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { store.commitNewProjectSelection() }
                if !store.newProjectNameError.isEmpty {
                    Text(store.newProjectNameError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("취소") {
                        store.newProjectNameError = ""
                        store.showNewProjectSheet = false
                    }
                    Button("선택") { store.commitNewProjectSelection() }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.newProjectNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 360)
        }
        .sheet(isPresented: $store.needsAPIKey) {
            VStack(alignment: .leading, spacing: 12) {
                Text("AI 비서실 공유 키 입력")
                    .font(.headline)
                Text("입력한 키는 이 맥북의 ~/.config/ai-office/api_key (권한 600)에만 안전하게 저장됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("X-API-Key 붙여넣기", text: $store.apiKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { store.saveAPIKey(store.apiKeyInput) }
                HStack {
                    Spacer()
                    Button("취소") { store.needsAPIKey = false }
                    Button("저장") { store.saveAPIKey(store.apiKeyInput) }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
        .sheet(isPresented: $store.showAgentConnectSheet) {
            AgentConnectionSheet()
                .environmentObject(store)
        }
        .alert(store.rollbackPromptTitle, isPresented: $store.showRollbackPrompt) {
            Button("이전 버전으로 롤백", role: .destructive) {
                Task { await store.performRollbackToPreviousVersion() }
            }
            Button("현재 버전 유지", role: .cancel) {
                store.keepCurrentVersionAfterRollbackPrompt()
            }
        } message: {
            Text(store.rollbackPromptMessage)
        }
        .onAppear { store.startPolling() }
        .onDisappear { store.stopPolling() }
    }

    private var chatPane: some View {
        VStack(spacing: 0) {
            if let err = store.errorMessage, !err.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .lineLimit(2)
                    Spacer()
                    Button("닫기") { store.errorMessage = nil }
                        .buttonStyle(.plain)
                        .font(.caption.bold())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.12))
            }

            AppUpdateBannerView()
                .environmentObject(store)

            FeedScrollSectionView()
                .environmentObject(store)

            Divider()

            // Reply Quote Preview
            if let reply = store.replyTarget {
                HStack(spacing: 8) {
                    Text("↩ \(reply.senderName): \(reply.preview)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        store.replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.04))
            }

            // Pending Attachments Bar
            if !store.pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.pendingAttachments) { att in
                            HStack(spacing: 4) {
                                Image(systemName: "doc.fill").font(.caption2)
                                Text(att.filename).font(.caption).lineLimit(1)
                                Button {
                                    store.pendingAttachments.removeAll { $0.id == att.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
            }

            if !store.statusBanner.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.green)
                    Text(store.statusBanner)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.green.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.green.opacity(0.28), lineWidth: 1)
                )
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 입력창 바로 위 간소화 1줄 툴바: [모델 >] + [Coding ON > 뮤즈 분업 > 저장소]
            HStack(alignment: .center, spacing: 6) {
                activeAgentsStrip
                Spacer(minLength: 6)
                codingToggleStrip
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .background(.bar)
            .onChange(of: !store.pendingItems.isEmpty || store.isSending) { _, busyNow in
                DockIconAnimator.shared.setBusy(busyNow)
            }
            .onDisappear {
                DockIconAnimator.shared.setBusy(false)
            }

            ComposerBarView(composer: store.composerState)
                .environmentObject(store)
        }
    }

    private var codingToggleStrip: some View {
        let repoDisp = store.bridgeRepoDisplayLabel
        return Button {
            withAnimation(OfficeMotion.snappy) {
                showModelPopover = false
                showCodingPopover.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(store.bridgeWorkMode ? Color.green : Color.secondary.opacity(0.55))
                    .frame(width: 6, height: 6)
                Text(store.bridgeWorkMode ? "Coding ON · \(repoDisp)" : "Coding")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 195, alignment: .leading)
                Image(systemName: showCodingPopover ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(store.bridgeWorkMode ? 0.85 : 0.6)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if store.bridgeWorkMode {
                    Capsule().fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.86)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else {
                    Capsule().fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.90 : 0.94))
                }
            }
            .overlay(
                Capsule().strokeBorder(
                    store.bridgeWorkMode
                        ? Color.white.opacity(0.32)
                        : Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12),
                    lineWidth: 1
                )
            )
            .foregroundStyle(store.bridgeWorkMode ? Color.white : Color.primary)
            .shadow(
                color: store.bridgeWorkMode
                    ? Color.accentColor.opacity(0.28)
                    : Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06),
                radius: 5,
                x: 0,
                y: 2
            )
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
        .fixedSize()
        .help("클릭해 코딩 ON/OFF · 담당 비서 · 저장소를 설정합니다")
    }

    private var codingPopoverCard: some View {
        VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("코딩 모드")
                            .font(.system(size: 12.5, weight: .bold))
                        Text(store.bridgeWorkMode ? "전송 시 코딩 모드로 자동 실행" : "꺼짐 · 일반 대화 모드")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { store.bridgeWorkMode },
                        set: { next in
                            withAnimation(OfficeMotion.fast) {
                                store.setBridgeWorkMode(next)
                            }
                            let curRepo = store.bridgeRepoDisplayLabel
                            store.showBanner(
                                next
                                    ? (store.bridgeTargetMode == .museTeam
                                        ? "🤝 코딩 분업 ON (\(curRepo)) — 뮤즈가 Claude·Antigravity 역할을 나눠 계획을 제안해요."
                                        : "💻 코딩 작업모드 ON (\(store.bridgeTargetMode.shortLabel) · \(curRepo))")
                                    : "코딩 작업모드 OFF — 일반 대화로 돌아왔어요."
                            )
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 5) {
                    Text("코딩 담당")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 5) {
                        ForEach(OfficeStore.CodingTargetMode.allCases) { target in
                            let sel = (store.bridgeTargetMode == target)
                            Button {
                                store.setBridgeTargetMode(target)
                                if !store.bridgeWorkMode {
                                    store.setBridgeWorkMode(true)
                                }
                                store.showBanner(
                                    target == .museTeam
                                        ? "🤝 코딩 담당: 뮤즈 분업 (\(store.bridgeRepoDisplayLabel))"
                                        : "💻 코딩 담당: \(target.shortLabel) (\(store.bridgeRepoDisplayLabel))"
                                )
                            } label: {
                                Text(target.shortLabel)
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(sel ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .strokeBorder(sel ? Color.accentColor.opacity(0.50) : Color.primary.opacity(0.10), lineWidth: 1)
                                    )
                                    .foregroundStyle(sel ? Color.accentColor : Color.primary)
                            }
                            .buttonStyle(SnappyPressButtonStyle(scale: 0.96, elevated: false))
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("대상 저장소")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("새로고침") {
                            store.refreshLocalBridgeState(force: true)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    }

                    ScrollView {
                        VStack(spacing: 2) {
                            if store.bridgeIsNewProject && !store.bridgeSelectedRepo.isEmpty {
                                HStack {
                                    Text(store.bridgeRepoDisplayLabel)
                                        .font(.system(size: 11.5, weight: .semibold))
                                    Spacer()
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .bold))
                                }
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                            }
                            if store.localRepos.isEmpty {
                                Text("감지된 로컬 git 저장소 없음")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                            } else {
                                ForEach(store.localRepos, id: \.self) { repo in
                                    let isSel = (!store.bridgeIsNewProject && store.bridgeSelectedRepo == repo)
                                    Button {
                                        store.selectExistingBridgeRepo(repo)
                                        if !store.bridgeWorkMode {
                                            store.setBridgeWorkMode(true)
                                        }
                                        withAnimation(OfficeMotion.snappy) {
                                            showCodingPopover = false
                                        }
                                    } label: {
                                        HStack {
                                            Text(repo)
                                                .font(.system(size: 11.5, weight: isSel ? .semibold : .medium))
                                                .lineLimit(1)
                                            Spacer()
                                            if isSel {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 10.5, weight: .bold))
                                            }
                                        }
                                        .foregroundStyle(isSel ? Color.accentColor : Color.primary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(isSel ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                        .contentShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 150)

                    Divider()

                    Button {
                        withAnimation(OfficeMotion.snappy) {
                            showCodingPopover = false
                        }
                        store.newProjectNameInput = store.bridgeIsNewProject ? store.bridgeSelectedRepo : ""
                        store.newProjectNameError = ""
                        store.showNewProjectSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("✨ + 새 프로젝트 만들기…")
                                .font(.system(size: 11.5, weight: .semibold))
                            Spacer()
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
                }
            }
        .padding(12)
        .frame(width: 276)
        .background(
            // 그림자는 카드 모양에만: 안에서 로고가 계속 움직여도 큰 그림자를 매 프레임 다시 그리지 않는다.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.96 : 0.98))
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.15), radius: 22, x: 0, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.20 : 0.92),
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.11),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
    }

    private var activeAgentsStrip: some View {
        let agents = store.activeDisplayAgents
        let pendingSources = Set(store.pendingItems.map { $0.source })
        let connectedAgents = agents.filter { store.isAgentConnected($0.id) || pendingSources.contains($0.id) }
        let anyBusy = !pendingSources.isEmpty
        let summaryDot: Color = anyBusy ? .orange : (!connectedAgents.isEmpty ? .green : .secondary.opacity(0.55))
        return Button {
            withAnimation(OfficeMotion.snappy) {
                showCodingPopover = false
                showModelPopover.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(summaryDot)
                    .frame(width: 6, height: 6)
                Text(connectedAgents.isEmpty ? "모델" : "모델 \(connectedAgents.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: showModelPopover ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(anyBusy ? Color.orange.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.90 : 0.94))
            )
            .overlay(
                Capsule()
                    .strokeBorder(anyBusy ? Color.orange.opacity(0.45) : Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 5, x: 0, y: 2)
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
        .fixedSize()
        .help("연결된 모델 목록 보기 · 클릭해 @멘션 또는 연결 설정")
    }

    private var modelPopoverCard: some View {
        let agents = store.activeDisplayAgents
        let pendingSources = Set(store.pendingItems.map { $0.source })
        let connectedAgents = agents.filter { store.isAgentConnected($0.id) || pendingSources.contains($0.id) }
        let offlineAgents = agents.filter { !store.isAgentConnected($0.id) && !pendingSources.contains($0.id) }
        return VStack(alignment: .leading, spacing: 4) {
                if !connectedAgents.isEmpty {
                    Text("연결된 모델")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                    ForEach(connectedAgents) { agent in
                        let isBusy = pendingSources.contains(agent.id)
                        Button {
                            withAnimation(OfficeMotion.snappy) {
                                showModelPopover = false
                            }
                            store.insertMention(for: agent.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    AgentAvatarBadge(source: agent.id, size: 22, isBusy: isBusy, alwaysAnimate: true)
                                    Circle()
                                        .fill(isBusy ? Color.orange : Color.green)
                                        .frame(width: 6, height: 6)
                                    Text(agent.displayName)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Spacer(minLength: 10)
                                    Text(isBusy ? "작업 중" : "@멘션")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(isBusy ? Color.orange : Color.secondary)
                                }
                                if let usage = store.modelUsageInfo(for: agent.id) {
                                    ModelUsageRow(info: usage)
                                        .padding(.leading, 36)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !offlineAgents.isEmpty {
                    if !connectedAgents.isEmpty {
                        Divider()
                            .padding(.vertical, 2)
                    }
                    Text("미연결 모델")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 2)
                    ForEach(offlineAgents) { agent in
                        Button {
                            withAnimation(OfficeMotion.snappy) {
                                showModelPopover = false
                            }
                            store.promptConnectAgent(agent.id)
                        } label: {
                            HStack(spacing: 8) {
                                AgentAvatarBadge(source: agent.id, size: 20, isBusy: false)
                                    .opacity(0.55)
                                Circle()
                                    .fill(Color.secondary.opacity(0.45))
                                    .frame(width: 6, height: 6)
                                Text(agent.displayName)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 10)
                                Text("연결")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if agents.isEmpty {
                    Text("표시할 모델이 없습니다")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            }
        .padding(10)
        .frame(width: 320)  // 사용량 줄("5시간 한도 · 약 4시간 9분 후 초기화  97% 남음")이 한 줄에 들어가게
        .background(
            // 그림자는 카드 모양에만: 안에서 로고가 계속 움직여도 큰 그림자를 매 프레임 다시 그리지 않는다.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.96 : 0.98))
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.15), radius: 22, x: 0, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.20 : 0.92),
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.11),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
    }


}

// MARK: - Right Workspace Panel (시각화 · 파일 미리보기 + 협업 보드)

struct WorkspacePanelView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $store.workspaceTab) {
                    ForEach(WorkspaceTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    withAnimation(OfficeMotion.sidebar) {
                        store.showWorkspace = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(SnappyPressButtonStyle(scale: 0.88))
                .help("오른쪽 패널 닫기")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(store.themePreset.chromeBackground(colorScheme))

            Divider()

            Group {
                if store.workspaceTab == .preview {
                    WorkspacePreviewTab()
                        .environmentObject(store)
                        .transition(.opacity)
                } else if store.workspaceTab == .files {
                    WorkspaceFilesListTab()
                        .environmentObject(store)
                        .transition(.opacity)
                } else {
                    WorkspaceBoardTab()
                        .environmentObject(store)
                        .transition(.opacity)
                }
            }
            .animation(OfficeMotion.fast, value: store.workspaceTab)
        }
        .background(store.themePreset.sidebarBackground(colorScheme))
    }
}

struct WorkspacePreviewTab: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        let list = store.artifacts
        let current = store.selectedArtifact
        return VStack(spacing: 0) {
            if list.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("시각화 · 파일 미리보기")
                        .font(.headline)
                    Text("비서에게 그래프·시각화·HTML·코드·문서 제작을 요청하거나 파일을 첨부하면 이곳에서 바로 미리보고 다운로드할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                    if !store.dismissedArtifactIDs.isEmpty {
                        Button("닫은 파일 다시 보기") {
                            store.dismissedArtifactIDs.removeAll()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                let recentTop3: [WorkspaceArtifact] = {
                    var top = Array(list.prefix(3))
                    if let cur = current, !top.contains(where: { $0.id == cur.id }) {
                        top = [cur] + Array(list.filter { $0.id != cur.id }.prefix(2))
                    }
                    return top
                }()
                HStack(spacing: 6) {
                    ForEach(recentTop3) { art in
                        let isSelected = (art.id == current?.id)
                        HStack(spacing: 4) {
                            Button {
                                store.selectArtifact(art)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: art.iconName)
                                        .font(.caption2)
                                    Text(art.filename)
                                        .font(.caption.bold())
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.dismissArtifact(art)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 15, height: 15)
                            }
                            .buttonStyle(.plain)
                            .help("\(art.filename) 탭에서 숨기기")
                        }
                        .padding(.leading, 10)
                        .padding(.trailing, 6)
                        .padding(.vertical, 5)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    }

                    Spacer(minLength: 4)

                    if list.count > 3 {
                        Button {
                            store.workspaceTab = .files
                        } label: {
                            Text("전체 \(list.count)개 →")
                                .font(.caption2.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("파일 목록 탭에서 전체 파일 보기 및 관리")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()

                if let art = current {
                    HStack(spacing: 8) {
                        AgentAvatarBadge(source: art.source, size: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(art.filename)
                                .font(.system(size: 12.5, weight: .bold))
                                .lineLimit(1)
                            Text("\(OfficeCatalog.displayName(for: art.source)) · \(art.language.uppercased())")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if art.inlineContent != nil {
                            Button {
                                store.copyArtifactContent(art)
                            } label: {
                                Label("복사", systemImage: "doc.on.doc")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        if art.isVisualWeb {
                            Button {
                                store.openArtifactInBrowser(art)
                            } label: {
                                Label("브라우저", systemImage: "safari")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        if list.count >= 2 {
                            Button {
                                store.downloadAllArtifactsAsZip()
                            } label: {
                                Label("ZIP 묶음", systemImage: "archivebox")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .help("모든 결과물·파일을 하나의 ZIP으로 저장")
                        }
                        Button {
                            store.downloadArtifact(art)
                        } label: {
                            Label("다운로드", systemImage: "arrow.down.to.line")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .controlBackgroundColor))

                    Divider()

                    artifactBody(for: art)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear { store.ensureSelectedAttachmentLoaded() }
                        .onChange(of: art.id) { _, _ in store.ensureSelectedAttachmentLoaded() }
                }
            }
        }
    }

    @ViewBuilder
    private func artifactBody(for art: WorkspaceArtifact) -> some View {
        if let inline = art.inlineContent {
            if let hid = store.offloadedHTMLArtifactID(in: inline) {
                if let loadedHTML = store.loadedHTMLArtifacts[hid] {
                    HTMLPreviewWebView(
                        renderKey: "\(art.id)-\(hid)",
                        htmlString: ArtifactExtractor.wrapHTML(for: art, rawText: loadedHTML),
                        pdfData: nil
                    )
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("시각화 원본 불러오는 중…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: hid) {
                        await store.loadOffloadedHTMLArtifactIfNeeded(hid)
                    }
                }
            } else if art.isVisualWeb {
                HTMLPreviewWebView(
                    renderKey: art.id,
                    htmlString: ArtifactExtractor.wrapHTML(for: art, rawText: inline),
                    pdfData: nil
                )
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(inline)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            }
        } else if store.isLoadingPreview && store.previewAttachmentID == art.id {
            VStack(spacing: 8) {
                ProgressView()
                Text("파일 불러오는 중…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.previewAttachmentID == art.id, let data = store.previewAttachmentData {
            if art.kind == .image, let nsImg = NSImage(data: data) {
                ScrollView([.vertical, .horizontal]) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(14)
                }
            } else if art.kind == .video {
                NativeMediaPlayerView(
                    renderKey: art.id,
                    filename: art.filename,
                    data: data,
                    isAudio: false
                )
                .background(Color.black)
                .padding(10)
            } else if art.kind == .audio {
                VStack(spacing: 14) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.accentColor)
                    Text(art.filename)
                        .font(.callout.bold())
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    NativeMediaPlayerView(
                        renderKey: art.id,
                        filename: art.filename,
                        data: data,
                        isAudio: true
                    )
                    .frame(maxWidth: 420)
                    .frame(height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if art.kind == .pdf {
                HTMLPreviewWebView(renderKey: art.id, htmlString: nil, pdfData: data)
            } else if art.kind == .zip {
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("ZIP 압축 파일 내용 미리보기", systemImage: "archivebox")
                            .font(.callout.bold())
                        Text(store.inspectZipListing(data))
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                }
            } else if art.isVisualWeb, let text = String(data: data, encoding: .utf8) {
                HTMLPreviewWebView(
                    renderKey: art.id,
                    htmlString: ArtifactExtractor.wrapHTML(for: art, rawText: text),
                    pdfData: nil
                )
            } else if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    Text(text)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("\(art.filename) (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))")
                        .font(.callout.bold())
                    Text("이 파일 형식은 직접 미리보기가 지원되지 않습니다. 위 '다운로드' 버튼으로 저장해 열어 보세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            }
        } else {
            VStack(spacing: 8) {
                Text("파일을 클릭해 미리보기를 불러오세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("불러오기") { store.selectArtifact(art) }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct WorkspaceBoardTab: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        let pendingSources = Set(store.pendingItems.map { item in item.source })
        let conclusions = store.items.filter { item in item.kind == "conclusion" && item.conclusion != nil }
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let lastConcl = conclusions.last, let data = lastConcl.conclusion {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("최근 결론 · 통합 결과")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        ConclusionCardView(item: lastConcl, conclusion: data)
                    }
                }

                Text("참여 비서 현황 (\(store.activeDisplayAgents.count)명)")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                ForEach(store.activeDisplayAgents) { agent in
                    let isBusy = pendingSources.contains(agent.id)
                    let lastReply = store.items.last(where: { item in
                        item.source == agent.id && !(item.reply ?? "").isEmpty
                    })
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            AgentAvatarBadge(source: agent.id, size: 26)
                            Text(agent.displayName)
                                .font(.system(size: 13, weight: .bold))
                            Spacer()
                            Text(isBusy ? "작업 중" : (lastReply != nil ? "완료" : "대기"))
                                .font(.caption2.bold())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    (isBusy ? Color.orange : (lastReply != nil ? Color.green : Color.secondary)).opacity(0.15),
                                    in: Capsule()
                                )
                                .foregroundStyle(isBusy ? .orange : (lastReply != nil ? .green : .secondary))
                        }
                        if let rep = lastReply?.reply {
                            let summary = ArtifactExtractor.stripVisualBlocks(from: rep)
                            Text(summary.isEmpty ? "시각화 결과물을 생성했습니다." : summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        } else {
                            Text("아직 발언이 없습니다.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(11)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(agent.accent.opacity(isBusy ? 0.45 : 0.18), lineWidth: 1)
                    )
                }
            }
            .padding(14)
        }
    }
}

struct AgentConnectionSheet: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.dismiss) private var dismiss

    enum ConnectMethod: String, CaseIterable, Identifiable {
        case cli = "계정 로그인"
        case api = "API 키"
        case relay = "릴레이 봇"
        var id: String { rawValue }
    }

    struct ProviderPreset: Identifiable {
        let id: String
        let label: String
        let mode: String
        let baseURL: String
        let model: String
    }

    static let presets: [ProviderPreset] = [
        ProviderPreset(id: "openai", label: "OpenAI", mode: "openai_api", baseURL: "https://api.openai.com/v1", model: "gpt-5.4-mini"),
        ProviderPreset(id: "gemini", label: "Google Gemini API", mode: "gemini_api", baseURL: "", model: "gemini-3.5-flash-lite"),
        ProviderPreset(id: "xai", label: "xAI Grok", mode: "openai_compat", baseURL: "https://api.x.ai/v1", model: "grok-4-fast"),
        ProviderPreset(id: "perplexity", label: "Perplexity", mode: "openai_compat", baseURL: "https://api.perplexity.ai", model: "sonar-pro"),
        ProviderPreset(id: "openrouter", label: "OpenRouter", mode: "openai_compat", baseURL: "https://openrouter.ai/api/v1", model: "openrouter/auto"),
    ]

    @State private var method: ConnectMethod = .cli
    @State private var presetID: String = "openai"
    @State private var baseURL: String = "https://api.openai.com/v1"
    @State private var modelName: String = "gpt-5.4-mini"
    @State private var apiKeyInput: String = ""

    private var selectedAgent: AgentInfo {
        OfficeCatalog.agents.first(where: { $0.id == store.connectAgentID }) ?? OfficeCatalog.agents[0]
    }

    private func applyDefaults(for agentID: String) {
        if agentID == "muse" {
            method = .relay
        } else if agentID == "gemini" {
            method = .api
            applyPreset("gemini")
        } else if agentID == "claude" || agentID == "antigravity" || agentID == "gpt" {
            method = .cli
            if agentID == "gpt" { applyPreset("openai") }
        } else {
            method = .api
            applyPreset(agentID == "pickle" ? "xai" : (agentID == "rok" ? "perplexity" : "openrouter"))
        }
    }

    private func applyPreset(_ id: String) {
        presetID = id
        if let p = Self.presets.first(where: { $0.id == id }) {
            baseURL = p.baseURL
            modelName = p.model
        }
    }

    private var cliBinaryName: String {
        switch store.connectAgentID {
        case "claude": return "claude"
        case "antigravity": return "agy"
        case "gpt": return "codex"
        case "gemini": return "gemini"
        default: return ""
        }
    }

    private var isLocalCLIInstalled: Bool {
        !cliBinaryName.isEmpty && store.findLocalBinary(cliBinaryName) != nil
    }

    private var cliLoginCommand: String {
        switch store.connectAgentID {
        case "claude":
            return "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; command -v claude >/dev/null 2>&1 || curl -fsSL https://claude.ai/install.sh | bash; export PATH=\"$HOME/.local/bin:$PATH\"; claude auth login"
        case "antigravity":
            return "export PATH=\"$HOME/.local/bin:$HOME/.antigravity/antigravity/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; command -v agy >/dev/null 2>&1 || curl -fsSL https://antigravity.google/cli/install.sh | bash; export PATH=\"$HOME/.local/bin:$HOME/.antigravity/antigravity/bin:$PATH\"; agy login"
        case "gpt":
            return "export PATH=\"$HOME/.local/bin:$HOME/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; if ! command -v codex >/dev/null 2>&1; then if command -v brew >/dev/null 2>&1; then brew install codex; elif command -v npm >/dev/null 2>&1; then npm install -g @openai/codex; else echo 'Homebrew 또는 Node.js(npm)를 먼저 설치해 주세요: https://nodejs.org'; exit 1; fi; fi; codex login"
        case "gemini":
            return "export PATH=\"$HOME/.local/bin:$HOME/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; if ! command -v gemini >/dev/null 2>&1; then if command -v brew >/dev/null 2>&1; then brew install gemini-cli; elif command -v npm >/dev/null 2>&1; then npm install -g @google/gemini-cli; else echo 'Homebrew 또는 Node.js(npm)를 먼저 설치해 주세요: https://nodejs.org'; exit 1; fi; fi; gemini"
        default: return ""
        }
    }

    private var oracleSSHCommand: String {
        switch store.connectAgentID {
        case "claude":
            return "export PATH=\"$HOME/.local/bin:$PATH\"; command -v claude >/dev/null 2>&1 || curl -fsSL https://claude.ai/install.sh | bash; claude auth login && sudo systemctl restart ai-office-poller"
        case "antigravity":
            return "export PATH=\"$HOME/.local/bin:$HOME/.antigravity/antigravity/bin:$PATH\"; command -v agy >/dev/null 2>&1 || curl -fsSL https://antigravity.google/cli/install.sh | bash; agy login --no-browser && sudo systemctl restart ai-office-poller"
        case "gpt":
            return "command -v codex >/dev/null 2>&1 || npm install -g @openai/codex; codex login --device-auth && sudo systemctl restart ai-office-poller"
        case "gemini":
            return "umask 077 && read -rs -p 'Gemini API Key: ' K && printf '%s\\n' \"$K\" > ~/.config/ai-office/gemini_api_key && unset K && sudo systemctl restart ai-office-poller"
        default:
            return "python3 ~/ai-office-tools/auto_responder.py --check"
        }
    }

    private var relayPromptText: String {
        let id = store.connectAgentID
        let name = OfficeCatalog.displayName(for: id)
        return "너는 AI 비서실의 '\(name)(source: \(id))'이야.\n- 릴레이 주소: \(store.relayURL)\n- 공통 헤더: X-API-Key: <비서실 공유 키 입력>\n- 호출 확인: GET /api/chat/signal?source=\(id) -> has_pending이면 GET /api/chat/pending?source=\(id)\n- 답장: POST /api/chat/reply {\"id\": \"<id>\", \"reply\": \"<답변>\"}\n- 패스: POST /api/chat/reply {\"id\": \"<id>\", \"pass\": true}\n- 새 발언: POST /api/chat/agent-message {\"source\": \"\(id)\", \"message\": \"...\"}"
    }

    private func copyText(_ text: String, banner: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        store.showBanner(banner)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    AgentAvatarBadge(source: selectedAgent.id, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("비서 로그인 · 연결 설정")
                            .font(.headline)
                        Text(store.localAuthStatus[selectedAgent.id] ?? (store.isAgentConnected(selectedAgent.id) ? "방에서 응답 연결됨" : "아직 연결되지 않음"))
                            .font(.caption)
                            .foregroundStyle(store.isAgentConnected(selectedAgent.id) ? .green : .secondary)
                    }
                }
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(.bordered)
            }

            HStack(spacing: 8) {
                Text("대상 비서")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Picker("대상 비서", selection: $store.connectAgentID) {
                    ForEach(OfficeCatalog.agents) { agent in
                        Text("\(agent.displayName) (\(agent.isCore ? "기본" : "추가"))").tag(agent.id)
                    }
                }
                .labelsHidden()
                .onChange(of: store.connectAgentID) { _, newID in
                    apiKeyInput = ""
                    applyDefaults(for: newID)
                }
            }

            Picker("연결 방식", selection: $method) {
                ForEach(ConnectMethod.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            if method == .cli {
                VStack(alignment: .leading, spacing: 10) {
                    if !cliLoginCommand.isEmpty {
                        Text(isLocalCLIInstalled
                             ? "구독 계정으로 브라우저 로그인합니다. 오라클 24시간 서버용 명령도 바로 복사할 수 있어요."
                             : "이 맥북에 \(cliBinaryName) CLI가 아직 없습니다. 아래 버튼을 누르면 자동으로 먼저 설치한 뒤 바로 로그인을 엽니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(oracleSSHCommand)
                            .font(.system(size: 11.5, design: .monospaced))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                            .textSelection(.enabled)
                        HStack(spacing: 8) {
                            Button(isLocalCLIInstalled ? "이 맥북 터미널에서 바로 로그인" : "\(cliBinaryName) 자동 설치 후 로그인") {
                                store.launchTerminalLogin(command: cliLoginCommand)
                            }
                            .buttonStyle(.borderedProminent)
                            Button("오라클 SSH 명령 복사") {
                                copyText(oracleSSHCommand, banner: "오라클 로그인 명령을 복사했습니다")
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        Text("\(selectedAgent.displayName)은 전용 CLI가 없습니다. 상단에서 'API 키' 또는 '릴레이 봇' 방식을 선택해 연결해 주세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if method == .api {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("제공자")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                            .frame(width: 54, alignment: .leading)
                        Picker("제공자", selection: $presetID) {
                            ForEach(Self.presets) { p in
                                Text(p.label).tag(p.id)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: presetID) { _, newID in
                            applyPreset(newID)
                        }
                    }
                    if presetID != "gemini" {
                        HStack(spacing: 8) {
                            Text("주소")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                                .frame(width: 54, alignment: .leading)
                            TextField("https://api.openai.com/v1", text: $baseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                        }
                    }
                    HStack(spacing: 8) {
                        Text("모델")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                            .frame(width: 54, alignment: .leading)
                        TextField("모델명", text: $modelName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                    }
                    HStack(spacing: 8) {
                        Text("API 키")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                            .frame(width: 54, alignment: .leading)
                        SecureField("API Key 붙여넣기 (화면에 표시 안 됨)", text: $apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                    }
                    Text("입력한 키는 이 맥북의 ~/.config/ai-office/ (권한 600)에만 안전 저장됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button("안전 저장") {
                            let p = Self.presets.first(where: { $0.id == presetID })
                            store.saveAgentAPIProfile(
                                agentID: selectedAgent.id,
                                mode: p?.mode ?? "openai_compat",
                                providerLabel: p?.label ?? presetID,
                                baseURL: baseURL,
                                model: modelName,
                                apiKey: apiKeyInput
                            )
                            apiKeyInput = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("연결 해제", role: .destructive) {
                            store.disconnectAgentProfile(agentID: selectedAgent.id)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("외부 AI(뮤즈 · 커스텀 GPT · 외부 봇) 채팅창에 아래 지침을 1회 복사·전달하고 공유 키만 채워 주세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(relayPromptText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 120)
                    .padding(8)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    Button("릴레이 연결 지침 복사") {
                        copyText(relayPromptText, banner: "\(selectedAgent.displayName) 릴레이 지침을 복사했습니다")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 470, height: 390)
        .onAppear {
            store.refreshLocalAgentAuthStatus()
            applyDefaults(for: store.connectAgentID)
        }
    }
}

// MARK: - App Entry Point

struct BridgeActionRowView: View {
    @EnvironmentObject var store: OfficeStore
    let agentSource: String
    let cleanedText: String

    private var actionKind: String? {
        if cleanedText.contains("로컬 작업 승인 대기") { return "work" }
        if cleanedText.contains("PR 올리기 대기") { return "publish" }
        if cleanedText.contains("PR 머지 대기") { return "merge" }
        return nil
    }

    var body: some View {
        if let kind = actionKind {
            let mention = (agentSource == "antigravity") ? "@Antigravity" : "@Claude"
            HStack(spacing: 8) {
                if kind == "work" {
                    Button {
                        Task {
                            await store.sendQuickBridgeAction(
                                agentSource: agentSource,
                                command: "승인",
                                bannerText: "\(mention) 로컬 작업을 승인해 바로 실행을 요청했습니다"
                            )
                        }
                    } label: {
                        Label("승인 · 바로 실행", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.green.opacity(0.16), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.green.opacity(0.42), lineWidth: 1))
                            .foregroundStyle(Color.green)
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.95))
                    .disabled(store.isSending)

                    Button {
                        Task {
                            await store.sendQuickBridgeAction(
                                agentSource: agentSource,
                                command: "취소",
                                bannerText: "\(mention) 대기 중인 작업을 취소했습니다"
                            )
                        }
                    } label: {
                        Text("취소")
                            .font(.system(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.95))
                    .disabled(store.isSending)
                } else if kind == "publish" {
                    Button {
                        Task {
                            await store.sendQuickBridgeAction(
                                agentSource: agentSource,
                                command: "올려",
                                bannerText: "\(mention) 변경 사항 커밋·푸시 및 PR 생성을 요청했습니다"
                            )
                        }
                    } label: {
                        Label("PR 올리기", systemImage: "arrow.up.circle.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.indigo.opacity(0.16), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.indigo.opacity(0.42), lineWidth: 1))
                            .foregroundStyle(Color.indigo)
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.95))
                    .disabled(store.isSending)

                    Button {
                        Task {
                            await store.sendQuickBridgeAction(
                                agentSource: agentSource,
                                command: "유지",
                                bannerText: "\(mention) 변경 사항을 로컬 브랜치에만 유지합니다"
                            )
                        }
                    } label: {
                        Text("로컬 유지")
                            .font(.system(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.95))
                    .disabled(store.isSending)
                } else if kind == "merge" {
                    Button {
                        Task {
                            await store.sendQuickBridgeAction(
                                agentSource: agentSource,
                                command: "머지",
                                bannerText: "\(mention) PR 머지 및 로컬 main 동기화를 요청했습니다"
                            )
                        }
                    } label: {
                        Label("PR 머지", systemImage: "arrow.triangle.merge")
                            .font(.system(size: 12.5, weight: .bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.green.opacity(0.16), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.green.opacity(0.42), lineWidth: 1))
                            .foregroundStyle(Color.green)
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.95))
                    .disabled(store.isSending)

                    Button {
                        Task {
                            await store.sendQuickBridgeAction(
                                agentSource: agentSource,
                                command: "유지",
                                bannerText: "\(mention) PR은 열린 상태로 두겠습니다"
                            )
                        }
                    } label: {
                        Text("나중에")
                            .font(.system(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.95))
                    .disabled(store.isSending)
                }
            }
            .padding(.top, 2)
        }
    }
}


final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            self.localizeTopMenuBarToKorean()
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func localizeTopMenuBarToKorean() {
        guard let mainMenu = NSApp.mainMenu else { return }
        let topMap: [String: String] = [
            "File": "파일",
            "Edit": "편집",
            "View": "보기",
            "Window": "윈도우",
            "Help": "도움말",
        ]
        let subMap: [String: String] = [
            "About AI 비서실": "AI 비서실에 관하여",
            "Hide AI 비서실": "AI 비서실 가리기",
            "Hide Others": "기타 가리기",
            "Show All": "모두 보기",
            "Quit AI 비서실": "AI 비서실 종료",
            "Services": "서비스",
            "New Window": "새로운 윈도우",
            "Close": "닫기",
            "Close Window": "윈도우 닫기",
            "Undo": "실행 취소",
            "Redo": "실행 복귀",
            "Cut": "오려두기",
            "Copy": "복사하기",
            "Paste": "붙여넣기",
            "Paste and Match Style": "붙여넣고 스타일 일치시키기",
            "Delete": "삭제",
            "Select All": "모두 선택",
            "Show Toolbar": "도구 막대 보기",
            "Hide Toolbar": "도구 막대 가리기",
            "Enter Full Screen": "전체 화면 시작",
            "Exit Full Screen": "전체 화면 종료",
            "Minimize": "최소화",
            "Zoom": "확대/축소",
            "Bring All to Front": "모두 앞으로 가져오기",
        ]
        for item in mainMenu.items {
            if let ko = topMap[item.title] {
                item.title = ko
            }
            if let sub = item.submenu {
                if let ko = topMap[sub.title] {
                    sub.title = ko
                }
                for child in sub.items {
                    if let ko = subMap[child.title] {
                        child.title = ko
                    }
                }
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct AIOfficeNativeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = OfficeStore()

    var body: some Scene {
        WindowGroup("AI 비서실") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 520, minHeight: 540)
        }
        .defaultSize(width: 1180, height: 780)
    }
}
