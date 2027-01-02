import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD_SH = ROOT / "build_app.sh"
PUBLISH_SH = ROOT / "publish_to_relay.sh"
UPDATER_SWIFT = ROOT / "Sources" / "AppUpdater.swift"


# 처음부터 따로 있던 파일. 시험마다 이름으로 읽는다.
OWN_FILES = {"AppUpdater", "ApprovalBar", "ApprovalState", "CodeCardAndTerminal", "CodingSync", "FamilyInvite",
             "FeedPerformanceAndScroll", "PaneLayout", "RelayAuth", "RelayErrorText", "SkillsStore"}


def app_source() -> str:
    """앱 화면과 OfficeStore 코드. 여러 파일로 나뉘어 있어서 합쳐서 본다."""
    files = sorted(p for p in (ROOT / "Sources").glob("*.swift") if p.stem not in OWN_FILES)
    return "\n".join(p.read_text(encoding="utf-8") for p in files)


def test_shell_scripts_syntax_and_dry_run():
    assert subprocess.run(["bash", "-n", str(BUILD_SH)]).returncode == 0
    assert subprocess.run(["bash", "-n", str(PUBLISH_SH)]).returncode == 0
    r = subprocess.run(
        ["bash", str(PUBLISH_SH), "--version", "2026.12.27-9", "--notes", "테스트", "--dry-run"],
        capture_output=True,
        text=True,
    )
    assert r.returncode == 0, r.stderr
    assert "AI_OFFICE_APP_VERSION=2026.12.27-9" in r.stdout
    assert "/api/admin/app-release/mac" in r.stdout


def test_build_sh_injects_app_version_variable():
    txt = BUILD_SH.read_text(encoding="utf-8")
    assert 'APP_VERSION="${AI_OFFICE_APP_VERSION:-$(date +%Y.%m.%d-%H%M)}"' in txt
    assert "<string>$APP_VERSION</string>" in txt


def test_swift_updater_integrity_and_wiring():
    upd = UPDATER_SWIFT.read_text(encoding="utf-8")
    main = app_source()
    assert "SHA256.hash(data: zipData)" in upd
    assert "/api/app/mac/latest" in upd
    assert "/api/app/mac/download" in upd
    assert "AppUpdateBannerView" in main
    assert "runUpdateCheckLoop()" in main
    assert "checkForAppUpdate(manual: true)" in main
    # Balanced braces sanity check on new Swift file
    assert upd.count("{") == upd.count("}")


def test_swift_family_invite_wiring_and_safety():
    inv = (ROOT / "Sources" / "FamilyInvite.swift").read_text(encoding="utf-8")
    main = app_source()
    assert "/api/admin/rooms" in inv
    assert "FamilyInviteSectionView" in main
    assert "loadAdminInvitedRooms()" in main
    assert "owner_api_key" not in inv and "agent_api_key" not in inv
    assert inv.count("{") == inv.count("}")


def test_swift_code_bridge_is_agent_agnostic():
    main = app_source()
    assert "bridgeAgent" not in main
    assert "로컬 코드 연동 (모든 비서 공통)" in main


def test_swift_code_card_and_terminal_build_wiring():
    cc = (ROOT / "Sources" / "CodeCardAndTerminal.swift").read_text(encoding="utf-8")
    perf = (ROOT / "Sources" / "FeedPerformanceAndScroll.swift").read_text(encoding="utf-8")
    main = app_source()
    assert "on run argv" in cc
    assert "do script (item 1 of argv)" in cc
    assert "CodeCardView" in main
    assert "CodeCardParser.split" in perf
    assert "MessageRenderCache.parts(for:" in main
    assert "launchTerminalBuildAndPublish()" in main
    assert cc.count("{") == cc.count("}")


def test_swift_split_settings_and_no_redundant_subtitle():
    main = app_source()
    assert ".navigationSubtitle(" not in main
    assert "enum SettingsCategory" in main
    assert ".onHover { hovering in" in main


def test_swift_skills_store_wiring():
    sk = (ROOT / "Sources" / "SkillsStore.swift").read_text(encoding="utf-8")
    main = app_source()
    assert "/api/chat/skills/install" in sk
    assert "SkillsStorePaneView" in main
    assert "loadRoomSkills()" in main
    assert sk.count("{") == sk.count("}")


def test_app_executable_name_is_ascii_and_signing_failure_is_fatal():
    # A Korean executable name crashes codesign and leaves the bundle with a broken signature.
    txt = BUILD_SH.read_text(encoding="utf-8")
    name = txt.split('EXEC_NAME="', 1)[1].split('"', 1)[0]
    assert name.isascii()
    assert "<key>CFBundleExecutable</key>\n  <string>$EXEC_NAME</string>" in txt
    assert "codesign --verify --deep --strict" in txt
    # The old binary may only go once the new one has compiled.
    assert txt.index("swiftc \\\n") < txt.index("rm -f ")


