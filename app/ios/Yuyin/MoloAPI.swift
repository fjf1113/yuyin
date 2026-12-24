import Foundation
import SwiftUI

// MARK: - Molo Phase 1C 数据模型

struct MoloQuotaSide: Codable {
    let logical_used: Int?
    let physical_attempted: Int?
}

struct MoloQuotas: Codable {
    let codex: MoloQuotaSide?
    let gemini: MoloQuotaSide?
}

struct MoloReviewListItem: Codable, Identifiable {
    let date: String
    let work_status: String?
    let evening_status: String?
    let has_gemini: Bool?
    let synced_todos: Int?
    let candidate_todos: Int?
    let pending_inbox: Int?
    var id: String { date }
}

struct MoloReviewsListResp: Codable {
    let ok: Bool?
    let reviews: [MoloReviewListItem]?
    let pending_inbox_total: Int?
    let quotas: MoloQuotas?
}

struct MoloCoachItem: Codable, Identifiable {
    let scene: String?
    let quote: String?
    let needs: String?
    let better_phrasing: String?
    var id: String { (scene ?? "") + (quote ?? "") + (better_phrasing ?? "") }
}

struct MoloPrimaryStageData: Codable {
    let headline: String?
    let life_headline: String?
    let highlights: [String]?
    let tech_and_project: [String]?
    let communication_and_org: [String]?
    let work_supplement: [String]?
    let relationship_coach: [MoloCoachItem]?
    let social_playbook: [String]?
    let growth_insights: [String]?
    let _model: String?
    let _failover_from: String?
}

struct MoloPhrasingItem: Codable, Identifiable {
    let original: String?
    let suggested: String?
    let why: String?
    var id: String { (original ?? "") + (suggested ?? "") }
}

struct MoloSecondOpinion: Codable {
    let status: String?
    let note: String?
    let blind_spots: [String]?
    let better_phrasings: [MoloPhrasingItem]?
    let long_term_takeaway: String?
    let _model: String?
}

struct MoloStageRun: Codable {
    let status: String?
    let tail_confidence: String?
    let primary: MoloPrimaryStageData?
    let second_opinion: MoloSecondOpinion?
}

struct MoloTodoItem: Codable, Identifiable {
    let todo_id: String
    let date: String?
    let category: String?
    let title: String
    let due_date: String?
    let due_time: String?
    let status: String
    let version: Int
    let source_quote: String?
    let conflict_reason: String?
    var id: String { todo_id }
}

struct MoloContextMark: Codable, Identifiable, Equatable {
    let mark_id: String
    let date: String
    let start_ms: Int
    let end_ms: Int?
    let tag: String
    let location: String?
    let title: String
    let note: String
    let exclude_from_review: Int?
    let source: String?
    var id: String { mark_id }
    var isExcluded: Bool { (exclude_from_review ?? 0) != 0 }
}

struct MoloSpeakerPersona: Codable, Identifiable, Equatable {
    let speaker_id: String
    let display_name: String
    let relation: String
    let persona_note: String?
    let voice_enrolled: Bool?
    let voice_samples: Int?
    let voice_seconds: Double?
    var id: String { speaker_id }

    enum CodingKeys: String, CodingKey {
        case speaker_id, display_name, relation, persona_note, voice_enrolled, voice_samples, voice_seconds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speaker_id = try c.decode(String.self, forKey: .speaker_id)
        display_name = try c.decode(String.self, forKey: .display_name)
        relation = (try? c.decode(String.self, forKey: .relation)) ?? "other"
        persona_note = try? c.decodeIfPresent(String.self, forKey: .persona_note)
        if let b = try? c.decodeIfPresent(Bool.self, forKey: .voice_enrolled) {
            voice_enrolled = b
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .voice_enrolled) {
            voice_enrolled = (i != 0)
        } else {
            voice_enrolled = nil
        }
        voice_samples = try? c.decodeIfPresent(Int.self, forKey: .voice_samples)
        voice_seconds = try? c.decodeIfPresent(Double.self, forKey: .voice_seconds)
    }
}

