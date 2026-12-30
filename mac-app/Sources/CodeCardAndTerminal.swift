import AppKit
import Foundation
import SwiftUI

enum TerminalLauncher {
    /// macOS Terminal.app을 열어 지정한 명령을 실행한다.
    /// 명령 문자열은 AppleScript 코드에 삽입하지 않고 argv로 전달해 인젝션을 방지한다.
    @discardableResult
    static func runInTerminal(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = [
            "-e", "on run argv",
            "-e", "tell application \"Terminal\"",
            "-e", "activate",
            "-e", "do script (item 1 of argv)",
            "-e", "end tell",
            "-e", "end run",
            trimmed,
        ]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            return true
        } catch {
            return false
        }
    }

    /// 비서가 쓴 명령처럼 남이 만든 명령은 실행 전에 전체 내용을 보여 주고 한 번 더 묻는다.
    /// 조작된 답변(프롬프트 인젝션)이 한 번 클릭으로 맥에서 실행되지 않게 하려는 것.
    @discardableResult
    static func confirmAndRun(_ command: String, title: String = "이 명령을 터미널에서 실행할까요?") -> Bool? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        let shown = trimmed.count > 1500 ? String(trimmed.prefix(1500)) + "\n…(이하 생략, 전체는 복사해서 확인)" : trimmed
        alert.informativeText = "비서가 쓴 명령이에요. 내용을 끝까지 읽고, 모르는 주소에서 받아 실행하거나(curl … | sh) "
            + "키·비밀번호를 보내는 명령이면 실행하지 마세요.\n\n" + shown
        alert.addButton(withTitle: "취소")
        alert.addButton(withTitle: "실행")
        // 기본(Enter) 버튼은 취소. 실행은 직접 눌러야 한다.
        alert.buttons.first?.keyEquivalent = "\r"
        alert.buttons.last?.keyEquivalent = ""
        guard alert.runModal() == .alertSecondButtonReturn else { return nil }
        return runInTerminal(trimmed)
    }

    static func shSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct MessageContentPart: Identifiable {
    enum Kind {
        case prose(String)
        case codeBlock(lang: String, code: String)
    }

    let id: Int
    let kind: Kind
}

enum CodeCardParser {
    private static let openRegex = try? NSRegularExpression(
        pattern: #"^\s*(`{3,})([A-Za-z0-9_+#.-]*)(?:[ \t]+.*)?$"#,
        options: []
    )
    private static let closeRegex = try? NSRegularExpression(
        pattern: #"^\s*(`{3,})\s*$"#,
        options: []
    )

    static func split(_ text: String) -> [MessageContentPart] {
        guard text.contains("```") else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [MessageContentPart(id: 0, kind: .prose(text))]
        }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var parts: [MessageContentPart] = []
        var proseBuf: [String] = []
        var codeBuf: [String] = []
        var inFence = false
        var openTicks = 3
        var openLang = ""
        var openHeader = ""

        func flushProse() {
            let joined = proseBuf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                parts.append(MessageContentPart(id: parts.count, kind: .prose(joined)))
            }
            proseBuf.removeAll()
        }

        for line in lines {
            if !inFence {
                if let re = openRegex {
                    let ns = line as NSString
                    if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                        flushProse()
                        inFence = true
                        openTicks = m.range(at: 1).length
                        openLang = m.range(at: 2).location != NSNotFound
                            ? ns.substring(with: m.range(at: 2)).lowercased()
                            : ""
                        openHeader = line
                        codeBuf.removeAll()
                        continue
                    }
                }
                proseBuf.append(line)
            } else {
                var closed = false
                if let re = closeRegex {
                    let ns = line as NSString
                    if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                       m.range(at: 1).length >= openTicks {
                        closed = true
                    }
                }
                if closed {
                    let body = codeBuf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        parts.append(MessageContentPart(id: parts.count, kind: .codeBlock(lang: openLang, code: body)))
                    }
                    inFence = false
                    openLang = ""
                    openHeader = ""
                    codeBuf.removeAll()
                } else {
                    codeBuf.append(line)
                }
            }
        }

        if inFence {
            proseBuf.append(openHeader)
            proseBuf.append(contentsOf: codeBuf)
        }
        flushProse()
        return parts
    }
}

struct CodeCardView: View {
    let lang: String
    let code: String
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied: Bool = false

    private var displayLang: String {
        let trimmed = lang.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "code" : trimmed
    }

    private var isShellBlock: Bool {
        ["bash", "sh", "zsh", "shell", "console", "terminal"].contains(displayLang.lowercased())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(displayLang)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)

