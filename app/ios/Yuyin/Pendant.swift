import CoreBluetooth
import Foundation

/// 和吊坠的蓝牙连接。吊坠的固件是 Omi DevKit 1 的 Friend 1.0.4：
/// 订阅声音特征它就开麦克风、灯变蓝；取消订阅它就停、灯变红。
final class Pendant: NSObject, ObservableObject {
    enum Link { case off, bluetoothOff, denied, unsupported, scanning, connecting, connected }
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

    /// 附近扫到的吊坠（还没绑定时给用户挑）。owned = 已经绑定了某台手机；secure = 余音固件（加密），false = 旧的 Friend 固件
    struct Nearby: Identifiable, Equatable { let id: UUID; var name: String; var rssi: Int; var owned: Bool; var secure: Bool }
    /// 余音固件广播里的厂商数据：FF FF 59 [版本<<4 | 已绑定] [地址后 3 字节]
    static func parseAdv(_ d: Data?) -> (owned: Bool, tail: String)? {
        guard let d, d.count >= 4, d[d.startIndex] == 0xFF, d[d.startIndex + 1] == 0xFF, d[d.startIndex + 2] == 0x59 else { return nil }
        let b = [UInt8](d)
        return (b[3] & 1 == 1, b.dropFirst(4).map { String(format: "%02X", $0) }.joined())
    }

    @Published var link: Link = .off
    @Published var battery: Int?              // 显示用的电量（平滑过；充电时是估计的真实电量）。原始读数在 rawBattery
    @Published var rawBattery: Int?
    @Published var charging = false           // 0.12.2：读数在涨 = 在充电（固件不告诉我们插没插 USB）
    @Published var chargeFull = false
    @Published var chargeLeft: Int?           // 还要几分钟充满
    @Published var batteryBouncing = false    // 读数来回跳：电池没接上（充电时开关没开）
    private var gauge = BatteryGauge.load()
    @Published var rssi: Int?
    @Published var since: Date?
    @Published var paused = false
    @Published var name = "Friend"
    @Published var drops = 0
    @Published var events: [Event] = []
    /// 绑定的是哪一个吊坠（系统给的蓝牙标识，同一台手机上不变）。没绑定时不自动连，等用户在「附近的吊坠」里点
    @Published var boundID: UUID? = UserDefaults.standard.string(forKey: "pendantID").flatMap(UUID.init)
    @Published var nearby: [Nearby] = []
    @Published var fw: String?
    @Published var secure: Bool?               // 连着的这个是不是余音加密固件
    @Published var problem: String?            // 配对出问题时给用户的一句话
    /// 0.11：上次连着是什么时候、那时电量多少（断开后设备页照样能说「上次 62% · 12 分钟前断开」）。存在手机里，重开 App 也在。
    @Published var lastSeen: Date? = UserDefaults.standard.object(forKey: "pendantSeen") as? Date
    @Published var lastBattery: Int? = UserDefaults.standard.object(forKey: "pendantBattery") as? Int
    /// 0.12.1：诊断记录（连上 / 断开带原因和断开前的信号 / 暂停 / 每次电量 / 每分钟信号）交给 ContextCollector 传回家，用来查焊点和续航
    var onDiag: (([String: Any]) -> Void)?
    private var lastDiagBat: Int?, lastDiagRssi = Date.distantPast

    private let store: ChunkStore
    private let q = DispatchQueue(label: "yuyin.ble")
    private var timeouts: [Date] = []                   // 最近几次「连上又超时掉了」（0.16.2）
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var audio: CBCharacteristic?, batt: CBCharacteristic?, ctrl: CBCharacteristic?
    private var want = true, isPaused = false, yielding = false
    private var refused = 0, prevID: UUID?, dropped: UUID?     // 0.18：吊坠不认这台手机时别循环重连，换回原来那个
    private var poll: Timer?

