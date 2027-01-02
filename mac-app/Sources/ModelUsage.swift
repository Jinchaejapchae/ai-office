import Foundation
import SwiftUI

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
