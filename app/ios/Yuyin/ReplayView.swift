import MapKit
import SwiftUI

/// 一天的数据算好的一份：时间 ↔ 位置、停留、心率、路线、每个对话框放哪。
/// 数据没变就一直用同一份（按 key 缓存），所以滑动时什么都不用重算。
final class ReplayModel {
    struct Stay: Identifiable { let a: Double, b: Double, name: String; var id: Double { a } }
    /// 右边那一列的一个框：一段对话（seg 有值），或者一段音乐（seg 是空的，只有一行字）。
    struct Box: Identifiable {
        let id: String, seg: Segment?, y: Double, h: Double, head: String
        let lines: [(text: String, low: Bool)], limit: Int
        var faint = false                      // 整段都听不清：只留一行淡淡的字
    }
    struct Run { let a: Double, b: Double, kind: String }
    static let kindName = ["speech": String(localized: "说话"), "mixed": String(localized: "人声 + 音乐"), "music": String(localized: "音乐"), "quiet": String(localized: "安静"), "other": String(localized: "别的声音")]

    let key: String
    let day: DayData
    let live: Bool
    let base: Double                           // 这一天 0 点（毫秒）
    let m0: Double, m1: Double                 // 时光带从第几分钟到第几分钟
    private let ys: [Double]                   // ys[i] = 第 m0+i 分钟在第几点
    let stays: [Stay]
    let hrM: [Double], hrV: [Double]
    let routeM: [Double], routeC: [CLLocationCoordinate2D]
    private let routeRaw: [(Double, Double)]
    private let placeM: [Double], placeN: [String]
    private let lineM: [Double]                // 每句话是第几分钟（排好序）
    let boxes: [Box]                           // y 是从时光带顶上算起的（不含上面留的空）
    let segM: [Double]
    let peak: (m: Double, bpm: Int, place: String?, said: String?)?
    let places: Int
    let runs: [Run]                            // 声音类型连成的段（不含安静）
    private let actM: [Double], actB: [Double], actK: [String]     // 每段从第几分钟到第几分钟、是哪一种（含安静）

    static let maxRows = 12
    /// 一句话在右边那一列里大概占几行（中文一个字算 1，英文数字算半个，一行约 14 个字）。
    static func rows(_ l: Line) -> Int {
        let w = l.text.unicodeScalars.reduce(l.who == nil ? 0.0 : 2.5) { $0 + ($1.value < 0x2E80 ? 0.55 : 1) }
        return max(1, Int(ceil(w / 14)))
    }
    static func currentMinute() -> Double { Date().timeIntervalSince(Calendar.current.startOfDay(for: Date())) / 60 }

    private static var cache: ReplayModel?
    static func get(day: DayData, live: Bool, now: Double, onlyMe: Bool) -> ReplayModel {
        let key = "\(day.date)|\(day.rev ?? "\(day.sentences).\(day.segments.count)")|\(live ? Int(now) : -1)|\(onlyMe)"
        if let c = cache, c.key == key { return c }
        let m = ReplayModel(key: key, day: day, live: live, now: now, onlyMe: onlyMe)
        cache = m
        return m
    }

