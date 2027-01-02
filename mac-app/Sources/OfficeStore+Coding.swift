import Foundation

// Coding ON/OFF와 작업할 저장소.
extension OfficeStore {
    private static let cachedReposKey = "ai_office_cached_local_repos"
    private static let cachedReposVersionKey = "ai_office_cached_repos_app_version"
    private static let tccProtectedHomeFolders: Set<String> = [
        "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications",
    ]

    func refreshLocalBridgeState(force: Bool = false) {
        let ver = currentAppVersion
        let defaults = UserDefaults.standard
        if !force, defaults.string(forKey: Self.cachedReposVersionKey) == ver {
            let cached = defaults.stringArray(forKey: Self.cachedReposKey) ?? []
            self.localRepos = cached
            if self.bridgeSelectedRepo.isEmpty, let first = cached.first {
                self.bridgeSelectedRepo = first
            }
            return
        }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var roots: [URL] = []
        if let envDirs = ProcessInfo.processInfo.environment["AI_OFFICE_REPOS_DIR"], !envDirs.isEmpty {
            for raw in envDirs.split(separator: ":") {
                let expanded = NSString(string: String(raw)).expandingTildeInPath
                roots.append(URL(fileURLWithPath: expanded))
            }
        } else {
            roots = [
                home.appendingPathComponent("Jinchaejapchae"),
                home.appendingPathComponent("Projects"),
                home.appendingPathComponent("projects"),
                home.appendingPathComponent("GitHub"),
                home.appendingPathComponent("github"),
                home.appendingPathComponent("repos"),
                home.appendingPathComponent("Repos"),
                home.appendingPathComponent("dev"),
                home.appendingPathComponent("code"),
                home.appendingPathComponent("workspace"),
                home.appendingPathComponent("Documents/GitHub"),
                home,
            ]
        }

        var foundSet: Set<String> = []
        for root in roots {
            let isHomeRoot = (root.standardizedFileURL == home.standardizedFileURL)
            if !isHomeRoot, fm.fileExists(atPath: root.appendingPathComponent(".git").path) {
                foundSet.insert(root.lastPathComponent)
            }
            guard let children = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for child in children {
                if isHomeRoot, Self.tccProtectedHomeFolders.contains(child.lastPathComponent) {
                    continue
                }
                if fm.fileExists(atPath: child.appendingPathComponent(".git").path) {
                    foundSet.insert(child.lastPathComponent)
                }
            }
        }
        let sortedRepos = Array(foundSet).sorted { a, b in
            a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
        self.localRepos = sortedRepos
        if self.bridgeSelectedRepo.isEmpty, let first = sortedRepos.first {
            self.bridgeSelectedRepo = first
        }
        defaults.set(sortedRepos, forKey: Self.cachedReposKey)
        defaults.set(ver, forKey: Self.cachedReposVersionKey)
    }

    func setBridgeWorkMode(_ workMode: Bool) {
        guard codingReady else { return showBanner("서버에 연결한 뒤 바꿀 수 있습니다") }
        bridgeWorkMode = workMode
        codingChanged()
    }

    func setBridgeTargetMode(_ target: CodingTargetMode) {
        bridgeTargetMode = target
        codingChanged()
    }

    func selectExistingBridgeRepo(_ repo: String) {
        bridgeSelectedRepo = repo
        bridgeIsNewProject = false
        codingChanged()
    }

    func commitNewProjectSelection() {
        let clean = newProjectNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let validRe = try? NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: [])
        let ns = clean as NSString
        let ok = validRe?.firstMatch(in: clean, range: NSRange(location: 0, length: ns.length)) != nil && !clean.contains("..")
        guard ok else {
            newProjectNameError = "영문·숫자로 시작하고 영문·숫자·-·_·.만 1~64자로 입력해 주세요."
            return
        }
        bridgeSelectedRepo = clean
        bridgeIsNewProject = true
        codingChanged()
        newProjectNameError = ""
        showNewProjectSheet = false
        showBanner("✨ 새 프로젝트 '\(clean)' 선택됨 — 지시 후 승인하시면 로컬 git 저장소가 자동 생성됩니다.")
    }

    var bridgeRepoDisplayLabel: String {
        let repo = bridgeSelectedRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        if repo.isEmpty { return "저장소" }
        return bridgeIsNewProject ? "✨ 새: \(repo)" : repo
    }

    var bridgeRepoMessageTag: String {
        let repo = bridgeSelectedRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        if repo.isEmpty { return "" }
        return bridgeIsNewProject ? "[새프로젝트:\(repo)]" : repo
    }

    func applyCodeBridgePrefix(repo overrideRepo: String? = nil) {
        let targetRepo = (overrideRepo ?? bridgeSelectedRepo).trimmingCharacters(in: .whitespacesAndNewlines)
        if let overrideRepo, !overrideRepo.isEmpty {
            bridgeSelectedRepo = overrideRepo
        }
        var prefixParts: [String] = []
        if bridgeWorkMode {
            prefixParts.append("[작업]")
        }
        if !targetRepo.isEmpty {
            prefixParts.append(targetRepo)
        }
        let tag = prefixParts.isEmpty ? "" : (prefixParts.joined(separator: " ") + " ")

        var remainder = composerState.draft.trimmingCharacters(in: .whitespaces)
        var existingMention = ""
        if let mRe = try? NSRegularExpression(pattern: #"^(@\S+)\s*"#, options: []) {
            let ns = remainder as NSString
            if let m = mRe.firstMatch(in: remainder, range: NSRange(location: 0, length: ns.length)),
               let r = Range(m.range(at: 1), in: remainder),
               let full = Range(m.range, in: remainder) {
                existingMention = String(remainder[r]) + " "
                remainder.removeSubrange(full)
            }
        }
        if let stripRe = try? NSRegularExpression(
            pattern: #"^(?:\[작업\]\s+)?(?:([A-Za-z0-9_.-]+)\s+)?"#,
            options: [.caseInsensitive]
        ) {
            let ns = remainder as NSString
            if let m = stripRe.firstMatch(in: remainder, range: NSRange(location: 0, length: ns.length)),
               let r = Range(m.range, in: remainder) {
                let matchedHead = String(remainder[r])
                if matchedHead.contains("[작업]") || localRepos.contains(where: { repo in matchedHead.localizedCaseInsensitiveContains(repo) }) {
                    remainder.removeSubrange(r)
                }
            }
        }
        composerState.draft = existingMention + tag + remainder.trimmingCharacters(in: .whitespaces)
    }

    func sendQuickBridgeAction(agentSource: String, command: String, bannerText: String) async -> Bool {
        guard !isSending else { return false }
        let mention = (agentSource == "antigravity") ? "@Antigravity" : "@Claude"
        let text = "\(mention) \(command)"
        isSending = true
        defer { isSending = false }

        var payload: [String: Any] = [
            "message": text,
            "attachments": [String](),
            "mention_only": true,
            "session_id": currentSessionID,
            "participants": [agentSource],
            "meeting_turns": 1,
            "target": agentSource,
        ]
        if let active = activeMeeting {
            payload["meeting_id"] = active.meeting_id
        }
        do {
            let req = try makeRequest(path: "/api/chat/send", method: "POST", jsonBody: payload)
            _ = try await performData(req)
            showBanner(bannerText)
            await refreshFeed()
            return true
        } catch {
            errorMessage = RelayErrorText.message(for: error)
            return false
        }
    }
}
