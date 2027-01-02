import SwiftUI

// MARK: - 승인 대기 상태

extension OfficeStore {
    private static let approvalHistorySize = 300
    private static let approvalHistoryMaxPages = 10

    private static func approvalMessage(_ item: ChatItem) -> ApprovalMessage {
        func ms(_ iso: String?) -> Int { TimeHelper.parse(iso).map { Int(($0.timeIntervalSince1970 * 1000).rounded(.down)) } ?? 0 }
        return ApprovalMessage(
            id: item.id, seq: item.seq ?? 0, source: item.source,
            message: item.message ?? "", reply: item.reply ?? "", status: item.status ?? "", target: item.target,
            createdMs: ms(item.created_at), repliedMs: ms(item.replied_at),
            passed: item.passed == true, cancelled: item.cancelled == true,
            hasExtras: !(item.reply_to ?? "").isEmpty || item.reply_quote != nil || !(item.attachments ?? []).isEmpty
        )
    }

    private static var nowMs: Int { Int(Date().timeIntervalSince1970 * 1000) }

    var waitingApprovals: [ApprovalView] { approvalViews.filter { $0.kind == .waiting || $0.kind == .unclear } }

    func approvalView(for itemID: String) -> ApprovalView? { approvalViews.first { $0.itemID == itemID } }

    /// 비우기·세션 이동 때 부른다. 그 전에 보낸 요청의 답은 버린다.
    func resetApprovalState() {
        approvalHistory = []
        approvalHistoryCursor = nil
        approvalHistoryPages = 0
        approvalHistoryComplete = false
        approvalHistoryLoading = false
        approvalHistoryRun += 1
        approvalPresses = [:]
        if !approvalViews.isEmpty { approvalViews = [] }
    }

    func refreshApprovals() {
        // 저장해 둔 대화만 보이는 동안에는 다른 기기에서 이미 답했는지 모르므로 버튼을 내지 않는다.
        guard hasLoadedFeedOnce else {
            if !approvalViews.isEmpty { approvalViews = [] }
            return
        }
        var byID = approvalHistory
            .reduce(into: [String: ApprovalMessage]()) { $0[$1.id] = $1 }
        for item in items { byID[item.id] = Self.approvalMessage(item) }
        let merged = byID.values.sorted { $0.seq != $1.seq ? $0.seq < $1.seq : $0.id < $1.id }
        let next = ApprovalRules.views(
            merged, presses: approvalPresses,
            historyComplete: !feedHasMoreOnServer || approvalHistoryComplete, nowMs: Self.nowMs
        )
        if next != approvalViews { approvalViews = next }
    }

    /// 처음 받는 60개보다 오래된 카드도 찾도록 세션을 열 때 한 번 더 거슬러 받는다(대화창에는 그리지 않음).
    /// 잠긴 격리 폴더 카드가 있으면 끝까지 확인될 때까지 더 받는다.
    func loadApprovalHistory() async {
        func needMore() -> Bool {
            approvalHistoryPages == 0
                || (approvalHistoryPages < Self.approvalHistoryMaxPages && approvalViews.contains { $0.kind == .checking })
        }
        guard feedHasMoreOnServer, let oldest = feedOldestSeq, !approvalHistoryLoading, !approvalHistoryComplete, needMore() else { return }
        let run = approvalHistoryRun
        let sid = currentSessionID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "default"
        approvalHistoryLoading = true
        defer { if run == approvalHistoryRun { approvalHistoryLoading = false } }
        while !approvalHistoryComplete && needMore() {
            let before = approvalHistoryCursor ?? oldest
            // 받지 못하면 다음 새로고침 때 이어서 받는다
            guard let (data, http) = try? await relayGET(
                path: "/api/chat/feed?session_id=\(sid)&before_seq=\(before)&limit=\(Self.approvalHistorySize)&compact_html=1"
            ), http.statusCode == 200, let page = try? JSONDecoder().decode(FeedResponse.self, from: data) else { return }
            guard run == approvalHistoryRun else { return }
            let older = page.items ?? []
            approvalHistory = older.map(Self.approvalMessage) + approvalHistory
            approvalHistoryPages += 1
            if page.has_more == true, !older.isEmpty, let cursor = page.oldest_seq {
                approvalHistoryCursor = cursor
            } else {
                approvalHistoryComplete = true
            }
            refreshApprovals()
        }
    }

