import Foundation

// 대화 세션 만들기, 바꾸기, 지우기.
extension OfficeStore {
    var currentSessionTitle: String {
        if let found = sessions.first(where: { sess in sess.id == currentSessionID }) {
            return found.title
        }
        return "기본 회의실"
    }

    func selectSession(_ id: String) {
        let target = id.isEmpty ? "default" : id
        let changed = (target != currentSessionID)
        currentSessionID = target
        UserDefaults.standard.set(target, forKey: "ai_office_session_id")
        selectedArtifactID = nil
        previewAttachmentData = nil
        previewAttachmentID = nil
        resetFeedPaginationCursors()
        hasHydratedNotifications = false
        if changed {
            activeMeetings = []  // 남겨 두면 다음에 보낸 글이 앞 세션의 회의로 들어간다
            hasLoadedFeedOnce = false
            if !hydrateFeedFromSnapshot(for: target) {
                rebuildArtifactCaches(for: [])
                items = []
            }
        }
        Task { await refreshFeed() }
    }

    func createSession() async {
        do {
            let req = try makeRequest(
                path: "/api/chat/sessions",
                method: "POST",
                jsonBody: ["title": "새 세션"]
            )
            let data = try await performData(req)
            let decoded = try JSONDecoder().decode(SessionMutationResponse.self, from: data)
            if let list = decoded.sessions, !list.isEmpty {
                self.sessions = list
            }
            if let created = decoded.session {
                openSession(created.id)
                showBanner("새 세션을 만들었습니다.")
            } else {
                await refreshFeed()
            }
        } catch {
            let msg = RelayErrorText.message(for: error)
            if msg.contains("Not Found") || msg.contains("404") {
                errorMessage = "릴레이 서버(Render)에 세션 API가 아직 배포되지 않았습니다. Render에서 Deploy latest commit을 한 번 눌러주세요."
            } else {
                errorMessage = msg
            }
        }
    }

    func beginRenameSession(_ sess: ChatSession) {
        renameSessionID = sess.id
        renameSessionTitle = sess.title
        showRenameSession = true
    }

    func commitRenameSession() async {
        let title = renameSessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !renameSessionID.isEmpty else {
            showRenameSession = false
            return
        }
        do {
            let req = try makeRequest(
                path: "/api/chat/sessions/rename",
                method: "POST",
                jsonBody: ["id": renameSessionID, "title": title]
            )
            let data = try await performData(req)
            let decoded = try JSONDecoder().decode(SessionMutationResponse.self, from: data)
            if let list = decoded.sessions, !list.isEmpty {
                self.sessions = list
            }
            showRenameSession = false
            showBanner("세션 이름을 변경했습니다.")
        } catch {
            errorMessage = RelayErrorText.message(for: error)
        }
    }

    func requestDeleteSession(_ sess: ChatSession) {
        deleteSessionTarget = sess
        showDeleteSessionConfirm = true
    }

    func confirmDeleteSession() async {
        guard let sess = deleteSessionTarget else {
            showDeleteSessionConfirm = false
            return
        }
        showDeleteSessionConfirm = false
        deleteSessionTarget = nil
        await deleteSession(sess)
    }

    func deleteSession(_ sess: ChatSession) async {
        do {
            let req = try makeRequest(
                path: "/api/chat/sessions/delete",
                method: "POST",
                jsonBody: ["id": sess.id]
            )
            let data = try await performData(req)
            let decoded = try JSONDecoder().decode(SessionMutationResponse.self, from: data)
            dropFeedSnapshot(for: sess.id)
            if let list = decoded.sessions, !list.isEmpty {
                self.sessions = list
            }
            let nextID = decoded.next_session_id ?? self.sessions.first?.id ?? "default"
            if currentSessionID == sess.id || !self.sessions.contains(where: { item in item.id == currentSessionID }) {
                selectSession(nextID)
            } else {
                await refreshFeed()
            }
            if decoded.reset_only == true {
                showBanner("마지막 세션의 대화를 비우고 초기화했습니다.")
            } else {
                showBanner("'\(sess.title)' 세션을 삭제했습니다.")
            }
        } catch {
            let msg = RelayErrorText.message(for: error)
            if msg.contains("Not Found") || msg.contains("404") {
                errorMessage = "릴레이 서버(Render)에 세션 API가 아직 배포되지 않았습니다. Render에서 Deploy latest commit을 한 번 눌러주세요."
            } else {
                errorMessage = msg
            }
        }
    }
}
