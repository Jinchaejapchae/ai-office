import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Precomputed Feed Row Model (stable identity, zero per-render filtering)

struct FeedRowModel: Identifiable, Equatable {
    let id: String
    let item: ChatItem
    let dayHeaderISO: String?
}

// MARK: - Cached Message Parsing & Mention Highlighting

struct CachedProseSegment: Identifiable {
    let id: Int
    let isEquation: Bool
    let rawLatex: String
    let highlighted: AttributedString
}

enum TableColumnAlignment {
    case leading
    case center
    case trailing

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var topFrameAlignment: Alignment {
        switch self {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

struct CachedTableData {
    let headers: [AttributedString]
    let alignments: [TableColumnAlignment]
    let rows: [[AttributedString]]
}

struct CachedMessagePart: Identifiable {
    enum Kind {
        case codeBlock(lang: String, code: String)
        case prose([CachedProseSegment])
        case table(CachedTableData)
    }

    let id: Int
    let kind: Kind
}

@MainActor
enum MessageRenderCache {
    private static let mentionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"@(전체|모두|all|뮤즈|피클|록비서|클릭|붓짱|버드|제미나이|클로드|챗지피티|안티그래비티|안티|muse|pickle|rok|click|butjjang|bird|gemini|claude|gpt|chatgpt|antigravity)\b"#,
        options: [.caseInsensitive]
    )
    private static let tableSepCellRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^:?-{2,}:?$"#,
        options: []
    )
    private static var partsCache: [String: [CachedMessagePart]] = [:]
    private static let maxEntries = 300

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func isSeparatorRow(_ line: String) -> Bool {
        guard line.contains("-"), let re = tableSepCellRegex else { return false }
        let cells = splitTableRow(line)
        guard cells.count >= 2 else { return false }
        return cells.allSatisfy { cell in
            let ns = cell as NSString
            return re.firstMatch(in: cell, range: NSRange(location: 0, length: ns.length)) != nil
        }
    }

    private static func parseAlignment(_ cell: String) -> TableColumnAlignment {
        let t = cell.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix(":") && t.hasSuffix(":") { return .center }
        if t.hasSuffix(":") { return .trailing }
        return .leading
    }

    private static func buildProseSegments(_ proseText: String) -> [CachedProseSegment] {
        let segments = MathFormatter.splitBlocks(proseText)
        var cachedSegs: [CachedProseSegment] = []
        cachedSegs.reserveCapacity(segments.count)
        for (idx, seg) in segments.enumerated() {
            if seg.isEquation {
                cachedSegs.append(
                    CachedProseSegment(
                        id: idx,
                        isEquation: true,
                        rawLatex: seg.content,
                        highlighted: AttributedString()
                    )
                )
            } else {
                cachedSegs.append(
                    CachedProseSegment(
                        id: idx,
                        isEquation: false,
                        rawLatex: "",
                        highlighted: highlightedMentions(seg.content)
                    )
                )
            }
        }
        return cachedSegs
    }

    private static func appendProseWithTables(_ proseText: String, into built: inout [CachedMessagePart]) {
        guard proseText.contains("|") else {
            let segs = buildProseSegments(proseText)
            if !segs.isEmpty {
                built.append(CachedMessagePart(id: built.count, kind: .prose(segs)))
            }
            return
        }
        let lines = proseText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var proseBuf: [String] = []

        func flushProse() {
            let joined = proseBuf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                let segs = buildProseSegments(joined)
                if !segs.isEmpty {
                    built.append(CachedMessagePart(id: built.count, kind: .prose(segs)))
                }
            }
            proseBuf.removeAll(keepingCapacity: true)
        }

        var i = 0
        while i < lines.count {
            if i + 1 < lines.count && lines[i].contains("|") && isSeparatorRow(lines[i + 1]) {
                let rawHeaders = splitTableRow(lines[i])
                let sepCells = splitTableRow(lines[i + 1])
                if rawHeaders.count >= 2 && sepCells.count >= 2 {
                    let colCount = max(rawHeaders.count, sepCells.count)
                    var rawRows: [[String]] = []
                    var j = i + 2
                    while j < lines.count && lines[j].contains("|") && !lines[j].trimmingCharacters(in: .whitespaces).isEmpty {
                        rawRows.append(splitTableRow(lines[j]))
                        j += 1
                    }
                    if !rawRows.isEmpty {
                        flushProse()
                        let aligns = (0..<colCount).map { idx in
                            parseAlignment(idx < sepCells.count ? sepCells[idx] : "---")
                        }
                        let headers = (0..<colCount).map { idx in
                            highlightedMentions(idx < rawHeaders.count ? rawHeaders[idx] : "")
                        }
                        let rows = rawRows.map { row in
                            (0..<colCount).map { idx in
                                highlightedMentions(idx < row.count ? row[idx] : "")
                            }
                        }
                        built.append(
                            CachedMessagePart(
                                id: built.count,
                                kind: .table(CachedTableData(headers: headers, alignments: aligns, rows: rows))
                            )
                        )
                        i = j
                        continue
                    }
                }
            }
            proseBuf.append(lines[i])
            i += 1
        }
        flushProse()
    }

    static func parts(for cleanedText: String) -> [CachedMessagePart] {
        if let cached = partsCache[cleanedText] {
            return cached
        }
        let rawParts = CodeCardParser.split(cleanedText)
        var built: [CachedMessagePart] = []
        built.reserveCapacity(rawParts.count)
        for part in rawParts {
            switch part.kind {
            case .codeBlock(let lang, let code):
                built.append(CachedMessagePart(id: built.count, kind: .codeBlock(lang: lang, code: code)))
            case .prose(let proseText):
                appendProseWithTables(proseText, into: &built)
            }
        }
        if partsCache.count >= maxEntries {
            partsCache.removeAll(keepingCapacity: true)
        }
        partsCache[cleanedText] = built
        return built
    }

