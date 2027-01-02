import CryptoKit
import Foundation

// 마지막으로 본 대화를 디스크에 두었다가 바로 보여 주기.
extension OfficeStore {
    private struct FeedDiskSnapshot: Codable {
        let sessionID: String
        let savedAt: Double
        let items: [ChatItem]
        let sessions: [ChatSession]?
        let oldestSeq: Int?
        let newestSeq: Int?
        let hasMore: Bool
    }

    private static var feedSnapshotDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ai-office-feed-cache", isDirectory: true)
    }

    /// 키를 바꾸면 방도 바뀐다. 다른 방의 저장된 대화가 보이지 않게 키별로 파일을 나눈다(키 자체는 이름에 남지 않는다).
    private var feedSnapshotScope: String {
        SHA256.hash(data: Data("\(relayURL)|\(apiKey)".utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private func feedSnapshotURL(for sid: String) -> URL {
        let dir = Self.feedSnapshotDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let safe = sid.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return dir.appendingPathComponent("feed-\(feedSnapshotScope)-\(String(safe)).json")
    }

    func dropFeedSnapshot(for sid: String) {
        lastSnapshot = nil
        let url = feedSnapshotURL(for: sid)
        Self.snapshotQueue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// 다른 키로 저장했거나 7일이 지난 대화 사본을 지운다.
    func pruneFeedSnapshots() {
        let dir = Self.feedSnapshotDir
        let keep = "feed-\(feedSnapshotScope)-"
        Self.snapshotQueue.async {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []
            for file in files where file.lastPathComponent.hasPrefix("feed-") {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let isOld = modified.map { Date().timeIntervalSince($0) > 7 * 86400 } ?? true
                if isOld || !file.lastPathComponent.hasPrefix(keep) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    /// 저장과 삭제가 뒤바뀌지 않게 한 줄로 처리한다.
    private static let snapshotQueue = DispatchQueue(label: "ai-office.feed-snapshot", qos: .utility)

    func saveFeedSnapshot(for sid: String) {
        let tail = Array(items.suffix(Self.feedPageSize))
        if let last = lastSnapshot, last.sessionID == sid, last.items == tail { return }
        lastSnapshot = (sid, tail)
        let snap = FeedDiskSnapshot(
            sessionID: sid,
            savedAt: Date().timeIntervalSince1970,
            items: tail,
            sessions: sessions,
            oldestSeq: tail.first?.seq ?? feedOldestSeq,
            newestSeq: feedNewestSeq ?? tail.last?.seq,
            hasMore: feedHasMoreOnServer || items.count > tail.count
        )
        let url = feedSnapshotURL(for: sid)
        Self.snapshotQueue.async {
            guard let encoded = try? JSONEncoder().encode(snap) else { return }
            try? encoded.write(to: url, options: .atomic)
        }
    }

    @discardableResult
    func hydrateFeedFromSnapshot(for sid: String) -> Bool {
        let url = feedSnapshotURL(for: sid)
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(FeedDiskSnapshot.self, from: data),
              snap.sessionID == sid,
              Date().timeIntervalSince1970 - snap.savedAt < 7 * 86400,
              !snap.items.isEmpty else {
            return false
        }
        if let cachedSessions = snap.sessions, !cachedSessions.isEmpty, self.sessions.count <= 1 {
            self.sessions = cachedSessions
        }
        self.feedOldestSeq = snap.oldestSeq ?? snap.items.first?.seq
        self.feedNewestSeq = snap.newestSeq ?? snap.items.last?.seq
        self.feedHasMoreOnServer = snap.hasMore
        self.rebuildArtifactCaches(for: snap.items)
        self.items = snap.items
        return true
    }

    func resetFeedPaginationCursors() {
        resetApprovalState()
        lastFeedETag = nil
        feedOldestSeq = nil
        feedNewestSeq = nil
        feedHasMoreOnServer = false
        feedLastClearedBeforeSeq = 0
    }
}