    init(store: ChunkStore) {
        self.store = store
        super.init()
        if Config.demo {                                   // 模拟器里没有蓝牙，演示用
            link = .connected; battery = Config.arg("-demobat").map { Int($0) } ?? 77; rssi = -54; since = Date().addingTimeInterval(-8040)     // -demobat 1：看快没电时的样子
            return
        }
        if let b = Config.arg("-chargefrom"), let at = Config.arg("-chargeat") { gauge.seedCharging(base: Int(b), at: at); gauge.save() }     // 调试：已经在充电了
        if let v = Config.arg("-batteryshown") { gauge.seedUnplugged(Int(v), at: Config.arg("-unplugat") ?? Date().timeIntervalSince1970); gauge.save() }   // 调试：刚拔掉，现在是多少
        applyGauge()
        let a = ProcessInfo.processInfo.arguments            // 截图、调试用：-link off|scanning|bluetoothOff [-seen 分钟前] [-lastbat 62]
        if let i = a.firstIndex(of: "-link"), i + 1 < a.count {
            link = ["off": .off, "scanning": .scanning, "bluetoothOff": .bluetoothOff, "denied": .denied][a[i + 1]] ?? .off
            if let m = Config.arg("-seen") { lastSeen = Date().addingTimeInterval(-m * 60) }
            if let b = Config.arg("-lastbat") { lastBattery = Int(b) }
            return
        }
        central = CBCentralManager(delegate: self, queue: q, options: [CBCentralManagerOptionRestoreIdentifierKey: "yuyin.central"])
        poll = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] t in
            guard let self else { return }
            self.q.async {
                guard let p = self.peripheral, p.state == .connected else { return }
                p.readRSSI()
                if Int(t.fireDate.timeIntervalSince1970) % 60 < 5, let b = self.batt { p.readValue(for: b) }
            }
        }
    }

    func connect() { want = true; q.async { self.search() } }

    func disconnect() {
        want = false
        q.async {
            self.central?.stopScan()
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
            self.set(.off)
        }
    }

    /// 固件升级要用这条蓝牙：先放下，不再自动重连；升级完（或没成）再 connect()
    func yieldForUpdate() {
        want = false
        q.async {
            self.central?.stopScan()
            if let p = self.peripheral { self.yielding = p.state != .disconnected; self.central.cancelPeripheralConnection(p) }
            self.set(.off)
            self.note(String(localized: "开始升级固件，先放下连接"), bad: false)
        }
    }

    /// 暂停 = 取消订阅，吊坠的麦克风就关了。
    func setPaused(_ on: Bool) {
        q.async {
            self.isPaused = on
            if let p = self.peripheral, let a = self.audio { p.setNotifyValue(!on, for: a) }
            if on { self.store.endStream() }
            DispatchQueue.main.async { self.paused = on; self.note(on ? String(localized: "暂停了") : String(localized: "继续听"), bad: false) }
            self.onDiag?(["ev": on ? "pause" : "resume"])
        }
    }

    private func set(_ l: Link) {
        log("蓝牙状态 → \(l)")
        DispatchQueue.main.async {
            if self.link == .connected || l == .connected { self.seen() }
            self.link = l
            if l != .connected { self.since = nil; self.rssi = nil }
        }
    }
    /// 把电量的判断交给界面：充电中用估计值，平时用平滑后的值
    private func applyGauge() {
        let g = gauge
        let b = g.charging ? g.estimate : g.shown
        if battery != b { battery = b }
        if charging != g.charging { charging = g.charging }
        if chargeFull != g.full { chargeFull = g.full }
        if chargeLeft != g.minutesToFull { chargeLeft = g.minutesToFull }
        if batteryBouncing != g.bouncing { batteryBouncing = g.bouncing }
    }

    /// 记下「这时候还连着」：连上、断开、每次读电量时
    private func seen() {
        lastSeen = Date(); UserDefaults.standard.set(lastSeen, forKey: "pendantSeen")
        if let b = battery { lastBattery = b; UserDefaults.standard.set(b, forKey: "pendantBattery") }
    }
    private func note(_ text: String, bad: Bool) {
        log((bad ? "⚠️ " : "") + text)
        DispatchQueue.main.async { self.events.insert(Event(at: Date(), text: text, bad: bad), at: 0); if self.events.count > 60 { self.events.removeLast() } }
    }

    private func search() {
        guard let central, central.state == .poweredOn, want else { return }
        if boundID == nil, let p = peripheral {            // 0.13 以前的版本没存绑定：系统恢复回来的那个就是用户的吊坠
            bindLocal(p.identifier)
        }
        if let id = boundID, let p = peripheral?.identifier == id ? peripheral : central.retrievePeripherals(withIdentifiers: [id]).first {
            peripheral = p; p.delegate = self
            if p.state == .connected { centralManager(central, didConnect: p); return }
            set(.scanning); central.connect(p)             // 记得这个吊坠：系统会一直等它出现，回到附近自动连上
            // 同时扫一下附近：绑定的那个不在时，「蓝牙连接」页能列出别的吊坠让用户换
            central.scanForPeripherals(withServices: [Self.audioService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            return
        }
        set(.scanning)                                     // 没绑定：扫附近的吊坠，列出来让用户挑
        central.scanForPeripherals(withServices: [Self.audioService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    private func bindLocal(_ id: UUID?) {
        UserDefaults.standard.set(id?.uuidString, forKey: "pendantID")
        DispatchQueue.main.async { self.boundID = id; if id != nil { self.nearby = [] } }
        boundID = id
    }

    /// 用户在「附近的吊坠」里点了一个：记住它并连上。第一次连余音固件时 iPhone 会弹「蓝牙配对请求」，点「配对」
    func bind(_ id: UUID) {
        want = true
        q.async {
            if let old = self.peripheral, old.identifier != id {   // 换吊坠：先放下原来那个（不管连没连上）
                self.central?.cancelPeripheralConnection(old)
                self.peripheral = nil; self.audio = nil; self.batt = nil; self.ctrl = nil
                DispatchQueue.main.async { self.fw = nil; self.secure = nil }
            }
            if self.boundID != id { self.prevID = self.boundID }
            self.refused = 0; self.dropped = nil
            self.bindLocal(id)
            self.central?.stopScan()
            DispatchQueue.main.async { self.problem = nil }
            self.note(String(localized: "添加吊坠，等你在弹窗里点「配对」"), bad: false)
            self.search()
        }
    }

    /// 解除绑定：让吊坠忘掉这台手机（它就重新可以被别人添加），手机也忘掉它
    func unbind() {
        q.async {
            if let p = self.peripheral, p.state == .connected, let c = self.ctrl {
                p.writeValue(Data([0x01]), for: c, type: .withResponse)
            }
            self.q.asyncAfter(deadline: .now() + 1.0) {
                if let p = self.peripheral { self.central?.cancelPeripheralConnection(p) }
                self.peripheral = nil; self.audio = nil; self.batt = nil; self.ctrl = nil
                self.bindLocal(nil)
                DispatchQueue.main.async { self.fw = nil; self.secure = nil; self.name = "—" }
                self.note(String(localized: "解除了绑定。要再添加同一个吊坠，先到 iPhone 设置 → 蓝牙 里忽略它"), bad: false)
                self.want = true
                self.search()
            }
        }
    }
}

extension Pendant: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        log("手机蓝牙 state=\(c.state.rawValue)")
        switch c.state {
        case .poweredOn: search()
        case .poweredOff: set(.bluetoothOff)
        case .unauthorized: set(.denied)
        case .unsupported: set(.unsupported)
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for p in ps {
            if boundID == nil || p.identifier == boundID { if peripheral == nil { peripheral = p; p.delegate = self } }
            else { log("系统恢复了不是绑定的吊坠，放掉：\(p.identifier)"); c.cancelPeripheralConnection(p) }   // 换过吊坠：旧的那个别再占着
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let adv = Self.parseAdv(advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
        let nm = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? (adv.map { "Yuyin-" + $0.tail.suffix(4) } ?? "Friend")
        if let id = boundID, p.identifier == id {          // 绑定的那个出现了（retrieve 没拿到时走这里）
            log("扫到绑定的吊坠 \(nm)")
            c.stopScan()
            peripheral = p; p.delegate = self
            DispatchQueue.main.async { self.name = nm; self.rssi = rssi.intValue }
            set(.connecting); c.connect(p)
            return
        }
        guard rssi.intValue < 0 else { return }
        if boundID == nil, adv == nil, lastSeen != nil, rssi.intValue > -70 {   // 升级前用过的旧固件吊坠：照旧自动连上并记住
            bindLocal(p.identifier); c.stopScan(); peripheral = p; p.delegate = self
            DispatchQueue.main.async { self.name = nm }
            set(.connecting); c.connect(p)
            return
        }
        let n = Nearby(id: p.identifier, name: nm, rssi: rssi.intValue, owned: adv?.owned ?? false, secure: adv != nil)
        DispatchQueue.main.async {
            if let i = self.nearby.firstIndex(where: { $0.id == n.id }) { if self.nearby[i] != n { self.nearby[i] = n } }
            else { log("附近有吊坠 \(nm) \(n.secure ? (n.owned ? "已绑定别人" : "可以添加") : "旧固件") rssi=\(rssi)"); self.nearby.append(n) }
        }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        if let id = boundID, p.identifier != id {           // 连上的不是绑定的那个（换吊坠前留下的连接）：马上放掉，别占着它
            log("连上的不是绑定的吊坠，断开：\(p.identifier)")
            c.cancelPeripheralConnection(p)
            return
        }
        c.stopScan()
        let pid = p.identifier.uuidString
        DispatchQueue.main.async {                           // 换了吊坠：电量记录从头算（12-02 用户：换成新吊坠后显示「充电中」，其实是上一个在充）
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
        guard p.identifier == boundID else { return }
        note(String(localized: "没连上，再试：\(error?.localizedDescription ?? "")"), bad: true)
        if want { set(.scanning); c.connect(p) }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if p.identifier == dropped { dropped = nil; log("放下的吊坠断开了：\(p.identifier)"); return }
        guard p.identifier == boundID || boundID == nil else { log("换掉的吊坠断开了：\(p.identifier)"); return }
        log("断开原因：\(error?.localizedDescription ?? "无")")
        if let e = error as? CBError, e.code == .peerRemovedPairingInformation || e.code == .encryptionTimedOut {
            let n = p.name ?? String(localized: "这个吊坠")
            DispatchQueue.main.async { self.problem = String(localized: "\(n) 那边已经解绑（或重刷过固件）。到 iPhone 设置 → 蓝牙 → \(n) 旁的 ⓘ → 忽略此设备，再回来连。") }
        }
        let ns = error as NSError?
        var d: [String: Any] = ["ev": "down", "err": ns?.code ?? 0, "msg": ns?.localizedDescription ?? "", "manual": !want]
        if let r = rssi { d["rssi"] = r }                    // 断开前最后一次的信号：很弱 = 走远了；很强却断了 = 吊坠自己掉电重启（焊点）
        if let b = battery { d["bat"] = b }
        onDiag?(d)
        store.endStream()
        audio = nil; batt = nil; ctrl = nil
        if want {
            DispatchQueue.main.async { self.drops += 1 }
            // 0.16.2（12-07）：吊坠没电后刚插上充电那几分钟，连上 20 秒就超时掉、马上又连上又掉（信号 -90），用户手动断开再连才好。
            // 3 分钟里超时掉了 3 次：照手动那样做——放掉这条连接，停 3 秒，重新扫一遍，扫到了再连
            if (error as? CBError)?.code == .connectionTimeout {
                timeouts = timeouts.filter { Date().timeIntervalSince($0) < 180 } + [Date()]
            }
            if timeouts.count >= 3 {
                timeouts = []
                note(String(localized: "连上又掉了 3 次（信号弱，或吊坠刚开机），停 3 秒重新找一遍"), bad: true)
                onDiag?(["ev": "reset"])
                set(.scanning)
                c.cancelPeripheralConnection(p)
                q.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.want else { return }
                    c.stopScan()
                    c.scanForPeripherals(withServices: [Self.audioService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])   // 扫到绑定的那个就连（didDiscover）
                    self.q.asyncAfter(deadline: .now() + 12) {          // 12 秒还没扫到（广播没带服务号）：照常按记住的那个直接连
                        if self.want, self.peripheral?.state != .connected, self.peripheral?.state != .connecting { self.search() }
                    }
                }
                return
            }
            note(String(localized: "断开了，在等它回来"), bad: true)
            set(.scanning)
            c.connect(p)
        } else {
            if yielding { yielding = false } else { note(String(localized: "你手动断开了"), bad: true) }   // 升级固件时是我们自己放下的，那边已经记过了
            set(.off)
        }
    }
}

extension Pendant: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        log("服务：\((p.services ?? []).map { $0.uuid.uuidString }) err=\(error?.localizedDescription ?? "无")")
        for s in p.services ?? [] { p.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        log("特征 \(s.uuid.uuidString)：\((s.characteristics ?? []).map { $0.uuid.uuidString })")
        for ch in s.characteristics ?? [] {
            if ch.uuid == Self.audioData { audio = ch; if !isPaused { p.setNotifyValue(true, for: ch) } }
            if ch.uuid == Self.ctrlChar { ctrl = ch; DispatchQueue.main.async { self.secure = true } }
            if ch.uuid == Self.fwRevision { p.readValue(for: ch) }
            if ch.uuid == Self.batteryLevel {
                batt = ch; p.readValue(for: ch)
                if ch.properties.contains(.notify) { p.setNotifyValue(true, for: ch) }
            }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let v = ch.value else { return }
        if ch.uuid == Self.audioData { store.ingest(v) }
        else if ch.uuid == Self.fwRevision {
            let s = String(decoding: v, as: UTF8.self)
            DispatchQueue.main.async { self.fw = s; if !s.contains("yy") { self.secure = false } }
        }
        else if ch.uuid == Self.batteryLevel, let b = v.first {
            DispatchQueue.main.async { self.rawBattery = Int(b); self.gauge.add(Int(b)); self.gauge.save(); self.applyGauge(); self.seen() }
            if Int(b) != lastDiagBat { lastDiagBat = Int(b); onDiag?(["ev": "bat", "bat": Int(b)]) }       // 固件每 15 秒算一次，变了才记
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        log("订阅 \(ch.uuid.uuidString) = \(ch.isNotifying) err=\(error?.localizedDescription ?? "无")")
        if ch.uuid == Self.audioData {
            if let e = error as? CBATTError, e.code == .insufficientEncryption || e.code == .insufficientAuthentication {
                refused += 1
                if refused >= 2 { giveUp(p) } else {
                    DispatchQueue.main.async { self.problem = String(localized: "\(p.name ?? String(localized: "这个吊坠")) 没配上对：可能是没点「配对」，或者它已经绑定了别的手机（要先在那台手机的余音里解除绑定）。") }
                }
            } else if error == nil, ch.isNotifying {
                refused = 0; prevID = nil
                DispatchQueue.main.async { self.problem = nil }
            }
        }
    }

    /// 吊坠连着拒绝了这台手机两次（它认的是别的手机，或者一直没点「配对」）：不再连它。
    /// 以前会一直「连上了 / 断开了」每 5 秒循环。换回原来绑定的那个；没有就回到「附近的吊坠」让用户挑
    private func giveUp(_ p: CBPeripheral) {
        let n = p.name ?? String(localized: "这个吊坠"), back = prevID
        refused = 0; prevID = nil; dropped = p.identifier
        peripheral = nil; audio = nil; batt = nil; ctrl = nil
        store.endStream()
        bindLocal(back)
        central.cancelPeripheralConnection(p)
        DispatchQueue.main.async {
            self.fw = nil; self.secure = nil
            self.problem = back != nil
                ? String(localized: "\(n) 不认这台手机：它绑定的是别的手机（要先在那台手机的余音里解除绑定）。已换回你原来的吊坠。")
                : String(localized: "\(n) 不认这台手机：它绑定的是别的手机（要先在那台手机的余音里解除绑定），或者你没点「配对」。已停止连它。")
        }
        note(String(localized: "\(n) 不认这台手机，不再连它"), bad: true)
        search()
    }

    func peripheral(_ p: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        DispatchQueue.main.async {
            if self.rssi != RSSI.intValue { self.rssi = RSSI.intValue }          // 没变就不发通知，免得界面跟着重画
            if Date().timeIntervalSince(self.lastDiagRssi) > 60 { self.lastDiagRssi = Date(); self.onDiag?(["ev": "rssi", "rssi": RSSI.intValue]) }
            if Date().timeIntervalSince(self.lastSeen ?? .distantPast) > 30 { self.seen() }      // App 被系统收走时也知道大概几点还连着
        }
    }
}
