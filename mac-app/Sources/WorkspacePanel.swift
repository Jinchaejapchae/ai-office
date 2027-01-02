import AppKit
import Foundation
import SwiftUI

// MARK: - Right Workspace Panel (시각화 · 파일 미리보기 + 협업 보드)

struct WorkspacePanelView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $store.workspaceTab) {
                    ForEach(WorkspaceTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    withAnimation(OfficeMotion.sidebar) {
                        store.showWorkspace = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(SnappyPressButtonStyle(scale: 0.88))
                .help("오른쪽 패널 닫기")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(store.themePreset.chromeBackground(colorScheme))

            Divider()

            Group {
                if store.workspaceTab == .preview {
                    WorkspacePreviewTab()
                        .environmentObject(store)
                        .transition(.opacity)
                } else if store.workspaceTab == .files {
                    WorkspaceFilesListTab()
                        .environmentObject(store)
                        .transition(.opacity)
                } else {
                    WorkspaceBoardTab()
                        .environmentObject(store)
                        .transition(.opacity)
                }
            }
            .animation(OfficeMotion.fast, value: store.workspaceTab)
        }
        .background(store.themePreset.sidebarBackground(colorScheme))
    }
}

struct WorkspacePreviewTab: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        let list = store.artifacts
        let current = store.selectedArtifact
        return VStack(spacing: 0) {
            if list.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("시각화 · 파일 미리보기")
                        .font(.headline)
                    Text("비서에게 그래프·시각화·HTML·코드·문서 제작을 요청하거나 파일을 첨부하면 이곳에서 바로 미리보고 다운로드할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                    if !store.dismissedArtifactIDs.isEmpty {
                        Button("닫은 파일 다시 보기") {
                            store.dismissedArtifactIDs.removeAll()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                let recentTop3: [WorkspaceArtifact] = {
                    var top = Array(list.prefix(3))
                    if let cur = current, !top.contains(where: { $0.id == cur.id }) {
                        top = [cur] + Array(list.filter { $0.id != cur.id }.prefix(2))
                    }
                    return top
                }()
                HStack(spacing: 6) {
                    ForEach(recentTop3) { art in
                        let isSelected = (art.id == current?.id)
                        HStack(spacing: 4) {
                            Button {
                                store.selectArtifact(art)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: art.iconName)
                                        .font(.caption2)
                                    Text(art.filename)
                                        .font(.caption.bold())
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.dismissArtifact(art)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 15, height: 15)
                            }
                            .buttonStyle(.plain)
                            .help("\(art.filename) 탭에서 숨기기")
                        }
                        .padding(.leading, 10)
                        .padding(.trailing, 6)
                        .padding(.vertical, 5)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    }

                    Spacer(minLength: 4)

                    if list.count > 3 {
                        Button {
                            store.workspaceTab = .files
                        } label: {
                            Text("전체 \(list.count)개 →")
                                .font(.caption2.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("파일 목록 탭에서 전체 파일 보기 및 관리")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()

                if let art = current {
                    HStack(spacing: 8) {
                        AgentAvatarBadge(source: art.source, size: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(art.filename)
                                .font(.system(size: 12.5, weight: .bold))
                                .lineLimit(1)
                            Text("\(OfficeCatalog.displayName(for: art.source)) · \(art.language.uppercased())")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if art.inlineContent != nil {
                            Button {
                                store.copyArtifactContent(art)
                            } label: {
                                Label("복사", systemImage: "doc.on.doc")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        if art.isVisualWeb {
                            Button {
                                store.openArtifactInBrowser(art)
                            } label: {
                                Label("브라우저", systemImage: "safari")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        if list.count >= 2 {
                            Button {
                                store.downloadAllArtifactsAsZip()
                            } label: {
                                Label("ZIP 묶음", systemImage: "archivebox")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .help("모든 결과물·파일을 하나의 ZIP으로 저장")
                        }
                        Button {
                            store.downloadArtifact(art)
                        } label: {
                            Label("다운로드", systemImage: "arrow.down.to.line")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .controlBackgroundColor))

                    Divider()

                    artifactBody(for: art)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear { store.ensureSelectedAttachmentLoaded() }
                        .onChange(of: art.id) { _, _ in store.ensureSelectedAttachmentLoaded() }
                }
            }
        }
    }

    @ViewBuilder
    private func artifactBody(for art: WorkspaceArtifact) -> some View {
        if let inline = art.inlineContent {
            if let hid = store.offloadedHTMLArtifactID(in: inline) {
                if let loadedHTML = store.loadedHTMLArtifacts[hid] {
                    HTMLPreviewWebView(
                        renderKey: "\(art.id)-\(hid)",
                        htmlString: ArtifactExtractor.wrapHTML(for: art, rawText: loadedHTML),
                        pdfData: nil
                    )
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("시각화 원본 불러오는 중…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: hid) {
                        await store.loadOffloadedHTMLArtifactIfNeeded(hid)
                    }
                }
            } else if art.isVisualWeb {
                HTMLPreviewWebView(
                    renderKey: art.id,
                    htmlString: ArtifactExtractor.wrapHTML(for: art, rawText: inline),
                    pdfData: nil
                )
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(inline)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            }
        } else if store.isLoadingPreview && store.previewAttachmentID == art.id {
            VStack(spacing: 8) {
                ProgressView()
                Text("파일 불러오는 중…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.previewAttachmentID == art.id, let data = store.previewAttachmentData {
            if art.kind == .image, let nsImg = NSImage(data: data) {
                ScrollView([.vertical, .horizontal]) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(14)
                }
            } else if art.kind == .video {
                NativeMediaPlayerView(
                    renderKey: art.id,
                    filename: art.filename,
                    data: data,
                    isAudio: false
                )
                .background(Color.black)
                .padding(10)
            } else if art.kind == .audio {
                VStack(spacing: 14) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.accentColor)
                    Text(art.filename)
                        .font(.callout.bold())
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    NativeMediaPlayerView(
                        renderKey: art.id,
                        filename: art.filename,
                        data: data,
                        isAudio: true
                    )
                    .frame(maxWidth: 420)
                    .frame(height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if art.kind == .pdf {
                HTMLPreviewWebView(renderKey: art.id, htmlString: nil, pdfData: data)
            } else if art.kind == .zip {
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("ZIP 압축 파일 내용 미리보기", systemImage: "archivebox")
                            .font(.callout.bold())
                        Text(store.inspectZipListing(data))
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                }
            } else if art.isVisualWeb, let text = String(data: data, encoding: .utf8) {
                HTMLPreviewWebView(
                    renderKey: art.id,
                    htmlString: ArtifactExtractor.wrapHTML(for: art, rawText: text),
                    pdfData: nil
                )
            } else if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    Text(text)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("\(art.filename) (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))")
                        .font(.callout.bold())
                    Text("이 파일 형식은 직접 미리보기가 지원되지 않습니다. 위 '다운로드' 버튼으로 저장해 열어 보세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            }
        } else {
            VStack(spacing: 8) {
                Text("파일을 클릭해 미리보기를 불러오세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("불러오기") { store.selectArtifact(art) }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct WorkspaceBoardTab: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        let pendingSources = Set(store.pendingItems.map { item in item.source })
        let conclusions = store.items.filter { item in item.kind == "conclusion" && item.conclusion != nil }
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let lastConcl = conclusions.last, let data = lastConcl.conclusion {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("최근 결론 · 통합 결과")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        ConclusionCardView(item: lastConcl, conclusion: data)
                    }
                }

                Text("참여 비서 현황 (\(store.activeDisplayAgents.count)명)")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                ForEach(store.activeDisplayAgents) { agent in
                    let isBusy = pendingSources.contains(agent.id)
                    let lastReply = store.items.last(where: { item in
                        item.source == agent.id && !(item.reply ?? "").isEmpty
                    })
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            AgentAvatarBadge(source: agent.id, size: 26)
                            Text(agent.displayName)
                                .font(.system(size: 13, weight: .bold))
                            Spacer()
                            Text(isBusy ? "작업 중" : (lastReply != nil ? "완료" : "대기"))
                                .font(.caption2.bold())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    (isBusy ? Color.orange : (lastReply != nil ? Color.green : Color.secondary)).opacity(0.15),
                                    in: Capsule()
                                )
                                .foregroundStyle(isBusy ? .orange : (lastReply != nil ? .green : .secondary))
                        }
                        if let rep = lastReply?.reply {
                            let summary = ArtifactExtractor.stripVisualBlocks(from: rep)
                            Text(summary.isEmpty ? "시각화 결과물을 생성했습니다." : summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        } else {
                            Text("아직 발언이 없습니다.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(11)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(agent.accent.opacity(isBusy ? 0.45 : 0.18), lineWidth: 1)
                    )
                }
            }
            .padding(14)
        }
    }
}
