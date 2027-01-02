import Foundation
import SwiftUI

@MainActor
final class OfficeStore: ObservableObject {
    @Published var items: [ChatItem] = []
    @Published var activeMeetings: [ActiveMeeting] = []
    @Published var agendas: [AgendaItem] = []
    @Published var sessions: [ChatSession] = [
        ChatSession(id: "default", title: "기본 회의실", created_at: nil, updated_at: nil, message_count: 0)
    ]
    @Published var currentSessionID: String = UserDefaults.standard.string(forKey: "ai_office_session_id") ?? "default"
    @Published var showSessions: Bool = true
    @Published var showRenameSession: Bool = false
    @Published var renameSessionID: String = ""
    @Published var renameSessionTitle: String = ""
    @Published var showDeleteSessionConfirm: Bool = false
    @Published var deleteSessionTarget: ChatSession? = nil

    @Published var selectedParticipants: Set<String> = ["muse", "gemini", "claude", "antigravity"]
    @Published var chatMode: ChatMode = .meeting
    @Published var oneOnOneTarget: String = "muse"
    @Published var discussionMode: DiscussionMode = .free
    @Published var meetingTurns: Int = 20
    @Published var selectedAgendaID: String? = nil
    @Published var scrollToBottomNonce: Int = 0
    @Published var hasLoadedFeedOnce: Bool = false
    @Published var optimisticUserMessage: String? = nil
    let composerState = ComposerDraftState()

    @Published var replyTarget: ReplyDraft? = nil
    @Published var pendingAttachments: [PendingAttachment] = []
    @Published var newAgendaTitle: String = ""

    @Published var statusBanner: String = ""
    @Published var errorMessage: String? = nil
    @Published var isSending: Bool = false
    @Published var isCancellingPending: Bool = false
    @Published var isPollingNow: Bool = false
    @Published var isArchiving: Bool = false
    @Published var needsAPIKey: Bool = false
    @Published var apiKeyInput: String = ""
    @Published var showSettings: Bool = false
    @Published var showAgentConnectSheet: Bool = false
    @Published var connectAgentID: String = "gpt"
    @Published var localAuthStatus: [String: String] = [:]
    /// 릴레이가 알려 준, 지금 접속해 있는 비서. 새 세션에는 아직 답이 없어 대화 기록만으로는 알 수 없다.
    @Published var onlineAgentIDs: Set<String> = []
    @Published var agentStatusEntries: [String: AgentStatusEntry] = [:]
    @Published var agentUsage: [String: AgentUsageEntry] = [:]
    @Published var showAgendas: Bool = false
    @Published var isDropTarget: Bool = false
    @Published var showExtraParticipants: Bool = false
    @Published var showExtraOneOnOne: Bool = false
    @Published var showWorkspace: Bool = true
    /// 창이 좁아 패널이 다 못 들어갈 때 사용자가 방금 연 패널(PaneLayout).
    @Published var frontPane: PaneLayout.Pane? = nil
    @Published var workspaceTab: WorkspaceTab = .preview
    @Published var selectedArtifactID: String? = nil
    @Published var dismissedArtifactIDs: Set<String> = []
    @Published var permanentlyDeletedArtifactIDs: Set<String> = []
    @Published var isDeletingArtifactID: String? = nil
    @Published var isBulkDeletingArtifacts: Bool = false
    @Published var previewAttachmentData: Data? = nil
    @Published var previewAttachmentID: String? = nil
    @Published var isLoadingPreview: Bool = false

    enum CodingTargetMode: String, CaseIterable, Identifiable {
        case museTeam = "muse_team"
        case claude = "claude"
        case antigravity = "antigravity"

        var id: String { rawValue }
        var shortLabel: String {
            switch self {
            case .museTeam: return "🤝 뮤즈 분업"
            case .claude: return "Claude"
            case .antigravity: return "Antigravity"
            }
        }
    }

