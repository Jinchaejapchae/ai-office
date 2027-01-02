import AppKit
import Foundation
import SwiftUI

// 산출물(시각화·파일) 목록, 고르기, 내려받기, 지우기.
extension OfficeStore {
    var artifacts: [WorkspaceArtifact] {
        cachedAllArtifacts.filter { art in
            !dismissedArtifactIDs.contains(art.id) && !permanentlyDeletedArtifactIDs.contains(art.id)
        }
    }

    func permanentlyDeleteArtifact(_ art: WorkspaceArtifact) async {
        await permanentlyDeleteArtifacts([art])
    }

    func permanentlyDeleteArtifacts(_ targets: [WorkspaceArtifact]) async {
        guard !targets.isEmpty, isDeletingArtifactID == nil, !isBulkDeletingArtifacts else { return }
        isBulkDeletingArtifacts = true
        if targets.count == 1 {
            isDeletingArtifactID = targets[0].id
        }
        defer {
            isDeletingArtifactID = nil
            isBulkDeletingArtifacts = false
        }
        var succeeded = 0
        var lastErr: String? = nil
        for art in targets {
            do {
                if let path = art.attachmentPath,
                   let attID = path.split(separator: "/").last.map(String.init),
                   !attID.isEmpty {
                    let req = try makeRequest(path: "/api/chat/attachment/\(attID)", method: "DELETE")
                    _ = try await performData(req)
                } else {
                    let req = try makeRequest(
                        path: "/api/chat/artifact/delete",
                        method: "POST",
                        jsonBody: ["artifact_id": art.id]
                    )
                    _ = try await performData(req)
                }
                permanentlyDeletedArtifactIDs.insert(art.id)
                if selectedArtifactID == art.id {
                    selectedArtifactID = nil
                }
                succeeded += 1
            } catch {
                lastErr = RelayErrorText.message(for: error)
            }
        }
        if succeeded > 0 {
            lastFeedETag = nil
            if targets.count == 1 {
                showBanner("'\(targets[0].filename)'을(를) 완전히 삭제했습니다.")
            } else if lastErr == nil {
                showBanner("선택한 파일 \(succeeded)개를 완전히 삭제했습니다.")
            } else {
                showBanner("\(succeeded)개 삭제 완료 (일부 실패: \(lastErr ?? ""))")
            }
            await refreshFeed()
        } else if let lastErr {
            errorMessage = "파일 삭제 실패: \(lastErr)"
        }
    }

    func codeArtifacts(for item: ChatItem) -> [WorkspaceArtifact] {
        cachedCodeArtifactsByItemID[item.id] ?? []
    }

    func attachmentArtifact(itemID: String, attachmentID: String) -> WorkspaceArtifact? {
        let targetID = "att-\(itemID)-\(attachmentID)"
        return cachedAllArtifacts.first(where: { art in art.id == targetID })
    }

    func cleanedText(for item: ChatItem, rawBody: String) -> String {
        let original = (item.source == "web") ? (item.message ?? "") : (item.reply ?? "")
        if original.isEmpty && !rawBody.isEmpty {
            return rawBody
        }
        if let cached = cachedCleanedTextByItemID[item.id] {
            return cached
        }
        return rawBody
    }

    private static let offloadedHTMLRegex = try? NSRegularExpression(
        pattern: #"<!--\s*ai-office-html-artifact:(ha_[0-9a-fA-F]{16,32})\s*-->"#,
        options: []
    )

    func offloadedHTMLArtifactID(in content: String?) -> String? {
        guard let content, content.contains("ai-office-html-artifact:"), let re = Self.offloadedHTMLRegex else {
            return nil
        }
        let ns = content as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = re.firstMatch(in: content, options: [], range: range), match.numberOfRanges >= 2 else {
            return nil
        }
        return ns.substring(with: match.range(at: 1))
    }

