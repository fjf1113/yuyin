import MapKit
import SwiftUI

/// 第二栏：这一天按场景排下来（在家 / 办公室 / 路上…），每个场景里是转出来的话。点一个场景进「阅读」，右上角能回放和换日子。
struct TimelineView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var store: ChunkStore
    @State private var picking = Config.arg("-cal") != nil            // 截图用：-cal 1 直接打开日历
    @State private var reading: ReadTarget? = Config.arg("-read") != nil ? ReadTarget(focus: nil) : nil     // 截图用：-read 1 直接打开阅读
    @State private var replay = false
    @AppStorage("onlyMe") private var onlyMe = false
    struct ReadTarget: Identifiable { let focus: Int?; var id: Int { focus ?? 0 } }

    var isToday: Bool { Calendar.current.isDateInToday(app.date) }
    var title: String { L10n.date(app.date, zh: "M 月 d 日 EEE", en: "MMMdEEE") }
    /// 手里这份数据是不是正在看的这一天的（换日子后旧的那份先不画）。
    var day: DayData? { app.day.flatMap { $0.date == app.dateKey ? $0 : nil } }
    var scenes: [DayScene] { day?.dayScenes(onlyMe: onlyMe) ?? [] }

    var body: some View {
        let sc = scenes
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if store.pendingMs > 0 {
                    Label("还有 \(dur(store.pendingMs)) 在手机里，传回家才会转成文字", systemImage: "clock")
                        .font(.footnote).foregroundStyle(.black).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(red: 1, green: 0.97, blue: 0.91), in: RoundedRectangle(cornerRadius: 12))
                }
                if let d = day, !sc.isEmpty {
                    DayStrip(scenes: sc, date: app.date, live: isToday) { reading = ReadTarget(focus: $0) }
                    VStack(spacing: 0) {
                        ForEach(Array(sc.enumerated()), id: \.element.id) { i, s in
                            SceneRow(scene: s, first: i == 0, last: i == sc.count - 1, live: isToday && i == sc.count - 1 && d.last_ms.map { nowMs() - $0 < 5 * 60_000 } == true) {
                                if s.hasTalk { reading = ReadTarget(focus: s.a) }
                            }
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        if day == nil && app.dayError == nil { ProgressView() }
                        else {
                            Image(systemName: "text.bubble").font(.system(size: 32, weight: .light))
                            Text(day == nil ? "现在读不到这一天" : isToday ? "今天还没录到说话" : "这一天没有记录").font(.system(size: 16, weight: .semibold))
                            if isToday && day != nil { Text("戴上吊坠、开着 App，说的话几分钟后出现在这里").font(.footnote) }
                        }
                    }.foregroundStyle(Color.sub).frame(maxWidth: .infinity).padding(.top, 90)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 24)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .task(id: app.dateKey) {                                      // 看今天：3 秒问一次家里（没变化时家里只回一句话）；看以前的：慢一点
            while !Task.isCancelled { await app.refresh(); try? await Task.sleep(nanoseconds: isToday || day == nil ? 3_000_000_000 : 20_000_000_000) }
        }
        .sheet(isPresented: $picking) {
            CalendarSheet(selected: app.date) { pick($0) }.presentationDetents([.fraction(0.64), .large])
        }
        .fullScreenCover(item: $reading) { r in ReaderView(date: app.date, scenes: scenes, focus: r.focus) }
        .fullScreenCover(isPresented: $replay) {
            NavigationStack {
                Group { if let d = day { ReplayView(day: d, live: isToday && !app.demoDay).id(d.date) } }
                    .navigationTitle(String(localized: "回放 · \(title)")).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { replay = false } } }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 26, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
                    .onLongPressGesture(minimumDuration: 1.2) {           // 长按日期：切到演示数据 / 切回真数据
                        app.demoDay.toggle(); app.day = nil
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        Task { await app.refresh() }
                    }
                if let d = day {
                    Text(verbatim: String(localized: "录了 \(dur(d.recorded_ms))") + " · " + String(localized: "\(d.clear) 句") + ((d.track_km ?? 0) >= 0.1 ? " · " + String(localized: "走了 \(String(format: "%.1f", d.track_km!)) 公里") : ""))
                        .font(.footnote).foregroundStyle(Color.sub)
                } else if let e = app.dayError {
                    Text(e).font(.footnote).foregroundStyle(.orange)
                }
            }
            Spacer()
            if !isToday {
                Button("今天") { pick(Date()) }.font(.system(size: 15, weight: .semibold)).buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
            Menu {
                Button { reading = ReadTarget(focus: nil) } label: { Label("读全天的文字", systemImage: "book") }
                Button { replay = true } label: { Label("回放（地图、心率）", systemImage: "play.circle") }
                Toggle("只看我说的", isOn: $onlyMe)
            } label: { Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).frame(width: 26, height: 26) }
                .buttonStyle(.bordered).buttonBorderShape(.circle).disabled(day == nil)
            Button { picking = true } label: { Image(systemName: "calendar").font(.system(size: 17, weight: .semibold)).frame(width: 26, height: 26) }
                .buttonStyle(.bordered).buttonBorderShape(.circle).accessibilityLabel("选日期")
        }.padding(.top, 10)
    }

    func pick(_ d: Date) {
        guard !Calendar.current.isDate(d, inSameDayAs: app.date) else { return }
        app.date = d; app.day = nil
    }
}

