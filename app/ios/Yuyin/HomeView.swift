import MapKit
import SwiftUI
import WebKit

/// 第一栏「设备」v5（用户 12-08 定稿，原型 design/v5-device）：一屏不滑，三层焦点——
/// 穹顶柔光里全尺寸的 3D 吊坠（不缩小）→ 固定 159pt 的 Smart Stack（[今日 | 14天] 原地切换，› 进完整节律）→ 「标记这一刻」+「设备中心」两张卡。
/// 上面：左边衬线 Yuyin，右边毛玻璃状态胶囊；续航是带刻度的细尺。原来的「吊坠控制」四格收进设备中心（暂停 / 立即同步在它顶上）。
struct HomeView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var pendant: Pendant
    @EnvironmentObject var store: ChunkStore
    @EnvironmentObject var context: ContextCollector
    @EnvironmentObject var dog: Watchdog
    @Environment(\.colorScheme) private var scheme
    @StateObject private var rhythm = RhythmModel()
    @State private var sheet: Sheet?
    @State private var showCenter = Config.argText("-open") == "center"
    @State private var showRhythm = Config.argText("-open") == "rhythm"
    @State private var showMarks = false
    @State private var showMarkEditor = false
    @State private var todayServerMarks: [MoloContextMark] = []
    @State private var quickPinToast: (id: String, timeText: String)? = nil
    @State private var toastTask: Task<Void, Never>? = nil
    @State private var markPulse = false
    @State private var breathe = false
    @ObservedObject private var markQ = MoloMarkQueue.shared
    enum Sheet: String, Identifiable { case link, transfer; var id: String { rawValue } }
    @AppStorage("finish") private var finish = "white"
    @AppStorage("pendantMode") private var pendantMode = "lanyard"

    private var dark: Bool { scheme == .dark }
    private var on: Bool { pendant.link == .connected }
    var listening: Bool { on && !pendant.paused }
    /// 今天的数据（不是今天的那份不算）
    var today: DayData? { app.todayData.flatMap { $0.date == AppModel.key(Date()) ? $0 : nil } }
    private var coral: Color { Color(red: 1, green: 0.54, blue: 0.48) }

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .top) {
                V5.bg.ignoresSafeArea()
                sky.frame(height: g.size.height * 0.64 + g.safeAreaInsets.top).offset(y: -g.safeAreaInsets.top).ignoresSafeArea(edges: .top)
                VStack(alignment: .leading, spacing: 0) {
                    hero.padding(.horizontal, 22).padding(.top, 10)
                    ZStack {
                        stage
                        PendantWeb(state: !on ? "off" : pendant.paused ? "paused" : "on", finish: finish, mode: pendantMode, active: app.tab == 0)
                            .opacity(on ? 1 : 0.75).saturation(on ? 1 : 0)
                        VStack {
                            Spacer()
                            modePicker.padding(.bottom, 6)
                        }
                    }.frame(maxWidth: .infinity).frame(maxHeight: .infinity)
                    deck.padding(.horizontal, 18).padding(.bottom, 14)
                }
            }
        }
        .sheet(item: $sheet) { s in
            Group { if s == .link { LinkSheet() } else { TransferSheet() } }.presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showCenter) { DeviceCenterView(day: today) }
        .sheet(isPresented: $showRhythm) { RhythmSheet(model: rhythm).presentationDetents([.large]) }
        .sheet(isPresented: $showMarks) { MarksSheet { a in showMarks = false; app.openScene = a; app.date = Date(); app.tab = 1 }.presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showMarkEditor) { MoloMarkEditorSheet(defaultDate: Date()) { Task { await refreshTodayMarksCount(); await app.refreshToday() } }.presentationDetents([.large]) }
        .task { await refreshTodayMarksCount(); while !Task.isCancelled { await app.refreshToday(); try? await Task.sleep(nanoseconds: 5_000_000_000) } }
        .task { while !Task.isCancelled { if app.tab == 0 { await rhythm.load() }; try? await Task.sleep(nanoseconds: 60_000_000_000) } }
        .onAppear { breathe = app.tab == 0 }
        .onChange(of: app.tab) { _, t in breathe = t == 0 }
        .onChange(of: markQ.syncNonce) { _, _ in Task { await refreshTodayMarksCount() } }
    }

    // MARK: 上半：穹顶柔光（替代原来的白丝带）
    private var sky: some View {
        let stops: [Gradient.Stop] = dark
            ? [.init(color: Color(red: 0.035, green: 0.039, blue: 0.063), location: 0), .init(color: Color(red: 0.078, green: 0.09, blue: 0.149), location: 0.28),
               .init(color: Color(red: 0.133, green: 0.149, blue: 0.235), location: 0.54), .init(color: Color(red: 0.086, green: 0.098, blue: 0.153), location: 0.78), .init(color: V5.bg, location: 1)]
            : [.init(color: Color(red: 0.114, green: 0.129, blue: 0.22), location: 0), .init(color: Color(red: 0.247, green: 0.263, blue: 0.4), location: 0.24),
               .init(color: Color(red: 0.365, green: 0.384, blue: 0.529), location: 0.44), .init(color: Color(red: 0.69, green: 0.702, blue: 0.796), location: 0.68), .init(color: V5.bg, location: 1)]
        return ZStack {
            LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Color(red: 0.62, green: 0.65, blue: 0.95).opacity(dark ? 0.22 : 0.32), .clear], center: UnitPoint(x: 0.5, y: 0.6), startRadius: 0, endRadius: 260)
            RadialGradient(colors: [Color(red: 0.55, green: 0.58, blue: 0.85).opacity(dark ? 0.18 : 0.22), .clear], center: UnitPoint(x: 0.16, y: 0.06), startRadius: 0, endRadius: 200)
        }
    }

    /// 吊坠后面：3 道 0.75pt 的同心轨线 + 慢慢呼吸的光场
    private var stage: some View {
        let dim = !on || pendant.paused
        return ZStack {
            Circle().fill(RadialGradient(colors: [Color.white.opacity(dark ? 0.16 : 0.46), Color(red: 0.55, green: 0.57, blue: 0.9).opacity(dark ? 0.08 : 0.18), .clear],
                                         center: .center, startRadius: 0, endRadius: 115))
                .frame(width: 230, height: 230)
                .scaleEffect(dim ? 0.92 : (breathe ? 1.06 : 0.94)).opacity(dim ? 0.4 : (breathe ? 1 : 0.72))
                .animation(breathe ? .easeInOut(duration: 3.2).repeatForever(autoreverses: true) : .default, value: breathe)
            ForEach(Array([(300.0, 0.16, 0.12), (232.0, 0.10, 0.07), (360.0, 0.06, 0.04)].enumerated()), id: \.offset) { _, r in
                Ellipse().stroke(Color.white.opacity(dark ? r.2 : r.1), lineWidth: 0.75).frame(width: r.0, height: r.0 * 0.36).offset(y: 70)
            }
        }.allowsHitTesting(false)
    }

    /// 3D 吊坠三形态切换胶囊（挂绳 / 磁吸 / 领夹）
    private var modePicker: some View {
        let items: [(String, String)] = [
            ("lanyard", String(localized: "挂绳")),
            ("magnetic", String(localized: "磁吸")),
            ("clip", String(localized: "领夹")),
        ]
        return HStack(spacing: 2) {
            ForEach(items, id: \.0) { key, label in
                let sel = pendantMode == key
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { pendantMode = key }
                } label: {
                    Text(label)
                        .font(.system(size: 12, weight: sel ? .semibold : .medium))
                        .foregroundStyle(sel ? (dark ? .white : Color(red: 0.12, green: 0.14, blue: 0.22)) : (dark ? Color.white.opacity(0.62) : Color(red: 0.2, green: 0.22, blue: 0.32).opacity(0.7)))
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(Capsule().fill(sel ? (dark ? Color.white.opacity(0.18) : Color.white.opacity(0.85)) : .clear))
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(dark ? Color.white.opacity(0.08) : Color.white.opacity(0.42)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(dark ? 0.14 : 0.55), lineWidth: 0.7))
    }

    // MARK: 名字 + 状态胶囊 · 大字续航 · 带刻度的细尺 · 一行状态（点了看蓝牙连接）
    private struct Range { var big: String; var unit = ""; var bar: Double = 0; var barColor = Color.white; var line: String; var dot: Color? = nil; var state = ""; var tint = Color.white; var bolt = false }

    private var range: Range {
        let b = pendant.battery
        if on && pendant.batteryBouncing { return Range(big: String(localized: "读不准"), bar: 0, line: String(localized: "充电时先打开开关"), dot: .yellow, state: String(localized: "读数在跳"), tint: Color(red: 1, green: 0.886, blue: 0.659)) }
        if on && pendant.charging {
            if pendant.chargeFull { return Range(big: String(localized: "充满了"), bar: 1, barColor: Color(red: 0.2, green: 0.83, blue: 0.6), line: String(localized: "100% · 可以拔掉"), dot: .green, state: pendant.paused ? String(localized: "已暂停") : String(localized: "在听"), bolt: true) }
            let m = pendant.chargeLeft ?? 0
            let left = m >= 60 ? (m % 60 >= 45 ? String(localized: "约 \(m / 60 + 1)") : m % 60 >= 15 ? String(localized: "约 \(m / 60).5") : String(localized: "约 \(m / 60)")) : String(localized: "约 \(max(5, m))")
            return Range(big: left, unit: m >= 60 ? String(localized: "小时充满") : String(localized: "分钟充满"), bar: Double(b ?? 0) / 100, barColor: Color(red: 0.2, green: 0.83, blue: 0.6),
                         line: (b.map { String(localized: "约 \($0)%") } ?? String(localized: "充电中")) + String(localized: " · 边充边听"), dot: listening ? .green : .yellow, state: String(localized: "充电中"), bolt: true)
        }
        if on, let b, b <= 2 {                          // 0.16.2：0–2% 别写「约 1 小时」
            return Range(big: String(localized: "快没电了"), bar: 0.02, barColor: coral, line: String(localized: "\(b)% · 现在就充（充电时开关要开着）"), dot: .red, state: String(localized: "低电量"), tint: Color(red: 1, green: 0.83, blue: 0.8))
        }
        if on {
            let low = (b ?? 100) < 20
            return Range(big: b.map { String(localized: "约 \(max(1, $0 * 39 / 100))") } ?? String(localized: "在读"), unit: b == nil ? String(localized: "电量…") : String(localized: "小时"), bar: Double(b ?? 0) / 100, barColor: low ? coral : .white,
                         line: (b.map { "\($0)%" } ?? "—") + (pendant.paused ? String(localized: " · 麦克风已静音") : low ? String(localized: " · 今晚记得充电") : String(localized: " · 加密直连 · \(store.packetsPerSec) 包/秒")),
                         dot: pendant.paused ? .yellow : low ? .red : .green, state: pendant.paused ? String(localized: "已暂停") : low ? String(localized: "低电量") : String(localized: "在听"), tint: low ? Color(red: 1, green: 0.83, blue: 0.8) : .white)
        }
        let last = pendant.lastBattery.map { String(localized: "上次 \($0)%") } ?? String(localized: "电量连上后显示")
        let grey = Color.white.opacity(0.45)
        if Watchdog.night {
            return Range(big: String(localized: "夜里不戴"), bar: Double(pendant.lastBattery ?? 0) / 100, barColor: grey, line: last + (pendant.lastSeen.map { String(localized: " · \(clock(Int($0.timeIntervalSince1970 * 1000))) 摘下") } ?? ""), dot: Color.white.opacity(0.5), state: String(localized: "夜里休息"))
        }
        switch pendant.link {
        case .scanning, .connecting: return Range(big: String(localized: "正在连接…"), bar: Double(pendant.lastBattery ?? 0) / 100, barColor: grey, line: last, dot: .yellow, state: String(localized: "在找吊坠"))
        case .bluetoothOff: return Range(big: String(localized: "蓝牙关着"), line: String(localized: "打开手机蓝牙后自动连上"), dot: Color(red: 1, green: 0.42, blue: 0.35), state: String(localized: "蓝牙关着"))
        case .denied: return Range(big: String(localized: "没有蓝牙权限"), line: String(localized: "去 iPhone 设置 → Molo → 蓝牙"), dot: Color(red: 1, green: 0.42, blue: 0.35), state: String(localized: "没权限"))
        case .unsupported: return Range(big: String(localized: "没有蓝牙"), line: String(localized: "这台设备连不了吊坠"), state: String(localized: "不支持"))
        default: return Range(big: String(localized: "没连上"), bar: Double(pendant.lastBattery ?? 0) / 100, barColor: grey,
                              line: last + (pendant.lastSeen.map { " · " + String(localized: "\(Self.ago($0))断开") } ?? ""), dot: Color(red: 1, green: 0.42, blue: 0.35), state: String(localized: "已断开"))
        }
    }

    private var hero: some View {
        let r = range
        let bad = r.dot == Color(red: 1, green: 0.42, blue: 0.35) || r.dot == .red
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text(verbatim: "Molo").font(.custom("Georgia", size: 31)).tracking(0.6).shadow(color: Color(red: 0.06, green: 0.07, blue: 0.15).opacity(0.25), radius: 7, y: 2)
                Spacer()
                Button { sheet = .link } label: {
                    HStack(spacing: 6) {
                        Circle().fill(r.dot ?? .white.opacity(0.5)).frame(width: 7, height: 7)
                        Text(r.state.isEmpty ? String(localized: "吊坠") : r.state + (on ? pendant.battery.map { " · \($0)%" } ?? "" : ""))
                    }
                    .font(.system(size: 12, weight: .semibold)).padding(.leading, 9).padding(.trailing, 11).padding(.vertical, 5)
                    .background(.ultraThinMaterial.opacity(0.7), in: Capsule())
                    .background((bad ? Color.red.opacity(0.25) : Color.white.opacity(0.13)), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 1))
                    .environment(\.colorScheme, .dark)
                }.buttonStyle(.plain)
            }.padding(.bottom, 10)
            Button { sheet = .link } label: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(r.big).font(.system(size: 29, weight: .bold).monospacedDigit()).tracking(-0.5).foregroundStyle(r.tint)
                        if !r.unit.isEmpty { Text(r.unit).font(.system(size: 15, weight: .semibold)) }
                    }.shadow(color: Color(red: 0.06, green: 0.07, blue: 0.15).opacity(0.22), radius: 6, y: 2)
                    scale(r).padding(.top, 7)
                    HStack(spacing: 5) {
                        if r.bolt { Image(systemName: "bolt.fill").font(.system(size: 10.5, weight: .bold)) }
                        Text(r.line)
                    }.font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white.opacity(0.84)).padding(.top, 7).lineLimit(1).minimumScaleFactor(0.8)
                }.foregroundStyle(.white).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }.foregroundStyle(.white)
    }

    /// 腕表动力尺：158 宽的细条，每 38pt 一道刻度，末端一个深色游标
    private func scale(_ r: Range) -> some View {
        let w: CGFloat = 158
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.26)).frame(width: w, height: 3.5)
            if r.bar > 0 {
                Capsule().fill(LinearGradient(colors: [r.barColor.opacity(0.84), r.barColor], startPoint: .leading, endPoint: .trailing)).frame(width: max(3.5, w * min(1, r.bar)), height: 3.5)
                RoundedRectangle(cornerRadius: 1.5).fill(Color(red: 0.08, green: 0.09, blue: 0.15)).frame(width: 3, height: 8).offset(x: max(0, w * min(1, r.bar) - 2))
            }
            ForEach(1..<5) { i in Rectangle().fill(Color(red: 0.06, green: 0.08, blue: 0.16).opacity(0.26)).frame(width: 1.5, height: 3.5).offset(x: CGFloat(i) * 38) }
        }.frame(width: w, alignment: .leading).animation(.easeOut(duration: 0.35), value: r.bar)
    }

    // MARK: 下半：一键打点 + 设备中心（已移除旧版今日概览卡片，把空间留给 3D 吊坠与高频操作）
    private var deck: some View {
        let perm = dog.problems.first { $0.id == "perm" }
        return VStack(alignment: .leading, spacing: 11) {
            if let tip = quickPinToast {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { quickPinToast = nil }
                        app.date = Date()
                        app.tab = 1
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "mappin.circle.fill").font(.system(size: 14)).foregroundStyle(V5.accent)
                            Text("已打点 \(tip.timeText) · 去今日补充 ›")
                                .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(V5.ink).lineLimit(1)
                        }
                    }.buttonStyle(.plain)
                    Spacer(minLength: 4)
                    Button("撤销") { undoQuickPin(tip.id) }
                        .font(.system(size: 12, weight: .bold)).foregroundStyle(V5.red)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(V5.redSoft, in: Capsule())
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .porcelain(16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let o = perm {
                Button { showCenter = true } label: {
                    HStack(spacing: 6) { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)); Text(o.title).lineLimit(1); Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)) }
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white).padding(.horizontal, 11).padding(.vertical, 6)
                        .background(Color(red: 0.71, green: 0.33, blue: 0.04).opacity(0.88), in: Capsule())
                }.buttonStyle(.plain)
            }
            HStack(spacing: 12) { markCard; centerCard }
        }
    }

    private var markCard: some View {
        let pendingN = markQ.pending.count
        let totalN = markQ.merged(server: todayServerMarks, for: MoloMeta.dateKey(Date())).count
        return Button { quickPin() } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Image(systemName: "mappin.and.ellipse").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(markPulse ? .white : V5.accent).frame(width: 36, height: 36)
                        .background(markPulse ? V5.accent : V5.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .scaleEffect(markPulse ? 1.14 : 1)
                    Spacer()
                    Button { app.date = Date(); app.tab = 1 } label: {
                        Text(pendingN > 0 ? "待传 \(pendingN) ›" : "\(totalN) 个 ›").font(.system(size: 11, weight: .semibold)).foregroundStyle(pendingN > 0 ? V5.amber : V5.sub)
                            .padding(.horizontal, 8).padding(.vertical, 3).background(pendingN > 0 ? V5.amberSoft : V5.cardSoft, in: Capsule())
                    }.buttonStyle(.plain)
                }
                Spacer(minLength: 6)
                Text("一键打点").font(.system(size: 15.5, weight: .semibold)).foregroundStyle(V5.ink)
                Text(pendingN > 0 ? "离线已存 \(pendingN) 条 · 去今日编辑" : "点一下记此刻 · 去今日补全").font(.system(size: 12)).foregroundStyle(V5.sub).lineLimit(1).padding(.top, 2)
            }.padding(.horizontal, 15).padding(.vertical, 13).frame(maxWidth: .infinity, minHeight: 108, maxHeight: 108, alignment: .leading)
            .porcelain(22)
        }.buttonStyle(PressStyle())
    }

    private func quickPin() {
        let pin = MoloMarkQueue.shared.quickPinNow()
        let hm = clock(pin.start_ms)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.spring(duration: 0.22)) {
            markPulse = true
            quickPinToast = (id: pin.local_id, timeText: hm)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            withAnimation(.easeOut(duration: 0.25)) { markPulse = false }
        }
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                if quickPinToast?.id == pin.local_id { quickPinToast = nil }
            }
            await refreshTodayMarksCount()
        }
    }

    private func undoQuickPin(_ id: String) {
        toastTask?.cancel()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeOut(duration: 0.2)) { quickPinToast = nil }
        Task {
            _ = await MoloMarkQueue.shared.deleteMark(id: id)
            await refreshTodayMarksCount()
        }
    }

    private func refreshTodayMarksCount() async {
        let d = MoloMeta.dateKey(Date())
        if let r = try? await MoloAPI.get("/v1/molo/marks?date=\(d)", as: MoloMarksResp.self, timeout: 6) {
            todayServerMarks = r.marks ?? []
        }
    }

    private var centerCard: some View {
        let n = dog.problems.count
        let red = dog.problems.contains { $0.level == .red }
        let tone = n == 0 ? V5.green : red ? V5.red : V5.amber
        let soft = n == 0 ? V5.greenSoft : red ? V5.redSoft : V5.amberSoft
        return Button { showCenter = true } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Text(n > 0 ? "需要处理" : "硬件与传感").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(V5.faint)
                    Spacer()
                    Image(systemName: n == 0 ? "checkmark" : "exclamationmark").font(.system(size: 13, weight: .bold)).foregroundStyle(tone)
                        .frame(width: 34, height: 34).background(soft, in: Circle())
                }
                Spacer(minLength: 6)
                Text("设备中心").font(.system(size: 15.5, weight: .semibold)).foregroundStyle(V5.ink)
                Text(n == 0 ? String(localized: "全部正常") : String(localized: "\(n) 项 · \(dog.problems.first?.tile ?? dog.problems.first?.title ?? "")")).font(.system(size: 12, weight: n > 0 ? .semibold : .regular))
                    .foregroundStyle(n == 0 ? V5.green : tone).lineLimit(1).padding(.top, 2)
            }.padding(.horizontal, 15).padding(.vertical, 13).frame(maxWidth: .infinity, minHeight: 108, maxHeight: 108, alignment: .leading)
            .porcelain(22, fill: n == 0 ? V5.card : soft.opacity(0.5), stroke: n == 0 ? V5.border : tone.opacity(0.35))
        }.buttonStyle(PressStyle())
    }

    /// 「12 分钟前」「2 小时前」「昨天 22:10」
    static func ago(_ d: Date) -> String {
        let m = Int(Date().timeIntervalSince(d) / 60)
        if m < 1 { return String(localized: "刚刚") }
        if m < 60 { return String(localized: "\(m) 分钟前") }
        if m < 12 * 60 && Calendar.current.isDateInToday(d) { return String(localized: "\(m / 60) 小时前") }
        let hm = clock(Int(d.timeIntervalSince1970 * 1000))
        if Calendar.current.isDateInToday(d) { return hm + " " }
        if Calendar.current.isDateInYesterday(d) { return String(localized: "昨天 \(hm) ") }
        return L10n.date(d, zh: "M月d日", en: "MMMd") + " "
    }

    /// 标记这一刻：先原子落盘手机离线队列，写盘成功才给触觉与脉冲反馈（P1-15）
    private func mark() {
        let t = nowMs()
        guard app.context.addMark(t) else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.spring(duration: 0.25)) { markPulse = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { withAnimation(.easeOut(duration: 0.3)) { markPulse = false } }
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            await app.refreshToday()
            await rhythm.load()
        }
    }
}