    private init(key: String, day: DayData, live: Bool, now: Double, onlyMe: Bool) {
        self.key = key; self.day = day; self.live = live
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let base = Calendar.current.startOfDay(for: f.date(from: day.date) ?? Date()).timeIntervalSince1970 * 1000
        self.base = base
        let mins: (Int) -> Double = { (Double($0) - base) / 60000 }

        // 每段要显示的句子：开了「只看我说的」而且这段标过是谁说的，就只留我的
        // 听不清的句子（几个模型各说各的，多半是远处的人）不放进框里，只在标题上说一声有几句
        let shown: [(seg: Segment, lines: [Line], unclear: Int)] = day.segments.map { s in
            let mine = onlyMe && s.lines.contains { $0.who != nil } ? s.lines.filter { $0.who == "me" } : s.lines
            return (s, mine.filter { $0.hide != true }, mine.filter { $0.hide == true }.count)
        }.filter { !$0.lines.isEmpty || $0.unclear > 0 }

        // 时光带的范围
        var lo = 24.0 * 60, hi = 0.0
        for s in day.segments { lo = min(lo, mins(s.start_ms)); hi = max(hi, mins(s.end_ms)) }
        for p in day.track ?? [] { lo = min(lo, mins(p.t)); hi = max(hi, mins(p.t)) }
        for p in day.hr ?? [] { lo = min(lo, mins(p.t)); hi = max(hi, mins(p.t)) }
        if live { lo = min(lo, now - 30); hi = max(hi, now) }
        if lo > hi { lo = 8 * 60; hi = 20 * 60 }
        let m0 = floor(max(0, lo) / 30) * 30 - 10, m1 = ceil(hi / 30) * 30 + 10
        self.m0 = m0; self.m1 = m1

        // 声音类型
        let acts = (day.acts ?? []).filter { $0.kind != nil }
        actM = acts.map { mins($0.a) }; actB = acts.map { mins($0.b) }; actK = acts.map { $0.kind ?? "" }
        runs = acts.filter { $0.kind != "quiet" }.map { Run(a: mins($0.a), b: mins($0.b), kind: $0.kind ?? "") }
        let music = acts.filter { $0.kind == "music" && $0.b - $0.a >= 60_000 }      // 一分钟以上的音乐：右边给它一个小框

        // 有对话的分钟拉长到放得下这段的字（音乐拉到放得下一行），前后 6 分钟正常，其余压短
        var segs = shown.map { x -> (a: Double, b: Double, need: Double) in
            let a = mins(x.seg.start_ms)
            return (a, max(a + 1, mins(x.seg.end_ms)), x.lines.isEmpty ? 32 : 34 + Double(min(Self.maxRows, x.lines.reduce(0) { $0 + Self.rows($1) })) * 15.5)
        }
        segs += music.map { (mins($0.a), max(mins($0.a) + 1, mins($0.b)), 32.0) }
        segs.sort { $0.a < $1.a }
        let n = max(1, Int(m1 - m0))
        var rs = [Double](repeating: 0.55, count: n)                   // 每分钟占几点高
        for g in segs {
            let lo = max(0, Int(floor(g.a - 6 - m0))), hi = min(n, Int(ceil(g.b + 6 - m0)))
            guard lo < hi else { continue }
            for i in lo..<hi {
                let t = m0 + Double(i)
                if t >= g.a - 6 && t < g.b + 6 { rs[i] = max(rs[i], 3.2) }
                if t >= floor(g.a) && t < g.b { rs[i] = max(rs[i], g.need / (g.b - g.a)) }
            }
        }
        var ys = [0.0]
        for r in rs { ys.append(ys.last! + r) }
        self.ys = ys
        let y: (Double) -> Double = { m in
            let i = max(0, min(Double(ys.count - 1), m - m0)), f = Int(i)
            return ys[f] + (ys[min(ys.count - 1, f + 1)] - ys[f]) * (i - Double(f))
        }

        // 停留
        let ps = day.places ?? []
        if let ss = day.stays, !ss.isEmpty {       // 家里从完整轨迹算出来的；最后一次还没离开的，今天算到现在
            stays = ss.map { s in Stay(a: mins(s.a), b: s.open == true ? max(mins(s.b), live ? now : m1 - 10) : mins(s.b), name: s.name ?? String(localized: "停留")) }
        } else {                                   // 老数据：没有完整轨迹，按地名变化来分
            stays = ps.enumerated().compactMap { i, p in
                guard let n = p.name, !n.isEmpty else { return nil }
                return Stay(a: mins(p.t), b: i + 1 < ps.count ? mins(ps[i + 1].t) : m1, name: n)
            }
        }
        places = Set(stays.map(\.name)).count
        let named = ps.filter { !($0.name ?? "").isEmpty }
        placeM = named.map { mins($0.t) }; placeN = named.map { $0.name ?? "" }

        // 心率、路线
        let hr = day.hr ?? []
        hrM = hr.map { mins($0.t) }; hrV = hr.map(\.bpm)
        let tr = day.track ?? []
        routeM = tr.map { mins($0.t) }; routeRaw = tr.map { ($0.lat, $0.lon) }; routeC = tr.map { gcj($0.lat, $0.lon) }

        // 对话框：挨得太近的往下挪，不叠在一起
        let all = day.segments.flatMap(\.lines).filter { $0.hide != true }
        lineM = all.map { mins($0.t) }.sorted()
        segM = day.segments.map { mins($0.start_ms) }
        let me = String(localized: "我："), them = String(localized: "对方：")
        let say: (Line) -> (text: String, low: Bool) = { (($0.who == "me" ? me : $0.who == "other" ? them : "") + $0.text, $0.low == true) }
        // 对话和音乐按开始时间排在一起，一个一个往下放
        var items: [(a: Double, seg: (Segment, [Line], Int)?, act: Act?)] = shown.map { (mins($0.seg.start_ms), ($0.seg, $0.lines, $0.unclear), nil) }
        items += music.map { (mins($0.a), nil, $0) }
        items.sort { $0.a < $1.a }
        var out: [Box] = [], bottom = -1e9
        for it in items {
            let top = max(y(it.a), bottom + 4)
            if let act = it.act {
                out.append(Box(id: "m\(act.a)", seg: nil, y: top, h: 26, head: String(localized: "♪ 音乐 · \(dur(act.b - act.a))"), lines: [], limit: 0))
                bottom = top + 26
                continue
            }
            guard let (s, lines, unclear) = it.seg else { continue }
            if lines.isEmpty {                          // 整段都听不清
                out.append(Box(id: "s\(s.id)", seg: s, y: top, h: 26, head: String(localized: "有人说话，听不清 · \(unclear) 句"), lines: [], limit: 0, faint: true))
                bottom = top + 26
                continue
            }
            let h = max(44, y(max(it.a + 1, mins(s.end_ms))) - y(it.a) - 3)
            let last = live && s.id == day.segments.last?.id
            var text = lines.map(say)
            if last, lines.reduce(0, { $0 + Self.rows($1) }) > Self.maxRows {     // 今天最后一段放不下：留最新的几句
                var keep: [Line] = [], used = 1
                for l in lines.reversed() { used += Self.rows(l); if used > Self.maxRows { break }; keep.insert(l, at: 0) }
                text = [("…", false)] + keep.map(say)
            }
            let state = last && now - mins(s.end_ms) < 2.5 ? " · " + String(localized: "正在说") : lines.contains { $0.draft == true } ? " · " + String(localized: "初稿") : ""
            out.append(Box(id: "s\(s.id)", seg: s, y: top, h: h, head: "\(clock(s.start_ms)) · " + String(localized: "\(lines.count) 句") + (unclear > 0 ? " · " + String(localized: "另 \(unclear) 句听不清") : "") + state,
                           lines: text, limit: max(1, Int((h - 30) / 15.5))))
            bottom = top + h
        }
        boxes = out

        // 没在走路时心率最高的那一刻
        var best: Int?
        let raw = routeRaw, rm = routeM
        let moving: (Double) -> Bool = { m in Self.speed(rm, raw, m) > 0.4 }
        for i in hrV.indices where !moving(hrM[i]) { if best == nil || hrV[i] > hrV[best!] { best = i } }
        if let b = best {
            let pm = hrM[b]
            let line = all.min { abs(mins($0.t) - pm) < abs(mins($1.t) - pm) }
            peak = (pm, Int(hrV[b]), stays.last { $0.a <= pm && pm < $0.b }?.name, line.flatMap { abs(mins($0.t) - pm) <= 5 ? $0.text : nil })
        } else { peak = nil }
    }