/// 一天 24 小时的一条：每个场景一块颜色，有话的地方深一点。点一块就去读那个场景。
struct DayStrip: View {
    let scenes: [DayScene]
    let date: Date
    let live: Bool
    var onTap: (Int) -> Void
    var body: some View {
        let t0 = Calendar.current.startOfDay(for: date).timeIntervalSince1970 * 1000
        let a = Double(scenes.first.map { $0.start } ?? Int(t0)), b = Double(live ? max(nowMs(), scenes.last?.end ?? 0) : (scenes.last?.end ?? Int(t0 + 86_400_000)))
        let lo = max(t0, floor((a - t0) / 3_600_000) * 3_600_000 + t0), hi = min(t0 + 86_400_000, ceil((b - t0) / 3_600_000) * 3_600_000 + t0)
        let w = max(1, hi - lo)
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.line.opacity(0.35))
                    ForEach(scenes) { s in
                        let x = (Double(s.start) - lo) / w * g.size.width, ww = max(3, Double(s.end - s.start) / w * g.size.width)
                        RoundedRectangle(cornerRadius: 3).fill(s.tint.opacity(s.hasTalk ? 0.9 : 0.35))
                            .frame(width: ww, height: 14).offset(x: x)
                            .onTapGesture { if s.hasTalk { onTap(s.a) } }
                    }
                }
            }.frame(height: 14).clipShape(Capsule())
            HStack {
                Text(clock(Int(lo))); Spacer(); Text(clock(Int(lo + w / 2))); Spacer(); Text(live && hi >= Double(nowMs()) ? String(localized: "现在") : clock(Int(hi)))
            }.font(.system(size: 11).monospacedDigit()).foregroundStyle(Color.sub)
        }
        .padding(14).background(Color.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// 时间轴上的一个场景：左边时刻和竖线，右边一张卡（AI 起的标题、几句话预览）。没说话的场景只占一行。
struct SceneRow: View {
    let scene: DayScene
    let first: Bool, last: Bool, live: Bool
    var onTap: () -> Void
    var body: some View {
        let s = scene
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 4) {
                Text(clock(s.start)).font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Color.primary.opacity(0.8))
                Rectangle().fill(Color.line).frame(width: 1.2).opacity(last ? 0 : 1)
            }.frame(width: 44)
            if s.hasTalk {
                Button(action: onTap) { card(s) }.buttonStyle(PressStyle())
                    .padding(.bottom, 14)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: s.icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(s.tint)
                    Text(displayName(s.name)).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.primary.opacity(0.75)).lineLimit(1)
                    Text(span(s.end - s.start)).font(.system(size: 13)).foregroundStyle(Color.sub)
                    Spacer()
                }.padding(.top, 1).padding(.bottom, 18)
            }
        }
    }

    private func card(_ s: DayScene) -> some View {
        let preview = s.lines.filter { $0.hide != true && $0.low != true }
        let pick = live ? Array(preview.suffix(3)) : Array(preview.prefix(3))
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: s.icon).font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 24, height: 24).background(s.tint, in: RoundedRectangle(cornerRadius: 7))
                Text(displayName(s.name) + (s.place.map { " · " + displayName($0) } ?? "")).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(s.tint).lineLimit(1)
                Spacer(minLength: 4)
                if live { Text("进行中").font(.system(size: 11, weight: .bold)).foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 2).background(Color.red, in: Capsule()) }
                Text(span(s.end - s.start)).font(.system(size: 12.5)).foregroundStyle(Color.sub)
            }
            if let t = s.ai { Text(t).font(.system(size: 18, weight: .bold)).foregroundStyle(.primary).multilineTextAlignment(.leading) }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(pick) { l in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(l.who == "me" ? "我" : l.who == "other" ? "别人" : "·").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(l.who == "me" ? Color.tint : Color.sub).frame(width: 26, alignment: .leading)
                        Text(l.text).font(.system(size: 15.5)).foregroundStyle(Color.primary.opacity(0.85)).lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
                if pick.isEmpty { Text("有人说话，听不清").font(.system(size: 15)).foregroundStyle(Color.sub) }
            }
            HStack {
                Text(([String(localized: "\(s.segments.count) 段对话"), String(localized: "\(s.clear) 句")] + (s.mine > 0 ? [String(localized: "我说了 \(s.mine) 句")] : [])).joined(separator: " · ")).font(.system(size: 12.5)).foregroundStyle(Color.sub)
                Spacer()
                Text("读全文").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.tint)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(Color.tint)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.98 : 1).opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// 日历：一个月一页，有记录的日子下面有点。点一下就去那天。
