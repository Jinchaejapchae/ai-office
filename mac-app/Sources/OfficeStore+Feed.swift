import AppKit
import Foundation

// 대화 받아 오기와 실시간 연결.
extension OfficeStore {
    var pendingItems: [ChatItem] { cachedPendingItems }
    var feedRows: [FeedRowModel] { cachedFeedRows }
    var feedBottomKey: String { cachedFeedBottomKey }
    var completedItems: [ChatItem] { cachedFeedRows.map { $0.item } }

    func startPolling() {
        beginPostUpdateHealthGuard()
        pollTask?.cancel()
        sseTask?.cancel()
        updateCheckTask?.cancel()
        updateCheckTask = Task { [weak self] in
            guard let self else { return }
            await self.runUpdateCheckLoop()
        }
        sseTask = Task { [weak self] in
            guard let self else { return }
            await self.runSSELoop()
        }
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if !self.apiKey.isEmpty {
                    await self.refreshFeed()
                }
                let waitNs: UInt64 = self.sseConnected ? 20_000_000_000 : 3_000_000_000
                try? await Task.sleep(nanoseconds: waitNs)
            }
        }
    }

    private func runSSELoop() async {
        while !Task.isCancelled {
            if apiKey.isEmpty {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            var retryNs: UInt64 = 3_000_000_000
            do {
                guard let url = URL(string: "\(relayURL)/api/chat/events") else {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.timeoutInterval = 35
                relayAuth.authorize(&req, apiKey: apiKey)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                let (bytes, response) = try await session.bytes(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    if http.statusCode == 404 {
                        retryNs = 30_000_000_000
                    }
                    self.sseConnected = false
                    try? await Task.sleep(nanoseconds: retryNs)
                    continue
                }
                self.sseConnected = true
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    if line.hasPrefix("event: update") || line.hasPrefix("event: ready") {
                        await self.refreshFeed()
                    }
                }
            } catch {
                // Reconnect with fallback polling active
            }
            self.sseConnected = false
            try? await Task.sleep(nanoseconds: retryNs)
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        sseTask?.cancel()
        sseTask = nil
        updateCheckTask?.cancel()
        updateCheckTask = nil
        sseConnected = false
    }

    func refreshFeed() async {
        guard !apiKey.isEmpty else { return }
        let requestedSid = currentSessionID
        let requestedKey = apiKey  // 받는 사이 키를 바꾸면 이전 방의 대화이므로 버린다
        let useDelta = hasLoadedFeedOnce && (feedNewestSeq != nil)
        do {
            let encodedSid = requestedSid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "default"
            let path: String
            if useDelta, let afterSeq = feedNewestSeq {
                path = "/api/chat/feed?session_id=\(encodedSid)&after_seq=\(afterSeq)&compact_html=1"
            } else {
                path = "/api/chat/feed?session_id=\(encodedSid)&limit=\(Self.feedPageSize)&compact_html=1"
            }
            var req = try makeRequest(path: path)
            if let etag = lastFeedETag {
                req.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            let (data, response) = try await session.data(for: req)
            guard requestedSid == self.currentSessionID, requestedKey == self.apiKey else { return }
            var responseETag: String? = nil
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 304 {
                    if !self.hasLoadedFeedOnce { self.hasLoadedFeedOnce = true }
                    if self.errorMessage != nil { self.errorMessage = nil }
                    self.reportFeedHealthSuccess()
                    return
                }
                if http.statusCode == 401 {
                    throw NSError(
                        domain: "AIOffice",
                        code: 401,
                        userInfo: [NSLocalizedDescriptionKey: "인증 오류(401): Render 서버 최신 배포 또는 API 키를 확인해 주세요."]
                    )
                }
                if !(200...299).contains(http.statusCode) {
                    let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
                    throw NSError(
                        domain: "AIOffice",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: detail ?? "서버 오류 (HTTP \(http.statusCode))"]
                    )
                }
                if let newETag = http.value(forHTTPHeaderField: "ETag"), !newETag.isEmpty {
                    responseETag = newETag
                }
            }
            let decoded = try JSONDecoder().decode(FeedResponse.self, from: data)
            if let rawExec = decoded.local_exec, let parsedExec = LocalExecMode(rawValue: rawExec), self.localExecMode != parsedExec {
                self.localExecMode = parsedExec
                UserDefaults.standard.set(parsedExec.rawValue, forKey: "ai_office_local_exec_mode")
            }
            self.receiveCodingMode(decoded.coding_mode)
            if let effOwner = decoded.owner_name, !effOwner.isEmpty, self.ownerDisplayName != effOwner {
                self.ownerDisplayName = effOwner
            }
            if let defOwner = decoded.owner_default_name, !defOwner.isEmpty, self.ownerDefaultName != defOwner {
                self.ownerDefaultName = defOwner
            }
            if let srvNick = decoded.owner_nickname, !self.showSettings, self.ownerNicknameDraft != srvNick {
                self.ownerNicknameDraft = srvNick
            }
            if let list = decoded.sessions, !list.isEmpty {
                if self.sessions != list {
                    self.sessions = list
                }
                if !list.contains(where: { sess in sess.id == requestedSid }) {
                    // 보던 세션이 사라졌다. 기본 회의실도 지워졌을 수 있으므로 목록에 있는 첫 세션을 새로 받는다.
                    self.dropFeedSnapshot(for: requestedSid)
                    let wasInUse = requestedSid != "default" || !self.items.isEmpty
                        || !self.composerState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    self.selectSession(list[0].id)
                    if wasInUse {
                        self.showBanner("보던 세션이 목록에서 없어져 '\(list[0].title)'(으)로 옮겼습니다.")
                    }
                    return
                }
            }
            if self.remoteSession != decoded.active_session {
                self.remoteSession = decoded.active_session
            }
            if let archivedCnt = decoded.archived_sessions_count, self.archivedSessionsCount != archivedCnt {
                self.archivedSessionsCount = archivedCnt
            }
            if let deletedList = decoded.deleted_artifacts {
                let nextDeleted = Set(deletedList)
                if self.permanentlyDeletedArtifactIDs != nextDeleted {
                    self.permanentlyDeletedArtifactIDs = nextDeleted
                }
            }
            let nextOnline = Set((decoded.agent_status ?? [:]).filter { $0.value.status == "ok" }.keys)
            if self.onlineAgentIDs != nextOnline {
                self.onlineAgentIDs = nextOnline
            }
            if let statuses = decoded.agent_status, self.agentStatusEntries != statuses {
                self.agentStatusEntries = statuses
            }
            if let usage = decoded.agent_usage, self.agentUsage != usage {
                self.agentUsage = usage
            }

            if let clearedSeq = decoded.cleared_before_seq, clearedSeq > self.feedLastClearedBeforeSeq {
                self.feedLastClearedBeforeSeq = clearedSeq
                if decoded.delta == true {
                    self.resetFeedPaginationCursors()
                    self.feedLastClearedBeforeSeq = clearedSeq
                    self.hasLoadedFeedOnce = false
                    self.rebuildArtifactCaches(for: [])
                    self.items = []
                    await self.refreshFeed()
                    return
                }
            }

            let prevNewestSeq = self.feedNewestSeq
            var incomingItems = decoded.items ?? []
            if decoded.delta == true, feedHasMoreOnServer, let oldest = feedOldestSeq {
                // 아직 불러오지 않은 옛 대화가 바뀐 것(첨부 삭제 등)은 새 답변으로 알리거나 끼워 넣지 않는다
                let loaded = Set(self.items.map { $0.id })
                incomingItems.removeAll { $0.acked == true && ($0.seq ?? 0) < oldest && !loaded.contains($0.id) }
            }
            if decoded.delta == true {
                if !incomingItems.isEmpty {
                    self.deliverReplyNotifications(for: incomingItems)
                    var mergedByID: [String: ChatItem] = [:]
                    mergedByID.reserveCapacity(self.items.count + incomingItems.count)
                    for existing in self.items { mergedByID[existing.id] = existing }
                    var changedIDs = Set<String>()
                    for inc in incomingItems {
                        mergedByID[inc.id] = inc
                        changedIDs.insert(inc.id)
                    }
                    let merged = mergedByID.values.sorted { a, b in
                        let sa = a.seq ?? 0
                        let sb = b.seq ?? 0
                        if sa != sb { return sa < sb }
                        return a.id < b.id
                    }
                    if self.items != merged {
                        self.rebuildArtifactCaches(for: merged, changedItemIDs: changedIDs)
                        self.items = merged
                    }
                }
                if let srvNewest = decoded.newest_seq {
                    self.feedNewestSeq = max(self.feedNewestSeq ?? 0, srvNewest)
                } else if let maxIncoming = incomingItems.compactMap({ max($0.seq ?? 0, $0.display_seq ?? 0) }).max(), maxIncoming > 0 {
                    self.feedNewestSeq = max(self.feedNewestSeq ?? 0, maxIncoming)
                }
                if self.feedOldestSeq == nil {
                    self.feedOldestSeq = decoded.oldest_seq ?? self.items.first?.seq
                }
            } else {
                self.deliverReplyNotifications(for: incomingItems)
                self.feedHasMoreOnServer = decoded.has_more ?? false
                self.feedOldestSeq = decoded.oldest_seq ?? incomingItems.first?.seq
                self.feedNewestSeq = decoded.newest_seq ?? incomingItems.compactMap({ max($0.seq ?? 0, $0.display_seq ?? 0) }).max()
                if self.items != incomingItems {
                    self.rebuildArtifactCaches(for: incomingItems)
                    self.items = incomingItems
                }
            }

            if self.feedNewestSeq != prevNewestSeq || (!useDelta && self.feedNewestSeq != nil) {
                self.lastFeedETag = nil
            } else if let responseETag {
                self.lastFeedETag = responseETag
            }

            if !self.hasLoadedFeedOnce {
                self.hasLoadedFeedOnce = true
            }
            if !self.items.isEmpty {
                self.saveFeedSnapshot(for: requestedSid)
            } else {
                self.dropFeedSnapshot(for: requestedSid)  // 다른 기기에서 비운 대화가 다음 실행 때 다시 보이지 않게
            }

            let nextMeetings = decoded.active_meetings ?? []
            if self.activeMeetings != nextMeetings {
                self.activeMeetings = nextMeetings
            }
            let nextAgendas = decoded.agendas ?? []
            if self.agendas != nextAgendas {
                self.agendas = nextAgendas
            }
            if let sel = selectedAgendaID, !self.agendas.contains(where: { ag in ag.id == sel && ag.status != "done" }) {
                self.selectedAgendaID = nil
            }
            if self.errorMessage != nil {
                self.errorMessage = nil
            }
            self.reportFeedHealthSuccess()
            self.setApprovals(decoded.approvals ?? [])

            let unacked = self.items
                .filter { $0.acked != true && $0.status == "done" && !self.ackSentIDs.contains($0.id) }
                .map { $0.id }
            if !unacked.isEmpty {
                self.ackSentIDs.formUnion(unacked)
                do {
                    _ = try await performData(makeRequest(path: "/api/chat/ack", method: "POST", jsonBody: ["ids": unacked]))
                } catch {
                    self.ackSentIDs.subtract(unacked)  // 다음 새로고침 때 다시 보낸다
                }
            }
        } catch {
            guard requestedKey == self.apiKey else { return }
            self.errorMessage = RelayErrorText.message(for: error)
            self.reportFeedHealthFailure(RelayErrorText.message(for: error))
        }
    }

    func loadOlderMessages() async {
        guard !apiKey.isEmpty, !isLoadingOlderMessages, feedHasMoreOnServer else { return }
        guard let oldest = feedOldestSeq, oldest > 0 else {
            feedHasMoreOnServer = false
            return
        }
        let requestedSid = currentSessionID
        let requestedKey = apiKey
        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }
        do {
            let encodedSid = requestedSid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "default"
            let req = try makeRequest(
                path: "/api/chat/feed?session_id=\(encodedSid)&limit=\(Self.feedPageSize)&before_seq=\(oldest)&compact_html=1"
            )
            let data = try await performData(req)
            guard requestedSid == self.currentSessionID, requestedKey == self.apiKey else { return }
            let decoded = try JSONDecoder().decode(FeedResponse.self, from: data)
            let olderItems = decoded.items ?? []
            self.feedHasMoreOnServer = decoded.has_more ?? false
            if !olderItems.isEmpty {
                var mergedByID: [String: ChatItem] = [:]
                mergedByID.reserveCapacity(self.items.count + olderItems.count)
                for old in olderItems { mergedByID[old.id] = old }
                for existing in self.items { mergedByID[existing.id] = existing }
                let merged = mergedByID.values.sorted { a, b in
                    let sa = a.seq ?? 0
                    let sb = b.seq ?? 0
                    if sa != sb { return sa < sb }
                    return a.id < b.id
                }
                let changedIDs = Set(olderItems.map { $0.id })
                self.feedOldestSeq = decoded.oldest_seq ?? merged.first?.seq
                if self.items != merged {
                    self.rebuildArtifactCaches(for: merged, changedItemIDs: changedIDs)
                    self.items = merged
                }
            }
        } catch {
            self.errorMessage = "이전 대화 불러오기 실패: \(RelayErrorText.message(for: error))"
        }
    }
}
