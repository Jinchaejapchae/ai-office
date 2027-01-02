import SwiftUI

// MARK: - 승인 대기 상태

extension OfficeStore {
    private static var nowMs: Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// 입력창 위에 모아 둘 요청
    var waitingApprovals: [ApprovalView] { approvalViews.filter { $0.kind != .sent } }

    func approvalView(for itemID: String) -> ApprovalView? { approvalViews.first { $0.approval.item_id == itemID } }

    /// 비우기·세션 이동 때 부른다.
    func resetApprovalState() {
        approvalPresses = [:]
        setApprovals(nil)
    }

    func setApprovals(_ list: [Approval]?) {
        if approvals != list { approvals = list }
        refreshApprovals()
    }

    func refreshApprovals() {
        let next = ApprovalRules.views(approvals ?? [], presses: &approvalPresses, nowMs: Self.nowMs)
        if next != approvalViews { approvalViews = next }
    }

    func answerApproval(_ shown: ApprovalView, accept: Bool) async {
        // 그사이 답했거나, 더 새 요청이 왔거나, 세션을 옮긴 카드는 보내지 않는다.
        refreshApprovals()
        let approval = shown.approval
        guard approval.session_id == currentSessionID,
              let view = approvalViews.first(where: { $0.approval.id == approval.id }), view.kind == .waiting else { return }
        let label = accept ? view.action.okLabel : view.action.noLabel
        let who = approval.source == "antigravity" ? "@Antigravity" : "@Claude"
        let ok = await sendQuickBridgeAction(
            agentSource: approval.source,
            command: "\(view.action.command(accept: accept)) #\(approval.id)",
            bannerText: "\(who) \(label) 요청을 보냈습니다"
        )
        guard ok, approval.session_id == currentSessionID else { return }
        approvalPresses[approval.id] = ApprovalPress(label: label, atMs: Self.nowMs)
        refreshApprovals()
        try? await Task.sleep(nanoseconds: UInt64(ApprovalRules.sendGraceMs + 100) * 1_000_000)
        refreshApprovals()
    }

