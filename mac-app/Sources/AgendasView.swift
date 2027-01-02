import Foundation
import SwiftUI

// MARK: - Agendas Popover

struct AgendasPopoverView: View {
    @EnvironmentObject var store: OfficeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("안건 목록")
                .font(.headline)

            if store.agendas.isEmpty {
                Text("등록된 안건이 없습니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.agendas) { ag in
                            HStack(spacing: 8) {
                                Button {
                                    Task { await store.cycleAgendaStatus(ag) }
                                } label: {
                                    Text(statusLabel(ag.status))
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(statusColor(ag.status).opacity(0.15), in: Capsule())
                                        .foregroundStyle(statusColor(ag.status))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    store.selectedAgendaID = (store.selectedAgendaID == ag.id) ? nil : ag.id
                                } label: {
                                    Text(ag.title)
                                        .font(.callout)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .foregroundStyle(store.selectedAgendaID == ag.id ? Color.accentColor : .primary)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    Task { await store.deleteAgenda(ag) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            Divider()

            HStack(spacing: 6) {
                TextField("새 안건 제목…", text: $store.newAgendaTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await store.addAgenda() } }
                Button("추가") { Task { await store.addAgenda() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.newAgendaTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func statusLabel(_ raw: String) -> String {
        switch raw {
        case "active": return "진행"
        case "done": return "완료"
        default: return "대기"
        }
    }

    private func statusColor(_ raw: String) -> Color {
        switch raw {
        case "active": return .blue
        case "done": return .green
        default: return .secondary
        }
    }
}