def test_no_duplicate_dock_open_n_and_icon_preserved():
    for fname in ("Sources/AppUpdater.swift", "Sources/CodeCardAndTerminal.swift", "publish_to_relay.sh", "build_app.sh"):
        txt = (ROOT / fname).read_text(encoding="utf-8")
        assert "open -n" not in txt, f"Do not use `open -n` in {fname} (causes duplicate blank Dock icons)"
    build_txt = BUILD_SH.read_text(encoding="utf-8")
    assert 'if [ -s "$ICON_ICNS" ]; then' in build_txt
    assert "lsregister" in build_txt


def test_feed_scroll_anchor_and_fullscreen_perf_isolation():
    perf_swift = (ROOT / "Sources/FeedPerformanceAndScroll.swift").read_text(encoding="utf-8")
    main_swift = app_source()
    code_swift = (ROOT / "Sources/CodeCardAndTerminal.swift").read_text(encoding="utf-8")
    assert ".defaultScrollAnchor(.bottom)" in perf_swift
    assert "class ComposerDraftState" in perf_swift
    assert "enum MessageRenderCache" in perf_swift
    assert perf_swift.count("{") == perf_swift.count("}")
    assert "ForEach(completed.indices" not in main_swift
    assert "@Published var draft:" not in main_swift
    assert "Self.allMentionCandidates" not in main_swift
    assert "let composerState = ComposerDraftState()" in main_swift
    assert "ComposerBarView(composer: store.composerState)" in main_swift
    assert "MessageRenderCache.parts(for:" in main_swift
    assert '발언 \\(turn)' not in main_swift
    assert "SmoothWaveDotsView" in perf_swift
    assert "OptimisticUserBubbleView" in perf_swift
    assert "MessageEntranceModifier" in perf_swift
    assert "SmoothWaveDotsView(color: accent)" in main_swift
    assert "@Published var optimisticUserMessage:" in main_swift
    assert "MarkdownTableView" in perf_swift
    assert "MarkdownTableView(table: tableData)" in main_swift
    assert "isTallAgentReply" in perf_swift
    assert "BottomNearPreferenceKey" in perf_swift
    assert "visibleWindowCount" in perf_swift
    assert "suppressUnpinUntil" in perf_swift
    assert "@Published var hasLoadedFeedOnce: Bool = false" in main_swift
    assert "LazyVStack" not in perf_swift.split("struct FeedScrollSectionView")[1].split("struct ComposerBarView")[0]
    assert "private static let shellRegex" in code_swift
    assert "highlightCache" in code_swift


def test_web_search_opened_for_claude_and_gemini_and_table_rule():
    bridge = (ROOT.parent / "worker" / "claude_bridge.py").read_text(encoding="utf-8")
    responder = (ROOT.parent / "worker" / "auto_responder.py").read_text(encoding="utf-8")
    assert "chat_permission_args()" in bridge and "chat_permission_args()" in responder
    assert '"tools": [{"google_search": {}}]' in responder
    assert "표준 마크다운 표" in responder


def test_mac_math_typesetting_and_markdown_inline():
    main_swift = app_source()
    perf_swift = (ROOT / "Sources/FeedPerformanceAndScroll.swift").read_text(encoding="utf-8")
    assert "latexToAttributedString" in main_swift
    assert ".swiftUI.baselineOffset" in main_swift
    assert r'("\\bullet", "•")' in main_swift
    assert r'("\\ ", " ")' in main_swift
    assert "MathFormatter.latexToAttributedString" in perf_swift
    math_section = main_swift.split("enum MathFormatter")[1].split("struct MathEquationCardView")[0]
    assert "matchesPattern(" in math_section
    assert "result.replaceSubrange(" not in math_section
    assert "out.replaceSubrange(" not in math_section
    assert "result.index(range.lowerBound" not in math_section
    assert "headingLineRegex" in perf_swift
    assert 'case preview = "시각화"' in main_swift
    assert 'case files = "파일"' in main_swift
    assert "recentTop3" in main_swift
    assert "WorkspaceFilesListTab" in perf_swift
    assert "permanentlyDeleteArtifact" in main_swift
    assert "permanentlyDeleteArtifacts" in main_swift
    assert "@Published var isBulkDeletingArtifacts: Bool = false" in main_swift
    assert "selectedIDs" in perf_swift
    assert "showBulkDeleteConfirm" in perf_swift
    assert "/api/chat/artifact/delete" in main_swift
    assert "localizeTopMenuBarToKorean" in main_swift
    build_txt = BUILD_SH.read_text(encoding="utf-8")
    assert "ko.lproj/InfoPlist.strings" in build_txt
    assert "<key>CFBundleDevelopmentRegion</key>\n  <string>ko</string>" in build_txt
    assert "<key>CFBundleLocalizations</key>" in build_txt
    assert perf_swift.count("{") == perf_swift.count("}")
    assert perf_swift.count("(") == perf_swift.count(")")


