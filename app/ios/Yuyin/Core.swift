import Combine
import Foundation
import Security
import SwiftUI
import UIKit
import os

/// 钥匙和几个启动参数。地址表在 ServerLink 里（Net.swift）。
enum Config {
    private static func plist(_ k: String) -> String { (Bundle.main.object(forInfoDictionaryKey: k) as? String) ?? "" }
    /// 0.1 版只有一个地址：升级上来时拿它当地址表的第一项。
    static var legacyURL: String {
        UserDefaults.standard.string(forKey: "serverURL") ?? plist("YuyinURL")
    }
    private static let tokenBox = Atomic<String?>(nil)
    /// 钥匙在钥匙串里。若设备尚未首次解锁导致 Keychain 暂不可读，不缓存空串，待解锁/回前台自动重试读取。
    static var token: String {
        get {
            if let t = tokenBox.value { return t }
            let (kc, status) = Keychain.getWithStatus("token")
            if status == errSecSuccess, let kc, !kc.isEmpty {
                tokenBox.value = kc
                return kc
            }
            if status != errSecItemNotFound && status != errSecSuccess {
                // 暂时不可访问（例如重启未首次解锁），绝不把空串永久缓存
                return ""
            }
            let legacy = UserDefaults.standard.string(forKey: "token") ?? plist("YuyinToken")
            if !legacy.isEmpty {
                if Keychain.set("token", legacy) {
                    UserDefaults.standard.removeObject(forKey: "token")
                    tokenBox.value = legacy
                }
                return legacy
            }
            tokenBox.value = ""
            return ""
        }
        set {
            _ = saveToken(newValue)
        }
    }
    @discardableResult
    static func saveToken(_ newValue: String) -> Bool {
        guard Keychain.set("token", newValue) else { return false }
        UserDefaults.standard.removeObject(forKey: "token")
        tokenBox.value = newValue
        return true
    }
    static func reloadToken() {
        tokenBox.value = nil
        _ = token
    }
    static let deviceID: String = {
        if let s = UserDefaults.standard.string(forKey: "deviceID") { return s }
        let s = "iphone-" + UUID().uuidString.prefix(8).lowercased()
        UserDefaults.standard.set(s, forKey: "deviceID")
        return s
    }()
    static var demo: Bool { ProcessInfo.processInfo.arguments.contains("-demo") }
    /// 启动参数后面跟的数字，比如 -at 858（截图、录屏用）。
    static func arg(_ name: String) -> Double? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return Double(a[i + 1])
    }
    /// 启动参数后面跟的字（-open center 之类，截图用）
    static func argText(_ name: String) -> String? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }
    static var autoplay: Bool { ProcessInfo.processInfo.arguments.contains("-autoplay") }
}

/// 调试日志：Xcode 控制台 / `devicectl --console` 看 print，Console.app 里按子系统（= 包名）过滤看 os 日志。
private let osLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "yuyin", category: "app")
private let logLock = NSLock()
private let logFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()
func log(_ s: String) {
    logLock.lock()
    let ts = logFormatter.string(from: Date())
    logLock.unlock()
    print("[Molo \(ts)] \(s)")
    osLog.notice("\(s, privacy: .public)")
}

func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }

/// 毫秒 → 「6 小时 40 分」「23 分钟」「8 秒」
func dur(_ ms: Int) -> String {
    let s = ms / 1000
    if s < 60 { return String(localized: "\(s) 秒") }
    if s < 3600 { return String(localized: "\(s / 60) 分钟") }
    return String(localized: "\(s / 3600) 小时 \(s % 3600 / 60) 分")
}

/// 字节 → 「812 KB」「12.3 MB」
func size(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
    let mb = Double(bytes) / 1048576
    return mb < 1024 ? String(format: mb < 100 ? "%.1f MB" : "%.0f MB", mb) : String(format: "%.2f GB", mb / 1024)
}

func clock(_ ms: Int) -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
}

extension Color {
    static let tint = Color(red: 0.04, green: 0.44, blue: 0.84)
    static let sub = Color(red: 0.42, green: 0.45, blue: 0.50)
    static let soft = Color(uiColor: .secondarySystemBackground)
    static let line = Color(uiColor: .separator)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let page = Color(uiColor: .systemBackground)
    static let mbBlue = Color(red: 0.08, green: 0.41, blue: 0.85)          // 奔驰 App 那种蓝（续航条、链接）
}

// MARK: 家里的服务

