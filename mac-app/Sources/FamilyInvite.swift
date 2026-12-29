import AppKit
import Foundation
import SwiftUI

struct AdminRoomItem: Codable, Identifiable, Equatable {
    let room: String
    let kind: String?
    let owner_email: String?
    let agent_sources: [String]?

    var id: String { room }

    var isMuseConnected: Bool {
        (agent_sources ?? []).contains("muse")
    }
}

private struct AdminRoomsResponse: Codable {
    let rooms: [AdminRoomItem]
}

private struct AdminCreateRoomResponse: Codable {
    let ok: Bool?
    let room: String?
    let owner_email: String?
}

private struct AdminErrorDetail: Codable {
    let detail: String?
}

extension OfficeStore {
    static let familyInviteWebURL = "http://localhost:8080/"

    func loadAdminInvitedRooms() async {
        guard !hasEmptyAPIKey else {
            isAdminAccount = false
            invitedRooms = []
            return
        }
        do {
            let (data, resp) = try await relayGET(path: "/api/admin/rooms", timeout: 10)
            guard resp.statusCode == 200 else {
                isAdminAccount = false
                invitedRooms = []
                return
            }
            let decoded = try JSONDecoder().decode(AdminRoomsResponse.self, from: data)
            isAdminAccount = true
            invitedRooms = decoded.rooms.filter { $0.kind == "dynamic" }
        } catch {
            // 네트워크 일시 오류 시 기존 관리자 표시 상태를 덮어쓰지 않음
        }
    }

    func createFamilyInvite() async {
        let email = inviteEmailDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard email.contains("@"),
              let domain = email.split(separator: "@", maxSplits: 1).last,
              domain.contains(".") else {
            inviteHint = "올바른 Gmail 주소를 입력해 주세요 (예: user@gmail.com)."
            return
        }
        if isCreatingInvite { return }
        isCreatingInvite = true
        inviteHint = "전용 방을 만드는 중..."
        defer { isCreatingInvite = false }

        do {
            let payload: [String: String] = ["owner_email": email]
            let (data, resp) = try await relayPOSTJSON(path: "/api/admin/rooms", body: payload, timeout: 15)
            guard resp.statusCode == 200 else {
                let err = (try? JSONDecoder().decode(AdminErrorDetail.self, from: data))?.detail
                inviteHint = "초대 실패: \(err ?? "HTTP \(resp.statusCode)")"
                return
            }
            let created = try JSONDecoder().decode(AdminCreateRoomResponse.self, from: data)
            let roomName = created.room ?? email
            inviteEmailDraft = ""
            lastInviteGuideText = Self.buildInviteGuideText(email: email)
            inviteHint = "✓ '\(roomName)' 전용 방 생성 완료! 1분 안에 Oracle이 뮤즈·비서를 자동 연결합니다."
            await loadAdminInvitedRooms()
        } catch {
            inviteHint = "초대 실패: \(error.localizedDescription)"
        }
    }

    func copyLastInviteGuide() {
        guard !lastInviteGuideText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastInviteGuideText, forType: .string)
        showBanner("초대 안내와 링크를 복사했습니다! 카톡/문자로 바로 보내세요.")
    }

    func copyInviteGuideForRoom(_ item: AdminRoomItem) {
        let email = item.owner_email ?? item.room
        let text = Self.buildInviteGuideText(email: email)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showBanner("\(email) 초대 안내와 링크를 복사했습니다.")
    }

    private static func buildInviteGuideText(email: String) -> String {
        [
            "[AI 비서실 초대] \(email) 전용 방이 준비됐어요!",
            "1. 아래 링크를 Safari/Chrome에서 열기: \(familyInviteWebURL)",
            "2. '\(email)' 구글 계정으로 로그인 1번만 누르면 끝! (앱 설치·비밀번호 입력 없음)",
            "3. 아이폰은 공유 → '홈 화면에 추가', 맥 Safari는 파일 → 'Dock에 추가'하면 앱처럼 바로 열립니다.",
            "4. 맥 네이티브 앱을 원하면 웹 설정(⚙️)에서 '맥 앱 최신판 받기'로 바로 받을 수 있어요.",
        ].joined(separator: "\n")
    }
}

struct FamilyInviteSectionView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        if store.isAdminAccount {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("가족 · 지인 원클릭 초대 (관리자)")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("자동 연결")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }

                HStack(spacing: 6) {
                    TextField("초대할 Gmail (예: user@gmail.com)", text: $store.inviteEmailDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit {
                            Task { await store.createFamilyInvite() }
                        }
                    Button(store.isCreatingInvite ? "생성 중" : "초대") {
                        Task { await store.createFamilyInvite() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(store.isCreatingInvite || store.inviteEmailDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Text(store.inviteHint.isEmpty
                     ? "이메일만 넣으면 전용 방이 생기고, 1분 안에 Oracle이 뮤즈·비서를 자동 연결합니다."
                     : store.inviteHint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if !store.lastInviteGuideText.isEmpty {
                    Button {
                        store.copyLastInviteGuide()
                    } label: {
                        Label("초대 안내 · 링크 복사", systemImage: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }

                if !store.invitedRooms.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(store.invitedRooms) { item in
                            HStack(spacing: 6) {
                                Text(item.owner_email.map { "\($0) (\(item.room))" } ?? item.room)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(item.isMuseConnected ? "뮤즈 연결됨" : "1분 내 연결")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(item.isMuseConnected ? Color.green : Color.secondary)
                                Button {
                                    store.copyInviteGuideForRoom(item)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(SnappyPressButtonStyle(scale: 0.92, elevated: false))
                                .help("이 방의 초대 안내·링크 복사")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(OfficeMotion.snappy, value: store.invitedRooms)
            .animation(OfficeMotion.snappy, value: store.lastInviteGuideText)
        }
    }
}
