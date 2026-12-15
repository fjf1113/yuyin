import CoreMotion
import SwiftUI
import UserNotifications

/// 设备有没有问题（0.9，用户 12-01 定的规则：有问题才告诉用户，红的要推到手机）。
/// 红：吊坠断开 5 分钟以上（夜里 23–7 不算，睡觉不戴吊坠）、手机里攒了 30 分钟以上且 1 小时没传成功。
/// 黄：电量低于 20%、白天 2 小时没有心率、位置或「运动与健身」权限被关。
struct DeviceProblem: Identifiable, Equatable {
    enum Level { case red, amber }
    let id: String
    let level: Level
    let title: String        // 一句话：「吊坠 12 分钟没连上」
    let detail: String       // 怎么办
    let tile: String         // 方格下面的短字：「没传完」
}

@MainActor
final class Watchdog: ObservableObject {
    @Published private(set) var problems: [DeviceProblem] = []
    private let pendant: Pendant, store: ChunkStore, context: ContextCollector
    private var offSince: Date?
    private var timer: Timer?

    init(pendant: Pendant, store: ChunkStore, context: ContextCollector) {
        self.pendant = pendant; self.store = store; self.context = context
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in Task { @MainActor in self?.check() } }
        check()
    }

    /// 夜里：23:00–7:00（用户睡觉戴手表、不戴吊坠）
    static var night: Bool { let h = Calendar.current.component(.hour, from: Date()); return h >= 23 || h < 7 }

    func check() {
        guard !Config.demo else { problems = []; return }
        var out: [DeviceProblem] = []
        // 从上次连着的时候算起（0.11：以前从打开 App 算，刚打开总是「全部正常」）；夜里不算，所以最早从今天 7 点算
        let seven = Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: Date()) ?? Date()
        if pendant.link == .connected || Watchdog.night { offSince = nil } else if offSince == nil { offSince = min(Date(), max(pendant.lastSeen ?? Date(), seven)) }
        if let s = offSince, !Watchdog.night, pendant.link != .unsupported {
            let m = Int(Date().timeIntervalSince(s) / 60)
            if m >= 5 {
                let why = pendant.link == .bluetoothOff ? String(localized: "手机蓝牙关着。") : pendant.link == .denied ? String(localized: "没有蓝牙权限。") : String(localized: "开关开着吗？放到离手机 3 米内。")
                out.append(.init(id: "offline", level: .red, title: m < 60 ? String(localized: "吊坠 \(m) 分钟没连上") : String(localized: "吊坠 \(m / 60) 小时没连上"), detail: String(localized: "这段没录上。") + why, tile: String(localized: "没连上")))
            }
        }
        let stale = store.lastUpload.map { Date().timeIntervalSince($0) > 3600 } ?? true
        if store.pendingMs >= 30 * 60_000 && stale {
            out.append(.init(id: "upload", level: .red, title: String(localized: "\(dur(store.pendingMs)) 声音还在手机里"), detail: String(localized: "家里的电脑一直连不上。声音都存在手机里，不会丢，连上后自动传。"), tile: String(localized: "没传完")))
        }
        if pendant.link == .connected, !pendant.charging, !pendant.batteryBouncing, let b = pendant.battery, b < 20 {
            out.append(.init(id: "battery", level: .amber, title: String(localized: "电量 \(b)%，今晚记得充电"), detail: String(localized: "约还能录 \(max(1, b * 39 / 100)) 小时。"), tile: "\(b)%"))
            // 0.16.2（12-07 吊坠前一晚没充，早上 8 点见底、9 点断了，一整天没录上）：15% 和 5% 各推一次（夜里静音照旧）
            if UserDefaults.standard.object(forKey: "push_dev") as? Bool ?? true, b <= 15 {
                let step = b <= 5 ? 5 : 15
                Notifier.shared.send(id: "dev-battery", title: String(localized: "吊坠只剩 \(b)%"), body: b <= 5 ? String(localized: "快没电了，一会儿就录不上。现在充上（充电时开关要开着）。") : String(localized: "约还能录 \(max(1, b * 39 / 100)) 小时，找时间充上。"),
                                     once: "battery-\(AppModel.key(Date()))-\(step)")
            }
        }
        let h = Calendar.current.component(.hour, from: Date())
        if context.healthAsked, !UserDefaults.standard.bool(forKey: "hrOff"), (9..<22).contains(h),
           let at = context.heartAt, Date().timeIntervalSince(at) > 2 * 3600 {
            out.append(.init(id: "watch", level: .amber, title: String(localized: "手表 \(Int(Date().timeIntervalSince(at) / 3600)) 小时没有心率"), detail: String(localized: "没戴或没电。心率和压力这段看不到，其他照常记。"), tile: String(localized: "没心率")))
        }
        let motionDenied = CMMotionActivityManager.authorizationStatus() == .denied && !UserDefaults.standard.bool(forKey: "motionOff")
        if motionDenied || (!context.locationOn && !UserDefaults.standard.bool(forKey: "locOff") && context.locationDenied) {
            out.append(.init(id: "perm", level: .amber, title: motionDenied ? String(localized: "「运动与健身」权限被关了") : String(localized: "位置权限被关了"),
                             detail: motionDenied ? String(localized: "分不出走路还是驾乘，路上的场景会变粗。去设置打开。") : String(localized: "记不了路线，场景会变粗。去设置打开。"), tile: String(localized: "权限")))
        }
        out.sort { ($0.level == .red ? 0 : 1) < ($1.level == .red ? 0 : 1) }
        if out != problems { problems = out }
        let pushDev = UserDefaults.standard.object(forKey: "push_dev") as? Bool ?? true          // 设置 → 通知 →「设备的红色问题」
        for p in out where p.level == .red && pushDev { Notifier.shared.send(id: "dev-\(p.id)", title: p.title, body: p.detail, once: "dev-\(p.id)-\(offSince.map { Int($0.timeIntervalSince1970) } ?? 0)") }
        for id in ["offline", "upload"] where !out.contains(where: { $0.id == id }) { Notifier.shared.clear("dev-\(id)") }
        Task { await Cards.watch() }                     // 顺便看有没有要紧的新卡片（自己 3 分钟问一次）
        // 0.16（用户 12-03：「尽可能戴」）：22 点后手表 45 分钟没心率，提醒一次戴上睡；不戴也会按手机推算，只是粗
        if (22..<23).contains(h), context.healthAsked, !UserDefaults.standard.bool(forKey: "hrOff"), UserDefaults.standard.object(forKey: "push_watch") as? Bool ?? true,
           context.heartAt.map({ Date().timeIntervalSince($0) > 45 * 60 }) ?? true {
            Notifier.shared.send(id: "watch-night", title: String(localized: "睡觉戴上手表"), body: String(localized: "明早能看到几点睡着、睡了多久。不戴也会按手机推算，只是粗一点。"), once: "watch-night-\(AppModel.key(Date()))")
        }
    }
}