    // Code Bridge Quick Bar (기본 담당: 뮤즈 분업 · 새 프로젝트 자동 생성 지원)
    static let codingOnKey = "ai_office_bridge_work_mode"
    /// 첫 피드를 받기 전에는 꺼진 것으로 본다. 그 뒤에는 서버에 적힌 이 방의 상태를 따른다.
    @Published var bridgeWorkMode: Bool = false
    @Published var codingRemote: CodingMode? = nil
    @Published var codingReady: Bool = false
    lazy var codingSync: CodingSync = makeCodingSync()
    @Published var bridgeTargetMode: CodingTargetMode = CodingTargetMode(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_bridge_target") ?? "muse_team"
    ) ?? .museTeam
    @Published var bridgeSelectedRepo: String = UserDefaults.standard.string(forKey: "ai_office_bridge_repo") ?? ""
    @Published var bridgeIsNewProject: Bool = UserDefaults.standard.bool(forKey: "ai_office_bridge_is_new_project")
    @Published var showNewProjectSheet: Bool = false
    @Published var newProjectNameInput: String = ""
    @Published var newProjectNameError: String = ""
    @Published var localRepos: [String] = []
    @Published var themePreset: OfficeThemePreset = OfficeThemePreset(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_theme_preset") ?? "apple"
    ) ?? .apple
    @Published var notifyMode: NotifyMode = NotifyMode(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_notify_mode") ?? "all"
    ) ?? .all
    @Published var localExecMode: LocalExecMode = LocalExecMode(
        rawValue: UserDefaults.standard.string(forKey: "ai_office_local_exec_mode") ?? "approve"
    ) ?? .approve
    @Published var availableUpdate: MacReleaseInfo? = nil
    @Published var isCheckingUpdate: Bool = false
    @Published var isUpdatingApp: Bool = false
    @Published var updateStatusText: String = ""
    @Published var dismissedUpdateVersion: String = ""
    @Published var rollbackBackupMeta: RollbackBackupMeta? = nil
    @Published var showRollbackPrompt: Bool = false
    @Published var rollbackPromptTitle: String = ""
    @Published var rollbackPromptMessage: String = ""
    @Published var rollbackPromptIsAutoDetected: Bool = false
    @Published var isRollingBackApp: Bool = false
    @Published var blockedUpdateVersion: String = UserDefaults.standard.string(forKey: "ai_office_blocked_update_version") ?? ""
    var postUpdateHealthTask: Task<Void, Never>? = nil
    var postUpdateFailureCount: Int = 0
    var hasMarkedCurrentVersionHealthy: Bool = false
    @Published var isAdminAccount: Bool = false
    @Published var invitedRooms: [AdminRoomItem] = []
    @Published var inviteEmailDraft: String = ""
    @Published var isCreatingInvite: Bool = false
    @Published var inviteHint: String = ""
    @Published var lastInviteGuideText: String = ""
    @Published var buildNotesDraft: String = ""
    @Published var skillCatalog: [RoomSkillItem] = []
    @Published var installedSkills: [RoomSkillItem] = []
    @Published var skillGitHubDraft: String = ""
    @Published var isMutatingSkill: Bool = false
    @Published var skillStatusHint: String = ""
    @Published var ownerDisplayName: String = ""
    @Published var ownerNicknameDraft: String = ""
    @Published var ownerDefaultName: String = ""
    @Published var isSavingNickname: Bool = false
    @Published var feedHasMoreOnServer: Bool = false
    @Published var isLoadingOlderMessages: Bool = false
    @Published var loadedHTMLArtifacts: [String: String] = [:]
    @Published var archivedSessionsCount: Int = 0
    // 승인 대기 상태(ApprovalBar.swift). 카드마다 지금 보여 줄 상태를 담는다.
    @Published var approvalViews: [ApprovalView] = []
    @Published var approvalFocus: ApprovalFocus? = nil
    var approvalPresses: [String: ApprovalPress] = [:]
    @Published var approvals: [Approval]? = nil  // 이 세션의 피드를 받기 전에는 nil
    /// 어느 기기에서든 마지막으로 연 세션
    @Published var remoteSession: RemoteSession? = nil
    var notifiedItemIDs: Set<String> = []
    var hasHydratedNotifications: Bool = false

    // 아래 값과 cached… 값은 OfficeStore+….swift에서만 쓴다. 화면에서는 읽거나 바꾸지 않는다.
    let relayURL: String
    var apiKey: String = ""
    let relayAuth: RelayAuth
    let session: URLSession
    var pollTask: Task<Void, Never>? = nil
    var sseTask: Task<Void, Never>? = nil
    var updateCheckTask: Task<Void, Never>? = nil
    var sseConnected: Bool = false
    var lastFeedETag: String? = nil
    static let feedPageSize: Int = 60
    var feedOldestSeq: Int? = nil
    var feedNewestSeq: Int? = nil
    var feedLastClearedBeforeSeq: Int = 0
    var ackSentIDs: Set<String> = []  // 증분 피드는 읽음 표시를 돌려주지 않으므로 보낸 것을 기억한다
    var lastSnapshot: (sessionID: String, items: [ChatItem])? = nil
    var inFlightHTMLArtifactIDs: Set<String> = []
    var cachedAllArtifacts: [WorkspaceArtifact] = []
    var cachedItemArtifactsByItemID: [String: [WorkspaceArtifact]] = [:]
    var cachedItemSignatureByItemID: [String: String] = [:]
    var cachedCodeArtifactsByItemID: [String: [WorkspaceArtifact]] = [:]
    var cachedCleanedTextByItemID: [String: String] = [:]
    var cachedFeedRows: [FeedRowModel] = []
    var cachedPendingItems: [ChatItem] = []
    var cachedFeedBottomKey: String = "" 
    let attachmentCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.countLimit = 60
        c.totalCostLimit = 32 * 1024 * 1024
        return c
    }()

    var activeMeeting: ActiveMeeting? { activeMeetings.last }
    var lastItemID: String { items.last?.id ?? "" }

    init() {
        // 릴레이 주소: 환경변수 > ~/.config/ai-office/relay_url 파일 > 빌드할 때 앱에 넣은 주소 > localhost.
        // 직접 빌드한 앱도 같은 주소로 붙게, 소스에 개인 주소를 넣지 않고 파일로 둔다.
        let envURL = ProcessInfo.processInfo.environment["AI_OFFICE_RELAY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileURL = (try? String(contentsOf: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ai-office/relay_url"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenURL: String
        if let envURL, !envURL.isEmpty {
            chosenURL = envURL
        } else if let fileURL, !fileURL.isEmpty {
            chosenURL = fileURL
        } else {
            chosenURL = OfficeCatalog.defaultRelayURL
        }
        self.relayURL = chosenURL
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.relayAuth = RelayAuth(relayURL: relayURL)
        self.session = relayAuth.makeSession()
        if let saved = UserDefaults.standard.stringArray(forKey: "ai_office_selected_participants"), !saved.isEmpty {
            self.selectedParticipants = Set(saved)
        }
        loadSavedAPIKey()
        pruneFeedSnapshots()
        hydrateFeedFromSnapshot(for: currentSessionID)
        refreshLocalBridgeState()
        refreshLocalAgentAuthStatus()
    }

    func showBanner(_ message: String) {
        withAnimation(OfficeMotion.snappy) {
            statusBanner = message
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self?.statusBanner == message {
                withAnimation(OfficeMotion.snappy) {
                    self?.statusBanner = ""
                }
            }
        }
    }
}
