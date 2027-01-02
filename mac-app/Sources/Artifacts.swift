import AppKit
import Foundation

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