/// 本地通知（不走苹果推送：吊坠连着时 App 一直在后台跑，能自己弹）。用户定的：夜里 23–7 不推，每天最多 3 条。
@MainActor
final class Notifier {
    static let shared = Notifier()
    private let d = UserDefaults.standard
    private var asked = false

    func ask() {
        guard !asked else { return }
        asked = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func askAsync() async {
        guard !asked else { return }
        asked = true
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    /// once：同一件事只推一次的钥匙（比如「这次断开」）
    func send(id: String, title: String, body: String, once: String? = nil) {
        let key = "notified." + (once ?? id)
        guard !d.bool(forKey: key) else { return }
        guard d.object(forKey: "push_quiet") as? Bool == false || !Watchdog.night else { return }
        let day = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .none)
        let n = d.string(forKey: "pushDay") == day ? d.integer(forKey: "pushCount") : 0
        guard d.object(forKey: "push_cap") as? Bool == false || n < 3 else { return }
        d.set(true, forKey: key); d.set(day, forKey: "pushDay"); d.set(n + 1, forKey: "pushCount")
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
        log("通知：\(title)")
    }

    /// 设置 → 通知 →「发一条试试」：不算进每天 3 条，夜里也发。
    func test() {
        ask()
        let c = UNMutableNotificationContent()
        c.title = String(localized: "余音的通知是通的"); c.body = String(localized: "要紧的卡片和吊坠的红色问题会这样推给你。"); c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "test", content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)))
    }

    func clear(_ id: String) { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id]) }
}

