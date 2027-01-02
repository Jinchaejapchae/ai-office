import SwiftUI

/// 창 폭에 맞춰 세션 목록·대화·작업 패널 중 무엇을 얼마나 넓게 보일지 정한다.
/// 셋의 최소 폭 합이 창보다 넓으면 화면 전체가 가운데로 밀려 양쪽이 잘린다. 그 전에 패널을 줄이고, 그래도 모자라면 숨긴다.
enum PaneLayout {
    enum Pane { case sessions, workspace }

    /// 창 폭으로만 정해지는 단계. 이 값이 바뀔 때만 화면을 다시 짜서, 창을 끄는 동안 매 프레임 다시 그리지 않는다.
    enum Room: Equatable {
        case both      // 세션 목록 + 대화 + 작업 패널
        case one       // 대화 옆에 하나만
        case chatOnly  // 대화 옆에 작업 패널은 못 들어간다(가장 좁은 세션 목록만 들어간다)
    }

    struct Visible: Equatable {
        var sessions: Bool
        var workspace: Bool
        /// 옆에 둘 자리가 없어 작업 패널을 창 전체에 덮어 보여 준다.
        var workspaceCovers: Bool = false
    }

    static let handle: CGFloat = 6
    static let sessionsRange: ClosedRange<CGFloat> = 190...320
    static let workspaceRange: ClosedRange<CGFloat> = 320...720

    /// 세션 목록만 있을 때는 창의 최소 폭(520)에서도 나란히 보이도록 대화 칸을 조금 더 줄일 수 있다.
    static func chatMin(workspace: Bool) -> CGFloat { workspace ? 380 : 320 }

    static func room(_ width: CGFloat) -> Room {
        let oneWidth = chatMin(workspace: true) + workspaceRange.lowerBound + handle
        if width <= 0 || width >= oneWidth + sessionsRange.lowerBound + handle { return .both }
        return width >= oneWidth ? .one : .chatOnly
    }

    /// front: 자리가 모자랄 때 사용자가 방금 연 패널. 없으면 세션 목록이 먼저다.
    static func visible(_ room: Room, sessions: Bool, workspace: Bool, front: Pane?) -> Visible {
        switch room {
        case .both:
            return Visible(sessions: sessions, workspace: workspace)
        case .one:
            guard sessions && workspace else { return Visible(sessions: sessions, workspace: workspace) }
            return Visible(sessions: front != .workspace, workspace: front == .workspace)
        case .chatOnly:
            return Visible(sessions: sessions, workspace: false, workspaceCovers: workspace && front == .workspace)
        }
    }

    /// 실제로 보이는 폭. 작업 패널을 먼저 줄이고, 그다음 세션 목록을 줄인다.
    static func widths(window: CGFloat, visible: Visible, sessions: CGFloat, workspace: CGFloat)
        -> (sessions: CGFloat, workspace: CGFloat, chat: CGFloat) {
        let chat = chatMin(workspace: visible.workspace)
        var left = window
        var s: CGFloat = 0
        var w: CGFloat = 0
        if visible.sessions {
            let reserved = chat + (visible.workspace ? workspaceRange.lowerBound + handle : 0) + handle
            s = min(sessions, max(sessionsRange.lowerBound, window - reserved))
            left -= s + handle
        }
        if visible.workspace {
            w = min(workspace, max(workspaceRange.lowerBound, left - chat - handle))
            left -= w + handle
        }
        return (s, w, max(chat, left))
    }
}

/// 세션 목록·대화·작업 패널을 `PaneLayout.widths`대로 나란히 놓는다. 자기 크기는 늘 창이 준 크기라서 밖으로 넘치지 않는다.
/// 창을 끄는 동안에도 화면을 다시 만들지 않고 자리만 다시 잡는다.
struct PaneRow: Layout {
    let visible: PaneLayout.Visible
    let sessionsWidth: CGFloat
    let workspaceWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 1180, height: 780))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = PaneLayout.widths(window: bounds.width, visible: visible, sessions: sessionsWidth, workspace: workspaceWidth)
        var columns: [CGFloat] = []
        if visible.sessions { columns.append(w.sessions + PaneLayout.handle) }
        columns.append(w.chat)
        if visible.workspace { columns.append(w.workspace + PaneLayout.handle) }
        var x = bounds.minX
        for (view, width) in zip(subviews, columns) {
            view.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}
