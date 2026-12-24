import AVFoundation
import SwiftUI

// MARK: 第三栏「总结」v5 极简呼吸版（用户 12-08 定稿，原型 design/v5-summary）
// ① 洞察：不分日 / 周 / 月，AI 跨天自己挑，一张卡最多 3 条（/v1/insights）
// ② 灵感库：「近 2 天 | ★ 收藏」；没收藏的 48 小时自动清走，收藏的一直留着，可以一键汇总（/v1/sparks）
// ③ 底部浮空的「问 AI」胶囊（AskAISheet）。打捞池平时只占一行虚线，点了才看。

@MainActor
final class SummaryModel: ObservableObject {
    @Published var insights: InsightList? = V5API.cached("/v1/insights", as: InsightList.self)
    @Published var recent: SparkList? = V5API.cached("/v1/sparks?view=recent", as: SparkList.self)
    @Published var saved: SparkList? = V5API.cached("/v1/sparks?view=saved", as: SparkList.self)
    @Published var error: String?
    func load() async {
        async let i = try? V5API.get("/v1/insights", as: InsightList.self)
        async let r = try? V5API.get("/v1/sparks?view=recent", as: SparkList.self)
        async let s = try? V5API.get("/v1/sparks?view=saved", as: SparkList.self)
        let (ii, rr, ss) = await (i, r, s)
        if let ii { insights = ii }
        if let rr { recent = rr }
        if let ss { saved = ss }
        error = (ii == nil && rr == nil) ? String(localized: "现在连不上家里，先显示上次存的") : nil
    }
    func star(_ sp: SparkItem) async {
        struct R: Decodable { let ok: Bool }
        _ = try? await V5API.send("/v1/sparks/\(sp.id)", json: ["saved": !sp.saved], as: R.self)
        if DemoV5.on {                                      // 演示：只在手机上改
            func flip(_ l: SparkList?) -> SparkList? { l.map { SparkList(view: $0.view, ttl_h: $0.ttl_h, sparks: $0.sparks.map { x in var y = x; if y.id == sp.id { y.saved.toggle() }; return y }, counts: $0.counts) } }
            recent = flip(recent); saved = flip(saved).map { SparkList(view: $0.view, ttl_h: $0.ttl_h, sparks: $0.sparks.filter(\.saved) + (sp.saved ? [] : [{ var y = sp; y.saved = true; return y }()]), counts: $0.counts) }
            return
        }
        await load()
    }
}

struct SummaryV5View: View {
    var body: some View {
        MoloReviewsView()
    }
}

