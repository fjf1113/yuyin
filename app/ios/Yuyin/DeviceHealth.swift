import Combine
import CoreMotion
import SwiftUI
import UserNotifications

/// 统一滚动失联哨兵（Dead-Man's-Switch）：
/// 1. 仅在真实录音成功落盘时续期（每 3 分钟原地替换 15 分钟倒计时），即使 iOS 强杀 App 系统也会准时弹窗；
/// 2. 蓝牙意外断开时将同一 identifier 提前至 5 分钟，结构上杜绝 5 分钟 + 15 分钟重复打扰；
/// 3. 夜间静默窗口统一为 23:00–07:30；手动暂停/断开/解绑/升级时立即清空并递增 generation 防止竞态复活。
final class DeadmanMonitor {
    static let identifier = "molo-deadman"
    private static let normalDelaySec: TimeInterval = 900       // 正常录音：15 分钟无新落盘触发
    private static let disconnectDelaySec: TimeInterval = 300   // 蓝牙意外断开：5 分钟未恢复触发
    private static let renewIntervalSec: TimeInterval = 180     // 正常续期节流：每 3 分钟替换一次

    private let q = DispatchQueue(label: "molo.deadman")
    private var generation: UInt64 = 0
    private var armed = false
    private var lastScheduledAt = Date.distantPast
    private var currentDelay: TimeInterval = 0
    private var monitoringEnabled = false
    private var disconnectedAtStreamGen: UInt64?

    func setMonitoring(_ enabled: Bool) {
        q.async {
            self.monitoringEnabled = enabled
            if !enabled {
                self.disconnectedAtStreamGen = nil
                self.cancelLocked()
            } else if self.disconnectedAtStreamGen == nil {
                // 仅在非断连 5 分钟倒计时期间排 15 分钟保护哨兵，防止覆盖已缩短的断连告警
                self.scheduleLocked(
                    delay: Self.normalDelaySec,
                    title: String(localized: "Molo 可能已停止录音"),
                    body: String(localized: "已有一段时间没有确认新录音，请打开 Molo 检查吊坠连接。"),
                    force: true
                )
            }
        }
    }

    /// P1-09：以连接/音频流 generation 做严格因果判定，只有断连后新建立连接产生的录音才恢复 15 分钟哨兵
    func noteAudioPersisted(streamGen: UInt64) {
        q.async {
            guard self.monitoringEnabled else { return }
            if let cutGen = self.disconnectedAtStreamGen, streamGen <= cutGen {
                return
            }
            self.disconnectedAtStreamGen = nil
            let now = Date()
            let wasShortened = self.currentDelay > 0 && self.currentDelay < Self.normalDelaySec
            let needRenew = !self.armed || wasShortened || now.timeIntervalSince(self.lastScheduledAt) >= Self.renewIntervalSec
            guard needRenew else { return }
            self.scheduleLocked(
                delay: Self.normalDelaySec,
                title: String(localized: "Molo 可能已停止录音"),
                body: String(localized: "已有一段时间没有确认新录音，请打开 Molo 检查吊坠连接。"),
                force: wasShortened
            )
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier])
        }
    }

    func noteUnexpectedDisconnect(disconnectedStreamGen: UInt64) {
        q.async {
            guard self.monitoringEnabled else { return }
            self.disconnectedAtStreamGen = max(self.disconnectedAtStreamGen ?? 0, disconnectedStreamGen)
            self.scheduleLocked(
                delay: Self.disconnectDelaySec,
                title: String(localized: "Molo 吊坠已断开超过 5 分钟"),
                body: String(localized: "这段时间未录上，请检查吊坠开关或重新打开 Molo。"),
                force: true
            )
        }
    }

    func reconcileOnLaunch(monitoring: Bool) {
        q.async {
            self.monitoringEnabled = monitoring
            if !monitoring {
                self.cancelLocked()
            } else if !self.armed {
                self.scheduleLocked(
                    delay: Self.normalDelaySec,
                    title: String(localized: "Molo 可能已停止录音"),
                    body: String(localized: "已有一段时间没有确认新录音，请打开 Molo 检查吊坠连接。"),
                    force: true
                )
            }
        }
    }

    private func cancelLocked() {
        generation += 1
        armed = false
        currentDelay = 0
        lastScheduledAt = .distantPast
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }

    private func scheduleLocked(delay: TimeInterval, title: String, body: String, force: Bool) {
        let d = UserDefaults.standard
        let pushDev = d.object(forKey: "push_dev") as? Bool ?? true
        guard pushDev else {
            cancelLocked()
            return
        }
        let quietOn = d.object(forKey: "push_quiet") as? Bool ?? true
        let fireAt = Date().addingTimeInterval(delay)
        if quietOn && Watchdog.isQuietHours(fireAt) {
            cancelLocked()
            return
        }
        if !force && armed && currentDelay == delay && Date().timeIntervalSince(lastScheduledAt) < Self.renewIntervalSec {
            return
        }

        generation += 1
        let myGen = generation
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        let req = UNNotificationRequest(
            identifier: Self.identifier,
            content: c,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        )
        // 使用同一 identifier 原地替换，不先 remove 再 add，避免保护空窗
        UNUserNotificationCenter.current().add(req) { [weak self] err in
            guard let self else { return }
            self.q.async {
                guard myGen == self.generation else { return }
                if let err {
                    log("⚠️ 调度失联哨兵失败：\(err.localizedDescription)")
                    self.armed = false
                } else {
                    self.armed = true
                    self.currentDelay = delay
                    self.lastScheduledAt = Date()
                }
            }
        }
    }
}

