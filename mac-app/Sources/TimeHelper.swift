import Foundation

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
