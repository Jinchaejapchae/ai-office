import AppKit
import Foundation
import SwiftUI

// MARK: - 말풍선과 카드

@MainActor
final class ImageLoader: ObservableObject {
    @Published var image: NSImage? = nil
}

struct AuthenticatedImageView: View {
    @EnvironmentObject var store: OfficeStore
    let urlPath: String
    @StateObject private var loader = ImageLoader()

    var body: some View {
        Group {
            if let image = loader.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 320, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 80, height: 60)
            }
        }
        .task(id: urlPath) {
            if let data = await store.fetchAttachmentData(path: urlPath),
               let img = NSImage(data: data) {
                loader.image = img
            }
        }
    }
}

struct AgentActivityTrayView: View {
    @EnvironmentObject var store: OfficeStore
    let pending: [ChatItem]

    private func phaseText(for item: ChatItem, elapsed: Int) -> String {
        let msg = (item.message ?? "").lowercased()
        let isSearch = msg.contains("검색") || msg.contains("조사") || msg.contains("찾") || msg.contains("자료")
        let stages: [String]
        if item.source == "gemini" || isSearch {
            stages = ["자료 검색 중", "핵심 내용 정리 중", "답변 다듬는 중"]
        } else if item.source == "claude" {
            stages = ["요청 분석 중", "작업 처리 중", "답변 정리 중"]
        } else if item.source == "antigravity" {
            stages = ["구조 파악 중", "기술 검토 · 작업 중", "결과 정리 중"]
        } else if item.source == "muse" {
            stages = ["안건 확인 중", "역할 조율 중", "정리 작성 중"]
        } else {
            stages = ["내용 확인 중", "작업 진행 중", "답변 정리 중"]
        }
        let idx = min(stages.count - 1, max(0, elapsed / 7))
        return stages[idx]
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let uniqueAgents: [ChatItem] = {
                var seen: Set<String> = []
                var out: [ChatItem] = []
                for it in pending {
                    if !seen.contains(it.source) {
                        seen.insert(it.source)
                        out.append(it)
                    }
                }
                return out
            }()
            let primaryItem = uniqueAgents.first
            let started = uniqueAgents.compactMap { TimeHelper.parse($0.created_at) }.min() ?? context.date
            let elapsed = max(0, Int(context.date.timeIntervalSince(started)))
            let accent = primaryItem.map { OfficeCatalog.accent(for: $0.source) } ?? Color.accentColor
            let summaryText: String = {
                if uniqueAgents.count == 1, let first = primaryItem {
                    return "\(OfficeCatalog.displayName(for: first.source)) · \(phaseText(for: first, elapsed: elapsed))"
                }
                let names = uniqueAgents.prefix(3).map { OfficeCatalog.displayName(for: $0.source) }.joined(separator: ", ")
                return "\(names) 작업 중 (\(uniqueAgents.count)명)"
            }()

            HStack(spacing: 8) {
                SmoothWaveDotsView(color: accent)

                HStack(spacing: -4) {
                    ForEach(uniqueAgents.prefix(3)) { item in
                        AgentAvatarBadge(source: item.source, size: 16, isBusy: true)
                    }
                }

                Text(summaryText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if elapsed > 0 {
                    Text("· \(elapsed)초")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                if elapsed >= 30 {
                    Text("· 평소보다 조금 걸리고 있어요")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Button {
                    Task { await store.cancelPendingItems(pending) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(store.isCancellingPending ? "중지 중…" : "중지")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(Color.red.opacity(0.12), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.red.opacity(0.32), lineWidth: 1))
                    .foregroundStyle(Color.red)
                }
                .buttonStyle(SnappyPressButtonStyle(scale: 0.94))
                .disabled(store.isCancellingPending)
                .help("무한 대기 중인 지시를 즉시 중지")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04), in: Capsule())
        }
    }
}

struct MessageRowView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.feedContentWidth) private var feedContentWidth
    let item: ChatItem

    /// 비서 답 말풍선 최대 폭: 대화 영역의 85%. 오른쪽 패널을 닫아 대화가 넓어지면 답도 같이 넓어진다.
    /// 아주 넓은 창에서 한 줄이 너무 길어지지 않게 1040pt에서 멈추고, 좁을 때는 예전 720pt 아래로 줄어든다.
    private var agentBubbleMaxWidth: CGFloat {
        guard feedContentWidth > 0 else { return 720 }
        return min(1040, max(360, (feedContentWidth * 0.85).rounded()))
    }

    private var isOwner: Bool { item.source == "web" }
    private var isPending: Bool {
        !isOwner && item.status == "pending" && (item.reply ?? "").isEmpty && (item.attachments ?? []).isEmpty
    }
    private var bodyText: String {
        if isOwner { return item.message ?? "" }
        if isPending { return "답변을 준비하고 있어요…" }
        return item.reply ?? ""
    }

    var body: some View {
        if item.kind == "conclusion", let concl = item.conclusion {
            ConclusionCardView(item: item, conclusion: concl)
        } else if item.kind == "summary" {
            SummaryCardView(item: item)
        } else if item.passed == true {
            HStack {
                Spacer()
                let t = TimeHelper.shortTime(item.replied_at ?? item.created_at)
                Text(t.isEmpty ? "\(OfficeCatalog.displayName(for: item.source)) 패스" : "\(OfficeCatalog.displayName(for: item.source)) 패스 · \(t)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
                Spacer()
            }
        } else {
            chatBubbleRow
        }
    }

    private var chatBubbleRow: some View {
        let timeInfo = TimeHelper.bubbleTimeLabel(item: item, isPending: isPending)

        return HStack(alignment: .top) {
            if isOwner { Spacer(minLength: 48) }

            VStack(alignment: isOwner ? .trailing : .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if !isOwner {
                        AgentAvatarBadge(source: item.source, size: 22)
                    }
                    Text(store.displayName(for: item.source))
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if !timeInfo.label.isEmpty {
                        Text(timeInfo.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .help(timeInfo.tooltip)
                    }

                    if !isPending {
                        Button {
                            let preview = String(bodyText.prefix(70))
                            store.replyTarget = ReplyDraft(
                                id: item.id,
                                senderName: store.displayName(for: item.source),
                                preview: preview
                            )
                        } label: {
                            Text("↩ 답글")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(SnappyPressButtonStyle(scale: 0.92))
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 6) {
                    if let q = item.reply_quote, let qText = q.text, !qText.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("↩ \(q.name ?? "이전 메시지")에게 답글")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            Text(qText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }

                    let codeArtifacts = store.codeArtifacts(for: item)
                    let cleanedText = store.cleanedText(for: item, rawBody: bodyText)
                    let hidePlaceholder = (cleanedText == "(첨부 파일)" && !(item.attachments ?? []).isEmpty)
                    if !hidePlaceholder && !cleanedText.isEmpty {
                        let contentParts = MessageRenderCache.parts(for: cleanedText)
                        ForEach(contentParts) { part in
                            switch part.kind {
                            case .codeBlock(let lang, let code):
                                CodeCardView(lang: lang, code: code)
                                    .environmentObject(store)
                            case .table(let tableData):
                                MarkdownTableView(table: tableData)
                            case .prose(let segments):
                                ForEach(segments) { seg in
                                    if seg.isEquation {
                                        EquationBlockView(latex: seg.rawLatex)
                                    } else {
                                        Text(seg.highlighted)
                                            .font(.system(size: 14))
                                            .foregroundStyle(isPending ? .secondary : .primary)
                                            .italic(isPending)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    } else if cleanedText.isEmpty && !codeArtifacts.isEmpty {
                        Text("시각화 결과물을 생성했습니다. 오른쪽 패널에서 확인하세요.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }

                    if !isOwner && !isPending && (item.source == "claude" || item.source == "antigravity") {
                        BridgeActionRowView(item: item)
                    }

                    if !codeArtifacts.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(codeArtifacts) { art in
                                HStack(spacing: 6) {
                                    Button {
                                        store.selectArtifact(art)
                                    } label: {
                                        Label("미리보기 · \(art.filename)", systemImage: art.iconName)
                                            .font(.caption.bold())
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        store.downloadArtifact(art)
                                    } label: {
                                        Image(systemName: "arrow.down.circle.fill")
                                            .font(.system(size: 15))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("파일 다운로드")
                                }
                            }
                        }
                    }

                    if let files = item.attachments, !files.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(files) { att in
                                let attArt = store.attachmentArtifact(itemID: item.id, attachmentID: att.id)
                                if att.kind == "image", let path = att.url {
                                    AuthenticatedImageView(urlPath: path)
                                        .onTapGesture {
                                            if let attArt { store.selectArtifact(attArt) }
                                        }
                                } else if attArt?.kind == .video || attArt?.kind == .audio || att.kind == "video" || att.kind == "audio" {
                                    InlineMediaPreviewView(
                                        attachment: att,
                                        artifact: attArt,
                                        isAudio: (attArt?.kind == .audio || att.kind == "audio")
                                    )
                                    .environmentObject(store)
                                } else {
                                    HStack(spacing: 6) {
                                        Button {
                                            if let attArt {
                                                store.selectArtifact(attArt)
                                            } else if let path = att.url, let url = store.attachmentFullURL(path) {
                                                NSWorkspace.shared.open(url)
                                            }
                                        } label: {
                                            Label(att.filename ?? "첨부 파일", systemImage: "doc")
                                                .font(.caption.bold())
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(Color.primary.opacity(0.07), in: Capsule())
                                        }
                                        .buttonStyle(.plain)

                                        if let attArt {
                                            Button {
                                                store.downloadArtifact(attArt)
                                            } label: {
                                                Image(systemName: "arrow.down.circle.fill")
                                                    .font(.system(size: 15))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                            .help("파일 다운로드")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, isOwner ? 13 : 13)
                .padding(.vertical, isOwner ? 9 : 10)
                .background {
                    // 그림자는 말풍선 모양에만 건다. 글자까지 포함한 뷰 전체에 걸면 말풍선마다 화면 밖 렌더가 한 번 더 돌아
                    // 패널을 여닫거나 스크롤할 때 메시지 수만큼 버벅인다.
                    let accent = store.themePreset.accentColor(colorScheme)
                    if isOwner {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        accent.opacity(colorScheme == .dark ? 0.28 : 0.18),
                                        accent.opacity(colorScheme == .dark ? 0.18 : 0.12),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .shadow(color: accent.opacity(colorScheme == .dark ? 0.20 : 0.11), radius: 8, x: 0, y: 2.5)
                    } else {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.92 : 0.96))
                            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.26 : 0.055), radius: 7, x: 0, y: 2.5)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: isOwner
                                    ? [
                                        Color.white.opacity(colorScheme == .dark ? 0.28 : 0.72),
                                        store.themePreset.accentColor(colorScheme).opacity(0.34),
                                    ]
                                    : [
                                        Color.white.opacity(colorScheme == .dark ? 0.16 : 0.92),
                                        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08),
                                    ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                )
                .padding(.leading, isOwner ? 0 : 28)
            }
            .frame(maxWidth: isOwner ? 580 : agentBubbleMaxWidth, alignment: isOwner ? .trailing : .leading)

            if !isOwner { Spacer(minLength: 24) }
        }
        .padding(.vertical, 3)
    }
}

struct ConclusionCardView: View {
    let item: ChatItem
    let conclusion: ConclusionData

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("결론 카드 · \(OfficeCatalog.displayName(for: item.source))")
                    .font(.headline)
                Spacer()
                Text(TimeHelper.fullTime(item.created_at))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let decided = conclusion.decided, !decided.isEmpty {
                Text("결정: \(decided.joined(separator: " / "))").font(.callout)
            }
            if let held = conclusion.held, !held.isEmpty {
                Text("보류: \(held.joined(separator: " / "))").font(.callout).foregroundStyle(.secondary)
            }
            if let owners = conclusion.owners?.values, !owners.isEmpty {
                Text("담당: \(owners.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
            }
            if let appr = conclusion.approval_needed, appr.needed {
                Text("대표님 승인 필요: \(appr.text ?? "확인 필요")")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
        .padding(.vertical, 4)
    }
}

struct SummaryCardView: View {
    let item: ChatItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("대화 요약")
                    .font(.headline)
                Spacer()
                Text(TimeHelper.fullTime(item.replied_at ?? item.created_at))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(item.reply ?? "요약을 준비하고 있어요…")
                .font(.callout)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 1))
        .padding(.vertical, 4)
    }
}