    // MARK: 时间 ↔ 位置
    var height: Double { ys.last ?? 0 }
    func y(_ m: Double) -> Double {
        let i = max(0, min(Double(ys.count - 1), m - m0)), f = Int(i)
        return ys[f] + (ys[min(ys.count - 1, f + 1)] - ys[f]) * (i - Double(f))
    }
    func m(_ y: Double) -> Double {
        var lo = 0, hi = ys.count - 1
        while hi - lo > 1 { let mid = (lo + hi) / 2; if ys[mid] <= y { lo = mid } else { hi = mid } }
        return m0 + Double(lo) + (y - ys[lo]) / max(0.001, ys[hi] - ys[lo])
    }

    // MARK: 某一刻的数据（都是二分查找）
    /// 排好序的数组里最后一个 ≤ m 的位置，没有就是 -1。
    private static func idx(_ a: [Double], _ m: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi { let mid = (lo + hi) / 2; if a[mid] <= m { lo = mid + 1 } else { hi = mid } }
        return lo - 1
    }
    /// 这一刻前后两个位置点之间的速度（米/秒）。
    private static func speed(_ rm: [Double], _ raw: [(Double, Double)], _ m: Double) -> Double {
        let i = idx(rm, m)
        guard i >= 0, i + 1 < rm.count else { return 0 }
        let dt = (rm[i + 1] - rm[i]) * 60
        guard dt > 0, dt < 1800 else { return 0 }
        let a = raw[i], b = raw[i + 1]
        return hypot((b.0 - a.0) * 111_320, (b.1 - a.1) * 111_320 * cos(a.0 * .pi / 180)) / dt
    }
    /// 是不是在走动。走动时心率高是活动，不算压力。
    func moving(_ m: Double) -> Bool { Self.speed(routeM, routeRaw, m) > 0.4 }
    func hrAt(_ m: Double) -> Int? {
        let i = Self.idx(hrM, m)
        let c = [i, i + 1].filter { $0 >= 0 && $0 < hrM.count }.min { abs(hrM[$0] - m) < abs(hrM[$1] - m) }
        guard let c, abs(hrM[c] - m) < 20 else { return nil }
        return Int(hrV[c])
    }
    func said(_ m: Double) -> Int { Self.idx(lineM, m) + 1 }
    /// 这一刻是什么声音（说话 / 音乐 / 安静…）。不在任何一段里（那会儿没在录）就是 nil。
    func kindAt(_ m: Double) -> String? {
        let i = Self.idx(actM, m)
        return i >= 0 && m <= actB[i] + 0.5 ? actK[i] : nil
    }
    func placeAt(_ m: Double) -> String? {
        if let s = stays.last(where: { $0.a <= m && m <= $0.b }) { return s.name }
        let i = Self.idx(placeM, m)
        return i >= 0 ? placeN[i] : nil
    }
    /// 路线上到这一刻为止有几个点。
    func routeCount(_ m: Double) -> Int { Self.idx(routeM, m) + 1 }
    func coordAt(_ m: Double) -> CLLocationCoordinate2D? {
        guard !routeC.isEmpty else { return nil }
        let i = Self.idx(routeM, m)
        guard i >= 0 else { return routeC[0] }
        guard i + 1 < routeC.count else { return routeC[i] }
        let u = (m - routeM[i]) / max(0.0001, routeM[i + 1] - routeM[i]), a = routeC[i], b = routeC[i + 1]
        return .init(latitude: a.latitude + (b.latitude - a.latitude) * u, longitude: a.longitude + (b.longitude - a.longitude) * u)
    }
}

