import MapKit
import SwiftUI

/// 第二栏「记录」。0.13 换成精简版（原型 /p/yuyin-trust-0293ce/，用户 12-03 定的）：
/// 一天 = 一句话 + 「比平时…」+ 两行入口（要处理的、缺数据的）+ 时间条 + 几行（DayLite.swift）；
/// 一段 = 一句话 + 最多两件值得注意的 + 建议 + 一行依据（点了才看心率、地图、谁说了多少）。地图回放挪进右上角菜单。
struct RecordView: View {
    @EnvironmentObject var app: AppModel
    @State private var path: [Int] = []
    @State private var picking = Config.arg("-cal") != nil
    @State private var gap: GapItem?
    @State private var showMarkEditor = false
    @State private var editingMark: MoloContextMark? = nil
    @State private var dayMarks: [MoloContextMark] = []
    @State private var markToast: String? = nil
    @ObservedObject private var markQ = MoloMarkQueue.shared
    struct GapItem: Identifiable { let a: Int, b: Int; var id: Int { a } }
    @State private var lens: Lens = UserDefaults.standard.object(forKey: "todayFocusOnly") as? Bool == false ? .all : .focus
    @AppStorage("xrayMode") private var xray = false

    var isToday: Bool { Calendar.current.isDateInToday(app.date) }
    var day: DayData? { app.day.flatMap { $0.date == app.dateKey ? $0 : nil } }
    var scenes: [DayScene] { day == nil ? [] : app.scenes }          // 在 AppModel 里算好的，不在这里每次重算
    private var combinedMarks: [MoloContextMark] { markQ.merged(server: dayMarks, for: app.dateKey) }

    var body: some View {
        let _ = Config.arg("-perf") != nil ? Self._printChanges() : ()
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if let t = markToast {
                        Text(t).font(.system(size: 12.5, weight: .medium)).foregroundStyle(V5.amber)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(V5.amberSoft, in: RoundedRectangle(cornerRadius: 12))
                    }
                    PendingBanner()
                    if let at = app.dayStale, day != nil { StaleBanner(at: at) { Task { await app.refresh() } } }
                    if let d = day, !scenes.isEmpty {
                        TodayStream(
                            day: d, scenes: scenes, isToday: isToday, lens: $lens, xray: xray,
                            marks: combinedMarks,
                            open: { a in path.append(a) },
                            fillGap: { a, b in gap = GapItem(a: a, b: b) },
                            onTapMark: { mk in editingMark = mk },
                            onDeleteMark: { mk in Task { await deleteMark(mk) } }
                        )
                    } else {
                        if !combinedMarks.isEmpty {
                            MoloMarksOnlyTimeline(
                                marks: combinedMarks,
                                onTapMark: { mk in editingMark = mk },
                                onDeleteMark: { mk in Task { await deleteMark(mk) } }
                            )
                        }
                        EmptyDay(loading: day == nil && app.dayError == nil, error: day == nil ? app.dayError : nil, isToday: isToday) { Task { await app.refresh() } }
                    }
                }.padding(.horizontal, 18).padding(.bottom, 40)
            }
            .background(V5Background())
            .navigationDestination(for: Int.self) { a in EpisodeView(date: app.dateKey, a: a) }
            .toolbar(.hidden, for: .navigationBar)
        }
        .task(id: app.dateKey) {
            await loadDayMarks()
            while !Task.isCancelled { await app.refresh(); try? await Task.sleep(nanoseconds: isToday || day == nil ? 3_000_000_000 : 20_000_000_000) }
        }
        .sheet(isPresented: $picking) { MonthCalendarSheet(selected: app.date) { pick($0) }.presentationDetents([.fraction(0.64), .large]) }
        .sheet(item: $gap) { g in GapSheet(date: app.dateKey, a: g.a, b: g.b) { Task { await app.refresh() } }.presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showMarkEditor) { MoloMarkEditorSheet(defaultDate: app.date) { Task { await loadDayMarks() } }.presentationDetents([.large]) }
        .sheet(item: $editingMark) { mk in MoloMarkEditorSheet(editingMark: mk) { Task { await loadDayMarks() } }.presentationDetents([.large]) }
        .onAppear { openPending() }
        .onChange(of: app.openScene) { _, _ in openPending() }
        .onChange(of: scenes.count) { _, n in      // 截图用：-ep 4 打开第 5 段的详情
            if let i = Config.arg("-ep"), path.isEmpty, n > Int(i) { path = [scenes[Int(i)].a] }
            openPending()
        }
        .onChange(of: xray) { _, on in UIImpactFeedbackGenerator(style: .light).impactOccurred(); _ = on }
        .onChange(of: markQ.syncNonce) { _, _ in Task { await loadDayMarks() } }
    }

    /// 设备页点了曲线上的一段 / 标记：等这一天的场景到了就打开那一段
    private func openPending() {
        guard let a = app.openScene, !scenes.isEmpty, app.dateKey == AppModel.key(Date()) else { return }
        let hit = scenes.first { $0.a == a } ?? scenes.first { $0.a <= a && a < $0.b } ?? scenes.min { abs($0.a - a) < abs($1.a - a) }
        app.openScene = nil
        if let s = hit { path = [s.a] }
    }

    private var title: String {
        if isToday { return String(localized: "今天") }
        if Calendar.current.isDateInYesterday(app.date) { return String(localized: "昨天") }
        return L10n.date(app.date, zh: "EEEE", en: "EEEE")
    }
    private var pill: String { L10n.date(app.date, zh: "M月d日", en: "MMMd") }

    /// 顶栏：今天 · 日历胶囊 · 轻量新增标记 · ◎ X-Ray（长按「今天」1 秒切演示数据，录屏用）
    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title).font(.system(size: 30, weight: .bold)).foregroundStyle(V5.ink)
                .onLongPressGesture(minimumDuration: 1.2) { app.demoDay.toggle(); app.day = nil; Task { await app.refresh() } }
            Button { picking = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "calendar").font(.system(size: 12, weight: .semibold))
                    Text(pill).font(.system(size: 13, weight: .semibold))
                    Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).opacity(0.5)
                }.foregroundStyle(V5.ink).padding(.horizontal, 11).padding(.vertical, 6).porcelain(14)
            }.buttonStyle(.plain)
            Spacer()
            Button { showMarkEditor = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(V5.accent)
                    .frame(width: 30, height: 30)
                    .background(V5.accentSoft, in: Circle())
            }.buttonStyle(.plain)
            Button { withAnimation(.easeInOut(duration: 0.2)) { xray.toggle() } } label: {
                Text(xray ? "◉ 透视" : "◎ X-Ray").font(.system(size: 12.5, weight: .bold)).foregroundStyle(xray ? .white : V5.xray)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(xray ? AnyShapeStyle(V5.xray) : AnyShapeStyle(V5.xraySoft), in: Capsule())
            }.buttonStyle(.plain)
        }.padding(.top, 8)
    }

    private func deleteMark(_ mk: MoloContextMark) async {
        let synced = await MoloMarkQueue.shared.deleteMark(mk)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        dayMarks.removeAll { $0.mark_id == mk.mark_id }
        if synced {
            markToast = nil
            await loadDayMarks()
        } else {
            markToast = "已从列表移除，回家连 Wi-Fi 后会自动同步删除 M1 记录"
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            markToast = nil
        }
    }

    private func loadDayMarks() async {
        let reqDate = app.dateKey
        if dayMarks.contains(where: { $0.date != reqDate }) {
            dayMarks = []
        }
        if let resp = try? await MoloAPI.get("/v1/molo/marks?date=\(reqDate)", as: MoloMarksResp.self, timeout: 8),
           let list = resp.marks {
            guard app.dateKey == reqDate else { return }
            dayMarks = list
        } else {
            guard app.dateKey == reqDate else { return }
            dayMarks = []
        }
    }

    func pick(_ d: Date) {
        guard !Calendar.current.isDate(d, inSameDayAs: app.date) else { return }
        app.date = d; app.day = nil; dayMarks = []; path = []
    }
}

// MARK: 一周的日期条

