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

extension OfficeStore {
    var currentAppVersion: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "2.0"
    }

    var shouldShowUpdateBanner: Bool {
        guard let info = availableUpdate,
              info.available,
              let ver = info.version,
              !ver.isEmpty,
              ver != currentAppVersion,
              ver != dismissedUpdateVersion else {
            return false
        }
        return true
    }

    func dismissCurrentUpdate() {
        if let ver = availableUpdate?.version {
            dismissedUpdateVersion = ver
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
            if info.available, let ver = info.version, !ver.isEmpty, ver != currentAppVersion {
                availableUpdate = info
                if manual {
                    dismissedUpdateVersion = ""
                    showBanner("새 버전(v\(ver))을 찾았습니다. 상단 버튼을 눌러 바로 업데이트하세요.")
                }
            } else {
                availableUpdate = nil
                if manual {
                    showBanner("이미 최신 버전(v\(currentAppVersion))을 사용 중입니다.")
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
              let info = availableUpdate,
              info.available,
              let targetVer = info.version,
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
            let workRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("ai-office-ota-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
            let zipURL = workRoot.appendingPathComponent("update.zip")
            let extractDir = workRoot.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try zipData.write(to: zipURL, options: .atomic)

            let extractStatus = try await Self.runToolOffMain(
                "/usr/bin/ditto",
                args: ["-x", "-k", zipURL.path, extractDir.path]
            )
            guard extractStatus == 0 else {
                try? FileManager.default.removeItem(at: workRoot)
                errorMessage = "압축 해제에 실패했습니다 (ditto exit \(extractStatus))."
                return
            }

            let contents = (try? FileManager.default.contentsOfDirectory(
                at: extractDir,
                includingPropertiesForKeys: nil
            )) ?? []
            guard let extractedApp = contents.first(where: {
                $0.pathExtension == "app"
                    && FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path)
            }) else {
                try? FileManager.default.removeItem(at: workRoot)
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
                try? FileManager.default.removeItem(at: workRoot)
                errorMessage = "새 버전의 서명이나 앱 정보가 올바르지 않아 업데이트를 중단했습니다. 지금 앱은 그대로입니다."
                return
            }

            updateStatusText = "새 버전 적용 후 재실행 중..."
            let pid = ProcessInfo.processInfo.processIdentifier
            let targetPath = currentBundle.path
            let backupPath = targetPath + ".ota-backup"
            let script = """
            PID=\(pid)
            TARGET=\(Self.shQuote(targetPath))
            NEWAPP=\(Self.shQuote(extractedApp.path))
            BACKUP=\(Self.shQuote(backupPath))
            WORK=\(Self.shQuote(workRoot.path))
            i=0
            while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
              sleep 0.25
              i=$((i + 1))
            done
            if kill -0 "$PID" 2>/dev/null; then  # 이전 앱이 안 꺼졌으면 바꾸지 않는다
              rm -rf "$WORK"
              exit 1
            fi
            # 새 앱이 10초 동안 켜져 있는지 본다. ps가 한글 경로를 그대로 보여 주도록 UTF-8을 쓴다.
            export LC_ALL=en_US.UTF-8
            running() { /bin/ps -axo comm= | /usr/bin/grep -qF "$TARGET/Contents/MacOS/"; }
            stays_open() {
              n=0
              while [ "$n" -lt 20 ] && ! running; do sleep 0.5; n=$((n + 1)); done
              n=0
              while [ "$n" -lt 10 ]; do running || return 1; sleep 1; n=$((n + 1)); done
            }
            reopen() { touch "$TARGET" 2>/dev/null; /usr/bin/open "$TARGET"; }  # Dock 아이콘 새로 고침
            rm -rf "$BACKUP"
            if mv "$TARGET" "$BACKUP"; then
              if mv "$NEWAPP" "$TARGET" && reopen && stays_open; then
                rm -rf "$BACKUP"
              else
                [ ! -e "$TARGET" ] || mv "$TARGET" "$WORK/failed.app"
                [ -e "$TARGET" ] || mv "$BACKUP" "$TARGET"  # 새 앱을 못 치웠으면 백업을 그 안에 넣지 않고 옆에 둔다
                reopen
              fi
            else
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
