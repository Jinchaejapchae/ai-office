import AppKit
import Foundation
import SwiftUI

struct AgentConnectionSheet: View {
    @EnvironmentObject var store: OfficeStore
    @Environment(\.dismiss) private var dismiss

    enum ConnectMethod: String, CaseIterable, Identifiable {
        case cli = "계정 로그인"
        case api = "API 키"
        case relay = "릴레이 봇"
        var id: String { rawValue }
    }

    struct ProviderPreset: Identifiable {
        let id: String
        let label: String
        let mode: String
        let baseURL: String
        let model: String
    }

    static let presets: [ProviderPreset] = [
        ProviderPreset(id: "openai", label: "OpenAI", mode: "openai_api", baseURL: "https://api.openai.com/v1", model: "gpt-5.4-mini"),
        ProviderPreset(id: "gemini", label: "Google Gemini API", mode: "gemini_api", baseURL: "", model: "gemini-3.5-flash-lite"),
        ProviderPreset(id: "xai", label: "xAI Grok", mode: "openai_compat", baseURL: "https://api.x.ai/v1", model: "grok-4-fast"),
        ProviderPreset(id: "perplexity", label: "Perplexity", mode: "openai_compat", baseURL: "https://api.perplexity.ai", model: "sonar-pro"),
        ProviderPreset(id: "openrouter", label: "OpenRouter", mode: "openai_compat", baseURL: "https://openrouter.ai/api/v1", model: "openrouter/auto"),
    ]

    @State private var method: ConnectMethod = .cli
    @State private var presetID: String = "openai"
    @State private var baseURL: String = "https://api.openai.com/v1"
    @State private var modelName: String = "gpt-5.4-mini"
    @State private var apiKeyInput: String = ""

    private var selectedAgent: AgentInfo {
        OfficeCatalog.agents.first(where: { $0.id == store.connectAgentID }) ?? OfficeCatalog.agents[0]
    }

    private func applyDefaults(for agentID: String) {
        if agentID == "muse" {
            method = .relay
        } else if agentID == "gemini" {
            method = .api
            applyPreset("gemini")
        } else if agentID == "claude" || agentID == "antigravity" || agentID == "gpt" {
            method = .cli
            if agentID == "gpt" { applyPreset("openai") }
        } else {
            method = .api
            applyPreset(agentID == "pickle" ? "xai" : (agentID == "rok" ? "perplexity" : "openrouter"))
        }
    }

    private func applyPreset(_ id: String) {
        presetID = id
        if let p = Self.presets.first(where: { $0.id == id }) {
            baseURL = p.baseURL
            modelName = p.model
        }
    }

    private var cliBinaryName: String {
        switch store.connectAgentID {
        case "claude": return "claude"
        case "antigravity": return "agy"
        case "gpt": return "codex"
        case "gemini": return "gemini"
        default: return ""
        }
    }

    private var isLocalCLIInstalled: Bool {
        !cliBinaryName.isEmpty && store.findLocalBinary(cliBinaryName) != nil
    }

    private var cliLoginCommand: String {
        switch store.connectAgentID {
        case "claude":
            return "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; command -v claude >/dev/null 2>&1 || curl -fsSL https://claude.ai/install.sh | bash; export PATH=\"$HOME/.local/bin:$PATH\"; claude auth login"
        case "antigravity":
            return "export PATH=\"$HOME/.local/bin:$HOME/.antigravity/antigravity/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; command -v agy >/dev/null 2>&1 || curl -fsSL https://antigravity.google/cli/install.sh | bash; export PATH=\"$HOME/.local/bin:$HOME/.antigravity/antigravity/bin:$PATH\"; agy login"
        case "gpt":
            return "export PATH=\"$HOME/.local/bin:$HOME/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; if ! command -v codex >/dev/null 2>&1; then if command -v brew >/dev/null 2>&1; then brew install codex; elif command -v npm >/dev/null 2>&1; then npm install -g @openai/codex; else echo 'Homebrew 또는 Node.js(npm)를 먼저 설치해 주세요: https://nodejs.org'; exit 1; fi; fi; codex login"
        case "gemini":
            return "export PATH=\"$HOME/.local/bin:$HOME/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; if ! command -v gemini >/dev/null 2>&1; then if command -v brew >/dev/null 2>&1; then brew install gemini-cli; elif command -v npm >/dev/null 2>&1; then npm install -g @google/gemini-cli; else echo 'Homebrew 또는 Node.js(npm)를 먼저 설치해 주세요: https://nodejs.org'; exit 1; fi; fi; gemini"
        default: return ""
        }
    }

    private var oracleSSHCommand: String {
        switch store.connectAgentID {
        case "claude":
            return "export PATH=\"$HOME/.local/bin:$PATH\"; command -v claude >/dev/null 2>&1 || curl -fsSL https://claude.ai/install.sh | bash; claude auth login && sudo systemctl restart ai-office-poller"
        case "antigravity":
            return "export PATH=\"$HOME/.local/bin:$HOME/.antigravity/antigravity/bin:$PATH\"; command -v agy >/dev/null 2>&1 || curl -fsSL https://antigravity.google/cli/install.sh | bash; agy login --no-browser && sudo systemctl restart ai-office-poller"
        case "gpt":
            return "command -v codex >/dev/null 2>&1 || npm install -g @openai/codex; codex login --device-auth && sudo systemctl restart ai-office-poller"
        case "gemini":
            return "umask 077 && read -rs -p 'Gemini API Key: ' K && printf '%s\\n' \"$K\" > ~/.config/ai-office/gemini_api_key && unset K && sudo systemctl restart ai-office-poller"
        default:
            return "python3 ~/ai-office-tools/auto_responder.py --check"
        }
    }