struct WeekStrip: View {
    let date: Date
    let marks: [String: Int]
    var onPick: (Date) -> Void
    var body: some View {
        var cal = Calendar(identifier: .gregorian); cal.firstWeekday = 2
        let start = cal.dateInterval(of: .weekOfYear, for: date)?.start ?? date
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { i in
                let d = cal.date(byAdding: .day, value: i, to: start)!
                let on = cal.isDate(d, inSameDayAs: date), future = d > Date()
                Button { if !future { onPick(d) } } label: {
                    VStack(spacing: 3) {
                        Text(weekdayLetters()[i]).font(.system(size: 11)).foregroundStyle(on ? Color.white.opacity(0.85) : Color.sub)
                        Text("\(cal.component(.day, from: d))").font(.system(size: 17, weight: .semibold)).foregroundStyle(on ? Color.white : future ? Color.sub.opacity(0.5) : Color.primary)
                        Circle().fill((marks[f.string(from: d)] ?? 0) > 0 ? (on ? Color.white : Color.tint) : Color.clear).frame(width: 4, height: 4)
                    }.frame(maxWidth: .infinity).padding(.vertical, 6)
                    .background(on ? Color.tint : Color.clear, in: RoundedRectangle(cornerRadius: 14))
                }.buttonStyle(.plain)
            }
        }
    }
}

// MARK: AI 看这一天

struct DayHeadCard: View {
    let ai: DayAI, day: DayData, scenes: [DayScene]
    var body: some View {
        let talkMin = scenes.reduce(0) { $0 + $1.talkMs } / 60000
        let rides = scenes.filter { $0.name.contains("驾乘") }
        let hrs = (day.hr ?? []).map(\.bpm)
        VStack(alignment: .leading, spacing: 8) {
            Label("AI 看这一天", systemImage: "sparkles").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color.purple)
            Text(ai.headline).font(.system(size: 19, weight: .bold))
            ForEach(ai.highlights ?? [], id: \.self) { h in
                HStack(alignment: .firstTextBaseline, spacing: 8) { Circle().fill(Color.purple.opacity(0.7)).frame(width: 5, height: 5); Text(h).font(.system(size: 14)).foregroundStyle(Color.primary.opacity(0.8)) }
            }
            Divider().padding(.vertical, 4)
            HStack(spacing: 0) {
                stat(String(localized: "\(talkMin) 分"), "有人说话")
                stat(String(localized: "\(rides.count) 趟"), "驾乘 \(rides.reduce(0) { $0 + ($1.b - $1.a) } / 60000) 分")
                stat(hrs.isEmpty ? "—" : "\(Int(hrs.min()!))–\(Int(hrs.max()!))", "心率")
            }
        }.padding(14).background(Color.card, in: RoundedRectangle(cornerRadius: 18))
    }
    private func stat(_ v: String, _ l: LocalizedStringKey) -> some View {
        VStack(spacing: 2) { Text(v).font(.system(size: 17, weight: .semibold).monospacedDigit()); Text(l).font(.system(size: 11.5)).foregroundStyle(Color.sub) }.frame(maxWidth: .infinity)
    }
}

// MARK: 一天的地图 + 0–24 点拖动 / 播放

struct DayMapCard: View, Equatable {
    let day: DayData, scenes: [DayScene], live: Bool
    var open: (Int) -> Void
    @State private var m: Double = -1           // 当天第几分钟
    @State private var playing = false
    @State private var camera: MapCameraPosition = .automatic
    @State private var segs: [Seg] = []         // 每段的轨迹（切好、抽稀过的），数据变了才重切
    @State private var T: [(Double, CLLocationCoordinate2D)] = []
    struct Seg: Identifiable { let id: Int; let tint: Color; let pts: [(Double, CLLocationCoordinate2D)] }
    // 0.12：播放只播在动的部分（用户 12-01：大部分时间没在动，按钟点播放要在原地等很久）
    @State private var moving: [(Double, Double)] = []     // 在动的时间段（当天第几分钟）
    @State private var hold = 0                             // 停留处还要停几拍（一拍 50 毫秒）
    @State private var holdText: String?                    // 「办公室 · 停了 6 小时 10 分，跳过」
    @State private var after: Double?                       // 停完跳到哪一分钟（nil = 播完了）

    /// 家里的数据没变就不重画（地图重画很费，以前吊坠连着时每秒都画一遍）
    static func == (l: DayMapCard, r: DayMapCard) -> Bool { l.day.date == r.day.date && l.day.rev == r.day.rev && l.live == r.live && l.scenes == r.scenes }
    private var sig: String { "\(day.date)|\(day.rev ?? "")|\(scenes.count)" }
    private func build() {
        let all = track
        T = all
        segs = scenes.compactMap { s in
            let a = minute(s.a) - 1, b = minute(s.b) + 1
            var pts = all.filter { $0.0 >= a && $0.0 <= b }
            if pts.count > 160 { let k = pts.count / 160 + 1; pts = pts.enumerated().filter { $0.offset % k == 0 || $0.offset == pts.count - 1 }.map(\.element) }
            return pts.count > 1 ? Seg(id: s.a, tint: s.tint, pts: pts) : nil
        }
        moving = Self.movingSpans(all, motion: (day.motion ?? []).map { (minute($0.a), minute($0.b), $0.kind) })
    }

    /// 在动的时间段：轨迹上真的挪了地方（两点隔不到 5 分钟、相距 60 米以上、每秒 0.6 米以上，排除定位漂），
    /// 加上手机判断的驾乘 / 骑车（车上轨迹点可能稀）。隔不到 3 分钟的并成一段，不到 1 分钟的不要。
    static func movingSpans(_ T: [(Double, CLLocationCoordinate2D)], motion: [(Double, Double, String)]) -> [(Double, Double)] {
        var iv: [(Double, Double)] = []
        for (p, q) in zip(T, T.dropFirst()) where q.0 - p.0 <= 5 {
            let d = CLLocation(latitude: p.1.latitude, longitude: p.1.longitude).distance(from: CLLocation(latitude: q.1.latitude, longitude: q.1.longitude))
            if d > 60 && d / max(1, (q.0 - p.0) * 60) > 0.6 { iv.append((p.0, q.0)) }
        }
        for r in motion where (r.2 == "automotive" || r.2 == "cycling") && r.1 - r.0 >= 2 { iv.append((r.0, r.1)) }
        var out: [(Double, Double)] = []
        for x in iv.sorted(by: { $0.0 < $1.0 }) {
            if let l = out.last, x.0 - l.1 <= 3 { out[out.count - 1].1 = max(l.1, x.1) } else { out.append(x) }
        }
        return out.filter { $0.1 - $0.0 >= 1 }
    }

    private var t0: Int { Int(Calendar.current.startOfDay(for: dayDate).timeIntervalSince1970 * 1000) }
    private var dayDate: Date { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.date(from: day.date) ?? Date() }
    private var track: [(Double, CLLocationCoordinate2D)] { (day.track ?? []).map { (Double($0.t - t0) / 60000, gcj($0.lat, $0.lon)) } }
    private func minute(_ ms: Int) -> Double { Double(ms - t0) / 60000 }