    func loadOffloadedHTMLArtifactIfNeeded(_ artifactID: String) async {
        guard !artifactID.isEmpty, !apiKey.isEmpty else { return }
        if loadedHTMLArtifacts[artifactID] != nil || inFlightHTMLArtifactIDs.contains(artifactID) {
            return
        }
        let requestedKey = apiKey
        inFlightHTMLArtifactIDs.insert(artifactID)
        defer { inFlightHTMLArtifactIDs.remove(artifactID) }
        do {
            let req = try makeRequest(path: "/api/chat/html-artifact/\(artifactID)")
            let data = try await performData(req)
            guard requestedKey == apiKey else { return }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let html = obj["content"] as? String, !html.isEmpty {
                loadedHTMLArtifacts[artifactID] = html
            }
        } catch {
            // Keep unloaded so user can retry on next preview/export
        }
    }

    func resolveInlineContentAsync(for art: WorkspaceArtifact) async -> String? {
        guard let inline = art.inlineContent else { return nil }
        if let hid = offloadedHTMLArtifactID(in: inline) {
            if let cached = loadedHTMLArtifacts[hid] { return cached }
            await loadOffloadedHTMLArtifactIfNeeded(hid)
            return loadedHTMLArtifacts[hid] ?? inline
        }
        return inline
    }

    private func itemCacheSignature(_ item: ChatItem) -> String {
        let raw = (item.source == "web") ? (item.message ?? "") : (item.reply ?? "")
        let attCount = item.attachments?.count ?? 0
        return "\(item.status ?? "")|\(item.display_seq ?? item.seq ?? 0)|\(raw.count)|\(attCount)"
    }

    func rebuildArtifactCaches(for items: [ChatItem], changedItemIDs: Set<String>? = nil) {
        if items.isEmpty {
            cachedAllArtifacts = []
            cachedItemArtifactsByItemID = [:]
            cachedItemSignatureByItemID = [:]
            cachedCodeArtifactsByItemID = [:]
            cachedCleanedTextByItemID = [:]
            cachedPendingItems = []
            cachedFeedRows = []
            cachedFeedBottomKey = "0||0||0"
            return
        }

        let liveIDs = Set(items.map { $0.id })
        if cachedItemSignatureByItemID.count > liveIDs.count + 40 {
            cachedItemArtifactsByItemID = cachedItemArtifactsByItemID.filter { liveIDs.contains($0.key) }
            cachedItemSignatureByItemID = cachedItemSignatureByItemID.filter { liveIDs.contains($0.key) }
            cachedCodeArtifactsByItemID = cachedCodeArtifactsByItemID.filter { liveIDs.contains($0.key) }
            cachedCleanedTextByItemID = cachedCleanedTextByItemID.filter { liveIDs.contains($0.key) }
        }

        for item in items {
            let sig = itemCacheSignature(item)
            let forced = changedItemIDs?.contains(item.id) ?? false
            if !forced && cachedItemSignatureByItemID[item.id] == sig {
                continue
            }
            cachedItemSignatureByItemID[item.id] = sig
            let raw = (item.source == "web") ? (item.message ?? "") : (item.reply ?? "")
            let hasAttachments = !(item.attachments ?? []).isEmpty
            if raw.contains("```") || hasAttachments {
                let extracted = ArtifactExtractor.extract(from: [item], includeDocs: false)
                cachedItemArtifactsByItemID[item.id] = extracted
                let inlineOnly = extracted.filter { art in art.inlineContent != nil }
                if !inlineOnly.isEmpty {
                    cachedCodeArtifactsByItemID[item.id] = inlineOnly
                } else {
                    cachedCodeArtifactsByItemID.removeValue(forKey: item.id)
                }
                cachedCleanedTextByItemID[item.id] = raw.contains("```")
                    ? ArtifactExtractor.stripVisualBlocks(from: raw)
                    : raw
            } else {
                cachedItemArtifactsByItemID.removeValue(forKey: item.id)
                cachedCodeArtifactsByItemID.removeValue(forKey: item.id)
                cachedCleanedTextByItemID[item.id] = raw
            }
        }

        var allArts: [WorkspaceArtifact] = []
        for item in items.reversed() {
            if let perItem = cachedItemArtifactsByItemID[item.id], !perItem.isEmpty {
                allArts.append(contentsOf: perItem)
            }
        }
        cachedAllArtifacts = allArts

        var seenPending = Set<String>()
        var nextPending: [ChatItem] = []
        var nextRows: [FeedRowModel] = []
        nextRows.reserveCapacity(items.count)
        var prevDayKey = ""
        for item in items {
            let isPendingOnly = (
                item.source != "web"
                && item.status == "pending"
                && (item.reply ?? "").isEmpty
                && (item.attachments ?? []).isEmpty
            )
            if isPendingOnly {
                if !seenPending.contains(item.source) {
                    seenPending.insert(item.source)
                    nextPending.append(item)
                }
                continue
            }
            let refIso = item.replied_at ?? item.created_at
            let curKey = TimeHelper.dayKey(refIso)
            let headerISO: String? = (!curKey.isEmpty && curKey != prevDayKey) ? refIso : nil
            if !curKey.isEmpty { prevDayKey = curKey }
            nextRows.append(FeedRowModel(id: item.id, item: item, dayHeaderISO: headerISO))
        }
        cachedPendingItems = nextPending
        cachedFeedRows = nextRows
        let lastRow = nextRows.last?.item
        cachedFeedBottomKey = "\(nextRows.count)|\(lastRow?.id ?? "")|\(lastRow?.reply?.count ?? 0)|\(lastRow?.status ?? "")|\(nextPending.count)"
    }

