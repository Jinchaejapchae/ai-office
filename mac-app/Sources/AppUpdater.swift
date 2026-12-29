import AppKit
import CryptoKit
import Foundation
import SwiftUI

struct MacReleaseInfo: Codable, Equatable {
    let available: Bool
    let version: String?
    let notes: String?
    let sha256: String?
    let size: Int?
    let updated_at: String?
    let download_path: String?
}

struct RollbackBackupMeta: Codable, Equatable {
    let previous_version: String
    let target_version: String?
    let backed_up_at: String
    let source: String?
}

struct PendingUpdateCheck: Codable, Equatable {
    let new_version: String
    let previous_version: String
    let updated_at: Double
}

struct RolledBackNotice: Codable, Equatable {
    let failed_version: String
    let restored_version: String
}

extension OfficeStore {
    var currentAppVersion: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "2.0"
    }

    static var rollbackRootURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("AIOffice", isDirectory: true)
            .appendingPathComponent("Rollback", isDirectory: true)
    }

    static var rollbackAppURL: URL {
        rollbackRootURL.appendingPathComponent("Previous.app", isDirectory: true)
    }

    static var rollbackMetaURL: URL {
        rollbackRootURL.appendingPathComponent("meta.json")
    }

    static var pendingUpdateCheckURL: URL {
        rollbackRootURL.appendingPathComponent("pending_check.json")
    }

    static var bootHeartbeatURL: URL {
        rollbackRootURL.appendingPathComponent("boot_ok.json")
    }

    static var healthyMarkerURL: URL {
        rollbackRootURL.appendingPathComponent("healthy.json")
    }

    static var rolledBackNoticeURL: URL {
        rollbackRootURL.appendingPathComponent("rolled_back_notice.json")
    }

    var canRollbackToPreviousVersion: Bool {
        guard rollbackBackupMeta != nil else { return false }
        return FileManager.default.fileExists(
            atPath: Self.rollbackAppURL.appendingPathComponent("Contents/Info.plist").path
        )
    }

    static func versionSegments(_ raw: String) -> [Int] {
        raw.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = versionSegments(candidate)
        let b = versionSegments(current)
        guard !a.isEmpty, !b.isEmpty else {
            return candidate != current && candidate > current
        }
        let n = max(a.count, b.count)
        for i in 0..<n {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }

    var shouldShowUpdateBanner: Bool {
        guard let info = availableUpdate,
              info.available,
              let ver = info.version,
              !ver.isEmpty,
              Self.isVersion(ver, newerThan: currentAppVersion),
              ver != dismissedUpdateVersion,
              ver != blockedUpdateVersion else {
            return false
        }
        return true
    }

    func dismissCurrentUpdate() {
        if let ver = availableUpdate?.version {
            dismissedUpdateVersion = ver
        }
    }

    func refreshRollbackState() {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.rollbackAppURL.appendingPathComponent("Contents/Info.plist").path) {
            if let data = try? Data(contentsOf: Self.rollbackMetaURL),
               let meta = try? JSONDecoder().decode(RollbackBackupMeta.self, from: data) {
                rollbackBackupMeta = meta
            } else {
                let fallbackVer = (Bundle(url: Self.rollbackAppURL)?.infoDictionary?["CFBundleVersion"] as? String) ?? "이전"
                rollbackBackupMeta = RollbackBackupMeta(
                    previous_version: fallbackVer,
                    target_version: nil,
                    backed_up_at: "",
                    source: "backup"
                )
            }
        } else {
            rollbackBackupMeta = nil
        }

        if let noticeData = try? Data(contentsOf: Self.rolledBackNoticeURL),
           let notice = try? JSONDecoder().decode(RolledBackNotice.self, from: noticeData) {
            try? fm.removeItem(at: Self.rolledBackNoticeURL)
            if !notice.failed_version.isEmpty && notice.failed_version != currentAppVersion {
                blockedUpdateVersion = notice.failed_version
                UserDefaults.standard.set(notice.failed_version, forKey: "ai_office_blocked_update_version")
            }
            showBanner("v\(notice.failed_version) 실행 문제로 이전 버전(v\(notice.restored_version))으로 안전하게 복구했습니다.")
        }
    }

    func beginPostUpdateHealthGuard() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.rollbackRootURL, withIntermediateDirectories: true)

        // Write boot heartbeat immediately so the detached OTA watchdog knows the SwiftUI app launched cleanly.
        let bootPayload: [String: Any] = [
            "version": currentAppVersion,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "ts": Date().timeIntervalSince1970,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: bootPayload) {
            try? data.write(to: Self.bootHeartbeatURL, options: .atomic)
        }

        refreshRollbackState()

        guard fm.fileExists(atPath: Self.pendingUpdateCheckURL.path),
              canRollbackToPreviousVersion else {
            return
        }

        postUpdateHealthTask?.cancel()
        postUpdateHealthTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if !self.hasMarkedCurrentVersionHealthy && !self.hasEmptyAPIKey && !self.showRollbackPrompt {
                self.presentAutoRollbackPrompt(
                    reason: "업데이트 후 30초 동안 서버 연결 및 대화 불러오기가 완료되지 않았습니다."
                )
            }
        }
    }

    func reportFeedHealthSuccess() {
        hasMarkedCurrentVersionHealthy = true
        postUpdateFailureCount = 0
        postUpdateHealthTask?.cancel()
        postUpdateHealthTask = nil
        if showRollbackPrompt && rollbackPromptIsAutoDetected {
            showRollbackPrompt = false
            rollbackPromptIsAutoDetected = false
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: Self.pendingUpdateCheckURL.path) {
            try? fm.removeItem(at: Self.pendingUpdateCheckURL)
            try? fm.createDirectory(at: Self.rollbackRootURL, withIntermediateDirectories: true)
            let okPayload: [String: Any] = [
                "version": currentAppVersion,
                "ts": Date().timeIntervalSince1970,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: okPayload) {
                try? data.write(to: Self.healthyMarkerURL, options: .atomic)
            }
        }
    }

    func reportFeedHealthFailure(_ reason: String) {
        guard !hasMarkedCurrentVersionHealthy,
              !hasEmptyAPIKey,
              !showRollbackPrompt,
              canRollbackToPreviousVersion,
              FileManager.default.fileExists(atPath: Self.pendingUpdateCheckURL.path) else {
            return
        }
        postUpdateFailureCount += 1
        if postUpdateFailureCount >= 5 {
            presentAutoRollbackPrompt(reason: reason)
        }
    }

    func presentAutoRollbackPrompt(reason: String) {
        guard canRollbackToPreviousVersion else { return }
        let prev = rollbackBackupMeta?.previous_version ?? "이전"
        rollbackPromptIsAutoDetected = true
        rollbackPromptTitle = "업데이트 후 문제가 감지되었습니다"
        rollbackPromptMessage = "현재 버전(v\(currentAppVersion))에서 정상 동작이 확인되지 않았습니다.\n사유: \(reason)\n\n바로 이전 정상 버전(v\(prev))으로 롤백할까요?"
        showRollbackPrompt = true
    }

    func requestManualRollback() {
        guard canRollbackToPreviousVersion else {
            showBanner("복구할 이전 버전 백업이 아직 없습니다.")
            return
        }
        let prev = rollbackBackupMeta?.previous_version ?? "이전"
        rollbackPromptIsAutoDetected = false
        rollbackPromptTitle = "이전 버전(v\(prev))으로 롤백할까요?"
        rollbackPromptMessage = "현재 버전(v\(currentAppVersion))을 직전 정상 버전(v\(prev))으로 되돌리고 앱을 자동으로 재실행합니다.\n(진행 중이던 대화와 서버 기록은 그대로 보존됩니다.)"
        showRollbackPrompt = true
    }

    func keepCurrentVersionAfterRollbackPrompt() {
        showRollbackPrompt = false
        hasMarkedCurrentVersionHealthy = true
        postUpdateHealthTask?.cancel()
        postUpdateHealthTask = nil
        try? FileManager.default.removeItem(at: Self.pendingUpdateCheckURL)
    }

    func performRollbackToPreviousVersion() async {
        guard !isRollingBackApp, !isUpdatingApp else { return }
        guard canRollbackToPreviousVersion else {
            errorMessage = "복구할 이전 버전 백업을 찾지 못했습니다."
            return
        }

        let currentBundle = Bundle.main.bundleURL.standardizedFileURL
        guard currentBundle.pathExtension == "app" else {
            errorMessage = "개발 실행 환경에서는 자동 롤백을 지원하지 않습니다. 배포된 .app에서 실행해 주세요."
            return
        }
        let parentDir = currentBundle.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            errorMessage = "앱 폴더(\(parentDir.path))에 쓰기 권한이 없어 롤백할 수 없습니다."
            return
        }

        isRollingBackApp = true
        showRollbackPrompt = false
        updateStatusText = "이전 버전 무결성 확인 중..."
        defer {
            isRollingBackApp = false
            updateStatusText = ""
        }

        do {
            let backupApp = Self.rollbackAppURL
            let signStatus = try await Self.runToolOffMain(
                "/usr/bin/codesign",
                args: ["--verify", "--deep", "--strict", backupApp.path]
            )
            guard signStatus == 0 else {
                errorMessage = "백업된 이전 버전의 서명 검증에 실패해 롤백을 중단했습니다."
                return
            }

            let failedVer = currentAppVersion
            let restoredVer = rollbackBackupMeta?.previous_version
                ?? (Bundle(url: backupApp)?.infoDictionary?["CFBundleVersion"] as? String)
                ?? "이전"

            blockedUpdateVersion = failedVer
            UserDefaults.standard.set(failedVer, forKey: "ai_office_blocked_update_version")

            let fm = FileManager.default
            try? fm.removeItem(at: Self.pendingUpdateCheckURL)
            let notice = RolledBackNotice(failed_version: failedVer, restored_version: restoredVer)
            if let noticeData = try? JSONEncoder().encode(notice) {
                try? noticeData.write(to: Self.rolledBackNoticeURL, options: .atomic)
            }

            let workRoot = fm.temporaryDirectory
                .appendingPathComponent("ai-office-rollback-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: workRoot, withIntermediateDirectories: true)

            let pid = ProcessInfo.processInfo.processIdentifier
            let script = """
            PID=\(pid)
            TARGET=\(Self.shQuote(currentBundle.path))
            BACKUP=\(Self.shQuote(backupApp.path))
            WORK=\(Self.shQuote(workRoot.path))
            STAGE="$WORK/restore.app"
            i=0
            while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
              sleep 0.25
              i=$((i + 1))
            done
            if kill -0 "$PID" 2>/dev/null; then
              rm -rf "$WORK"
              exit 1
            fi
            if /usr/bin/ditto "$BACKUP" "$STAGE"; then
              /usr/bin/xattr -cr "$STAGE" 2>/dev/null || true
              if [ ! -e "$TARGET" ] || mv "$TARGET" "$WORK/broken.app"; then
                if mv "$STAGE" "$TARGET"; then
                  touch "$TARGET" 2>/dev/null || true
                  LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
                  [ -x "$LSREG" ] && "$LSREG" -f "$TARGET" >/dev/null 2>&1 || true
                  /usr/bin/open "$TARGET"
                else
                  [ ! -e "$WORK/broken.app" ] || mv "$WORK/broken.app" "$TARGET"
                  /usr/bin/open "$TARGET"
                fi
              else
                /usr/bin/open "$TARGET"
              fi
            else
              /usr/bin/open "$TARGET"
            fi
            rm -rf "$WORK"
            """

            updateStatusText = "이전 버전(v\(restoredVer))으로 복구 후 재실행 중..."
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", script]
            try helper.run()

            NSApp.terminate(nil)
        } catch {
            errorMessage = "롤백 적용 실패: \(error.localizedDescription)"
        }
    }

    func runUpdateCheckLoop() async {
        // 앱 시작 직후 잠시 대기한 뒤 확인, 이후 30분마다 재확인
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        while !Task.isCancelled {
            if !hasEmptyAPIKey {
                await checkForAppUpdate(manual: false)
            }
            try? await Task.sleep(nanoseconds: 1_800_000_000_000)
        }
    }

    func checkForAppUpdate(manual: Bool) async {
        if isCheckingUpdate { return }
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }
        do {
            let (data, resp) = try await relayGET(path: "/api/app/mac/latest", timeout: 12)
            guard resp.statusCode == 200 else {
                if manual {
                    showBanner("업데이트 확인 실패 (HTTP \(resp.statusCode))")
                }
                return
            }
            let info = try JSONDecoder().decode(MacReleaseInfo.self, from: data)
            if info.available, let ver = info.version, !ver.isEmpty, Self.isVersion(ver, newerThan: currentAppVersion) {
                if !blockedUpdateVersion.isEmpty && ver != blockedUpdateVersion {
                    // A newer version beyond the previously rolled-back one is available.
                    blockedUpdateVersion = ""
                    UserDefaults.standard.removeObject(forKey: "ai_office_blocked_update_version")
                }
                availableUpdate = info
                if manual {
                    dismissedUpdateVersion = ""
                    if ver == blockedUpdateVersion {
                        blockedUpdateVersion = ""
                        UserDefaults.standard.removeObject(forKey: "ai_office_blocked_update_version")
                        showBanner("이전에 롤백했던 v\(ver) 버전입니다. 원하시면 상단 버튼으로 다시 설치할 수 있어요.")
                    } else {
                        showBanner("새 버전(v\(ver))을 찾았습니다. 상단 버튼을 눌러 바로 업데이트하세요.")
                    }
                }
            } else {
                availableUpdate = nil
                if manual {
                    if let ver = info.version, !ver.isEmpty, ver != currentAppVersion {
                        showBanner("현재 설치된 버전(v\(currentAppVersion))이 서버 배포본(v\(ver))보다 최신입니다. 다른 맥에 배포하려면 설정에서 '빌드 · 배포'를 눌러주세요.")
                    } else {
                        showBanner("이미 최신 버전(v\(currentAppVersion))을 사용 중입니다.")
                    }
                }
            }
        } catch {
            if manual {
                showBanner("업데이트 확인 실패: \(error.localizedDescription)")
            }
        }
    }

    func performAppUpdate() async {
        guard !isUpdatingApp,
              !isRollingBackApp,
              let info = availableUpdate,
              info.available,
              let targetVer = info.version,
              Self.isVersion(targetVer, newerThan: currentAppVersion),
              let expectedSHA = info.sha256?.lowercased(),
              !expectedSHA.isEmpty else {
            return
        }

        let currentBundle = Bundle.main.bundleURL.standardizedFileURL
        guard currentBundle.pathExtension == "app" else {
            errorMessage = "개발 실행 환경에서는 자동 교체를 지원하지 않습니다. 배포된 .app에서 실행해 주세요."
            return
        }
        let parentDir = currentBundle.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            errorMessage = "앱 폴더(\(parentDir.path))에 쓰기 권한이 없어 자동 업데이트할 수 없습니다."
            return
        }

        isUpdatingApp = true
        updateStatusText = "v\(targetVer) 다운로드 중..."
        defer {
            isUpdatingApp = false
            updateStatusText = ""
        }

        do {
            let dlPath = info.download_path ?? "/api/app/mac/download"
            let (zipData, resp) = try await relayGET(path: dlPath, timeout: 120)
            guard resp.statusCode == 200 else {
                errorMessage = "업데이트 다운로드 실패 (HTTP \(resp.statusCode))"
                return
            }

            updateStatusText = "무결성 검증 중..."
            let actualSHA = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
            guard actualSHA == expectedSHA else {
                errorMessage = "다운로드 파일 검증(SHA-256)이 일치하지 않아 업데이트를 중단했습니다."
                return
            }

            updateStatusText = "압축 해제 및 설치 준비 중..."
            let fm = FileManager.default
            let workRoot = fm.temporaryDirectory
                .appendingPathComponent("ai-office-ota-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: workRoot, withIntermediateDirectories: true)
            let zipURL = workRoot.appendingPathComponent("update.zip")
            let extractDir = workRoot.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try zipData.write(to: zipURL, options: .atomic)

            let extractStatus = try await Self.runToolOffMain(
                "/usr/bin/ditto",
                args: ["-x", "-k", zipURL.path, extractDir.path]
            )
            guard extractStatus == 0 else {
                try? fm.removeItem(at: workRoot)
                errorMessage = "압축 해제에 실패했습니다 (ditto exit \(extractStatus))."
                return
            }

            let contents = (try? fm.contentsOfDirectory(
                at: extractDir,
                includingPropertiesForKeys: nil
            )) ?? []
            guard let extractedApp = contents.first(where: {
                $0.pathExtension == "app"
                    && fm.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path)
            }) else {
                try? fm.removeItem(at: workRoot)
                errorMessage = "다운로드된 패키지에서 .app을 찾지 못했습니다."
                return
            }

            _ = try? await Self.runToolOffMain("/usr/bin/xattr", args: ["-cr", extractedApp.path])

            // 서명이 깨졌거나 다른 앱이면 지금 앱을 건드리지 않고 멈춘다.
            // 임의(ad-hoc) 서명이라 누가 만들었는지는 확인하지 못한다. 릴레이 서버가 뚫리면 가짜 앱을 막지 못한다.
            let signStatus = try await Self.runToolOffMain(
                "/usr/bin/codesign",
                args: ["--verify", "--deep", "--strict", extractedApp.path]
            )
            let newInfo = Bundle(url: extractedApp)?.infoDictionary
            guard signStatus == 0,
                  newInfo?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                  newInfo?["CFBundleVersion"] as? String == targetVer else {
                try? fm.removeItem(at: workRoot)
                errorMessage = "새 버전의 서명이나 앱 정보가 올바르지 않아 업데이트를 중단했습니다. 지금 앱은 그대로입니다."
                return
            }

            // Keep last-known-good backup in Application Support/AIOffice/Rollback/Previous.app.
            // Never overwrite a known-good backup with a still-unverified version.
            let rollbackRoot = Self.rollbackRootURL
            try fm.createDirectory(at: rollbackRoot, withIntermediateDirectories: true)
            let rollbackApp = Self.rollbackAppURL
            let hasPendingUnverified = fm.fileExists(atPath: Self.pendingUpdateCheckURL.path)
            let hasExistingBackup = fm.fileExists(atPath: rollbackApp.appendingPathComponent("Contents/Info.plist").path)
            let prevVerForBackup: String
            if !hasPendingUnverified || !hasExistingBackup {
                updateStatusText = "현재 정상 버전(v\(currentAppVersion)) 백업 중..."
                let stagingBackup = rollbackRoot.appendingPathComponent("Previous.staging.app", isDirectory: true)
                try? fm.removeItem(at: stagingBackup)
                let backupStatus = try await Self.runToolOffMain(
                    "/usr/bin/ditto",
                    args: [currentBundle.path, stagingBackup.path]
                )
                if backupStatus == 0 {
                    try? fm.removeItem(at: rollbackApp)
                    try fm.moveItem(at: stagingBackup, to: rollbackApp)
                    let iso = ISO8601DateFormatter().string(from: Date())
                    let meta = RollbackBackupMeta(
                        previous_version: currentAppVersion,
                        target_version: targetVer,
                        backed_up_at: iso,
                        source: "ota"
                    )
                    if let metaData = try? JSONEncoder().encode(meta) {
                        try? metaData.write(to: Self.rollbackMetaURL, options: .atomic)
                    }
                }
                prevVerForBackup = currentAppVersion
            } else {
                prevVerForBackup = rollbackBackupMeta?.previous_version ?? currentAppVersion
            }

            // Record pending check & clear boot heartbeat before relaunching into the new version.
            try? fm.removeItem(at: Self.bootHeartbeatURL)
            let pending = PendingUpdateCheck(
                new_version: targetVer,
                previous_version: prevVerForBackup,
                updated_at: Date().timeIntervalSince1970
            )
            if let pendingData = try? JSONEncoder().encode(pending) {
                try? pendingData.write(to: Self.pendingUpdateCheckURL, options: .atomic)
            }

            updateStatusText = "새 버전 적용 후 재실행 중..."
            let pid = ProcessInfo.processInfo.processIdentifier
            let targetPath = currentBundle.path
            let tempSwapBackup = targetPath + ".ota-backup"
            let script = """
            PID=\(pid)
            TARGET=\(Self.shQuote(targetPath))
            NEWAPP=\(Self.shQuote(extractedApp.path))
            TEMP_BAK=\(Self.shQuote(tempSwapBackup))
            ROLLBACK_APP=\(Self.shQuote(rollbackApp.path))
            BOOT_OK=\(Self.shQuote(Self.bootHeartbeatURL.path))
            PENDING_CHK=\(Self.shQuote(Self.pendingUpdateCheckURL.path))
            NOTICE_FILE=\(Self.shQuote(Self.rolledBackNoticeURL.path))
            NEW_VER=\(Self.shQuote(targetVer))
            PREV_VER=\(Self.shQuote(prevVerForBackup))
            WORK=\(Self.shQuote(workRoot.path))
            i=0
            while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
              sleep 0.25
              i=$((i + 1))
            done
            if kill -0 "$PID" 2>/dev/null; then  # 이전 앱이 안 꺼졌으면 바꾸지 않는다
              rm -f "$PENDING_CHK"
              rm -rf "$WORK"
              exit 1
            fi
            # 새 앱이 정상 부팅(프로세스 생존 + UI 하트비트)하는지 12초 동안 감시한다.
            export LC_ALL=en_US.UTF-8
            running() { /bin/ps -axo comm= | /usr/bin/grep -qF "$TARGET/Contents/MacOS/"; }
            stays_open_and_booted() {
              n=0
              while [ "$n" -lt 24 ] && ! running; do sleep 0.5; n=$((n + 1)); done
              running || return 1
              n=0
              while [ "$n" -lt 12 ]; do
                running || return 1
                sleep 1
                n=$((n + 1))
              done
              [ -f "$BOOT_OK" ] || return 1
              return 0
            }
            reopen() { touch "$TARGET" 2>/dev/null; /usr/bin/open "$TARGET"; }  # Dock 아이콘 새로 고침
            ask_rollback_popup() {
              local choice
              choice=$(/usr/bin/osascript - "$NEW_VER" "$PREV_VER" <<'APPLESCRIPT' 2>/dev/null || true
            on run argv
              set newVer to item 1 of argv
              set prevVer to item 2 of argv
              set msg to "AI 비서실 업데이트(v" & newVer & ") 이후 앱이 정상 실행되지 않았습니다." & return & return & "바로 이전 정상 버전(v" & prevVer & ")으로 롤백할까요?" & return & "(25초 동안 응답이 없으면 자동으로 이전 버전으로 복구합니다.)"
              set res to display dialog msg with title "AI 비서실 업데이트 복구" buttons {"현재 버전 유지", "이전 버전으로 롤백"} default button "이전 버전으로 롤백" with icon caution giving up after 25
              if gave up of res then
                return "ROLLBACK"
              else if button returned of res is "이전 버전으로 롤백" then
                return "ROLLBACK"
              else
                return "KEEP"
              end if
            end run
            APPLESCRIPT
              )
              [ "$choice" != "KEEP" ]
            }
            rm -rf "$TEMP_BAK"
            if mv "$TARGET" "$TEMP_BAK"; then
              if mv "$NEWAPP" "$TARGET" && reopen && stays_open_and_booted; then
                rm -rf "$TEMP_BAK"
              else
                pkill -f "$TARGET/Contents/MacOS/" 2>/dev/null || true
                sleep 0.5
                if ask_rollback_popup; then
                  [ ! -e "$TARGET" ] || mv "$TARGET" "$WORK/failed.app"
                  if [ -d "$TEMP_BAK" ]; then
                    [ -e "$TARGET" ] || mv "$TEMP_BAK" "$TARGET"
                  elif [ -d "$ROLLBACK_APP" ]; then
                    /usr/bin/ditto "$ROLLBACK_APP" "$TARGET"
                  fi
                  rm -f "$PENDING_CHK"
                  printf '{"failed_version":"%s","restored_version":"%s"}\\n' "$NEW_VER" "$PREV_VER" > "$NOTICE_FILE" 2>/dev/null || true
                  reopen
                else
                  rm -rf "$TEMP_BAK"
                  rm -f "$PENDING_CHK"
                  reopen
                fi
              fi
            else
              rm -f "$PENDING_CHK"
              reopen
            fi
            rm -rf "$WORK"
            """
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", script]
            try helper.run()

            NSApp.terminate(nil)
        } catch {
            errorMessage = "업데이트 적용 실패: \(error.localizedDescription)"
        }
    }

    private static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runToolOffMain(_ path: String, args: [String]) async throws -> Int32 {
        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = args
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        }.value
    }
}

struct AppUpdateBannerView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        if store.shouldShowUpdateBanner, let info = store.availableUpdate, let ver = info.version {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("새 버전 v\(ver) 업데이트가 있어요")
                        .font(.caption.bold())
                    if let notes = info.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if store.isUpdatingApp {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(store.updateStatusText.isEmpty ? "업데이트 중..." : store.updateStatusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button("지금 업데이트") {
                        Task { await store.performAppUpdate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        store.dismissCurrentUpdate()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("이번 세션에서는 숨기기")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.10))
        }
    }
}