/// 颜色：跟着系统的浅色 / 深色走。
private struct Pal {
    let dark: Bool
    var bg: LinearGradient {
        dark ? LinearGradient(colors: [Color(red: 0.04, green: 0.06, blue: 0.16), Color(red: 0.05, green: 0.09, blue: 0.21), Color(red: 0.04, green: 0.06, blue: 0.16)], startPoint: .top, endPoint: .bottom)
             : LinearGradient(colors: [Color(red: 0.86, green: 0.89, blue: 0.95), Color(red: 0.91, green: 0.93, blue: 0.97)], startPoint: .top, endPoint: .bottom)
    }
    var ink: Color { dark ? Color(red: 0.91, green: 0.93, blue: 0.96) : Color(red: 0.07, green: 0.08, blue: 0.10) }
    var faint: Color { dark ? Color(red: 0.60, green: 0.64, blue: 0.74) : Color(red: 0.30, green: 0.34, blue: 0.42) }
    var grid: Color { dark ? .white.opacity(0.10) : Color(red: 0.25, green: 0.30, blue: 0.45).opacity(0.22) }
    var spine: Color { dark ? .white.opacity(0.28) : Color(red: 0.25, green: 0.30, blue: 0.45).opacity(0.55) }
    var cardBG: Color { dark ? .white.opacity(0.06) : .white }
    var cardLine: Color { dark ? Color.white.opacity(0.10) : Color(red: 0.25, green: 0.30, blue: 0.45).opacity(0.18) }
    var stayBG: Color { dark ? Color(red: 0.12, green: 0.40, blue: 0.33) : Color(red: 0.13, green: 0.56, blue: 0.44) }
    var stayInk: Color { dark ? Color(red: 0.85, green: 1, blue: 0.94) : .white }
    var talk: Color { dark ? Color(red: 0.95, green: 0.72, blue: 0.02) : Color(red: 0.72, green: 0.47, blue: 0.0) }
    var talkFill: Color { dark ? talk.opacity(0.10) : Color(red: 1, green: 0.94, blue: 0.76) }
    func kind(_ k: String) -> Color {
        switch k {
        case "speech": return talk
        case "mixed": return Color(red: 0.93, green: 0.45, blue: 0.35)
        case "music": return Color(red: 0.55, green: 0.40, blue: 0.92)
        default: return dark ? Color.white.opacity(0.35) : Color(red: 0.45, green: 0.50, blue: 0.60)
        }
    }
    var dot: Color { dark ? Color(red: 0.05, green: 0.08, blue: 0.19) : Color(red: 0.89, green: 0.91, blue: 0.96) }
    let heart = Color(red: 1, green: 0.42, blue: 0.55)
    let now = Color(red: 1, green: 0.23, blue: 0.36)
}

private func hhmm(_ m: Double) -> String { String(format: "%02d:%02d", Int(m) / 60 % 24, Int(m) % 60) }

/// 回放这一天：上面一张卡（大字时间 + 真实地图），下面一条能上下滑的时光带。
/// 红线指着的就是「现在看的时刻」；左列是地点，中间是心率，右列是对话。
struct ReplayView: View {
    let day: DayData
    let live: Bool                             // 看的是今天：红线跟着「现在」走，新转出来的话自己冒出来
    @Environment(\.colorScheme) private var scheme
    @State private var follow: Bool            // 正跟着现在；手一滑就停，点「回到现在」再跟
    @State private var nowM = ReplayModel.currentMinute()
    @State private var m = 0.0                 // 红线指着的时刻（当天第几分钟）
    @State private var open: Segment?
    @State private var claimLine: Line?
    @State private var playing = false
    @State private var drive: Double?          // 要滚到的位置
    @AppStorage("onlyMe") private var onlyMe = false           // 设置 → 我的声音 →「时间轴只看我说的」

    init(day: DayData, live: Bool = false) {
        self.day = day; self.live = live
        _follow = State(initialValue: live && Config.arg("-at") == nil && !Config.autoplay)
    }

    private var model: ReplayModel { ReplayModel.get(day: day, live: live, now: nowM, onlyMe: onlyMe) }
    private var pal: Pal { Pal(dark: scheme == .dark) }
    /// 一打开停在哪：今天是「现在」，别的日子是最后一段对话；录屏时 -at 分钟 指定，-autoplay 从头放。
    private func startM(_ md: ReplayModel) -> Double {
        Config.arg("-at") ?? (Config.autoplay ? md.m0 : follow ? nowM : (md.segM.last ?? md.m0))
    }