    private static let inlineTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"`([^`\n]+)`|\\\(([^\n]+?)\\\)|(?<![\\$])\$(?!\s)([^$\n]+?)(?<!\s)\$(?!\d)|\*\*([^*\n]+)\*\*"#,
        options: []
    )
    private static let currencyOnlyRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*\d[\d,.\s]*(?:[kKmMbB]|원|달러|USD|KRW)?\s*$"#,
        options: []
    )
    private static let headingLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(#{1,4})\s+(.+)$"#,
        options: []
    )

    private static func appendMentions(_ text: String, into result: inout AttributedString, font: Font? = nil, bold: Bool = false) {
        guard !text.isEmpty else { return }
        var attr = AttributedString(text)
        if let font { attr.swiftUI.font = font }
        if bold { attr.inlinePresentationIntent = .stronglyEmphasized }
        if let regex = mentionRegex, text.contains("@") {
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if let strRange = Range(m.range, in: text),
                   let lower = AttributedString.Index(strRange.lowerBound, within: attr),
                   let upper = AttributedString.Index(strRange.upperBound, within: attr) {
                    attr[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
                    attr[lower..<upper].foregroundColor = .accentColor
                }
            }
        }
        result.append(attr)
    }

    private static func formatInlineRich(_ raw: String, baseSize: CGFloat, forceBold: Bool = false) -> AttributedString {
        guard let re = inlineTokenRegex else {
            var fallback = AttributedString()
            appendMentions(raw, into: &fallback, font: forceBold ? .system(size: baseSize, weight: .bold) : nil, bold: forceBold)
            return fallback
        }
        let ns = raw as NSString
        let matches = re.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty {
            var plain = AttributedString()
            appendMentions(raw, into: &plain, font: forceBold ? .system(size: baseSize, weight: .bold) : nil, bold: forceBold)
            return plain
        }
        var out = AttributedString()
        let baseFont: Font? = forceBold ? .system(size: baseSize, weight: .bold) : nil
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                let seg = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                appendMentions(seg, into: &out, font: baseFont, bold: forceBold)
            }
            if m.range(at: 1).location != NSNotFound {
                let codeStr = ns.substring(with: m.range(at: 1))
                var codeAttr = AttributedString(codeStr)
                codeAttr.swiftUI.font = .system(size: max(11, baseSize - 1), design: .monospaced)
                codeAttr.swiftUI.backgroundColor = Color.primary.opacity(0.08)
                out.append(codeAttr)
            } else if m.range(at: 2).location != NSNotFound {
                let tex = ns.substring(with: m.range(at: 2))
                out.append(MathFormatter.latexToAttributedString(tex, baseSize: baseSize, serif: true))
            } else if m.range(at: 3).location != NSNotFound {
                let tex = ns.substring(with: m.range(at: 3))
                let texNS = tex as NSString
                let isCurrency = currencyOnlyRegex?.firstMatch(in: tex, range: NSRange(location: 0, length: texNS.length)) != nil
                if isCurrency {
                    let whole = ns.substring(with: m.range)
                    appendMentions(whole, into: &out, font: baseFont, bold: forceBold)
                } else {
                    out.append(MathFormatter.latexToAttributedString(tex, baseSize: baseSize, serif: true))
                }
            } else if m.range(at: 4).location != NSNotFound {
                let boldInner = ns.substring(with: m.range(at: 4))
                out.append(formatInlineRich(boldInner, baseSize: baseSize, forceBold: true))
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor)
            appendMentions(tail, into: &out, font: baseFont, bold: forceBold)
        }
        return out
    }

    static func highlightedMentions(_ raw: String, baseSize: CGFloat = 14) -> AttributedString {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.count == 1 {
            if let re = headingLineRegex {
                let ns = lines[0] as NSString
                if let m = re.firstMatch(in: lines[0], range: NSRange(location: 0, length: ns.length)),
                   m.range(at: 1).location != NSNotFound,
                   m.range(at: 2).location != NSNotFound {
                    let level = m.range(at: 1).length
                    let title = ns.substring(with: m.range(at: 2))
                    let hSize: CGFloat = (level <= 2) ? (baseSize + 2.5) : (baseSize + 1.2)
                    return formatInlineRich(title, baseSize: hSize, forceBold: true)
                }
            }
            return formatInlineRich(lines[0], baseSize: baseSize)
        }
        var out = AttributedString()
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                out.append(AttributedString("\n"))
            }
            if let re = headingLineRegex {
                let ns = line as NSString
                if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                   m.range(at: 1).location != NSNotFound,
                   m.range(at: 2).location != NSNotFound {
                    let level = m.range(at: 1).length
                    let title = ns.substring(with: m.range(at: 2))
                    let hSize: CGFloat = (level <= 2) ? (baseSize + 2.5) : (baseSize + 1.2)
                    out.append(formatInlineRich(title, baseSize: hSize, forceBold: true))
                    continue
                }
            }
            out.append(formatInlineRich(line, baseSize: baseSize))
        }
        return out
    }
}

struct MarkdownTableView: View {
    let table: CachedTableData
    @Environment(\.colorScheme) private var colorScheme

    private var colCount: Int { max(1, table.headers.count) }
    private var needsHorizontalScroll: Bool { colCount >= 5 }

    private var columnMaxChars: [Int] {
        (0..<colCount).map { col in
            var m = col < table.headers.count ? table.headers[col].characters.count : 0
            for row in table.rows where col < row.count {
                m = max(m, row[col].characters.count)
            }
            return max(m, 1)
        }
    }

    private func compactFixedWidth(for col: Int, maxChars: [Int]) -> CGFloat? {
        guard !needsHorizontalScroll, colCount >= 2, col < maxChars.count else { return nil }
        let cLen = maxChars[col]
        let longest = maxChars.max() ?? 1
        // Give short label columns (e.g. "구분") a fixed width so flexible content columns align identically on every row.
        if cLen <= 24 && longest >= cLen * 2 {
            return min(195, max(96, CGFloat(cLen) * 8.5 + 24))
        }
        return nil
    }

    private func fixedScrollColumnWidth(for col: Int, maxChars: [Int]) -> CGFloat {
        let cLen = col < maxChars.count ? maxChars[col] : 10
        return min(240, max(96, CGFloat(cLen) * 8.5 + 28))
    }

    @ViewBuilder
    private func tableCell(
        _ content: AttributedString,
        col: Int,
        align: TableColumnAlignment,
        isHeader: Bool,
        maxChars: [Int]
    ) -> some View {
        let base = Text(content)
            .font(.system(size: isHeader ? 12.5 : 13, weight: isHeader ? .bold : .regular))
            .foregroundStyle(.primary)
            .lineSpacing(3)
            .lineLimit(nil)
            .multilineTextAlignment(align.textAlignment)
            .textSelection(.enabled)
            .padding(.horizontal, 10)
            .padding(.vertical, isHeader ? 8 : 7)

        if needsHorizontalScroll {
            base.frame(width: fixedScrollColumnWidth(for: col, maxChars: maxChars), alignment: align.topFrameAlignment)
        } else if let fixedW = compactFixedWidth(for: col, maxChars: maxChars) {
            base.frame(width: fixedW, alignment: align.topFrameAlignment)
        } else {
            base.frame(maxWidth: .infinity, alignment: align.topFrameAlignment)
        }
    }

    @ViewBuilder
    private func tableRow(
        cells: [AttributedString],
        isHeader: Bool,
        background: Color,
        maxChars: [Int],
        vLineColor: Color
    ) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(0..<colCount, id: \.self) { col in
                let align = col < table.alignments.count ? table.alignments[col] : .leading
                let text = col < cells.count ? cells[col] : AttributedString("")
                if col > 0 {
                    Rectangle()
                        .fill(vLineColor)
                        .frame(width: 1)
                }
                tableCell(text, col: col, align: align, isHeader: isHeader, maxChars: maxChars)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(background)
    }

