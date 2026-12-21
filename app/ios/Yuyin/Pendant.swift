import Combine
import CoreBluetooth
import Foundation
import UIKit

/// 和吊坠的蓝牙连接。支持 CoreBluetooth 后台状态恢复、持久化用户连接/暂停意图、零空窗后台重连与音频流健康对账。
final class Pendant: NSObject, ObservableObject {
    enum Link: String { case off, bluetoothOff, denied, unsupported, scanning, connecting, connected }
    struct Event: Identifiable { let id = UUID(); let at: Date; let text: String; let bad: Bool }

    static let audioService = CBUUID(string: "19B10000-E8F2-537E-4F6C-D104768A1214")
    static let audioData = CBUUID(string: "19B10001-E8F2-537E-4F6C-D104768A1214")
    static let batteryService = CBUUID(string: "180F")
    static let batteryLevel = CBUUID(string: "2A19")
    /// 余音固件（1.0.5-yy 起）：加密 + 一个吊坠只认一台手机；控制特征写 0x01 = 解绑
    static let ctrlService = CBUUID(string: "5975796E-0000-4000-8000-000000000000")
    static let ctrlChar = CBUUID(string: "5975796E-0001-4000-8000-000000000000")
    static let disService = CBUUID(string: "180A")
    static let fwRevision = CBUUID(string: "2A26")

    private static let desiredConnectionKey = "molo.pendant.desiredConnection"
    private static let desiredListeningKey = "molo.pendant.desiredListening"
    private static let userUnboundKey = "molo.pendant.userUnbound"

    struct Nearby: Identifiable, Equatable { let id: UUID; var name: String; var rssi: Int; var owned: Bool; var secure: Bool }
    static func parseAdv(_ d: Data?) -> (owned: Bool, tail: String)? {
        guard let d, d.count >= 4, d[d.startIndex] == 0xFF, d[d.startIndex + 1] == 0xFF, d[d.startIndex + 2] == 0x59 else { return nil }
        let b = [UInt8](d)
        return (b[3] & 1 == 1, b.dropFirst(4).map { String(format: "%02X", $0) }.joined())
    }

    @Published var link: Link = .off
    @Published var battery: Int?
    @Published var rawBattery: Int?
    @Published var charging = false
    @Published var chargeFull = false
    @Published var chargeLeft: Int?
    @Published var batteryBouncing = false
    private var gauge = BatteryGauge.load()
    @Published var rssi: Int?
    @Published var since: Date?
    @Published var paused = false
    @Published var name = "Friend"
    @Published var drops = 0
    @Published var events: [Event] = []
    @Published var boundID: UUID? = UserDefaults.standard.string(forKey: "pendantID").flatMap(UUID.init)
    @Published var nearby: [Nearby] = []
    @Published var fw: String?
    @Published var secure: Bool?
    @Published var problem: String?
    @Published var lastSeen: Date? = UserDefaults.standard.object(forKey: "pendantSeen") as? Date
    @Published var lastBattery: Int? = UserDefaults.standard.object(forKey: "pendantBattery") as? Int

    /// 诊断记录回调交给 ContextCollector
    var onDiag: (([String: Any]) -> Void)?
    /// 意外断连时回调（传递在 ChunkStore 串行队列内严格封尾并推进前的旧 streamGen，杜绝 P1-09 快速重连竞态）
    var onUnexpectedDisconnect: ((UInt64) -> Void)?
    /// 用户录音意图变化回调（true = 期望录音，false = 手动暂停/断开/解绑/升级）
    var onDesiredRecordingChanged: ((Bool) -> Void)?

    private var lastDiagBat: Int?, lastDiagRssi = Date.distantPast

    private let store: ChunkStore
    private let q = DispatchQueue(label: "yuyin.ble")
    private var started = false
    private var timeouts: [Date] = []
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var audio: CBCharacteristic?, batt: CBCharacteristic?, ctrl: CBCharacteristic?