struct MoloReviewDetailResp: Codable {
    let ok: Bool?
    let date: String
    let stages: [String: MoloStageRun]?
    let todos: [MoloTodoItem]?
    let context_marks: [MoloContextMark]?
    let speaker_personas: [MoloSpeakerPersona]?
}

struct MoloPlaybookCard: Codable, Identifiable {
    let card_id: String
    let display_category: String
    let date: String
    let topic: String?
    let title: String
    let insight: String
    let actionable_rule: String?
    let source_quote: String?
    let status: String
    let version: Int
    var id: String { card_id }
}

struct MoloPlaybookBuckets: Codable {
    let work: [MoloPlaybookCard]?
    let social: [MoloPlaybookCard]?
    let relationship: [MoloPlaybookCard]?
    let relationship_inbox: [MoloPlaybookCard]?
}

struct MoloPlaybooksResp: Codable {
    let ok: Bool?
    let playbooks: MoloPlaybookBuckets?
}

struct MoloJobItem: Codable, Identifiable {
    let job_id: String
    let kind: String?
    let label: String
    let status: String
    let started_ms: Int?
    let finished_ms: Int?
    let error: String?
    var id: String { job_id }
}

struct MoloJobsResp: Codable {
    let ok: Bool?
    let jobs: [MoloJobItem]?
}

struct MoloMarksResp: Codable {
    let ok: Bool?
    let marks: [MoloContextMark]?
}

struct MoloSpeakersResp: Codable {
    let ok: Bool?
    let personas: [MoloSpeakerPersona]?
}

struct MoloPeriodicSummary: Codable {
    let headline: String?
    let work_summary: [String]?
    let life_and_social: [String]?
    let recurring_patterns: [String]?
    let growth_wins: [String]?
    let next_period_focus: [String]?
}

struct MoloPeriodicItem: Codable, Identifiable {
    let period_key: String
    let period_type: String
    let start_date: String
    let end_date: String
    let status: String?
    let provider: String?
    let model: String?
    let summary: MoloPeriodicSummary?
    var id: String { period_key }
}

struct MoloPeriodicResp: Codable {
    let ok: Bool?
    let periodic: [MoloPeriodicItem]?
}

struct MoloServerStatusResp: Codable {
    let ok: Bool?
    let pending_chunks: Int?
    let pending_ms: Int?
    let processing_chunks: Int?
    let buffered_chunks: Int?
    let failed_chunks: Int?
    let sentences: Int?
}

struct MoloSimpleResp: Codable {
    let ok: Bool?
    let message: String?
    let error: String?
    let already_running: Bool?
    let seconds: Double?
}

// MARK: - 场景标签与人物关系常量

enum MoloMeta {
    static let markTags: [(String, String, String)] = [
        ("meeting", "开会 / 评审", "person.3.fill"),
        ("one_on_one", "1对1 汇报/沟通", "person.2.fill"),
        ("social", "关键社交 / 饭局", "sparkles"),
        ("relationship", "亲密关系 / 深聊", "heart.fill"),
        ("entertainment", "娱乐 / 刷视频（过滤）", "play.tv.fill"),
        ("idea", "灵感 / 个人备忘", "lightbulb.fill"),
        ("travel", "出差 / 休假 / 加班", "airplane"),
        ("custom", "自定义标记", "bookmark.fill"),
    ]

    static func tagLabel(_ key: String) -> String {
        markTags.first { $0.0 == key }?.1 ?? key
    }

    static func tagIcon(_ key: String) -> String {
        markTags.first { $0.0 == key }?.2 ?? "bookmark.fill"
    }

    static let presetLocations: [String] = ["办公室", "会议室", "实验楼", "家里", "餐厅", "外出"]