    var body: some View {
        let _ = Config.arg("-perf") != nil ? Self._printChanges() : ()
        let cur = sceneAt(m)
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("一天").font(.system(size: 15, weight: .semibold)); Spacer(); Text(moving.isEmpty ? "拖动看一天的每个时刻" : "播放只走路上，停着的地方跳过").font(.system(size: 12)).foregroundStyle(Color.sub) }
            if T.count > 1 {
                Map(position: $camera) {
                    ForEach(segs) { s in
                        MapPolyline(coordinates: s.pts.map(\.1)).stroke(s.tint.opacity(0.3), lineWidth: 4)
                        let done = s.pts.prefix { $0.0 <= m }
                        if done.count > 1 { MapPolyline(coordinates: done.map(\.1)).stroke(s.tint, lineWidth: 4) }
                    }
                    if let p = position(T, m) {
                        Annotation("", coordinate: p) {
                            Circle().fill(cur?.tint ?? Color.tint).frame(width: 16, height: 16).overlay(Circle().stroke(.white, lineWidth: 3)).shadow(radius: 3)
                        }
                    }
                }
                .mapStyle(.standard(pointsOfInterest: .excludingAll))
                .frame(height: 220).clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(alignment: .bottom) {
                    if let t = holdText {
                        Label(t, systemImage: "forward.fill").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7).background(Color.black.opacity(0.72), in: Capsule()).padding(.bottom, 10)
                            .transition(.opacity)
                    }
                }
            }
            HStack(spacing: 10) {
                Button { togglePlay() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 34, height: 34).background(playing ? Color.primary : Color.tint, in: Circle())
                }
                Text(hm24(m)).font(.system(size: 22, weight: .bold).monospacedDigit()).frame(width: 64, alignment: .leading)
                if let s = cur {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(displayName(s.name)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(s.tint).lineLimit(1)
                            if let h = hrAt(m) { Text("♥ \(h)").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.red) }
                            Spacer(minLength: 2)
                            Button("看这段 ›") { open(s.a) }.font(.system(size: 12.5, weight: .semibold))
                        }
                        Text(s.doing).font(.system(size: 12.5)).foregroundStyle(Color.primary.opacity(0.75)).lineLimit(1)
                    }
                } else { Text("这时候没有记录").font(.system(size: 12.5)).foregroundStyle(Color.sub); Spacer() }
            }
            Scrubber(day: day, scenes: scenes, t0: t0, moving: moving, m: $m) { stop() }
            HStack { ForEach(["00:00", "06:00", "12:00", "18:00", "24:00"], id: \.self) { Text($0); if $0 != "24:00" { Spacer() } } }
                .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Color.sub)
        }
        .padding(14).background(Color.card, in: RoundedRectangle(cornerRadius: 18))
        .onAppear { if m < 0 { m = live ? minute(nowMs()) : (scenes.first { $0.hasTalk }.map { minute($0.a) + 60 } ?? 720) } }
        .onChange(of: sig, initial: true) { build() }
        .onChange(of: moving.count) { _, n in if n > 0, Config.arg("-play") != nil, !playing { m = 0; playing = true } }      // 截图用：-play 1 打开就播
        .task(id: playing) {
            while playing && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                step()
            }
        }
    }

    private var end: Double { live ? min(1439, minute(nowMs())) : 1439 }
    private func stop() { playing = false; hold = 0; after = nil; withAnimation { holdText = nil } }
    private func togglePlay() {
        if playing { stop(); return }
        if m >= end - 3 { m = max(0, (moving.first?.0 ?? T.first?.0 ?? 0) - 1) }       // 播完了再点：从第一次出发前一点开始
        playing = true
    }

    /// 播放的一拍：在动就往前走（一段路 1–4 秒走完）；停着就在原地停 1 秒、写上停了多久，然后跳到下一次出发。
    private func step() {
        if hold > 0 {
            hold -= 1
            if hold == 0 {
                withAnimation(.easeOut(duration: 0.2)) { holdText = nil }
                if let a = after { m = a } else { m = end; playing = false }
            }
            return
        }
        if let iv = moving.first(where: { $0.0 <= m && m < $0.1 }) {
            m = min(iv.1, m + max(0.3, min(3, (iv.1 - iv.0) / 30)))
            if m >= end { m = end; playing = false }
            return
        }
        let next = moving.first { $0.0 > m }
        let stay = (next?.0 ?? end) - m
        if stay <= 3 { m = next?.0 ?? end; if next == nil { playing = false }; return }      // 停了不到 3 分钟：直接过
        let s = sceneAt(m) ?? sceneAt(m + stay - 1)                  // 那段时间待在哪（刚开始还没有场景时，用出发前待的地方）
        withAnimation(.easeOut(duration: 0.2)) {
            holdText = (s.map { displayName($0.name) + " · " } ?? "") + (next == nil ? String(localized: "之后一直没动") : String(localized: "停了 \(dur(Int(stay * 60_000)))，跳过"))
        }
        hold = next == nil ? 24 : 18
        after = next?.0
    }
    private func sceneAt(_ m: Double) -> DayScene? { scenes.first { minute($0.a) <= m && m < minute($0.b) } }
    private func hrAt(_ m: Double) -> Int? {
        (day.hr ?? []).map { (abs(minute($0.t) - m), $0.bpm) }.filter { $0.0 <= 10 }.min { $0.0 < $1.0 }.map { Int($0.1) }
    }
    private func position(_ T: [(Double, CLLocationCoordinate2D)], _ m: Double) -> CLLocationCoordinate2D? {
        guard let f = T.first else { return nil }
        if m <= f.0 { return f.1 }
        for i in 1..<T.count where T[i].0 >= m {
            let p = T[i - 1], q = T[i], k = (m - p.0) / max(0.01, q.0 - p.0)
            return .init(latitude: p.1.latitude + (q.1.latitude - p.1.latitude) * k, longitude: p.1.longitude + (q.1.longitude - p.1.longitude) * k)
        }
        return T.last?.1
    }
}

func hm24(_ m: Double) -> String { let x = max(0, Int(m)); return String(format: "%02d:%02d", x / 60 % 24, x % 60) }

/// 0–24 点的条：场景色块 + 心率线 + 播放头，手指拖动。
struct Scrubber: View {
    let day: DayData, scenes: [DayScene], t0: Int
    var moving: [(Double, Double)] = []
    @Binding var m: Double
    var onDrag: () -> Void
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let base = Double(day.base_hr ?? 60)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.line.opacity(0.3)).frame(height: 16)
                ForEach(scenes) { s in
                    let a = Double(s.a - t0) / 60000, b = Double(s.b - t0) / 60000
                    RoundedRectangle(cornerRadius: 3).fill(s.tint.opacity(s.hasTalk ? 1 : 0.4))
                        .frame(width: max(2, (b - a) / 1440 * w), height: 16).offset(x: a / 1440 * w)
                }
                ForEach(Array(moving.enumerated()), id: \.offset) { _, x in          // 在动的时候：条下面一道深色
                    Capsule().fill(Color.primary.opacity(0.7)).frame(width: max(3, (x.1 - x.0) / 1440 * w), height: 3).offset(x: x.0 / 1440 * w, y: 19)
                }
                Path { p in
                    let pts = (day.hr ?? []).map { (Double($0.t - t0) / 60000 / 1440 * w, 58 - (min(115, max(45, $0.bpm)) - 45) / 70 * 36) }
                    if let f = pts.first { p.move(to: CGPoint(x: f.0, y: f.1)); pts.dropFirst().forEach { p.addLine(to: CGPoint(x: $0.0, y: $0.1)) } }
                }.stroke(Color.red.opacity(0.8), lineWidth: 1.2)
                ForEach(Array((day.hr ?? []).filter { $0.bpm - base >= 15 }.enumerated()), id: \.offset) { _, h in
                    Circle().fill(Color.red).frame(width: 3.5, height: 3.5)
                        .offset(x: Double(h.t - t0) / 60000 / 1440 * w - 1.75, y: 58 - (min(115, max(45, h.bpm)) - 45) / 70 * 36 - 1.75)
                }
                Rectangle().fill(Color.primary).frame(width: 2, height: 64).offset(x: m / 1440 * w - 1, y: -2)
                Circle().fill(Color.primary).frame(width: 12, height: 12).overlay(Circle().stroke(Color.card, lineWidth: 2)).offset(x: m / 1440 * w - 6, y: -8)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in onDrag(); m = min(1439, max(0, v.location.x / w * 1440)) })
        }.frame(height: 62)
    }
}

// MARK: 一段的卡片（标题是 AI 判断；每段都有建议和「对 / 不对」）

