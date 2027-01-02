import AppKit
import Foundation
import SwiftUI
import UserNotifications

// MARK: - App Entry Point

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            self.localizeTopMenuBarToKorean()
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func localizeTopMenuBarToKorean() {
        guard let mainMenu = NSApp.mainMenu else { return }
        let topMap: [String: String] = [
            "File": "파일",
            "Edit": "편집",
            "View": "보기",
            "Window": "윈도우",
            "Help": "도움말",
        ]
        let subMap: [String: String] = [
            "About AI 비서실": "AI 비서실에 관하여",
            "Hide AI 비서실": "AI 비서실 가리기",
            "Hide Others": "기타 가리기",
            "Show All": "모두 보기",
            "Quit AI 비서실": "AI 비서실 종료",
            "Services": "서비스",
            "New Window": "새로운 윈도우",
            "Close": "닫기",
            "Close Window": "윈도우 닫기",
            "Undo": "실행 취소",
            "Redo": "실행 복귀",
            "Cut": "오려두기",
            "Copy": "복사하기",
            "Paste": "붙여넣기",
            "Paste and Match Style": "붙여넣고 스타일 일치시키기",
            "Delete": "삭제",
            "Select All": "모두 선택",
            "Show Toolbar": "도구 막대 보기",
            "Hide Toolbar": "도구 막대 가리기",
            "Enter Full Screen": "전체 화면 시작",
            "Exit Full Screen": "전체 화면 종료",
            "Minimize": "최소화",
            "Zoom": "확대/축소",
            "Bring All to Front": "모두 앞으로 가져오기",
        ]
        for item in mainMenu.items {
            if let ko = topMap[item.title] {
                item.title = ko
            }
            if let sub = item.submenu {
                if let ko = topMap[sub.title] {
                    sub.title = ko
                }
                for child in sub.items {
                    if let ko = subMap[child.title] {
                        child.title = ko
                    }
                }
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct AIOfficeNativeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = OfficeStore()

    var body: some Scene {
        WindowGroup("AI 비서실") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 520, minHeight: 540)
        }
        .defaultSize(width: 1180, height: 780)
    }
}