def test_settings_motion_and_version_gated_folder_scan():
    main_swift = app_source()
    # Settings spring motion matching main view
    assert 'matchedGeometryEffect(id: "activeSettingsCat"' in main_swift
    assert ".id(activeCategory)" in main_swift
    assert ".animation(OfficeMotion.snappy, value: activeCategory)" in main_swift
    # Folder scan is cached per app version so macOS TCC prompts only on first launch / update / manual refresh
    assert 'cachedReposVersionKey = "ai_office_cached_repos_app_version"' in main_swift
    assert "tccProtectedHomeFolders" in main_swift
    assert "func refreshLocalBridgeState(force: Bool = false)" in main_swift
    assert "store.refreshLocalBridgeState(force: true)" in main_swift
    assert 'home.appendingPathComponent("Documents"),' not in main_swift
    # Status bar moved directly above composer, and @ mentions are connection-aware
    perf_swift = (ROOT / "Sources/FeedPerformanceAndScroll.swift").read_text(encoding="utf-8")
    room = (ROOT / "Sources/ContentView.swift").read_text(encoding="utf-8")
    assert room.index("FeedScrollSectionView()") < room.index("activeAgentsStrip")
    assert room.index("activeAgentsStrip") < room.index("ComposerBarView(composer:")
    assert "var connectedAgentIDs: Set<String>" in main_swift
    assert "func promptConnectAgent(_ agentID: String)" in main_swift
    assert "func mentionCandidates(activeAgents: [AgentInfo], connectedIDs: Set<String>)" in perf_swift
    assert "firstDisconnectedOnlyMention(" in perf_swift


def test_mac_perf_pagination_delta_cache_and_lazy_html():
    main_swift = app_source()
    perf_swift = (ROOT / "Sources/FeedPerformanceAndScroll.swift").read_text(encoding="utf-8")
    # Stage 1 & 2: cursor pagination, delta sync, disk snapshot cache, incremental artifact cache
    assert "let has_more: Bool?" in main_swift
    assert "let oldest_seq: Int?" in main_swift
    assert "let newest_seq: Int?" in main_swift
    assert "let delta: Bool?" in main_swift
    assert "&after_seq=\\(afterSeq)&compact_html=1" in main_swift
    assert "&limit=\\(Self.feedPageSize)&compact_html=1" in main_swift
    assert "&before_seq=\\(oldest)&compact_html=1" in main_swift
    assert "func loadOlderMessages() async" in main_swift
    assert "private struct FeedDiskSnapshot: Codable" in main_swift
    assert "hydrateFeedFromSnapshot(for: currentSessionID)" in main_swift
    assert "saveFeedSnapshot(for: requestedSid)" in main_swift
    assert "cachedItemSignatureByItemID" in main_swift
    assert "store.feedHasMoreOnServer" in perf_swift
    assert "store.loadOlderMessages()" in perf_swift
    # Stage 4: lazy HTML artifact loading
    assert "/api/chat/html-artifact/\\(artifactID)" in main_swift
    assert "func offloadedHTMLArtifactID(in content: String?) -> String?" in main_swift
    assert "func loadOffloadedHTMLArtifactIfNeeded(_ artifactID: String) async" in main_swift
    assert "resolveInlineContentAsync(for: art)" in main_swift
    # Stage 3: Oracle SQLite WAL auto-enablement
    # MarkdownTableView: use pure VStack+HStack (never SwiftUI Grid inside ScrollView) to prevent height mismatch / overlap
    table_section = perf_swift.split("struct MarkdownTableView")[1].split("final class ComposerDraftState")[0]
    assert "Grid(" not in table_section
    assert "GridRow" not in table_section
    assert "HStack(alignment: .top, spacing: 0)" in table_section
    assert "private var needsHorizontalScroll: Bool { colCount >= 5 }" in table_section
    assert ".lineLimit(nil)" in table_section
    assert "fixedScrollColumnWidth(" in table_section
    # Left & right sidebars animate smoothly instead of HSplitView abrupt snapping
    assert "static let sidebar = Animation.spring(" in main_swift
    assert "private struct PaneResizeHandle: View" in main_swift
    assert ".transition(.move(edge: .leading).combined(with: .opacity))" in main_swift
    assert ".transition(.move(edge: .trailing).combined(with: .opacity))" in main_swift
    assert ".animation(OfficeMotion.sidebar, value: panes)" in main_swift
    # Ban invalid mixed SwiftUI .frame(width:..., maxHeight:...) / .frame(height:..., maxWidth:...) overloads
    import re
    bad_frame = re.compile(
        r"\.frame\([^)\n]*(?:\bwidth:[^)\n]*\b(?:minHeight|idealHeight|maxHeight):|\bheight:[^)\n]*\b(?:minWidth|idealWidth|maxWidth):)"
    )
    for swift_file in (ROOT / "Sources").glob("*.swift"):
        txt = swift_file.read_text(encoding="utf-8")
        assert not bad_frame.search(txt), f"Invalid mixed .frame() overload in {swift_file.name}"