    var body: some View {
        let md = model
        GeometryReader { g in
            let topH = 214.0, bandH = max(200, g.size.height - topH - 12), lineY = bandH * 0.42
            ZStack(alignment: .top) {
                pal.bg
                VStack(spacing: 10) {
                    topCard(md).frame(height: topH - 10).padding(.horizontal, 12).padding(.top, 10)
                    band(md, height: bandH, lineY: lineY)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
        }
        .sheet(item: $open) { s in
            NavigationStack {
                List(onlyMe && s.lines.contains { $0.who != nil } ? s.lines.filter { $0.who == "me" } : s.lines) { l in
                    HStack(alignment: .top) {
                        Text(clock(l.t)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        Button {
                            if l.who != "me" { claimLine = l }
                        } label: {
                            WhoTag(who: l.who ?? "other")
                        }.buttonStyle(.plain)
                        Text(l.text).foregroundStyle(l.hide == true ? Color.secondary.opacity(0.6) : l.low == true ? Color.secondary : Color.primary)
                        if l.hide == true { Spacer(minLength: 4); Text("听不清").font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 1).background(Color.soft, in: Capsule()) }
                    }
                }.navigationTitle("\(clock(s.start_ms)) – \(clock(s.end_ms))").navigationBarTitleDisplayMode(.inline)
                .sheet(item: $claimLine) { line in
                    MoloSpeakerClaimSheet(lineId: line.id, lineText: line.text).presentationDetents([.medium, .large])
                }
            }.presentationDetents([.medium, .large])
        }
        .onAppear { if m == 0 { m = startM(md) } }
    }

    // MARK: 上面那张卡
    private func topCard(_ md: ReplayModel) -> some View {
        let p = pal
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(dayTitle(md)).font(.system(size: 11.5)).foregroundStyle(p.faint)
                    if follow {
                        HStack(spacing: 3) { Circle().fill(p.now).frame(width: 6, height: 6); Text("实时") }
                            .font(.system(size: 10.5, weight: .bold)).foregroundStyle(p.now)
                            .padding(.horizontal, 6).padding(.vertical, 1).background(p.now.opacity(0.14), in: Capsule())
                    }
                }
                Text(hhmm(m)).font(.system(size: 44, weight: .heavy).monospacedDigit()).foregroundStyle(p.ink).minimumScaleFactor(0.7)
                Spacer(minLength: 2)
                HStack(spacing: 6) {
                    Text("已说 \(md.said(m)) 句").font(.system(size: 15, weight: .bold)).foregroundStyle(p.ink)
                    if let k = md.kindAt(m), let name = ReplayModel.kindName[k] {
                        Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(p.kind(k))
                            .padding(.horizontal, 7).padding(.vertical, 1).background(p.kind(k).opacity(0.15), in: Capsule())
                    }
                }
                if let place = md.placeAt(m) { Label(displayName(place), systemImage: "mappin.and.ellipse").font(.system(size: 11.5)).foregroundStyle(p.faint).lineLimit(1) }
                if let h = md.hrAt(m) {
                    HStack(spacing: 6) {
                        Text("♥ \(h) 次/分").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.heart)
                        let lv = md.moving(m) ? 3 : h > 90 ? 2 : h > 80 ? 1 : 0
                        Text([String(localized: "压力 低"), String(localized: "压力 中"), String(localized: "压力 高"), String(localized: "在走路")][lv]).font(.system(size: 11, weight: .semibold))
                            .foregroundStyle([Color.green, .orange, p.heart, .blue][lv]).padding(.horizontal, 7).padding(.vertical, 1)
                            .background([Color.green, .orange, p.heart, .blue][lv].opacity(0.15), in: Capsule())
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            // 地图一分钟动一次（跟着现在时用最新的位置），滑动时不跟着每一帧重画
            ReplayMap(model: md, at: follow ? 1e9 : floor(m), faint: p.faint).equatable()
                .frame(width: 160).clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .padding(12)
        .background(p.cardBG, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(p.cardLine, lineWidth: 1))
        .shadow(color: .black.opacity(p.dark ? 0 : 0.10), radius: 10, y: 3)
    }

    private func dayTitle(_ md: ReplayModel) -> String {
        L10n.date(Date(timeIntervalSince1970: md.base / 1000), zh: "M 月 d 日 EEE", en: "MMMdEEE")
    }

    // MARK: 时光带
    private func band(_ md: ReplayModel, height: Double, lineY: Double) -> some View {
        let p = pal, total = md.height + height
        return ZStack(alignment: .topLeading) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    ZStack(alignment: .topLeading) {
                        // 画一次就不动的那一大块：数据没变时，滑动不会让它重画
                        BandStatic(model: md, pad: lineY, dark: p.dark) { open = $0 }.equatable()
                        if #available(iOS 18.0, *) {} else {
                            GeometryReader { gg in Color.clear.preference(key: OffsetKey.self, value: -gg.frame(in: .named("band")).minY) }
                            LegacyAnchors(model: md).equatable()
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: total, maxHeight: total, alignment: .topLeading)
                }
                .coordinateSpace(name: "band")
                .onPreferenceChange(OffsetKey.self) { off in m = md.m(max(0, off)) }
                .modifier(TrackScroll { off in m = md.m(max(0, off)) })
                .modifier(DriveScroll(y: $drive))
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { go(startM(md), md, proxy) }
                    if Config.autoplay { DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { playing = true } }
                }
                .task(id: "\(follow)|\(md.key)") {
                    // 数据变了：没在跟的话，把红线留在原来那一刻；在跟的话，每 2 秒跟到现在
                    guard follow else { if !playing, m > 0 { go(m, md, proxy) }; return }
                    while !Task.isCancelled {
                        nowM = ReplayModel.currentMinute()
                        go(nowM, md, proxy)
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
                .task(id: playing) {
                    guard playing else { return }
                    let speed = 62.0                                   // 每秒滚过多少点
                    if #available(iOS 18.0, *) {                       // 一帧一帧地挪，匀速
                        var y = md.y(m), last = Date()
                        while playing && y < md.height {
                            try? await Task.sleep(nanoseconds: 16_000_000)
                            let t = Date(); y += t.timeIntervalSince(last) * speed; last = t
                            drive = y
                        }
                    } else {                                           // 老系统：每 2 分钟一个锚点，一格一格滚
                        var k = Int(m / 2) * 2
                        while playing && Double(k) < md.m1 {
                            k += 2
                            let dt = max(0.016, (md.y(Double(k)) - md.y(Double(k - 2))) / speed)
                            withAnimation(.linear(duration: dt)) { proxy.scrollTo(k, anchor: .top) }
                            try? await Task.sleep(nanoseconds: UInt64(dt * 1e9))
                        }
                    }
                    playing = false
                }
            }
            // 停留很长时，它的名字钉在左上角，不会滚出去
            if let s = md.stays.last(where: { md.y($0.a) + lineY < md.y(m) - 4 && md.y($0.b) + lineY > md.y(m) + 52 }) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayName(s.name)).font(.system(size: 13, weight: .bold)).lineLimit(1)
                    Text(String(localized: "待了 \(dur(Int((s.b - s.a) * 60000)))")).font(.system(size: 11)).opacity(0.8)
                }.foregroundStyle(p.stayInk).padding(8).offset(x: 12, y: 2).allowsHitTesting(false)
            }
            // 红线和时间
            ZStack(alignment: .leading) {
                Rectangle().fill(p.now).frame(height: 1.5).shadow(color: p.now.opacity(0.6), radius: 4)
                Text((follow ? String(localized: "现在") + " " : "") + hhmm(m)).font(.system(size: 12, weight: .bold).monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 2).background(p.now, in: Capsule()).offset(x: follow ? 112 : 130)
            }.offset(y: lineY).allowsHitTesting(false)
            // 播放（跟着现在的时候用不上）
            if !follow {
                Button { playing.toggle() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 17, weight: .bold))
                        .frame(width: 48, height: 48).background(p.dark ? Color.white : Color.black, in: Circle())
                        .foregroundStyle(p.dark ? Color.black : Color.white).shadow(color: .black.opacity(0.3), radius: 8, y: 3)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(14)
            }
            if live && !follow {
                Button { playing = false; nowM = ReplayModel.currentMinute(); follow = true } label: {
                    Label("回到现在", systemImage: "arrow.down.to.line").font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14).frame(height: 40).background(p.now, in: Capsule()).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(14)
            }
        }
        .frame(height: height)
        .simultaneousGesture(DragGesture(minimumDistance: 2).onChanged { _ in
            if playing { playing = false }
            if follow { follow = false }
        })
    }

    /// 把红线挪到某一刻。
    private func go(_ mm: Double, _ md: ReplayModel, _ proxy: ScrollViewProxy) {
        if #available(iOS 18.0, *) { drive = md.y(mm) } else { proxy.scrollTo(Int(mm / 2) * 2, anchor: .top) }
    }
}