// MARK: 设备中心（v5）：顶上「暂停聆听 / 立即同步」，下面两列方格（有问题的排最前），手表和今天的路线也在这里

struct DeviceCenterView: View {
    var day: DayData? = nil
    @EnvironmentObject var pendant: Pendant
    @EnvironmentObject var store: ChunkStore
    @EnvironmentObject var context: ContextCollector
    @EnvironmentObject var link: ServerLink
    @EnvironmentObject var dog: Watchdog
    @Environment(\.dismiss) private var dismiss
    @State private var sheet: String?

    struct Tile: Identifiable { let id: String, icon: String, name: String, value: String, problem: String?; var open: String? = nil }

    private var routeLine: String {
        guard let d = day else { return String(localized: "还没有数据") }
        let stays = (d.stays ?? []).count
        if let k = d.track_km, k > 0.05 { return String(localized: "\(String(format: "%.1f", k)) 公里") + (stays > 0 ? String(localized: " · \(stays) 处停留") : "") }
        return String(localized: "还没出门")
    }

    var tiles: [Tile] {
        let p = Dictionary(uniqueKeysWithValues: dog.problems.map { ($0.id, $0) })
        let sig = pendant.rssi.map { $0 > -65 ? String(localized: "信号很强 · \($0) dBm") : $0 > -80 ? String(localized: "信号一般 · \($0) dBm") : String(localized: "信号弱 · \($0) dBm") } ?? (pendant.link == .connected ? String(localized: "已连接") : String(localized: "没连着"))
        return [
            Tile(id: "offline", icon: "antenna.radiowaves.left.and.right", name: String(localized: "蓝牙连接"), value: sig, problem: p["offline"]?.title, open: "link"),
            Tile(id: "battery", icon: pendant.charging ? "battery.100percent.bolt" : "battery.75percent", name: String(localized: "电池与续航"),
                 value: pendant.batteryBouncing ? String(localized: "读数在跳：充电时要先开开关") : pendant.charging ? (pendant.chargeFull ? String(localized: "充满了") : pendant.battery.map { String(localized: "充电中 · 约 \($0)%") } ?? String(localized: "充电中"))
                    : pendant.battery.map { String(localized: "\($0)% · 约 \(max(1, $0 * 39 / 100)) 小时") } ?? String(localized: "连上后显示"), problem: p["battery"]?.title, open: "link"),
            Tile(id: "watch", icon: "applewatch", name: "Apple Watch", value: context.heart.map { String(localized: "心率 \($0)") } ?? String(localized: "还没有心率"), problem: p["watch"]?.title, open: "watch"),
            Tile(id: "route", icon: "point.topleft.down.to.point.bottomright.curvepath", name: String(localized: "今天的路线"), value: routeLine, problem: nil, open: "route"),
            Tile(id: "upload", icon: "iphone", name: String(localized: "手机传输队列"), value: store.pendingMs > 0 ? String(localized: "\(dur(store.pendingMs)) 没传") : String(localized: "都传了"), problem: p["upload"]?.title, open: "transfer"),
            Tile(id: "home", icon: "house", name: String(localized: "家里的电脑"), value: link.summary.0, problem: p["upload"] != nil && link.active == nil ? String(localized: "连不上") : nil, open: "transfer"),
            Tile(id: "sound", icon: "waveform", name: String(localized: "声音"), value: pendant.link == .connected ? (pendant.paused ? String(localized: "已暂停") : String(localized: "每秒 \(store.packetsPerSec) 包")) : "—", problem: nil, open: "link"),
            Tile(id: "perm", icon: "figure.walk", name: String(localized: "位置与移动"), value: (context.locationOn ? String(localized: "位置在记") : String(localized: "位置没开")) + " · " + (context.motionNow.map { displayName(moveName($0) ?? "静止") } ?? String(localized: "移动在记")), problem: p["perm"]?.tile),
            Tile(id: "fw", icon: FirmwareUpdater.newer(than: pendant.fw) == nil ? "lock.shield" : "arrow.down.circle", name: String(localized: "固件与加密"),
                 value: FirmwareUpdater.newer(than: pendant.fw).map { String(localized: "可以升级到 \($0)") } ?? pendant.fw.map { $0.contains("yy") ? String(localized: "\($0) · 已加密") : String(localized: "\($0) · 没加密") } ?? pendant.name, problem: nil, open: "firmware"),
        ]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    quick
                    let bad = tiles.filter { $0.problem != nil }, good = tiles.filter { $0.problem == nil }
                    if !bad.isEmpty {
                        V5Section(title: String(localized: "要注意")).padding(.top, 6)
                        grid(bad)
                    }
                    V5Section(title: bad.isEmpty ? String(localized: "全部正常") : String(localized: "其余正常")).padding(.top, 6)
                    grid(good)
                }.padding(16)
            }
            .background(V5Background())
            .navigationTitle("设备中心").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { dismiss() } } }
            .sheet(item: Binding(get: { sheet.map { IDS(id: $0) } }, set: { sheet = $0?.id })) { s in
                switch s.id {
                case "link": LinkSheet().presentationDetents([.medium, .large])
                case "firmware": FirmwareSheet().presentationDetents([.medium, .large])
                case "watch":
                    NavigationStack {
                        ScrollView { WatchPanel(day: day).padding(16) }.background(V5Background())
                            .navigationTitle("Apple Watch").navigationBarTitleDisplayMode(.inline)
                    }.presentationDetents([.large])
                case "route":
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                RouteCard(day: day, dark: false).frame(height: 260)
                                ForEach((day?.stays ?? []).filter { $0.name != nil }, id: \.a) { st in
                                    HStack { Text(verbatim: "\(clock(st.a))–\(st.open == true ? String(localized: "现在") : clock(st.b))").font(.system(size: 13).monospacedDigit()).foregroundStyle(V5.sub).frame(width: 96, alignment: .leading)
                                        Text(displayName(st.name ?? "")).font(.system(size: 14.5, weight: .medium)).foregroundStyle(V5.ink) }
                                }
                            }.padding(16)
                        }.background(V5Background())
                        .navigationTitle("今天的路线").navigationBarTitleDisplayMode(.inline)
                    }.presentationDetents([.large])
                default: TransferSheet().presentationDetents([.medium, .large])
                }
            }
        }
    }
    struct IDS: Identifiable { let id: String }

    /// 顶上两个快捷键：暂停聆听（连着才能按）· 立即同步
    private var quick: some View {
        let on = pendant.link == .connected
        return HStack(spacing: 12) {
            Button { if on { pendant.setPaused(!pendant.paused) } else { pendant.connect(); sheet = "link" } } label: {
                Label(!on ? String(localized: "连接吊坠") : pendant.paused ? String(localized: "继续聆听") : String(localized: "暂停聆听"), systemImage: !on ? "antenna.radiowaves.left.and.right" : pendant.paused ? "mic" : "mic.slash")
                    .font(.system(size: 14.5, weight: .semibold)).foregroundStyle(pendant.paused ? V5.amber : V5.ink)
                    .frame(maxWidth: .infinity, minHeight: 50).porcelain(16)
            }.buttonStyle(PressStyle())
            Button { store.kick(); context.flush(); UIImpactFeedbackGenerator(style: .light).impactOccurred() } label: {
                Label(store.uploading ? String(localized: "在传…") : store.pendingMs > 0 ? String(localized: "立即同步 · \(dur(store.pendingMs))") : String(localized: "立即同步"), systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 14.5, weight: .semibold)).foregroundStyle(V5.accent).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 50).porcelain(16)
            }.buttonStyle(PressStyle())
        }
    }

    private func grid(_ list: [Tile]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            ForEach(list) { t in
                Button { if let o = t.open { sheet = o } } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Image(systemName: t.icon).font(.system(size: 19, weight: .regular)).foregroundStyle(t.problem == nil ? V5.accent : V5.red).frame(height: 24)
                        Text(t.name).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(V5.ink)
                        Spacer(minLength: 4)
                        Text(t.problem ?? t.value).font(.system(size: 13, weight: t.problem == nil ? .regular : .semibold))
                            .foregroundStyle(t.problem == nil ? V5.sub : V5.red).lineLimit(2).multilineTextAlignment(.leading)
                    }
                    .padding(14).frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
                    .porcelain(20, fill: t.problem == nil ? V5.card : V5.redSoft, stroke: t.problem == nil ? V5.border : V5.red.opacity(0.5))
                }.buttonStyle(.plain)
            }
        }
    }
}