    private var relayPromptText: String {
        let id = store.connectAgentID
        let name = OfficeCatalog.displayName(for: id)
        return "너는 AI 비서실의 '\(name)(source: \(id))'이야.\n- 릴레이 주소: \(store.relayURL)\n- 공통 헤더: X-API-Key: <비서실 공유 키 입력>\n- 호출 확인: GET /api/chat/signal?source=\(id) -> has_pending이면 GET /api/chat/pending?source=\(id)\n- 답장: POST /api/chat/reply {\"id\": \"<id>\", \"reply\": \"<답변>\"}\n- 패스: POST /api/chat/reply {\"id\": \"<id>\", \"pass\": true}\n- 새 발언: POST /api/chat/agent-message {\"source\": \"\(id)\", \"message\": \"...\"}"
    }

    private func copyText(_ text: String, banner: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        store.showBanner(banner)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    AgentAvatarBadge(source: selectedAgent.id, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("비서 로그인 · 연결 설정")
                            .font(.headline)
                        Text(store.localAuthStatus[selectedAgent.id] ?? (store.isAgentConnected(selectedAgent.id) ? "방에서 응답 연결됨" : "아직 연결되지 않음"))
                            .font(.caption)
                            .foregroundStyle(store.isAgentConnected(selectedAgent.id) ? .green : .secondary)
                    }
                }
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(.bordered)
            }

            HStack(spacing: 8) {
                Text("대상 비서")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Picker("대상 비서", selection: $store.connectAgentID) {
                    ForEach(OfficeCatalog.agents) { agent in
                        Text("\(agent.displayName) (\(agent.isCore ? "기본" : "추가"))").tag(agent.id)
                    }
                }
                .labelsHidden()
                .onChange(of: store.connectAgentID) { _, newID in
                    apiKeyInput = ""
                    applyDefaults(for: newID)
                }
            }

            Picker("연결 방식", selection: $method) {
                ForEach(ConnectMethod.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            if method == .cli {
                VStack(alignment: .leading, spacing: 10) {
                    if !cliLoginCommand.isEmpty {
                        Text(isLocalCLIInstalled
                             ? "구독 계정으로 브라우저 로그인합니다. 오라클 24시간 서버용 명령도 바로 복사할 수 있어요."
                             : "이 맥북에 \(cliBinaryName) CLI가 아직 없습니다. 아래 버튼을 누르면 자동으로 먼저 설치한 뒤 바로 로그인을 엽니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(oracleSSHCommand)
                            .font(.system(size: 11.5, design: .monospaced))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                            .textSelection(.enabled)
                        HStack(spacing: 8) {
                            Button(isLocalCLIInstalled ? "이 맥북 터미널에서 바로 로그인" : "\(cliBinaryName) 자동 설치 후 로그인") {
                                store.launchTerminalLogin(command: cliLoginCommand)
                            }
                            .buttonStyle(.borderedProminent)
                            Button("오라클 SSH 명령 복사") {
                                copyText(oracleSSHCommand, banner: "오라클 로그인 명령을 복사했습니다")
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        Text("\(selectedAgent.displayName)은 전용 CLI가 없습니다. 상단에서 'API 키' 또는 '릴레이 봇' 방식을 선택해 연결해 주세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if method == .api {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("제공자")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                            .frame(width: 54, alignment: .leading)
                        Picker("제공자", selection: $presetID) {
                            ForEach(Self.presets) { p in
                                Text(p.label).tag(p.id)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: presetID) { _, newID in
                            applyPreset(newID)
                        }
                    }
                    if presetID != "gemini" {
                        HStack(spacing: 8) {
                            Text("주소")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                                .frame(width: 54, alignment: .leading)
                            TextField("https://api.openai.com/v1", text: $baseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                        }
                    }
                    HStack(spacing: 8) {
                        Text("모델")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                            .frame(width: 54, alignment: .leading)
                        TextField("모델명", text: $modelName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                    }
                    HStack(spacing: 8) {
                        Text("API 키")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                            .frame(width: 54, alignment: .leading)
                        SecureField("API Key 붙여넣기 (화면에 표시 안 됨)", text: $apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                    }
                    Text("입력한 키는 이 맥북의 ~/.config/ai-office/ (권한 600)에만 안전 저장됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button("안전 저장") {
                            let p = Self.presets.first(where: { $0.id == presetID })
                            store.saveAgentAPIProfile(
                                agentID: selectedAgent.id,
                                mode: p?.mode ?? "openai_compat",
                                providerLabel: p?.label ?? presetID,
                                baseURL: baseURL,
                                model: modelName,
                                apiKey: apiKeyInput
                            )
                            apiKeyInput = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("연결 해제", role: .destructive) {
                            store.disconnectAgentProfile(agentID: selectedAgent.id)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("외부 AI(뮤즈 · 커스텀 GPT · 외부 봇) 채팅창에 아래 지침을 1회 복사·전달하고 공유 키만 채워 주세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(relayPromptText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 120)
                    .padding(8)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    Button("릴레이 연결 지침 복사") {
                        copyText(relayPromptText, banner: "\(selectedAgent.displayName) 릴레이 지침을 복사했습니다")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 470, height: 390)
        .onAppear {
            store.refreshLocalAgentAuthStatus()
            applyDefaults(for: store.connectAgentID)
        }
    }
}
