import Foundation
import UserNotifications

// 테마, 알림, 로컬 작업, 이름 표시 설정.
extension OfficeStore {
    func setThemePreset(_ preset: OfficeThemePreset) {
        themePreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "ai_office_theme_preset")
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
            errorMessage = "닉네임 저장 실패: \(RelayErrorText.message(for: error))"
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
}