    @ViewBuilder
    private var tableStack: some View {
        let maxChars = columnMaxChars
        let headerBg = Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)
        let stripeBg = Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.025)
        let vLineColor = Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09)

        VStack(alignment: .leading, spacing: 0) {
            tableRow(
                cells: table.headers,
                isHeader: true,
                background: headerBg,
                maxChars: maxChars,
                vLineColor: vLineColor
            )
            Divider()
            ForEach(0..<table.rows.count, id: \.self) { rowIdx in
                tableRow(
                    cells: table.rows[rowIdx],
                    isHeader: false,
                    background: rowIdx % 2 == 1 ? stripeBg : Color.clear,
                    maxChars: maxChars,
                    vLineColor: vLineColor
                )
                if rowIdx + 1 < table.rows.count {
                    Divider().opacity(0.55)
                }
            }
        }
        .frame(maxWidth: needsHorizontalScroll ? nil : .infinity, alignment: .leading)
    }

    var body: some View {
        Group {
            if needsHorizontalScroll {
                ScrollView(.horizontal, showsIndicators: true) {
                    tableStack
                }
            } else {
                tableStack
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.03) : Color(nsColor: .textBackgroundColor))
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12), lineWidth: 1)
        )
    }
}

// MARK: - Isolated Composer State (typing never re-renders the chat feed or workspace)

@MainActor
final class ComposerDraftState: ObservableObject {
    @Published var draft: String = ""
    @Published var mentionIndex: Int = 0
    @Published var mentionDismissedAt: String = ""

    static let allMentionCandidates: [MentionCandidate] = {
        var list: [MentionCandidate] = [
            MentionCandidate(
                id: "all",
                label: "전체",
                subtitle: "뮤즈 · Gemini · Claude · Antigravity",
                insertText: "@전체 ",
                keywords: ["전체", "모두", "all", "everyone"]
            )
        ]
        for a in OfficeCatalog.agents {
            var kw = [a.id.lowercased(), a.displayName.lowercased()]
            if a.id == "claude" { kw += ["클로드", "자비스"] }
            if a.id == "gemini" { kw += ["제미나이"] }
            if a.id == "antigravity" { kw += ["안티그래비티", "안티"] }
            if a.id == "muse" { kw += ["뮤즈", "졸리"] }
            if a.id == "gpt" { kw += ["챗지피티", "지피티", "openai"] }
            list.append(
                MentionCandidate(
                    id: a.id,
                    label: a.displayName,
                    subtitle: a.isCore ? "기본 멤버" : "추가 비서",
                    insertText: "@\(a.displayName) ",
                    keywords: kw
                )
            )
        }
        return list
    }()

    var activeMentionRangeAndQuery: (Range<String.Index>, String)? {
        guard let atIdx = draft.lastIndex(of: "@") else { return nil }
        if atIdx > draft.startIndex {
            let prev = draft[draft.index(before: atIdx)]
            if !prev.isWhitespace { return nil }
        }
        let afterAt = draft.index(after: atIdx)
        let query = String(draft[afterAt..<draft.endIndex])
        if query.contains(where: { $0.isWhitespace }) { return nil }
        return (atIdx..<draft.endIndex, query)
    }

    var isMentionTriggerActive: Bool {
        guard activeMentionRangeAndQuery != nil else { return false }
        return mentionDismissedAt.isEmpty || mentionDismissedAt != draft
    }

    func mentionCandidates(activeAgents: [AgentInfo], connectedIDs: Set<String>) -> [MentionCandidate] {
        guard let (_, query) = activeMentionRangeAndQuery else { return [] }
        if !mentionDismissedAt.isEmpty && mentionDismissedAt == draft { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty {
            let activeIDs = Set(activeAgents.map { $0.id })
            let connectedActive = Self.allMentionCandidates.filter { cand in
                cand.id != "all" && activeIDs.contains(cand.id) && connectedIDs.contains(cand.id)
            }
            if connectedActive.isEmpty {
                let anyConnected = Self.allMentionCandidates.filter { cand in
                    cand.id != "all" && connectedIDs.contains(cand.id)
                }
                if anyConnected.isEmpty { return [] }
                return [Self.allMentionCandidates[0]] + anyConnected
            }
            return [Self.allMentionCandidates[0]] + connectedActive
        }
        let matched = Self.allMentionCandidates.filter { cand in
            cand.keywords.contains(where: { $0.contains(q) })
        }
        return matched.sorted { a, b in
            let aConn = (a.id == "all" ? !connectedIDs.isEmpty : connectedIDs.contains(a.id))
            let bConn = (b.id == "all" ? !connectedIDs.isEmpty : connectedIDs.contains(b.id))
            if aConn != bConn { return aConn }
            return false
        }
    }

    func moveMentionSelection(delta: Int, activeAgents: [AgentInfo], connectedIDs: Set<String>) {
        let count = mentionCandidates(activeAgents: activeAgents, connectedIDs: connectedIDs).count
        guard count > 0 else { return }
        mentionIndex = (mentionIndex + delta + count) % count
    }

    func clearActiveMentionQuery() {
        if let (range, _) = activeMentionRangeAndQuery {
            draft.replaceSubrange(range, with: "")
        }
        mentionIndex = 0
        mentionDismissedAt = ""
    }

    func applyMention(_ candidate: MentionCandidate) {
        if let (range, _) = activeMentionRangeAndQuery {
            draft.replaceSubrange(range, with: candidate.insertText)
        } else {
            let prefix = draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " "
            draft += "\(prefix)\(candidate.insertText)"
        }
        mentionIndex = 0
        mentionDismissedAt = ""
    }

    func selectedMentionCandidate(activeAgents: [AgentInfo], connectedIDs: Set<String>) -> MentionCandidate? {
        let list = mentionCandidates(activeAgents: activeAgents, connectedIDs: connectedIDs)
        guard !list.isEmpty else { return nil }
        let idx = min(max(0, mentionIndex), list.count - 1)
        return list[idx]
    }

    func dismissMentionPicker() {
        mentionDismissedAt = draft
    }

    func clear() {
        draft = ""
        mentionIndex = 0
        mentionDismissedAt = ""
    }
}

// MARK: - Smooth Post-Send Motion Primitives

struct SmoothWaveDotsView: View {
    var color: Color = .accentColor
    @State private var animating: Bool = false

    var body: some View {
        HStack(spacing: 3.5) {
            ForEach(0..<3, id: \.self) { idx in
                Circle()
                    .fill(color)
                    .frame(width: 5, height: 5)
                    .scaleEffect(animating ? 1.12 : 0.76)
                    .opacity(animating ? 0.96 : 0.34)
                    .offset(y: animating ? -2.2 : 0.8)
                    .animation(
                        .easeInOut(duration: 0.56)
                            .repeatForever(autoreverses: true)
                            .delay(Double(idx) * 0.15),
                        value: animating
                    )
            }
        }
        .frame(height: 14)
        .onAppear { animating = true }
    }
}

struct MessageEntranceModifier: ViewModifier {
    let shouldAnimate: Bool
    /// nil = 아직 화면에 안 나옴. 처음 나올 때 한 번만 정한다.
    @State private var appeared: Bool? = nil