    // 所有核心蓝牙状态统一在 q 上读写，并持久化用户连接/暂停意图
    private var boundIDInternal: UUID?
    private var bindGen: UInt64 = 0
    private var want: Bool
    private var isPaused: Bool
    private var yielding = false
    private var isForeground = true
    private var nearbyScanActive = false
    private var linkInternal: Link = .off
    private var batteryInternal: Int?
    private var rssiInternal: Int?
    private var lastSeenInternal: Date? = UserDefaults.standard.object(forKey: "pendantSeen") as? Date
    private var refused = 0, prevID: UUID?, dropped: UUID?

    // P0-06 + P1-08：分离「期望有音频起点」与「最近收到有效音频时间」，覆盖后台恢复已订阅却无流场景
    private var expectedAudioSince: Date?
    private var lastValidAudioAt: Date?
    private var lastRecoveryAttemptAt: Date?
    private var audioStallRecoveries = 0
    private var poll: DispatchSourceTimer?
    private var pollTick = 0

    // 线程安全不可变原子快照（供 ChunkStore 后台队列读取，绝不跨线程读 @Published）
    private let snapshotBox = Atomic<(recordingState: String, pendantLink: String, pendantBattery: Int?)>(("unknown", "off", nil))

    func syncSnapshot() -> (recordingState: String, pendantLink: String, pendantBattery: Int?) {
        snapshotBox.value
    }

    var wantsActiveRecording: Bool {
        let d = UserDefaults.standard
        let w = d.object(forKey: Self.desiredConnectionKey) as? Bool ?? true
        let l = d.object(forKey: Self.desiredListeningKey) as? Bool ?? true
        return w && l && boundID != nil
    }

