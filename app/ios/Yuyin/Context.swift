import AVFoundation
import Combine
import CoreLocation
import CoreMotion
import CryptoKit
import EventKit
import Foundation
import HealthKit
import Network
import NetworkExtension
import UIKit

/// 一条只进不出的小队列：一行一条 JSON，先写进手机里的文件，传到家里才删。轨迹和心率各用一条，各传各的。
final class SampleQueue {
    private let path: String, key: String, file: URL
    private let q: DispatchQueue
    private var rows: [String] = []
    private var busy = false, lastSend = Date.distantPast
    private var maxBatch = 500
    private var loadFailed = false
    var onCount: ((Int) -> Void)?

    /// path：家里的接口（/v1/track）；key：正文里那个数组叫什么（points）。
    init(name: String, path: String, key: String) {
        self.path = path; self.key = key
        q = DispatchQueue(label: "yuyin.queue." + name)
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("queue")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent(name + ".jsonl")
        reloadFromDiskLocked()
    }

    /// NEW-P1-03：区分文件不存在与暂时不可读取；加载失败期间禁止覆写旧文件，待恢复可读再合并加载
    @discardableResult
    private func reloadFromDiskLocked() -> Bool {
        do {
            let s = try String(contentsOf: file, encoding: .utf8)
            let loaded = s.split(separator: "\n").map(String.init)
            if rows.isEmpty { rows = loaded } else { rows = loaded + rows }
            loadFailed = false
            return true
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError {
            loadFailed = false
            return true
        } catch {
            loadFailed = true
            log("⚠️ 队列 \(path) 启动读盘失败（暂不覆写旧数据）：\(error.localizedDescription)")
            return false
        }
    }

    var count: Int { q.sync { rows.count } }

    /// 存进文件才返回 true（心率/运动书签只有写盘成功才允许前移，P1-15）。
    @discardableResult
    func add(_ lines: [String]) -> Bool {
        guard !lines.isEmpty else { return true }
        var persisted = false
        q.sync {
            if loadFailed && !reloadFromDiskLocked() { return }
            let data = Data((lines.joined(separator: "\n") + "\n").utf8)
            do {
                if FileManager.default.fileExists(atPath: file.path) {
                    let h = try FileHandle(forWritingTo: file)
                    defer { try? h.close() }
                    try h.seekToEnd()
                    try h.write(contentsOf: data)
                } else {
                    try data.write(to: file, options: .atomic)
                }
                rows.append(contentsOf: lines)
                persisted = true
            } catch {
                log("⚠️ 队列 \(self.path) 写盘失败（书签未前移）：\(error.localizedDescription)")
            }
        }
        guard persisted else { return false }
        publish()
        q.async {                                              // 攒够 40 条（离上次至少 15 秒，传不通时不会连着撞）或隔了一分钟
            let gap = Date().timeIntervalSince(self.lastSend)
            if (self.rows.count >= 40 && gap > 15) || gap > 60 { self.send() }
        }
        return true
    }

    func flush() { q.async { self.send() } }

    private func publish() { let n = count; DispatchQueue.main.async { self.onCount?(n) } }

    private func send() {
        if loadFailed && !reloadFromDiskLocked() { return }
        guard !busy, !rows.isEmpty, let route = uploadRoute.value, route.gen == uploadNetworkGen.value, !Config.token.isEmpty else { return }
        let n = min(rows.count, maxBatch)
        var r = URLRequest(url: route.base.appendingPathComponent(path))
        r.httpMethod = "POST"; r.timeoutInterval = 20
        r.allowsExpensiveNetworkAccess = route.allowsExpensive
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data("{\"device\":\"\(Config.deviceID)\",\"\(key)\":[\(rows[0..<n].joined(separator: ","))]}".utf8)
        guard route.gen == uploadNetworkGen.value else { return }
        busy = true; lastSend = Date()
        let myNetGen = route.gen
        URLSession.shared.dataTask(with: r) { _, resp, _ in
            self.q.async {
                self.busy = false
                guard myNetGen == uploadNetworkGen.value else { self.send(); return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 400 && n > 1 {
                    // P1-8：二分拆批定位损坏记录，绝不因单条坏数据整批丢弃 500 条轨迹
                    self.maxBatch = max(1, n / 2)
                    log("⚠️ \(self.path) 收到 400，拆批缩小至 \(self.maxBatch) 条定位异常记录")
                    self.send()
                    return
                }
                guard code == 200 || code == 400 else { return }
                if code == 400 { log("⚠️ \(self.path) 隔离丢弃 1 条格式错误记录") }
                else if self.maxBatch < 500 { self.maxBatch = min(500, self.maxBatch * 2) }
                self.rows.removeFirst(min(n, self.rows.count))
                do {
                    try Data((self.rows.isEmpty ? "" : self.rows.joined(separator: "\n") + "\n").utf8).write(to: self.file, options: .atomic)
                } catch {
                    log("⚠️ 持久化队列 \(self.path) 写盘失败：\(error.localizedDescription)")
                }
                let left = self.rows.count
                DispatchQueue.main.async { self.onCount?(left) }
                if left > 0 { self.send() }
            }
        }.resume()
    }
}

/// 离线重点标记持久化队列：出门无网时点击「标记这一刻」先落盘，回到家自动按原时间戳补传 /v1/marks。
final class MarkQueue {
    private let q = DispatchQueue(label: "yuyin.queue.marks")
    private let file: URL
    private let quarantineFile: URL
    private var timestamps: [Int] = []
    private var busy = false
    private var loadFailed = false

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("queue")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("marks.jsonl")
        quarantineFile = dir.appendingPathComponent("marks_quarantine.jsonl")
        reloadFromDiskLocked()
    }

    @discardableResult
    private func reloadFromDiskLocked() -> Bool {
        do {
            let s = try String(contentsOf: file, encoding: .utf8)
            let loaded = s.split(separator: "\n").compactMap { Int($0) }
            if timestamps.isEmpty { timestamps = loaded } else { timestamps = loaded + timestamps }
            loadFailed = false
            return true
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError {
            loadFailed = false
            return true
        } catch {
            loadFailed = true
            log("⚠️ 重点标记队列启动读盘失败（暂不覆写旧数据）：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func add(_ t: Int) -> Bool {
        var ok = false
        q.sync {
            if loadFailed && !reloadFromDiskLocked() { return }
            var next = self.timestamps
            next.append(t)
            let text = next.map(String.init).joined(separator: "\n") + "\n"
            do {
                try Data(text.utf8).write(to: self.file, options: .atomic)
                self.timestamps = next
                ok = true
            } catch {
                log("⚠️ 离线重点标记写盘失败：\(error.localizedDescription)")
            }
        }
        if ok { q.async { self.sendNext() } }
        return ok
    }

    func flush() { q.async { self.sendNext() } }

    private func saveLocked() {
        let text = timestamps.isEmpty ? "" : timestamps.map(String.init).joined(separator: "\n") + "\n"
        do {
            try Data(text.utf8).write(to: file, options: .atomic)
        } catch {
            log("⚠️ 保存重点标记队列失败：\(error.localizedDescription)")
        }
    }

    private func quarantineMarkLocked(_ t: Int) -> Bool {
        let line = Data("\(t)\n".utf8)
        do {
            if FileManager.default.fileExists(atPath: quarantineFile.path) {
                let h = try FileHandle(forWritingTo: quarantineFile)
                defer { try? h.close() }
                try h.seekToEnd()
                try h.write(contentsOf: line)
            } else {
                try line.write(to: quarantineFile, options: .atomic)
            }
            return true
        } catch {
            log("⚠️ 隔离 400 重点标记写盘失败：\(error.localizedDescription)")
            return false
        }
    }

    private func sendNext() {
        if loadFailed && !reloadFromDiskLocked() { return }
        guard !busy, let t = timestamps.first, let route = uploadRoute.value, route.gen == uploadNetworkGen.value, !Config.token.isEmpty else { return }
        var r = URLRequest(url: route.base.appendingPathComponent("v1/marks"))
        r.httpMethod = "POST"; r.timeoutInterval = 10
        r.allowsExpensiveNetworkAccess = route.allowsExpensive
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["device": Config.deviceID, "t": t])
        guard route.gen == uploadNetworkGen.value else { return }
        busy = true
        let myNetGen = route.gen
        URLSession.shared.dataTask(with: r) { data, resp, err in
            self.q.async {
                self.busy = false
                guard myNetGen == uploadNetworkGen.value else { self.sendNext(); return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let ackOK = err == nil && code == 200 && (json?["ok"] as? Bool) == true
                if !ackOK {
                    if code == 400 {
                        // P1-15：隔离写入 quarantine 文件成功后再移出主队列，绝不静默丢弃
                        guard self.quarantineMarkLocked(t) else { return }
                        log("⚠️ 重点标记 \(t) 收到 400，已隔离保留至 marks_quarantine.jsonl")
                    } else {
                        return
                    }
                }
                if !self.timestamps.isEmpty && self.timestamps[0] == t {
                    self.timestamps.removeFirst()
                    self.saveLocked()
                }
                if !self.timestamps.isEmpty { self.sendNext() }
            }
        }.resume()
    }
}

/// 两样和声音分开传的数据：手机走过的完整轨迹，和苹果健康里的全部心率样本。
final class ContextCollector: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var place: String?
    @Published var heart: Int?
    @Published var locationOn = false
    @Published var healthAsked = UserDefaults.standard.bool(forKey: "healthAsked")
    @Published var trackPending = 0           // 手机里还没传回家的轨迹点
    @Published var hrPending = 0
    @Published var moving = false             // 现在是不是在按「走动」的精度记
    @Published var motionPending = 0          // 手机里还没传回家的移动方式记录
    @Published var motionNow: String?         // 手机现在判断的：静止 / 走路 / 坐车…（首页、调试用）
    // 0.10：下一批数据（用户 12-01 定的「全接」）
    @Published var wifiNow: String?           // 现在连的 Wi-Fi 名字（没连是 nil）
    @Published var wifiBlocked = false        // 连着 Wi-Fi 却读不到名字（App 还没有「访问 Wi-Fi 信息」能力，或没给位置权限）
    @Published var connNow: String?           // 「AirPods Pro · 在充电」
    @Published var calToday: Int?             // 今天日历上几件事（没授权是 nil）
    @Published var latest: [String: Date] = [:]   // 每样手表数据最新一条的时间（数据来源页显示）
    @Published var extraPending = 0           // 手机里还没传回家的其他数据（手表的、Wi-Fi、日历）

    private let lm = CLLocationManager()
    private let health = HKHealthStore()
    private let geo = CLGeocoder()
    private let trackQ = SampleQueue(name: "track", path: "v1/track", key: "points")
    private let hrQ = SampleQueue(name: "hr", path: "v1/hr", key: "samples")
    private let motionQ = SampleQueue(name: "motion", path: "v1/motion", key: "events")
    private let healthQ = SampleQueue(name: "health", path: "v1/health", key: "samples")
    private let phoneQ = SampleQueue(name: "phone", path: "v1/phone", key: "events")
    private let calQ = SampleQueue(name: "cal", path: "v1/calendar", key: "snaps")
    private let markQ = MarkQueue()
    private let events = EKEventStore()
    private let path = NWPathMonitor()
    private var onWifi = false, calAt = Date.distantPast
    private let activity = CMMotionActivityManager()
    private let motionOps = OperationQueue()
    private var motionBusy = false
    private var timer: Timer?
    // 轨迹
    private var lastT = 0, anchor: CLLocation?, lastMove = Date()
    private var lastGeo = Date.distantPast, geoAt: CLLocation?
    // 心率
    @Published private(set) var heartAt: Date?
    private var fetching: Set<String> = []

    private var off: Bool { UserDefaults.standard.bool(forKey: "locOff") }
    /// 位置权限被用户拒了（设备页「权限被关」用）
    var locationDenied: Bool { let s = lm.authorizationStatus; return s == .denied || s == .restricted }
    private let locationStateBox = Atomic<String>("disabled")
    /// 供 /v1/molo/client_status 线程安全读取的精确位置状态枚举
    var locationState: String { locationStateBox.value }
    var trackPendingCount: Int { trackQ.count }
    @discardableResult func addMark(_ t: Int) -> Bool { markQ.add(t) }
    private var saver: Bool { UserDefaults.standard.object(forKey: "trackSaver") as? Bool ?? true }

    override init() {
        super.init()
        if Config.demo { place = L10n.zh ? "青枫苑" : "Maple Court"; heart = 72; return }
        trackQ.onCount = { [weak self] n in self?.trackPending = n }
        hrQ.onCount = { [weak self] n in self?.hrPending = n }
        motionQ.onCount = { [weak self] n in self?.motionPending = n }
        trackPending = trackQ.count; hrPending = hrQ.count; motionPending = motionQ.count
        for q in [healthQ, phoneQ, calQ] { q.onCount = { [weak self] _ in self?.countExtra() } }
        countExtra()
        for k in Self.healthKinds { if let t = UserDefaults.standard.object(forKey: "latest." + k) as? Double { latest[k] = Date(timeIntervalSince1970: t) } }
        path.pathUpdateHandler = { [weak self] p in
            DispatchQueue.main.async { self?.onWifi = p.usesInterfaceType(.wifi) && p.status == .satisfied; self?.pullWifi() }
        }
        path.start(queue: DispatchQueue(label: "yuyin.ctx.path"))
        UIDevice.current.isBatteryMonitoringEnabled = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.pullConn() }
        nc.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.pullConn() }
        nc.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in self?.pullCalendar(force: true) }
        motionOps.maxConcurrentOperationCount = 1
        lm.delegate = self
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in self?.pull() }
        refreshLocation()
        pull()
    }

    /// 把手机里攒着的轨迹、心率和离线重点标记现在就传。
    func flush() { for q in [trackQ, hrQ, motionQ, healthQ, phoneQ, calQ] { q.flush() }; markQ.flush() }
    private func countExtra() { let n = healthQ.count + phoneQ.count + calQ.count; DispatchQueue.main.async { self.extraPending = n } }

    /// 数据来源页的开关：UserDefaults 里 <key>Off = true 就是关了（loc / motion / hr / hrv / wifi / conn / cal / sleep / work / noise / temp / sun / spo2）。
    static func off(_ k: String) -> Bool { UserDefaults.standard.bool(forKey: k + "Off") }

    // MARK: 轨迹

    func askLocation() {
        switch lm.authorizationStatus {
        case .notDetermined: lm.requestWhenInUseAuthorization()
        case .authorizedWhenInUse: lm.requestAlwaysAuthorization()
        default: break
        }
        refreshLocation()
    }

    /// 权限或设置变了之后调：该记就开始记，关了就全停。
    func refreshLocation() {
        let s = lm.authorizationStatus
        let stateStr: String = {
            if off { return "disabled" }
            switch s {
            case .authorizedAlways: return "always"
            case .authorizedWhenInUse: return "whenInUse"
            case .denied, .restricted: return "denied"
            default: return "disabled"
            }
        }()
        locationStateBox.value = stateStr
        let ok = (s == .authorizedAlways || s == .authorizedWhenInUse) && !off
        DispatchQueue.main.async { self.locationOn = ok }
        guard ok else {
            lm.stopUpdatingLocation(); lm.stopMonitoringSignificantLocationChanges(); lm.stopMonitoringVisits()
            return
        }
        lm.allowsBackgroundLocationUpdates = true          // 锁屏、切到后台也接着记
        lm.pausesLocationUpdatesAutomatically = false      // 系统自动暂停后不一定能醒，自己管省电
        lm.activityType = .other
        setMoving(true)
        lm.startUpdatingLocation()
        lm.startMonitoringSignificantLocationChanges()     // App 被系统收走后，挪了地方会把它叫起来
        lm.startMonitoringVisits()
    }

    /// 走动时：最高精度，每挪 8 米记一个点。停了 3 分钟：降到百米精度（基本不开 GPS），挪出 30 米再切回来。
    private func setMoving(_ on: Bool) {
        lm.desiredAccuracy = on ? kCLLocationAccuracyBest : kCLLocationAccuracyHundredMeters
        lm.distanceFilter = on ? 8 : 30
        lastMove = Date()
        DispatchQueue.main.async { self.moving = on }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        refreshLocation()
        if m.authorizationStatus == .authorizedWhenInUse { m.requestAlwaysAuthorization() }
    }
    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}
    func locationManager(_ m: CLLocationManager, didVisit v: CLVisit) {
        name(CLLocation(latitude: v.coordinate.latitude, longitude: v.coordinate.longitude), force: true)
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations ls: [CLLocation]) {
        guard !off else { return }
        var lines: [String] = []
        for l in ls where l.horizontalAccuracy >= 0 && l.horizontalAccuracy <= 200 {
            let t = Int(l.timestamp.timeIntervalSince1970 * 1000)
            guard t > lastT, Date().timeIntervalSince(l.timestamp) < 600 else { continue }      // 重复的、系统缓存的老位置不要
            lastT = t
            lines.append(Self.line(l, t: t, name: nil))
            if anchor == nil || l.distance(from: anchor!) > max(25, l.horizontalAccuracy) {
                anchor = l; lastMove = Date()
                if !moving { setMoving(true) }
            }
        }
        trackQ.add(lines)
        if moving, saver, Date().timeIntervalSince(lastMove) > 180 { setMoving(false) }
        if let l = ls.last, l.horizontalAccuracy >= 0, l.horizontalAccuracy <= 100 { name(l, force: false) }
    }

    private static func line(_ l: CLLocation, t: Int, name: String?) -> String {
        var s = String(format: "{\"t\":%lld,\"lat\":%.6f,\"lon\":%.6f,\"hacc\":%.1f", t, l.coordinate.latitude, l.coordinate.longitude, l.horizontalAccuracy)
        if l.verticalAccuracy > 0 { s += String(format: ",\"alt\":%.1f,\"vacc\":%.1f", l.altitude, l.verticalAccuracy) }
        if l.speed >= 0 { s += String(format: ",\"speed\":%.2f", l.speed) }
        if l.course >= 0 { s += String(format: ",\"course\":%.0f", l.course) }
        if let name, let d = try? JSONEncoder().encode(name), let j = String(data: d, encoding: .utf8) { s += ",\"name\":" + j }
        return s + "}"
    }

    /// 查这个点叫什么地方（挪出 150 米或过了 10 分钟才查一次），查到了把带名字的同一个点再传一遍，家里会换掉没名字的那条。
    private func name(_ l: CLLocation, force: Bool) {
        guard !off, Date().timeIntervalSince(lastGeo) > 30 else { return }
        if !force, let g = geoAt, l.distance(from: g) < 150, Date().timeIntervalSince(lastGeo) < 600 { return }
        lastGeo = Date(); geoAt = l
        let t = max(lastT, Int(l.timestamp.timeIntervalSince1970 * 1000))
        geo.reverseGeocodeLocation(l, preferredLocale: Locale(identifier: "zh_CN")) { marks, _ in
            let m = marks?.first
            guard let name = m?.areasOfInterest?.first ?? m?.name ?? m?.thoroughfare ?? m?.subLocality else { return }
            DispatchQueue.main.async {
                self.place = name
                self.lastT = max(self.lastT, t)
                self.trackQ.add([Self.line(l, t: t, name: name)])
            }
        }
    }

    // MARK: 心率（来自苹果健康，一般是手表量的）

    func askHealth() {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        health.requestAuthorization(toShare: [], read: Self.healthTypes) { _, _ in
            DispatchQueue.main.async {
                self.healthAsked = true
                UserDefaults.standard.set(true, forKey: "healthAsked"); UserDefaults.standard.set(true, forKey: "healthAsked2")
                self.pull()
            }
        }
    }

    /// 0.10 起多读的几样（手表 S9 的睡眠、锻炼、环境噪音、手腕温度、日照、血氧）。老用户第一次打开新版时再问一次（只问没问过的那几样）。
    static let healthTypes: Set<HKObjectType> = [HKQuantityType(.heartRate), HKQuantityType(.heartRateVariabilitySDNN), HKCategoryType(.sleepAnalysis),
        HKObjectType.workoutType(), HKQuantityType(.environmentalAudioExposure), HKQuantityType(.appleSleepingWristTemperature),
        HKQuantityType(.timeInDaylight), HKQuantityType(.oxygenSaturation)]
    static let healthKinds = ["hr", "hrv", "sleep", "work", "noise", "temp", "sun", "spo2"]

    /// 第一次打开（或升级到 0.10）时按顺序问：健康 → 日历。通知由 Notifier 先问。
    func askNew() async {
        guard !Config.demo else { return }
        if HKHealthStore.isHealthDataAvailable(), !UserDefaults.standard.bool(forKey: "healthAsked2") {
            try? await health.requestAuthorization(toShare: [], read: Self.healthTypes)
            await MainActor.run { healthAsked = true; UserDefaults.standard.set(true, forKey: "healthAsked"); UserDefaults.standard.set(true, forKey: "healthAsked2"); pull() }
        }
        if !Self.off("cal"), EKEventStore.authorizationStatus(for: .event) == .notDetermined { await askCalendar() }
    }

    /// 每 2 分钟、回到前台、点心率那一格时调：把苹果健康里新出现的样本全取出来，顺手把队列里攒着的传走。
    func pull() {
        flush()
        pullMotion()
        pullWifi(); pullConn(); pullCalendar()
        if moving, saver, locationOn, Date().timeIntervalSince(lastMove) > 180 { setMoving(false) }      // 停下后不再来新的点，所以在这里看
        guard healthAsked, HKHealthStore.isHealthDataAvailable() else { return }
        if !Self.off("hr") { fetch("hr", .heartRate, HKUnit.count().unitDivided(by: .minute())) }
        if !Self.off("hrv") { fetch("hrv", .heartRateVariabilitySDNN, .secondUnit(with: .milli)) }
        if !Self.off("noise") { fetchSamples("noise", HKQuantityType(.environmentalAudioExposure), days: 7, line: Self.qline("noise", .decibelAWeightedSoundPressureLevel())) }
        if !Self.off("temp") { fetchSamples("temp", HKQuantityType(.appleSleepingWristTemperature), line: Self.qline("temp", .degreeCelsius())) }
        if !Self.off("sun") { fetchSamples("sun", HKQuantityType(.timeInDaylight), line: Self.qline("sun", .minute())) }
        if !Self.off("spo2") { fetchSamples("spo2", HKQuantityType(.oxygenSaturation), line: Self.qline("spo2", .percent(), scale: 100)) }
        if !Self.off("sleep") {
            fetchSamples("sleep", HKCategoryType(.sleepAnalysis)) { s in
                guard let c = s as? HKCategorySample else { return nil }
                return Self.hline("sleep", s, v: Double(c.value), extra: nil)
            }
        }
        if !Self.off("work") {
            fetchSamples("work", HKObjectType.workoutType(), days: 60) { s in
                guard let w = s as? HKWorkout else { return nil }
                var x: [String: Any] = ["name": Self.workoutName(w.workoutActivityType)]
                if let e = w.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity() { x["kcal"] = Int(e.doubleValue(for: .kilocalorie())) }
                if let d = w.totalDistance { x["km"] = (d.doubleValue(for: .meterUnit(with: .kilo)) * 100).rounded() / 100 }
                return Self.hline("workout", s, v: Double(w.workoutActivityType.rawValue), extra: x)
            }
        }
    }

    /// 用苹果健康的「书签」接着上次往后取，所以一条不漏、也不重复；第一次从 30 天前取起。手机锁着时读不到，解锁后会补上。
    private func fetch(_ kind: String, _ id: HKQuantityTypeIdentifier, _ unit: HKUnit) {
        guard !fetching.contains(kind) else { return }
        fetching.insert(kind)
        let key = "anchor." + kind
        let anchor = UserDefaults.standard.data(forKey: key).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0) }
        let pred = HKQuery.predicateForSamples(withStart: Date().addingTimeInterval(-30 * 86400), end: nil)
        let q = HKAnchoredObjectQuery(type: HKQuantityType(id), predicate: pred, anchor: anchor, limit: 1000) { _, samples, _, next, err in
            let list = samples as? [HKQuantitySample] ?? []
            let lines = list.map { s -> String in
                var o = String(format: "{\"kind\":\"%@\",\"t\":%lld,\"end\":%lld,\"v\":%.1f", kind, Int(s.startDate.timeIntervalSince1970 * 1000),
                               Int(s.endDate.timeIntervalSince1970 * 1000), s.quantity.doubleValue(for: unit))
                if let m = s.metadata?[HKMetadataKeyHeartRateMotionContext] as? NSNumber { o += ",\"motion\":\(m.intValue)" }
                if let d = try? JSONEncoder().encode(s.sourceRevision.source.name), let j = String(data: d, encoding: .utf8) { o += ",\"src\":" + j }
                return o + "}"
            }
            var pageSaved = false
            if err == nil, let next {
                if self.hrQ.add(lines), let d = try? NSKeyedArchiver.archivedData(withRootObject: next, requiringSecureCoding: true) {
                    UserDefaults.standard.set(d, forKey: key)
                    pageSaved = true
                }
            }
            let newest = kind == "hr" ? list.max { $0.startDate < $1.startDate } : nil
            DispatchQueue.main.async {
                self.fetching.remove(kind)
                if let s = newest, s.startDate > (self.heartAt ?? .distantPast) { self.heartAt = s.startDate; self.heart = Int(s.quantity.doubleValue(for: unit).rounded()) }
                // NEW-P1-04：只有本页写盘与书签保存成功才拉取下一页，防写盘失败无限循环
                if err == nil, pageSaved, list.count == 1000 { self.fetch(kind, id, unit) }
            }
        }
        health.execute(q)
    }

    // MARK: 手表的其他数据（0.10）：睡眠、锻炼、环境噪音、手腕温度、日照、血氧，一样一条书签，都进 health 队列传 /v1/health

    private func fetchSamples(_ kind: String, _ type: HKSampleType, days: Double = 30, line: @escaping (HKSample) -> String?) {
        guard !fetching.contains(kind) else { return }
        fetching.insert(kind)
        let key = "anchor." + kind
        let anchor = UserDefaults.standard.data(forKey: key).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0) }
        let pred = HKQuery.predicateForSamples(withStart: Date().addingTimeInterval(-days * 86400), end: nil)
        let q = HKAnchoredObjectQuery(type: type, predicate: pred, anchor: anchor, limit: 1000) { _, samples, _, next, err in
            let list = samples ?? []
            var pageSaved = false
            if err == nil, let next {
                if self.healthQ.add(list.compactMap(line)), let d = try? NSKeyedArchiver.archivedData(withRootObject: next, requiringSecureCoding: true) {
                    UserDefaults.standard.set(d, forKey: key)
                    pageSaved = true
                }
            }
            let newest = list.map(\.endDate).max()
            DispatchQueue.main.async {
                self.fetching.remove(kind)
                if let t = newest, t > (self.latest[kind] ?? .distantPast) { self.latest[kind] = t; UserDefaults.standard.set(t.timeIntervalSince1970, forKey: "latest." + kind) }
                // NEW-P1-04：只有本页写盘与书签保存成功才拉取下一页，防写盘失败无限循环
                if err == nil, pageSaved, list.count == 1000 { self.fetchSamples(kind, type, days: days, line: line) }
            }
        }
        health.execute(q)
    }

    private static func qline(_ kind: String, _ unit: HKUnit, scale: Double = 1) -> (HKSample) -> String? {
        { s in (s as? HKQuantitySample).flatMap { hline(kind, s, v: $0.quantity.doubleValue(for: unit) * scale, extra: nil) } }
    }

    private static func hline(_ kind: String, _ s: HKSample, v: Double?, extra: [String: Any]?) -> String? {
        var o: [String: Any] = ["kind": kind, "t": Int(s.startDate.timeIntervalSince1970 * 1000), "end": Int(s.endDate.timeIntervalSince1970 * 1000),
                                "src": s.sourceRevision.source.name]
        if let v { o["v"] = (v * 100).rounded() / 100 }
        if let extra { o["s"] = extra }
        return (try? JSONSerialization.data(withJSONObject: o)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func workoutName(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .climbing: return "攀岩"
        case .running: return "跑步"
        case .walking: return "健走"
        case .cycling: return "骑车"
        case .swimming: return "游泳"
        case .hiking: return "徒步"
        case .yoga: return "瑜伽"
        case .pilates: return "普拉提"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "力量训练"
        case .coreTraining: return "核心训练"
        case .highIntensityIntervalTraining: return "HIIT"
        case .mixedCardio: return "有氧"
        case .elliptical: return "椭圆机"
        case .rowing: return "划船"
        case .stairClimbing, .stairs, .stepTraining: return "爬楼"
        case .badminton: return "羽毛球"
        case .basketball: return "篮球"
        case .soccer: return "足球"
        case .tennis: return "网球"
        case .tableTennis: return "乒乓球"
        case .socialDance, .cardioDance: return "跳舞"
        case .cooldown, .flexibility: return "拉伸"
        case .mindAndBody: return "冥想"
        default: return "锻炼"
        }
    }

    // MARK: 手机的 Wi-Fi 和「连着什么」（0.10）：变了才记一条，传 /v1/phone

    private func addPhone(_ kind: String, _ s: Any) {
        let o: [String: Any] = ["kind": kind, "t": Int(Date().timeIntervalSince1970 * 1000), "s": s]
        if let d = try? JSONSerialization.data(withJSONObject: o), let line = String(data: d, encoding: .utf8) { phoneQ.add([line]) }
    }

    /// 吊坠的诊断记录（Pendant.onDiag 交过来），和 Wi-Fi、连着什么一起走 /v1/phone
    func pendantEvent(_ d: [String: Any]) { guard !Config.demo else { return }; addPhone("pendant", d) }

    /// Wi-Fi 名字要「访问 Wi-Fi 信息」能力 + 位置权限。连着 Wi-Fi 却读不到名字（没权限）时不记，免得记成「没连」。
    func pullWifi() {
        guard !Config.demo, !Self.off("wifi") else { return }
        if !onWifi { wifiBlocked = false; setWifi(""); return }
        NEHotspotNetwork.fetchCurrent { n in
            DispatchQueue.main.async {
                if let ssid = n?.ssid, !ssid.isEmpty { self.wifiBlocked = false; self.setWifi(ssid) } else { self.wifiBlocked = true; self.wifiNow = nil }
            }
        }
    }
    private func setWifi(_ ssid: String) {
        wifiNow = ssid.isEmpty ? nil : ssid
        guard UserDefaults.standard.string(forKey: "wifiLast") != ssid else { return }
        UserDefaults.standard.set(ssid, forKey: "wifiLast")
        addPhone("wifi", ssid)
    }

    /// 声音从哪出（耳机 / 车载 / 蓝牙音箱）和充不充电：变了才记。电量只在这时候顺手带上。
    func pullConn() {
        guard !Config.demo, !Self.off("conn") else { return }
        let r = AVAudioSession.sharedInstance().currentRoute.outputs.first
        let type: String
        switch r?.portType {
        case .carAudio?: type = "car"
        case .bluetoothA2DP?, .bluetoothHFP?, .bluetoothLE?: type = "bluetooth"
        case .headphones?, .usbAudio?: type = "wired"
        case .airPlay?: type = "airplay"
        case .builtInReceiver?: type = "receiver"
        default: type = "speaker"
        }
        let power: String
        switch UIDevice.current.batteryState { case .charging: power = "charging"; case .full: power = "full"; case .unplugged: power = "unplugged"; default: power = "unknown" }
        let out = type == "speaker" || type == "receiver" ? "" : (r?.portName ?? "")
        connNow = [out.isEmpty ? nil : (type == "car" ? String(localized: "车载 \(out)") : out), power == "charging" ? String(localized: "在充电") : power == "full" ? String(localized: "充满了") : nil].compactMap { $0 }.joined(separator: " · ")
        if connNow?.isEmpty == true { connNow = String(localized: "手机扬声器") }
        let sig = "\(type)|\(out)|\(power)"
        guard UserDefaults.standard.string(forKey: "connLast") != sig else { return }
        if type == "car", UserDefaults.standard.string(forKey: "connLast")?.hasPrefix("car|") != true { Task { @MainActor in PracticeNudge.car("连上车载") } }
        UserDefaults.standard.set(sig, forKey: "connLast")
        let lv = UIDevice.current.batteryLevel
        var s: [String: Any] = ["out": out, "type": type, "power": power]
        if lv >= 0 { s["bat"] = Int(lv * 100) }
        addPhone("conn", s)
    }

    // MARK: 日历（0.10，连标题）：昨天到后天的日程，变了才传一份，家里按这段时间整份换掉

    func askCalendar() async {
        let ok = (try? await events.requestFullAccessToEvents()) ?? false
        await MainActor.run { if ok { pullCalendar(force: true) } else { calToday = nil } }
    }

    func pullCalendar(force: Bool = false) {
        guard !Config.demo, !Self.off("cal"), EKEventStore.authorizationStatus(for: .event) == .fullAccess else { calToday = nil; return }
        guard force || Date().timeIntervalSince(calAt) > 600 else { return }
        calAt = Date()
        let cal = Calendar.current, today = cal.startOfDay(for: Date())
        let first = !UserDefaults.standard.bool(forKey: "calBackfilled")          // 第一次补最近 30 天
        let a = cal.date(byAdding: .day, value: first ? -30 : -1, to: today)!, b = cal.date(byAdding: .day, value: 2, to: today)!
        let ms = { (d: Date) in Int(d.timeIntervalSince1970 * 1000) }
        let list = events.events(matching: events.predicateForEvents(withStart: a, end: b, calendars: nil))
        calToday = list.filter { !$0.isAllDay && cal.isDateInToday($0.startDate) }.count
        let evs: [[String: Any]] = list.map { e in
            var o: [String: Any] = ["id": e.eventIdentifier ?? e.calendarItemIdentifier, "a": ms(e.startDate), "b": ms(e.endDate), "title": e.title ?? "",
                                    "allday": e.isAllDay, "cal": e.calendar?.title ?? "", "people": (e.attendees ?? []).compactMap { $0.name }]
            if let l = e.location, !l.isEmpty { o["place"] = l }
            return o
        }
        guard let d = try? JSONSerialization.data(withJSONObject: ["a": ms(a), "b": ms(b), "events": evs], options: .sortedKeys),
              let line = String(data: d, encoding: .utf8) else { return }
        let sig = SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()        // hashValue 每次启动都变，不能用
        if !first, UserDefaults.standard.string(forKey: "calSig") == sig { return }
        UserDefaults.standard.set(sig, forKey: "calSig")
        calQ.add([line])
        if first { UserDefaults.standard.set(true, forKey: "calBackfilled"); log("日历：第一次补了 \(evs.count) 件（最近 30 天）") }
    }

    // MARK: 移动方式（手机自带的「运动与健身」：静止 / 走路 / 跑步 / 坐车 / 骑车）

    /// 手机的协处理器一直在判断你怎么在动，系统存最近 7 天。这里每 2 分钟把上次之后的新记录取出来排队传回家；
    /// 第一次从 7 天前取起，所以装上之前那几天也能补上。第一次取会弹「运动与健身」权限。
    func pullMotion() {
        guard !Config.demo, CMMotionActivityManager.isActivityAvailable(), !UserDefaults.standard.bool(forKey: "motionOff"), !motionBusy else { return }
        let st = CMMotionActivityManager.authorizationStatus()
        guard st == .authorized || st == .notDetermined else { return }
        motionBusy = true
        let lastT = UserDefaults.standard.object(forKey: "motionLastT") as? Int ?? 0
        let from = lastT > 0 ? Date(timeIntervalSince1970: Double(lastT) / 1000 - 1) : Date().addingTimeInterval(-7 * 86400 + 60)
        activity.queryActivityStarting(from: from, to: Date(), to: motionOps) { [weak self] list, err in
            guard let self else { return }
            var lines: [String] = [], newest = lastT, prev: String?, now: String?
            for a in list ?? [] {
                let t = Int(a.startDate.timeIntervalSince1970 * 1000), k = Self.kind(a)
                now = k
                guard t > lastT, k != prev else { prev = k; continue }      // 和上一条一样的不重复传
                prev = k
                lines.append("{\"t\":\(t),\"kind\":\"\(k)\",\"conf\":\(a.confidence.rawValue)}")
                newest = max(newest, t)
            }
            // 0.11：10 分钟没有新记录也补一条「还是这样」（不挪书签）：家里据此知道 App 还活着，不会把最后一条一直拖到现在
            let beat = UserDefaults.standard.double(forKey: "motionBeat"), nowT = Date().timeIntervalSince1970
            if err == nil, lines.isEmpty, let k = now, k != "unknown", nowT - beat > 600 {
                lines.append("{\"t\":\(Int(nowT * 1000)),\"kind\":\"\(k)\",\"conf\":1}")
            }
            if err == nil, !lines.isEmpty { UserDefaults.standard.set(nowT, forKey: "motionBeat") }
            if err == nil {
                if self.motionQ.add(lines) {                                   // 先存进手机里的队列，再挪书签
                    UserDefaults.standard.set(newest, forKey: "motionLastT")
                    if lastT == 0 { log("移动方式：第一次补了 \(lines.count) 条（最近 7 天）") }
                }
            } else if let err { log("移动方式取不到：\(err.localizedDescription)") }
            DispatchQueue.main.async {
                self.motionBusy = false
                if let now {
                    if now == "automotive", self.motionNow != "automotive", self.motionNow != nil { Task { @MainActor in PracticeNudge.car("开始坐车") } }     // 0.16：上车提醒在练的事
                    self.motionNow = now
                }
            }
        }
    }

    /// 一条记录可能同时标了几种（等红灯的车既是坐车也是静止）：按 坐车 > 骑车 > 跑步 > 走路 > 静止 取一种。
    private static func kind(_ a: CMMotionActivity) -> String {
        a.automotive ? "automotive" : a.cycling ? "cycling" : a.running ? "running" : a.walking ? "walking" : a.stationary ? "stationary" : "unknown"
    }
}