    // if/else로 갈라 두면 shouldAnimate가 바뀔 때마다 줄 전체가 새 뷰로 다시 만들어진다(긴 답은 마크다운까지 다시 계산).
    // 늘 같은 뷰 구조를 쓰고 값만 바꾼다. scaleEffect는 글자를 비트맵으로 늘였다 줄여 흐리고 무거워서 뺐다.
    func body(content: Content) -> some View {
        let shown = appeared ?? !shouldAnimate
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 10)
            .onAppear {
                guard appeared == nil else { return }
                if shouldAnimate {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        appeared = true
                    }
                } else {
                    appeared = true
                }
            }
    }
}

/// 대화 영역 안쪽 폭. 말풍선 최대 폭을 대화 폭에 맞추는 데 쓴다. 0이면 모름(예전 고정 폭 사용).
private struct FeedContentWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

/// 사이드바 움직임이 끝난 뒤의 대화 칸 폭(ContentView가 계산). 0이면 모름.
private struct FeedTargetWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var feedContentWidth: CGFloat {
        get { self[FeedContentWidthKey.self] }
        set { self[FeedContentWidthKey.self] = newValue }
    }
    var feedTargetWidth: CGFloat {
        get { self[FeedTargetWidthKey.self] }
        set { self[FeedTargetWidthKey.self] = newValue }
    }
}

struct OptimisticUserBubbleView: View {
    let text: String
    let themePreset: OfficeThemePreset
    let colorScheme: ColorScheme
    let showDispatchingPill: Bool
    @State private var appeared: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("대표님")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.primary)
                        Text("전송 중")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)

                    Text(text)
                        .font(.system(size: 14))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(themePreset.accentColor(colorScheme).opacity(colorScheme == .dark ? 0.22 : 0.15))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(themePreset.accentColor(colorScheme).opacity(0.32), lineWidth: 1)
                        )
                        .opacity(0.92)
                }
                .frame(maxWidth: 580, alignment: .trailing)
            }
            .padding(.vertical, 3)

            if showDispatchingPill {
                HStack(spacing: 8) {
                    SmoothWaveDotsView(color: themePreset.accentColor(colorScheme))
                    Text("지시 전달 중 · 비서 호출 준비 중")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.04), in: Capsule())
            }
        }
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 12)
        .scaleEffect(appeared ? 1 : 0.985, anchor: .bottomTrailing)
        .onAppear {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                appeared = true
            }
        }
    }
}

// MARK: - Sticky-Bottom Feed View (defaultScrollAnchor(.bottom) + smooth post-send glide)

private struct BottomNearPreferenceKey: PreferenceKey {
    static let defaultValue: Bool = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue()
    }
}