/// 标记清单：每个标记当时在哪一段、在干什么；点了去今日页那一段
struct MarksSheet: View {
    var open: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var items: [MarkItem] = []
    @State private var loaded = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if items.isEmpty {
                        Text(loaded ? "今天还没有标记。听到想留住的话，按一下「标记这一刻」。" : "在取…").font(.system(size: 14)).foregroundStyle(V5.sub).padding(.vertical, 30)
                    }
                    ForEach(items) { m in
                        Button { if let a = m.a { open(a) } } label: {
                            HStack(spacing: 12) {
                                Text(clock(m.t)).font(.system(size: 15, weight: .bold).monospacedDigit()).foregroundStyle(V5.accent).frame(width: 50, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.doing ?? displayName(m.scene) ?? String(localized: "那时没有在录的段")).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(V5.ink).lineLimit(1)
                                    if let s = m.scene { Text(displayName(s)).font(.system(size: 12)).foregroundStyle(V5.sub) }
                                }
                                Spacer()
                                if m.a != nil { Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(V5.faint) }
                            }.padding(.vertical, 12).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(m.a == nil)
                        Divider().opacity(0.5)
                    }
                }.padding(.horizontal, 16).porcelain(22).padding(16)
            }
            .background(V5Background())
            .navigationTitle("今天的标记").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { dismiss() } } }
            .task {
                struct R: Decodable { let marks: [MarkItem] }
                items = (try? await V5API.get("/v1/marks", as: R.self).marks) ?? []
                loaded = true
            }
        }
    }
}