struct DayData: Decodable {
    let date: String
    let segments: [Segment]
    let sentences: Int
    let recorded_ms: Int
    let speech_ms: Int
    let chunks: Int
    let lost_frames: Int
    let last_ms: Int?
    let places: [Place]?
    let hr_avg: Int?
    let hr: [HRPoint]?
    let track: [TrackPoint]?
    var sent: [String: Int]? = nil          // 今天家里收到多少字节：audio 声音、track 轨迹、hr 心率
    var sent_bytes: Int? = nil
    var track_n: Int? = nil                 // 今天的轨迹点数、走了多少公里
    var track_km: Double? = nil
    var hr_n: Int? = nil
    var rev: String? = nil                  // 这一天数据的版本：下次带上它，没变过家里就只回一句「一样」
    var stays: [StayData]? = nil            // 家里从轨迹算出来的停留（120 米内待满 5 分钟）
    var acts: [Act]? = nil                  // 这一天「在干什么」：按声音类型连成的一段一段
    var sound_ms: [String: Int]? = nil      // 每种声音一共多久
    var unclear: Int? = nil                 // 听不清的句子数（已经算在 sentences 里）
    var scenes: [SceneData]? = nil          // 家里 0.11 切好的场景（你标的 / 机器猜的 / 只有对话）
    var day_ai: DayAI? = nil                // 0.13：AI 看这一天（一句话、三件事、身体、明天的建议）
    var base_hr: Int? = nil                 // 平时静坐的心率（过去 14 天第 25 百分位）
    var marks: [Int]? = nil                 // 设备页「标记这一刻」
    var motion: [MotionRun]? = nil          // 0.12：手机自带的移动方式，连成段
    var motion_ms: [String: Int]? = nil
    var sleep: [SleepRun]? = nil            // 0.14：手表记的一觉一觉（和这一天有交叠的，起止不裁）
    var workouts: [WorkRun]? = nil
    var extra: DayExtra? = nil              // 全天的日照、噪音…
    var lanes: Lanes? = nil                 // 0.15：吊坠 / 手表 / 手机什么时候有数据
    var vs_usual: VsUsual? = nil            // 「比平时少睡 40 分钟」：items 为空 = 和平时差不多；nil = 还没攒够天数
    var cards_new: Int? = nil               // 这一天还没处理的卡片
    var gaps: [DayGap]? = nil               // 0.18：醒着时吊坠 15 分钟以上的空窗 + 原因
    /// 听得清的句子数。
    var clear: Int { sentences - (unclear ?? 0) }
}
struct Lanes: Decodable { var pend: [[Int]]; var watch: [[Int]]; var phone: [[Int]]; var wake: Int; var end: Int }
struct VsUsual: Decodable { var items: [String] }
struct SleepRun: Decodable, Equatable { let a: Int; let b: Int; let asleep_min: Int; let stages: [String: Int]; var wake_n: Int? = nil; var guess: Bool? = nil }     // guess：没戴手表，按手机推算的在床上时间（0.17）
struct WorkRun: Decodable, Equatable { let a: Int; let b: Int; let name: String; var kcal: Int? = nil; var km: Double? = nil }
struct DayExtra: Decodable { struct Lvl: Decodable { let avg: Double; var max: Double? = nil }; var sun_min: Int? = nil; var noise: Lvl? = nil }
/// 一段声音：speech 说话 / mixed 人声里有音乐（多半是视频、电视）/ music 音乐 / quiet 安静 / other 别的声音。
struct Act: Decodable { let a: Int; let b: Int; let kind: String?; var label: String? = nil }
/// 一段移动方式：stationary 静止 / walking 走路 / running 跑步 / cycling 骑车 / automotive 坐车
struct MotionRun: Decodable { let a: Int; let b: Int; let kind: String }
struct StayData: Decodable { let a: Int; let b: Int; let lat: Double; let lon: Double; let name: String?; var open: Bool? = nil }
struct HRPoint: Decodable { let t: Int; let bpm: Double }
struct TrackPoint: Decodable { let t: Int; let lat: Double; let lon: Double }
struct Place: Decodable, Identifiable {
    let t: Int
    let name: String?
    var id: Int { t }
}
struct Segment: Decodable, Identifiable {
    let start_ms: Int
    let end_ms: Int
    let lines: [Line]
    let place: String?
    let hr: Int?
    let lat: Double?
    let lon: Double?
    let hrs: [Double]?
    // 0.16：记录页拿的是「轻」的一天（lite=1），每段只有句数、不带原文；原文在读的时候按页取（/v1/lines）
    var n: Int? = nil               // 一共几句（含听不清的）
    var n_clear: Int? = nil         // 听得清的
    var n_mine: Int? = nil          // 我说的
    var n_others: Int? = nil        // 除我以外几个人
    var talk_ms: Int? = nil         // 听得清的句子一共多长
    var id: Int { start_ms }
    var count: Int { n ?? lines.count }
    var clearN: Int { n_clear ?? lines.filter { $0.hide != true }.count }
    var mineN: Int { n_mine ?? lines.filter { $0.who == "me" && $0.hide != true }.count }
    var othersN: Int { n_others ?? Set(lines.filter { $0.who != "me" && $0.hide != true }.map { $0.spk ?? 0 }).count }
    var talkMs: Int { talk_ms ?? lines.filter { $0.hide != true }.reduce(0) { $0 + ($1.dur ?? 2000) } }
    /// 原文还没取（轻的一天）
    var needsLines: Bool { lines.isEmpty && (n ?? 0) > 0 }
    func with(_ ls: [Line]) -> Segment {
        Segment(start_ms: start_ms, end_ms: end_ms, lines: ls, place: place, hr: hr, lat: lat, lon: lon, hrs: hrs, n: n, n_clear: n_clear, n_mine: n_mine, n_others: n_others, talk_ms: talk_ms)
    }
}
struct Line: Decodable, Identifiable {
    let id: Int
    let t: Int
    let text: String
    let lang: String?
    var who: String?            // me：我说的；other：别人；空：没教过声音，或者太短听不出
    var dur: Int?               // 这句多长（毫秒）
    var draft: Bool?            // 边录边转的初稿（对话停下来几分钟后会整理成定稿）
    var low: Bool?              // 这句拿不准（两个模型听出来的差得多，或者是备用模型转的）
    var spk: Int?               // 这一段里的第几个人
    var hide: Bool?             // 听不清：几个模型各说各的（多半是远处的人在说话），字不可信，默认不显示
}

