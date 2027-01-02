import Foundation

// 보내기, 이어 가기, 끝내기, 멈추기, 요약.
extension OfficeStore {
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
            let words = ApprovalRules.withoutTaskID(trimmed) // "승인 #k7q2m"도 그대로 보낸다
            if ctrlRe.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) != nil {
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
            errorMessage = RelayErrorText.message(for: error)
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
            errorMessage = RelayErrorText.message(for: error)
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
            errorMessage = RelayErrorText.message(for: error)
        }
    }

    func requestSummary() async {
        do {
            let req = try makeRequest(path: "/api/chat/summarize", method: "POST")
            _ = try await performData(req)
            showBanner("대화 요약을 요청했습니다.")
            await refreshFeed()
        } catch {
            errorMessage = RelayErrorText.message(for: error)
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
            errorMessage = RelayErrorText.message(for: error)
        }
    }
}