    var selectedArtifact: WorkspaceArtifact? {
        let list = artifacts
        if let sid = selectedArtifactID, let found = list.first(where: { art in art.id == sid }) {
            return found
        }
        return list.first
    }

    func dismissArtifact(_ art: WorkspaceArtifact) {
        withAnimation(OfficeMotion.fast) {
            dismissedArtifactIDs.insert(art.id)
            if selectedArtifactID == art.id {
                selectedArtifactID = nil
            }
        }
    }

    func selectArtifact(_ art: WorkspaceArtifact) {
        withAnimation(OfficeMotion.snappy) {
            dismissedArtifactIDs.remove(art.id)
            selectedArtifactID = art.id
            workspaceTab = .preview
            showWorkspace = true
            frontPane = .workspace
        }
        if let hid = offloadedHTMLArtifactID(in: art.inlineContent) {
            Task { [weak self] in
                await self?.loadOffloadedHTMLArtifactIfNeeded(hid)
            }
        }
        if let path = art.attachmentPath, previewAttachmentID != art.id {
            previewAttachmentData = nil
            previewAttachmentID = art.id
            isLoadingPreview = true
            Task { [weak self] in
                guard let self else { return }
                let data = await self.fetchAttachmentData(path: path)
                if self.previewAttachmentID == art.id {
                    self.previewAttachmentData = data
                    self.isLoadingPreview = false
                }
            }
        }
    }

    func ensureSelectedAttachmentLoaded() {
        guard let art = selectedArtifact else { return }
        if let hid = offloadedHTMLArtifactID(in: art.inlineContent) {
            Task { [weak self] in
                await self?.loadOffloadedHTMLArtifactIfNeeded(hid)
            }
        }
        guard let path = art.attachmentPath else { return }
        if previewAttachmentID == art.id && (previewAttachmentData != nil || isLoadingPreview) {
            return
        }
        previewAttachmentData = nil
        previewAttachmentID = art.id
        isLoadingPreview = true
        Task { [weak self] in
            guard let self else { return }
            let data = await self.fetchAttachmentData(path: path)
            if self.previewAttachmentID == art.id {
                self.previewAttachmentData = data
                self.isLoadingPreview = false
            }
        }
    }