/// 今天的路线：不铺地图底图（中国区的底图带「高德地图」字样，太杂），只画轨迹的形状；点了看地图回放
struct RouteCard: View {
    let day: DayData?, dark: Bool
    /// 去掉原地抖动：离上一个留下的点不到 30 米就跳过
    private static func thin(_ raw: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        var out: [CLLocationCoordinate2D] = []
        for c in raw {
            if let l = out.last, CLLocation(latitude: l.latitude, longitude: l.longitude).distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude)) < 30 { continue }
            out.append(c)
        }
        return out
    }
    /// 家里给的公里数；没有就自己按轨迹算
    private func km(_ pts: [CLLocationCoordinate2D]) -> Double {
        if let k = day?.track_km, k > 0 { return k }
        return zip(pts, pts.dropFirst()).reduce(0) { $0 + CLLocation(latitude: $1.0.latitude, longitude: $1.0.longitude).distance(from: CLLocation(latitude: $1.1.latitude, longitude: $1.1.longitude)) } / 1000
    }
    private var blue: Color { dark ? Color(red: 0.45, green: 0.62, blue: 1) : Color(red: 0.24, green: 0.4, blue: 0.86) }
    var body: some View {
        let pts = Self.thin((day?.track ?? []).map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) })
        let moved = pts.count >= 2
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: dark ? [Color(red: 0.17, green: 0.18, blue: 0.24), Color(red: 0.13, green: 0.137, blue: 0.18)]
                                        : [Color.white, Color(red: 0.925, green: 0.93, blue: 0.97)], startPoint: .topLeading, endPoint: .bottomTrailing)
            Canvas { ctx, size in
                // 淡淡的点阵，像纸上的方格
                let dot = Color.primary.opacity(dark ? 0.1 : 0.07)
                var y = 9.0
                while y < size.height { var x = 9.0; while x < size.width { ctx.fill(Path(ellipseIn: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)), with: .color(dot)); x += 14 }; y += 14 }
                guard moved else { return }
                // 等距投影后塞进卡片（左右留 18，上 16，下面给字留 44）
                let lat0 = pts.map(\.latitude).reduce(0, +) / Double(pts.count)
                let k = cos(lat0 * .pi / 180)
                let xy = pts.map { CGPoint(x: $0.longitude * k, y: -$0.latitude) }
                let minX = xy.map(\.x).min()!, maxX = xy.map(\.x).max()!, minY = xy.map(\.y).min()!, maxY = xy.map(\.y).max()!
                let box = CGRect(x: 18, y: 16, width: size.width - 36, height: size.height - 16 - 44)
                let sc = min(box.width / max(maxX - minX, 1e-9), box.height / max(maxY - minY, 1e-9))
                let ox = box.midX - (minX + maxX) / 2 * sc, oy = box.midY - (minY + maxY) / 2 * sc
                let q = xy.map { CGPoint(x: $0.x * sc + ox, y: $0.y * sc + oy) }
                var path = Path(); path.addLines(q)
                ctx.stroke(path, with: .color(blue.opacity(0.18)), style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round))
                ctx.stroke(path, with: .color(blue), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
                let s0 = q.first!, e = q.last!
                ctx.fill(Path(ellipseIn: CGRect(x: s0.x - 4, y: s0.y - 4, width: 8, height: 8)), with: .color(dark ? Color(red: 0.17, green: 0.18, blue: 0.24) : .white))
                ctx.stroke(Path(ellipseIn: CGRect(x: s0.x - 4, y: s0.y - 4, width: 8, height: 8)), with: .color(blue), lineWidth: 2)
                ctx.fill(Path(ellipseIn: CGRect(x: e.x - 6.5, y: e.y - 6.5, width: 13, height: 13)), with: .color(.white))
                ctx.fill(Path(ellipseIn: CGRect(x: e.x - 4.5, y: e.y - 4.5, width: 9, height: 9)), with: .color(blue))
            }
            if !moved {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").font(.system(size: 22, weight: .light)).foregroundStyle(Color.sub)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 14)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(moved ? String(localized: "\(String(format: "%.1f", km(pts))) 公里") : String(localized: "还没出门")).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary)
                Text("今天的路线").font(.system(size: 12.5)).foregroundStyle(Color.sub)
            }.padding(.leading, 14).padding(.bottom, 11)
        }
        .frame(maxWidth: .infinity, minHeight: 104, maxHeight: 104).clipShape(RoundedRectangle(cornerRadius: 22))
        .shadow(color: Color(red: 0.16, green: 0.16, blue: 0.31).opacity(0.06), radius: 5, y: 2)
    }
}

