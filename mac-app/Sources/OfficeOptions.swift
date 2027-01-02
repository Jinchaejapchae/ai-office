import Foundation
import SwiftUI

// MARK: - 고를 수 있는 설정과 입력 중인 내용

struct ReplyDraft: Equatable {
    let id: String
    let senderName: String
    let preview: String
}

struct PendingAttachment: Identifiable, Equatable {
    let id: String
    let filename: String
}

enum ChatMode: String {
    case meeting = "meeting"
    case oneOnOne = "one-on-one"
}

enum DiscussionMode: String {
    case free = "free"
    case round = "round"
}

enum NotifyMode: String, CaseIterable, Identifiable {
    case all = "all"
    case museOnly = "muse"
    case off = "off"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "개별 알림"
        case .museOnly: return "뮤즈만"
        case .off: return "끄기"
        }
    }
}

enum LocalExecMode: String, CaseIterable, Identifiable {
    case off = "off"
    case approve = "approve"
    case allow = "allow"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "대화 전용"
        case .approve: return "승인 후 실행"
        case .allow: return "바로 허용"
        }
    }

    var caption: String {
        switch self {
        case .off: return "파일 다운로드·편집 등 로컬 실행을 끕니다."
        case .approve: return "영상·파일 편집 요청 시 승인 버튼을 눌러 바로 실행합니다."
        case .allow: return "격리 폴더 내 영상·파일 편집/생성을 확인 없이 바로 실행합니다 (결제·메일·키 차단)."
        }
    }
}

enum OfficeThemePreset: String, CaseIterable, Identifiable {
    case apple = "apple"
    case warm = "warm"
    case linear = "linear"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .apple: return "Apple 기본"
        case .warm: return "Claude 웜"
        case .linear: return "Linear 정밀"
        }
    }

    func canvasBackground(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color(nsColor: .textBackgroundColor)
        case .warm:
            return scheme == .dark
                ? Color(red: 0.094, green: 0.090, blue: 0.082)
                : Color(red: 0.980, green: 0.976, blue: 0.961)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.043, green: 0.047, blue: 0.055)
                : Color(red: 1.0, green: 1.0, blue: 1.0)
        }
    }

    func sidebarBackground(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color(nsColor: .controlBackgroundColor)
        case .warm:
            return scheme == .dark
                ? Color(red: 0.122, green: 0.118, blue: 0.106)
                : Color(red: 0.961, green: 0.941, blue: 0.910)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.059, green: 0.063, blue: 0.067)
                : Color(red: 0.961, green: 0.965, blue: 0.965)
        }
    }

    func chromeBackground(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color(nsColor: .windowBackgroundColor)
        case .warm:
            return scheme == .dark
                ? Color(red: 0.114, green: 0.110, blue: 0.098)
                : Color(red: 0.953, green: 0.929, blue: 0.890)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.059, green: 0.063, blue: 0.067)
                : Color(red: 0.961, green: 0.965, blue: 0.965)
        }
    }

    func accentColor(_ scheme: ColorScheme) -> Color {
        switch self {
        case .apple:
            return Color.accentColor
        case .warm:
            return scheme == .dark
                ? Color(red: 0.851, green: 0.537, blue: 0.424)
                : Color(red: 0.800, green: 0.471, blue: 0.361)
        case .linear:
            return scheme == .dark
                ? Color(red: 0.510, green: 0.561, blue: 1.0)
                : Color(red: 0.369, green: 0.416, blue: 0.824)
        }
    }
}