struct CalendarSheet: View {
    let selected: Date
    let onPick: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var month: Date
    @State private var marks: [String: Mark] = [:]
    @State private var failed = false
    struct Mark { var sentences = 0, recorded = 0, track = 0, hr = 0 }

    private static var cal: Calendar { var c = Calendar(identifier: .gregorian); c.firstWeekday = 2; return c }      // 周一打头
    private static func key(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: d) }

    init(selected: Date, onPick: @escaping (Date) -> Void) {
        self.selected = selected; self.onPick = onPick
        _month = State(initialValue: Self.cal.date(from: Self.cal.dateComponents([.year, .month], from: selected)) ?? selected)
    }

    /// 这个月的格子：前面空几格，后面是每一天。
    private var cells: [Date?] {
        let c = Self.cal, n = c.range(of: .day, in: .month, for: month)?.count ?? 30
        let lead = (c.component(.weekday, from: month) - c.firstWeekday + 7) % 7
        return Array(repeating: nil, count: lead) + (0..<n).map { c.date(byAdding: .day, value: $0, to: month) }
    }
    private var monthTitle: String { L10n.date(month, zh: "yyyy 年 M 月", en: "yMMMM") }
    private var isThisMonth: Bool { Self.cal.isDate(month, equalTo: Date(), toGranularity: .month) }
    private var monthTotal: (days: Int, sentences: Int, ms: Int) {
        let p = String(Self.key(month).prefix(7)), ms = marks.filter { $0.key.hasPrefix(p) }.values
        return (ms.filter { $0.sentences > 0 || $0.recorded > 0 }.count, ms.reduce(0) { $0 + $1.sentences }, ms.reduce(0) { $0 + $1.recorded })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: 6) {
                    ForEach(Array(weekdayLetters().enumerated()), id: \.offset) { Text($0.element).font(.system(size: 12)).foregroundStyle(Color.sub) }
                    ForEach(Array(cells.enumerated()), id: \.offset) { _, d in
                        if let d { cell(d) } else { Color.clear.frame(height: 46) }
                    }
                }
                let t = monthTotal
                Text(failed ? String(localized: "现在连不上家里，哪些天有记录看不到；日子照样能点。") : t.days == 0 ? String(localized: "这个月还没有录音。") : String(localized: "这个月 \(t.days) 天有录音 · 共 \(dur(t.ms)) · \(t.sentences) 句"))
                    .font(.footnote).foregroundStyle(Color.sub).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
                HStack(spacing: 14) {
                    HStack(spacing: 5) { Circle().fill(Color.tint).frame(width: 6, height: 6); Text("有转出来的话") }
                    HStack(spacing: 5) { Circle().fill(Color.sub.opacity(0.55)).frame(width: 6, height: 6); Text("只有轨迹或心率") }
                    Spacer()
                }.font(.system(size: 12)).foregroundStyle(Color.sub).padding(.horizontal, 6)
                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Button { shift(-1) } label: { Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold)).frame(width: 30, height: 30) }
                        Text(monthTitle).font(.system(size: 17, weight: .bold)).monospacedDigit().frame(minWidth: 112)
                        Button { shift(1) } label: { Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).frame(width: 30, height: 30) }.disabled(isThisMonth)
                    }
                }
                ToolbarItem(placement: .topBarLeading) { Button("今天") { onPick(Date()); dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
        .task {
            for _ in 0..<5 {                                          // 刚打开 App 时地址还在试，多问几次
                if let o = try? await Server.call("/v1/days"), let days = o["days"] as? [String: [String: Any]] {
                    marks = days.mapValues { Mark(sentences: $0["sentences"] as? Int ?? 0, recorded: $0["recorded_ms"] as? Int ?? 0, track: $0["track"] as? Int ?? 0, hr: $0["hr"] as? Int ?? 0) }
                    failed = false
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            failed = !Config.demo
        }
    }

    private func cell(_ d: Date) -> some View {
        let c = Self.cal, mk = marks[Self.key(d)], future = d > Date()
        let on = c.isDate(d, inSameDayAs: selected), today = c.isDateInToday(d)
        let dot: Color = (mk?.sentences ?? 0) > 0 ? .tint : ((mk?.track ?? 0) + (mk?.hr ?? 0) + (mk?.recorded ?? 0)) > 0 ? Color.sub.opacity(0.55) : .clear
        return Button { onPick(d); dismiss() } label: {
            VStack(spacing: 3) {
                Text("\(c.component(.day, from: d))").font(.system(size: 17, weight: on || today || (mk?.sentences ?? 0) > 0 ? .semibold : .regular))
                    .foregroundStyle(on ? Color.white : future ? Color.sub.opacity(0.4) : today ? Color.tint : Color.primary)
                    .frame(width: 36, height: 36).background(on ? Color.tint : Color.clear, in: Circle())
                Circle().fill(dot).frame(width: 5, height: 5)
            }.frame(maxWidth: .infinity).frame(height: 46).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(future)
    }
    private func shift(_ n: Int) { month = Self.cal.date(byAdding: .month, value: n, to: month) ?? month }
}

/// 一句话前面的小标签：我 / 人物画像名 / 别人。没标过就不占地方。
struct WhoTag: View {
    let who: String?
    @ObservedObject private var personaStore = MoloPersonaStore.shared
    var body: some View {
        if let who, let label = personaStore.displayName(for: who) {
            let isMe = who == "me"
            let isNamed = !isMe && who != "other"
            Text(label).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isMe ? Color.white : isNamed ? V5.accent : Color.sub)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(isMe ? Color.tint : isNamed ? V5.accentSoft : Color.soft, in: Capsule())
                .padding(.top, 2)
        }
    }
}

/// 一周七天的单字（周一打头）：中文「一 二 … 日」，英文「M T W …」，跟着界面语言。
func weekdayLetters() -> [String] {
    if L10n.zh { return ["一", "二", "三", "四", "五", "六", "日"] }
    var c = Calendar(identifier: .gregorian); c.locale = L10n.locale
    let s = c.veryShortStandaloneWeekdaySymbols        // 周日打头
    return Array(s[1...]) + [s[0]]
}

/// WGS-84 → GCJ-02（只在中国境内换算）。
func gcj(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
    guard lon > 72.004, lon < 137.8347, lat > 0.8293, lat < 55.8271 else { return .init(latitude: lat, longitude: lon) }
    let a = 6378245.0, ee = 0.00669342162296594323, x = lon - 105, y = lat - 35
    var dLat = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
    dLat += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
    dLat += (20 * sin(y * .pi) + 40 * sin(y / 3 * .pi)) * 2 / 3
    dLat += (160 * sin(y / 12 * .pi) + 320 * sin(y * .pi / 30)) * 2 / 3
    var dLon = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
    dLon += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
    dLon += (20 * sin(x * .pi) + 40 * sin(x / 3 * .pi)) * 2 / 3
    dLon += (150 * sin(x / 12 * .pi) + 300 * sin(x / 30 * .pi)) * 2 / 3
    let rad = lat / 180 * .pi, magic = 1 - ee * sin(rad) * sin(rad), sq = sqrt(magic)
    dLat = dLat * 180 / ((a * (1 - ee)) / (magic * sq) * .pi)
    dLon = dLon * 180 / (a / sq * cos(rad) * .pi)
    return .init(latitude: lat + dLat, longitude: lon + dLon)
}
