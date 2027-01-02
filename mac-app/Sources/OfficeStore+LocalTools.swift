import Foundation

// 이 맥의 도우미 스크립트 실행.
extension OfficeStore {
    func triggerInstantPoll() async {
        guard !isPollingNow else { return }
        isPollingNow = true
        defer { isPollingNow = false }

        let script = Self.toolPath("poller.py")
        guard FileManager.default.fileExists(atPath: script) else {
            errorMessage = "poller.py를 찾을 수 없습니다: \(script)"
            return
        }
        showBanner("Antigravity · Claude · Gemini 호출 확인 중…")
        let exitCode = await runLocalPython(args: [
            script, "--once", "--sources", "antigravity,claude,gemini",
            "--auto-pass", "--auto-guard", "--auto-reply",
        ])
        await refreshFeed()
        if exitCode == 0 {
            showBanner("즉시 확인을 마쳤습니다.")
        } else {
            errorMessage = "즉시 확인 중 오류가 발생했습니다 (코드 \(exitCode))."
        }
    }

    func runDailyArchive() async {
        guard !isArchiving else { return }
        isArchiving = true
        defer { isArchiving = false }

        let script = Self.toolPath("archive_daily.py")
        if FileManager.default.fileExists(atPath: script) {
            showBanner("Vault · Google Drive 일일 정리 저장 중…")
            let exitCode = await runLocalPython(args: [script])
            if exitCode == 0 {
                showBanner("오늘 대화 정리를 Vault와 Google Drive에 저장했습니다.")
            } else {
                errorMessage = "일일 정리 저장 실패 (코드 \(exitCode))."
            }
            return
        }

        // Built-in standalone archiver (for MacBooks without Claude-config, e.g. wife's MacBook)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone(identifier: "Asia/Seoul")
        let today = df.string(from: Date())
        var lines: [String] = ["# AI 비서실 일일 정리 (\(today))"]
        for item in items where item.passed != true {
            let who = OfficeCatalog.displayName(for: item.source)
            let body = (item.source == "web" ? (item.message ?? "") : (item.reply ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }
            let t = TimeHelper.shortTime(item.replied_at ?? item.created_at)
            lines.append("## \(who) \(t)\n\n\(body)")
        }
        let html = ArtifactExtractor.renderMarkdownHTML(lines.joined(separator: "\n\n---\n\n"))

        let home = FileManager.default.homeDirectoryForCurrentUser
        let cloudStorage = home.appendingPathComponent("Library/CloudStorage")
        var baseRoot: URL? = nil
        if let entries = try? FileManager.default.contentsOfDirectory(at: cloudStorage, includingPropertiesForKeys: nil) {
            for entry in entries.sorted(by: { a, b in a.lastPathComponent < b.lastPathComponent }) {
                if entry.lastPathComponent.hasPrefix("GoogleDrive-") {
                    for sub in ["내 드라이브", "My Drive"] {
                        let cand = entry.appendingPathComponent(sub)
                        if FileManager.default.fileExists(atPath: cand.path) {
                            baseRoot = cand
                            break
                        }
                    }
                    if baseRoot != nil { break }
                }
            }
        }
        let usedDrive = (baseRoot != nil)
        let targetDir = (baseRoot ?? home.appendingPathComponent("Documents"))
            .appendingPathComponent("AI 비서실 대화기록")
            .appendingPathComponent(today)
        let outFile = targetDir.appendingPathComponent("\(today)-일일정리.html")
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try html.write(to: outFile, atomically: true, encoding: .utf8)
            if usedDrive {
                showBanner("오늘 대화를 Google Drive에 저장했습니다 (\(today)-일일정리.html)")
            } else {
                showBanner("오늘 대화를 문서 폴더에 저장했습니다 (AI 비서실 대화기록/\(today)/)")
            }
        } catch {
            errorMessage = "일일 저장 실패: \(error.localizedDescription)"
        }
    }

    private func runLocalPython(args: [String]) async -> Int32 {
        let relay = relayURL  // 도움 스크립트도 이 앱과 같은 릴레이에만 키를 보내게 한다
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = ["python3"] + args
                var env = ProcessInfo.processInfo.environment
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:\(home)/.antigravity/antigravity/bin:\(home)/.npm-global/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                env["AI_OFFICE_RELAY_URL"] = relay
                proc.environment = env
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus)
                } catch {
                    continuation.resume(returning: -1)
                }
            }
        }
    }
}