    init(store: ChunkStore) {
        self.store = store
        let d = UserDefaults.standard
        let savedWant = d.object(forKey: Self.desiredConnectionKey) as? Bool ?? true
        let savedListening = d.object(forKey: Self.desiredListeningKey) as? Bool ?? true
        self.want = savedWant
        self.isPaused = !savedListening
        self.boundIDInternal = d.string(forKey: "pendantID").flatMap(UUID.init)
        super.init()
        self.paused = !savedListening

        if Config.demo {
            link = .connected; battery = Config.arg("-demobat").map { Int($0) } ?? 77; rssi = -54; since = Date().addingTimeInterval(-8040)
            snapshotBox.value = ("recording", "connected", battery)
            return
        }
        if let b = Config.arg("-chargefrom"), let at = Config.arg("-chargeat") { gauge.seedCharging(base: Int(b), at: at); gauge.save() }
        if let v = Config.arg("-batteryshown") { gauge.seedUnplugged(Int(v), at: Config.arg("-unplugat") ?? Date().timeIntervalSince1970); gauge.save() }
        applyGauge()
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-link"), i + 1 < a.count {
            link = ["off": .off, "scanning": .scanning, "bluetoothOff": .bluetoothOff, "denied": .denied][a[i + 1]] ?? .off
            if let m = Config.arg("-seen") { lastSeen = Date().addingTimeInterval(-m * 60) }
            if let b = Config.arg("-lastbat") { lastBattery = Int(b) }
            return
        }
        updateSnapshotLocked()
    }

    /// 在 AppModel 完成所有回调安装后再启动 CoreBluetooth 与健康轮询
    func start() {
        guard !Config.demo else { return }
        let a = ProcessInfo.processInfo.arguments
        if a.contains("-link") { return }
        q.async {
            guard !self.started else { return }
            self.started = true
            self.central = CBCentralManager(delegate: self, queue: self.q, options: [CBCentralManagerOptionRestoreIdentifierKey: "yuyin.central"])
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { [weak self] in self?.healthPollTick() }
            t.resume()
            self.poll = t
        }
    }

    private func updateSnapshotLocked() {
        let rec: String = {
            if !want || isPaused || yielding { return "paused" }
            guard linkInternal == .connected else { return "disconnected" }
            if let last = lastValidAudioAt, Date().timeIntervalSince(last) <= 60 {
                return "recording"
            }
            return "disconnected"
        }()
        snapshotBox.value = (rec, linkInternal.rawValue, batteryInternal)
    }

    private func persistIntentLocked() {
        let d = UserDefaults.standard
        d.set(want, forKey: Self.desiredConnectionKey)
        d.set(!isPaused, forKey: Self.desiredListeningKey)
        updateSnapshotLocked()
        let active = want && !isPaused && !yielding && boundIDInternal != nil
        let cb = onDesiredRecordingChanged
        DispatchQueue.main.async { cb?(active) }
    }

    func connect() {
        q.async {
            self.want = true
            self.yielding = false
            self.persistIntentLocked()
            self.reconcileConnection(reason: "manual_connect")
        }
    }

    func disconnect() {
        q.async {
            self.want = false
            self.expectedAudioSince = nil
            self.lastValidAudioAt = nil
            self.persistIntentLocked()
            self.central?.stopScan()
            if let p = self.peripheral { self.central?.cancelPeripheralConnection(p) }
            self.store.endStream()
            self.set(.off)
        }
    }

    func yieldForUpdate() {
        q.async {
            self.want = false
            self.yielding = true
            self.expectedAudioSince = nil
            self.lastValidAudioAt = nil
            self.persistIntentLocked()
            self.central?.stopScan()
            if let p = self.peripheral {
                self.central?.cancelPeripheralConnection(p)
            }
            self.store.endStream()
            self.set(.off)
            self.note(String(localized: "开始升级固件，先放下连接"), bad: false)
        }
    }

    func setPaused(_ on: Bool) {
        q.async {
            self.isPaused = on
            if on {
                self.expectedAudioSince = nil
                self.lastValidAudioAt = nil
            } else {
                self.audioStallRecoveries = 0
                if self.peripheral?.state == .connected { self.expectedAudioSince = Date() }
            }
            self.persistIntentLocked()
            if let p = self.peripheral, p.state == .connected, let a = self.audio {
                p.setNotifyValue(!on, for: a)
            }
            if on {
                self.store.endStream()
            } else {
                self.reconcileConnection(reason: "resume")
            }
            DispatchQueue.main.async {
                self.paused = on
                self.note(on ? String(localized: "暂停了") : String(localized: "继续听"), bad: false)
            }
            self.onDiag?(["ev": on ? "pause" : "resume"])
        }
    }

    /// P1-06：交由 reconcileConnection 统一决策扫描策略，绝不在关闭设置页时误杀降级重连扫描
    func setNearbyScanning(_ active: Bool) {
        q.async {
            self.nearbyScanActive = active
            self.reconcileConnection(reason: active ? "nearby_open" : "nearby_close")
        }
    }

    func onEnterForeground() {
        q.async {
            self.isForeground = true
            self.reconcileConnection(reason: "foreground")
        }
    }

    func onEnterBackground() {
        q.async {
            self.isForeground = false
            self.reconcileConnection(reason: "background")
        }
    }

    private func healthPollTick() {
        pollTick += 1
        guard let p = peripheral, p.state == .connected else { return }
        p.readRSSI()
        if pollTick % 12 == 0, let b = batt { p.readValue(for: b) }
        updateSnapshotLocked()

        // P0-06 + P1-08：把 45 秒无有效音频超时判断提升到特征分支之前，覆盖服务发现失败、isNotifying 持续 false、已订阅无流全场景
        if want && !isPaused && !yielding && p.identifier == boundIDInternal {
            if expectedAudioSince == nil { expectedAudioSince = Date() }
            if let ref = lastValidAudioAt ?? expectedAudioSince, Date().timeIntervalSince(ref) > 45 {
                if let lastRec = lastRecoveryAttemptAt, Date().timeIntervalSince(lastRec) < 20 { return }
                lastRecoveryAttemptAt = Date()
                store.endStream()
                if audioStallRecoveries < 2, let a = audio {
                    audioStallRecoveries += 1
                    expectedAudioSince = Date()
                    lastValidAudioAt = nil
                    log("⚠️ 吊坠已连接但超过 45 秒无有效音频帧，重新订阅修复（第 \(audioStallRecoveries) 次）")
                    p.setNotifyValue(false, for: a)
                    p.setNotifyValue(true, for: a)
                } else {
                    audioStallRecoveries = 0
                    expectedAudioSince = nil
                    lastValidAudioAt = nil
                    log("⚠️ 音频流持续停滞或无法订阅，触发重连修复")
                    onDiag?(["ev": "audio_stall_reconnect"])
                    central.cancelPeripheralConnection(p)
                }
                return
            }
            if audio == nil {
                reconcileConnection(reason: "missing_audio_char")
            } else if let a = audio, !a.isNotifying {
                log("⚠️ 检测到音频特征未订阅，自动恢复订阅")
                p.setNotifyValue(true, for: a)
            }
        }
    }

    private func set(_ l: Link) {
        if linkInternal == .connected || l == .connected {
            lastSeenInternal = Date()
        }
        if l != .connected { rssiInternal = nil }
        linkInternal = l
        updateSnapshotLocked()
        log("蓝牙状态 → \(l)")
        DispatchQueue.main.async {
            if self.link == .connected || l == .connected { self.seen() }
            self.link = l
            if l != .connected { self.since = nil; self.rssi = nil }
        }
    }

    private func applyGauge() {
        let g = gauge
        let b = g.charging ? g.estimate : g.shown
        if battery != b { battery = b }
        q.async { self.batteryInternal = b; self.updateSnapshotLocked() }
        if charging != g.charging { charging = g.charging }
        if chargeFull != g.full { chargeFull = g.full }
        if chargeLeft != g.minutesToFull { chargeLeft = g.minutesToFull }
        if batteryBouncing != g.bouncing { batteryBouncing = g.bouncing }
    }

    private func seen() {
        lastSeen = Date(); UserDefaults.standard.set(lastSeen, forKey: "pendantSeen")
        if let b = battery { lastBattery = b; UserDefaults.standard.set(b, forKey: "pendantBattery") }
    }

    private func note(_ text: String, bad: Bool) {
        log((bad ? "⚠️ " : "") + text)
        DispatchQueue.main.async {
            self.events.insert(Event(at: Date(), text: text, bad: bad), at: 0)
            if self.events.count > 60 { self.events.removeLast() }
        }
    }

    /// 统一状态对账：willRestoreState / poweredOn / didConnect / didModifyServices / foreground / background / sheet_close
    private func reconcileConnection(reason: String) {
        guard let central, central.state == .poweredOn else { return }
        guard want, !yielding else {
            central.stopScan()
            return
        }

        let wantBrowseScan = isForeground && nearbyScanActive

        if let id = boundIDInternal {
            let p: CBPeripheral? = (peripheral?.identifier == id ? peripheral : nil)
                ?? central.retrievePeripherals(withIdentifiers: [id]).first
            if let p {
                peripheral = p
                p.delegate = self
                switch p.state {
                case .connected:
                    central.stopScan()
                    if !isPaused && expectedAudioSince == nil {
                        expectedAudioSince = Date()
                    }
                    if linkInternal != .connected {
                        set(.connected)
                        DispatchQueue.main.async {
                            if self.since == nil { self.since = Date() }
                            if let n = p.name { self.name = n }
                        }
                    }
                    ensureServicesAndCharacteristics(p)
                case .connecting:
                    set(.connecting)
                    if wantBrowseScan {
                        central.scanForPeripherals(withServices: [Self.audioService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
                    } else {
                        central.stopScan()
                    }
                default:
                    set(.scanning)
                    central.connect(p, options: nil)
                    if wantBrowseScan {
                        central.scanForPeripherals(withServices: [Self.audioService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
                    } else {
                        central.stopScan()
                    }
                }
                return
            }
            // retrievePeripherals 未命中：用纯服务 UUID 扫描降级找回（始终保留，不受关闭设置页影响）
            set(.scanning)
            central.scanForPeripherals(
                withServices: [Self.audioService],
                options: wantBrowseScan ? [CBCentralManagerScanOptionAllowDuplicatesKey: true] : nil
            )
            return
        }

        // 未绑定任何吊坠：前台扫描供用户选择，后台停扫省电
        if isForeground {
            set(.scanning)
            central.scanForPeripherals(
                withServices: [Self.audioService],
                options: wantBrowseScan ? [CBCentralManagerScanOptionAllowDuplicatesKey: true] : nil
            )
        } else {
            central.stopScan()
            set(.off)
        }
    }

    private func ensureServicesAndCharacteristics(_ p: CBPeripheral) {
        let services = p.services ?? []
        let hasAudioSvc = services.contains { $0.uuid == Self.audioService }
        if !hasAudioSvc {
            p.discoverServices([Self.audioService, Self.batteryService, Self.ctrlService, Self.disService])
            return
        }
        for s in services {
            if let chs = s.characteristics, !chs.isEmpty {
                bindCharacteristics(p, chs)
            } else {
                p.discoverCharacteristics(nil, for: s)
            }
        }
    }

    private func bindCharacteristics(_ p: CBPeripheral, _ chs: [CBCharacteristic]) {
        for ch in chs {
            if ch.uuid == Self.audioData {
                audio = ch
                if !isPaused && want {
                    if expectedAudioSince == nil { expectedAudioSince = Date() }
                    if !ch.isNotifying {
                        p.setNotifyValue(true, for: ch)
                    }
                } else if isPaused && ch.isNotifying {
                    p.setNotifyValue(false, for: ch)
                }
            }
            if ch.uuid == Self.ctrlChar {
                ctrl = ch
                DispatchQueue.main.async { self.secure = true }
            }
            if ch.uuid == Self.fwRevision {
                p.readValue(for: ch)
            }
            if ch.uuid == Self.batteryLevel {
                batt = ch
                p.readValue(for: ch)
                if ch.properties.contains(.notify) && !ch.isNotifying {
                    p.setNotifyValue(true, for: ch)
                }
            }
        }
    }

    private func bindLocalLocked(_ id: UUID?, explicitUnbind: Bool = false) {
        bindGen &+= 1
        boundIDInternal = id
        let d = UserDefaults.standard
        d.set(id?.uuidString, forKey: "pendantID")
        if id != nil {
            d.set(false, forKey: Self.userUnboundKey)
        } else if explicitUnbind {
            d.set(true, forKey: Self.userUnboundKey)
        }
        DispatchQueue.main.async {
            self.boundID = id
            if id != nil { self.nearby = [] }
        }
        persistIntentLocked()
    }

    func bind(_ id: UUID) {
        q.async {
            self.want = true
            self.yielding = false
            if let old = self.peripheral, old.identifier != id {
                self.dropped = old.identifier
                self.central?.cancelPeripheralConnection(old)
                self.peripheral = nil; self.audio = nil; self.batt = nil; self.ctrl = nil
                self.expectedAudioSince = nil; self.lastValidAudioAt = nil
                DispatchQueue.main.async { self.fw = nil; self.secure = nil }
            }
            if self.boundIDInternal != id { self.prevID = self.boundIDInternal }
            self.refused = 0
            self.bindLocalLocked(id)
            self.central?.stopScan()
            DispatchQueue.main.async { self.problem = nil }
            self.note(String(localized: "添加吊坠，等你在弹窗里点「配对」"), bad: false)
            self.reconcileConnection(reason: "bind")
        }
    }

    /// P1-07：立即从连接状态移除旧 peripheral，仅由局部变量发送解绑指令并延迟断开，杜绝 1 秒内关闭设置页误重绑
    func unbind() {
        q.async {
            let oldP = self.peripheral
            let oldCtrl = self.ctrl
            let oldID = self.boundIDInternal ?? oldP?.identifier
            self.dropped = oldID
            self.peripheral = nil
            self.audio = nil
            self.batt = nil
            self.ctrl = nil
            self.expectedAudioSince = nil
            self.lastValidAudioAt = nil
            self.store.endStream()
            self.bindLocalLocked(nil, explicitUnbind: true)
            let myGen = self.bindGen
            if let p = oldP, p.state == .connected, let c = oldCtrl {
                p.writeValue(Data([0x01]), for: c, type: .withResponse)
            }
            self.q.asyncAfter(deadline: .now() + 1.0) {
                if let p = oldP { self.central?.cancelPeripheralConnection(p) }
                guard myGen == self.bindGen else { return }
                DispatchQueue.main.async { self.fw = nil; self.secure = nil; self.name = "—" }
                self.note(String(localized: "解除了绑定。要再添加同一个吊坠，先到 iPhone 设置 → 蓝牙 里忽略它"), bad: false)
                self.want = true
                self.persistIntentLocked()
                self.reconcileConnection(reason: "unbind")
            }
        }
    }
}

extension Pendant: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        log("手机蓝牙 state=\(c.state.rawValue)")
        switch c.state {
        case .poweredOn: reconcileConnection(reason: "poweredOn")
        case .poweredOff: set(.bluetoothOff)
        case .unauthorized: set(.denied)
        case .unsupported: set(.unsupported)
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        log("CoreBluetooth 状态恢复：\(ps.count) 个外设，want=\(want)，paused=\(isPaused)")
        for p in ps {
            if !want || yielding {
                c.cancelPeripheralConnection(p)
                continue
            }
            let userUnbound = UserDefaults.standard.bool(forKey: Self.userUnboundKey)
            if (boundIDInternal == nil && !userUnbound) || p.identifier == boundIDInternal {
                if boundIDInternal == nil {
                    // 仅兼容 0.13 以前从未手动解绑且未保存 pendantID 的升级恢复
                    bindLocalLocked(p.identifier)
                }
                if peripheral == nil {
                    peripheral = p
                    p.delegate = self
                }
            } else {
                log("系统恢复了不是绑定的吊坠，放掉：\(p.identifier)")
                c.cancelPeripheralConnection(p)
            }
        }
        if c.state == .poweredOn {
            reconcileConnection(reason: "willRestoreState")
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let adv = Self.parseAdv(advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
        let nm = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? (adv.map { "Yuyin-" + $0.tail.suffix(4) } ?? "Friend")
        if let id = boundIDInternal, p.identifier == id {
            log("扫到绑定的吊坠 \(nm)")
            c.stopScan()
            peripheral = p; p.delegate = self
            DispatchQueue.main.async { self.name = nm; self.rssi = rssi.intValue }
            set(.connecting); c.connect(p, options: nil)
            return
        }
        guard rssi.intValue < 0 else { return }
        let userUnbound = UserDefaults.standard.bool(forKey: Self.userUnboundKey)
        if boundIDInternal == nil, !userUnbound, adv == nil, lastSeenInternal != nil, rssi.intValue > -70, dropped != p.identifier {
            bindLocalLocked(p.identifier); c.stopScan(); peripheral = p; p.delegate = self
            DispatchQueue.main.async { self.name = nm }
            set(.connecting); c.connect(p, options: nil)
            return
        }
        let n = Nearby(id: p.identifier, name: nm, rssi: rssi.intValue, owned: adv?.owned ?? false, secure: adv != nil)
        DispatchQueue.main.async {
            if let i = self.nearby.firstIndex(where: { $0.id == n.id }) { if self.nearby[i] != n { self.nearby[i] = n } }
            else { log("附近有吊坠 \(nm) \(n.secure ? (n.owned ? "已绑定别人" : "可以添加") : "旧固件") rssi=\(rssi)"); self.nearby.append(n) }
        }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        // P1-07：未绑定任何吊坠（boundIDInternal == nil）或与当前绑定不符时，立即断开
        guard let id = boundIDInternal, p.identifier == id, want, !yielding else {
            log("连上的不是当前绑定的吊坠或已暂停，断开：\(p.identifier)")
            c.cancelPeripheralConnection(p)
            return
        }
        c.stopScan()
        peripheral = p
        p.delegate = self
        audioStallRecoveries = 0
        expectedAudioSince = isPaused ? nil : Date()
        lastValidAudioAt = nil
        let pid = p.identifier.uuidString
        DispatchQueue.main.async {
            if self.gauge.owner != pid {
                if self.gauge.owner != nil { log("换了吊坠，电量记录重来") }
                var g = BatteryGauge(); g.owner = pid; self.gauge = g; g.save()
                self.applyGauge(); self.lastBattery = nil
            }
        }
        onDiag?(["ev": "up"])
        set(.connected)
        DispatchQueue.main.async { self.since = Date() }
        note(String(localized: "连上了"), bad: false)
        DispatchQueue.main.async { if let n = p.name { self.name = n } }
        p.discoverServices([Self.audioService, Self.batteryService, Self.ctrlService, Self.disService])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard let id = boundIDInternal, p.identifier == id else { return }
        note(String(localized: "没连上，再试：\(error?.localizedDescription ?? "")"), bad: true)
        if want && !yielding && c.state == .poweredOn {
            set(.scanning)
            c.connect(p, options: nil)
        }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if p.identifier == dropped { dropped = nil; log("放下的吊坠断开了：\(p.identifier)"); return }
        // P1-07：严格要求已绑定且匹配当前 boundIDInternal，禁止解绑后迟到回调误重连旧设备
        guard let id = boundIDInternal, p.identifier == id else {
            log("非当前绑定吊坠断开，忽略：\(p.identifier)")
            return
        }
        log("断开原因：\(error?.localizedDescription ?? "无")")
        if let e = error as? CBError, e.code == .peerRemovedPairingInformation || e.code == .encryptionTimedOut {
            let n = p.name ?? String(localized: "这个吊坠")
            DispatchQueue.main.async { self.problem = String(localized: "\(n) 那边已经解绑（或重刷过固件）。到 iPhone 设置 → 蓝牙 → \(n) 旁的 ⓘ → 忽略此设备，再回来连。") }
        }
        let ns = error as NSError?
        var d: [String: Any] = ["ev": "down", "err": ns?.code ?? 0, "msg": ns?.localizedDescription ?? "", "manual": !want]
        if let r = rssiInternal { d["rssi"] = r }
        if let b = batteryInternal { d["bat"] = b }
        onDiag?(d)
        let notifyUnexpected = want && !yielding && !isPaused
        if notifyUnexpected {
            let cb = onUnexpectedDisconnect
            // P1-09：在 ChunkStore.q 内原子封尾旧流并递增 streamGen，彻底消除快速重连尾包误续期竞态
            store.endStreamAndAdvanceGen { oldGen in
                DispatchQueue.main.async { cb?(oldGen) }
            }
        } else {
            store.endStream()
        }
        audio = nil; batt = nil; ctrl = nil
        expectedAudioSince = nil
        lastValidAudioAt = nil

        if want && !yielding {
            DispatchQueue.main.async { self.drops += 1 }
            if (error as? CBError)?.code == .connectionTimeout {
                timeouts = timeouts.filter { Date().timeIntervalSince($0) < 180 } + [Date()]
                if timeouts.count >= 3 {
                    timeouts = []
                    onDiag?(["ev": "reset_direct_reconnect"])
                    note(String(localized: "连续超时 3 次，保持系统后台持续重连"), bad: true)
                }
            }
            note(String(localized: "断开了，在等它回来"), bad: true)
            set(.scanning)
            if c.state == .poweredOn && p.state == .disconnected {
                c.connect(p, options: nil)
            }
        } else {
            if yielding { yielding = false } else { note(String(localized: "你手动断开了"), bad: true) }
            set(.off)
        }
    }
}

extension Pendant: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard p.identifier == boundIDInternal else { return }
        log("吊坠服务发生变化，重新对账")
        audio = nil; batt = nil; ctrl = nil
        reconcileConnection(reason: "didModifyServices")
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p.identifier == boundIDInternal else { return }
        log("服务：\((p.services ?? []).map { $0.uuid.uuidString }) err=\(error?.localizedDescription ?? "无")")
        for s in p.services ?? [] { p.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p.identifier == boundIDInternal else { return }
        log("特征 \(s.uuid.uuidString)：\((s.characteristics ?? []).map { $0.uuid.uuidString })")
        bindCharacteristics(p, s.characteristics ?? [])
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard error == nil, p.identifier == boundIDInternal, let v = ch.value else { return }
        if ch.uuid == Self.audioData {
            // P1-08：仅有效音频包（长度 > 3 字节）才刷新健康时间戳，防止空包/异常短包掩盖停流
            guard want && !isPaused && !yielding, v.count > 3 else { return }
            let wasUnconfirmed = (lastValidAudioAt == nil)
            lastValidAudioAt = Date()
            audioStallRecoveries = 0
            if wasUnconfirmed { updateSnapshotLocked() }
            store.ingest(v)
        } else if ch.uuid == Self.fwRevision {
            let s = String(decoding: v, as: UTF8.self)
            DispatchQueue.main.async { self.fw = s; if !s.contains("yy") { self.secure = false } }
        } else if ch.uuid == Self.batteryLevel, let b = v.first {
            batteryInternal = Int(b)
            updateSnapshotLocked()
            DispatchQueue.main.async { self.rawBattery = Int(b); self.gauge.add(Int(b)); self.gauge.save(); self.applyGauge(); self.seen() }
            if Int(b) != lastDiagBat { lastDiagBat = Int(b); onDiag?(["ev": "bat", "bat": Int(b)]) }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard p.identifier == boundIDInternal else { return }
        log("订阅 \(ch.uuid.uuidString) = \(ch.isNotifying) err=\(error?.localizedDescription ?? "无")")
        if ch.uuid == Self.audioData {
            if let e = error as? CBATTError, e.code == .insufficientEncryption || e.code == .insufficientAuthentication {
                refused += 1
                if refused >= 2 { giveUp(p) } else {
                    DispatchQueue.main.async { self.problem = String(localized: "\(p.name ?? String(localized: "这个吊坠")) 没配上对：可能是没点「配对」，或者它已经绑定了别的手机（要先在那台手机的 Molo 里解除绑定）。") }
                }
            } else if error == nil, ch.isNotifying {
                refused = 0; prevID = nil
                expectedAudioSince = Date()
                DispatchQueue.main.async { self.problem = nil }
            }
        }
    }

    private func giveUp(_ p: CBPeripheral) {
        let n = p.name ?? String(localized: "这个吊坠"), back = prevID
        refused = 0; prevID = nil; dropped = p.identifier
        peripheral = nil; audio = nil; batt = nil; ctrl = nil
        expectedAudioSince = nil; lastValidAudioAt = nil
        store.endStream()
        bindLocalLocked(back)
        central.cancelPeripheralConnection(p)
        DispatchQueue.main.async {
            self.fw = nil; self.secure = nil
            self.problem = back != nil
                ? String(localized: "\(n) 不认这台手机：它绑定的是别的手机（要先在那台手机的 Molo 里解除绑定）。已换回你原来的吊坠。")
                : String(localized: "\(n) 不认这台手机：它绑定的是别的手机（要先在那台手机的 Molo 里解除绑定），或者你没点「配对」。已停止连它。")
        }
        note(String(localized: "\(n) 不认这台手机，不再连它"), bad: true)
        reconcileConnection(reason: "giveUp")
    }

    func peripheral(_ p: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, p.identifier == boundIDInternal else { return }
        rssiInternal = RSSI.intValue
        lastSeenInternal = Date()
        DispatchQueue.main.async {
            if self.rssi != RSSI.intValue { self.rssi = RSSI.intValue }
            if Date().timeIntervalSince(self.lastDiagRssi) > 60 { self.lastDiagRssi = Date(); self.onDiag?(["ev": "rssi", "rssi": RSSI.intValue]) }
            if Date().timeIntervalSince(self.lastSeen ?? .distantPast) > 30 { self.seen() }
        }
    }
}
