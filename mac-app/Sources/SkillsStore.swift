import AppKit
import Foundation
import SwiftUI

struct RoomSkillItem: Codable, Identifiable, Equatable {
    let id: String
    let kind: String?
    let category: String?
    let name: String
    let description: String?
    let source_url: String?
    let mcp_command: String?
    let instructions: String?
    let enabled: Bool?

    var isMCP: Bool { (kind ?? "skill") == "mcp" }
    var isEnabled: Bool { enabled ?? true }
}

private struct RoomSkillsResponse: Codable {
    let ok: Bool?
    let room: String?
    let catalog: [RoomSkillItem]?
    let installed: [RoomSkillItem]?
}

private struct RoomSkillMutationResponse: Codable {
    let ok: Bool?
    let installed: [RoomSkillItem]?
    let detail: String?
}

extension OfficeStore {
    var enabledSkillsCount: Int {
        installedSkills.filter { $0.isEnabled }.count
    }

    func loadRoomSkills() async {
        guard !hasEmptyAPIKey else { return }
        do {
            let (data, resp) = try await relayGET(path: "/api/chat/skills", timeout: 12)
            guard resp.statusCode == 200 else { return }
            let decoded = try JSONDecoder().decode(RoomSkillsResponse.self, from: data)
            skillCatalog = decoded.catalog ?? []
            installedSkills = decoded.installed ?? []
        } catch {
            // 일시 오류 시 기존 목록 유지
        }
    }

    func installCatalogSkill(_ item: RoomSkillItem) async {
        if isMutatingSkill { return }
        isMutatingSkill = true
        skillStatusHint = "'\(item.name)' 설치 중..."
        defer { isMutatingSkill = false }
        do {
            let (data, resp) = try await relayPOSTJSON(
                path: "/api/chat/skills/install",
                body: ["catalog_id": item.id],
                timeout: 15
            )
            let decoded = try? JSONDecoder().decode(RoomSkillMutationResponse.self, from: data)
            guard resp.statusCode == 200 else {
                skillStatusHint = "설치 실패: \(decoded?.detail ?? "HTTP \(resp.statusCode)")"
                return
            }
            if let list = decoded?.installed { installedSkills = list }
            skillStatusHint = "✓ '\(item.name)' 설치 완료! 이제 비서들이 바로 활용합니다."
        } catch {
            skillStatusHint = "설치 실패: \(error.localizedDescription)"
        }
    }

    func installGitHubSkillFromInput() async {
        let raw = skillGitHubDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            skillStatusHint = "GitHub 주소(owner/repo 또는 SKILL.md 링크)를 입력해 주세요."
            return
        }
        if isMutatingSkill { return }
        isMutatingSkill = true
        skillStatusHint = "GitHub에서 스킬을 가져오는 중..."
        defer { isMutatingSkill = false }
        do {
            let (data, resp) = try await relayPOSTJSON(
                path: "/api/chat/skills/install",
                body: ["github_url": raw],
                timeout: 20
            )
            let decoded = try? JSONDecoder().decode(RoomSkillMutationResponse.self, from: data)
            guard resp.statusCode == 200 else {
                skillStatusHint = "설치 실패: \(decoded?.detail ?? "HTTP \(resp.statusCode)")"
                return
            }
            skillGitHubDraft = ""
            if let list = decoded?.installed { installedSkills = list }
            skillStatusHint = "✓ GitHub 스킬 설치 완료! 이제 방의 모든 비서가 사용합니다."
        } catch {
            skillStatusHint = "설치 실패: \(error.localizedDescription)"
        }
    }

    func toggleInstalledSkill(_ item: RoomSkillItem) async {
        let next = !item.isEnabled
        do {
            struct ToggleBody: Encodable {
                let id: String
                let enabled: Bool
            }
            let (data, resp) = try await relayPOSTJSON(
                path: "/api/chat/skills/toggle",
                body: ToggleBody(id: item.id, enabled: next),
                timeout: 12
            )
            if resp.statusCode == 200,
               let decoded = try? JSONDecoder().decode(RoomSkillMutationResponse.self, from: data),
               let list = decoded.installed {
                installedSkills = list
            }
        } catch {
            skillStatusHint = "상태 변경 실패: \(error.localizedDescription)"
        }
    }

    func deleteInstalledSkill(_ item: RoomSkillItem) async {
        do {
            let safeID = item.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.id
            let (data, resp) = try await relayDELETE(path: "/api/chat/skills/\(safeID)", timeout: 12)
            if resp.statusCode == 200,
               let decoded = try? JSONDecoder().decode(RoomSkillMutationResponse.self, from: data),
               let list = decoded.installed {
                installedSkills = list
                skillStatusHint = "'\(item.name)'을(를) 제거했습니다."
            }
        } catch {
            skillStatusHint = "삭제 실패: \(error.localizedDescription)"
        }
    }
}