    static let speakerRelations: [(String, String)] = [
        ("partner", "亲密伴侣"),
        ("direct_boss", "直系领导"),
        ("exec_boss", "公司高层"),
        ("colleague", "同事"),
        ("client", "客户 / 供应商"),
        ("friend", "朋友"),
        ("family", "家人"),
        ("other", "其他"),
    ]

    static func relationLabel(_ key: String) -> String {
        if key == "self" { return "本人" }
        return speakerRelations.first { $0.0 == key }?.1 ?? key
    }

    static func dateKey(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    static func date(from dateStr: String) -> Date {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: dateStr) ?? Date()
    }

    static func combineDate(_ dateStr: String, time: Date) -> Int {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let base = f.date(from: dateStr) ?? Date()
        let cal = Calendar.current
        let dComp = cal.dateComponents([.year, .month, .day], from: base)
        let tComp = cal.dateComponents([.hour, .minute], from: time)
        var out = DateComponents()
        out.year = dComp.year; out.month = dComp.month; out.day = dComp.day
        out.hour = tComp.hour; out.minute = tComp.minute; out.second = 0
        let dt = cal.date(from: out) ?? time
        return Int(dt.timeIntervalSince1970 * 1000)
    }
}

// MARK: - MoloAPI 客户端（支持 200 & 202 响应 + 本地缓存）