struct LegacySummaryV5View: View {
    @StateObject private var m = SummaryModel()
    @AppStorage("xrayMode") private var xray = false
    @State private var tab = 0                      // 0 近 2 天 · 1 收藏
    @State private var openInsight: Insight?
    @State private var openSpark: SparkItem?
    @State private var asking: String?              // 非 nil = 打开问 AI（带着一句预填的话）
    @State private var showRescue = false
    @State private var showSynth = false
    @StateObject private var player = ClipPlayer()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("总结").font(.system(size: 30, weight: .bold)).foregroundStyle(V5.ink)
                    Spacer()
                    Button { withAnimation(.easeInOut(duration: 0.2)) { xray.toggle() } } label: {
                        Text(xray ? "◉ 透视" : "◎ X-Ray").font(.system(size: 12.5, weight: .bold)).foregroundStyle(xray ? .white : V5.xray)
                            .padding(.horizontal, 11).padding(.vertical, 6).background(xray ? AnyShapeStyle(V5.xray) : AnyShapeStyle(V5.xraySoft), in: Capsule())
                    }.buttonStyle(.plain)
                }.padding(.top, 8)
                if let e = m.error { Text(e).font(.system(size: 12)).foregroundStyle(V5.amber) }
                insightsCard
                sparksSection
            }.padding(.horizontal, 18).padding(.bottom, 24)
        }
        .background(V5Background())
        .safeAreaInset(edge: .bottom) { askBar.padding(.horizontal, 18).padding(.bottom, 8) }
        .refreshable { await m.load() }
        .task { while !Task.isCancelled { await m.load(); try? await Task.sleep(nanoseconds: 60_000_000_000) } }
        .sheet(item: $openInsight) { i in InsightSheet(ins: i, ask: { q in openInsight = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { asking = q } }, done: { Task { await m.load() } }).presentationDetents([.medium, .large]) }
        .sheet(item: $openSpark) { sp in SparkSheet(sp: sp, player: player) { Task { await m.star(sp); openSpark = nil } }.presentationDetents([.medium]) }
        .sheet(item: Binding(get: { asking.map { AskSeed(q: $0) } }, set: { asking = $0?.q })) { s in AskAISheet(seed: s.q) { Task { await m.load() } }.presentationDetents([.large]) }
        .sheet(isPresented: $showRescue) { RescueSheet { Task { await m.load() } }.presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showSynth) { SynthSheet().presentationDetents([.medium, .large]) }
    }
    struct AskSeed: Identifiable { let q: String; var id: String { q } }

    // MARK: ① 洞察
    private var insightsCard: some View {
        let list = m.insights?.insights ?? []
        return VStack(alignment: .leading, spacing: 8) {
            V5Section(title: String(localized: "洞察"), right: list.isEmpty ? nil : String(localized: "最多 3 条 · AI 跨天挑的"))
            VStack(alignment: .leading, spacing: 0) {
                if list.isEmpty {
                    Text(m.insights?.busy == true ? "AI 正在读最近两周…" : m.insights == nil ? "在取…" : "最近没有值得说的规律。宁缺毋滥，有了再出现。")
                        .font(.system(size: 13.5)).foregroundStyle(V5.sub).padding(.vertical, 16)
                }
                ForEach(Array(list.enumerated()), id: \.element.id) { i, ins in
                    Button { openInsight = ins } label: {
                        HStack(alignment: .center, spacing: 10) {
                            let c = InsightSheet.color(ins.tag)
                            Text(displayName(ins.tag)).font(.system(size: 11, weight: .bold)).foregroundStyle(c.0).padding(.horizontal, 7).padding(.vertical, 3).background(c.1, in: RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ins.short ?? ins.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(V5.ink).multilineTextAlignment(.leading).lineLimit(2)
                                if xray, let sp = ins.span { Text("[X-RAY] \(sp) · \(ins.evidence.count) 条依据").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(V5.xray) }
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(V5.faint)
                        }.padding(.vertical, 13).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if i < list.count - 1 { Divider().opacity(0.6) }
                }
            }.padding(.horizontal, 15).porcelain(24)
        }
    }

    // MARK: ② 灵感库
    private var sparksSection: some View {
        let list = (tab == 0 ? m.recent : m.saved)?.sparks ?? []
        let nRecent = m.recent?.counts["recent"] ?? 0, nSaved = m.recent?.counts["saved"] ?? m.saved?.sparks.count ?? 0
        let nPool = m.recent?.counts["filtered"] ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Text("灵感库").font(.system(size: 17, weight: .bold)).foregroundStyle(V5.ink)
                Spacer()
                HStack(spacing: 0) {
                    seg("近 2 天 \(nRecent)", 0); seg("★ 收藏 \(nSaved)", 1)
                }.padding(2).background(V5.cardSoft, in: Capsule()).overlay(Capsule().strokeBorder(V5.border, lineWidth: 0.5))
            }
            if tab == 1 && !list.isEmpty {
                Button { showSynth = true } label: {
                    Label("一键汇总收藏的 \(list.count) 条", systemImage: "wand.and.stars").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(V5.accent)
                        .frame(maxWidth: .infinity).padding(.vertical, 11).background(V5.accentSoft, in: RoundedRectangle(cornerRadius: 14))
                }.buttonStyle(.plain)
            }
            if list.isEmpty {
                Text(tab == 0 ? "近 2 天还没有灵感。独白或聊天里说出想法，段结束几分钟后会出现在这里。" : "还没有收藏的灵感。在「近 2 天」里点 ☆，就会一直留着。")
                    .font(.system(size: 13)).foregroundStyle(V5.faint).multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 24).padding(.horizontal, 12).porcelain(20)
            }
            ForEach(list) { sp in sparkCard(sp) }
            if nPool > 0 {
                Button { showRescue = true } label: {
                    HStack {
                        Text("48 小时内另有 \(nPool) 条零碎念叨没推上来").foregroundStyle(V5.sub)
                        Spacer()
                        Text("透视打捞 ›").fontWeight(.bold).foregroundStyle(V5.xray)
                    }.font(.system(size: 12.5)).padding(.horizontal, 14).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 16).strokeBorder(V5.xray.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }.buttonStyle(.plain)
            }
        }
    }
    private func seg(_ t: LocalizedStringKey, _ i: Int) -> some View {
        Button { withAnimation(.easeInOut(duration: 0.18)) { tab = i } } label: {
            Text(t).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(tab == i ? V5.ink : V5.sub).padding(.horizontal, 10).padding(.vertical, 4)
                .background { if tab == i { Capsule().fill(V5.cardSolid).shadow(color: .black.opacity(0.1), radius: 2, y: 1) } }
        }.buttonStyle(.plain)
    }

    static func sourceLabel(_ sp: SparkItem) -> String {
        switch sp.origin == "ask" ? "ask" : sp.origin == "manual" ? "manual" : sp.source ?? "" {
        case "ask": return String(localized: "✦ 问 AI 存的")
        case "manual": return String(localized: "✎ 你摘的")
        case "chat": return String(localized: "💬 聊出来的") + (sp.place.map { " · \(displayName($0))" } ?? "")
        default: return String(localized: "🎙 独白") + (sp.place.map { " · \(displayName($0))" } ?? "")
        }
    }

    private func sparkCard(_ sp: SparkItem) -> some View {
        let urgent = (sp.left_h ?? 99) <= 12
        return Button { openSpark = sp } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    V5Chip(text: Self.sourceLabel(sp), color: sp.source == "chat" ? V5.blue : V5.accent, bg: sp.source == "chat" ? V5.blueSoft : V5.accentSoft)
                    Spacer()
                    if sp.saved { V5Chip(text: String(localized: "★ 一直留着"), color: V5.green, bg: V5.greenSoft) }
                    else if let h = sp.left_h { V5Chip(text: String(localized: "剩 \(Int(h.rounded()))h"), color: urgent ? V5.amber : V5.faint, bg: urgent ? V5.amberSoft : V5.cardSoft) }
                }
                Text(sp.title).font(.system(size: 15, weight: .bold)).foregroundStyle(V5.ink).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                if sp.quote != sp.title { Text("「\(sp.quote)」").font(.system(size: 13.5)).foregroundStyle(V5.sub).lineSpacing(2).lineLimit(3).multilineTextAlignment(.leading) }
                HStack(spacing: 8) {
                    Text(sp.when ?? "").font(.system(size: 11.5)).foregroundStyle(V5.faint)
                    Spacer()
                    if let t = sp.t_ms, let d = sp.dur_ms, d > 0 {
                        Button { player.toggle(id: sp.id, a: t, b: t + d) } label: {
                            Text(player.playing == sp.id ? "❚❚ 在听" : "▶ 0:\(String(format: "%02d", min(59, d / 1000)))").font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(player.playing == sp.id ? .white : V5.sub).padding(.horizontal, 9).padding(.vertical, 4)
                                .background(player.playing == sp.id ? AnyShapeStyle(V5.accent) : AnyShapeStyle(V5.cardSoft), in: Capsule())
                        }.buttonStyle(.plain)
                    }
                    Button { Task { await m.star(sp) } } label: {
                        Text(sp.saved ? "★ 已收藏" : "☆ 收藏").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(sp.saved ? V5.green : V5.accent)
                            .padding(.horizontal, 9).padding(.vertical, 4).background(sp.saved ? V5.greenSoft : V5.accentSoft, in: Capsule())
                    }.buttonStyle(.plain)
                }
                if xray { XrayLine(text: String(localized: "[X-RAY] 把握 \(sp.conf.map { String(format: "%.2f", $0) } ?? "—") · \(sp.origin == "auto" ? String(localized: "AI 从这段里挑的") : sp.origin == "ask" ? String(localized: "问 AI 的回答") : String(localized: "你手动摘的")) · \(displayName(sp.topic ?? "其他"))")) }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .porcelain(20, stroke: sp.saved ? V5.green.opacity(0.3) : V5.border)
        }.buttonStyle(PressStyle())
    }

    // MARK: ③ 问 AI 胶囊
    private var askBar: some View {
        Button { asking = "" } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkle").font(.system(size: 14, weight: .bold)).foregroundStyle(V5.accent)
                Text("问 AI：汇总想法、查某段对话、看压力…").font(.system(size: 13.5)).foregroundStyle(V5.sub).lineLimit(1)
                Spacer(minLength: 4)
                Text("提问").font(.system(size: 12.5, weight: .bold)).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 6).background(V5.accent, in: Capsule())
            }.padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .background(V5.card.opacity(0.6), in: Capsule())
            .overlay(Capsule().strokeBorder(V5.border, lineWidth: 0.5))
            .shadow(color: V5.shadow.opacity(0.14), radius: 16, y: 6)
        }.buttonStyle(PressStyle())
    }
}

