import Foundation

/// 중계 서버용 API 키가 다른 서버로 나가지 않게 막는다.
/// 앱의 모든 HTTP 요청은 `authorize`로 키를 붙이고 `session`으로 보낸다.
final class RelayAuth: NSObject, URLSessionTaskDelegate {
    static let headerField = "X-API-Key"

    private let relayURL: URL?

    init(relayURL: String) {
        self.relayURL = URL(string: relayURL)
    }

    /// 리다이렉트도 검사하는 세션. URLSession은 delegate를 강하게 참조하므로 앱에서 하나만 만든다.
    func makeSession() -> URLSession {
        URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    /// 주소가 중계 서버와 같은 출처(scheme, host, port)일 때만 키를 붙인다.
    func authorize(_ request: inout URLRequest, apiKey: String) {
        guard isRelay(request.url) else { return }
        request.setValue(apiKey, forHTTPHeaderField: Self.headerField)
    }

    /// 문자열 앞부분이 아니라 해석된 주소로 비교한다.
    /// 예: "https://relay.example@evil.example/"의 실제 host는 evil.example이다.
    func isRelay(_ url: URL?) -> Bool {
        guard let relay = Self.origin(of: relayURL), let target = Self.origin(of: url) else { return false }
        return relay == target
    }

    private static func origin(of url: URL?) -> String? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        return "\(scheme)://\(host):\(url.port ?? defaultPort)"
    }

    /// URLSession은 리다이렉트할 때 X-API-Key 같은 사용자 헤더를 새 주소에도 그대로 보낸다.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var next = request
        if !isRelay(next.url) {
            next.setValue(nil, forHTTPHeaderField: Self.headerField)
        }
        completionHandler(next)
    }
}