    func answerApproval(_ shown: ApprovalView, accept: Bool) async {
        // 그사이 답했거나, 더 새 요청이 왔거나, 세션을 옮긴 카드는 보내지 않는다.
        refreshApprovals()
        guard let view = approvalView(for: shown.itemID), view.kind == .waiting else { return }
        let run = approvalHistoryRun
        let action = view.banner.action
        let who = view.source == "antigravity" ? "@Antigravity" : "@Claude"
        let feedMs = (items.map { Self.approvalMessage($0).createdMs }.max() ?? 0) + 1
        let ok = await sendQuickBridgeAction(
            agentSource: view.source,
            command: view.banner.command(accept: accept),
            bannerText: "\(who) \(accept ? action.okLabel : action.noLabel) 요청을 보냈습니다"
        )
        guard ok, run == approvalHistoryRun else { return }
        approvalPresses[view.itemID] = ApprovalPress(
            label: accept ? action.okLabel : action.noLabel, atMs: Self.nowMs, feedMs: feedMs
        )
        refreshApprovals()
        try? await Task.sleep(nanoseconds: UInt64(ApprovalRules.sendGraceMs + 100) * 1_000_000)
        if run == approvalHistoryRun { refreshApprovals() }
    }

    /// 요청이 나온 말풍선으로 간다. 아직 받지 않은 옛 대화면 더 받는다.
    func showApprovalCard(_ itemID: String) async {
        let run = approvalHistoryRun
        for _ in 0..<8 where !items.contains(where: { $0.id == itemID }) && feedHasMoreOnServer {
            await loadOlderMessages()
            guard run == approvalHistoryRun else { return }
        }
        if items.contains(where: { $0.id == itemID }) { approvalFocus = ApprovalFocus(itemID: itemID) }
    }
}

struct ApprovalFocus: Equatable {
    let itemID: String
    let nonce = UUID()
}

// MARK: - 화면

private struct ApprovalButtons: View {
    @EnvironmentObject var store: OfficeStore
    let view: ApprovalView