enum MoloAPI {
    private static func cacheKey(_ path: String) -> String {
        "molo_" + path.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "?", with: "_").replacingOccurrences(of: "=", with: "_")
    }

    static func cached<T: Decodable>(_ path: String, as: T.Type) -> T? {
        Cache.load(cacheKey(path), as: T.self)?.0
    }

    static func get<T: Decodable>(_ path: String, as: T.Type, timeout: TimeInterval = 15) async throws -> T {
        await Server.ready()
        var r = try Server.request(path)
        r.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let msg = o?["error"] as? String ?? "服务返回错误（\(code)）"
            throw Server.Failure(errorDescription: msg)
        }
        Cache.save(cacheKey(path), data)
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func post<T: Decodable>(_ path: String, json: [String: Any], as: T.Type, timeout: TimeInterval = 40) async throws -> T {
        await Server.ready()
        var r = try Server.request(path)
        r.httpMethod = "POST"
        r.timeoutInterval = timeout
        r.httpBody = try JSONSerialization.data(withJSONObject: json)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let msg = o?["error"] as? String ?? "请求失败（\(code)）"
            throw Server.Failure(errorDescription: msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - 离线优先场景标记队列（白天公司随时标，回家自动同步给 M1）

struct MoloMarkUpsertResp: Decodable {
    let ok: Bool?
    let mark: MoloContextMark?
}

struct PendingContextMark: Codable, Identifiable, Equatable {
    let local_id: String
    let date: String
    let start_ms: Int
    let end_ms: Int?
    let tag: String
    let location: String
    let title: String
    let note: String
    let exclude_from_review: Bool
    let rev: Int
    let not_before_ms: Int
    var id: String { local_id }

    init(
        local_id: String,
        date: String,
        start_ms: Int,
        end_ms: Int?,
        tag: String,
        location: String,
        title: String,
        note: String,
        exclude_from_review: Bool,
        rev: Int = 1,
        not_before_ms: Int = 0
    ) {
        self.local_id = local_id
        self.date = date
        self.start_ms = start_ms
        self.end_ms = end_ms
        self.tag = tag
        self.location = location
        self.title = title
        self.note = note
        self.exclude_from_review = exclude_from_review
        self.rev = rev
        self.not_before_ms = not_before_ms
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        local_id = try c.decode(String.self, forKey: .local_id)
        date = try c.decode(String.self, forKey: .date)
        start_ms = try c.decode(Int.self, forKey: .start_ms)
        end_ms = try c.decodeIfPresent(Int.self, forKey: .end_ms)
        tag = try c.decode(String.self, forKey: .tag)
        location = try c.decodeIfPresent(String.self, forKey: .location) ?? ""
        title = try c.decode(String.self, forKey: .title)
        note = try c.decode(String.self, forKey: .note)
        exclude_from_review = try c.decode(Bool.self, forKey: .exclude_from_review)
        rev = try c.decodeIfPresent(Int.self, forKey: .rev) ?? 1
        not_before_ms = try c.decodeIfPresent(Int.self, forKey: .not_before_ms) ?? 0
    }

    func toDisplayMark(source: String = "ios_pending") -> MoloContextMark {
        MoloContextMark(
            mark_id: local_id,
            date: date,
            start_ms: start_ms,
            end_ms: end_ms,
            tag: tag,
            location: location.isEmpty ? nil : location,
            title: title,
            note: note,
            exclude_from_review: exclude_from_review ? 1 : 0,
            source: source
        )
    }
}

@MainActor
final class MoloMarkQueue: ObservableObject {
    static let shared = MoloMarkQueue()
    @Published private(set) var pending: [PendingContextMark] = []
    @Published private(set) var pendingDeletes: Set<String> = []
    @Published private(set) var flushing = false
    /// 每次有上行/删除远端确认成功后自增，驱动今日/设备/总结视图刷新
    @Published private(set) var syncNonce: Int = 0

    private let storeKey = "molo_pending_context_marks_v1"
    private let deleteStoreKey = "molo_pending_mark_deletes_v1"

    /// 刚同步成功的短暂内存镜像（12 秒自动过期），防止 flush 清除 pending 后、页面下次 GET 返回前的短暂闪烁，也不遮蔽网页端后续删除
    private var recentlySynced: [String: (mark: MoloContextMark, atMs: Int)] = [:]
    private var inFlightId: String? = nil
    private var flushTask: Task<Void, Never>? = nil
    private var wakeupTask: Task<Void, Never>? = nil
    private var needsAnotherPass = false
    private var revCounter: [String: Int] = [:]

    private init() {
        if let d = UserDefaults.standard.data(forKey: storeKey),
           let arr = try? JSONDecoder().decode([PendingContextMark].self, from: d) {
            pending = arr
            for item in arr { revCounter[item.local_id] = max(revCounter[item.local_id] ?? 0, item.rev) }
        }
        if let d = UserDefaults.standard.data(forKey: deleteStoreKey),
           let arr = try? JSONDecoder().decode([String].self, from: d) {
            pendingDeletes = Set(arr)
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(d, forKey: storeKey)
        }
        if let d = try? JSONEncoder().encode(Array(pendingDeletes)) {
            UserDefaults.standard.set(d, forKey: deleteStoreKey)
        }
    }

    private func nextRev(for id: String) -> Int {
        let existing = pending.first(where: { $0.local_id == id })?.rev ?? 0
        let v = max(revCounter[id] ?? 0, existing) + 1
        revCounter[id] = v
        return v
    }

    private func locationPersisted(_ expected: String, resp: MoloMarkUpsertResp) -> Bool {
        let want = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !want.isEmpty else { return resp.ok ?? true }
        let got = (resp.mark?.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (resp.ok ?? true) && got == want
    }

    func marks(for dateStr: String) -> [MoloContextMark] {
        pending.filter { $0.date == dateStr && !pendingDeletes.contains($0.local_id) }.map { $0.toDisplayMark() }
    }

    /// 合并 M1 远端标记、刚同步镜像与手机本地队列：严格按 dateStr 过滤，待删项立即隐藏，本地编辑优先
    func merged(server: [MoloContextMark], for dateStr: String) -> [MoloContextMark] {
        var byId: [String: MoloContextMark] = [:]
        for m in server where m.date == dateStr && !pendingDeletes.contains(m.mark_id) {
            byId[m.mark_id] = m
        }
        let cutoff = nowMs() - 12_000
        for entry in recentlySynced.values where entry.atMs >= cutoff && entry.mark.date == dateStr && !pendingDeletes.contains(entry.mark.mark_id) {
            if byId[entry.mark.mark_id] == nil { byId[entry.mark.mark_id] = entry.mark }
        }
        for m in marks(for: dateStr) {
            byId[m.mark_id] = m
        }
        return byId.values.sorted {
            if $0.start_ms != $1.start_ms { return $0.start_ms < $1.start_ms }
            return $0.mark_id < $1.mark_id
        }
    }

    /// 极简无感一键打点：0ms 落盘本地，逐条保护 5 秒撤销窗口（严格长于 4.5s 撤销提示）后再静默上行
    @discardableResult
    func quickPinNow() -> PendingContextMark {
        let now = Date()
        let tMs = Int(now.timeIntervalSince1970 * 1000)
        let stableId = "mk-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let item = PendingContextMark(
            local_id: stableId,
            date: MoloMeta.dateKey(now),
            start_ms: tMs,
            end_ms: nil,
            tag: "custom",
            location: "",
            title: "",
            note: "",
            exclude_from_review: false,
            rev: nextRev(for: stableId),
            not_before_ms: tMs + 5_000
        )
        pendingDeletes.remove(stableId)
        recentlySynced.removeValue(forKey: stableId)
        pending.append(item)
        save()
        scheduleWakeupIfNeeded()
        return item
    }

    /// 统一撤销/删除入口：持久化待删墓碑，无论本地待同步、在途上传还是已同步远端（含离线删除）均最终一致
    @discardableResult
    func deleteMark(id: String) async -> Bool {
        let localItem = pending.first(where: { $0.local_id == id })
        let notYetSent = (localItem != nil) && (inFlightId != id) && (recentlySynced[id] == nil) && ((localItem?.not_before_ms ?? 0) > nowMs())
        pending.removeAll { $0.local_id == id }
        recentlySynced.removeValue(forKey: id)
        if notYetSent {
            // 仍在保护窗口内且从未发往 M1：直接纯本地撤销即可
            pendingDeletes.remove(id)
            save()
            return true
        }
        // 持久化待删墓碑：立即从 UI 消失；若当前离线，回家恢复连网时 flush 自动补删远端
        pendingDeletes.insert(id)
        save()
        await flushAndWait()
        return !pendingDeletes.contains(id)
    }

    @discardableResult
    func deleteMark(_ mark: MoloContextMark) async -> Bool {
        await deleteMark(id: mark.mark_id)
    }

    /// 新建或按 markId 原地编辑：先原子更新本地持久化队列并绑定递增 rev，再经由单写串行队列提交 M1
    @discardableResult
    func submit(
        markId: String? = nil,
        date: String,
        startMs: Int,
        endMs: Int?,
        tag: String,
        location: String = "",
        title: String,
        note: String,
        exclude: Bool
    ) async -> Bool {
        let stableId = markId ?? ("mk-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased())
        let rev = nextRev(for: stableId)
        let item = PendingContextMark(
            local_id: stableId,
            date: date,
            start_ms: startMs,
            end_ms: endMs,
            tag: tag,
            location: location,
            title: title,
            note: note,
            exclude_from_review: exclude,
            rev: rev,
            not_before_ms: 0
        )
        pendingDeletes.remove(stableId)
        recentlySynced.removeValue(forKey: stableId)
        if let idx = pending.firstIndex(where: { $0.local_id == stableId }) {
            pending[idx] = item
        } else {
            pending.append(item)
        }
        save()
        await flushAndWait()
        return !pending.contains(where: { $0.local_id == stableId })
    }

    func flush() {
        needsAnotherPass = true
        if flushTask != nil { return }
        startFlushLoop()
    }

    private func flushAndWait() async {
        needsAnotherPass = true
        if flushTask == nil { startFlushLoop() }
        await flushTask?.value
    }

    private func startFlushLoop() {
        flushing = true
        flushTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.flushing = false
                self.flushTask = nil
                self.scheduleWakeupIfNeeded()
            }
            while self.needsAnotherPass {
                self.needsAnotherPass = false
                await self.runOnePass()
            }
        }
    }

    private func runOnePass() async {
        // 1. 先串行清空持久化待删墓碑（远端确认 2xx 才清除，离线自动保留待下次重试）
        let delIds = Array(pendingDeletes)
        for id in delIds {
            guard pendingDeletes.contains(id) else { continue }
            inFlightId = id
            let resp = try? await MoloAPI.post("/v1/molo/marks/delete", json: ["mark_id": id], as: MoloSimpleResp.self, timeout: 10)
            inFlightId = nil
            if resp != nil {
                pendingDeletes.remove(id)
                recentlySynced.removeValue(forKey: id)
                save()
                syncNonce += 1
            }
        }

        // 2. 再串行上行已到期的待同步标记（每次发送前读取最新快照与 rev，确保单 mark_id 严格有序且新编辑不被旧快照覆盖）
        let candidateIds = pending.map(\.local_id)
        for id in candidateIds {
            guard !pendingDeletes.contains(id),
                  let item = pending.first(where: { $0.local_id == id }) else {
                continue
            }
            if item.not_before_ms > nowMs() { continue }
            let sentRev = item.rev
            var payload: [String: Any] = [
                "mark_id": item.local_id,
                "date": item.date,
                "start_ms": item.start_ms,
                "tag": item.tag,
                "location": item.location,
                "title": item.title,
                "note": item.note,
                "exclude_from_review": item.exclude_from_review,
                "source": "ios",
            ]
            if let e = item.end_ms { payload["end_ms"] = e }

            inFlightId = id
            let resp = try? await MoloAPI.post("/v1/molo/marks", json: payload, as: MoloMarkUpsertResp.self, timeout: 10)
            inFlightId = nil

            if pendingDeletes.contains(id) {
                // 在途期间被用户删除：立刻再来一轮走阶段 1 删远端
                needsAnotherPass = true
                continue
            }
            guard let resp, locationPersisted(item.location, resp: resp) else { continue }

            if let cur = pending.first(where: { $0.local_id == id }), cur.rev == sentRev {
                let syncedMark = resp.mark ?? item.toDisplayMark(source: "ios")
                recentlySynced[id] = (syncedMark, nowMs())
                let pruneCutoff = nowMs() - 15_000
                recentlySynced = recentlySynced.filter { $0.value.atMs >= pruneCutoff }
                pending.removeAll { $0.local_id == id }
                save()
                syncNonce += 1
            } else if pending.contains(where: { $0.local_id == id }) {
                // 在途期间用户又编辑了更高版本：继续发最新 rev
                needsAnotherPass = true
            }
        }
    }

    private func scheduleWakeupIfNeeded() {
        wakeupTask?.cancel()
        wakeupTask = nil
        let now = nowMs()
        let futureTimes = pending.filter { !pendingDeletes.contains($0.local_id) && $0.not_before_ms > now }.map(\.not_before_ms)
        guard let earliest = futureTimes.min() else { return }
        let waitMs = max(100, earliest - now + 80)
        wakeupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }
}

// MARK: - 全局人物画像缓存（供对话流 WhoTag 实时显示人名 + 认领声纹）

@MainActor
final class MoloPersonaStore: ObservableObject {
    static let shared = MoloPersonaStore()
    @Published var personas: [MoloSpeakerPersona] = MoloAPI.cached("/v1/molo/speakers", as: MoloSpeakersResp.self)?.personas ?? []

    func refresh() async {
        if let r = try? await MoloAPI.get("/v1/molo/speakers", as: MoloSpeakersResp.self, timeout: 10),
           let list = r.personas {
            personas = list
        }
    }

    func displayName(for speakerId: String?) -> String? {
        guard let sid = speakerId, !sid.isEmpty else { return nil }
        if sid == "me" { return "我" }
        if let found = personas.first(where: { $0.speaker_id == sid }) {
            return found.display_name
        }
        return sid == "other" ? "别人" : sid
    }

    var otherPersonas: [MoloSpeakerPersona] {
        personas.filter { $0.speaker_id != "me" }
    }
}
