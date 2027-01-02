import Foundation
import UserNotifications

// 맥 알림.
extension OfficeStore {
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

    func deliverReplyNotifications(for nextItems: [ChatItem]) {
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
}
