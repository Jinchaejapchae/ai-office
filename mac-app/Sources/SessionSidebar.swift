import Foundation
import SwiftUI

// MARK: - Session Sidebar View

struct SessionSidebarView: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("세션")
                    .font(.system(size: 13, weight: .bold))
                Spacer()
                Button {
                    Task { await store.createSession() }
                } label: {
                    Label("새 세션", systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("새 대화 세션 만들기")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(store.themePreset.chromeBackground(colorScheme))

            Divider()

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(store.sessions) { sess in
                        sessionRow(sess)
                    }
                }
                .padding(8)
            }
        }
        .background(store.themePreset.sidebarBackground(colorScheme))
    }

    private func sessionRow(_ sess: ChatSession) -> some View {
        let isSelected = (sess.id == store.currentSessionID)
        let count = sess.message_count ?? 0
        return HStack(spacing: 6) {
            Button {
                store.openSession(sess.id)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sess.title)
                        .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    Text("메시지 \(count)건")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.97))

            Button {
                store.beginRenameSession(sess)
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.88))
            .help("세션 이름 변경")

            Button {
                store.requestDeleteSession(sess)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(SnappyPressButtonStyle(scale: 0.88))
            .help(store.sessions.count <= 1 ? "세션 비우기 · 초기화" : "세션 삭제")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .animation(OfficeMotion.fast, value: isSelected)
        .contextMenu {
            Button("이름 변경") {
                store.beginRenameSession(sess)
            }
            Button(store.sessions.count <= 1 ? "세션 초기화 (대화 비우기)" : "세션 삭제", role: .destructive) {
                store.requestDeleteSession(sess)
            }
        }
    }
}
