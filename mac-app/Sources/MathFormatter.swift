import AppKit
import Foundation
import SwiftUI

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
