import SwiftUI
import CoreBluetooth
import NordicDFU

/// 给吊坠升级固件（0.18）。
///
/// 吊坠里的 bootloader（Seeed / Adafruit）说的是 Nordic 老式蓝牙 DFU，所以用 Nordic 官方的库去传，不自己写协议。
/// 过程：让正在跑的固件重启进升级模式（要加密连接，所以只有主人的手机能触发）→ 升级模式下它换一个地址、
/// 名字叫 AdaDFU → 把安装包传过去 → 它校验、启动新固件 → 我们等它用新版本号重新连上。
/// 传到一半断了不会坏：它会一直停在升级模式，再点一次「继续升级」就行。
///
/// 安装包跟着 App 走：`firmware/prebuilt/yuyin-<版本>.zip` 编译时放进 App 里，App 更新就带来新固件。
final class FirmwareUpdater: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing              // 放下声音连接，交给升级库
        case rebooting              // 让吊坠重启进升级模式
        case uploading              // 在传
        case finishing              // 校验、启动新固件
        case waiting                // 等它用新固件重新连上
        case done
        case failed(String)
    }

    static let shared = FirmwareUpdater()
    static let dfuService = CBUUID(string: "00001530-1212-EFDE-1523-785FEABCD123")

    /// App 里带的安装包和它的版本号（文件名 yuyin-1.0.4-yy4.zip → 1.0.4-yy4）
    static let package: (url: URL, version: String)? = {
        let all = Bundle.main.urls(forResourcesWithExtension: "zip", subdirectory: nil) ?? []
        let mine = all.filter { $0.lastPathComponent.hasPrefix("yuyin-") }
            .map { (url: $0, version: String($0.deletingPathExtension().lastPathComponent.dropFirst("yuyin-".count))) }
        return mine.max { order($0.version).lexicographicallyPrecedes(order($1.version)) }
    }()

    /// 「1.0.4-yy4」→ [1, 0, 4, 4]，用来比新旧
    static func order(_ v: String) -> [Int] {
        v.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 }
    }

    /// 吊坠现在是 current，App 里带的更新就返回新版本号。只管余音固件（带 yy）：原版 Friend 固件不在这里升。
    static func newer(than current: String?) -> String? {
        guard let current, current.contains("yy"), let p = package else { return nil }
        return order(current).lexicographicallyPrecedes(order(p.version)) ? p.version : nil
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var percent = 0
    @Published private(set) var kbps: Double = 0
    @Published private(set) var from: String?           // 升级前的版本
    @Published private(set) var searching = false       // 在找停在升级模式的吊坠
    @Published private(set) var notFound = false

    var busy: Bool { switch phase { case .idle, .done, .failed: return false; default: return true } }

    private weak var pendant: Pendant?
    private var controller: DFUServiceController?
    private var initiator: DFUServiceInitiator?
    private let selector = BootloaderSelector()
    private var rescue: CBCentralManager?
    private var rescueHit: (id: UUID, rssi: Int)?
    private var waitTimer: Timer?

    /// 正常升级：吊坠连着、跑着余音固件
    func start(_ pendant: Pendant) {
        guard !busy, let id = pendant.boundID, Self.package != nil else { return }
        self.pendant = pendant
        from = pendant.fw
        percent = 0; kbps = 0; notFound = false
        set(.preparing)
        UIApplication.shared.isIdleTimerDisabled = true
        pendant.yieldForUpdate()                             // 声音那条连接先放下，免得两边抢
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.run(target: id) }
    }

    /// 上次传到一半断了：吊坠停在升级模式（名字 AdaDFU，地址和平时不一样）。找到它接着传
    func resume(_ pendant: Pendant) {
        guard !busy, Self.package != nil else { return }
        self.pendant = pendant
        percent = 0; kbps = 0; notFound = false; rescueHit = nil
        searching = true
        pendant.yieldForUpdate()
        rescue = CBCentralManager(delegate: self, queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.endSearch() }
    }

    func reset() { if !busy { set(.idle); notFound = false } }

    private func run(target id: UUID) {
        guard let pkg = Self.package, let fw = try? DFUFirmware(urlToZipFile: pkg.url) else {
            return fail(String(localized: "App 里的固件安装包打不开"))
        }
        let i = DFUServiceInitiator(queue: .main)
        i.delegate = self; i.progressDelegate = self; i.logger = self
        i.forceScanningForNewAddressInLegacyDfu = true       // 升级模式下地址 +1，iPhone 看到的是「另一个设备」，要重新扫
        i.peripheralSelector = selector
        i.connectionTimeout = 20
        i.packetReceiptNotificationParameter = 8             // 库默认 12：这个 bootloader 的接收队列放不下，第一批就回「Operation failed」；8 是电脑上刷通过的数
        initiator = i
        log("固件升级：开始，目标 \(id)，包 \(pkg.version)")
        controller = i.with(firmware: fw).start(targetWithIdentifier: id)
        if controller == nil { fail(String(localized: "找不到这个吊坠，离近一点再试")) }
    }

    private func set(_ p: Phase) {
        log("固件升级：\(p)")
        phase = p
    }

    private func fail(_ why: String) {
        waitTimer?.invalidate(); controller = nil; initiator = nil
        UIApplication.shared.isIdleTimerDisabled = false
        set(.failed(why))
        pendant?.connect()                                   // 没进升级模式的话，它还是原来的固件，照常连回来
    }

    /// 传完了：新固件自己启动，照常广播；等声音那条连接连上、读到新版本号才算成
    private func awaitReturn() {
        set(.waiting)
        controller = nil; initiator = nil
        let want = Self.package?.version, began = Date()
        pendant?.connect()
        waitTimer?.invalidate()
        waitTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if self.pendant?.link == .connected, let v = self.pendant?.fw, v == want {
                t.invalidate()
                UIApplication.shared.isIdleTimerDisabled = false
                self.set(.done)
            } else if Date().timeIntervalSince(began) > 90 {
                t.invalidate()
                self.fail(String(localized: "固件传完了，但吊坠没有重新连上。把吊坠的开关关一下再打开；还不行就再升级一次。"))
            }
        }
    }

    private func endSearch() {
        guard searching else { return }
        searching = false
        rescue?.stopScan(); rescue = nil
        guard let hit = rescueHit else {
            notFound = true
            pendant?.connect()
            return
        }
        from = nil
        set(.preparing)
        UIApplication.shared.isIdleTimerDisabled = true
        run(target: hit.id)
    }
}