/// 时光带里画一次就不动的内容：整点线、地点、心率线、对话框、收尾的那张卡。
/// 只有数据（model）、颜色或上面留的空变了才重画；红线挪动时不重画。
private struct BandStatic: View, Equatable {
    let model: ReplayModel
    let pad: Double
    let dark: Bool
    let open: (Segment) -> Void
    static func == (a: BandStatic, b: BandStatic) -> Bool { a.model === b.model && a.pad == b.pad && a.dark == b.dark }

    var body: some View {
        let md = model, p = Pal(dark: dark)
        GeometryReader { g in
            let w = g.size.width, leftW = w * 0.34 - 12, hrX = w * 0.34, hrW = w * 0.12, rightX = w * 0.48, rightW = w * 0.52 - 12
            ZStack(alignment: .topLeading) {
                // 整点
                ForEach(Array(stride(from: Int(ceil(md.m0 / 60)), through: Int(md.m1 / 60), by: 1)), id: \.self) { h in
                    Rectangle().fill(p.grid).frame(width: w, height: 1).offset(y: pad + md.y(Double(h * 60)))
                    Text(String(format: "%02d:00", h % 24)).font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(p.faint)
                        .frame(width: w - 8, alignment: .trailing).offset(y: pad + md.y(Double(h * 60)) - 13)
                }
                Rectangle().fill(p.spine).frame(width: 2, height: md.height).offset(x: hrX + hrW / 2 - 1, y: pad)
                // 在干什么：贴着对话框左边的一条色带，一种声音一种颜色（安静不画）
                ForEach(["other", "music", "mixed", "speech"], id: \.self) { k in
                    Path { path in
                        for r in md.runs where r.kind == k {
                            let y0 = pad + md.y(r.a)
                            path.addRoundedRect(in: CGRect(x: rightX - 8, y: y0, width: 4, height: max(2, pad + md.y(r.b) - y0)), cornerSize: CGSize(width: 2, height: 2))
                        }
                    }.fill(p.kind(k))
                }
                // 地点
                ForEach(md.stays) { s in
                    let y0 = pad + md.y(s.a), hh = max(40, md.y(s.b) - md.y(s.a) - 3)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(displayName(s.name)).font(.system(size: 13, weight: .bold)).lineLimit(1)
                        Text(String(localized: "待了 \(dur(Int((s.b - s.a) * 60000)))")).font(.system(size: 11)).opacity(0.8)
                    }
                    .foregroundStyle(p.stayInk).padding(8)
                    .frame(width: leftW, height: hh, alignment: .topLeading)
                    .background(p.stayBG, in: RoundedRectangle(cornerRadius: 10)).clipped()
                    .offset(x: 12, y: y0)
                }
                // 心率线和每段对话开头的小圆点：各画成一条路径
                Path { path in
                    for (i, mm) in md.hrM.enumerated() {
                        let pt = CGPoint(x: hrX + hrW * min(1, max(0, (md.hrV[i] - 55) / 50)), y: pad + md.y(mm))
                        if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                    }
                }.stroke(p.heart, lineWidth: dark ? 1.6 : 2.2)
                Path { path in
                    for mm in md.segM { path.addEllipse(in: CGRect(x: hrX + hrW / 2 - 5, y: pad + md.y(mm) - 5, width: 10, height: 10)) }
                }.fill(p.talk)
                // 这一天到这儿：收个尾
                VStack(alignment: .leading, spacing: 7) {
                    Text(md.live ? "今天到现在" : "这一天到这儿").font(.system(size: 12, weight: .semibold)).foregroundStyle(p.faint)
                    Text("\(md.day.segments.count) 段对话 · \(md.day.clear) 句 · 去过 \(md.places) 个地方").font(.system(size: 16, weight: .bold)).foregroundStyle(p.ink)
                    if let sm = md.day.sound_ms, !sm.isEmpty {
                        HStack(spacing: 8) {
                            ForEach(["speech", "mixed", "music", "other", "quiet"], id: \.self) { k in
                                if let v = sm[k], v >= 30_000 {
                                    HStack(spacing: 4) {
                                        RoundedRectangle(cornerRadius: 1.5).fill(k == "quiet" ? p.grid : p.kind(k)).frame(width: 4, height: 11)
                                        Text((["mixed": String(localized: "带音乐的人声"), "other": String(localized: "其他")][k] ?? ReplayModel.kindName[k] ?? k) + " " + dur(v).replacingOccurrences(of: " 分钟", with: "分")).font(.system(size: 11.5)).foregroundStyle(p.faint)
                                    }
                                }
                            }
                        }.lineLimit(1).minimumScaleFactor(0.7)
                    }
                    if let k = md.peak {
                        Divider().opacity(0.5)
                        Text("心率最高的时候（不算走路）").font(.system(size: 12)).foregroundStyle(p.faint)
                        HStack(spacing: 8) {
                            Text("♥ \(k.bpm)").font(.system(size: 22, weight: .heavy).monospacedDigit()).foregroundStyle(p.heart)
                            Text(hhmm(k.m) + (k.place.map { " · " + displayName($0) } ?? "")).font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink)
                        }
                        if let t = k.said { Text("「\(t)」").font(.system(size: 13)).foregroundStyle(p.ink.opacity(0.85)).fixedSize(horizontal: false, vertical: true) }
                    }
                }
                .padding(14).frame(width: w - 24, alignment: .leading)
                .background(p.cardBG, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(p.cardLine, lineWidth: 1))
                .offset(x: 12, y: pad + md.height + 22)
                // 对话
                ForEach(md.boxes) { b in
                    if let seg = b.seg, b.faint {                        // 整段听不清：一行淡字，点开还能看
                        Button { open(seg) } label: {
                            Text(b.head).font(.system(size: 12)).foregroundStyle(p.faint)
                                .padding(.horizontal, 9).frame(width: rightW, height: b.h, alignment: .leading)
                                .background(p.grid.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain).offset(x: rightX, y: pad + b.y)
                    } else if let seg = b.seg {
                        Button { open(seg) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(b.head).font(.system(size: 12, weight: .bold)).foregroundStyle(p.talk)
                                Text(Self.rich(b.lines, ink: p.ink)).font(.system(size: 12)).lineLimit(b.limit)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 7)
                            .frame(width: rightW, height: b.h, alignment: .topLeading)
                            .background(p.talkFill, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(p.talk, lineWidth: dark ? 1.5 : 2))
                        }.buttonStyle(.plain).offset(x: rightX, y: pad + b.y)
                    } else {                                           // 一段音乐：只有一行字
                        Text(b.head).font(.system(size: 12, weight: .semibold)).foregroundStyle(p.kind("music"))
                            .padding(.horizontal, 9).frame(width: rightW, height: b.h, alignment: .leading)
                            .background(p.kind("music").opacity(dark ? 0.14 : 0.10), in: RoundedRectangle(cornerRadius: 8))
                            .offset(x: rightX, y: pad + b.y)
                    }
                }
            }
        }
    }
}

