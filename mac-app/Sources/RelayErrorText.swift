import Foundation

/// 통신 오류를 화면에 보일 문구로 바꾼다.
/// 공용 Wi-Fi가 연결을 가로채면 macOS는 "TLS 오류"라고만 알려 주어 무엇을 해야 할지 알기 어렵다.
enum RelayErrorText {
    static let blockedNetwork =
        "이 Wi-Fi가 비서실 연결을 막고 있는 것 같습니다. Wi-Fi 로그인 화면이 있는지 확인하거나 휴대폰 핫스팟으로 바꿔 보세요."

    /// 보안 연결이나 서버 인증서 확인에 실패한 경우
    private static let tlsCodes: Set<URLError.Code> = [
        .secureConnectionFailed,
        .serverCertificateHasBadDate,
        .serverCertificateUntrusted,
        .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
    ]

    static func message(for error: Error) -> String {
        if let urlError = error as? URLError, tlsCodes.contains(urlError.code) {
            return blockedNetwork
        }
        return error.localizedDescription
    }
}