/// 手机里存一份最近拿到的数据（每天的记录、AI 卡片）：连不上家里时先显示它，打开 App 也不用干等。只留最近 30 份。
enum Cache {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("yuyin-cache")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static func save(_ key: String, _ data: Data) {
        DispatchQueue.global(qos: .utility).async {
            try? data.write(to: dir.appendingPathComponent(key + ".json"), options: .atomic)
            let fm = FileManager.default
            let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            for f in files.dropFirst(30) { try? fm.removeItem(at: f) }
        }
    }
    /// 存着的那份和它是什么时候拿到的
    static func load<T: Decodable>(_ key: String, as: T.Type) -> (T, Date)? {
        let f = dir.appendingPathComponent(key + ".json")
        guard let data = try? Data(contentsOf: f), let v = try? JSONDecoder().decode(T.self, from: data) else { return nil }
        let at = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return (v, at)
    }
}

enum Server {
    struct Failure: LocalizedError { let errorDescription: String? }
    /// 刚打开 App 时还在试哪个地址通：最多等 3 秒再发（以前直接失败，页面会闪一下「连不上家里」）
    static func ready() async {
        for _ in 0..<15 where apiBase.value == nil { try? await Task.sleep(nanoseconds: 200_000_000) }
    }
    static func request(_ path: String) throws -> URLRequest {
        guard let base = apiBase.value, let url = URL(string: path, relativeTo: base) else { throw Failure(errorDescription: String(localized: "现在连不上家里")) }
        guard !Config.token.isEmpty else { throw Failure(errorDescription: String(localized: "还没配对")) }
        var r = URLRequest(url: url)
        r.timeoutInterval = 8
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        return r
    }
    /// 发一个请求，回来的 JSON 当字典用。不是 200 就把家里说的原因抛出来。
    @discardableResult
    static func call(_ path: String, method: String = "GET", json: [String: Any]? = nil, timeout: TimeInterval = 10) async throws -> [String: Any] {
        await ready()
        var r = try request(path)
        r.httpMethod = method; r.timeoutInterval = timeout
        if let json {
            r.httpBody = try JSONSerialization.data(withJSONObject: json)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: r)
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw Failure(errorDescription: code == 401 ? String(localized: "钥匙不对") : code == 429 ? String(localized: "试错太多次，10 分钟后再试") : (o["error"] as? String ?? String(localized: "家里的服务出错了（\(code)）")))
        }
        return o
    }
    static func audio(lineID: Int) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: request("/v1/audio?id=\(lineID)"))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(errorDescription: String(localized: "这句的原始声音不在了")) }
        return data
    }
    /// 这一天的数据。带上手里那份的 rev：没变过就回 nil（不用重画，也省流量）。
    static func day(_ date: String, rev: String? = nil) async throws -> DayData? {
        await ready()
        let (data, resp) = try await URLSession.shared.data(for: request("/v1/day?date=\(date)&lite=1" + (rev.map { "&rev=\($0)" } ?? "")))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw Failure(errorDescription: code == 401 ? String(localized: "钥匙不对") : code == 429 ? String(localized: "试错太多次，10 分钟后再试") : String(localized: "家里的服务出错了（\(code)）"))
        }
        struct Same: Decodable { let same: Bool? }
        // 「和上次一样」：只有 same 和 rev 两个字段。以前按「不到 200 字节」认，0.14 起 rev 变长了，被当成坏数据报「连不上家里」
        if data.count < 4096, (try? JSONDecoder().decode(Same.self, from: data))?.same == true { return nil }
        let d = try JSONDecoder().decode(DayData.self, from: data)
        Cache.save("day-" + date, data)
        return d
    }
    /// 一段时间里的原文，一页一页取（0.16）。回 (这一页, 下一页的游标；没了是 nil)
    static func lines(from a: Int, to b: Int, after: String? = nil, limit: Int = 150) async throws -> ([Line], String?) {
        await ready()
        var r = try request("/v1/lines?from=\(a)&to=\(b)&limit=\(limit)" + (after.map { "&after=\($0)" } ?? ""))
        r.timeoutInterval = 15
        let (data, resp) = try await URLSession.shared.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(errorDescription: String(localized: "家里的服务出错了")) }
        struct Page: Decodable { let lines: [Line]; let next: String? }
        let p = try JSONDecoder().decode(Page.self, from: data)
        return (p.lines, p.next)
    }
    /// 最近的几句（倒着取，设置页教声音用）
    static func recentLines(from a: Int, to b: Int, minDur: Int, limit: Int) async throws -> [Line] {
        await ready()
        let (data, resp) = try await URLSession.shared.data(for: request("/v1/lines?from=\(a)&to=\(b)&desc=1&min_dur=\(minDur)&limit=\(limit)"))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(errorDescription: String(localized: "家里的服务出错了")) }
        struct Page: Decodable { let lines: [Line] }
        return try JSONDecoder().decode(Page.self, from: data).lines
    }
    static func ping() async -> String {
        do {
            let (_, resp) = try await URLSession.shared.data(for: request("/v1/status"))
            let c = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return c == 200 ? String(localized: "连得上") : c == 401 ? String(localized: "连得上，但钥匙不对") : String(localized: "出错了（\(c)）")
        } catch { return String(localized: "连不上：\(error.localizedDescription)") }
    }
}

