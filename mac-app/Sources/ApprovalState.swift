import Foundation

// 승인 카드가 아직 답을 기다리는지 대화만 보고 판정한다.
// 웹앱(ai-office-web/app.js)의 computeApprovalViews와 같은 규칙이다. 한쪽을 고치면 다른 쪽도 고친다.

struct ApprovalMessage {
    var id: String
    var seq: Int = 0
    var source: String
    var message: String = ""
    var reply: String = ""
    var status: String = ""
    var target: String? = nil
    var createdMs: Int = 0
    var repliedMs: Int = 0
    var passed: Bool = false
    var cancelled: Bool = false
    /// 답글이나 첨부가 붙은 글. 워커에는 글이 더 붙어서 가므로 승인으로 인정되지 않는다.
    var hasExtras: Bool = false

    /// 카드가 나온 때
    var shownMs: Int { repliedMs > 0 ? repliedMs : createdMs }
}

enum ApprovalAction: String {
    case work = "로컬 작업 승인 대기"
    case publish = "PR 올리기 대기"
    case merge = "PR 머지 대기"

    var title: String {
        switch self {
        case .work: return "로컬 작업 승인"
        case .publish: return "PR 올리기"
        case .merge: return "PR 머지"
        }
    }
    var okCommand: String {
        switch self {
        case .work: return "승인"
        case .publish: return "올려"
        case .merge: return "머지"
        }
    }
    var okLabel: String {
        switch self {
        case .work: return "승인 · 바로 실행"
        case .publish: return "PR 올리기"
        case .merge: return "PR 머지"
        }
    }
    var noCommand: String { self == .work ? "취소" : "유지" }
    var noLabel: String {
        switch self {
        case .work: return "거부"
        case .publish: return "로컬 유지"
        case .merge: return "나중에"
        }
    }
}

struct ApprovalBanner: Equatable {
    let action: ApprovalAction
    let scope: String
    /// 카드의 작업 번호. 버튼이 이 번호를 함께 보내고, 워커는 번호가 다른 답을 실행하지 않는다. 옛 카드에는 없다.
    var taskID: String = ""
    var isLocalTask: Bool { scope == "격리 작업 폴더" }
    func command(accept: Bool) -> String {
        (accept ? action.okCommand : action.noCommand) + (taskID.isEmpty ? "" : " #\(taskID)")
    }
}

enum ApprovalKind: String {
    case waiting   // 버튼을 보인다
    case sent      // 답을 전달하는 중
    case done      // 워커가 답을 받음
    case blocked   // 같은 비서의 코딩 작업이 먼저 답을 받는다
    case busy      // 같은 비서가 앞선 답을 처리하는 중
    case checking  // 옛 대화를 다 확인하기 전
    case unclear   // 앞선 답이 전달됐는지 알 수 없다
}

struct ApprovalView: Equatable {
    let itemID: String
    let source: String
    let banner: ApprovalBanner
    var kind: ApprovalKind
    var label: String = ""
    var unsure: Bool = false
    var answeredMs: Int = 0
}

/// 방금 누른 답. 대화에 그 답이 보이면 대화를 따른다.
struct ApprovalPress {
    let label: String
    let atMs: Int
    let feedMs: Int
}

enum ApprovalRules {
    static let sendGraceMs = 15000
    static let unclearText = "앞선 답이 전달됐는지 확실하지 않아요. 다시 요청해 주세요"