/// 首页的字号表：只用这几种，别再在首页里写别的字号。
enum T {
    static let brand = Font.custom("Georgia-Italic", size: 34)                       // 左上角 Yuyin
    static let meta = Font.system(size: 14)                                         // 上面那行状态
    static let cardTitle = Font.system(size: 17, weight: .semibold)                 // 卡片标题
    static let value = Font.system(size: 17, weight: .semibold).monospacedDigit()   // 大数字
    static let body = Font.system(size: 15)                                         // 最近一句
    static let button = Font.system(size: 15, weight: .semibold)
    static let caption = Font.system(size: 13)                                      // 说明、标签
    static let time = Font.system(size: 13).monospacedDigit()
    static let chevron = Font.system(size: 11, weight: .semibold)
}

/// 今天卡片里的一格：图标、大数字、下面一个小标签。整格可点。
struct Stat3: View {
    var icon: String, value: String, label: String
    var action: () -> Void
    /// 「13 小时 40 分」→ 数字大、单位小
    static func split(_ v: String) -> Text {
        var out = Text("")
        for part in v.split(separator: " ") {
            let isNum = part.first?.isNumber == true || part == "–"
            out = out + Text(isNum ? String(part) : " \(part) ").font(isNum ? T.value : T.caption)
        }
        return out
    }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 24, weight: .light)).foregroundStyle(.primary).frame(height: 30)
                Stat3.split(value).lineLimit(1).minimumScaleFactor(0.6)
                Text(label).font(T.caption).foregroundStyle(Color.sub)
            }.frame(maxWidth: .infinity).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