struct EpisodeRow: View, Equatable {
    let scene: DayScene, hrs: [HRPoint], base: Double, last: Bool
    var open: () -> Void, ok: () -> Void, wrong: () -> Void
    static func == (l: EpisodeRow, r: EpisodeRow) -> Bool {
        l.scene == r.scene && l.last == r.last && l.base == r.base && l.hrs.count == r.hrs.count && l.hrs.last?.t == r.hrs.last?.t
    }
    var body: some View {
        let s = scene, small = !s.hasTalk && (s.b - s.a < 45 * 60_000 || s.name.contains("路上"))
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 0) {
                Text(clock(s.a)).font(.system(size: 12.5, weight: .semibold).monospacedDigit()).foregroundStyle(Color.primary.opacity(0.75)).padding(.top, small ? 8 : 14)
                Rectangle().fill(Color.line).frame(width: 1.5).opacity(last ? 0 : 1)
            }.frame(width: 42)
            if small { smallRow(s) } else { card(s) }
        }
    }

    private func smallRow(_ s: DayScene) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Image(systemName: s.icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(s.tint)
                Text(s.doing).font(.system(size: 14.5, weight: .semibold)).lineLimit(1)
                if s.fb?.fix != nil { Mine() }
                Spacer(minLength: 4)
                verdict(s, compact: true)
            }
            Text(verbatim: "\(displayName(s.name)) · \(span(s.b - s.a))").font(.system(size: 12.5)).foregroundStyle(Color.sub)
            if let t = s.judge?.tip { Label(t, systemImage: "lightbulb").font(.system(size: 12.5)).foregroundStyle(Color.indigo).lineLimit(2) }
        }.padding(.vertical, 8).padding(.bottom, 8).contentShape(Rectangle()).onTapGesture(perform: open)
    }

    private func card(_ s: DayScene) -> some View {
        let others = s.others
        let high = hrs.filter { $0.bpm - base >= 15 }.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: s.icon).font(.system(size: 12, weight: .bold)).foregroundStyle(s.tint)
                Text(displayName(s.name)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(s.tint).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(clock(s.a))–\(clock(s.b)) · \(span(s.b - s.a))").font(.system(size: 11.5)).foregroundStyle(Color.sub)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(s.doing).font(.system(size: 17, weight: .bold)).fixedSize(horizontal: false, vertical: true)
                if s.fb?.fix != nil { Mine() }
            }
            HStack(spacing: 6) {
                if s.hasTalk { Chip(icon: "person.2", text: others > 0 ? String(localized: "我 + \(others) 人") : String(localized: "只有我")) }
                if !hrs.isEmpty { Chip(icon: "heart", text: "\(Int(hrs.map(\.bpm).reduce(0, +) / Double(hrs.count)))" + (high > 0 ? " · " + String(localized: "偏高 \(high) 次") : ""), warn: high > 0) }
                if s.clear > 0 { Chip(icon: "mic", text: String(localized: "\(s.clear) 句")) }
            }
            if let g = s.summ?.gist { Text(g).font(.system(size: 13.5)).foregroundStyle(Color.primary.opacity(0.7)).lineLimit(2) }
            if hrs.count > 1 { Spark(points: hrs.map { (Double($0.t - s.a) / Double(max(1, s.b - s.a)), $0.bpm) }, base: base).frame(height: 24) }
            if let t = s.judge?.tip {
                Label(t, systemImage: "lightbulb").font(.system(size: 13)).foregroundStyle(Color.indigo)
                    .padding(.horizontal, 9).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            verdict(s, compact: false)
        }
        .padding(13).background(Color.card, in: RoundedRectangle(cornerRadius: 16))
        .padding(.vertical, 6).contentShape(Rectangle()).onTapGesture(perform: open)
    }

    @ViewBuilder private func verdict(_ s: DayScene, compact: Bool) -> some View {
        if let f = s.fb {
            Text(f.fix != nil ? (compact ? "✎" : String(localized: "✎ 你改成「\(displayName(f.fix!))」")) : (compact ? "✓" : String(localized: "✓ 你确认了")))
                .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(f.fix != nil ? Color.orange : Color.green)
        } else if s.judge != nil {
            if compact {
                HStack(spacing: 4) {
                    Button(action: ok) { Image(systemName: "checkmark").frame(width: 26, height: 26).background(Color.tint.opacity(0.1), in: Circle()) }
                    Button(action: wrong) { Image(systemName: "xmark").frame(width: 26, height: 26).background(Color.soft, in: Circle()) }
                }.font(.system(size: 11, weight: .bold)).buttonStyle(.plain).foregroundStyle(Color.tint)
            } else {
                HStack(spacing: 6) {
                    Label("AI 猜得对吗？", systemImage: "sparkles").font(.system(size: 12.5)).foregroundStyle(Color.sub)
                    Spacer()
                    Button("对", action: ok).font(.system(size: 12.5, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5).background(Color.tint, in: Capsule()).foregroundStyle(.white)
                    Button("不对", action: wrong).font(.system(size: 12.5, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 5).background(Color.soft, in: Capsule()).foregroundStyle(.primary)
                }.buttonStyle(.plain).padding(.top, 2)
            }
        }
    }
}

struct Mine: View { var body: some View { Text("你改的").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.orange).padding(.horizontal, 6).padding(.vertical, 1).background(Color.orange.opacity(0.14), in: Capsule()) } }

struct Chip: View {
    var icon: String, text: String, warn = false
    var body: some View {
        Label(text, systemImage: icon).font(.system(size: 11.5, weight: .semibold)).labelStyle(.titleAndIcon)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(warn ? Color.red : Color.primary.opacity(0.75))
            .background(warn ? Color.red.opacity(0.1) : Color.soft, in: Capsule())
    }
}

struct TipBox: View {
    var title: LocalizedStringKey, text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "lightbulb").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color.indigo)
            Text(text).font(.system(size: 15, weight: .semibold))
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Color.indigo.opacity(0.08), Color.purple.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 16))
    }
}

/// 心率小线：x 是 0–1，红点是比平时静坐高 15 以上
struct Spark: View {
    let points: [(Double, Double)], base: Double
    var band = false
    var body: some View {
        GeometryReader { g in
            let W = g.size.width, H = g.size.height
            let Y: (Double) -> Double = { H - 3 - (min(115, max(45, $0)) - 45) / 70 * (H - 6) }
            ZStack(alignment: .topLeading) {
                if band {
                    Rectangle().fill(Color.red.opacity(0.07)).frame(height: max(0, Y(base + 15) - Y(115))).offset(y: Y(115))
                    Path { p in p.move(to: CGPoint(x: 0, y: Y(base))); p.addLine(to: CGPoint(x: W, y: Y(base))) }.stroke(Color.sub.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    Text("平时静坐 \(Int(base))").font(.system(size: 9.5)).foregroundStyle(Color.sub).offset(x: W - 70, y: Y(base) - 13)
                }
                Path { p in
                    for (i, pt) in points.enumerated() { let c = CGPoint(x: pt.0 * W, y: Y(pt.1)); if i == 0 { p.move(to: c) } else { p.addLine(to: c) } }
                }.stroke(Color.red, style: StrokeStyle(lineWidth: band ? 2 : 1.4, lineJoin: .round))
                ForEach(Array(points.filter { $0.1 - base >= 15 }.enumerated()), id: \.offset) { _, pt in
                    Circle().fill(Color.red).frame(width: band ? 6 : 4, height: band ? 6 : 4).offset(x: pt.0 * W - (band ? 3 : 2), y: Y(pt.1) - (band ? 3 : 2))
                }
            }
        }
    }
}

// MARK: 一段的详情

struct SceneDetail: Decodable {
    struct Signals: Decodable {
        struct Talk: Decodable { let n: Int; let unclear: Int; let min: Int; let share: [String: Int] }
        struct HR: Decodable { let pts: [[Double]]; let avg: Int?; let min: Int?; let max: Int?; let high: [[AnyCodable]] }
        let talk: Talk; let hr: HR; let hrv: [[AnyCodable]]; let base_hr: Int
        let move: [String: Int]; let km: Double; let places: [[String]]; let route: [[Double]]
        // 0.14：手表的睡眠 / 锻炼 / 噪音 / 日照 / 血氧 / 手腕温度，手机的 Wi-Fi / 连着什么，日历（没有就没有这个字段）
        struct Sleep: Decodable { let from: String; let to: String; let asleep_min: Int; let stages: [String: Int]; let wake_n: Int? }
        struct Work: Decodable { let name: String; let from: String; let to: String; let min: Int; let kcal: Int?; let km: Double? }
        struct Cal: Decodable { let title: String; let from: String; let to: String; let people: Int; let place: String? }
        struct Lvl: Decodable { let avg: Double; let max: Double?; let min: Double? }
        let sleep: [Sleep]?; let workout: [Work]?; let cal: [Cal]?
        let noise: Lvl?; let spo2: Lvl?; let sun_min: Int?; let temp: Double?
        let wifi: [String: Int]?; let audio: [String: Int]?; let charging_min: Int?
        var hasMore: Bool { cal != nil || wifi != nil || audio != nil || noise != nil || sun_min != nil || charging_min != nil }
    }
    let a: Int, b: Int, title: String
    let signals: Signals
    let judge: Judge?, summ: SummBody?, fb: Feedback?
    var place: String? = nil
    // 0.15：依据够不够、缺的原因、这段的卡片、是不是你补的
    var cov: Cov? = nil
    var trust: String? = nil
    var why: String? = nil
    var cards: [InsightCard]? = nil
    var filled: Bool? = nil
}

/// JSON 里一个位置可能是字也可能是数（["12:50", 75]）
struct AnyCodable: Decodable {
    let s: String
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if let v = try? c.decode(Double.self) { s = v == v.rounded() ? String(Int(v)) : String(v) } else { s = (try? c.decode(String.self)) ?? "" }
    }
}