    private var tint: Color { view.banner.action == .publish ? .indigo : .green }
    private var icon: String {
        switch view.banner.action {
        case .work: return "checkmark.circle.fill"
        case .publish: return "arrow.up.circle.fill"
        case .merge: return "arrow.triangle.merge"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                Task { await store.answerApproval(view, accept: true) }
            } label: {
                Label(view.banner.action.okLabel, systemImage: icon)
                    .font(.system(size: 12.5, weight: .bold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(tint.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(tint.opacity(0.42), lineWidth: 1))
                    .foregroundStyle(tint)
            }
            Button {
                Task { await store.answerApproval(view, accept: false) }
            } label: {
                Text(view.banner.action.noLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.95))
        .disabled(store.isSending)
        .fixedSize()
    }
}

/// 말풍선 아래. 아직 기다리는 요청에만 버튼을 보인다.
struct BridgeActionRowView: View {
    @EnvironmentObject var store: OfficeStore
    let item: ChatItem

    var body: some View {
        if store.hasLoadedFeedOnce, ApprovalRules.banner(in: item.reply ?? "") != nil {
            let view = store.approvalView(for: item.id)
            Group {
                if let view, view.kind == .waiting {
                    ApprovalButtons(view: view)
                } else {
                    Text(statusText(view))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        }
    }

    private func statusText(_ view: ApprovalView?) -> String {
        guard let view else { return "더 새 승인 요청이 아래에 있어요" }
        switch view.kind {
        case .waiting: return ""
        case .busy: return "이 비서가 앞선 답을 처리하고 있어요. 끝나면 버튼이 나와요"
        case .blocked: return "먼저 이 비서의 코딩 작업 요청에 답해 주세요"
        case .checking: return "이전 대화를 다 확인한 뒤에 버튼이 나와요"
        case .unclear: return ApprovalRules.unclearText
        case .sent: return "\(view.label) 전달 중…"
        case .done: return "✓ \(view.label) 보냄"
        }
    }
}

/// 입력창 위. 대화를 올려 보지 않아도 답할 수 있게 기다리는 승인 요청을 모아 둔다.
struct ApprovalBarView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        ForEach(store.waitingApprovals, id: \.itemID) { view in
            HStack(spacing: 10) {
                Button {
                    Task { await store.showApprovalCard(view.itemID) }
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(OfficeCatalog.displayName(for: view.source)) · \(view.banner.action.title)")
                            .font(.system(size: 13, weight: .bold))
                        Text(view.kind == .unclear ? "\(view.banner.scope) · \(ApprovalRules.unclearText)" : view.banner.scope)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("요청 내용 보기")
                if view.kind == .waiting { ApprovalButtons(view: view) }
            }
            .modifier(ComposerNoticeStyle(tint: .orange))
        }
    }
}

/// 다른 기기에서 연 세션으로 옮겨 가라고 권한다. 쓰던 글이 엉뚱한 방에 가지 않게 자동으로 옮기지는 않는다.
struct SessionMoveBarView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        if let offer = store.sessionMoveOffer {
            HStack(spacing: 10) {
                Text("\(offer.deviceName)에서 '\(offer.title)' 세션을 열었어요")
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("이 세션으로 이동") { store.openSession(offer.sessionID) }
                    .controlSize(.small)
                Button {
                    store.dismissSessionMove()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("안내 닫기")
                .accessibilityLabel("안내 닫기")
            }
            .modifier(ComposerNoticeStyle(tint: .accentColor))
        }
    }
}

private struct ComposerNoticeStyle: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.28), lineWidth: 1))
            .padding(.horizontal, 14)
            .padding(.top, 8)
    }
}

// MARK: - 다른 기기에서 연 세션

struct RemoteSession: Codable, Equatable {
    let session_id: String
    let device_id: String
    let platform: String?
    let at: String
}

struct SessionMoveOffer {
    let sessionID: String
    let title: String
    let deviceName: String
}

extension OfficeStore {
    private static let moveSeenKey = "ai_office_session_move_seen"

    private static let deviceID: String = {
        let key = "ai_office_device_id"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }()

    var sessionMoveOffer: SessionMoveOffer? {
        guard let remote = remoteSession, remote.device_id != Self.deviceID, remote.session_id != currentSessionID,
              remote.at != UserDefaults.standard.string(forKey: Self.moveSeenKey),
              let target = sessions.first(where: { $0.id == remote.session_id }) else { return nil }
        let names = ["mac": "다른 맥", "iphone": "아이폰", "android": "안드로이드", "web": "웹앱"]
        return SessionMoveOffer(sessionID: target.id, title: target.title, deviceName: names[remote.platform ?? ""] ?? "다른 기기")
    }

    func dismissSessionMove() {
        guard let remote = remoteSession else { return }
        UserDefaults.standard.set(remote.at, forKey: Self.moveSeenKey)
        remoteSession = nil
    }

    /// 사용자가 직접 세션을 열 때. 다른 기기에도 알린다.
    func openSession(_ id: String) {
        dismissSessionMove()
        selectSession(id)
        let body = ["id": currentSessionID, "device_id": Self.deviceID, "platform": "mac"]
        Task { _ = try? await relayPOSTJSON(path: "/api/chat/sessions/activate", body: body) }  // 알리지 못해도 이 맥에서는 그대로 쓴다
    }
}