/// 整个 App 共用的状态。
@MainActor
final class AppModel: ObservableObject {
    let store: ChunkStore
    let pendant: Pendant
    let context = ContextCollector()
    let dog: Watchdog                       // 0.9：设备有没有问题（有问题才说）
    let deadman = DeadmanMonitor()          // 统一滚动失联哨兵（App 被系统强杀仍可触发）
    @Published var date = Date()
    /// 场景在这里算一次（以前每次重画都算好几遍，吊坠连着时每秒重画一次，滑动会卡）
    @Published var day: DayData? { didSet { scenes = day?.dayScenes() ?? [] } }
    @Published private(set) var scenes: [DayScene] = []
    @Published var dayError: String?
    @Published var dayStale: Date?          // 连不上家里、显示的是之前存的那份时：那份是什么时候拿到的
    @Published var todayData: DayData?     // 今天的那份（设备页用；记录页翻到别的日子时也在）
    private var fetchedAt: Date?, cachedAt: Date?
    @Published var tab = 0
    /// 0.18：别的页（设备页的曲线、标记）要今日页打开某一段：那一段的开始毫秒
    @Published var openScene: Int?
    /// 0.20：Bark 推送 molo://review/YYYY-MM-DD 直达总结页并定位日期
    @Published var openReviewDate: String?
    /// 时间轴显示编好的演示数据（录屏、截图用）。只在内存里，重开 App 就回到真数据；吊坠照常录、照常传。
    @Published var demoDay = Config.demo { didSet { DemoV5.on = demoDay } }