/// 奔驰式的一格：上面图标，中间名字，下面一行小字写现在的值。
struct Cell: View {
    var icon: String, title: String, value: String, bad = false
    var levels: [Double]? = nil
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                if let levels {
                    HStack(alignment: .bottom, spacing: 1.5) {
                        ForEach(Array(levels.suffix(10).enumerated()), id: \.offset) { _, v in
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.tint).frame(width: 3, height: max(2, 26 * v))
                        }
                    }.frame(height: 28, alignment: .bottom)
                } else {
                    Image(systemName: icon).font(.system(size: 24, weight: .light)).frame(height: 28)
                }
                Text(title).font(.system(size: 12.5)).foregroundStyle(.primary)
                Text(value).font(.system(size: 11)).foregroundStyle(bad ? Color.red : Color.sub).lineLimit(1).minimumScaleFactor(0.7)
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.primary)
    }
}

struct Tile<Extra: View>: View {
    var icon: String, title: String, big: String?, sub: String, bad = false
    @ViewBuilder var extra: Extra
    init(icon: String, title: String, big: String?, sub: String, bad: Bool = false, @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.icon = icon; self.title = title; self.big = big; self.sub = sub; self.bad = bad; self.extra = extra()
    }
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: icon).font(.system(size: 12.5)).foregroundStyle(Color.sub)
                if let big { Text(big).font(.system(size: 20, weight: .bold)).foregroundStyle(bad ? Color.red : Color.primary).padding(.top, 5).lineLimit(1).minimumScaleFactor(0.7) }
                extra
                Text(sub).font(.system(size: 12)).foregroundStyle(Color.sub).lineLimit(1)
            }.frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
        }
    }
}