/// 升级模式下的吊坠长什么样：广播里有 DFU 服务，但不是平时的余音吊坠（那些也带 DFU 服务号，名字是 Yuyin-XXXX、带声音服务）
private final class BootloaderSelector: NSObject, DFUPeripheralSelectorDelegate {
    static func isBootloader(_ p: CBPeripheral, _ adv: [String: Any], _ rssi: NSNumber) -> Bool {
        let name = adv[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? ""
        let services = adv[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        return rssi.intValue < 0 && rssi.intValue > -90 && !name.hasPrefix("Yuyin") && name != "Friend" && !services.contains(Pendant.audioService)
    }
    func select(_ peripheral: CBPeripheral, advertisementData: [String: AnyObject], RSSI: NSNumber, hint name: String?) -> Bool {
        Self.isBootloader(peripheral, advertisementData, RSSI)
    }
    func filterBy(hint dfuServiceUUID: CBUUID) -> [CBUUID]? { [dfuServiceUUID] }
}

extension FirmwareUpdater: DFUServiceDelegate, DFUProgressDelegate, LoggerDelegate {
    func dfuStateDidChange(to state: DFUState) {
        switch state {
        case .enablingDfuMode: set(.rebooting)
        case .uploading: set(.uploading)
        case .validating, .disconnecting: set(.finishing)
        case .completed: awaitReturn()
        case .aborted: fail(String(localized: "升级被中断了"))
        default: break
        }
    }

    func dfuError(_ error: DFUError, didOccurWithMessage message: String) {
        log("固件升级出错 \(error.rawValue)：\(message)")
        let why: String
        switch error {
        case .bluetoothDisabled: why = String(localized: "手机蓝牙关着")
        case .failedToConnect, .deviceDisconnected: why = String(localized: "和吊坠的连接断了。离近一点，再点一次。")
        case .enablingControlPointFailed, .writingCharacteristicFailed: why = String(localized: "吊坠不让这台手机升级：要用绑定它的那台手机。")
        case .fileInvalid, .fileNotSpecified: why = String(localized: "App 里的固件安装包打不开")
        case .crcError, .bytesLost, .remoteLegacyDFUCrcError: why = String(localized: "传输中数据对不上，再试一次。")
        default: why = String(localized: "没升级成（\(error.rawValue)）：\(message)")
        }
        fail(why)
    }

    func dfuProgressDidChange(for part: Int, outOf totalParts: Int, to progress: Int, currentSpeedBytesPerSecond: Double, avgSpeedBytesPerSecond: Double) {
        percent = progress
        kbps = avgSpeedBytesPerSecond / 1024
    }

    func logWith(_ level: LogLevel, message: String) {
        if level.rawValue >= LogLevel.application.rawValue { log("DFU \(message)") }
    }
}

extension FirmwareUpdater: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { c.scanForPeripherals(withServices: [Self.dfuService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]) }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard BootloaderSelector.isBootloader(p, advertisementData, rssi) else { return }
        if rescueHit == nil || rssi.intValue > rescueHit!.rssi { rescueHit = (p.identifier, rssi.intValue) }   // 附近有好几个时挑最近的
    }
}