struct EpisodeView: View {
    let date: String, a: Int
    var startFixing = false
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var d: SceneDetail?
    @State private var err: String?
    @State private var fixing = false
    @State private var reading = false
    @State private var evOpen = Config.arg("-evopen") != nil      // 「依据」那一行展开了没有
    @State private var noteOpen: Set<Int> = []
    static let options = ["睡觉", "在家休息", "上班", "开会", "吃饭", "开车", "坐车", "走路", "运动", "购物", "见朋友", "看视频"]

    var scene: DayScene? { app.scenes.first { $0.a == a } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let d {
                    lite(d)                                      // 0.13：一句话 + 最多两件事 + 建议 + 一行依据（点了才看下面这些）
                    if let v = scene?.v5, v.good != nil || v.improve != nil || v.quote != nil { v5Box(v) }      // 0.18：做得好 / 可改进 / 代表性原话
                    if evOpen {
                        let isBody = d.signals.sleep != nil || d.signals.workout != nil      // 睡觉、锻炼的段：没说话就不放「和谁」「录音总结」
                        if let w = d.judge?.why, !w.isEmpty { whyBox(w, d.judge?.sure) }
                        if let sl = d.signals.sleep { sleepSection(sl, d.signals) }
                        if let w = d.signals.workout { workSection(w) }
                        if !(isBody && d.signals.talk.n == 0) { whoSection(d) }
                        heartSection(d)
                        if !(isBody && d.signals.km < 0.5 && d.signals.places.isEmpty) { placeSection(d) }
                        if !(isBody && d.signals.talk.n == 0) { talkSection(d) }
                        if d.signals.hasMore { moreSection(d.signals) }
                    }
                    if d.signals.talk.n > 0 { SceneLinesV5(a: d.a, b: d.b).padding(.top, 4) }      // 0.18：原话，每句可摘进灵感库
                } else if err != nil, let s = scene {
                    offline(s)                                   // 连不上家里：先用这一天存着的判断和总结
                } else if let err {
                    Text(err).foregroundStyle(Color.sub).padding(.top, 60).frame(maxWidth: .infinity)
                } else { ProgressView().frame(maxWidth: .infinity).padding(.top, 80) }
            }.padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 30)
        }
        .background(V5Background())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task {
            fixing = startFixing
            while d == nil && !Task.isCancelled {               // 连不上就每 5 秒再试，连上了自动换成完整的
                await load()
                if d == nil { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            }
        }
    }

    private func load() async {
        do {
            let o = try await Server.call("/v1/scene?date=\(date)&a=\(a)", timeout: 20)
            d = try JSONDecoder().decode(SceneDetail.self, from: JSONSerialization.data(withJSONObject: o))
            err = nil
        } catch { err = (error as? Server.Failure)?.errorDescription ?? String(localized: "读不到这一段") }
    }
    private func send(_ body: [String: Any]) async {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        _ = try? await Server.call("/v1/feedback", method: "POST", json: body.merging(["date": date, "a": a]) { $1 })
        fixing = false
        await load(); await app.refresh()
    }

    private func box<C: View>(_ title: LocalizedStringKey, _ icon: String, _ color: Color = .primary, trailing: String? = nil, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(color == .primary ? Color.sub : color); Spacer(); if let trailing { Text(trailing).font(.system(size: 12)).foregroundStyle(Color.sub) } }
            c()
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private func judgeSection(_ d: SceneDetail) -> some View {
        box("AI 判断", "sparkles", .purple, trailing: d.judge?.sure.map { String(localized: "把握 \($0)") }) {
            ForEach(d.judge?.why ?? [], id: \.self) { w in
                HStack(alignment: .firstTextBaseline, spacing: 8) { Text("·").foregroundStyle(Color.purple).bold(); Text(w).font(.system(size: 14)) }
            }
            if let f = d.fb, !fixing {
                HStack {
                    Text(f.fix != nil ? String(localized: "✎ 你改成「\(displayName(f.fix!))」，以后在这里、这个时间会照这个猜") : String(localized: "✓ 你确认了")).font(.system(size: 13, weight: .semibold)).foregroundStyle(f.fix != nil ? Color.orange : Color.green)
                    Spacer()
                    Button("改") { fixing = true }.font(.system(size: 13))
                }
            } else if fixing {
                Text("那你在干什么？").font(.system(size: 13)).foregroundStyle(Color.sub)
                FlowChips(items: Self.options) { o in Task { await send(["fix": o]) } }
            } else if d.judge != nil {
                HStack(spacing: 8) {
                    Button { Task { await send(["ok": true]) } } label: { Text("对").frame(maxWidth: .infinity).padding(.vertical, 9).background(Color.tint, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.white) }
                    Button { fixing = true } label: { Text("不对，我在…").frame(maxWidth: .infinity).padding(.vertical, 9).background(Color.soft, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.primary) }
                }.font(.system(size: 14, weight: .semibold)).buttonStyle(.plain)
            } else {
                Text("AI 还没读到这一段，段结束几分钟后会有").font(.system(size: 13)).foregroundStyle(Color.sub)
            }
        }
    }

    @ViewBuilder private func whoSection(_ d: SceneDetail) -> some View {
        let t = d.signals.talk
        box("和谁", "person.2") {
            if t.n == 0 { Text("这段没有人说话").font(.system(size: 14)).foregroundStyle(Color.sub) }
            else {
                HStack(spacing: 22) {
                    big(String(localized: "\(t.min) 分"), "有人说话"); big("\(t.n)", "句听得清")
                    if t.unclear > 0 { big("\(t.unclear)", "句听不清", faint: true) }
                }
                let sp = t.share.sorted { ($0.key == "我" ? 1000 : $0.value) > ($1.key == "我" ? 1000 : $1.value) }
                let colors: [Color] = [.blue, .orange, .green, .purple, .gray]
                GeometryReader { g in
                    HStack(spacing: 0) { ForEach(Array(sp.enumerated()), id: \.offset) { i, x in Rectangle().fill(colors[min(i, 4)]).frame(width: g.size.width * CGFloat(x.value) / 100) } }
                }.frame(height: 10).clipShape(Capsule())
                HStack(spacing: 12) { ForEach(Array(sp.prefix(5).enumerated()), id: \.offset) { i, x in HStack(spacing: 4) { Circle().fill(colors[min(i, 4)]).frame(width: 8, height: 8); Text(verbatim: "\(Self.speaker(x.key)) \(x.value)%").font(.system(size: 12.5)) } } }
            }
        }
    }

    // MARK: 0.18 v5 复盘
    private func v5Box(_ v: SceneV5) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if let q = v.quote {
                Text("「\(q.text)」").font(.system(size: 15)).foregroundStyle(V5.ink.opacity(0.85)).lineSpacing(3)
                    .padding(.leading, 11).overlay(alignment: .leading) { Capsule().fill(V5.accent.opacity(0.55)).frame(width: 3) }
            }
            if let g = v.good { v5Row("做得好", g, V5.green, V5.greenSoft) }
            if let i = v.improve { v5Row("可改进", i, V5.amber, V5.amberSoft) }
            if let st = v.stress { Text("压力 \(st) / 100 · 按这段心率比平时静坐高多少算").font(.system(size: 11.5)).foregroundStyle(V5.faint) }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).porcelain(20)
    }
    private func v5Row(_ tag: LocalizedStringKey, _ text: String, _ c: Color, _ bg: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(tag).font(.system(size: 11, weight: .bold)).foregroundStyle(c).padding(.horizontal, 7).padding(.vertical, 2.5).background(bg, in: RoundedRectangle(cornerRadius: 6))
            Text(text).font(.system(size: 14.5)).foregroundStyle(V5.ink).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(11).background(bg.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: 0.13 精简版的一段

    private var amber: Color { Color(red: 0.71, green: 0.33, blue: 0.04) }
    private func trustOf(_ d: SceneDetail) -> String { d.trust ?? scene?.trust ?? "full" }

    @ViewBuilder private func lite(_ d: SceneDetail) -> some View {
        let s = scene, trust = trustOf(d), fix = d.fb?.fix
        let title = fix ?? d.judge?.doing ?? d.title
        let place = s.map { $0.name == "对话" ? ($0.place ?? $0.name) : $0.name } ?? d.place ?? d.title
        Text(verbatim: "\(clock(d.a)) – \(clock(d.b)) · \(displayName(place))").font(.system(size: 13).monospacedDigit()).foregroundStyle(Color.sub)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(displayName(title)).font(.system(size: 25, weight: .bold)).fixedSize(horizontal: false, vertical: true)
            if fix != nil || d.filled == true { Mine() } else if trust == "nopend" { Guess() }
        }
        // 一句话：缺录音就说缺了什么；不然是录音总结的一句话
        if trust == "nopend" || trust == "none" {
            Text(d.why.map { String(localized: "这段没有录音：\($0)。有没有说话、和谁说了什么，都不知道。") } ?? String(localized: "这段没有录音。有没有说话、和谁说了什么，都不知道。"))
                .font(.system(size: 15.5)).foregroundStyle(amber).lineSpacing(3)
        } else if let g = d.summ?.gist {
            Text(g).font(.system(size: 15.5)).foregroundStyle(Color.primary.opacity(0.8)).lineSpacing(3).lineLimit(3)
        }
        // 值得注意的（这段的卡片，最多两件）：0.18 起有 v5 复盘的段不再列卡片（12-08 之前的老数据还是列）
        let notes = s?.v5 == nil ? Array((d.cards ?? []).prefix(2)) : []
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Divider()
                ForEach(notes) { c in
                    Button { if noteOpen.contains(c.id) { noteOpen.remove(c.id) } else { noteOpen.insert(c.id) } } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Circle().fill(c.type == "stress" || c.urgent == true ? Color.red : Color.tint).frame(width: 8, height: 8).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                            Text(c.title).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(c.type == "stress" ? Color.red.opacity(0.85) : Color.primary).multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: noteOpen.contains(c.id) ? "chevron.down" : "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(uiColor: .tertiaryLabel))
                        }.padding(.vertical, 12).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if noteOpen.contains(c.id) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(c.body).font(.system(size: 14)).foregroundStyle(Color.sub)
                            if let q = c.quote, let t = q.text { Text("「\(t)」").font(.system(size: 14)).foregroundStyle(Color.primary.opacity(0.75)) }
                            if let a = c.action { Text("→ " + a).font(.system(size: 14, weight: .semibold)) }
                        }.padding(.leading, 18).padding(.bottom, 12)
                    }
                    Divider()
                }
            }.padding(.top, 4)
        } else if trust == "full" {
            Text("和平时差不多，没有要你注意的。").font(.system(size: 14.5)).foregroundStyle(Color(uiColor: .tertiaryLabel))
        }
        // 没录音：补一句你在干什么（等于「不对，我在…」）
        if trust == "nopend" && fix == nil {
            VStack(alignment: .leading, spacing: 8) {
                Text("那会儿你在干什么？").font(.system(size: 14, weight: .semibold))
                FlowChips(items: Self.options) { o in Task { await send(["fix": o]) } }
            }.padding(.top, 4)
        }
        if let t = d.judge?.tip {
            (Text("建议  ").font(.system(size: 12, weight: .bold)).foregroundColor(.indigo) + Text(t).font(.system(size: 15)).foregroundColor(Color(red: 0.19, green: 0.18, blue: 0.5)))
                .lineSpacing(3).padding(.top, 4)
        }
        evidenceRow(d, trust)
    }

    /// 一行依据：凭的是什么（绿点 = 齐全；半个 = 缺一样；空心 = 没数据），点了展开下面的心率、位置、谁说了多少
    private func evidenceRow(_ d: SceneDetail, _ trust: String) -> some View {
        let n = d.signals.talk.n
        var parts: [String] = []                       // 有的
        if d.signals.sleep != nil { parts.append(String(localized: "手表的睡眠记录")) }
        if d.signals.workout != nil { parts.append(String(localized: "手表的锻炼记录")) }
        if trust != "nopend" && trust != "none" && n > 0 { parts.append(String(localized: "录音 \(n) 句")) }
        if d.signals.hr.avg != nil { parts.append(String(localized: "心率")) }
        if !d.signals.places.isEmpty || d.signals.km >= 0.5 || !d.signals.move.isEmpty { parts.append(String(localized: "位置")) }
        if d.signals.cal != nil { parts.append(String(localized: "日历")) }
        let list = parts.joined(separator: " · ")
        let text = trust == "full" ? String(localized: "依据齐全 · \(list)")
            : trust == "nopend" ? String(localized: "没有录音，只凭\(parts.isEmpty ? String(localized: "位置") : parts.joined(separator: L10n.zh ? "、" : ", "))")
            : trust == "nowatch" ? String(localized: "没有心率 · \(list)")
            : String(localized: "没有数据")
        let dot: Color = trust == "full" ? .green : trust == "none" ? .gray : .orange
        return Button { withAnimation(.easeOut(duration: 0.2)) { evOpen.toggle() } } label: {
            HStack(spacing: 8) {
                Circle().fill(trust == "none" ? Color.clear : dot).overlay(Circle().stroke(dot, lineWidth: 1.5)).frame(width: 8, height: 8)
                Text(text).font(.system(size: 13)).foregroundStyle(trust == "nopend" ? amber : Color.sub).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: evOpen ? "chevron.down" : "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(uiColor: .tertiaryLabel))
            }.padding(.vertical, 11).contentShape(Rectangle())
        }.buttonStyle(.plain).overlay(alignment: .top) { Divider() }.padding(.top, 6)
    }

    private func whyBox(_ why: [String], _ sure: String?) -> some View {
        box("AI 为什么这么判断", "sparkles", .purple, trailing: sure.map { String(localized: "把握 \($0)") }) {
            ForEach(why, id: \.self) { w in HStack(alignment: .firstTextBaseline, spacing: 8) { Text("·").foregroundStyle(Color.purple).bold(); Text(w).font(.system(size: 14)) } }
        }
    }

    /// 最下面：读原文 · 说得对吗？对 / 不对
    @ViewBuilder private func footer(_ d: SceneDetail) -> some View {
        let trust = trustOf(d)
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(spacing: 8) {
                Spacer()
                if let f = d.fb, !fixing {
                    Text(f.fix != nil ? String(localized: "你改成了「\(displayName(f.fix!))」") : String(localized: "✓ 你确认了")).font(.system(size: 13, weight: .semibold)).foregroundStyle(f.fix != nil ? Color.orange : Color.green)
                    Button("改") { fixing = true }.font(.system(size: 13))
                } else if d.judge != nil && trust != "nopend" && !fixing {
                    Text("说得对吗？").font(.system(size: 13)).foregroundStyle(Color.sub)
                    Button { Task { await send(["ok": true]) } } label: { Text("对").padding(.horizontal, 13).padding(.vertical, 5).background(Color.soft, in: Capsule()) }
                    Button { fixing = true } label: { Text("不对").padding(.horizontal, 13).padding(.vertical, 5).background(Color.soft, in: Capsule()) }
                }
            }.font(.system(size: 13.5, weight: .semibold)).buttonStyle(.plain)
            if fixing {
                Text("那你在干什么？").font(.system(size: 13)).foregroundStyle(Color.sub)
                FlowChips(items: Self.options) { o in Task { await send(["fix": o]) } }
            }
        }.padding(.top, 8)
    }

    /// 连不上家里时：一段里手机上已有的（AI 判断、录音总结、建议），细节等连上再看
    @ViewBuilder private func offline(_ s: DayScene) -> some View {
        StaleBanner(at: app.dayStale ?? Date(), segment: true) { Task { err = nil; await load() } }
        Text(verbatim: "\(clock(s.a)) – \(clock(s.b)) · \(span(s.b - s.a))").font(.system(size: 13).monospacedDigit()).foregroundStyle(Color.sub)
        HStack(spacing: 6) { Image(systemName: s.icon).foregroundStyle(s.tint); Text(displayName(s.name)).font(.system(size: 14, weight: .semibold)).foregroundStyle(s.tint) }
        Text(s.doing).font(.system(size: 25, weight: .bold))
        if let j = s.judge {
            box("AI 判断", "sparkles", .purple, trailing: j.sure.map { String(localized: "把握 \($0)") }) {
                ForEach(j.why ?? [], id: \.self) { w in HStack(alignment: .firstTextBaseline, spacing: 8) { Text("·").foregroundStyle(Color.purple).bold(); Text(w).font(.system(size: 14)) } }
                if let b = j.body { Text(b).font(.system(size: 13.5)).foregroundStyle(Color.sub) }
            }
        }
        if let sm = s.summ {
            box("录音总结", "mic") {
                Text(sm.title).font(.system(size: 16, weight: .bold))
                Text(sm.gist).font(.system(size: 14.5)).lineSpacing(3).foregroundStyle(Color.primary.opacity(0.85))
            }
        }
        Text("心率、在哪、和谁说了多少，连上家里后才看得到。").font(.system(size: 12.5)).foregroundStyle(Color.sub)
        if let t = s.judge?.tip { TipBox(title: "建议", text: t) }
    }

    @ViewBuilder private func heartSection(_ d: SceneDetail) -> some View {
        let h = d.signals.hr
        if h.avg == nil {                               // 没有心率：一行带过，不占一整块
            Label("这段没有心率 · 手表没戴或没测", systemImage: "heart.slash").font(.system(size: 13)).foregroundStyle(Color.sub).padding(.horizontal, 4)
        } else {
        box("心率和压力", "heart", .red) {
            if let avg = h.avg {
                HStack(spacing: 22) {
                    big("\(avg)", "平均"); big("\(h.min ?? 0)–\(h.max ?? 0)", "范围")
                    if !d.signals.hrv.isEmpty { big(d.signals.hrv.map { $0.last?.s ?? "" }.joined(separator: " / "), "HRV 毫秒") }
                }
                let dur = max(1, Double(d.b - d.a) / 60000)
                Spark(points: h.pts.map { ($0[0] / dur, $0[1]) }, base: Double(d.signals.base_hr), band: true).frame(height: 120)
                if let b = d.judge?.body { Text(b).font(.system(size: 13.5)) }
                Text(h.high.isEmpty ? String(localized: "静坐时没有明显偏高。") : String(localized: "静坐时偏高 \(h.high.count) 次（\(h.high.prefix(3).map { "\($0.first?.s ?? "") \($0.last?.s ?? "")" }.joined(separator: L10n.zh ? "、" : ", "))）。粉色区 = 比你平时静坐高 15 以上，可能是紧张、兴奋或刚吃完饭。"))
                    .font(.system(size: 12)).foregroundStyle(Color.sub)
            }
        }
        }
    }

    @ViewBuilder private func placeSection(_ d: SceneDetail) -> some View {
        let r = d.signals.route.map { gcj($0[0], $0[1]) }
        box("在哪", "mappin.and.ellipse", .green, trailing: d.signals.km >= 0.5 ? String(localized: "走了 \(String(format: "%.1f", d.signals.km)) 公里") : nil) {
            if r.count > 2 && d.signals.km >= 0.5 {
                Map(initialPosition: .automatic, interactionModes: []) {
                    MapPolyline(coordinates: r).stroke(.green, lineWidth: 4)
                    if let e = r.last { Annotation("", coordinate: e) { Circle().fill(.green).frame(width: 12, height: 12).overlay(Circle().stroke(.white, lineWidth: 2)) } }
                }.frame(height: 140).clipShape(RoundedRectangle(cornerRadius: 12))
            }
            if d.signals.places.isEmpty { Text("一直在 \(displayName(scene?.place ?? scene?.name ?? d.title))").font(.system(size: 14)).foregroundStyle(Color.sub) }
            ForEach(Array(d.signals.places.enumerated()), id: \.offset) { _, p in
                HStack(spacing: 10) { Text(p.first ?? "").font(.system(size: 12.5, weight: .semibold).monospacedDigit()).foregroundStyle(Color.sub).frame(width: 42, alignment: .leading); Text(displayName(p.last ?? "")).font(.system(size: 14)) }
            }
            let mv = d.signals.move.filter { $0.value > 0 }.sorted { $0.value > $1.value }
            if !mv.isEmpty { Text(mv.map { String(localized: "\(displayName(moveName($0.key) ?? "静止")) \($0.value) 分") }.joined(separator: " · ")).font(.system(size: 12.5)).foregroundStyle(Color.sub) }
        }
    }

    @ViewBuilder private func talkSection(_ d: SceneDetail) -> some View {
        box("录音总结", "mic") {
            if let s = d.summ {
                Text(s.title).font(.system(size: 16, weight: .bold))
                Text(s.gist).font(.system(size: 14.5)).lineSpacing(3).foregroundStyle(Color.primary.opacity(0.85))
                ForEach(s.points ?? [], id: \.self) { p in HStack(alignment: .firstTextBaseline, spacing: 8) { Circle().fill(Color.sub).frame(width: 5, height: 5); Text(p).font(.system(size: 14)) } }
                if let td = s.todos, !td.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("提到要做的").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.sub)
                        ForEach(td, id: \.self) { Label($0, systemImage: "circle").font(.system(size: 14)) }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color.soft, in: RoundedRectangle(cornerRadius: 10))
                }
            } else { Text(d.signals.talk.n > 0 ? "只录到零碎几句" : "这段没录到说话").font(.system(size: 14)).foregroundStyle(Color.sub) }
        }
    }

    private func hm(_ m: Int) -> String { m >= 60 ? (m % 60 > 0 ? String(localized: "\(m / 60) 小时 \(m % 60) 分") : String(localized: "\(m / 60) 小时")) : String(localized: "\(m) 分") }

    @ViewBuilder private func sleepSection(_ list: [SceneDetail.Signals.Sleep], _ sig: SceneDetail.Signals) -> some View {
        let order: [(String, Color)] = [("深睡", Color(red: 0.24, green: 0.2, blue: 0.7)), ("核心", Color(red: 0.4, green: 0.45, blue: 0.95)), ("快速眼动", Color(red: 0.45, green: 0.75, blue: 0.98)), ("醒着", Color(red: 1, green: 0.55, blue: 0.4)), ("睡着", Color(red: 0.4, green: 0.45, blue: 0.95))]
        ForEach(Array(list.enumerated()), id: \.offset) { _, x in
            box("睡眠", "bed.double.fill", .indigo, trailing: "\(x.from) – \(x.to)") {
                HStack(spacing: 22) {
                    big(hm(x.asleep_min), "睡着")
                    if let d = x.stages["深睡"] { big(hm(d), "深睡") }
                    if let w = x.wake_n, w > 0 { big(String(localized: "\(w) 次"), "醒来") }
                }
                let tot = max(1, order.compactMap { x.stages[$0.0] }.reduce(0, +))
                GeometryReader { g in
                    HStack(spacing: 2) { ForEach(order.filter { x.stages[$0.0] != nil }, id: \.0) { p in RoundedRectangle(cornerRadius: 3).fill(p.1).frame(width: max(2, (g.size.width - 8) * CGFloat(x.stages[p.0]!) / CGFloat(tot))) } }
                }.frame(height: 12)
                HStack(spacing: 12) { ForEach(order.filter { x.stages[$0.0] != nil }, id: \.0) { p in HStack(spacing: 4) { Circle().fill(p.1).frame(width: 8, height: 8); Text(String(localized: "\(displayName(p.0)) \(x.stages[p.0]!) 分")).font(.system(size: 12)) } } }
                let extra = [sig.spo2.map { String(localized: "血氧平均 \(Int($0.avg.rounded()))%，最低 \(Int(($0.min ?? $0.avg).rounded()))%") }, sig.temp.map { String(localized: "手腕温度 \(String(format: "%.1f", $0))℃") }].compactMap { $0 }
                if !extra.isEmpty { Text(extra.joined(separator: " · ")).font(.system(size: 12.5)).foregroundStyle(Color.sub) }
            }
        }
    }

    @ViewBuilder private func workSection(_ list: [SceneDetail.Signals.Work]) -> some View {
        box("锻炼", "figure.mixed.cardio", .orange) {
            ForEach(Array(list.enumerated()), id: \.offset) { _, w in
                HStack(spacing: 22) {
                    big(displayName(w.name), "\(w.from) – \(w.to)")
                    big(hm(w.min), "时长")
                    if let k = w.kcal { big("\(k)", "千卡") }
                    if let km = w.km, km >= 0.1 { big(String(format: "%.1f", km), "公里") }
                }
            }
        }
    }

    @ViewBuilder private func moreSection(_ sig: SceneDetail.Signals) -> some View {
        box("也记下了", "square.stack.3d.up", .tint) {
            ForEach(sig.cal ?? [], id: \.title) { e in
                info("calendar", "日历", "\(e.from)–\(e.to) \(e.title)" + (e.people > 0 ? " · " + String(localized: "\(e.people) 人") : "") + (e.place.map { " · " + $0 } ?? ""))
            }
            if let w = sig.wifi { info("wifi", "Wi-Fi", w.sorted { $0.value > $1.value }.map { "\($0.key) \(hm($0.value))" }.joined(separator: L10n.zh ? "、" : ", ")) }
            if let a = sig.audio { info("headphones", "连着", a.sorted { $0.value > $1.value }.map { "\($0.key) \(hm($0.value))" }.joined(separator: L10n.zh ? "、" : ", ")) }
            if let c = sig.charging_min { info("battery.100.bolt", "充电", hm(c)) }
            if let n = sig.noise { info("ear", "环境噪音", String(localized: "平均 \(Int(n.avg.rounded())) 分贝") + (n.avg >= 70 ? String(localized: "，偏吵") : n.avg < 45 ? String(localized: "，很安静") : "")) }
            if let m = sig.sun_min { info("sun.max", "日照", hm(m)) }
        }
    }

    private func info(_ icon: String, _ k: LocalizedStringKey, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).font(.system(size: 13)).foregroundStyle(Color.sub).frame(width: 18)
            Text(k).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.sub).frame(width: L10n.zh ? 58 : 76, alignment: .leading)
            Text(v).font(.system(size: 14))
        }
    }

    /// 家里给的说话人：我 / 人1 / 有人
    static func speaker(_ k: String) -> String {
        if k == "我" { return String(localized: "我") }
        if k == "有人" { return String(localized: "有人") }
        if k.hasPrefix("人"), let n = Int(k.dropFirst()) { return String(localized: "人\(n)") }
        return k
    }

    private func big(_ v: String, _ l: LocalizedStringKey, faint: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) { Text(v).font(.system(size: 21, weight: .bold).monospacedDigit()).foregroundStyle(faint ? Color.sub : .primary); Text(l).font(.system(size: 11.5)).foregroundStyle(Color.sub) }
    }
}