    init() {
        store = ChunkStore()
        pendant = Pendant(store: store)
        dog = Watchdog(pendant: pendant, store: store, context: context)
        pendant.onDiag = { [context] d in context.pendantEvent(d) }

        // 统一在 start() 之前安装所有回调，杜绝早期事件早于回调注入到达的竞态
        store.onAudioPersisted = { [deadman] streamGen in deadman.noteAudioPersisted(streamGen: streamGen) }
        pendant.onUnexpectedDisconnect = { [deadman] disconnectedGen in
            deadman.noteUnexpectedDisconnect(disconnectedStreamGen: disconnectedGen)
        }
        pendant.onDesiredRecordingChanged = { [deadman] active in deadman.setMonitoring(active) }
        store.statusContextProvider = { [weak pendant, weak context] in
            let snap: (recordingState: String, pendantLink: String, pendantBattery: Int?) =
                pendant?.syncSnapshot() ?? ("unknown", "unknown", nil)
            return ChunkStore.StatusContext(
                recordingState: snap.recordingState,
                pendantLink: snap.pendantLink,
                pendantBattery: snap.pendantBattery,
                trackPending: context?.trackPendingCount ?? 0,
                locationState: context?.locationState ?? "unknown"
            )
        }
        deadman.reconcileOnLaunch(monitoring: pendant.wantsActiveRecording)

        // 依赖注入与回调安装完毕后统一启动磁盘索引扫描与蓝牙管理器
        store.start()
        pendant.start()

        // 应用级启动网络探测与上传联动（不依赖 RootView.onAppear，确保 BLE 后台冷启动也能同步）
        ServerLink.shared.onChange = { [store, context] in
            store.kick()
            context.flush()
            store.reportClientStatusNow()
            MoloMarkQueue.shared.flush()
            Task { await MoloPersonaStore.shared.refresh() }
        }
        ServerLink.shared.start()

        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [store, pendant] _ in
            pendant.onEnterBackground()
            store.onEnterBackground()
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [store, pendant, deadman] _ in
            Config.reloadToken()
            pendant.onEnterForeground()
            store.onEnterForeground()
            deadman.reconcileOnLaunch(monitoring: pendant.wantsActiveRecording)
        }
        nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [store] _ in
            Config.reloadToken()
            store.onProtectedDataAvailable()
        }

        let args = ProcessInfo.processInfo.arguments                 // 截图用：-tab 1 直接打开第二栏
        if let i = args.firstIndex(of: "-tab"), i + 1 < args.count, let t = Int(args[i + 1]) { tab = t }
        if let b = Config.arg("-back") { date = Calendar.current.date(byAdding: .day, value: -Int(b), to: date) ?? date }     // -back 1：打开时看昨天
    }
    var dateKey: String { Self.key(date) }
    static func key(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: d) }
    func refresh() async {
        if demoDay { if day?.date != dateKey || day?.rev != nil { day = Demo.day(for: date); todayData = day }; if dayError != nil { dayError = nil }; if dayStale != nil { dayStale = nil }; return }        // 演示：用编好的一天，不连家里
        let key = dateKey, isToday = key == Self.key(Date())
        if day?.date != key, let c = Cache.load("day-" + key, as: DayData.self) {        // 先显示手机里存的那份，同时去问家里（不用干等）
            day = c.0; cachedAt = c.1; fetchedAt = nil
            if isToday { todayData = c.0 }
        }
        do {
            if let d = try await Server.day(key, rev: day?.date == key ? day?.rev : nil), d.date == dateKey {
                day = d
                if isToday { todayData = d }
            }
            if dayError != nil { dayError = nil }                  // 没变就不赋值：每赋一次（哪怕一样），看着 AppModel 的页面都要重画
            if dayStale != nil { dayStale = nil }
            fetchedAt = Date()
        } catch {
            log("读 \(key) 没读到：\(error)")
            if dayError != error.localizedDescription { dayError = error.localizedDescription }
            if day?.date == key, dayStale == nil { dayStale = fetchedAt ?? cachedAt ?? Date() }      // 连不上：告诉你显示的是什么时候的
        }
    }
    /// 设备页用：今天的那份。记录页正看今天时就是同一份，不另外问。
    func refreshToday() async {
        let k = Self.key(Date())
        if k == dateKey || demoDay { await refresh(); return }
        if let d = try? await Server.day(k, rev: todayData?.date == k ? todayData?.rev : nil) { todayData = d }
        else if todayData?.date != k, let c = Cache.load("day-" + k, as: DayData.self) { todayData = c.0 }
    }
}