/// 放一小段原声（/v1/audio，最长 2 分钟）
@MainActor
final class ClipPlayer: ObservableObject {
    @Published var playing: Int?
    private var p: AVAudioPlayer?
    func toggle(id: Int, a: Int, b: Int) {
        if playing == id { p?.stop(); playing = nil; return }
        p?.stop(); playing = id
        Task {
            guard !DemoV5.on, let r = try? Server.request("/v1/audio?start_ms=\(a - 300)&end_ms=\(b + 300)"),
                  let (data, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 else {
                try? await Task.sleep(nanoseconds: 1_500_000_000); if playing == id { playing = nil }; return
            }
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            p = try? AVAudioPlayer(data: data)
            p?.play()
            let dur = p?.duration ?? 0
            try? await Task.sleep(nanoseconds: UInt64((dur + 0.2) * 1e9))
            if playing == id { playing = nil }
        }
    }
}

struct InsightSheet: View {
    let ins: Insight
    var ask: (String) -> Void
    var done: () -> Void
    @Environment(\.dismiss) private var dismiss
    static func color(_ tag: String) -> (Color, Color) { tag == "汇聚" ? (V5.purple, V5.purpleSoft) : tag == "跟进" ? (V5.blue, V5.blueSoft) : (V5.green, V5.greenSoft) }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: "\(displayName(ins.tag)) · \(ins.span ?? "")").font(.system(size: 12, weight: .bold)).foregroundStyle(Self.color(ins.tag).0)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(ins.title).font(.system(size: 17, weight: .bold)).foregroundStyle(V5.ink).fixedSize(horizontal: false, vertical: true)
                        if let s = ins.sub { Text(s).font(.system(size: 13.5)).foregroundStyle(V5.sub) }
                        if let t = ins.tip { Text("→ " + t).font(.system(size: 14, weight: .semibold)).foregroundStyle(V5.ink).padding(.top, 2).fixedSize(horizontal: false, vertical: true) }
                    }.padding(14).frame(maxWidth: .infinity, alignment: .leading).porcelain(20)
                    Text("跨天依据").font(.system(size: 12, weight: .bold)).foregroundStyle(V5.faint).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(ins.evidence, id: \.self) { e in
                            Text(e).font(.system(size: 13.5)).foregroundStyle(V5.ink.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 10).overlay(alignment: .leading) { Capsule().fill(Self.color(ins.tag).0.opacity(0.5)).frame(width: 2.5) }
                        }
                    }.padding(14).frame(maxWidth: .infinity, alignment: .leading).porcelain(20)
                    HStack(spacing: 10) {
                        if ins.can_done == true {
                            Button {
                                Task { struct R: Decodable { let ok: Bool }; _ = try? await V5API.send("/v1/insights/\(ins.id)/done", json: [:], as: R.self); done(); dismiss() }
                            } label: { Text("✓ 做完了").frame(maxWidth: .infinity).padding(.vertical, 11).background(V5.greenSoft, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(V5.green) }
                        }
                        Button { ask(String(localized: "关于「\(ins.short ?? ins.title)」，再帮我深挖一下")) } label: {
                            Text("✦ 继续问 AI").frame(maxWidth: .infinity).padding(.vertical, 11).background(V5.accentSoft, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(V5.accent)
                        }
                    }.font(.system(size: 14, weight: .semibold)).buttonStyle(.plain)
                }.padding(16)
            }
            .background(V5Background())
            .navigationTitle("洞察").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { dismiss() } } }
        }
    }
}

