import AppKit
import Foundation

// 중계 서버 키와 요청.
extension OfficeStore {
    private static var keyFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ai-office/api_key")
    }

    /// 이 맥의 도움 스크립트 위치. 폴러는 이 저장소(worker/), 개인용 일일 저장은 claude-config에 있다.
    /// 어디에도 없으면 첫 후보를 돌려줘 안내 문구에 쓴다.
    static func toolPath(_ name: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var dirs = [home.appendingPathComponent("ai-office/worker"), home.appendingPathComponent("claude-config/tools/ai-office")]
        if let envDir = ProcessInfo.processInfo.environment["AI_OFFICE_TOOLS_DIR"], !envDir.isEmpty {
            dirs = [URL(fileURLWithPath: envDir)]
        }
        let paths = dirs.map { $0.appendingPathComponent(name).path }
        return paths.first { FileManager.default.fileExists(atPath: $0) } ?? paths[0]
    }

    func loadSavedAPIKey() {
        if let envKey = ProcessInfo.processInfo.environment["AI_OFFICE_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            self.apiKey = envKey
            self.needsAPIKey = false
            return
        }
        if let content = try? String(contentsOf: Self.keyFileURL, encoding: .utf8) {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                self.apiKey = trimmed
                self.needsAPIKey = false
                return
            }
        }
        self.needsAPIKey = true
    }

    func saveAPIKey(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let dir = Self.keyFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try (trimmed + "\n").write(to: Self.keyFileURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.keyFileURL.path)
            if self.apiKey != trimmed {
                self.apiKey = trimmed
                codingReady = false
                codingSync.reset()
                pruneFeedSnapshots()
                loadedHTMLArtifacts = [:]
                ackSentIDs = []
                currentSessionID = ""  // 방이 바뀌었으니 아래에서 기본 회의실부터 새로 받는다
                sessions = []
                selectSession("default")
                if pollTask != nil { startPolling() }  // 실시간 연결도 새 키로 다시 맺는다
            }
            self.apiKeyInput = ""
            self.needsAPIKey = false
            self.errorMessage = nil
            Task { await refreshFeed() }
        } catch {
            self.errorMessage = "API 키 저장 실패: \(error.localizedDescription)"
        }
    }

    var hasEmptyAPIKey: Bool { apiKey.isEmpty }

    func relayGET(path: String, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        let base = relayURL.hasSuffix("/") ? String(relayURL.dropLast()) : relayURL
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(base)\(cleanPath)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        relayAuth.authorize(&req, apiKey: apiKey)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func relayPOSTJSON<T: Encodable>(path: String, body: T, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        let base = relayURL.hasSuffix("/") ? String(relayURL.dropLast()) : relayURL
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(base)\(cleanPath)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        relayAuth.authorize(&req, apiKey: apiKey)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func relayDELETE(path: String, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        let base = relayURL.hasSuffix("/") ? String(relayURL.dropLast()) : relayURL
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(base)\(cleanPath)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "DELETE"
        relayAuth.authorize(&req, apiKey: apiKey)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func makeRequest(path: String, method: String = "GET", jsonBody: [String: Any]? = nil) throws -> URLRequest {
        guard let url = URL(string: relayURL + path) else {
            throw NSError(domain: "AIOffice", code: 1, userInfo: [NSLocalizedDescriptionKey: "잘못된 릴레이 주소"])
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        relayAuth.authorize(&req, apiKey: apiKey)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let jsonBody {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        }
        return req
    }

    func performData(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if http.statusCode == 401 {
                throw NSError(
                    domain: "AIOffice",
                    code: 401,
                    userInfo: [NSLocalizedDescriptionKey: "인증 오류(401): Render 서버 최신 배포 또는 API 키를 확인해 주세요."]
                )
            }
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
            throw NSError(
                domain: "AIOffice",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: detail ?? "서버 오류 (HTTP \(http.statusCode))"]
            )
        }
        return data
    }
}
