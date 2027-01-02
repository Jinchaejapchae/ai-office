import Foundation

// 같은 방을 쓰는 기기끼리 Coding ON/OFF와 담당·저장소를 맞춘다. 릴레이가 방마다 하나를 기억해 피드의 coding_mode로 내려 준다.
// 웹앱(ai-office-web/app.js)의 pushCoding·syncCodingFromFeed와 같은 규칙이다.

/// 릴레이에 적힌 상태. 켠 적 없는 방이면 on과 rev만 온다.
struct CodingMode: Codable, Equatable {
    var on: Bool
    var target: String? = nil
    var repo: String? = nil
    var new_project: Bool? = nil
    var device_id: String? = nil
    var platform: String? = nil
    var rev: Int? = nil
    // 보낼 때만: 마지막으로 본 rev, 그리고 답을 못 받은 자기 켜기를 되돌리는 끄기인지
    var base_rev: Int? = nil
    var undo: Bool? = nil
}

struct CodingReply: Decodable {
    let ok: Bool
    let coding_mode: CodingMode
}

struct CodingSyncError: LocalizedError {
    let status: Int
    let detail: String
    var errorDescription: String? { detail }
    /// 다시 보내도 같은 답이 올 거절
    var isFinal: Bool { (400..<500).contains(status) && status != 429 }
}

@MainActor
final class CodingSync {
    /// 지금 이 기기의 상태
    var current: () -> CodingMode = { CodingMode(on: false) }
    /// 서버 상태를 이 기기에 적용한다
    var apply: (CodingMode) -> Void = { _ in }
    /// 서버에 적고 결과를 돌려준다. base_rev 뒤로 다른 기기가 바꿨으면 켜기와 되돌리기는 ok가 false다.
    var post: (CodingMode) async throws -> CodingReply = { CodingReply(ok: true, coding_mode: $0) }
    /// 아직 못 전한 끄기가 끄려던 rev를 저장한다. 앱을 다시 켜도 끄기를 지킨다.
    var savedOff: () -> Int? = { nil }
    var saveOff: (Int?) -> Void = { _ in }
    var notify: (String) -> Void = { _ in }
    var remoteChanged: (CodingMode?) -> Void = { _ in }
    var retryNanoseconds: UInt64 = 5_000_000_000

    private(set) var loaded = false   // 첫 피드를 받았는가
    private(set) var synced = false   // 릴레이가 coding_mode를 아는가. 예전 릴레이면 이 기기에만 저장한다
    private(set) var remote: CodingMode? = nil { didSet { remoteChanged(remote) } }
    private var dirty = false         // 여기서 바꾼 것을 아직 서버에 못 적었다
    private var undoingOn = false     // 못 전한 것이 사용자가 누른 끄기가 아니라, 실패한 켜기를 되돌리는 끄기다
    private var pushing = false
    private var skipped: CodingMode? = nil  // 보내는 동안 피드로 온 상태. 다 보낸 뒤 더 새것이면 따른다
    private var retry: Task<Void, Never>? = nil
    private var epoch = 0             // 키를 바꾸면 올린다. 앞 방에 보낸 요청의 답이 늦게 와도 무시한다

    /// 사용자가 이 기기에서 바꿨다. 상태를 바꾼 뒤에 부른다.
    func changed() {
        guard synced else { return }
        dirty = true
        undoingOn = false
        saveOff(current().on ? nil : remote?.rev)
        Task { await push() }
    }