    func downloadArtifact(_ art: WorkspaceArtifact) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = art.filename
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard response == .OK, let destURL = panel.url, let self else { return }
            Task { @MainActor in
                do {
                    if let inline = await self.resolveInlineContentAsync(for: art) {
                        let payloadText = (art.kind == .markdownDoc)
                            ? ArtifactExtractor.wrapHTML(for: art, rawText: inline)
                            : inline
                        let data = Data(payloadText.utf8)
                        try data.write(to: destURL, options: .atomic)
                        self.showBanner("저장 완료: \(destURL.lastPathComponent)")
                    } else if let path = art.attachmentPath {
                        let data: Data?
                        if self.previewAttachmentID == art.id, let cached = self.previewAttachmentData {
                            data = cached
                        } else {
                            data = await self.fetchAttachmentData(path: path)
                        }
                        if let data {
                            try data.write(to: destURL, options: .atomic)
                            self.showBanner("다운로드 완료: \(destURL.lastPathComponent)")
                        } else {
                            self.errorMessage = "파일 데이터를 불러오지 못했습니다."
                        }
                    }
                } catch {
                    self.errorMessage = "저장 실패: \(error.localizedDescription)"
                }
            }
        }
    }

    func openArtifactInBrowser(_ art: WorkspaceArtifact) {
        guard art.inlineContent != nil else {
            if let path = art.attachmentPath, let url = attachmentFullURL(path) {
                NSWorkspace.shared.open(url)
            }
            return
        }
        Task { @MainActor in
            guard let inline = await self.resolveInlineContentAsync(for: art) else { return }
            let html = ArtifactExtractor.wrapHTML(for: art, rawText: inline)
            let safeName = art.filename.replacingOccurrences(of: "/", with: "_")
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ai-office-\(safeName).html")
            do {
                try html.write(to: tmp, atomically: true, encoding: .utf8)
                NSWorkspace.shared.open(tmp)
            } catch {
                self.errorMessage = "브라우저 열기 실패: \(error.localizedDescription)"
            }
        }
    }

    func copyArtifactContent(_ art: WorkspaceArtifact) {
        guard art.inlineContent != nil else { return }
        Task { @MainActor in
            guard let inline = await self.resolveInlineContentAsync(for: art) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(inline, forType: .string)
            self.showBanner("내용을 클립보드에 복사했습니다.")
        }
    }

    func downloadAllArtifactsAsZip() {
        let list = artifacts
        guard !list.isEmpty else { return }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AI비서실-결과물-\(df.string(from: Date())).zip"
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard response == .OK, let destURL = panel.url, let self else { return }
            Task { @MainActor in
                let tmpDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ai-office-zip-\(UUID().uuidString)")
                do {
                    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                    var usedNames = Set<String>()
                    for art in list {
                        var fname = art.filename.replacingOccurrences(of: "/", with: "_")
                        if usedNames.contains(fname) {
                            fname = "\(usedNames.count + 1)-\(fname)"
                        }
                        usedNames.insert(fname)
                        let fileURL = tmpDir.appendingPathComponent(fname)
                        if let inline = await self.resolveInlineContentAsync(for: art) {
                            let content = (art.kind == .markdownDoc)
                                ? ArtifactExtractor.wrapHTML(for: art, rawText: inline)
                                : inline
                            try Data(content.utf8).write(to: fileURL, options: .atomic)
                        } else if let path = art.attachmentPath, let data = await self.fetchAttachmentData(path: path) {
                            try data.write(to: fileURL, options: .atomic)
                        }
                    }
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                    proc.currentDirectoryURL = tmpDir
                    proc.arguments = ["-rq", destURL.path, "."]
                    try proc.run()
                    proc.waitUntilExit()
                    try? FileManager.default.removeItem(at: tmpDir)
                    if proc.terminationStatus == 0 {
                        self.showBanner("ZIP 압축 저장 완료: \(destURL.lastPathComponent)")
                    } else {
                        self.errorMessage = "ZIP 생성 실패 (코드 \(proc.terminationStatus))"
                    }
                } catch {
                    try? FileManager.default.removeItem(at: tmpDir)
                    self.errorMessage = "ZIP 저장 실패: \(error.localizedDescription)"
                }
            }
        }
    }

    func inspectZipListing(_ data: Data) -> String {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ai-office-inspect-\(UUID().uuidString).zip")
        do {
            try data.write(to: tmp, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            proc.arguments = ["-l", tmp.path]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            try proc.run()
            proc.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return "ZIP 목록을 읽을 수 없습니다."
        }
    }
}