struct SkillsStorePaneView: View {
    @EnvironmentObject var store: OfficeStore
    @State private var filterKind: String = "all"

    private var installedIDs: Set<String> {
        Set(store.installedSkills.map { $0.id })
    }

    private var filteredCatalog: [RoomSkillItem] {
        store.skillCatalog.filter { item in
            if filterKind == "skill" { return !item.isMCP }
            if filterKind == "mcp" { return item.isMCP }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 1. GitHub URL 직접 설치
            VStack(alignment: .leading, spacing: 6) {
                Text("GitHub 스킬 직접 설치")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("owner/repo 또는 GitHub SKILL.md 주소", text: $store.skillGitHubDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit {
                            Task { await store.installGitHubSkillFromInput() }
                        }
                    Button(store.isMutatingSkill ? "설치 중" : "설치") {
                        Task { await store.installGitHubSkillFromInput() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(store.isMutatingSkill || store.skillGitHubDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Text(store.skillStatusHint.isEmpty
                     ? "설치한 스킬은 이 방의 뮤즈 · Claude · Gemini · Antigravity가 대화에서 바로 가져다 씁니다."
                     : store.skillStatusHint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // 2. 설치된 스킬 (ON/OFF · 삭제)
            if !store.installedSkills.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("설치된 스킬 · MCP (\(store.enabledSkillsCount)/\(store.installedSkills.count) 활성)")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    ForEach(store.installedSkills) { item in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { item.isEnabled },
                                set: { _ in Task { await store.toggleInstalledSkill(item) } }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .controlSize(.mini)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(item.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    Text(item.isMCP ? "MCP" : "스킬")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            (item.isMCP ? Color.purple : Color.accentColor).opacity(0.14),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(item.isMCP ? Color.purple : Color.accentColor)
                                }
                                if let desc = item.description, !desc.isEmpty {
                                    Text(desc)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)

                            if let mcpCmd = item.mcp_command, !mcpCmd.isEmpty {
                                Button {
                                    if TerminalLauncher.confirmAndRun(mcpCmd, title: "이 MCP 설치 명령을 실행할까요?") == true {
                                        store.showBanner("터미널에서 MCP 서버 설치를 시작했습니다.")
                                    }
                                } label: {
                                    Image(systemName: "terminal")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .help("터미널에서 CLI MCP 서버 설치 실행")
                            }

                            Button(role: .destructive) {
                                Task { await store.deleteInstalledSkill(item) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("스킬 제거")
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Divider()

            // 3. 추천 GitHub 스킬 · MCP 카탈로그
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("추천 GitHub 스킬 · MCP")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $filterKind.animation(OfficeMotion.snappy)) {
                        Text("전체").tag("all")
                        Text("스킬").tag("skill")
                        Text("MCP").tag("mcp")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                    .controlSize(.mini)
                }

                ForEach(filteredCatalog) { item in
                    let isInstalled = installedIDs.contains(item.id)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(item.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Text(item.isMCP ? "MCP" : (item.category ?? "스킬"))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                            if let desc = item.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 6)
                        if isInstalled {
                            Text("설치됨")
                                .font(.caption2.bold())
                                .foregroundStyle(.green)
                                .transition(.scale(scale: 0.7).combined(with: .opacity))
                        } else {
                            Button("설치") {
                                Task { await store.installCatalogSkill(item) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isMutatingSkill)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
                    .animation(OfficeMotion.snappy, value: isInstalled)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
            }
        }
        .animation(OfficeMotion.snappy, value: store.installedSkills)
        .animation(OfficeMotion.snappy, value: filterKind)
    }
}