/// 设备有没有问题（有问题才告诉用户；离线推送统一交由 DeadmanMonitor 负责，不重复发）。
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

    /// 夜间静默窗口统一为 23:00–07:30（与 M1 Bark 静默窗对齐；nonisolated 供后台队列同步调用）
    nonisolated static func isQuietHours(_ date: Date = Date()) -> Bool {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let mins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        return mins >= 23 * 60 || mins < 7 * 60 + 30
    }

    nonisolated static var night: Bool { isQuietHours() }

    func check() {
        guard !Config.demo else { problems = []; return }
        var out: [DeviceProblem] = []
        let morning = Calendar.current.date(bySettingHour: 7, minute: 30, second: 0, of: Date()) ?? Date()
        if !pendant.wantsActiveRecording || pendant.link == .connected || Watchdog.night {
            offSince = nil
        } else if offSince == nil {
            offSince = min(Date(), max(pendant.lastSeen ?? Date(), morning))
        }
        if let s = offSince, !Watchdog.night, pendant.link != .unsupported {
            let m = Int(Date().timeIntervalSince(s) / 60)
            if m >= 5 {
                let why = pendant.link == .bluetoothOff ? String(localized: "手机蓝牙关着。") : pendant.link == .denied ? String(localized: "没有蓝牙权限。") : String(localized: "开关开着吗？放到离手机 3 米内。")
                out.append(.init(id: "offline", level: .red, title: m < 60 ? String(localized: "吊坠 \(m) 分钟没连上") : String(localized: "吊坠 \(m / 60) 小时没连上"), detail: String(localized: "这段没录上。") + why, tile: String(localized: "没连上")))
            }
        }
        if let se = store.storageError {
            out.append(.init(id: "storage", level: .red, title: String(localized: "手机音频写盘异常"), detail: se, tile: String(localized: "写盘异常")))
        } else if store.failedChunks > 0 {
            out.append(.init(id: "storage", level: .amber, title: String(localized: "有 \(store.failedChunks) 个异常音频包已隔离"), detail: String(localized: "文件已安全保留在手机本地，未删除。"), tile: String(localized: "已隔离")))
        }
        let stale = store.lastUpload.map { Date().timeIntervalSince($0) > 3600 } ?? true
        if store.pendingMs >= 30 * 60_000 && stale {
            out.append(.init(id: "upload", level: .red, title: String(localized: "\(dur(store.pendingMs)) 声音还在手机里"), detail: String(localized: "家里的电脑一直连不上。声音都存在手机里，不会丢，连上后自动传。"), tile: String(localized: "没传完")))
        }
        if pendant.link == .connected, !pendant.charging, !pendant.batteryBouncing, let b = pendant.battery, b < 20 {
            out.append(.init(id: "battery", level: .amber, title: String(localized: "电量 \(b)%，今晚记得充电"), detail: String(localized: "约还能录 \(max(1, b * 39 / 100)) 小时。"), tile: "\(b)%"))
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

        // 离线推送统一交由 DeadmanMonitor 处理，避免 5 分钟 + 15 分钟重复弹窗；此处仅推送存储/长时间未传告警（使用按日独立去重键）
        let pushDev = UserDefaults.standard.object(forKey: "push_dev") as? Bool ?? true
        let todayKey = AppModel.key(Date())
        for p in out where p.level == .red && pushDev && p.id != "offline" {
            Notifier.shared.sendCritical(id: "dev-\(p.id)", title: p.title, body: p.detail, once: "dev-\(p.id)-\(todayKey)")
        }
        for id in ["upload", "storage"] where !out.contains(where: { $0.id == id }) {
            Notifier.shared.clear("dev-\(id)")
        }
        Task { await Cards.watch() }
        if (22..<23).contains(h), context.healthAsked, !UserDefaults.standard.bool(forKey: "hrOff"), UserDefaults.standard.object(forKey: "push_watch") as? Bool ?? true,
           context.heartAt.map({ Date().timeIntervalSince($0) > 45 * 60 }) ?? true {
            Notifier.shared.send(id: "watch-night", title: String(localized: "睡觉戴上手表"), body: String(localized: "明早能看到几点睡着、睡了多久。不戴也会按手机推算，只是粗一点。"), once: "watch-night-\(todayKey)")
        }
    }
}

/// 本地通知（不走苹果远程推送）。夜间 23:00–07:30 静音；普通卡片每日上限 3 条；关键设备/批次同步通知豁免卡片上限。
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

    /// 普通通知（遵守夜间静音与每日 3 条上限）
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

    /// 关键设备/批次清空通知（豁免每日 3 条普通卡片上限，仍遵守夜间静音与设备开关；P1-10：先判静默再记去重键）
    func sendCritical(id: String, title: String, body: String, once: String? = nil) {
        guard d.object(forKey: "push_dev") as? Bool ?? true else { return }
        guard d.object(forKey: "push_quiet") as? Bool == false || !Watchdog.night else { return }
        if let once {
            let key = "notified." + once
            guard !d.bool(forKey: key) else { return }
            d.set(true, forKey: key)
        }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
        log("关键通知：\(title)")
    }

    /// 设置 → 通知 →「发一条试试」：不算进每天 3 条，夜里也发。
    func test() {
        ask()
        let c = UNMutableNotificationContent()
        c.title = String(localized: "Molo 的通知是通的"); c.body = String(localized: "要紧的卡片和吊坠的红色问题会这样推给你。"); c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "test", content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)))
    }

    func clear(_ id: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }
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
            Tile(id: "upload", icon: "iphone", name: String(localized: "手机传输队列"), value: store.pendingMs > 0 ? String(localized: "\(dur(store.pendingMs)) 没传") : String(localized: "都传了"), problem: p["storage"]?.title ?? p["upload"]?.title, open: "transfer"),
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
                    MoloSyncOverviewCard()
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