extension BandStatic {
    /// 框里的字：拿不准的句子颜色淡一些。
    static func rich(_ lines: [(text: String, low: Bool)], ink: Color) -> AttributedString {
        var out = AttributedString()
        for (i, l) in lines.enumerated() {
            var a = AttributedString(l.text + (i + 1 < lines.count ? "\n" : ""))
            a.foregroundColor = ink.opacity(l.low ? 0.42 : 0.88)
            out += a
        }
        return out
    }
}

/// 上面那张卡里的地图。只在「第几分钟」或数据变了时重画。
private struct ReplayMap: View, Equatable {
    let model: ReplayModel
    let at: Double
    let faint: Color
    @State private var camera: MapCameraPosition = .automatic
    static func == (a: ReplayMap, b: ReplayMap) -> Bool { a.model === b.model && a.at == b.at }

    var body: some View {
        if let c = model.coordAt(at) {
            Map(position: $camera, interactionModes: []) {
                let n = model.routeCount(at)
                if n > 1 { MapPolyline(coordinates: Array(model.routeC[0..<n])).stroke(.blue, lineWidth: 4) }
                Annotation("", coordinate: c) {
                    Circle().fill(.blue).frame(width: 13, height: 13).overlay(Circle().stroke(.white, lineWidth: 3))
                        .background(Circle().fill(.blue.opacity(0.25)).frame(width: 30, height: 30))
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))
            .onAppear { camera = .camera(MapCamera(centerCoordinate: c, distance: 1800)) }
            .onChange(of: "\(c.latitude),\(c.longitude)") {
                withAnimation(.easeOut(duration: 0.25)) { camera = .camera(MapCamera(centerCoordinate: c, distance: 1800)) }
            }
        } else {
            ZStack {
                Color.secondary.opacity(0.15)
                VStack(spacing: 6) { Image(systemName: "map"); Text("这时候还没有位置").font(.system(size: 11)) }.foregroundStyle(faint)
            }
        }
    }
}

