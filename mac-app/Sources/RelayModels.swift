import Foundation

// MARK: - API Models (Resilient Decoding)

struct FlexibleStringList: Codable, Hashable {
    let values: [String]

    init(_ values: [String] = []) {
        self.values = values
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let arr = try? container.decode([String].self) {
            self.values = arr
        } else if let dict = try? container.decode([String: String].self) {
            self.values = dict.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        } else if let str = try? container.decode(String.self), !str.isEmpty {
            self.values = [str]
        } else {
            self.values = []
        }
    }
}

struct FlexibleApproval: Codable, Hashable {
    let text: String?
    let needed: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let b = try? container.decode(Bool.self) {
            self.needed = b
            self.text = b ? "필요" : nil
        } else if let s = try? container.decode(String.self) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            self.needed = !trimmed.isEmpty && trimmed.lowercased() != "false" && trimmed != "불필요"
            self.text = self.needed ? trimmed : nil
        } else {
            self.needed = false
            self.text = nil
        }
    }
}

struct ReplyQuote: Codable, Hashable {
    let name: String?
    let text: String?
}

struct AttachmentMeta: Codable, Hashable, Identifiable {
    let id: String
    let filename: String?
    let kind: String?
    let url: String?
    let size: Int?
}

struct ConclusionData: Codable, Hashable {
    let decided: [String]?
    let held: [String]?
    let owners: FlexibleStringList?
    let approval_needed: FlexibleApproval?
}

struct ChatItem: Codable, Hashable, Identifiable {
    let id: String
    let seq: Int?
    let display_seq: Int?
    let source: String
    let kind: String?
    let status: String?
    let message: String?
    let reply: String?
    let passed: Bool?
    let mode: String?
    let created_at: String?
    let replied_at: String?
    let acked: Bool?
    let meeting_id: String?
    let turn_index: Int?
    let meeting_turns: Int?
    let reply_to: String?
    let reply_quote: ReplyQuote?
    let agenda_id: String?
    let attachments: [AttachmentMeta]?
    let conclusion: ConclusionData?
    var target: String? = nil
    var cancelled: Bool? = nil
    var approval: ItemApproval? = nil
}

struct ActiveMeeting: Codable, Hashable, Identifiable {
    var id: String { meeting_id }
    let meeting_id: String
    let topic: String?
    let participants: [String]?
    let mode: String?
    let meeting_turns: Int?
    let speech_count: Int?
    let claim_queue: [String]?
    let mentioned: [String]?
    let ended: Bool?
}

struct AgendaItem: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let status: String
    let created_at: String?
}

struct ChatSession: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let created_at: String?
    let updated_at: String?
    let message_count: Int?
    var archived: Bool? = nil
}

struct SessionMutationResponse: Codable {
    let ok: Bool?
    let session: ChatSession?
    let sessions: [ChatSession]?
    let reset_only: Bool?
    let next_session_id: String?
}

struct FeedResponse: Codable {
    let items: [ChatItem]?
    let active_meetings: [ActiveMeeting]?
    let agendas: [AgendaItem]?
    let sessions: [ChatSession]?
    let local_exec: String?
    let owner_name: String?
    let owner_nickname: String?
    let owner_default_name: String?
    let deleted_artifacts: [String]?
    let agent_status: [String: AgentStatusEntry]?
    let agent_usage: [String: AgentUsageEntry]?
    let has_more: Bool?
    let oldest_seq: Int?
    let newest_seq: Int?
    let delta: Bool?
    let cleared_before_seq: Int?
    let total_session_items: Int?
    let archived_sessions_count: Int?
    let active_session: RemoteSession?
    let coding_mode: CodingMode?  // 예전 릴레이는 보내지 않는다
    let approvals: [Approval]?
}

struct AgentStatusEntry: Codable, Equatable {
    let status: String?
    let reset_at: String?
}

struct AgentUsageCounts: Codable, Equatable {
    let calls: Int?
    let input_tokens: Int?
    let output_tokens: Int?
}

struct AgentUsageLimit: Codable, Equatable {
    let window: String?
    let used_percent: Double?
    let resets_at: String?
}

/// 릴레이 피드의 agent_usage: 폴러가 보고한 모델별 사용량과 CLI가 알려 준 한도.
struct AgentUsageEntry: Codable, Equatable {
    let today: AgentUsageCounts?
    let this_month: AgentUsageCounts?
    let limits: [AgentUsageLimit]?
    let via: String?  // 뮤즈가 실제로 답한 모델의 줄 이름(claude·gemini·antigravity·gpt)
}

struct UploadResponse: Codable {
    let id: String
    let filename: String?
    let kind: String?
    let size: Int?
}