struct SparkSheet: View {
    let sp: SparkItem
    @ObservedObject var player: ClipPlayer
    var star: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    V5Chip(text: "# " + displayName(sp.topic ?? "其他"), color: V5.accent, bg: V5.accentSoft)
                    Spacer()
                    V5Chip(text: sp.saved ? String(localized: "★ 一直留着") : String(localized: "没收藏 · 剩 \(Int((sp.left_h ?? 0).rounded()))h 清走"), color: sp.saved ? V5.green : V5.amber, bg: sp.saved ? V5.greenSoft : V5.amberSoft)
                }
                Text(sp.title).font(.system(size: 18, weight: .bold)).foregroundStyle(V5.ink).fixedSize(horizontal: false, vertical: true)
                Text("「\(sp.quote)」").font(.system(size: 15)).foregroundStyle(V5.ink.opacity(0.85)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "\(LegacySummaryV5View.sourceLabel(sp)) · \(sp.when ?? "")").font(.system(size: 12)).foregroundStyle(V5.faint)
                HStack(spacing: 10) {
                    if let t = sp.t_ms, let d = sp.dur_ms, d > 0 {
                        Button { player.toggle(id: sp.id, a: t, b: t + d) } label: {
                            Text(player.playing == sp.id ? "❚❚ 在听" : "▶ 听原声").frame(maxWidth: .infinity).padding(.vertical, 11).background(V5.cardSoft, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(V5.ink)
                        }
                    }
                    Button(action: star) {
                        Text(sp.saved ? "取消收藏" : "☆ 收藏，一直留着").frame(maxWidth: .infinity).padding(.vertical, 11).background(V5.accentSoft, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(V5.accent)
                    }
                }.font(.system(size: 14, weight: .semibold)).buttonStyle(.plain)
                Spacer()
            }.padding(18)
            .background(V5Background())
            .navigationTitle("灵感").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { dismiss() } } }
        }
    }
}