def test_update_auto_rollback_watchdog_health_guard_and_manual_rollback():
    upd = UPDATER_SWIFT.read_text(encoding="utf-8")
    main = app_source()
    build_sh = BUILD_SH.read_text(encoding="utf-8")

    # Layer 1: persistent last-known-good backup (never overwrite with unverified version)
    assert 'appendingPathComponent("Previous.app"' in upd
    assert 'appendingPathComponent("pending_check.json")' in upd
    assert 'appendingPathComponent("boot_ok.json")' in upd
    assert 'appendingPathComponent("rolled_back_notice.json")' in upd
    assert "if !hasPendingUnverified || !hasExistingBackup" in upd
    assert 'ROLLBACK_APP="$ROLLBACK_DIR/Previous.app"' in build_sh
    assert 'if [ ! -f "$PENDING_CHECK" ] || [ ! -f "$ROLLBACK_APP/Contents/Info.plist" ]; then' in build_sh

    # Layer 2a: detached launch watchdog with macOS osascript rollback confirmation popup
    assert "stays_open_and_booted()" in upd
    assert "ask_rollback_popup()" in upd
    assert "display dialog msg with title" in upd
    assert "giving up after 25" in upd

    # Layer 2b: in-app post-update health guard & confirmation alert popup
    assert "func beginPostUpdateHealthGuard()" in upd
    assert "func reportFeedHealthSuccess()" in upd
    assert "func reportFeedHealthFailure(" in upd
    assert "func presentAutoRollbackPrompt(" in upd
    assert "beginPostUpdateHealthGuard()" in main
    assert "self.reportFeedHealthSuccess()" in main
    assert "self.reportFeedHealthFailure(RelayErrorText.message(for: error))" in main
    assert ".alert(store.rollbackPromptTitle, isPresented: $store.showRollbackPrompt)" in main

    # Layer 3: anytime manual rollback + broken version blocking
    assert "func requestManualRollback()" in upd
    assert "func performRollbackToPreviousVersion() async" in upd
    assert "ver != blockedUpdateVersion" in upd
    assert "store.requestManualRollback()" in main
    assert "store.performRollbackToPreviousVersion()" in main
    assert "30_000_000_000" in upd
    assert "postUpdateFailureCount >= 5" in upd
    assert "if showRollbackPrompt && rollbackPromptIsAutoDetected" in upd
    assert (ROOT / "Resources" / "agent-gpt.png").is_file()
    assert 'AgentInfo(id: "gpt", displayName: "ChatGPT"' in main
    # Dynamic Google ID & custom nickname settings in Mac app
    assert "/api/chat/profile/nickname" in main
    assert "func saveOwnerNickname(_ raw: String) async" in main
    assert "store.displayName(for: item.source)" in main
    assert 'Text("내 닉네임 (비서 호칭)")' in main
    # Prevent updater from offering or installing older server builds as updates
    assert "static func isVersion(_ candidate: String, newerThan current: String) -> Bool" in upd
    assert "Self.isVersion(ver, newerThan: currentAppVersion)" in upd
    assert "Self.isVersion(targetVer, newerThan: currentAppVersion)" in upd
    # Video & audio preview in Mac native app (chat inline + right workspace panel)
    assert "-framework AVKit" in build_sh
    assert "-framework AVFoundation" in build_sh
    assert "import AVKit" in main
    assert "struct NativeMediaPlayerView: NSViewRepresentable" in main
    assert "struct InlineMediaPreviewView: View" in main
    assert "static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator)" in main
    assert "else if art.kind == .video" in main
    assert "else if art.kind == .audio" in main













def test_swift_reads_the_visualization_the_relay_sends():
    """The relay answers {"content": ...}. Reading another field showed raw JSON instead of the picture."""
    loader = app_source().split("func loadOffloadedHTMLArtifactIfNeeded", 1)[1][:1200]
    assert 'obj["content"] as? String' in loader and 'obj["html"]' not in loader


def test_swift_saved_chat_is_separate_per_key():
    main = app_source()
    assert 'feed-\\(feedSnapshotScope)-' in main
    save_key = main.split("func saveAPIKey", 1)[1][:1200]
    assert "pruneFeedSnapshots()" in save_key and 'selectSession("default")' in save_key