    /// 요청이 나온 말풍선으로 간다. 아직 받지 않은 옛 대화면 더 받는다.
    func showApprovalCard(_ itemID: String) async {
        let sid = currentSessionID
        for _ in 0..<8 where !items.contains(where: { $0.id == itemID }) && feedHasMoreOnServer {
            await loadOlderMessages()
            guard sid == currentSessionID else { return }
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

    private var tint: Color { view.action == .publish ? .indigo : .green }
    private var icon: String {
        switch view.action {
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
                Label(view.action.okLabel, systemImage: icon)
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
                Text(view.action.noLabel)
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
        let view = store.approvalView(for: item.id)
        if store.approvals != nil, item.approval != nil || view != nil {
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

    static let busyText = "이 비서가 답하는 중이에요. 끝나면 버튼이 나와요"

    private func statusText(_ view: ApprovalView?) -> String {
        guard let view else { return "답을 기다리지 않는 요청이에요" }
        switch view.kind {
        case .waiting: return ""
        case .busy: return Self.busyText
        case .sent: return "\(view.label) 처리 중…"
        }
    }
}

/// 입력창 위. 대화를 올려 보지 않아도 답할 수 있게 기다리는 승인 요청을 모아 둔다.
struct ApprovalBarView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        ForEach(store.waitingApprovals, id: \.approval.id) { view in
            HStack(spacing: 10) {
                Button {
                    Task { await store.showApprovalCard(view.approval.item_id) }
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(OfficeCatalog.displayName(for: view.approval.source)) · \(view.action.title)")
                            .font(.system(size: 13, weight: .bold))
                        Text(view.kind == .busy ? "\(view.approval.scope) · \(BridgeActionRowView.busyText)" : view.approval.scope)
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

/// 다른 기기에서 켠 Coding이 이 맥에도 켜져 있음을 알린다.
struct CodingSyncBarView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        if let device = store.codingTurnedOnElsewhere {
            HStack(spacing: 10) {
                Text("\(device)에서 Coding을 켰어요. 여기서 보내는 글도 작업 지시가 돼요")
                    .font(.system(size: 13))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("끄기") { store.setBridgeWorkMode(false) }
                    .controlSize(.small)
                Button {
                    store.dismissCodingNotice()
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

    static let deviceID: String = {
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
        return SessionMoveOffer(sessionID: target.id, title: target.title, deviceName: CodingSync.deviceName(remote.platform))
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

// MARK: - 기기 사이 Coding ON/OFF

extension OfficeStore {
    private static let codingSeenKey = "ai_office_coding_seen"
    private static let codingOffKey = "ai_office_coding_off_pending"

    /// 다른 기기에서 켰고 아직 닫지 않은 안내면 그 기기 이름
    var codingTurnedOnElsewhere: String? {
        guard bridgeWorkMode, let remote = codingRemote, remote.on, let device = remote.device_id, device != Self.deviceID,
              remote.rev != UserDefaults.standard.object(forKey: Self.codingSeenKey) as? Int else { return nil }
        return CodingSync.deviceName(remote.platform)
    }

    func dismissCodingNotice() {
        UserDefaults.standard.set(codingRemote?.rev, forKey: Self.codingSeenKey)
        objectWillChange.send()
    }

    func makeCodingSync() -> CodingSync {
        let sync = CodingSync()
        sync.current = { [weak self] in
            guard let self else { return CodingMode(on: false) }
            return CodingMode(
                on: self.bridgeWorkMode, target: self.bridgeTargetMode.rawValue, repo: self.bridgeSelectedRepo,
                new_project: self.bridgeIsNewProject, device_id: Self.deviceID, platform: "mac")
        }
        sync.apply = { [weak self] mode in self?.applyCodingMode(mode) }
        sync.remoteChanged = { [weak self] in self?.codingRemote = $0 }
        sync.notify = { [weak self] in self?.showBanner($0) }
        sync.savedOff = { UserDefaults.standard.object(forKey: Self.codingOffKey) as? Int }
        sync.saveOff = { UserDefaults.standard.set($0, forKey: Self.codingOffKey) }
        sync.post = { [weak self] body in
            guard let self else { throw CancellationError() }
            let (data, http) = try await self.relayPOSTJSON(path: "/api/chat/coding-mode", body: body)
            guard (200...299).contains(http.statusCode) else {
                let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
                throw CodingSyncError(status: http.statusCode, detail: detail ?? "서버 오류 (HTTP \(http.statusCode))")
            }
            return try JSONDecoder().decode(CodingReply.self, from: data)
        }
        return sync
    }

    func receiveCodingMode(_ mode: CodingMode?) {
        codingSync.receive(mode) { CodingMode(on: UserDefaults.standard.bool(forKey: Self.codingOnKey)) }
        if !codingReady { codingReady = true }
    }

    /// 사용자가 이 맥에서 바꾼 것을 저장하고 다른 기기에 전한다.
    func codingChanged() {
        saveCodingMode()
        codingSync.changed()
    }

    func applyCodingMode(_ mode: CodingMode) {
        bridgeWorkMode = mode.on
        if let target = mode.target.flatMap(CodingTargetMode.init(rawValue:)) { bridgeTargetMode = target }
        if let repo = mode.repo, !repo.isEmpty {
            bridgeSelectedRepo = repo
            bridgeIsNewProject = mode.new_project ?? false
        }
        saveCodingMode()
    }

    private func saveCodingMode() {
        let defaults = UserDefaults.standard
        defaults.set(bridgeWorkMode, forKey: Self.codingOnKey)
        defaults.set(bridgeTargetMode.rawValue, forKey: "ai_office_bridge_target")
        defaults.set(bridgeSelectedRepo, forKey: "ai_office_bridge_repo")
        defaults.set(bridgeIsNewProject, forKey: "ai_office_bridge_is_new_project")
    }
}