/// 吊坠的 3D 模型：和原型里是同一份网页代码，放在一个透明的网页视图里。
struct PendantWeb: UIViewRepresentable {
    var state: String
    var finish = "white"
    var mode = "lanyard"
    var active = true
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView()
        w.isOpaque = false; w.backgroundColor = .clear; w.scrollView.backgroundColor = .clear
        w.scrollView.isScrollEnabled = false; w.scrollView.bounces = false
        w.navigationDelegate = context.coordinator
        context.coordinator.web = w
        context.coordinator.state = state
        context.coordinator.finish = finish
        context.coordinator.mode = mode
        context.coordinator.load()
        return w
    }
    func updateUIView(_ w: WKWebView, context: Context) {
        let c = context.coordinator
        if c.state != state { c.state = state; w.evaluateJavaScript("window.setState && setState('\(state)')") }
        if c.finish != finish { c.finish = finish; w.evaluateJavaScript("window.setFinish && setFinish('\(finish)')") }
        if c.mode != mode { c.mode = mode; w.evaluateJavaScript("window.setMode && setMode('\(mode)')") }
        if c.active != active { c.active = active; w.evaluateJavaScript("window.setActive && setActive(\(active))") }
    }

    /// 模型是本地文件，不联网。它有时不出来，是因为画它用的显卡资源被系统收走了：
    /// App 在后台待久了、或者是被吊坠在后台叫起来的（那时候根本画不了）。所以每次回到前台都看一眼，不对就重新载入。
    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var web: WKWebView?
        var state = "off", finish = "white", mode = "lanyard", active = true
        private var loadedInBackground = false, loadedAt: Date?
        private var observer: NSObjectProtocol?

        override init() {
            super.init()
            observer = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.check() }
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

        func load() {
            guard let web, let u = Bundle.main.url(forResource: "pendant", withExtension: "html") else { return }
            loadedAt = nil
            web.loadFileURL(u, allowingReadAccessTo: u.deletingLastPathComponent())
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loadedAt = Date()
            loadedInBackground = UIApplication.shared.applicationState != .active
            // 开着的时候显卡资源被收走：页面自己重新载入
            webView.evaluateJavaScript("(function(){ var c = document.querySelector('canvas'); if (c) c.addEventListener('webglcontextlost', function(){ setTimeout(function(){ location.reload() }, 300) }); window.setState && setState('\(state)'); window.setFinish && setFinish('\(finish)'); window.setMode && setMode('\(mode)'); window.setActive && setActive(\(active)) })()")
        }

        /// 系统把网页的进程整个收走了：画面会是一片空白
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { log("吊坠模型的网页进程被系统收走了，重新载入"); load() }

        private func check() {
            guard let web, !web.isLoading, let at = loadedAt, Date().timeIntervalSince(at) > 1 else { return }
            if loadedInBackground { log("吊坠模型是在后台载入的，回到前台重新载入"); load(); return }
            let alive = "(function(){ try { var c = document.querySelector('canvas'); var g = c && c.getContext('webgl2'); return !!g && !g.isContextLost() } catch (e) { return false } })()"
            web.evaluateJavaScript(alive) { [weak self] ok, err in
                if err != nil || (ok as? Bool) != true { log("吊坠模型画不出来了，重新载入"); self?.load() }
            }
        }
    }
}

