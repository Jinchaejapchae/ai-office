import Foundation

// 승인을 기다리는 작업은 릴레이가 피드의 approvals로 알려 준다(작업을 들고 있는 비서가 답할 때마다 보고함).
// 대화 글을 읽고 짐작하지 않는다. 웹앱(ai-office-web/app.js)의 computeApprovalViews와 같은 규칙이다.

/// 릴레이가 알려 준 승인 대기 작업 하나
struct Approval: Codable, Equatable {
    let id: String        // 작업 번호. 버튼이 함께 보내고, 워커는 번호가 다른 답을 실행하지 않는다
    let item_id: String   // 카드가 적힌 글
    let session_id: String
    let source: String
    let action: String
    let scope: String
    let busy: Bool        // 이 비서가 답하는 중. 지금 누르면 앞선 말과 합쳐진다
}

/// 대화 글에 붙은 표시. 아직 기다리는지는 approvals에 있는지로만 안다.
struct ItemApproval: Codable, Hashable {
    let id: String
}

enum ApprovalAction: String {
    case work, publish, merge

    var title: String {
        switch self {
        case .work: return "로컬 작업 승인"
        case .publish: return "PR 올리기"
        case .merge: return "PR 머지"
        }
    }
    var okLabel: String {
        switch self {
        case .work: return "승인 · 바로 실행"
        case .publish: return "PR 올리기"
        case .merge: return "PR 머지"
        }
    }
    var noLabel: String {
        switch self {
        case .work: return "거부"
        case .publish: return "로컬 유지"
        case .merge: return "나중에"
        }
    }
    func command(accept: Bool) -> String {
        switch self {
        case .work: return accept ? "승인" : "취소"
        case .publish: return accept ? "올려" : "유지"
        case .merge: return accept ? "머지" : "유지"
        }
    }
}

enum ApprovalKind: String {
    case waiting  // 버튼을 보인다
    case sent     // 누른 답을 처리하는 중
    case busy     // 다른 말에 답하는 중
}

struct ApprovalView: Equatable {
    let approval: Approval
    let action: ApprovalAction
    let kind: ApprovalKind
    let label: String
}

/// 방금 누른 답
struct ApprovalPress {
    let label: String
    let atMs: Int
}

enum ApprovalRules {
    static let sendGraceMs = 15000

    /// "승인 #k7q2m" → "승인". 워커의 approval_ids.py split_id와 같아야 한다.
    static func withoutTaskID(_ text: String) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.utf16.count <= 120, body.contains("#") else { return body }
        func cut(_ s: String, _ pattern: String) -> String {
            s.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        let core = cut(body, #"[\s)\]`*!.~?]+$"#)
        let numbered = cut(core, "#[2-9a-hjkmnp-z]{5}$")
        guard numbered != core else { return body }
        let openEnd = #"[\s(\[`*]+$"#
        let words = cut(cut(cut(numbered, openEnd), "(?:작업 ?)?번호$"), openEnd)
        return words.isEmpty ? body : words
    }

    /// presses는 작업 번호별. 답이 끝났는데도 기다리는 작업은 다시 누를 수 있게 지운다.
    static func views(_ approvals: [Approval], presses: inout [String: ApprovalPress], nowMs: Int) -> [ApprovalView] {
        for approval in approvals where !approval.busy {
            if let press = presses[approval.id], nowMs - press.atMs >= sendGraceMs { presses[approval.id] = nil }
        }
        // 한 카드를 누르면 릴레이가 busy로 알려 주기 전에도 같은 비서의 다른 카드를 잠근다. 두 답이 합쳐지면 둘 다 놓친다.
        let answering = Set(approvals.filter { $0.busy || presses[$0.id] != nil }.map(\.source))
        return approvals.compactMap { approval in
            guard let action = ApprovalAction(rawValue: approval.action) else { return nil }
            let press = presses[approval.id]
            let kind: ApprovalKind = press != nil ? .sent : answering.contains(approval.source) ? .busy : .waiting
            return ApprovalView(approval: approval, action: action, kind: kind, label: press?.label ?? "")
        }
    }
}
