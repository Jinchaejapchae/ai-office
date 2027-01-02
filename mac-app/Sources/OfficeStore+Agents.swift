import Foundation

// 비서 고르기, 연결 상태, 한도.
extension OfficeStore {
    var activeDisplayAgents: [AgentInfo] {
        var activeIDs: Set<String> = []
        if chatMode == .oneOnOne {
            activeIDs.insert(oneOnOneTarget)
        } else if selectedParticipants.isEmpty {
            for a in OfficeCatalog.coreAgents { activeIDs.insert(a.id) }
        } else {
            activeIDs.formUnion(selectedParticipants)
        }
        for item in pendingItems where item.source != "web" {
            activeIDs.insert(item.source)
        }
        return OfficeCatalog.agents.filter { activeIDs.contains($0.id) }
    }

    func toggleParticipant(_ id: String) {
        if selectedParticipants.contains(id) {
            selectedParticipants.remove(id)
        } else {
            selectedParticipants.insert(id)
        }
        let ordered = OfficeCatalog.agents.map { $0.id }.filter { selectedParticipants.contains($0) }
        UserDefaults.standard.set(ordered, forKey: "ai_office_selected_participants")
    }

    func insertMention(for agentID: String) {
        let cand = ComposerDraftState.allMentionCandidates.first(where: { $0.id == agentID })
        let tag = cand?.insertText ?? "@\(OfficeCatalog.displayName(for: agentID)) "
        let cur = composerState.draft
        let prefix = cur.isEmpty || cur.hasSuffix(" ") || cur.hasSuffix("\n") ? "" : " "
        composerState.draft += "\(prefix)\(tag)"
    }

    func modelUsageInfo(for agentID: String) -> ModelUsageInfo? {
        guard let info = ModelUsageFormat.info(usage: agentUsage[agentID], status: agentStatusEntries[agentID]) else { return nil }
        if agentID == "muse" {
            // 뮤즈는 따로 한도가 없고, 실제로 답한 모델(via)의 한도를 같이 보여 준다.
            let labels = ["claude": "Claude", "gemini": "Gemini", "antigravity": "Antigravity", "gpt": "ChatGPT"]
            if let label = labels[agentUsage[agentID]?.via ?? ""] {
                return ModelUsageInfo(bar: info.bar, text: info.text,
                                      sub: info.bar == nil ? "\(label)로 답해요" : "\(label) · \(info.sub)", low: info.low)
            }
        }
        return info
    }

    func isAgentConnected(_ agentID: String) -> Bool {
        if let st = localAuthStatus[agentID], !st.isEmpty { return true }
        if onlineAgentIDs.contains(agentID) { return true }
        return items.contains(where: { $0.source == agentID && !($0.reply ?? "").isEmpty })
    }

    var connectedAgentIDs: Set<String> {
        let pendingSources = Set(pendingItems.map { $0.source })
        var out: Set<String> = []
        for agent in OfficeCatalog.agents {
            if isAgentConnected(agent.id) || pendingSources.contains(agent.id) {
                out.insert(agent.id)
            }
        }
        return out
    }

    func promptConnectAgent(_ agentID: String) {
        let name = OfficeCatalog.displayName(for: agentID)
        showBanner("🔌 \(name) 모델이 현재 미연결 상태입니다. 먼저 연결해 주세요!")
        openAgentConnect(for: agentID)
    }

    func openAgentConnect(for agentID: String) {
        connectAgentID = agentID
        refreshLocalAgentAuthStatus()
        showAgentConnectSheet = true
    }