// MARK: 界面

struct FirmwareSheet: View {
    @EnvironmentObject var pendant: Pendant
    @ObservedObject var up = FirmwareUpdater.shared
    @Environment(\.dismiss) private var dismiss

    private var target: String? { FirmwareUpdater.newer(than: pendant.fw) }
    private var lowBattery: Bool { (pendant.rawBattery ?? pendant.battery ?? 100) < 20 }

    var body: some View {
        NavigationStack {
            List {
                switch up.phase {
                case .idle: idle
                case .done: done
                case .failed(let why): failed(why)
                default: running
                }
            }
            .navigationTitle("固件升级").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { up.reset(); dismiss() }.disabled(up.busy) } }
            .interactiveDismissDisabled(up.busy)
        }
    }

    @ViewBuilder private var idle: some View {
        Section {
            LabeledContent("吊坠现在", value: pendant.fw ?? String(localized: "连上后显示"))
            LabeledContent("App 里带的", value: FirmwareUpdater.package?.version ?? "—")
        }
        if let target, pendant.link == .connected {
            Section {
                Button { up.start(pendant) } label: { Text("升级到 \(target)").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).listRowBackground(Color.clear).disabled(lowBattery)
            } footer: {
                Text(lowBattery ? "电量太低，先充一会儿电再升级。" : "大约 3 分钟。吊坠放在手机旁边，别切到别的 App。升级时不录音，配对不用重做。")
            }
        } else if pendant.link == .connected, pendant.fw != nil {
            Section { Label(pendant.fw?.contains("yy") == true ? "已经是最新的" : "这个吊坠是原版固件，不在这里升级", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
        }
        if pendant.link != .connected {
            Section {
                Button(up.searching ? "正在找…" : "找一找停在升级模式的吊坠") { up.resume(pendant) }.disabled(up.searching)
                if up.notFound { Text("附近没有停在升级模式的吊坠。").font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("上次升级传到一半断了的话，吊坠会一直等在升级模式里（连不上、不录音）。把它放到手机旁边点这里，接着传完。")
            }
        }
    }

    @ViewBuilder private var running: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                ProgressView(value: up.phase == .uploading ? Double(up.percent) / 100 : (up.phase == .finishing || up.phase == .waiting ? 1 : 0))
                Text(detail).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.vertical, 6)
        } footer: { Text("吊坠放在手机旁边，别关掉余音。中途断了也不会坏，再点一次就接着传。") }
    }

    private var title: LocalizedStringKey {
        switch up.phase {
        case .preparing: return "准备中…"
        case .rebooting: return "让吊坠进入升级模式…"
        case .uploading: return "正在传新固件"
        case .finishing: return "校验，启动新固件…"
        default: return "等吊坠重新连上…"
        }
    }
    private var detail: String {
        up.phase == .uploading ? "\(up.percent)% · \(String(format: "%.1f", up.kbps)) KB/s" : " "
    }

    @ViewBuilder private var done: some View {
        Section {
            Label("升级好了", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.headline)
            LabeledContent("固件", value: (up.from.map { "\($0) → " } ?? "") + (pendant.fw ?? ""))
        } footer: { Text("吊坠已经重新连上，接着录。") }
    }

    @ViewBuilder private func failed(_ why: String) -> some View {
        Section {
            Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            if pendant.link == .connected, target != nil { Button("再试一次") { up.start(pendant) } }
            else { Button(up.searching ? "正在找…" : "找到吊坠，接着升级") { up.resume(pendant) }.disabled(up.searching) }
            if up.notFound { Text("附近没有停在升级模式的吊坠。等它自己连回来再试，或把开关关一下再打开。").font(.footnote).foregroundStyle(.secondary) }
        }
    }
}
