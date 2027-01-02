import AppKit
import Foundation
import SwiftUI

private struct PaneResizeHandle: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let direction: CGFloat // +1 for left sidebar, -1 for right sidebar
    let shownWidth: CGFloat // 좁은 창에서는 width보다 좁게 보인다. 끌기는 보이는 폭에서 시작한다.
    @State private var dragStartWidth: CGFloat? = nil
    @State private var isHovering: Bool = false

    var body: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(isHovering ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.10))
                .frame(width: isHovering ? 2 : 1)
                .animation(OfficeMotion.fast, value: isHovering)
        }
        .frame(width: 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = min(width, max(range.lowerBound, shownWidth))
                    }
                    let base = dragStartWidth ?? width
                    let proposed = base + value.translation.width * direction
                    width = min(range.upperBound, max(range.lowerBound, proposed))
                }
                .onEnded { _ in
                    dragStartWidth = nil
                }
        )
    }
}

// MARK: - Main Room View

struct ContentView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var sessionsWidth: CGFloat = 225
    @State private var workspaceWidth: CGFloat = 440
    @State private var showModelPopover: Bool = false
    @State private var showCodingPopover: Bool = false
    @State private var windowWidth: CGFloat = 0
    /// 창 가장자리를 끄는 중이면 windowWidth를 매 프레임 바꾸지 않는다. 바꿀 때마다 화면 전체를 다시 그려서 버벅인다.
    @State private var isWindowLiveResizing: Bool = false

    /// 창 폭이 어느 단계인지. 창을 끄는 중에도 바로 바꾼다(단계가 바뀔 때만 다시 그린다).
    @State private var room: PaneLayout.Room = .both

    private var visiblePanes: PaneLayout.Visible {
        PaneLayout.visible(room, sessions: store.showSessions, workspace: store.showWorkspace, front: store.frontPane)
    }

    private var paneWidths: (sessions: CGFloat, workspace: CGFloat, chat: CGFloat) {
        PaneLayout.widths(window: windowWidth, visible: visiblePanes, sessions: sessionsWidth, workspace: workspaceWidth)
    }

    /// 보이면 닫고, 안 보이면(좁아서 숨은 것도) 연다.
    private func togglePane(_ pane: PaneLayout.Pane) {
        let shown = visiblePanes
        let isShown = pane == .sessions ? shown.sessions && !shown.workspaceCovers : shown.workspace || shown.workspaceCovers
        withAnimation(OfficeMotion.sidebar) {
            if pane == .sessions { store.showSessions = !isShown } else { store.showWorkspace = !isShown }
            // 세션 목록을 닫으면 대화만 남긴다. 자리가 없어 숨어 있던 작업 패널이 대신 튀어나오지 않게 한다.
            if pane == .sessions && isShown && !shown.workspace { store.showWorkspace = false }
            store.frontPane = isShown ? nil : pane
        }
    }

    /// 사이드바가 다 열리고 닫힌 뒤의 대화 칸 폭. 스프링 중간값이 아니라 끝값이라 토글할 때 한 번만 바뀐다.
    /// 말풍선 폭을 이 값으로 미리 맞춰 두면 사이드바가 움직이는 동안 글자를 다시 줄바꿈하지 않는다.
    private var targetChatWidth: CGFloat {
        guard windowWidth > 0 else { return 0 }
        return paneWidths.chat
    }

    var body: some View {
        let panes = visiblePanes
        let widths = paneWidths
        ZStack {
            PaneRow(visible: panes, sessionsWidth: sessionsWidth, workspaceWidth: workspaceWidth) {
                if panes.sessions {
                    HStack(spacing: 0) {
                        SessionSidebarView()
                            .environmentObject(store)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        PaneResizeHandle(width: $sessionsWidth, range: PaneLayout.sessionsRange, direction: 1, shownWidth: widths.sessions)
                    }
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    .zIndex(1)
                }
                chatPane
                    .environment(\.feedTargetWidth, targetChatWidth)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if panes.workspace {
                    HStack(spacing: 0) {
                        PaneResizeHandle(width: $workspaceWidth, range: PaneLayout.workspaceRange, direction: -1, shownWidth: widths.workspace)
                        WorkspacePanelView()
                            .environmentObject(store)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(1)
                }
            }
            .clipped()
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            windowWidth = geo.size.width
                            room = PaneLayout.room(geo.size.width)
                        }
                        .onChange(of: PaneLayout.room(geo.size.width)) { _, r in
                            // 좁은 단계끼리 오갈 때는 방금 연 패널을 그대로 둔다
                            if r == .both || room == .both { store.frontPane = nil }
                            withAnimation(OfficeMotion.sidebar) { room = r }
                        }
                        .onChange(of: geo.size.width) { _, w in
                            if !isWindowLiveResizing { windowWidth = w }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { _ in
                            isWindowLiveResizing = true
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { _ in
                            isWindowLiveResizing = false
                            windowWidth = geo.size.width
                        }
                }
            )
            .animation(OfficeMotion.sidebar, value: panes)

            // 창이 좁아 옆에 둘 자리가 없을 때 연 작업 패널은 대화 위에 덮는다
            if panes.workspaceCovers {
                WorkspacePanelView()
                    .environmentObject(store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(10)
            }

            // 모델 / 코딩 팝오버 외부 클릭 시 부드러운 스프링 닫기
            if showModelPopover || showCodingPopover {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(OfficeMotion.snappy) {
                            showModelPopover = false
                            showCodingPopover = false
                        }
                    }
                    .zIndex(20)
            }

            // 모델 버튼 바로 왼쪽 바깥(세션 사이드바 쪽)으로 부드럽게 열리는 모델 팝오버
            if showModelPopover {
                let leftChatEdge: CGFloat = panes.sessions ? (widths.sessions + 6) : 0
                let modelLeading: CGFloat = panes.sessions ? max(10, leftChatEdge - 236 + 6) : 14
                let modelBottom: CGFloat = 96  // 버튼 위에 연다(카드가 넓어 옆으로 열면 버튼을 덮는다)
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        modelPopoverCard
                            .padding(.leading, modelLeading)
                            .padding(.bottom, modelBottom)
                        Spacer(minLength: 0)
                    }
                }
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .scale(scale: 0.90, anchor: panes.sessions ? .bottomTrailing : .bottomLeading))
                            .combined(with: .offset(x: panes.sessions ? 12 : 0, y: 6)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.94, anchor: panes.sessions ? .bottomTrailing : .bottomLeading))
                            .combined(with: .offset(x: panes.sessions ? 8 : 0, y: 4))
                    )
                )
                .zIndex(25)
            }

            // 코딩 버튼 바로 오른쪽 바깥(워크스페이스 쪽)으로 부드럽게 열리는 코딩 팝오버
            if showCodingPopover {
                let rightChatInset: CGFloat = panes.workspace ? (widths.workspace + 6) : 0
                let codingTrailing: CGFloat = panes.workspace ? max(10, rightChatInset - 276 + 6) : 14
                let codingBottom: CGFloat = panes.workspace ? 58 : 96
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        Spacer(minLength: 0)
                        codingPopoverCard
                            .padding(.trailing, codingTrailing)
                            .padding(.bottom, codingBottom)
                    }
                }
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .scale(scale: 0.90, anchor: panes.workspace ? .bottomLeading : .bottomTrailing))
                            .combined(with: .offset(x: panes.workspace ? -12 : 0, y: 6)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.94, anchor: panes.workspace ? .bottomLeading : .bottomTrailing))
                            .combined(with: .offset(x: panes.workspace ? -8 : 0, y: 4))
                    )
                )
                .zIndex(25)
            }

            // 설정창: 고불투명 Liquid Glass + 열기/닫기 스프링 애니메이션 모달
            if store.showSettings {
                Color.black.opacity(colorScheme == .dark ? 0.42 : 0.22)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(OfficeMotion.snappy) {
                            store.showSettings = false
                        }
                    }
                    .transition(.opacity)
                    .zIndex(40)

                SettingsPopoverView(onClose: {
                    withAnimation(OfficeMotion.snappy) {
                        store.showSettings = false
                    }
                })
                .environmentObject(store)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.96 : 0.98))
                )
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.20 : 0.92),
                                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.12),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                )
                .padding(10)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.52 : 0.20), radius: 30, x: 0, y: 14)
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .scale(scale: 0.92))
                            .combined(with: .offset(y: -14)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.95))
                            .combined(with: .offset(y: -8))
                    )
                )
                .zIndex(45)
            }
        }
        .animation(OfficeMotion.snappy, value: showModelPopover)
        .animation(OfficeMotion.snappy, value: showCodingPopover)
        .animation(OfficeMotion.snappy, value: store.showSettings)
        .onExitCommand {
            withAnimation(OfficeMotion.snappy) {
                if store.showSettings {
                    store.showSettings = false
                } else if showModelPopover || showCodingPopover {
                    showModelPopover = false
                    showCodingPopover = false
                }
            }
        }
        .navigationTitle("AI 비서실")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    togglePane(.sessions)
                } label: {
                    Label("세션", systemImage: "sidebar.left")
                }
                .help("왼쪽 세션 관리 목록 열기/닫기")
                Button {
                    store.showAgendas.toggle()
                } label: {
                    Label("안건", systemImage: "list.bullet.rectangle")
                }
                .popover(isPresented: $store.showAgendas, arrowEdge: .bottom) {
                    AgendasPopoverView().environmentObject(store)
                }
                .help("안건 목록")

                Button {
                    Task { await store.triggerInstantPoll() }
                } label: {
                    Label("즉시 확인", systemImage: store.isPollingNow ? "arrow.triangle.2.circlepath.circle.fill" : "bolt.fill")
                }
                .disabled(store.isPollingNow)
                .help("Antigravity · Claude · Gemini 대기 호출 즉시 확인")

                Button {
                    Task { await store.runDailyArchive() }
                } label: {
                    Label("일일 저장", systemImage: "tray.and.arrow.down")
                }
                .disabled(store.isArchiving)
                .help("오늘 대화 Vault · Google Drive 저장")

                Button {
                    withAnimation(OfficeMotion.snappy) {
                        showModelPopover = false
                        showCodingPopover = false
                        store.showSettings.toggle()
                    }
                } label: {
                    Label("설정", systemImage: "gearshape")
                }
                .help("회의 설정")

                Button {
                    togglePane(.workspace)
                } label: {
                    Label("워크스페이스", systemImage: "sidebar.right")
                }
                .help("오른쪽 시각화 · 파일 미리보기 패널 열기/닫기")
            }
        }
        .sheet(isPresented: $store.showDeleteSessionConfirm) {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.sessions.count <= 1 ? "세션 초기화" : "세션 삭제")
                    .font(.headline)
                Text(
                    store.sessions.count <= 1
                        ? "마지막 남은 세션('\(store.deleteSessionTarget?.title ?? "기본 회의실")')의 화면 대화를 비우고 새로 시작할까요?"
                        : "'\(store.deleteSessionTarget?.title ?? "")' 세션을 목록에서 삭제할까요?"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("취소") {
                        store.showDeleteSessionConfirm = false
                        store.deleteSessionTarget = nil
                    }
                    Button(store.sessions.count <= 1 ? "초기화" : "삭제", role: .destructive) {
                        Task { await store.confirmDeleteSession() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .sheet(isPresented: $store.showRenameSession) {
            VStack(alignment: .leading, spacing: 12) {
                Text("세션 이름 변경")
                    .font(.headline)
                TextField("세션 이름 입력", text: $store.renameSessionTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await store.commitRenameSession() } }
                HStack {
                    Spacer()
                    Button("취소") { store.showRenameSession = false }
                    Button("저장") { Task { await store.commitRenameSession() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.renameSessionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .sheet(isPresented: $store.showNewProjectSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("✨ 새 로컬 프로젝트 만들기")
                    .font(.headline)
                Text("영문·숫자·-·_로 이름을 입력하면 지시 후 승인 시 로컬 git 저장소가 자동 생성됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("예: my-memo-app", text: $store.newProjectNameInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { store.commitNewProjectSelection() }
                if !store.newProjectNameError.isEmpty {
                    Text(store.newProjectNameError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("취소") {
                        store.newProjectNameError = ""
                        store.showNewProjectSheet = false
                    }
                    Button("선택") { store.commitNewProjectSelection() }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.newProjectNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 360)
        }
        .sheet(isPresented: $store.needsAPIKey) {
            VStack(alignment: .leading, spacing: 12) {
                Text("AI 비서실 공유 키 입력")
                    .font(.headline)
                Text("입력한 키는 이 맥북의 ~/.config/ai-office/api_key (권한 600)에만 안전하게 저장됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("X-API-Key 붙여넣기", text: $store.apiKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { store.saveAPIKey(store.apiKeyInput) }
                HStack {
                    Spacer()
                    Button("취소") { store.needsAPIKey = false }
                    Button("저장") { store.saveAPIKey(store.apiKeyInput) }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
        .sheet(isPresented: $store.showAgentConnectSheet) {
            AgentConnectionSheet()
                .environmentObject(store)
        }
        .alert(store.rollbackPromptTitle, isPresented: $store.showRollbackPrompt) {
            Button("이전 버전으로 롤백", role: .destructive) {
                Task { await store.performRollbackToPreviousVersion() }
            }
            Button("현재 버전 유지", role: .cancel) {
                store.keepCurrentVersionAfterRollbackPrompt()
            }
        } message: {
            Text(store.rollbackPromptMessage)
        }
        .onAppear { store.startPolling() }
        .onDisappear { store.stopPolling() }
    }

    private var chatPane: some View {
        VStack(spacing: 0) {
            if let err = store.errorMessage, !err.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .lineLimit(2)
                    Spacer()
                    Button("닫기") { store.errorMessage = nil }
                        .buttonStyle(.plain)
                        .font(.caption.bold())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.12))
            }

            AppUpdateBannerView()
                .environmentObject(store)

            FeedScrollSectionView()
                .environmentObject(store)

            Divider()

            // Reply Quote Preview
            if let reply = store.replyTarget {
                HStack(spacing: 8) {
                    Text("↩ \(reply.senderName): \(reply.preview)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        store.replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.04))
            }

            // Pending Attachments Bar
            if !store.pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.pendingAttachments) { att in
                            HStack(spacing: 4) {
                                Image(systemName: "doc.fill").font(.caption2)
                                Text(att.filename).font(.caption).lineLimit(1)
                                Button {
                                    store.pendingAttachments.removeAll { $0.id == att.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
            }

            SessionMoveBarView()
            CodingSyncBarView()
            ApprovalBarView()

            if !store.statusBanner.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.green)
                    Text(store.statusBanner)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.green.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.green.opacity(0.28), lineWidth: 1)
                )
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 입력창 바로 위 간소화 1줄 툴바: [모델 >] + [Coding ON > 뮤즈 분업 > 저장소]
            HStack(alignment: .center, spacing: 6) {
                activeAgentsStrip
                Spacer(minLength: 6)
                ViewThatFits(in: .horizontal) {
                    codingToggleStrip(showsRepo: true)
                    codingToggleStrip(showsRepo: false)  // 대화 칸이 좁으면 저장소 이름을 뺀다
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .background(.bar)
            .onChange(of: !store.pendingItems.isEmpty || store.isSending) { _, busyNow in
                DockIconAnimator.shared.setBusy(busyNow)
            }
            .onDisappear {
                DockIconAnimator.shared.setBusy(false)
            }

            ComposerBarView(composer: store.composerState)
                .environmentObject(store)
        }
    }

    private func codingToggleStrip(showsRepo: Bool) -> some View {
        let repoDisp = store.bridgeRepoDisplayLabel
        return Button {
            withAnimation(OfficeMotion.snappy) {
                showModelPopover = false
                showCodingPopover.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(store.bridgeWorkMode ? Color.green : Color.secondary.opacity(0.55))
                    .frame(width: 6, height: 6)
                Text(store.bridgeWorkMode ? (showsRepo ? "Coding ON · \(repoDisp)" : "Coding ON") : "Coding")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 195, alignment: .leading)
                Image(systemName: showCodingPopover ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(store.bridgeWorkMode ? 0.85 : 0.6)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if store.bridgeWorkMode {
                    Capsule().fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.86)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else {
                    Capsule().fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.90 : 0.94))
                }
            }
            .overlay(
                Capsule().strokeBorder(
                    store.bridgeWorkMode
                        ? Color.white.opacity(0.32)
                        : Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12),
                    lineWidth: 1
                )
            )
            .foregroundStyle(store.bridgeWorkMode ? Color.white : Color.primary)
            .shadow(
                color: store.bridgeWorkMode
                    ? Color.accentColor.opacity(0.28)
                    : Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06),
                radius: 5,
                x: 0,
                y: 2
            )
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
        .fixedSize()
        .disabled(!store.codingReady)
        .help("클릭해 코딩 ON/OFF · 담당 비서 · 저장소를 설정합니다")
    }

    private var codingPopoverCard: some View {
        VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("코딩 모드")
                            .font(.system(size: 12.5, weight: .bold))
                        Text((store.bridgeWorkMode ? "전송 시 코딩 모드로 자동 실행" : "꺼짐 · 일반 대화 모드")
                            + (store.codingRemote != nil ? "\n내 기기 모두에 적용돼요" : ""))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { store.bridgeWorkMode },
                        set: { next in
                            withAnimation(OfficeMotion.fast) {
                                store.setBridgeWorkMode(next)
                            }
                            let curRepo = store.bridgeRepoDisplayLabel
                            store.showBanner(
                                next
                                    ? (store.bridgeTargetMode == .museTeam
                                        ? "🤝 코딩 분업 ON (\(curRepo)) — 뮤즈가 Claude·Antigravity 역할을 나눠 계획을 제안해요."
                                        : "💻 코딩 작업모드 ON (\(store.bridgeTargetMode.shortLabel) · \(curRepo))")
                                    : "코딩 작업모드 OFF — 일반 대화로 돌아왔어요."
                            )
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 5) {
                    Text("코딩 담당")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 5) {
                        ForEach(OfficeStore.CodingTargetMode.allCases) { target in
                            let sel = (store.bridgeTargetMode == target)
                            Button {
                                store.setBridgeTargetMode(target)
                                if !store.bridgeWorkMode {
                                    store.setBridgeWorkMode(true)
                                }
                                store.showBanner(
                                    target == .museTeam
                                        ? "🤝 코딩 담당: 뮤즈 분업 (\(store.bridgeRepoDisplayLabel))"
                                        : "💻 코딩 담당: \(target.shortLabel) (\(store.bridgeRepoDisplayLabel))"
                                )
                            } label: {
                                Text(target.shortLabel)
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(sel ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .strokeBorder(sel ? Color.accentColor.opacity(0.50) : Color.primary.opacity(0.10), lineWidth: 1)
                                    )
                                    .foregroundStyle(sel ? Color.accentColor : Color.primary)
                            }
                            .buttonStyle(SnappyPressButtonStyle(scale: 0.96, elevated: false))
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("대상 저장소")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("새로고침") {
                            store.refreshLocalBridgeState(force: true)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    }

                    ScrollView {
                        VStack(spacing: 2) {
                            if store.bridgeIsNewProject && !store.bridgeSelectedRepo.isEmpty {
                                HStack {
                                    Text(store.bridgeRepoDisplayLabel)
                                        .font(.system(size: 11.5, weight: .semibold))
                                    Spacer()
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .bold))
                                }
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                            }
                            if store.localRepos.isEmpty {
                                Text("감지된 로컬 git 저장소 없음")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                            } else {
                                ForEach(store.localRepos, id: \.self) { repo in
                                    let isSel = (!store.bridgeIsNewProject && store.bridgeSelectedRepo == repo)
                                    Button {
                                        store.selectExistingBridgeRepo(repo)
                                        if !store.bridgeWorkMode {
                                            store.setBridgeWorkMode(true)
                                        }
                                        withAnimation(OfficeMotion.snappy) {
                                            showCodingPopover = false
                                        }
                                    } label: {
                                        HStack {
                                            Text(repo)
                                                .font(.system(size: 11.5, weight: isSel ? .semibold : .medium))
                                                .lineLimit(1)
                                            Spacer()
                                            if isSel {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 10.5, weight: .bold))
                                            }
                                        }
                                        .foregroundStyle(isSel ? Color.accentColor : Color.primary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(isSel ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                        .contentShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 150)

                    Divider()

                    Button {
                        withAnimation(OfficeMotion.snappy) {
                            showCodingPopover = false
                        }
                        store.newProjectNameInput = store.bridgeIsNewProject ? store.bridgeSelectedRepo : ""
                        store.newProjectNameError = ""
                        store.showNewProjectSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("✨ + 새 프로젝트 만들기…")
                                .font(.system(size: 11.5, weight: .semibold))
                            Spacer()
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
                }
            }
        .scrollsWhenTooTall()
        .padding(12)
        .frame(width: 276)
        .background(
            // 그림자는 카드 모양에만: 안에서 로고가 계속 움직여도 큰 그림자를 매 프레임 다시 그리지 않는다.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))  // 불투명: 뒤의 대화 글이 비치지 않게
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.15), radius: 22, x: 0, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.20 : 0.92),
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.11),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
    }

    private var activeAgentsStrip: some View {
        let agents = store.activeDisplayAgents
        let pendingSources = Set(store.pendingItems.map { $0.source })
        let connectedAgents = agents.filter { store.isAgentConnected($0.id) || pendingSources.contains($0.id) }
        let anyBusy = !pendingSources.isEmpty
        let summaryDot: Color = anyBusy ? .orange : (!connectedAgents.isEmpty ? .green : .secondary.opacity(0.55))
        return Button {
            withAnimation(OfficeMotion.snappy) {
                showCodingPopover = false
                showModelPopover.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(summaryDot)
                    .frame(width: 6, height: 6)
                Text(connectedAgents.isEmpty ? "모델" : "모델 \(connectedAgents.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: showModelPopover ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(anyBusy ? Color.orange.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.90 : 0.94))
            )
            .overlay(
                Capsule()
                    .strokeBorder(anyBusy ? Color.orange.opacity(0.45) : Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 5, x: 0, y: 2)
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
        .fixedSize()
        .help("연결된 모델 목록 보기 · 클릭해 @멘션 또는 연결 설정")
    }

    private var modelPopoverCard: some View {
        let agents = store.activeDisplayAgents
        let pendingSources = Set(store.pendingItems.map { $0.source })
        let connectedAgents = agents.filter { store.isAgentConnected($0.id) || pendingSources.contains($0.id) }
        let offlineAgents = agents.filter { !store.isAgentConnected($0.id) && !pendingSources.contains($0.id) }
        return VStack(alignment: .leading, spacing: 4) {
                if !connectedAgents.isEmpty {
                    Text("연결된 모델")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                    ForEach(connectedAgents) { agent in
                        let isBusy = pendingSources.contains(agent.id)
                        Button {
                            withAnimation(OfficeMotion.snappy) {
                                showModelPopover = false
                            }
                            store.insertMention(for: agent.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    AgentAvatarBadge(source: agent.id, size: 22, isBusy: isBusy, alwaysAnimate: true)
                                    Circle()
                                        .fill(isBusy ? Color.orange : Color.green)
                                        .frame(width: 6, height: 6)
                                    Text(agent.displayName)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Spacer(minLength: 10)
                                    Text(isBusy ? "작업 중" : "@멘션")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(isBusy ? Color.orange : Color.secondary)
                                }
                                if let usage = store.modelUsageInfo(for: agent.id) {
                                    ModelUsageRow(info: usage)
                                        .padding(.leading, 36)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !offlineAgents.isEmpty {
                    if !connectedAgents.isEmpty {
                        Divider()
                            .padding(.vertical, 2)
                    }
                    Text("미연결 모델")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 2)
                    ForEach(offlineAgents) { agent in
                        Button {
                            withAnimation(OfficeMotion.snappy) {
                                showModelPopover = false
                            }
                            store.promptConnectAgent(agent.id)
                        } label: {
                            HStack(spacing: 8) {
                                AgentAvatarBadge(source: agent.id, size: 20, isBusy: false)
                                    .opacity(0.55)
                                Circle()
                                    .fill(Color.secondary.opacity(0.45))
                                    .frame(width: 6, height: 6)
                                Text(agent.displayName)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 10)
                                Text("연결")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if agents.isEmpty {
                    Text("표시할 모델이 없습니다")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            }
        .scrollsWhenTooTall()
        .padding(10)
        .frame(width: 320)  // 사용량 줄("5시간 한도 · 약 4시간 9분 후 초기화  97% 남음")이 한 줄에 들어가게
        .background(
            // 그림자는 카드 모양에만: 안에서 로고가 계속 움직여도 큰 그림자를 매 프레임 다시 그리지 않는다.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))  // 불투명: 뒤의 대화 글이 비치지 않게
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.15), radius: 22, x: 0, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.20 : 0.92),
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.11),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
    }

}

private extension View {
    /// 창이 낮아 카드가 다 안 들어가면 잘리는 대신 카드 안에서 스크롤한다.
    func scrollsWhenTooTall() -> some View {
        ViewThatFits(in: .vertical) {
            self
            ScrollView(.vertical) { self }
        }
    }
}
