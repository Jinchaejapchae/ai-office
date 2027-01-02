import AppKit
import Foundation
import UniformTypeIdentifiers

// 첨부 올리기와 받기.
extension OfficeStore {
    func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "첨부"
        if panel.runModal() == .OK {
            let urls = panel.urls
            Task {
                for url in urls {
                    await uploadFile(url: url)
                }
            }
        }
    }

    func uploadFile(url: URL) async {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        do {
            let fileData = try Data(contentsOf: url)
            let filename = url.lastPathComponent
            let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let boundary = "Boundary-\(UUID().uuidString)"

            guard let endpoint = URL(string: relayURL + "/api/chat/upload") else { return }
            var req = URLRequest(url: endpoint, timeoutInterval: 60)
            req.httpMethod = "POST"
            relayAuth.authorize(&req, apiKey: apiKey)
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

            var body = Data()
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
            body.append(fileData)
            body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
            req.httpBody = body

            let respData = try await performData(req)
            let uploaded = try JSONDecoder().decode(UploadResponse.self, from: respData)
            pendingAttachments.append(PendingAttachment(id: uploaded.id, filename: uploaded.filename ?? filename))
            showBanner("첨부 완료: \(uploaded.filename ?? filename)")
        } catch {
            errorMessage = "첨부 실패: \(RelayErrorText.message(for: error))"
        }
    }

    func attachmentFullURL(_ relativeOrFull: String) -> URL? {
        if relativeOrFull.hasPrefix("http://") || relativeOrFull.hasPrefix("https://") {
            return URL(string: relativeOrFull)
        }
        return URL(string: relayURL + relativeOrFull)
    }

    func fetchAttachmentData(path: String) async -> Data? {
        let key = path as NSString
        if let cached = attachmentCache.object(forKey: key) {
            return cached as Data
        }
        guard let url = attachmentFullURL(path) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        relayAuth.authorize(&req, apiKey: apiKey)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        attachmentCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }
}