    private static var aiOfficeConfigDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/ai-office")
    }

    private static var agentProfilesFileURL: URL {
        aiOfficeConfigDir.appendingPathComponent("agent_profiles.json")
    }

    func findLocalBinary(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = [
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.antigravity/antigravity/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
        ]
        let fm = FileManager.default
        for d in dirs {
            let full = "\(d)/\(name)"
            if fm.isExecutableFile(atPath: full) { return full }
        }
        return nil
    }

    private func hasNonEmptyKeyFile(_ filename: String) -> Bool {
        let url = Self.aiOfficeConfigDir.appendingPathComponent(filename)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return raw.split(separator: "\n").contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    func refreshLocalAgentAuthStatus() {
        var map: [String: String] = [:]
        if findLocalBinary("claude") != nil { map["claude"] = "로컬 CLI 감지됨" }
        if findLocalBinary("agy") != nil { map["antigravity"] = "로컬 CLI 감지됨" }
        if hasNonEmptyKeyFile("gemini_api_key") {
            map["gemini"] = "API 키 저장됨"
        } else if findLocalBinary("gemini") != nil {
            map["gemini"] = "로컬 CLI 감지됨"
        }
        if hasNonEmptyKeyFile("openai_api_key") {
            map["gpt"] = "API 키 저장됨"
        } else if findLocalBinary("codex") != nil {
            map["gpt"] = "Codex CLI 감지됨"
        }
        if let data = try? Data(contentsOf: Self.agentProfilesFileURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            for (agentID, prof) in obj {
                let mode = (prof["mode"] as? String ?? "").lowercased()
                let label = (prof["provider_label"] as? String ?? mode)
                let key = (prof["api_key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !mode.isEmpty && mode != "relay_only" && (!key.isEmpty || mode == "codex" || mode == "claude" || mode == "agy") {
                    map[agentID] = "연결됨 (\(label))"
                }
            }
        }
        localAuthStatus = map
    }

    func saveAgentAPIProfile(agentID: String, mode: String, providerLabel: String, baseURL: String, model: String, apiKey: String) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }
        let fm = FileManager.default
        let dir = Self.aiOfficeConfigDir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        if agentID == "gemini" && mode == "gemini_api" {
            let fileURL = dir.appendingPathComponent("gemini_api_key")
            try? (trimmedKey + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } else if agentID == "gpt" && mode == "openai_api" && baseURL.trimmingCharacters(in: .whitespacesAndNewlines) == "https://api.openai.com/v1" {
            let fileURL = dir.appendingPathComponent("openai_api_key")
            try? (trimmedKey + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } else {
            let fileURL = Self.agentProfilesFileURL
            var existing: [String: [String: Any]] = [:]
            if let data = try? Data(contentsOf: fileURL),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
                existing = parsed
            }
            existing[agentID] = [
                "mode": mode,
                "provider_label": providerLabel,
                "base_url": baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
                "api_key": trimmedKey,
            ]
            if let outData = try? JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted, .sortedKeys]) {
                try? outData.write(to: fileURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        }
        refreshLocalAgentAuthStatus()
        showBanner("\(OfficeCatalog.displayName(for: agentID)) API 키를 안전하게 저장했습니다 (chmod 600)")
    }

    func disconnectAgentProfile(agentID: String) {
        let fm = FileManager.default
        let dir = Self.aiOfficeConfigDir
        if agentID == "gemini" {
            try? fm.removeItem(at: dir.appendingPathComponent("gemini_api_key"))
        } else if agentID == "gpt" {
            try? fm.removeItem(at: dir.appendingPathComponent("openai_api_key"))
        }
        let fileURL = Self.agentProfilesFileURL
        if let data = try? Data(contentsOf: fileURL),
           var parsed = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            parsed.removeValue(forKey: agentID)
            if let outData = try? JSONSerialization.data(withJSONObject: parsed, options: [.prettyPrinted, .sortedKeys]) {
                try? outData.write(to: fileURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        }
        refreshLocalAgentAuthStatus()
        showBanner("\(OfficeCatalog.displayName(for: agentID)) 저장된 API 연결을 해제했습니다")
    }

    func launchTerminalLogin(command: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        try? proc.run()
        showBanner("터미널 로그인 창을 열었습니다")
    }
}
