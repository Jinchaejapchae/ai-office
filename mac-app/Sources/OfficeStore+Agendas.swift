import Foundation

// 안건.
extension OfficeStore {
    func addAgenda() async {
        let title = newAgendaTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let ordered = OfficeCatalog.agents.map { $0.id }.filter { selectedParticipants.contains($0) }
        do {
            let req = try makeRequest(
                path: "/api/chat/agenda",
                method: "POST",
                jsonBody: ["title": title, "invitees": ordered]
            )
            _ = try await performData(req)
            newAgendaTitle = ""
            await refreshFeed()
        } catch {
            errorMessage = RelayErrorText.message(for: error)
        }
    }

    func cycleAgendaStatus(_ agenda: AgendaItem) async {
        let next: String
        switch agenda.status {
        case "waiting": next = "active"
        case "active": next = "done"
        default: next = "waiting"
        }
        do {
            let req = try makeRequest(
                path: "/api/chat/agenda/status",
                method: "POST",
                jsonBody: ["id": agenda.id, "status": next]
            )
            _ = try await performData(req)
            await refreshFeed()
        } catch {
            errorMessage = RelayErrorText.message(for: error)
        }
    }

    func deleteAgenda(_ agenda: AgendaItem) async {
        do {
            let req = try makeRequest(
                path: "/api/chat/agenda/delete",
                method: "POST",
                jsonBody: ["id": agenda.id]
            )
            _ = try await performData(req)
            if selectedAgendaID == agenda.id { selectedAgendaID = nil }
            await refreshFeed()
        } catch {
            errorMessage = RelayErrorText.message(for: error)
        }
    }
}
