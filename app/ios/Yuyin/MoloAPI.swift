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
        exclude_from_review: Bool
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
    }

    func toDisplayMark() -> MoloContextMark {
        MoloContextMark(
            mark_id: local_id,
            date: date,
            start_ms: start_ms,
            end_ms: end_ms,
            tag: tag,
            location: location.isEmpty ? nil : location,
            title: title.isEmpty ? "（待同步）" : title,
            note: note,
            exclude_from_review: exclude_from_review ? 1 : 0,
            source: "ios_pending"
        )
    }
}

@MainActor
final class MoloMarkQueue: ObservableObject {
    static let shared = MoloMarkQueue()
    @Published private(set) var pending: [PendingContextMark] = []
    @Published private(set) var flushing = false

    private let storeKey = "molo_pending_context_marks_v1"
    private var cancelledIds = Set<String>()

    private init() {
        if let d = UserDefaults.standard.data(forKey: storeKey),
           let arr = try? JSONDecoder().decode([PendingContextMark].self, from: d) {
            pending = arr
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(d, forKey: storeKey)
        }
    }

    private func locationPersisted(_ expected: String, resp: MoloMarkUpsertResp) -> Bool {
        let want = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !want.isEmpty else { return resp.ok ?? true }
        let got = (resp.mark?.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (resp.ok ?? true) && got == want
    }

    func marks(for dateStr: String) -> [MoloContextMark] {
        pending.filter { $0.date == dateStr }.map { $0.toDisplayMark() }
    }

    func removeLocal(_ localId: String) {
        cancelledIds.insert(localId)
        pending.removeAll { $0.local_id == localId }
        save()
    }

    /// 优先直连 M1 提交（携带稳定 mark_id 幂等防重）；若当前在公司/断网或旧服务端未回显地点，原子写入本地队列，回家自动补发
    @discardableResult
    func submit(
        date: String,
        startMs: Int,
        endMs: Int?,
        tag: String,
        location: String = "",
        title: String,
        note: String,
        exclude: Bool
    ) async -> Bool {
        let stableId = "mk-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        var payload: [String: Any] = [
            "mark_id": stableId,
            "date": date,
            "start_ms": startMs,
            "tag": tag,
            "location": location,
            "title": title,
            "note": note,
            "exclude_from_review": exclude,
            "source": "ios",
        ]
        if let e = endMs { payload["end_ms"] = e }
        do {
            let resp = try await MoloAPI.post("/v1/molo/marks", json: payload, as: MoloMarkUpsertResp.self, timeout: 10)
            if locationPersisted(location, resp: resp) {
                return true
            }
            throw URLError(.cannotParseResponse)
        } catch {
            let item = PendingContextMark(
                local_id: stableId,
                date: date,
                start_ms: startMs,
                end_ms: endMs,
                tag: tag,
                location: location,
                title: title,
                note: note,
                exclude_from_review: exclude
            )
            pending.append(item)
            save()
            return false
        }
    }

    func flush() {
        guard !flushing, !pending.isEmpty else { return }
        flushing = true
        let snapshot = pending
        Task {
            defer { flushing = false }
            var succeededIds = Set<String>()
            for item in snapshot {
                guard pending.contains(where: { $0.local_id == item.local_id }),
                      !cancelledIds.contains(item.local_id) else {
                    continue
                }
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
                if let resp = try? await MoloAPI.post("/v1/molo/marks", json: payload, as: MoloMarkUpsertResp.self, timeout: 10) {
                    if cancelledIds.contains(item.local_id) {
                        // 在途期间被用户删除：补发一次远端删除，防止幽灵数据残留
                        _ = try? await MoloAPI.post("/v1/molo/marks/delete", json: ["mark_id": item.local_id], as: MoloSimpleResp.self, timeout: 10)
                        cancelledIds.remove(item.local_id)
                    } else if locationPersisted(item.location, resp: resp) {
                        succeededIds.insert(item.local_id)
                    }
                }
            }
            if !succeededIds.isEmpty {
                pending.removeAll { succeededIds.contains($0.local_id) }
                save()
            }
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