    private static func regex(_ pattern: String, ignoreCase: Bool = true) -> NSRegularExpression {
        // 아래에 적힌 고정 문구만 들어온다
        try! NSRegularExpression(pattern: pattern, options: ignoreCase ? [.caseInsensitive] : [])
    }
    private static func words(_ parts: String...) -> NSRegularExpression {
        regex("^(?:\(parts.joined(separator: "|")))[!.~?\\s]*$")
    }
    private static func matches(_ re: NSRegularExpression, _ text: String) -> Bool {
        re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // 워커가 붙이는 안내 줄(**로컬 작업 승인 대기** (`저장소`…)만 카드로 본다. 설명 글에 같은 말이 나와도 카드가 아니다.
    private static let bannerRe = regex(#"\*\*(로컬 작업 승인 대기|PR 올리기 대기|PR 머지 대기)\*\*\s*\(`([^`]+)`(?: · 작업 번호 `#([2-9a-hjkmnp-z]{5})`)?"#, ignoreCase: false)

    private static let numberRe = regex(#"^([\s\S]*)#([2-9a-hjkmnp-z]{5})$"#)
    private static let answerEndRe = regex(#"[\s)\]`*!.~?]+$"#)
    private static let openEndRe = regex(#"[\s(\[`*]+$"#)
    private static let labelEndRe = regex("(?:작업 ?)?번호$")

    /// "승인 #k7q2m" → ("승인", "k7q2m"). 워커의 approval_ids.py split_id와 같아야 한다.
    static func splitTaskID(_ text: String) -> (words: String, taskID: String) {
        func cut(_ re: NSRegularExpression, _ s: String) -> String {
            re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.utf16.count <= 120, body.contains("#") else { return (body, "") }
        let core = cut(answerEndRe, body)
        guard let m = numberRe.firstMatch(in: core, range: NSRange(core.startIndex..., in: core)) else { return (body, "") }
        let ns = core as NSString
        let words = cut(openEndRe, cut(labelEndRe, cut(openEndRe, ns.substring(with: m.range(at: 1)))))
        return words.isEmpty ? (body, "") : (words, ns.substring(with: m.range(at: 2)).lowercased())
    }

    // 아래 말 목록은 claude_bridge.py의 *_REPLY_RE, local_task_runner.py의 APPROVAL_RE·CANCEL_RE와 같아야 한다.
    private static let cancelWords = #"취소(?:해|해줘|합니다)?|아니|아니요|중단(?:해)?|안\s*할게|하지\s*마|그만|cancel|no|n|stop|abort"#
    private static let keepWords = #"유지(?:해|해줘)?|로컬\s*유지|나중에|닫기|그냥\s*둬|놔둬|keep|later"#
    private static let localTaskRe = words(
        "승인|승인해|승인해줘|승인할게|진행|진행해|진행해줘|실행|실행해|실행해줘|허용|허용해|허용해줘|허용할게",
        #"권한\s*(?:줄게|줄게요|허용|허용해|허용해줘|허용할게|드릴게|드릴게요|줄\s*테니\s*(?:진행해|실행해|해줘)?)"#,
        #"ok|okay|yes|approve|approved|allow|go|ㅇㅇ|응|좋아|해줘|그렇게\s*해"#,
        #"취소|취소해|취소해줘|중단|중지|그만|아니|안\s*해|하지\s*마|cancel|no|stop"#)
    private static let workRe = words(
        #"승인(?:해|해줘|합니다)?|진행(?:해|해줘|하세요|하자)?|실행(?:해|해줘)?|바로\s*(?:실행|진행|해줘|고쳐줘)"#,
        "응|어|ㅇㅇ|ㅇㅋ|오케이|좋아|해줘|고쳐줘|수정해줘|ok|okay|yes|y|go|proceed|approve|approved|run", cancelWords)
    private static let publishRe = words(
        #"올려(?:줘|주세요)?|푸시(?:해|해줘)?|pr\s*(?:올려|올려줘|올리기|생성|만들어|만들어줘)|push|pr"#,
        #"(?:올리고|푸시하고|pr\s*올리고)\s*머지(?:해|해줘)?|push\s*(?:and|&)\s*merge"#, keepWords, cancelWords)
    private static let mergeRe = words(
        #"머지(?:해|해줘|합니다)?|pr\s*머지(?:해|해줘)?|병합(?:해|해줘)?|merge"#, keepWords, cancelWords)
    private static func answerRe(_ banner: ApprovalBanner) -> NSRegularExpression {
        if banner.isLocalTask { return localTaskRe }
        switch banner.action {
        case .work: return workRe
        case .publish: return publishRe
        case .merge: return mergeRe
        }
    }

    private static let leadRe = regex(#"^\s*(?:@(?:클로드|자비스|claude|안티그래비티|안티|antigravity|전체|모두|all)\s*)+"#)
    private static let toClaudeRe = regex("@(?:claude|클로드|자비스|전체|모두|all)")
    private static let toAntigravityRe = regex("@(?:antigravity|안티그래비티|안티|전체|모두|all)")
    // 맥북이 꺼져 영상을 못 받거나 답을 못 만들었으면 작업이 계속 기다릴 수 있다.
    private static let stillWaitingRe = regex(
        #"^(?:유튜브 영상은 (?:비서실 주인의 맥북이|한 번에)|지시는 잘 받았어요\. 그런데 지금은 답을 만들지 못했어요)"#, ignoreCase: false)

    static func banner(in text: String) -> ApprovalBanner? {
        guard text.contains("대기**") else { return nil }
        let ns = text as NSString
        guard let m = bannerRe.matches(in: text, range: NSRange(location: 0, length: ns.length)).last,
              let action = ApprovalAction(rawValue: ns.substring(with: m.range(at: 1))) else { return nil }
        let number = m.range(at: 3)
        return ApprovalBanner(
            action: action, scope: ns.substring(with: m.range(at: 2)),
            taskID: number.location == NSNotFound ? "" : ns.substring(with: number))
    }

    private struct Slot: Hashable {
        let source: String
        let local: Bool
    }

    private struct Card {
        let item: ApprovalMessage
        let banner: ApprovalBanner
        var slot: Slot { Slot(source: item.source, local: banner.isLocalTask) }
    }

    private static func cards(in items: [ApprovalMessage]) -> [Card] {
        items.compactMap { item in
            guard item.source == "claude" || item.source == "antigravity", let b = banner(in: item.reply) else { return nil }
            return Card(item: item, banner: b)
        }
    }

    private static func state(
        _ card: Card, _ items: [ApprovalMessage], _ cards: [Card], _ presses: [String: ApprovalPress], nowMs: Int
    ) -> ApprovalView {
        let src = card.item.source
        let toRe = src == "antigravity" ? toAntigravityRe : toClaudeRe
        let re = answerRe(card.banner)
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let owner = items.filter { it in
            it.source == "web" && it.createdMs > card.item.shownMs
                && (matches(toRe, it.message) || (!trimmed(it.message).hasPrefix("@") && it.target == src))
        }
        // 릴레이는 답과 동시에 그 비서의 차례를 만든다.
        func freshTurn(_ it: ApprovalMessage) -> ApprovalMessage? {
            items.first { $0.source == src && $0.createdMs >= it.createdMs && $0.createdMs - it.createdMs <= 2000 }
        }
        var press = presses[card.item.id]
        // 워커가 받았다는 근거가 없으면 waiting이다. 잘못 사라지는 것보다 한 번 더 보이는 편이 낫다.
        var view = ApprovalView(itemID: card.item.id, source: src, banner: card.banner, kind: .waiting)
        for it in owner {
            let text = trimmed(it.message)
            let (answer, taskID) = splitTaskID(leadRe.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""))
            if !taskID.isEmpty && taskID != card.banner.taskID { continue } // 다른 카드에 한 답
            if !matches(re, answer) || it.hasExtras { continue }
            let at = it.createdMs
            if let p = press, at >= p.feedMs { press = nil }
            // 그때 코딩 작업이 기다리고 있었다면 번호 없는 답은 코딩 작업의 것이다.
            if card.banner.isLocalTask && taskID.isEmpty && repoWaiting(src, at, items, cards, presses, nowMs: nowMs) { continue }
            // 차례가 없으면 앞선 차례에 합쳐져 승인으로 인정되지 않은 것이다.
            guard let turn = freshTurn(it) else { view.kind = .waiting; view.label = ""; view.unsure = true; continue }
            let reply = trimmed(turn.reply)
            if turn.status == "pending" && reply.isEmpty {
                view.kind = .sent; view.label = answer; view.unsure = true
                continue
            }
            // 답이 오기 전에 보낸 다른 말이 자기 차례를 못 얻었으면 승인과 한 덩어리로 전달됐을 수 있다.
            let merged = owner.contains {
                $0.id != it.id && $0.createdMs > at && $0.createdMs < turn.repliedMs && freshTurn($0) == nil
            }
            if merged || turn.passed || turn.cancelled || reply.isEmpty || matches(stillWaitingRe, reply) {
                view.kind = .waiting; view.label = ""; view.unsure = true
                continue
            }
            view.kind = .done; view.label = answer; view.unsure = false; view.answeredMs = at
            return view
        }
        if let p = press, nowMs - p.atMs < sendGraceMs {
            view.kind = .sent; view.label = p.label; view.unsure = true
        }
        return view
    }

    private static func repoWaiting(
        _ source: String, _ at: Int, _ items: [ApprovalMessage], _ cards: [Card],
        _ presses: [String: ApprovalPress], nowMs: Int
    ) -> Bool {
        guard let card = cards.last(where: {
            $0.item.source == source && !$0.banner.isLocalTask && $0.item.shownMs < at
        }) else { return false }
        let v = state(card, items, cards, presses, nowMs: nowMs)
        return v.kind != .done || v.answeredMs >= at
    }

    /// 비서마다 코딩 작업(저장소)과 격리 폴더 작업을 따로 하나씩 들고 있다. 칸마다 가장 최근 카드만 결과에 담는다.
    /// items는 오래된 것부터. historyComplete는 이 세션의 맨 처음 대화까지 들어 있다는 뜻이다.
    static func views(
        _ items: [ApprovalMessage], presses: [String: ApprovalPress] = [:], historyComplete: Bool, nowMs: Int
    ) -> [ApprovalView] {
        let all = cards(in: items)
        var latest: [Slot: Card] = [:]
        for card in all { latest[card.slot] = card }
        var states = latest.mapValues { state($0, items, all, presses, nowMs: nowMs) }
        // 코딩 작업이 기다리는 동안 짧은 답은 코딩 작업이 먼저 받으므로 같은 비서의 격리 폴더 카드는 잠근다.
        // 번호가 있는 카드는 섞이지 않으므로 잠그지 않는다.
        for source in ["claude", "antigravity"] {
            let local = Slot(source: source, local: true), repo = Slot(source: source, local: false)
            guard let localView = states[local], localView.kind == .waiting else { continue }
            let numbered = !localView.banner.taskID.isEmpty
            guard let repoView = states[repo] else {
                if !historyComplete && !numbered { states[local]?.kind = .checking }
                continue
            }
            if repoView.kind == .done { continue }
            if !numbered { states[local]?.kind = .blocked }
            // 코딩 작업이 이미 처리됐을지도 모르면 그 버튼이 격리 폴더 작업을 승인해 버릴 수 있어 둘 다 잠근다.
            if repoView.kind == .waiting && repoView.unsure {
                if repoView.banner.taskID.isEmpty { states[repo]?.kind = .unclear }
                if !numbered { states[local]?.kind = .unclear }
            }
        }
        // 비서가 앞선 답을 처리하는 동안 또 누르면 두 답이 한 덩어리로 전달돼 둘 다 놓친다. 끝날 때까지 다른 카드를 잠근다.
        let busy = Set(states.values.filter { $0.kind == .sent }.map(\.source))
        for (slot, view) in states where view.kind == .waiting && busy.contains(slot.source) { states[slot]?.kind = .busy }
        let order = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { $1 })
        return states.values.sorted { (order[$0.itemID] ?? 0) < (order[$1.itemID] ?? 0) }
    }
}