struct LinkSheet: View {
    @EnvironmentObject var pendant: Pendant
    @State private var confirmUnbind = false
    @State private var firmware = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(pendant.link == .connected ? "已连接" : pendant.link == .off ? "没连着" : "正在找吊坠…").font(.headline)
                            Text(pendant.link == .connected ? "\(pendant.name) · \(pendant.rssi.map { "\($0) dBm" } ?? "")" : String(localized: "吊坠的开关开了吗？离手机近一点")).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if pendant.link == .off { Button("连接") { pendant.connect() }.buttonStyle(.borderedProminent) }
                        else { Button("断开") { pendant.disconnect() }.buttonStyle(.bordered) }
                    }
                }
                if let msg = pendant.problem {
                    Section { Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote) }
                }
                if pendant.boundID == nil || (pendant.link != .connected && !pendant.nearby.filter { $0.id != pendant.boundID }.isEmpty) {
                    Section {
                        if pendant.nearby.isEmpty { Text("正在找附近的吊坠…打开吊坠开关，放到手机旁边").foregroundStyle(.secondary) }
                        ForEach(pendant.nearby.filter { $0.id != pendant.boundID }.sorted { $0.rssi > $1.rssi }) { n in
                            Button { pendant.bind(n.id) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(n.name).font(.headline).foregroundStyle(.primary)
                                        Text(!n.secure ? "旧固件 · 没加密" : n.owned ? "绑定过手机 · 是这台就能连上" : "可以添加 · 加密").font(.footnote)
                                            .foregroundStyle(n.secure && !n.owned ? Color.green : .secondary)
                                    }
                                    Spacer()
                                    Text(n.rssi > -60 ? "就在旁边" : n.rssi > -75 ? "附近" : "较远").font(.footnote).foregroundStyle(.secondary)
                                }
                            }   // 0.18：绑定过的也能点。分不清它认的是别人的手机还是这台（有两个吊坠时换过去就换不回来）；不是这台的话吊坠会拒绝，上面那行提示会说明
                        }
                    } header: { Text(pendant.boundID == nil ? "添加吊坠" : "附近还有这些吊坠 · 点一下换成它") } footer: { Text("第一次连会弹出「蓝牙配对请求」，点「配对」；只要配一次，以后靠近就自动连上。配对后这个吊坠只认你的手机。") }
                }
                Section("今天的记录") {
                    if pendant.events.isEmpty { Text("还没有记录").foregroundStyle(.secondary) }
                    ForEach(pendant.events) { e in
                        HStack { Text(e.at, style: .time).font(.footnote.monospacedDigit()).foregroundStyle(.secondary); Circle().fill(e.bad ? .red : .green).frame(width: 8, height: 8); Text(e.text) }
                    }
                }
                if pendant.boundID != nil {
                    Section {
                        LabeledContent("名字", value: pendant.name)
                        Button { firmware = true } label: {
                            LabeledContent("固件") {
                                HStack(spacing: 6) {
                                    Text(pendant.fw ?? String(localized: "连上后显示"))
                                    if let v = FirmwareUpdater.newer(than: pendant.fw) { Text("可以升级到 \(v)").foregroundStyle(Color.accentColor) }
                                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                            }
                        }.foregroundStyle(.primary)
                        LabeledContent("加密", value: pendant.secure == true ? String(localized: "已加密 · 只认这台手机") : pendant.secure == false ? String(localized: "没加密（旧固件）") : "—")
                        LabeledContent("声音格式", value: String(localized: "Opus · 16 kHz · 每秒 100 包"))
                        Button("解除绑定", role: .destructive) { confirmUnbind = true }
                    } header: { Text("这个吊坠") } footer: { Text("解除绑定后吊坠会忘掉这台手机，可以给别人添加。解除时吊坠要开着、在手机旁边。") }
                }
            }.navigationTitle("蓝牙连接").navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $firmware) { FirmwareSheet() }
            .confirmationDialog("解除和 \(pendant.name) 的绑定？", isPresented: $confirmUnbind, titleVisibility: .visible) {
                Button("解除绑定", role: .destructive) { pendant.unbind() }
            } message: { Text("之后要再用它，得重新添加；还要到 iPhone 设置 → 蓝牙 里忽略它。") }
            .onAppear { pendant.setNearbyScanning(true) }
            .onDisappear { pendant.setNearbyScanning(false) }
        }
    }
}