/// 一排排可以点的小胶囊（改正「在干什么」用）
struct FlowChips: View {
    let items: [String]
    var pick: (String) -> Void
    var body: some View {
        let rows = stride(from: 0, to: items.count, by: 4).map { Array(items[$0..<min($0 + 4, items.count)]) }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(rows, id: \.self) { r in
                HStack(spacing: 8) {
                    ForEach(r, id: \.self) { o in
                        Button(displayName(o)) { pick(o) }.font(.system(size: 14, weight: .semibold)).padding(.horizontal, 13).padding(.vertical, 7)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule()).buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: 0.11：几种「不正常」的时候怎么显示

/// 手机里还有没传回家的声音：单独一个小视图看着 ChunkStore（它每秒都在变，别让整页跟着重画）
struct PendingBanner: View {
    @EnvironmentObject var store: ChunkStore
    var body: some View {
        if store.pendingMs >= 60_000 {
            Label("还有 \(dur(store.pendingMs)) 在手机里，传回家才会转成文字", systemImage: "clock")
                .font(.footnote).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// 连不上家里：先显示手机里存的那份，告诉你是什么时候的
struct StaleBanner: View {
    let at: Date
    var segment = false                         // 连不上时显示的是这一段（不然是这一天的记录）
    var retry: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
            Text(segment ? String(localized: "连不上家里的电脑 · 先显示\(HomeView.ago(at).trimmingCharacters(in: .whitespaces))存的这一段") : String(localized: "连不上家里的电脑 · 先显示\(HomeView.ago(at).trimmingCharacters(in: .whitespaces))存的记录")).font(.system(size: 13)).lineLimit(2)
            Spacer(minLength: 4)
            Button("重试", action: retry).font(.system(size: 13, weight: .semibold))
        }
        .padding(.horizontal, 12).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// 这一天没有可显示的：在读 / 连不上（手机里也没存过）/ 今天还没录到（吊坠连着吗）/ 那天没记录
struct EmptyDay: View {
    let loading: Bool, error: String?, isToday: Bool
    var retry: () -> Void
    @EnvironmentObject var pendant: Pendant
    @EnvironmentObject var app: AppModel

    var body: some View {
        VStack(spacing: 10) {
            if loading {
                ProgressView().padding(.top, 60)
            } else if let error {
                big("wifi.exclamationmark", String(localized: "连不上家里的电脑"), (error.contains("连不上") || error == String(localized: "现在连不上家里") ? "" : error + (L10n.zh ? "。" : ". ")) + String(localized: "吊坠录的声音先存在手机里，连上后自动补上。"))
                Button("重试", action: retry).buttonStyle(.bordered).padding(.top, 4)
            } else if isToday && pendant.link != .connected {
                big("antenna.radiowaves.left.and.right.slash", Watchdog.night ? String(localized: "夜里吊坠没戴") : String(localized: "吊坠没连着，今天还没录到"),
                    Watchdog.night ? String(localized: "白天戴上就会开始记。") : (pendant.lastSeen.map { String(localized: "上次连着是\(HomeView.ago($0).trimmingCharacters(in: .whitespaces))。") } ?? "") + String(localized: "连上后说的话会出现在这里。"))
                if !Watchdog.night { Button("去连接") { pendant.connect(); app.tab = 0 }.buttonStyle(.borderedProminent).padding(.top, 4) }
            } else if isToday {
                big("ear", String(localized: "在听，今天还没有记录"), String(localized: "说几句话，几分钟后就会出现在这里。"))
            } else {
                big("moon.zzz", String(localized: "这一天没有记录"), String(localized: "吊坠那天没戴，或者没连上手机。"))
            }
        }.frame(maxWidth: .infinity).padding(.top, 40).padding(.horizontal, 20)
    }
    private func big(_ icon: String, _ title: String, _ sub: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 34, weight: .light)).foregroundStyle(Color.sub).padding(.bottom, 4)
            Text(title).font(.system(size: 17, weight: .semibold))
            Text(sub).font(.system(size: 13.5)).foregroundStyle(Color.sub).multilineTextAlignment(.center)
        }
    }
}