    /// 피드를 받았다. 예전 릴레이면 mode가 nil이고, 그때는 이 기기에 저장해 둔 값(saved)을 쓴다.
    func receive(_ mode: CodingMode?, saved: () -> CodingMode) {
        let firstFeed = !loaded
        loaded = true
        synced = mode != nil
        guard let mode else {
            remote = nil
            if firstFeed { apply(saved()) }
            return
        }
        if pushing { skipped = mode; return }
        let first = remote == nil  // 켜 둔 채로 릴레이가 새로 배포된 때도 처음이다
        // 이미 아는 것보다 오래된 답이면 지금 화면을 그대로 둔다
        if let remote, (mode.rev ?? 0) <= (remote.rev ?? 0) { return }
        let wasOn = current().on
        remote = mode
        if dirty {
            if !undoingOn || mode.device_id == current().device_id { return }  // 여기서 끈 것을 먼저 전한다
            // 다른 기기가 새로 정했다. 되돌리기로 덮지 않고 따른다 (늦게 온 내 켜기는 서버가 거절한다)
            retry?.cancel()
            retry = nil
            dirty = false
        }
        apply(mode)
        if !first {
            if wasOn, !mode.on { notify("\(Self.deviceName(mode.platform))에서 Coding을 껐습니다") }
            return
        }
        // 지난번에 못 전한 끄기. 그 뒤로 다른 기기가 바꾸지 않았을 때만 지킨다
        let pendingOff = savedOff()
        saveOff(nil)
        if let pendingOff, pendingOff == mode.rev || mode.device_id == current().device_id {
            var off = current()
            off.on = false
            apply(off)
            changed()
        }
    }

    func push() async {
        guard !pushing, dirty else { return }
        retry?.cancel()
        pushing = true
        let started = epoch
        do {
            while dirty {  // 보내는 사이 또 바꿨으면 마지막 상태를 다시 보낸다
                dirty = false
                var body = current()
                body.base_rev = remote?.rev ?? 0
                body.undo = !body.on && undoingOn
                let reply = try await post(body)
                guard started == epoch else { return }
                remote = reply.coding_mode
                retry = nil
                if !dirty { saveOff(nil) }
                // 거절됐으면 그사이 또 누른 켜기도 보내지 않는다. 그사이 누른 끄기는 보낸다
                if !reply.ok, !dirty || current().on {
                    dirty = false
                    apply(reply.coding_mode)
                    notify("다른 기기에서 먼저 바꿔서 그 상태로 맞췄습니다. 바꾸려면 다시 눌러 주세요")
                }
            }
        } catch {
            guard started == epoch else { return }
            failed(error)
        }
        pushing = false
        if let next = skipped {
            skipped = nil
            receive(next, saved: current)
        }
    }

    private func failed(_ error: Error) {
        dirty = false
        let refusal = (error as? CodingSyncError).flatMap { $0.isFinal ? $0 : nil }
        if current().on {
            if let remote { apply(remote) }
            notify("서버에 전하지 못해 Coding 설정을 되돌렸습니다")
            // 답만 못 받았고 서버에는 켜졌을 수 있다. 되돌린 결과가 꺼짐이면 서버에도 확실히 끈다
            undoingOn = true
            if refusal == nil, !current().on { retryOff() }
        } else if let refusal {
            retry = nil
            saveOff(nil)
            notify("Coding 설정을 다른 기기에 전하지 못했습니다 (\(refusal.detail))")
        } else {
            if retry == nil { notify("이 맥의 Coding은 꺼 두었습니다. 다른 기기에는 연결되면 전합니다") }
            retryOff()
        }
    }

    private func retryOff() {
        dirty = true
        saveOff(remote?.rev)
        let wait = retryNanoseconds
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait)
            guard !Task.isCancelled else { return }
            // push가 retry를 취소하므로 따로 돌린다. 같은 Task면 보내는 요청까지 취소된다.
            Task { await self?.push() }
        }
    }

    /// 다른 방의 키로 바꿨다. 앞 방의 켜짐이 번지지 않게 끈 상태로 시작한다.
    func reset() {
        retry?.cancel()
        retry = nil
        remote = nil
        skipped = nil
        saveOff(nil)
        loaded = false
        synced = false
        dirty = false
        pushing = false
        epoch += 1
        apply(CodingMode(on: false))
    }

    static func deviceName(_ platform: String?) -> String {
        ["mac": "다른 맥", "iphone": "아이폰", "android": "안드로이드", "web": "웹앱"][platform ?? ""] ?? "다른 기기"
    }
}