struct TransferSheet: View {
    @EnvironmentObject var store: ChunkStore
    @EnvironmentObject var link: ServerLink
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var context: ContextCollector
    var body: some View {
        NavigationStack {
            List {
                Section {
                    let s = app.day?.sent ?? [:]
                    LabeledContent("声音", value: app.day.map { "\(dur($0.recorded_ms)) · \(size(s["audio"] ?? 0))" } ?? "–")
                    LabeledContent("轨迹", value: app.day.map { String(localized: "\($0.track_n ?? 0) 个点 · \(size(s["track"] ?? 0))") } ?? "–")
                    LabeledContent("心率", value: app.day.map { String(localized: "\($0.hr_n ?? 0) 条 · \(size(s["hr"] ?? 0))") } ?? "–")
                    LabeledContent("移动方式", value: app.day.map { String(localized: "\(($0.motion ?? []).count) 段 · \(size(s["motion"] ?? 0))") } ?? "–")
                    LabeledContent("合计") { Text(app.day?.sent_bytes.map { size($0) } ?? "–").bold() }
                } header: { Text("今天传回家") } footer: { Text("声音、轨迹、心率各传各的，数字是家里的电脑今天实际收到的。") }
                Section {
                    LabeledContent("声音", value: store.pendingMs > 0 ? dur(store.pendingMs) : String(localized: "都传了"))
                    LabeledContent("轨迹", value: context.trackPending > 0 ? String(localized: "\(context.trackPending) 个点") : String(localized: "都传了"))
                    LabeledContent("心率", value: context.hrPending > 0 ? String(localized: "\(context.hrPending) 条") : String(localized: "都传了"))
                    LabeledContent("移动方式", value: context.motionPending > 0 ? String(localized: "\(context.motionPending) 条") : String(localized: "都传了"))
                    if let e = store.lastError { Text(e).font(.footnote).foregroundStyle(.orange) }
                    if let d = store.lastUpload { LabeledContent("上次传成功") { Text(d, style: .time) } }
                    Button(store.uploading ? "在传…" : "现在传") { store.kick(); context.flush() }.disabled(store.uploading || (store.pendingMs == 0 && context.trackPending == 0 && context.hrPending == 0 && context.motionPending == 0))
                    Button("删掉最近 10 分钟", role: .destructive) { store.deleteRecent() }
                } header: { Text("手机里还没传的") } footer: { Text("都是先存在手机里，家里说收到了才删。") }
                Section {
                    LabeledContent("现在走", value: link.summary.0)
                } header: { Text("家里的电脑") } footer: { Text("地址和钥匙在「设置 → 转录服务」里。") }
            }.navigationTitle("数据传输").navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// 0.11：首页切到手表时，下面换成手表自己的三块：心率 · 昨晚睡眠 · 今天（锻炼、日照、噪音）。
/// 没数据时不留空格子：说清楚是没授权、关了、没配对，还是手表没戴，以及怎么办。
struct WatchPanel: View {
    let day: DayData?
    @EnvironmentObject var context: ContextCollector
    @EnvironmentObject var app: AppModel
    @ObservedObject private var watch = WatchLink.shared

    private var t0: Int { Int(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000) }
    private var hrs: [HRPoint] { day?.hr ?? [] }

    var body: some View {
        VStack(spacing: 12) { heartCard; sleepCard; todayRow }
    }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) { c() }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: RoundedRectangle(cornerRadius: 14))
    }
    private func head(_ icon: String, _ color: Color, _ title: String, _ right: String?) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(color)
            Text(title).font(.system(size: 15, weight: .semibold))
            Spacer()
            if let right { Text(right).font(T.caption).foregroundStyle(Color.sub) }
        }
    }
    private func why(_ title: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.primary.opacity(0.75))
            Text(sub).font(.system(size: 12.5)).foregroundStyle(Color.sub).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 没有心率时为什么
    private var noHeart: (String, String)? {
        if !context.healthAsked { return (String(localized: "还没授权读心率"), String(localized: "点这里授权（苹果健康里的心率）。")) }
        if ContextCollector.off("hr") { return (String(localized: "心率关着"), String(localized: "在 设置 → 数据来源 里打开。")) }
        if watch.state == .notPaired || watch.state == .unsupported { return (String(localized: "这台手机没配对 Apple Watch"), String(localized: "配对后，手表量的心率会自动传过来。")) }
        if context.heart == nil && hrs.isEmpty { return (String(localized: "今天还没有心率"), String(localized: "手表没戴、没电，或手机一直锁着读不到（解锁后会补上）。")) }
        return nil
    }

    private var heartCard: some View {
        let stale = context.heartAt.map { Date().timeIntervalSince($0) > 2 * 3600 } ?? false
        return card {
            head("heart.fill", .red, String(localized: "心率"), context.heartAt.map { HomeView.ago($0) })
            if let n = noHeart {
                why(n.0, n.1)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(context.heart.map(String.init) ?? "—").font(.system(size: 30, weight: .bold).monospacedDigit()).foregroundStyle(stale ? Color.sub : Color.primary)
                    Text("次/分").font(T.caption).foregroundStyle(Color.sub)
                    Spacer()
                    if let lo = hrs.map(\.bpm).min(), let hi = hrs.map(\.bpm).max() {
                        Text(String(localized: "今天 \(Int(lo))–\(Int(hi))") + (day?.base_hr.map { String(localized: " · 平时静坐 \($0)") } ?? "")).font(T.caption).foregroundStyle(Color.sub)
                    }
                }
                if stale { Text("已经 \(Int(Date().timeIntervalSince(context.heartAt!) / 3600)) 小时没有新的心率：手表没戴或没电").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.orange) }
                else if hrs.count > 1 {
                    Spark(points: hrs.map { (Double($0.t - t0) / 86_400_000, $0.bpm) }, base: Double(day?.base_hr ?? 60)).frame(height: 30)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !context.healthAsked { context.askHealth() } }
    }

    private var sleepCard: some View {
        let now = nowMs()
        let run = (day?.sleep ?? []).filter { $0.b <= now }.max { $0.b < $1.b }
        return card {
            head("bed.double.fill", .indigo, run?.guess == true ? String(localized: "昨晚睡眠 · 推算") : String(localized: "昨晚睡眠"), run.map { "\(clock($0.a)) – \(clock($0.b))" })
            if let r = run, r.guess == true {
                Text("在床上约 \(r.asleep_min / 60) 小时 \(r.asleep_min % 60) 分").font(.system(size: 20, weight: .bold).monospacedDigit())
                Text("没戴手表：按手机什么时候不动、充电、第一次走动推算的，比真睡着的长一点。戴着睡才有深睡和醒来次数。").font(T.caption).foregroundStyle(Color.sub)
            } else if let r = run {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(r.asleep_min / 60) 小时 \(r.asleep_min % 60) 分").font(.system(size: 20, weight: .bold).monospacedDigit())
                    Spacer()
                    Text([r.stages["深睡"].map { String(localized: "深睡 \($0) 分") }, r.wake_n.flatMap { $0 > 0 ? String(localized: "醒来 \($0) 次") : nil }].compactMap { $0 }.joined(separator: " · "))
                        .font(T.caption).foregroundStyle(Color.sub)
                }
            } else if ContextCollector.off("sleep") {
                why(String(localized: "睡眠关着"), String(localized: "在 设置 → 数据来源 里打开。"))
            } else {
                why(String(localized: "昨晚没记到睡眠"), String(localized: "戴着手表睡觉才有；早上手表同步到手机后出现。"))
            }
        }
    }

    private var todayRow: some View {
        let w = day?.workouts ?? []
        let wm = w.reduce(0) { $0 + ($1.b - $1.a) } / 60000
        return Button { app.tab = 1 } label: {
            HStack(spacing: 0) {
                stat(w.isEmpty ? "—" : String(localized: "\(wm) 分"), w.count == 1 ? displayName(w[0].name) : w.isEmpty ? String(localized: "锻炼") : String(localized: "锻炼 \(w.count) 次"))
                stat(day?.extra?.sun_min.map { String(localized: "\($0) 分") } ?? "—", String(localized: "日照"))
                stat(day?.extra?.noise.map { String(localized: "\(Int($0.avg)) 分贝") } ?? "—", String(localized: "环境噪音"))
            }
            .padding(.vertical, 12).background(Color.card, in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).foregroundStyle(.primary)
    }
    private func stat(_ v: String, _ l: String) -> some View {
        VStack(spacing: 3) {
            Text(v).font(.system(size: 17, weight: .semibold).monospacedDigit()).foregroundStyle(v == "—" ? Color.sub : Color.primary)
            Text(l).font(.system(size: 12)).foregroundStyle(Color.sub).lineLimit(1)
        }.frame(maxWidth: .infinity)
    }
}
