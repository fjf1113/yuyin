import Combine
import Foundation
import Network
import Security
import SwiftUI
import UIKit

/// 钥匙放在钥匙串里。锁屏时后台也要能传，所以用「开机解锁过一次之后都能读」。
enum Keychain {
    private static func base(_ k: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Bundle.main.bundleIdentifier ?? "yuyin", kSecAttrAccount as String: k]
    }
    static func getWithStatus(_ k: String) -> (String?, OSStatus) {
        var q = base(k)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess, let d = out as? Data else { return (nil, status) }
        return (String(data: d, encoding: .utf8), status)
    }
    static func get(_ k: String) -> String? {
        getWithStatus(k).0
    }
    @discardableResult
    static func set(_ k: String, _ v: String) -> Bool {
        if v.isEmpty {
            let status = SecItemDelete(base(k) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(v.utf8)
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        // P1-15：优先原地 SecItemUpdate，绝不先删旧 Token 再写新 Token 导致失败丢失配对信息
        let updateStatus = SecItemUpdate(base(k) as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            var add = base(k)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return false
    }
}

/// 一个带锁的小盒子：主线程写，后台的上传队列读。
final class Atomic<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

/// 原子上传路由快照：绑定地址、网络代次与蜂窝策略，确保构造请求与校验回调严格来自同一代次（P0-02/P0-05）
struct UploadRoute {
    let base: URL
    let gen: UInt64
    let allowsExpensive: Bool
}

/// 现在读数据用哪个地址（没有能用的就是 nil）。
let apiBase = Atomic<URL?>(nil)
/// 现在上传用哪个地址。和上面的区别：走流量而没开「用流量上传」时，这个是 nil。
let uploadBase = Atomic<URL?>(nil)
/// 是否允许蜂窝流量上传（与 uploadBase 配合，确保 URLRequest 同步限制蜂窝网络）
let allowsExpensiveUpload = Atomic<Bool>(false)
/// 网络切换代次（每次网络变化递增，用于丢弃跨网过期探测与在途上传响应）
let uploadNetworkGen = Atomic<UInt64>(0)
/// 原子打包的上传路由快照
let uploadRoute = Atomic<UploadRoute?>(nil)
/// 上传停着的原因，给界面显示。
let holdReason = Atomic<String?>(nil)

struct Endpoint: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var url: String
    var kind: String            // lan：家里的网络；wan：公网
    var custom: Bool?           // 手动加的：家里更新地址表时不动它
}

enum Probe: Equatable { case unknown, trying, ok(Int), down }

/// 家里那台电脑怎么连：存一张地址表，从上往下试，哪个先通用哪个。换网络时重试。
@MainActor
final class ServerLink: ObservableObject {
    static let shared = ServerLink()

    @Published var endpoints: [Endpoint] { didSet { save(); choose() } }
    @Published var probes: [String: Probe] = [:]
    @Published var active: Endpoint?
    @Published var policy: String { didSet { UserDefaults.standard.set(policy, forKey: "linkPolicy"); choose() } }          // auto / lan / wan
    @Published var cellularOK: Bool { didSet { UserDefaults.standard.set(cellularOK, forKey: "cellularOK"); choose() } }
    @Published var follow: Bool { didSet { UserDefaults.standard.set(follow, forKey: "followServer") } }
    @Published var expensive = false          // 现在走的是流量或别人的热点
    @Published var online = true
    @Published var paired = !Config.token.isEmpty
    @Published var testing = false
    // 家里那边的设置（连上后读回来）
    @Published var engine = "accurate"
    @Published var retainDays: Int?
    @Published var voiceEnrolled: Bool?
    @Published var ai: [String: Bool] = [:]          // 0.14：AI 总结的四个开关（every / gate / learn / clear）
    @Published var model: String?
    @Published var cardPrefs: [String: Int] = [:]  // 每类卡片被忽略过几次

    private let monitor = NWPathMonitor()
    private var timer: Timer?
    private var ticks = 0
    private var started = false
    private var lastProbe = Date.distantPast
    private var probeGen: UInt64 = 0
    var onChange: (() -> Void)?               // 连上了：让上传队列再试一次

    private static func isLAN(_ url: String) -> Bool {
        guard let h = URL(string: url)?.host else { return false }
        return h.hasSuffix(".local") || h.hasPrefix("192.168.") || h.hasPrefix("10.") || h.hasPrefix("172.") || h == "localhost" || h.hasPrefix("127.")
    }

    private init() {
        let d = UserDefaults.standard
        policy = d.string(forKey: "linkPolicy") ?? "auto"
        cellularOK = d.bool(forKey: "cellularOK")
        follow = d.object(forKey: "followServer") as? Bool ?? true
        if let raw = d.data(forKey: "endpoints"), let list = try? JSONDecoder().decode([Endpoint].self, from: raw), !list.isEmpty {
            endpoints = list
        } else {
            let u = Config.legacyURL          // 升级上来的：原来那一个地址先放进表里
            endpoints = [Endpoint(id: u, name: Self.isLAN(u) ? String(localized: "家里 Wi-Fi") : String(localized: "公网"), url: u, kind: Self.isLAN(u) ? "lan" : "wan", custom: nil)]
        }
    }

    private func save() {
        if let raw = try? JSONEncoder().encode(endpoints) { UserDefaults.standard.set(raw, forKey: "endpoints") }
    }

    func start() {
        guard !started, !Config.demo else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                self.online = path.status == .satisfied
                self.expensive = path.isExpensive
                // P0-05：网络切换递增 probeGen 与 uploadNetworkGen，立刻作废所有在途旧探测，强制开启新探测
                self.probeGen &+= 1
                uploadNetworkGen.value &+= 1
                self.active = nil
                apiBase.value = nil
                uploadBase.value = nil
                uploadRoute.value = nil
                for e in self.endpoints { self.probes[e.id] = .unknown }
                await self.probeAll(force: true)
            }
        }
        monitor.start(queue: .global(qos: .utility))
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.probeAll(force: true)
                if uploadBase.value != nil { self.onChange?() }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.ticks += 1
                if self.active == nil || self.ticks % 7 == 0 { await self.probeAll() }      // 没连上：45 秒试一次；连着：约 5 分钟看一眼
            }
        }
    }

    // MARK: 试地址

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private static func probe(_ e: Endpoint) async -> Probe {
        guard let u = URL(string: e.url)?.appendingPathComponent("health") else { return .down }
        var r = URLRequest(url: u)
        r.timeoutInterval = e.kind == "lan" ? 1.5 : 5
        let t0 = Date()
        guard let (data, resp) = try? await session.data(for: r),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              http.url?.host?.lowercased() == u.host?.lowercased(),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              (obj["service"] as? String) == "yuyin" else { return .down }
        return .ok(max(1, Int(Date().timeIntervalSince(t0) * 1000)))
    }

    func probeAll(force: Bool = false) async {
        if testing && !force { return }
        probeGen &+= 1
        let myGen = probeGen
        testing = true
        lastProbe = Date()
        let list = endpoints
        for e in list where probes[e.id] == nil || probes[e.id] == .down || probes[e.id] == .unknown { probes[e.id] = .trying }
        let results = await withTaskGroup(of: (String, Probe).self) { g -> [(String, Probe)] in
            for e in list { g.addTask { (e.id, await Self.probe(e)) } }
            var out: [(String, Probe)] = []
            for await r in g { out.append(r) }
            return out
        }
        // P0-05：若探测期间发生了切网或新一轮强制探测，直接丢弃旧结果，绝不重新激活失效 LAN 地址
        guard myGen == self.probeGen else { return }
        for (id, p) in results { probes[id] = p }
        testing = false
        choose()
        if active != nil, paired, myGen == self.probeGen { await refreshConfig(expectedGen: myGen) }
    }

    /// 上传没成功时叫一声：过 2 秒重新试一遍地址。
    func reprobeSoon() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await self.probeAll()
        }
    }

    /// 手机里有东西等着传、却没有能用的地址时叫一声：离上次试超过 30 秒就再试一遍（后台时定时器不一定走）。
    func nudge() {
        if Date().timeIntervalSince(lastProbe) > 30 { Task { await self.probeAll() } }
    }

    func allowed(_ e: Endpoint) -> Bool { policy == "auto" || (policy == "lan") == (e.kind == "lan") }

    private func isUp(_ e: Endpoint) -> Bool { if case .ok = probes[e.id] { return true }; return false }

    private func choose() {
        let before = uploadBase.value
        active = endpoints.first { allowed($0) && isUp($0) }
        paired = !Config.token.isEmpty
        apiBase.value = active.flatMap { URL(string: $0.url) }
        let blockedByCellular = active != nil && expensive && !cellularOK && active?.kind != "lan"
        let allowExp = cellularOK || active?.kind == "lan"
        allowsExpensiveUpload.value = allowExp
        let nextUpload = blockedByCellular ? nil : apiBase.value
        uploadBase.value = nextUpload
        uploadRoute.value = nextUpload.map { UploadRoute(base: $0, gen: uploadNetworkGen.value, allowsExpensive: allowExp) }
        holdReason.value = !paired ? String(localized: "还没配对，先存在手机里") : blockedByCellular ? String(localized: "没开「用流量上传」，连上 Wi-Fi 再传") : active == nil ? String(localized: "现在连不上家里，先存在手机里") : nil
        if uploadBase.value != nil, uploadBase.value != before { onChange?() }
    }

    /// 给界面用的一句话和颜色：0 正常，1 等着，2 没配对。
    var summary: (String, Int) {
        if !paired { return (String(localized: "还没配对"), 2) }
        guard let a = active else { return (String(localized: "先存手机"), 1) }
        if expensive && !cellularOK && a.kind != "lan" { return (String(localized: "等 Wi-Fi"), 1) }
        return (a.kind == "lan" ? String(localized: "家里 Wi-Fi") : String(localized: "公网"), 0)
    }

    // MARK: 家里的设置、地址表

    func refreshConfig(expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? probeGen
        guard let o = try? await Server.call("/v1/config"), gen == probeGen else { return }
        engine = o["engine"] as? String ?? "accurate"
        retainDays = o["retain_days"] as? Int
        voiceEnrolled = (o["voice"] as? [String: Any])?["enrolled"] as? Bool
        ai = o["ai"] as? [String: Bool] ?? [:]
        model = o["model"] as? String
        cardPrefs = o["card_prefs"] as? [String: Int] ?? [:]
        if follow, let list = o["endpoints"] as? [[String: Any]] { merge(list) }
    }

    private func merge(_ list: [[String: Any]]) {
        let fresh: [Endpoint] = list.compactMap { o in
            guard let u = o["url"] as? String, URL(string: u)?.host != nil else { return nil }
            return Endpoint(id: u, name: o["name"] as? String ?? u, url: u, kind: o["kind"] as? String ?? (Self.isLAN(u) ? "lan" : "wan"), custom: nil)
        }
        guard !fresh.isEmpty else { return }
        let mine = endpoints.filter { e in e.custom == true && !fresh.contains { $0.url == e.url } }
        let next = fresh + mine
        if next != endpoints {
            for e in next where probes[e.id] == nil { probes[e.id] = .unknown }
            endpoints = next
            Task { await self.probeAll() }
        }
    }

    func add(name: String, url: String) {
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix("/") { u.removeLast() }
        guard URL(string: u)?.host != nil, !endpoints.contains(where: { $0.url == u }) else { return }
        endpoints.append(Endpoint(id: u, name: name.isEmpty ? (Self.isLAN(u) ? String(localized: "局域网") : String(localized: "公网")) : name, url: u, kind: Self.isLAN(u) ? "lan" : "wan", custom: true))
        Task { await self.probeAll() }
    }

    @discardableResult
    func setToken(_ t: String) -> Bool {
        guard Config.saveToken(t.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        choose()
        onChange?()
        return true
    }

    /// 配对链接：yuyin://pair?u=<家里的地址>&c=<一次性的配对码>。拿配对码换这台手机自己的钥匙。
    func pair(link: String) async -> String {
        guard let c = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), c.scheme == "yuyin", c.host == "pair",
              let u = c.queryItems?.first(where: { $0.name == "u" })?.value, let code = c.queryItems?.first(where: { $0.name == "c" })?.value,
              let url = URL(string: u)?.appendingPathComponent("v1/pair") else { return String(localized: "这不是配对链接") }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"; r.timeoutInterval = 12
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["code": code, "name": UIDevice.current.name])
        guard let (data, resp) = try? await Self.session.data(for: r) else { return String(localized: "连不上家里，稍后再点一次配对链接") }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let token = o["token"] as? String else { return o["error"] as? String ?? String(localized: "配对没成功") }
        guard Config.saveToken(token) else {
            return String(localized: "保存配对钥匙失败，请解锁手机后重试")
        }
        paired = true
        if let list = o["endpoints"] as? [[String: Any]], !list.isEmpty { merge(list) }
        if !endpoints.contains(where: { $0.url == u }) { add(name: "", url: u) }
        await probeAll()
        onChange?()
        return String(localized: "配对好了")
    }
}
