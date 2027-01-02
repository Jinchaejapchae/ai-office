import Foundation
import SwiftUI

// MARK: - Settings Popover (Clean Native Checklist)

enum SettingsCategory: String, CaseIterable, Identifiable {
    case chat
    case skills
    case exec
    case notify
    case theme
    case invite
    case connect
    case app

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return "대화 · 참가 비서"
        case .skills: return "스킬 · MCP"
        case .exec: return "실행 권한 · 코드 연동"
        case .notify: return "답변 알림"
        case .theme: return "화면 테마"
        case .invite: return "가족 · 지인 초대"
        case .connect: return "비서 연결 · API 키"
        case .app: return "대화 기록 · 앱 관리"
        }
    }

    var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right.fill"
        case .skills: return "puzzlepiece.extension.fill"
        case .exec: return "bolt.fill"
        case .notify: return "bell.badge.fill"
        case .theme: return "paintbrush.fill"
        case .invite: return "person.2.fill"
        case .connect: return "key.fill"
        case .app: return "wrench.and.screwdriver.fill"
        }
    }
}

struct SettingsPopoverView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.dismiss) var dismiss
    @Environment(\.colorScheme) private var colorScheme
    var onClose: (() -> Void)? = nil

    private func closeSettings() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }
    @State private var activeCategory: SettingsCategory = .chat
    @State private var hoveredCategory: SettingsCategory? = nil
    @Namespace private var settingsNavNS
    @Namespace private var execModeNS
    @Namespace private var notifyModeNS

    private let twoColumns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]

    private var visibleCategories: [SettingsCategory] {
        SettingsCategory.allCases.filter { cat in
            if cat == .invite { return store.isAdminAccount }
            return true
        }
    }

    private func summaryText(for cat: SettingsCategory) -> String {
        switch cat {
        case .chat:
            if store.chatMode == .oneOnOne { return "1:1 대화" }
            let mode = (store.discussionMode == .round) ? "순서" : "자유"
            return "회의 · \(store.selectedParticipants.count)명 · \(mode)"
        case .skills:
            return store.installedSkills.isEmpty ? "GitHub 스킬 설치" : "\(store.enabledSkillsCount)개 활성"
        case .exec:
            let code = store.bridgeWorkMode ? "즉시" : "승인"
            return "\(store.localExecMode.displayName) · 코드 \(code)"
        case .notify:
            return store.notifyMode.displayName
        case .theme:
            return store.themePreset.displayName
        case .invite:
            return "\(store.invitedRooms.count)개 방 · 관리자"
        case .connect:
            return "로그인 · 방 키"
        case .app:
            return "v\(store.currentAppVersion)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("설정")
                    .font(.headline)
                Text("항목에 커서를 올리거나 클릭하세요")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("닫기") { closeSettings() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            Divider()

            HStack(spacing: 0) {
                // 왼쪽 콤팩트 카테고리 목록 (호버 또는 클릭 시 메인과 동일한 스프링 필 이동)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(visibleCategories) { cat in
                        let selected = (activeCategory == cat)
                        let hovered = (hoveredCategory == cat)
                        Button {
                            withAnimation(OfficeMotion.snappy) {
                                activeCategory = cat
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: cat.systemImage)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                    .scaleEffect(selected ? 1.08 : (hovered ? 1.04 : 1.0))
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(cat.title)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.86)
                                    Text(summaryText(for: cat))
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.86)
                                }
                                Spacer(minLength: 2)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(hovered ? 0.85 : 0.55))
                                    .offset(x: selected ? 3 : (hovered ? 1.5 : 0))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 9)
                                        .fill(Color.accentColor.opacity(0.14))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9)
                                                .strokeBorder(Color.accentColor.opacity(0.42), lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "activeSettingsCat", in: settingsNavNS)
                                } else if hovered {
                                    RoundedRectangle(cornerRadius: 9)
                                        .fill(Color.primary.opacity(0.05))
                                }
                            }
                            .contentShape(Rectangle())
                            .animation(OfficeMotion.snappy, value: selected)
                            .animation(OfficeMotion.fast, value: hovered)
                        }
                        .buttonStyle(SnappyPressButtonStyle(scale: 0.97, elevated: false))
                        .onHover { hovering in
                            withAnimation(OfficeMotion.fast) {
                                hoveredCategory = hovering ? cat : (hoveredCategory == cat ? nil : hoveredCategory)
                            }
                            if hovering && activeCategory != cat {
                                withAnimation(OfficeMotion.snappy) {
                                    activeCategory = cat
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(width: 218)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.025))

                Divider()

                // 오른쪽 세부 설정 패널 (메인 피드와 동일한 스프링 슬라이드 + 페이드 전환)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 7) {
                            Image(systemName: activeCategory.systemImage)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(activeCategory.title)
                                .font(.system(size: 13.5, weight: .bold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.88)
                        }
                        Divider()

                        switch activeCategory {
                        case .chat:
                            chatSettingsPane
                        case .skills:
                            SkillsStorePaneView()
                                .environmentObject(store)
                        case .exec:
                            execSettingsPane
                        case .notify:
                            notifySettingsPane
                        case .theme:
                            themeSettingsPane
                        case .invite:
                            FamilyInviteSectionView()
                                .environmentObject(store)
                        case .connect:
                            connectSettingsPane
                        case .app:
                            appSettingsPane
                        }
                    }
                    .id(activeCategory)
                    .transition(
                        .asymmetric(
                            insertion: .opacity
                                .combined(with: .offset(x: 10, y: 3))
                                .combined(with: .scale(scale: 0.985, anchor: .topLeading)),
                            removal: .opacity
                        )
                    )
                    .padding(16)
                }
                .animation(OfficeMotion.snappy, value: activeCategory)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: 664, maxHeight: 480)  // 창이 이보다 작으면 창에 맞춰 줄어든다
        .onAppear {
            Task {
                await store.loadAdminInvitedRooms()
                await store.loadRoomSkills()
            }
        }
    }

    @ViewBuilder
    private var chatSettingsPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("내 닉네임 (비서 호칭)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField(
                    store.ownerDefaultName.isEmpty ? "기본: 구글 아이디" : "기본: \(store.ownerDefaultName)",
                    text: $store.ownerNicknameDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .onSubmit {
                    Task { await store.saveOwnerNickname(store.ownerNicknameDraft) }
                }
                Button("저장") {
                    Task { await store.saveOwnerNickname(store.ownerNicknameDraft) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isSavingNickname)
                Button("기본값") {
                    store.ownerNicknameDraft = ""
                    Task { await store.saveOwnerNickname("") }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isSavingNickname)
                .help("구글 아이디 기본 호칭으로 초기화")
            }
            Text("현재 비서 호칭: \(store.formattedOwnerCallName) · 닉네임을 변경하면 다음 답변부터 즉시 새 호칭으로 부릅니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Divider()

        VStack(alignment: .leading, spacing: 6) {
            Text("대화 방식")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            LazyVGrid(columns: twoColumns, spacing: 6) {
                radioRow(title: "🤝 전체 회의", selected: store.chatMode == .meeting) {
                    withAnimation(OfficeMotion.snappy) {
                        store.chatMode = .meeting
                    }
                }
                radioRow(title: "1:1 대화", selected: store.chatMode == .oneOnOne) {
                    withAnimation(OfficeMotion.snappy) {
                        store.chatMode = .oneOnOne
                    }
                }
            }
        }

        Group {
            if store.chatMode == .meeting {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("참가 비서")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: twoColumns, spacing: 6) {
                            ForEach(OfficeCatalog.coreAgents) { agent in
                                checkRow(title: agent.displayName, checked: store.selectedParticipants.contains(agent.id)) {
                                    withAnimation(OfficeMotion.fast) {
                                        toggleParticipant(agent.id)
                                    }
                                }
                            }
                        }
                        DisclosureGroup("다른 비서 더 보기 (6명)", isExpanded: $store.showExtraParticipants.animation(OfficeMotion.snappy)) {
                            LazyVGrid(columns: twoColumns, spacing: 6) {
                                ForEach(OfficeCatalog.extraAgents) { agent in
                                    checkRow(title: agent.displayName, checked: store.selectedParticipants.contains(agent.id)) {
                                        withAnimation(OfficeMotion.fast) {
                                            toggleParticipant(agent.id)
                                        }
                                    }
                                }
                            }
                            .padding(.top, 6)
                        }
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("토론 방식")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: twoColumns, spacing: 6) {
                            radioRow(title: "자유 토론", selected: store.discussionMode == .free) {
                                withAnimation(OfficeMotion.fast) {
                                    store.discussionMode = .free
                                }
                            }
                            radioRow(title: "순서제", selected: store.discussionMode == .round) {
                                withAnimation(OfficeMotion.fast) {
                                    store.discussionMode = .round
                                }
                            }
                        }
                    }

                    if store.activeMeeting != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("진행 중 회의")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            Button("회의 종료", role: .destructive) {
                                closeSettings()
                                Task { await store.endMeeting() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1:1 대상 비서")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: twoColumns, spacing: 6) {
                        ForEach(OfficeCatalog.coreAgents) { agent in
                            radioRow(title: agent.displayName, selected: store.oneOnOneTarget == agent.id) {
                                withAnimation(OfficeMotion.fast) {
                                    store.oneOnOneTarget = agent.id
                                }
                            }
                        }
                    }
                    DisclosureGroup("다른 비서 더 보기 (6명)", isExpanded: $store.showExtraOneOnOne.animation(OfficeMotion.snappy)) {
                        LazyVGrid(columns: twoColumns, spacing: 6) {
                            ForEach(OfficeCatalog.extraAgents) { agent in
                                radioRow(title: agent.displayName, selected: store.oneOnOneTarget == agent.id) {
                                    withAnimation(OfficeMotion.fast) {
                                        store.oneOnOneTarget = agent.id
                                    }
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(OfficeMotion.snappy, value: store.chatMode)
    }

    @ViewBuilder
    private var execSettingsPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("로컬 실행 권한 (영상·파일 편집)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(LocalExecMode.allCases) { mode in
                    let selected = (store.localExecMode == mode)
                    Button {
                        withAnimation(OfficeMotion.snappy) {
                            store.setLocalExecMode(mode)
                        }
                    } label: {
                        Text(mode.displayName)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.accentColor.opacity(0.16))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.accentColor.opacity(0.52), lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "execModePill", in: execModeNS)
                                } else {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.primary.opacity(0.04))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                        )
                                }
                            }
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
                }
            }
            Text(store.localExecMode.caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .id(store.localExecMode)
                .transition(.opacity)
                .animation(OfficeMotion.fast, value: store.localExecMode)
        }

        Divider()

        VStack(alignment: .leading, spacing: 8) {
            Text("로컬 코드 연동 (모든 비서 공통)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            LazyVGrid(columns: twoColumns, spacing: 6) {
                radioRow(title: "승인 후 작업", selected: !store.bridgeWorkMode) {
                    withAnimation(OfficeMotion.fast) {
                        store.setBridgeWorkMode(false)
                    }
                }
                radioRow(title: "[작업] 즉시", selected: store.bridgeWorkMode) {
                    withAnimation(OfficeMotion.fast) {
                        store.setBridgeWorkMode(true)
                    }
                }
            }
            HStack(spacing: 6) {
                Menu {
                    if store.localRepos.isEmpty {
                        Text("감지된 로컬 git 저장소 없음")
                    } else {
                        ForEach(store.localRepos, id: \.self) { repo in
                            Button {
                                store.selectExistingBridgeRepo(repo)
                            } label: {
                                if repo == store.bridgeSelectedRepo {
                                    Label(repo, systemImage: "checkmark")
                                } else {
                                    Text(repo)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("저장소 목록 새로고침") {
                        store.refreshLocalBridgeState(force: true)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                        Text(store.bridgeSelectedRepo.isEmpty ? "저장소 선택" : store.bridgeSelectedRepo)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
                .menuStyle(.borderlessButton)

                Spacer(minLength: 0)

                Button("입력창에 넣기") {
                    store.applyCodeBridgePrefix()
                    closeSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Text("어느 비서와 대화하든 적용됩니다. 기본은 승인 후 작업이며 필요할 때 먼저 승인을 요청합니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var notifySettingsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("알림 받을 범위")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(NotifyMode.allCases) { m in
                    let selected = (store.notifyMode == m)
                    Button {
                        withAnimation(OfficeMotion.snappy) {
                            store.setNotifyMode(m)
                        }
                    } label: {
                        Text(m.displayName)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.accentColor.opacity(0.16))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.accentColor.opacity(0.52), lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "notifyModePill", in: notifyModeNS)
                                } else {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.primary.opacity(0.04))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                        )
                                }
                            }
                    }
                    .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
                }
            }
            Button("테스트 알림 보내기") {
                store.sendTestNotification()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private var themeSettingsPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(OfficeThemePreset.allCases) { preset in
                let selected = (store.themePreset == preset)
                let swatch = preset.accentColor(colorScheme)
                Button {
                    withAnimation(OfficeMotion.snappy) {
                        store.setThemePreset(preset)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(swatch)
                            .frame(width: 10, height: 10)
                            .scaleEffect(selected ? 1.18 : 1.0)
                        Text(preset.displayName)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(swatch)
                                .transition(.scale(scale: 0.55).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(selected ? swatch.opacity(0.15) : Color.primary.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(selected ? swatch.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 1)
                    )
                    .animation(OfficeMotion.snappy, value: selected)
                }
                .buttonStyle(SnappyPressButtonStyle(scale: 0.97))
            }
        }
    }

    @ViewBuilder
    private var connectSettingsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                closeSettings()
                store.openAgentConnect(for: store.connectAgentID)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.key.fill")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("비서별 로그인 · API 키 연결 설정")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                        Text("계정 로그인(CLI) · API 키 · 릴레이 지침 선택")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.accentColor.opacity(0.26), lineWidth: 1)
                )
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.98))

            Divider()

            HStack {
                Text("방 API 키")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("API 키 변경") {
                    closeSettings()
                    store.needsAPIKey = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var appSettingsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("대화 기록")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("요약하기") {
                    closeSettings()
                    Task { await store.requestSummary() }
                }
                .buttonStyle(.bordered)
                Button("화면 비우기", role: .destructive) {
                    closeSettings()
                    Task { await store.clearScreen() }
                }
                .buttonStyle(.bordered)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text("앱 버전 v\(store.currentAppVersion)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(store.isCheckingUpdate ? "확인 중..." : "업데이트 확인") {
                        Task { await store.checkForAppUpdate(manual: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isCheckingUpdate || store.isUpdatingApp || store.isRollingBackApp)
                }
                if store.canRollbackToPreviousVersion, let meta = store.rollbackBackupMeta {
                    Button {
                        closeSettings()
                        store.requestManualRollback()
                    } label: {
                        Label("이전 버전(v\(meta.previous_version)) 롤백", systemImage: "arrow.uturn.backward.circle")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isUpdatingApp || store.isRollingBackApp)
                    .help("업데이트 후 문제가 있을 때 바로 이전 정상 버전으로 되돌립니다.")
                }
            }

            if store.canBuildFromLocalRepo {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("앱 빌드 · Oracle 배포 (관리자 맥)")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("변경 메모 (선택)", text: $store.buildNotesDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .onSubmit {
                                closeSettings()
                                store.launchTerminalBuildAndPublish()
                            }
                        Button {
                            closeSettings()
                            store.launchTerminalBuildAndPublish()
                        } label: {
                            Label("빌드 · 배포", systemImage: "terminal.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Text("터미널에서 최신 코드를 받아 맥 앱을 빌드하고 Oracle에 올려 모든 맥에 업데이트 알림을 보냅니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func toggleParticipant(_ id: String) {
        store.toggleParticipant(id)
    }

    private func checkRow(title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(
                        LinearGradient(
                            colors: checked
                                ? [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0.09)]
                                : [Color.white.opacity(0.08), Color.primary.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(
                        LinearGradient(
                            colors: checked
                                ? [Color.accentColor.opacity(0.62), Color.accentColor.opacity(0.30)]
                                : [Color.white.opacity(0.28), Color.primary.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .animation(OfficeMotion.fast, value: checked)
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
    }

    private func radioRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(
                        LinearGradient(
                            colors: selected
                                ? [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0.09)]
                                : [Color.white.opacity(0.08), Color.primary.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(
                        LinearGradient(
                            colors: selected
                                ? [Color.accentColor.opacity(0.62), Color.accentColor.opacity(0.30)]
                                : [Color.white.opacity(0.28), Color.primary.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .animation(OfficeMotion.fast, value: selected)
        }
        .buttonStyle(SnappyPressButtonStyle(scale: 0.96))
    }
}