struct FeedScrollSectionView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var isNearBottom: Bool = true
    @State private var settleTask: Task<Void, Never>? = nil
    @State private var hasHydratedFeed: Bool = false
    @State private var knownRowIDs: Set<String> = []
    @State private var freshAnimatedIDs: Set<String> = []
    @Environment(\.feedTargetWidth) private var feedTargetWidth
    /// 말풍선 폭 계산에 쓰는 대화 폭. 좁아질 땐 바로, 넓어질 땐 사이드바 움직임이 멈춘 뒤
    /// 한 번만(애니메이션 없이) 새 폭으로 바꾼다.
    @State private var settledFeedWidth: CGFloat = 0
    @State private var feedWidthSettleTask: Task<Void, Never>?
    /// 한 번에 화면에 그리는 말풍선 수. 말풍선 하나가 메모리를 1MB 넘게 쓰므로 받아 둔 60개 중 최근 30개만 먼저 그린다.
    private static let windowStep = 30
    @State private var visibleWindowCount: Int = Self.windowStep
    /// 창 가장자리를 끄는 동안 고정해 두는 대화 내용 폭. 끄는 동안 매 프레임 모든 답을 다시 줄바꿈하면
    /// 창 크기 조절이 크게 버벅인다. 끌기가 끝나면 nil로 돌리고 한 번만 새 폭으로 맞춘다.
    @State private var liveResizeFrozenWidth: CGFloat? = nil
    @State private var suppressUnpinUntil: Date = .distantPast

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool, settle: Bool, forceBottom: Bool = false) {
        let runScroll = {
            if animated {
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("bottom-anchor", anchor: .bottom)
            }
        }
        runScroll()
        settleTask?.cancel()
        if settle {
            settleTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, (forceBottom || isNearBottom) else { return }
                if animated {
                    withAnimation(.easeOut(duration: 0.16)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                } else {
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
            }
        }
    }

    private func isTallAgentReply(_ item: ChatItem) -> Bool {
        guard item.source != "web", item.passed != true else { return false }
        let body = item.reply ?? ""
        if body.count >= 420 { return true }
        if body.filter({ $0 == "\n" }).count >= 10 { return true }
        if body.contains("```") || body.contains("\n|") { return true }
        return false
    }

    private func scrollToRowTop(_ proxy: ScrollViewProxy, rowID: String) {
        settleTask?.cancel()
        withAnimation(.easeOut(duration: 0.24)) {
            proxy.scrollTo(rowID, anchor: .top)
        }
        settleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 110_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo(rowID, anchor: .top)
            }
        }
    }

    @discardableResult
    private func syncRowEntranceTracking(rows: [FeedRowModel]) -> FeedRowModel? {
        let currentIDs = Set(rows.map { $0.id })
        if !hasHydratedFeed {
            knownRowIDs = currentIDs
            freshAnimatedIDs.removeAll()
            if !rows.isEmpty {
                hasHydratedFeed = true
            }
            return nil
        }
        let newlyAdded = currentIDs.subtracting(knownRowIDs)
        if !newlyAdded.isEmpty {
            knownRowIDs.formUnion(newlyAdded)
            // 새로 온 답 몇 개만 움직인다. "이전 대화 더 보기"처럼 수십 개가 한꺼번에 들어올 때
            // 전부 스프링으로 띄우면 그 순간 눈에 띄게 끊긴다.
            if newlyAdded.count <= 3 {
                freshAnimatedIDs.formUnion(newlyAdded)
                if freshAnimatedIDs.count > 40 {
                    freshAnimatedIDs = newlyAdded
                }
            }
            return rows.last(where: { newlyAdded.contains($0.id) && $0.item.source != "web" })
        }
        return nil
    }

    var body: some View {
        let rows = store.feedRows
        let pending = store.pendingItems
        let optimisticText = store.optimisticUserMessage
        let hasContent = !rows.isEmpty || !pending.isEmpty || (optimisticText?.isEmpty == false)

        Group {
            if !hasContent {
                VStack(spacing: 10) {
                    if !store.hasLoadedFeedOnce {
                        ProgressView()
                            .controlSize(.regular)
                        Text("최근 대화를 불러오는 중...")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        emptyStateView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let visibleRows = rows.count > visibleWindowCount
                    ? Array(rows.suffix(visibleWindowCount))
                    : rows
                let hiddenOlderCount = rows.count - visibleRows.count

                GeometryReader { outerGeo in
                    let viewportHeight = outerGeo.size.height
                    // 사이드바 스프링 중간값 대신 끝값(feedTargetWidth)을 쓴다. 없으면 지금 잰 폭.
                    let rawFeedWidth = feedTargetWidth > 0 ? feedTargetWidth : outerGeo.size.width
                    let measuredFeedWidth = max(0, ((rawFeedWidth - 32) / 8).rounded(.down) * 8)
                    ScrollViewReader { proxy in
                        ZStack(alignment: .bottomTrailing) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 6) {
                                    if hiddenOlderCount > 0 || store.feedHasMoreOnServer {
                                        HStack {
                                            Spacer()
                                            Button {
                                                if hiddenOlderCount > 0 {
                                                    visibleWindowCount += Self.windowStep
                                                } else if store.feedHasMoreOnServer && !store.isLoadingOlderMessages {
                                                    visibleWindowCount += 60 // 서버가 한 번에 주는 개수
                                                    Task { await store.loadOlderMessages() }
                                                }
                                            } label: {
                                                if store.isLoadingOlderMessages {
                                                    HStack(spacing: 6) {
                                                        ProgressView()
                                                            .controlSize(.small)
                                                        Text("이전 대화 불러오는 중…")
                                                    }
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .padding(.horizontal, 12)
                                                    .padding(.vertical, 6)
                                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                                } else if hiddenOlderCount > 0 {
                                                    Label(
                                                        "이전 대화 \(min(Self.windowStep, hiddenOlderCount))개 더 보기 (남은 \(hiddenOlderCount)개)",
                                                        systemImage: "arrow.up.circle"
                                                    )
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .padding(.horizontal, 12)
                                                    .padding(.vertical, 6)
                                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                                } else {
                                                    Label(
                                                        "이전 대화 60개 더 불러오기",
                                                        systemImage: "arrow.up.circle"
                                                    )
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .padding(.horizontal, 12)
                                                    .padding(.vertical, 6)
                                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                                }
                                            }
                                            .buttonStyle(.plain)
                                            .foregroundStyle(.secondary)
                                            .disabled(store.isLoadingOlderMessages)
                                            Spacer()
                                        }
                                        .padding(.bottom, 6)
                                    }

                                    ForEach(visibleRows) { row in
                                        VStack(alignment: .leading, spacing: 4) {
                                            if let headerISO = row.dayHeaderISO {
                                                dayDividerView(headerISO)
                                            }
                                            MessageRowView(item: row.item)
                                        }
                                        .id(row.id)
                                        .modifier(MessageEntranceModifier(shouldAnimate: freshAnimatedIDs.contains(row.id)))
                                    }
                                    if let opt = optimisticText, !opt.isEmpty {
                                        OptimisticUserBubbleView(
                                            text: opt,
                                            themePreset: store.themePreset,
                                            colorScheme: colorScheme,
                                            showDispatchingPill: pending.isEmpty
                                        )
                                        .id("optimistic-user-bubble")
                                    }
                                    if !pending.isEmpty {
                                        AgentActivityTrayView(pending: pending)
                                            .padding(.top, 6)
                                            .transition(.move(edge: .bottom).combined(with: .opacity))
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id("bottom-anchor")
                                        .background(
                                            GeometryReader { geo in
                                                let maxY = geo.frame(in: .named("feed-scroll")).maxY
                                                let near = (viewportHeight <= 1) ? true : (maxY <= viewportHeight + 96)
                                                Color.clear.preference(key: BottomNearPreferenceKey.self, value: near)
                                            }
                                        )
                                }
                                // 끄는 동안: 안쪽은 고정 폭, 바깥은 지금 창 폭. 왼쪽에 붙여 두고, 넘치는 오른쪽은 스크롤 칸 밖이라 잠깐 가려진다.
                                .frame(width: liveResizeFrozenWidth, alignment: .leading)
                                .frame(width: liveResizeFrozenWidth == nil ? nil : max(0, outerGeo.size.width - 32), alignment: .leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                // 사이드바 스프링 동안 폭이 프레임마다 바뀌면 모든 답의 글자를 매 프레임 다시 줄바꿈해서
                                // 사이드바 움직임이 크게 느려진다. 그래서 멈춘 뒤 정해진 폭(settledFeedWidth)만 넘긴다.
                                .environment(\.feedContentWidth, settledFeedWidth)
                            }
                            .coordinateSpace(name: "feed-scroll")
                            .onAppear {
                                if settledFeedWidth == 0 { settledFeedWidth = measuredFeedWidth }
                            }
                            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { _ in
                                // 끄는 동안에는 지금 폭 그대로 둔다(좁히면 오른쪽이 잠깐 가려지고, 넓히면 잠깐 빈칸이 생긴다).
                                feedWidthSettleTask?.cancel()
                                liveResizeFrozenWidth = max(0, outerGeo.size.width - 32)
                            }
                            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { _ in
                                // 바깥 창 폭(feedTargetWidth)이 먼저 새 값으로 바뀐 뒤에 풀도록 한 박자 늦춘다.
                                DispatchQueue.main.async {
                                    var noAnim = Transaction()
                                    noAnim.disablesAnimations = true
                                    withTransaction(noAnim) { liveResizeFrozenWidth = nil }
                                }
                            }
                            .onChange(of: liveResizeFrozenWidth) { _, frozen in
                                guard frozen == nil else { return }
                                var noAnim = Transaction()
                                noAnim.disablesAnimations = true
                                withTransaction(noAnim) { settledFeedWidth = measuredFeedWidth }
                            }
                            .onChange(of: measuredFeedWidth) { _, newWidth in
                                if liveResizeFrozenWidth != nil { return }  // 끌기가 끝나면 한 번에 맞춘다
                                feedWidthSettleTask?.cancel()
                                if settledFeedWidth == 0 {
                                    settledFeedWidth = newWidth
                                    return
                                }
                                var noAnim = Transaction()
                                noAnim.disablesAnimations = true
                                if newWidth < settledFeedWidth {
                                    // 사이드바를 열 때(대화가 좁아질 때)는 움직이기 전에 바로 좁힌다.
                                    // 넓은 폭을 그대로 두면 줄어드는 칸에 밀려 매 프레임 줄바꿈이 다시 일어나 느려진다.
                                    withTransaction(noAnim) { settledFeedWidth = newWidth }
                                    return
                                }
                                // 닫을 때(넓어질 때)는 움직임이 끝난 뒤에 넓힌다.
                                feedWidthSettleTask = Task { @MainActor in
                                    // 사이드바 스프링(약 0.3초)과 창 크기 끌기가 끝날 때까지 기다린다.
                                    try? await Task.sleep(nanoseconds: 380_000_000)
                                    guard !Task.isCancelled else { return }
                                    var t = Transaction()
                                    t.disablesAnimations = true
                                    withTransaction(t) { settledFeedWidth = newWidth }
                                }
                            }
                            .defaultScrollAnchor(.bottom)
                            .id("feed-scroll-\(store.currentSessionID)")
                            .onPreferenceChange(BottomNearPreferenceKey.self) { near in
                                if !near && Date() < suppressUnpinUntil { return }
                                if isNearBottom != near {
                                    isNearBottom = near
                                }
                            }
                            .onAppear {
                                suppressUnpinUntil = Date().addingTimeInterval(0.45)
                                isNearBottom = true
                                _ = syncRowEntranceTracking(rows: store.feedRows)
                                scrollToBottom(proxy, animated: false, settle: true, forceBottom: true)
                            }
                            .onChange(of: store.feedBottomKey) { _, _ in
                                let wasHydrated = hasHydratedFeed
                                let newestAgentRow = syncRowEntranceTracking(rows: store.feedRows)
                                if !wasHydrated {
                                    suppressUnpinUntil = Date().addingTimeInterval(0.45)
                                    isNearBottom = true
                                    scrollToBottom(proxy, animated: false, settle: true, forceBottom: true)
                                } else if isNearBottom {
                                    if let tallRow = newestAgentRow, isTallAgentReply(tallRow.item) {
                                        scrollToRowTop(proxy, rowID: tallRow.id)
                                    } else {
                                        scrollToBottom(proxy, animated: true, settle: true)
                                    }
                                }
                            }
                            .onChange(of: store.scrollToBottomNonce) { _, _ in
                                suppressUnpinUntil = Date().addingTimeInterval(0.4)
                                isNearBottom = true
                                scrollToBottom(proxy, animated: true, settle: true, forceBottom: true)
                            }
                            .onChange(of: store.approvalFocus) { _, focus in
                                guard let focus, store.feedRows.contains(where: { $0.id == focus.itemID }) else { return }
                                settleTask?.cancel()
                                isNearBottom = false
                                visibleWindowCount = max(visibleWindowCount, store.feedRows.count)
                                settleTask = Task { @MainActor in
                                    // 옛 말풍선이 그려지면서 위치가 밀리므로 자리를 잡은 뒤 한 번 더 옮긴다
                                    for waitMs in [120, 400] as [UInt64] {
                                        try? await Task.sleep(nanoseconds: waitMs * 1_000_000)
                                        guard !Task.isCancelled else { return }
                                        proxy.scrollTo(focus.itemID, anchor: .bottom)
                                    }
                                }
                            }
                            .onDisappear {
                                settleTask?.cancel()
                            }

                            if !isNearBottom && !rows.isEmpty {
                                Button {
                                    suppressUnpinUntil = Date().addingTimeInterval(0.4)
                                    isNearBottom = true
                                    scrollToBottom(proxy, animated: true, settle: true, forceBottom: true)
                                } label: {
                                    Label("최신 대화로", systemImage: "arrow.down")
                                        .font(.system(size: 12, weight: .semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(.regularMaterial, in: Capsule())
                                        .overlay(
                                            Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                                        )
                                }
                                .buttonStyle(SnappyPressButtonStyle(scale: 0.95, elevated: false))
                                .padding(.trailing, 18)
                                .padding(.bottom, 14)
                                .help("가장 최근 메시지로 이동하고 아래에 고정")
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: store.currentSessionID) { _, _ in
            settleTask?.cancel()
            hasHydratedFeed = false
            knownRowIDs.removeAll()
            freshAnimatedIDs.removeAll()
            visibleWindowCount = Self.windowStep
            suppressUnpinUntil = Date().addingTimeInterval(0.45)
            isNearBottom = true
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                .padding(8)
                .opacity(store.isDropTarget ? 1 : 0)
        )
        .onDrop(of: [.fileURL], isTargeted: $store.isDropTarget) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url {
                        Task { @MainActor in await store.uploadFile(url: url) }
                    }
                }
            }
            return true
        }
        .background(store.themePreset.canvasBackground(colorScheme))
    }

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Text("AI 비서실에 오신 걸 환영해요")
                .font(.title3.bold())
            Text("뮤즈를 중심으로 Gemini · Claude · Antigravity가 자유 토론·분업·협력합니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 90)
    }

    private func dayDividerView(_ iso: String) -> some View {
        HStack {
            Spacer()
            Text(TimeHelper.dayDivider(iso))
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
            Spacer()
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Isolated Composer Bar View

struct ComposerBarView: View {
    @EnvironmentObject var store: OfficeStore
    @ObservedObject var composer: ComposerDraftState
    @State private var launchKick: Bool = false

    private var canSend: Bool {
        !composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.pendingAttachments.isEmpty
    }

    private func handleMentionPick(_ cand: MentionCandidate, connectedIDs: Set<String>) {
        if cand.id == "all" {
            if connectedIDs.isEmpty {
                composer.clearActiveMentionQuery()
                store.showBanner("🔌 현재 연결된 모델이 없습니다. 먼저 비서를 연결해 주세요!")
                store.openAgentConnect(for: store.connectAgentID)
                return
            }
            composer.applyMention(cand)
            return
        }
        if !connectedIDs.contains(cand.id) {
            composer.clearActiveMentionQuery()
            store.promptConnectAgent(cand.id)
            return
        }
        composer.applyMention(cand)
    }

    private func firstDisconnectedOnlyMention(in text: String, connectedIDs: Set<String>) -> String? {
        guard store.hasLoadedFeedOnce else { return nil }
        let lower = text.lowercased()
        var mentionedIDs: [String] = []
        for cand in ComposerDraftState.allMentionCandidates where cand.id != "all" {
            if cand.keywords.contains(where: { lower.contains("@\($0)") }) {
                mentionedIDs.append(cand.id)
            }
        }
        guard !mentionedIDs.isEmpty else { return nil }
        if mentionedIDs.contains(where: { connectedIDs.contains($0) }) {
            return nil
        }
        return mentionedIDs.first
    }

    private func submitMessage() {
        guard canSend && !store.isSending else { return }
        let text = composer.draft
        if let disconnectedID = firstDisconnectedOnlyMention(in: text, connectedIDs: store.connectedAgentIDs) {
            store.promptConnectAgent(disconnectedID)
            return
        }
        composer.clear()
        withAnimation(.spring(response: 0.20, dampingFraction: 0.65)) {
            launchKick = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                launchKick = false
            }
        }
        Task {
            let ok = await store.sendMessage(draftText: text)
            if !ok && composer.draft.isEmpty {
                composer.draft = text
            }
        }
    }

    var body: some View {
        let activeAgents = store.activeDisplayAgents
        let connectedIDs = store.connectedAgentIDs
        let candidates = composer.mentionCandidates(activeAgents: activeAgents, connectedIDs: connectedIDs)
        let showEmptyConnectPrompt = composer.isMentionTriggerActive && candidates.isEmpty
        VStack(spacing: 0) {
            if !candidates.isEmpty {
                mentionPickerView(candidates: candidates, connectedIDs: connectedIDs)
            } else if showEmptyConnectPrompt {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.slash.circle.fill")
                        .foregroundStyle(.orange)
                    Text("현재 연결된 모델이 없습니다. 먼저 비서를 연결해 주세요.")
                        .font(.caption.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Button("연결 설정 열기") {
                        composer.clearActiveMentionQuery()
                        store.openAgentConnect(for: store.connectAgentID)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.32), lineWidth: 1))
                .padding(.horizontal, 14)
                .padding(.top, 6)
            }

            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    store.pickFiles()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help("파일·사진·영상 첨부")

                TextField(
                    store.bridgeWorkMode
                        ? "\(store.bridgeTargetMode.shortLabel) · \(store.bridgeRepoDisplayLabel) 코딩 지시 입력"
                        : "지시를 입력하세요 (@전체 또는 @연결된 비서, 방향키로 선택)",
                    text: $composer.draft,
                    axis: .vertical
                )
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .lineLimit(1...5)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        Color(nsColor: .controlBackgroundColor).opacity(0.95),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                store.bridgeWorkMode
                                    ? Color.accentColor.opacity(0.68)
                                    : Color.primary.opacity(0.12),
                                lineWidth: store.bridgeWorkMode ? 1.5 : 1
                            )
                    )
                    .shadow(color: Color.black.opacity(0.065), radius: 7, x: 0, y: 2)
                    .onChange(of: composer.draft) { _, newValue in
                        let curCount = composer.mentionCandidates(activeAgents: store.activeDisplayAgents, connectedIDs: store.connectedAgentIDs).count
                        if composer.mentionIndex >= curCount {
                            composer.mentionIndex = 0
                        }
                        if !newValue.contains("@") {
                            composer.mentionDismissedAt = ""
                        }
                    }
                    .onKeyPress(.upArrow) {
                        let cids = store.connectedAgentIDs
                        guard !composer.mentionCandidates(activeAgents: store.activeDisplayAgents, connectedIDs: cids).isEmpty else { return .ignored }
                        composer.moveMentionSelection(delta: -1, activeAgents: store.activeDisplayAgents, connectedIDs: cids)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        let cids = store.connectedAgentIDs
                        guard !composer.mentionCandidates(activeAgents: store.activeDisplayAgents, connectedIDs: cids).isEmpty else { return .ignored }
                        composer.moveMentionSelection(delta: 1, activeAgents: store.activeDisplayAgents, connectedIDs: cids)
                        return .handled
                    }
                    .onKeyPress(.leftArrow) {
                        let cids = store.connectedAgentIDs
                        guard !composer.mentionCandidates(activeAgents: store.activeDisplayAgents, connectedIDs: cids).isEmpty else { return .ignored }
                        composer.moveMentionSelection(delta: -1, activeAgents: store.activeDisplayAgents, connectedIDs: cids)
                        return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        let cids = store.connectedAgentIDs
                        guard !composer.mentionCandidates(activeAgents: store.activeDisplayAgents, connectedIDs: cids).isEmpty else { return .ignored }
                        composer.moveMentionSelection(delta: 1, activeAgents: store.activeDisplayAgents, connectedIDs: cids)
                        return .handled
                    }
                    .onKeyPress(.tab) {
                        let cids = store.connectedAgentIDs
                        guard let cand = composer.selectedMentionCandidate(activeAgents: store.activeDisplayAgents, connectedIDs: cids) else { return .ignored }
                        handleMentionPick(cand, connectedIDs: cids)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard composer.isMentionTriggerActive else { return .ignored }
                        composer.dismissMentionPicker()
                        return .handled
                    }
                    .onSubmit {
                        let cids = store.connectedAgentIDs
                        if let cand = composer.selectedMentionCandidate(activeAgents: store.activeDisplayAgents, connectedIDs: cids) {
                            handleMentionPick(cand, connectedIDs: cids)
                            return
                        }
                        submitMessage()
                    }

                Button {
                    submitMessage()
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                (canSend || store.isSending)
                                    ? Color.accentColor
                                    : Color.secondary.opacity(0.28)
                            )
                            .frame(width: 32, height: 32)
                        if store.isSending {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(y: launchKick ? -2.5 : 0)
                        }
                    }
                    .scaleEffect(launchKick ? 0.92 : 1.0)
                    .animation(OfficeMotion.fast, value: store.isSending)
                }
                .buttonStyle(.plain)
                .disabled(!canSend || store.isSending)
                .help("보내기 (Enter)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func mentionPickerView(candidates: [MentionCandidate], connectedIDs: Set<String>) -> some View {
        let activeIdx = min(max(0, composer.mentionIndex), max(0, candidates.count - 1))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("@ 연결된 모델 선택")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("↑↓ 이동 · Enter 선택 · 미연결 선택 시 연결 요청")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(candidates.enumerated()), id: \.element.id) { idx, cand in
                        let selected = (idx == activeIdx)
                        let isConnected = (cand.id == "all" ? !connectedIDs.isEmpty : connectedIDs.contains(cand.id))
                        Button {
                            handleMentionPick(cand, connectedIDs: connectedIDs)
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(isConnected ? Color.green : Color.secondary.opacity(0.55))
                                        .frame(width: 6, height: 6)
                                    Text("@\(cand.label)")
                                        .font(.system(size: 12.5, weight: .bold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                Text(isConnected ? cand.subtitle : "미연결 · 클릭해 연결 요청")
                                    .font(.system(size: 10))
                                    .foregroundStyle(
                                        selected
                                            ? Color.white.opacity(0.85)
                                            : (isConnected ? Color.secondary : Color.orange)
                                    )
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(
                                        selected
                                            ? (isConnected ? Color.accentColor : Color.orange)
                                            : Color.primary.opacity(isConnected ? 0.06 : 0.03)
                                    )
                            )
                            .foregroundStyle(selected ? Color.white : (isConnected ? Color.primary : Color.secondary))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }
}

// MARK: - Workspace Files List Tab (업로드·생성 파일 전체 목록 + 완전 삭제)

enum WorkspaceFileFilter: String, CaseIterable {
    case all = "전체"
    case uploaded = "업로드"
    case generated = "생성"
}

struct WorkspaceFilesListTab: View {
    @EnvironmentObject var store: OfficeStore
    @State private var filter: WorkspaceFileFilter = .all
    @State private var selectedIDs: Set<String> = []
    @State private var deleteTarget: WorkspaceArtifact? = nil
    @State private var showBulkDeleteConfirm: Bool = false

    private var filteredFiles: [WorkspaceArtifact] {
        let all = store.artifacts
        switch filter {
        case .all:
            return all
        case .uploaded:
            return all.filter { $0.attachmentPath != nil }
        case .generated:
            return all.filter { $0.attachmentPath == nil }
        }
    }

    var body: some View {
        let all = store.artifacts
        let uploadedCount = all.filter { $0.attachmentPath != nil }.count
        let generatedCount = all.count - uploadedCount
        let visible = filteredFiles
        let visibleIDs = Set(visible.map { $0.id })
        let activeSelected = visible.filter { selectedIDs.contains($0.id) }
        let allVisibleSelected = !visible.isEmpty && activeSelected.count == visible.count

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(WorkspaceFileFilter.allCases, id: \.self) { f in
                    let count: Int = {
                        switch f {
                        case .all: return all.count
                        case .uploaded: return uploadedCount
                        case .generated: return generatedCount
                        }
                    }()
                    let isSelected = (filter == f)
                    Button {
                        filter = f
                    } label: {
                        Text("\(f.rawValue) \(count)")
                            .font(.system(size: 11.5, weight: isSelected ? .bold : .medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05),
                                in: Capsule()
                            )
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 4)

                if !store.dismissedArtifactIDs.isEmpty {
                    Button("숨김 복원") {
                        store.dismissedArtifactIDs.removeAll()
                    }
                    .font(.caption2.bold())
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !visible.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    Button {
                        if allVisibleSelected {
                            selectedIDs.subtract(visibleIDs)
                        } else {
                            selectedIDs.formUnion(visibleIDs)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: allVisibleSelected ? "checkmark.square.fill" : (activeSelected.isEmpty ? "square" : "minus.square.fill"))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(activeSelected.isEmpty ? Color.secondary : Color.accentColor)
                            Text(allVisibleSelected ? "전체 해제" : "전체 선택")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isBulkDeletingArtifacts)

                    if !activeSelected.isEmpty {
                        Text("\(activeSelected.count)개 선택됨")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 4)

                    if !activeSelected.isEmpty {
                        Button {
                            showBulkDeleteConfirm = true
                        } label: {
                            HStack(spacing: 4) {
                                if store.isBulkDeletingArtifacts {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                Text("선택 \(activeSelected.count)개 완전 삭제")
                                    .font(.system(size: 11.5, weight: .bold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.12), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.red.opacity(0.32), lineWidth: 1))
                            .foregroundStyle(Color.red)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isBulkDeletingArtifacts)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.02))
            }

            Divider()

            if visible.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(filter == .uploaded ? "업로드된 파일이 없습니다" : (filter == .generated ? "생성된 파일이 없습니다" : "파일이 없습니다"))
                        .font(.callout.bold())
                    Text("사진·문서를 첨부하거나 비서에게 시각화·코드·리포트를 요청하면 이곳에 목록으로 정리됩니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 260)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(visible) { art in
                            let isUploaded = (art.attachmentPath != nil)
                            let isDeleting = (store.isDeletingArtifactID == art.id)
                            let isChecked = selectedIDs.contains(art.id)
                            HStack(spacing: 9) {
                                Button {
                                    if isChecked {
                                        selectedIDs.remove(art.id)
                                    } else {
                                        selectedIDs.insert(art.id)
                                    }
                                } label: {
                                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(isChecked ? Color.accentColor : Color.secondary.opacity(0.7))
                                }
                                .buttonStyle(.plain)
                                .disabled(store.isBulkDeletingArtifacts)
                                .help(isChecked ? "선택 해제" : "삭제할 파일 선택")

                                Image(systemName: art.iconName)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(isUploaded ? Color.blue : Color.purple)
                                    .frame(width: 28, height: 28)
                                    .background(
                                        (isUploaded ? Color.blue : Color.purple).opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text(art.filename)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .lineLimit(1)
                                        Text(isUploaded ? "업로드" : "생성")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                (isUploaded ? Color.blue : Color.purple).opacity(0.12),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(isUploaded ? Color.blue : Color.purple)
                                    }
                                    HStack(spacing: 5) {
                                        Text(OfficeCatalog.displayName(for: art.source))
                                        if let ts = art.createdAt {
                                            let short = TimeHelper.shortTime(ts)
                                            if !short.isEmpty {
                                                Text("· \(short)")
                                            }
                                        }
                                    }
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                Button("보기") {
                                    store.selectArtifact(art)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)

                                Button {
                                    store.downloadArtifact(art)
                                } label: {
                                    Image(systemName: "arrow.down.circle")
                                        .font(.system(size: 14))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .help("다운로드")

                                Button {
                                    deleteTarget = art
                                } label: {
                                    if isDeleting {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "trash")
                                            .font(.system(size: 13))
                                            .foregroundStyle(.red.opacity(0.85))
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(store.isBulkDeletingArtifacts)
                                .help("서버와 목록에서 완전 삭제")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isChecked ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.035))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isChecked ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08),
                                        lineWidth: 1
                                    )
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
        .onChange(of: all.map { $0.id }) { _, nextIDs in
            let valid = Set(nextIDs)
            selectedIDs.formIntersection(valid)
        }
        .confirmationDialog(
            "'\(deleteTarget?.filename ?? "파일")'을(를) 완전히 삭제할까요?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("완전 삭제", role: .destructive) {
                if let target = deleteTarget {
                    deleteTarget = nil
                    selectedIDs.remove(target.id)
                    Task { await store.permanentlyDeleteArtifact(target) }
                }
            }
            Button("취소", role: .cancel) {
                deleteTarget = nil
            }
        } message: {
            Text(
                deleteTarget?.attachmentPath != nil
                    ? "서버에 저장된 업로드 파일과 대화 첨부 기록이 영구 삭제되며 되돌릴 수 없습니다."
                    : "이 방의 파일 목록에서 영구 제거되며 모든 기기에 동기화됩니다."
            )
        }
        .confirmationDialog(
            "선택한 \(activeSelected.count)개 파일을 완전히 삭제할까요?",
            isPresented: $showBulkDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("완전 삭제 (\(activeSelected.count)개)", role: .destructive) {
                let targets = activeSelected
                selectedIDs.subtract(Set(targets.map { $0.id }))
                Task { await store.permanentlyDeleteArtifacts(targets) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("선택한 업로드 파일은 서버와 대화 첨부에서 영구 삭제되며, 생성 파일은 모든 기기의 파일 목록에서 영구 제거됩니다.")
        }
    }
}
