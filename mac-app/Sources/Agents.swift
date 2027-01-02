import AppKit
import Foundation
import SwiftUI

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
    /// build_app.sh가 앱 안(Info.plist)에 넣은 주소. 설정 파일이 없는 다른 맥에서도 같은 릴레이에 붙게 한다.
    static let defaultRelayURL = builtInURL("AIOfficeRelayURL") ?? "http://localhost:8000"
    static let webURL = builtInURL("AIOfficeWebURL") ?? "http://localhost:8080/"

    private static func builtInURL(_ key: String) -> String? {
        let value = (Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? ""
        return value.isEmpty ? nil : value
    }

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