                if isShellBlock {
                    Button {
                        switch TerminalLauncher.confirmAndRun(code) {
                        case .some(true):
                            store.showBanner("터미널을 열어 명령을 실행했습니다.")
                        case .some(false):
                            store.showBanner("터미널을 열지 못했습니다.")
                        case .none:
                            break  // 사용자가 취소
                        }
                    } label: {
                        Label("터미널 실행", systemImage: "terminal")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.95, elevated: false))
                    .help("내용을 확인한 뒤 macOS 터미널에서 실행")
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    withAnimation(OfficeMotion.fast) { copied = true }
                    store.showBanner("명령어를 복사했습니다.")
                    Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        withAnimation(OfficeMotion.fast) { copied = false }
                    }
                } label: {
                    Label(copied ? "복사됨" : "복사", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (copied ? Color.green.opacity(0.14) : Color.primary.opacity(0.06)),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                }
                .buttonStyle(SnappyPressButtonStyle(scale: 0.95, elevated: false))
                .help("클립보드에 복사")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035))

            Divider()

            Text(highlightedCode)
                .font(.system(size: 12.8, design: .monospaced))
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
        .background(
            RoundedRectangle(cornerRadius: 11)
                .fill(colorScheme == .dark ? Color.white.opacity(0.04) : Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.11), lineWidth: 1)
        )
    }

    private static let shellRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"("(?:\\.|[^"])*"|'[^']*'|#[^\n]*|&&|\|\||\||\s--?[A-Za-z0-9][A-Za-z0-9_-]*|\b(?:git|bash|sh|zsh|ssh|scp|curl|open|python3|python|pip|pip3|npm|npx|node|brew|sudo|chmod|mkdir|cp|mv|rm|cat|echo|cd|ls|sed|grep|rg|awk|tar|ditto|xattr|systemctl|journalctl|gh|pytest|swiftc|docker)\b)"#,
        options: []
    )
    private static let genericRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(#[^\n]*|//[^\n]*|"(?:\\.|[^"\n])*"|'(?:\\.|[^'\n])*'|\b(?:def|class|return|import|from|const|let|var|function|async|await|if|else|for|while|try|catch|true|false|null|None|func|struct|guard)\b)"#,
        options: []
    )
    @MainActor private static var highlightCache: [String: AttributedString] = [:]

    private var highlightedCode: AttributedString {
        let isDark = (colorScheme == .dark)
        let cacheKey = "\(isDark ? "D" : "L")|\(isShellBlock ? "S" : "G")|\(code)"
        if let cached = Self.highlightCache[cacheKey] {
            return cached
        }
        var attr = AttributedString(code)
        let cmdColor = isDark ? Color(red: 1.0, green: 0.46, blue: 0.63) : Color(red: 0.84, green: 0.20, blue: 0.42)
        let flagColor = isDark ? Color(red: 1.0, green: 0.70, blue: 0.28) : Color(red: 0.78, green: 0.42, blue: 0.0)
        let strColor = isDark ? Color(red: 0.49, green: 0.89, blue: 0.55) : Color(red: 0.17, green: 0.48, blue: 0.04)
        let opColor = isDark ? Color(red: 0.47, green: 0.75, blue: 1.0) : Color(red: 0.55, green: 0.35, blue: 0.17)
        let cmtColor = Color.secondary

        guard let re = (isShellBlock ? Self.shellRegex : Self.genericRegex) else { return attr }
        let ns = code as NSString
        for m in re.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
            guard let swiftRange = Range(m.range, in: code),
                  let attrRange = Range(swiftRange, in: attr) else { continue }
            let tok = String(code[swiftRange])
            if tok.hasPrefix("#") || tok.hasPrefix("//") {
                attr[attrRange].foregroundColor = cmtColor
            } else if tok.hasPrefix("\"") || tok.hasPrefix("'") {
                attr[attrRange].foregroundColor = strColor
            } else if tok == "&&" || tok == "||" || tok == "|" {
                attr[attrRange].foregroundColor = opColor
            } else if tok.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("-") {
                attr[attrRange].foregroundColor = flagColor
            } else {
                attr[attrRange].foregroundColor = cmdColor
            }
        }
        if Self.highlightCache.count >= 200 {
            Self.highlightCache.removeAll(keepingCapacity: true)
        }
        Self.highlightCache[cacheKey] = attr
        return attr
    }
}

extension OfficeStore {
    var localPublishScriptPath: String {
        NSHomeDirectory() + "/ai-office/mac-app/publish_to_relay.sh"
    }

    var canBuildFromLocalRepo: Bool {
        FileManager.default.fileExists(atPath: localPublishScriptPath)
    }

    func launchTerminalBuildAndPublish() {
        let notes = buildNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNotes = notes.isEmpty ? "최신 기능 및 버그 수정" : notes
        let relayEnv = "AI_OFFICE_RELAY_URL=\(TerminalLauncher.shSingleQuote(relayURL))"
        let cmd = [
            "git -C ~/ai-office pull --rebase --autostash origin main",
            "\(relayEnv) bash ~/ai-office/mac-app/publish_to_relay.sh --notes \(TerminalLauncher.shSingleQuote(finalNotes))",
            "open \"$HOME/Applications/AI 비서실.app\"",
        ].joined(separator: " && ")
        if TerminalLauncher.runInTerminal(cmd) {
            buildNotesDraft = ""
            showBanner("터미널을 열어 최신 빌드 · Oracle 배포를 시작했습니다.")
        } else {
            errorMessage = "터미널 앱을 열지 못했습니다."
        }
    }
}