/// 老系统（iOS 17）滚动用的锚点：每 2 分钟一个。
private struct LegacyAnchors: View, Equatable {
    let model: ReplayModel
    static func == (a: LegacyAnchors, b: LegacyAnchors) -> Bool { a.model === b.model }
    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(stride(from: Int(model.m0), through: Int(model.m1), by: 2)), id: \.self) { k in
                Color.clear.frame(width: 1, height: max(0.01, model.y(Double(k + 2)) - model.y(Double(k)))).id(k)
            }
        }.allowsHitTesting(false)
    }
}

private struct OffsetKey: PreferenceKey {
    static var defaultValue = 0.0
    static func reduce(value: inout Double, nextValue: () -> Double) { value = nextValue() }
}

/// iOS 18 起直接读滚动位置（比 GeometryReader 可靠）。
private struct TrackScroll: ViewModifier {
    let set: (Double) -> Void
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Double.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, y in set(y) }
        } else { content }
    }
}

/// 把时光带滚到指定位置（iOS 18 起）。
private struct DriveScroll: ViewModifier {
    @Binding var y: Double?
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) { content.modifier(Driver(y: $y)) } else { content }
    }
    @available(iOS 18.0, *)
    private struct Driver: ViewModifier {
        @Binding var y: Double?
        @State private var pos = ScrollPosition()
        func body(content: Content) -> some View {
            content.scrollPosition($pos).onChange(of: y) { _, v in if let v { pos.scrollTo(y: v) } }
        }
    }
}