/// 打捞池：AI 拿不准、没推到前台的（把握 0.45–0.75），48 小时内可以捞回
struct RescueSheet: View {
    var changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var list: [SparkItem] = []
    @State private var done: Set<Int> = []
    @State private var loaded = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("AI 觉得像随口一句、拿不准是不是视频声音的，没推到前台。48 小时内觉得有用就捞回来。").font(.system(size: 13)).foregroundStyle(V5.sub)
                    if list.isEmpty { Text(loaded ? "打捞池是空的" : "在取…").font(.system(size: 13.5)).foregroundStyle(V5.faint).padding(.vertical, 20) }
                    ForEach(list) { r in RescueRow(r: r, done: done.contains(r.id)) { Task { await rescue(r) } } }
                }.padding(16)
            }
            .background(V5Background())
            .navigationTitle("48 小时打捞池").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { dismiss() } } }
            .task { list = (try? await V5API.get("/v1/sparks?view=filtered", as: SparkList.self).sparks) ?? []; loaded = true }
        }
    }
    private func rescue(_ r: SparkItem) async {
        struct R: Decodable { let ok: Bool }
        if (try? await V5API.send("/v1/sparks/rescue/\(r.id)", json: [:], as: R.self)) != nil { done.insert(r.id); UIImpactFeedbackGenerator(style: .light).impactOccurred(); changed() }
    }
}

struct RescueRow: View {
    let r: SparkItem
    var done: Bool
    var rescue: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(r.when ?? "").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(V5.faint)
                Spacer()
                Text("把握 \(r.conf.map { String(format: "%.2f", $0) } ?? "—")").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(V5.xray)
            }
            Text("「\(r.quote)」").font(.system(size: 14)).foregroundStyle(V5.ink).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(action: rescue) {
                    Text(done ? "✓ 已捞回" : "+ 捞回").font(.system(size: 12.5, weight: .bold)).foregroundStyle(done ? V5.green : V5.xray)
                        .padding(.horizontal, 12).padding(.vertical, 5).background(done ? V5.greenSoft : V5.xraySoft, in: Capsule())
                }.buttonStyle(.plain).disabled(done)
            }
        }.padding(13).porcelain(18)
    }
}

/// 收藏的一键汇总
struct SynthSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title: String?
    @State private var text: String?
    @State private var err: String?
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let text {
                        Text(title ?? "").font(.system(size: 19, weight: .bold)).foregroundStyle(V5.ink)
                        Text(text).font(.system(size: 15)).foregroundStyle(V5.ink.opacity(0.88)).lineSpacing(4).textSelection(.enabled)
                        Button { UIPasteboard.general.string = (title.map { $0 + "\n\n" } ?? "") + text } label: { Label("复制", systemImage: "doc.on.doc").font(.system(size: 14, weight: .semibold)) }.padding(.top, 6)
                    } else if let err {
                        Text(err).foregroundStyle(V5.amber)
                    } else {
                        HStack(spacing: 10) { ProgressView(); Text("AI 在把收藏的想法连起来…（约半分钟）").foregroundStyle(V5.sub) }.padding(.top, 30)
                    }
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(V5Background())
            .navigationTitle("灵感汇总").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("完成") { dismiss() } } }
            .task {
                struct R: Decodable { let title: String; let text: String }
                do { let r = try await V5API.send("/v1/sparks/synthesize", json: [:], as: R.self, timeout: 200); title = r.title; text = r.text }
                catch { err = String(localized: "没汇总成：\(error.localizedDescription)") }
            }
        }
    }
}
