import SwiftUI

// MARK: - 总结 Tab（Molo 2.0 原生一页式复盘中心：每日 / 周月 / 经验库 / 人物画像）

@MainActor
final class MoloReviewsVM: ObservableObject {
    @Published var reviews: [MoloReviewListItem] = MoloAPI.cached("/v1/molo/reviews?limit=30", as: MoloReviewsListResp.self)?.reviews ?? []
    @Published var quotas: MoloQuotas? = MoloAPI.cached("/v1/molo/reviews?limit=30", as: MoloReviewsListResp.self)?.quotas
    @Published var pendingInboxTotal: Int = 0
    @Published var selectedDate: String = MoloMeta.dateKey(Date())
    @Published var detail: MoloReviewDetailResp?
    @Published var dayMarks: [MoloContextMark] = []
    @Published var playbooks: MoloPlaybookBuckets = MoloAPI.cached("/v1/molo/playbooks", as: MoloPlaybooksResp.self)?.playbooks
        ?? MoloPlaybookBuckets(work: [], social: [], relationship: [], relationship_inbox: [])
    @Published var periodicItems: [MoloPeriodicItem] = []
    @Published var recordedDays: Set<String> = []
    @Published var jobs: [MoloJobItem] = []
    @Published var loading = false
    @Published var toast: String?
    @Published var errorMsg: String?

    private var idemCache: [String: String] = [:]

    private func idemKey(_ prefix: String, _ id: String, _ action: String, _ ver: Int) -> (String, String) {
        let k = "\(prefix):\(id):\(action):\(ver)"
        if let existing = idemCache[k] { return (k, existing) }
        let gen = "\(prefix)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased())"
        idemCache[k] = gen
        return (k, gen)
    }

    var runningJobs: [MoloJobItem] { jobs.filter { $0.status == "running" } }
    var recentFailedJob: MoloJobItem? {
        let cutoff = nowMs() - 600_000
        return jobs.first { $0.status == "failed" && ($0.finished_ms ?? 0) > cutoff }
    }

    func loadOverview(selectDate: String? = nil) async {
        loading = true
        defer { loading = false }
        if let d = selectDate, !d.isEmpty { selectedDate = d }
        async let rList = try? MoloAPI.get("/v1/molo/reviews?limit=30", as: MoloReviewsListResp.self, timeout: 12)
        async let rPb = try? MoloAPI.get("/v1/molo/playbooks", as: MoloPlaybooksResp.self, timeout: 12)
        async let rJobs = try? MoloAPI.get("/v1/molo/jobs", as: MoloJobsResp.self, timeout: 8)
        async let rDays = try? Server.call("/v1/days")
        let (l, p, j, dObj) = await (rList, rPb, rJobs, rDays)
        if let daysMap = dObj?["days"] as? [String: [String: Any]] {
            recordedDays = Set(daysMap.compactMap { (k, v) in
                let rec = (v["recorded_ms"] as? Int) ?? 0
                let sents = (v["sentences"] as? Int) ?? 0
                return (rec > 0 || sents > 0) ? k : nil
            })
        }
        if let l {
            reviews = l.reviews ?? []
            quotas = l.quotas
            pendingInboxTotal = l.pending_inbox_total ?? 0
            errorMsg = nil
        } else {
            errorMsg = "暂未连上家里 M1 电脑，先显示上次缓存"
        }
        if let p, let buckets = p.playbooks { playbooks = buckets }
        if let j, let list = j.jobs { jobs = list }
        await loadDetail(for: selectedDate)
        await MoloPersonaStore.shared.refresh()
    }

    func loadDetail(for dateStr: String) async {
        selectedDate = dateStr
        let path = "/v1/molo/review?date=\(dateStr)"
        if detail?.date != dateStr {
            if let cached = MoloAPI.cached(path, as: MoloReviewDetailResp.self) {
                detail = cached
                dayMarks = cached.context_marks ?? []
            } else {
                detail = nil
                dayMarks = []
            }
        }
        if let resp = try? await MoloAPI.get(path, as: MoloReviewDetailResp.self, timeout: 12) {
            guard selectedDate == dateStr else { return }
            detail = resp
            dayMarks = resp.context_marks ?? []
        } else {
            guard selectedDate == dateStr else { return }
            if detail?.date != dateStr { detail = nil; dayMarks = [] }
            if let mk = try? await MoloAPI.get("/v1/molo/marks?date=\(dateStr)", as: MoloMarksResp.self, timeout: 8) {
                guard selectedDate == dateStr else { return }
                dayMarks = mk.marks ?? []
            }
        }
    }

    func loadPeriodic(type: String) async {
        let path = "/v1/molo/periodic?type=\(type)"
        if let cached = MoloAPI.cached(path, as: MoloPeriodicResp.self)?.periodic {
            periodicItems = cached
        }
        if let resp = try? await MoloAPI.get(path, as: MoloPeriodicResp.self, timeout: 12),
           let list = resp.periodic {
            periodicItems = list
        }
    }

    func rerun(date: String, stage: String) async {
        do {
            let r = try await MoloAPI.post("/v1/molo/reviews/rerun", json: ["date": date, "stage": stage], as: MoloSimpleResp.self)
            toast = r.already_running == true ? "\(date) 正在后台补跑中…" : "已触发 \(date) 后台补跑，稍后自动刷新"
            await refreshJobs()
        } catch {
            toast = "触发补跑失败：\(error.localizedDescription)"
        }
    }

    func generatePeriodic(type: String) async {
        do {
            _ = try await MoloAPI.post("/v1/molo/periodic/generate", json: ["period_type": type, "date": selectedDate], as: MoloSimpleResp.self)
            toast = "已开始生成\(type == "weekly" ? "周" : "月")复盘，完成后自动同步 iCloud"
            await refreshJobs()
        } catch {
            toast = "生成失败：\(error.localizedDescription)"
        }
    }

    func todoAction(_ td: MoloTodoItem, action: String) async {
        let (ck, ik) = idemKey("todo", td.todo_id, action, td.version)
        do {
            let r = try await MoloAPI.post("/v1/molo/todos/action", json: [
                "todo_id": td.todo_id,
                "action": action,
                "version": td.version,
                "idempotency_key": ik,
            ], as: MoloSimpleResp.self, timeout: 30)
            idemCache.removeValue(forKey: ck)
            toast = r.message ?? (action == "promote" ? "已加入明早 07:30 iCloud 提醒" : "已撤销提醒")
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            await loadDetail(for: selectedDate)
        } catch {
            toast = "操作失败：\(error.localizedDescription)"
        }
    }

    func playbookAction(_ card: MoloPlaybookCard, action: String, edits: [String: Any]? = nil) async {
        let (ck, ik) = idemKey("pb", card.card_id, action, card.version)
        var body: [String: Any] = [
            "card_id": card.card_id,
            "action": action,
            "version": card.version,
            "idempotency_key": ik,
        ]
        if let e = edits { body["edits"] = e }
        do {
            _ = try await MoloAPI.post("/v1/molo/playbooks/action", json: body, as: MoloSimpleResp.self, timeout: 25)
            idemCache.removeValue(forKey: ck)
            toast = action == "approve" ? "已认可入库并同步 iCloud" : action == "edit" ? "已保存修改" : "已从经验库删除"
            await loadOverview(selectDate: selectedDate)
        } catch {
            toast = "操作失败：\(error.localizedDescription)"
        }
    }

    func deleteMark(_ mark: MoloContextMark) async {
        let synced = await MoloMarkQueue.shared.deleteMark(mark)
        toast = synced ? "已删除场景标记" : "已在本地移除，回家连 Wi-Fi 后自动同步删除"
        await loadDetail(for: selectedDate)
    }

    func refreshJobs(periodicType: String = "weekly") async {
        if let j = try? await MoloAPI.get("/v1/molo/jobs", as: MoloJobsResp.self, timeout: 8),
           let list = j.jobs {
            let hadRunning = !runningJobs.isEmpty
            jobs = list
            if hadRunning && runningJobs.isEmpty {
                await loadOverview(selectDate: selectedDate)
                await loadPeriodic(type: periodicType)
            }
        }
    }
}

struct MoloReviewsView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var vm = MoloReviewsVM()
    @ObservedObject private var markQ = MoloMarkQueue.shared

    @State private var topTab: Int = 0          // 0 每日 · 1 周月 · 2 经验库（人物画像统一放「设置」栏）
    @State private var dailyType: Int = 0       // 0 工作 · 1 生活 · 2 待办 · 3 标记
    @State private var modelTab: Int = 0        // 0 主视角 · 1 Gemini
    @State private var periodicType: String = "weekly"
    @State private var playbookCat: String = "work"

    @State private var showMarkEditor = false
    @State private var editingMark: MoloContextMark? = nil
    @State private var showDatePicker = false
    @State private var editingCard: MoloPlaybookCard?
    @State private var showAskAI = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topBar
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        banners
                        mainContent
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .padding(.bottom, 24)
                }
                .refreshable {
                    await vm.loadOverview(selectDate: vm.selectedDate)
                    if topTab == 1 { await vm.loadPeriodic(type: periodicType) }
                }
            }
            .background(V5Background())
            .navigationBarHidden(true)
            .safeAreaInset(edge: .bottom) {
                askAIBar.padding(.horizontal, 16).padding(.bottom, 6)
            }
        }
        .sheet(isPresented: $showMarkEditor) {
            MoloMarkEditorSheet(defaultDate: MoloMeta.date(from: vm.selectedDate)) {
                Task { await vm.loadDetail(for: vm.selectedDate) }
            }
            .presentationDetents([.large])
        }
        .sheet(item: $editingMark) { mk in
            MoloMarkEditorSheet(editingMark: mk) {
                Task { await vm.loadDetail(for: vm.selectedDate) }
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showDatePicker) {
            MonthCalendarSheet(selected: MoloMeta.date(from: vm.selectedDate)) { picked in
                showDatePicker = false
                Task { await vm.loadDetail(for: MoloMeta.dateKey(picked)) }
            }
            .presentationDetents([.fraction(0.64), .large])
        }
        .sheet(item: $editingCard) { card in
            MoloPlaybookEditSheet(card: card) { edits in
                Task { await vm.playbookAction(card, action: "edit", edits: edits) }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showAskAI) {
            AskAISheet(seed: "") { }.presentationDetents([.large])
        }
        .task {
            let seed = app.openReviewDate
            if seed != nil { app.openReviewDate = nil; topTab = 0; dailyType = 0 }
            await vm.loadOverview(selectDate: seed)
        }
        .onChange(of: app.openReviewDate) { _, d in
            guard let d, !d.isEmpty else { return }
            app.openReviewDate = nil
            topTab = 0; dailyType = 0
            Task { await vm.loadOverview(selectDate: d) }
        }
        .onChange(of: markQ.syncNonce) { _, _ in
            Task { await vm.loadDetail(for: vm.selectedDate) }
        }
        .task {
            while !Task.isCancelled {
                if !vm.runningJobs.isEmpty { await vm.refreshJobs(periodicType: periodicType) }
                try? await Task.sleep(nanoseconds: 4_500_000_000)
            }
        }
    }

    // MARK: 顶栏 + 一级导航

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("总结").font(.system(size: 28, weight: .bold)).foregroundStyle(V5.ink)
                Spacer()
                if let q = vm.quotas {
                    Text("C:\(q.codex?.logical_used ?? 0)/5 · G:\(q.gemini?.logical_used ?? 0)/5")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(V5.sub)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(V5.card, in: Capsule())
                }
            }
            Picker("分区", selection: $topTab) {
                Text("每日").tag(0)
                Text("周/月").tag(1)
                Text(vm.pendingInboxTotal > 0 ? "经验(\(vm.pendingInboxTotal))" : "经验库").tag(2)
            }
            .pickerStyle(.segmented)
            .onChange(of: topTab) { _, t in
                if t == 1 { Task { await vm.loadPeriodic(type: periodicType) } }
                if t == 2 && vm.pendingInboxTotal > 0 { playbookCat = "inbox" }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var banners: some View {
        if let err = vm.errorMsg {
            Text(err).font(.system(size: 12)).foregroundStyle(V5.amber)
        }
        if !vm.runningJobs.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("后台运行中：\(vm.runningJobs.map(\.label).joined(separator: "、"))")
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(V5.accent)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(V5.accentSoft, in: RoundedRectangle(cornerRadius: 12))
        } else if let f = vm.recentFailedJob {
            Text("最近补跑未完成：\(f.label)（\(f.error ?? "受门禁或配额限制")）")
                .font(.system(size: 12)).foregroundStyle(V5.red)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(V5.redSoft, in: RoundedRectangle(cornerRadius: 12))
        }
        if let t = vm.toast {
            Text(t).font(.system(size: 12.5, weight: .medium)).foregroundStyle(V5.accent)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(V5.accentSoft, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        switch topTab {
        case 0: dailySection
        case 1: periodicSection
        default: playbookSection
        }
    }

    // MARK: 0. 每日复盘（近 3 天快捷胶囊 + 日历月视图 + 一键回到今天 + Type 一页切 Tab）

    private var recentThreeDays: [(label: String, key: String)] {
        let cal = Calendar.current
        let now = Date()
        let titles = ["今天", "昨天", "前天"]
        return (0..<3).map { off in
            let d = cal.date(byAdding: .day, value: -off, to: now) ?? now
            return (titles[off], MoloMeta.dateKey(d))
        }
    }

    private var dailySection: some View {
        let recent = recentThreeDays
        let isRecent = recent.contains { $0.key == vm.selectedDate }
        let todayKey = recent[0].key
        let hasDayRecord = vm.recordedDays.contains(vm.selectedDate) || vm.reviews.contains { $0.date == vm.selectedDate } || vm.detail?.stages != nil
        let todoCnt = vm.detail?.todos?.count ?? 0
        let markCnt = markQ.merged(server: vm.dayMarks, for: vm.selectedDate).count

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ForEach(recent, id: \.key) { item in
                    let sel = item.key == vm.selectedDate
                    let hasGem = vm.reviews.first(where: { $0.date == item.key })?.has_gemini == true
                    Button {
                        Task { await vm.loadDetail(for: item.key) }
                    } label: {
                        Text(item.label + (hasGem ? " ✦" : ""))
                            .font(.system(size: 13, weight: sel ? .bold : .medium))
                            .foregroundStyle(sel ? .white : V5.ink)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(sel ? V5.accent : V5.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button { showDatePicker = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "calendar").font(.system(size: 12, weight: .semibold))
                        if !isRecent {
                            Text(String(vm.selectedDate.suffix(5)))
                                .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(isRecent ? V5.ink : .white)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(isRecent ? V5.card : V5.accent, in: Capsule())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                if !isRecent {
                    Button {
                        Task { await vm.loadDetail(for: todayKey) }
                    } label: {
                        Text("回到今天")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(V5.accent)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(V5.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            Picker("类型", selection: $dailyType) {
                Text("工作").tag(0)
                Text("生活").tag(1)
                Text("待办(\(todoCnt))").tag(2)
                Text("标记(\(markCnt))").tag(3)
            }
            .pickerStyle(.segmented)

            if dailyType == 0 {
                MoloStageCardView(
                    title: "今日工作复盘",
                    stageKey: "work_base",
                    isWork: true,
                    hasDayRecord: hasDayRecord,
                    stage: vm.detail?.stages?["work_base"],
                    modelTab: $modelTab,
                    onRerun: { Task { await vm.rerun(date: vm.selectedDate, stage: "work_base") } }
                )
            } else if dailyType == 1 {
                MoloStageCardView(
                    title: "今日生活复盘 & 晚间补充",
                    stageKey: "evening_base",
                    isWork: false,
                    hasDayRecord: hasDayRecord,
                    stage: vm.detail?.stages?["evening_base"],
                    modelTab: $modelTab,
                    onRerun: { Task { await vm.rerun(date: vm.selectedDate, stage: "evening_base") } }
                )
            } else if dailyType == 2 {
                todosCard
            } else {
                marksCard
            }
        }
    }

    private var todosCard: some View {
        let items = vm.detail?.todos ?? []
        return VStack(alignment: .leading, spacing: 10) {
            Text("次日 07:30 提醒与候选待办（\(items.count)）")
                .font(.system(size: 16, weight: .bold)).foregroundStyle(V5.ink)
            if items.isEmpty {
                Text("当天暂无提取到的待办事项").font(.system(size: 13.5)).foregroundStyle(V5.sub)
                    .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 24)
            } else {
                ForEach(items) { td in
                    MoloTodoRowView(td: td) { act in
                        Task { await vm.todoAction(td, action: act) }
                    }
                    if td.id != items.last?.id { Divider().opacity(0.5) }
                }
            }
        }
        .padding(15).frame(maxWidth: .infinity, alignment: .leading).porcelain(20)
    }

    private var marksCard: some View {
        let allMarks = markQ.merged(server: vm.dayMarks, for: vm.selectedDate)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(vm.selectedDate) 场景标记").font(.system(size: 16, weight: .bold)).foregroundStyle(V5.ink)
                Spacer()
                Button { showMarkEditor = true } label: {
                    Label("新增", systemImage: "plus").font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(V5.accentSoft, in: Capsule()).foregroundStyle(V5.accent)
                }.buttonStyle(.plain)
            }
            if allMarks.isEmpty {
                Text("暂无场景标记。可在「设备」页一键打点，或点右上角新增会议/娱乐背景，再重跑复盘。")
                    .font(.system(size: 13)).foregroundStyle(V5.sub).padding(.vertical, 14)
            } else {
                ForEach(allMarks) { mk in
                    HStack(alignment: .top, spacing: 10) {
                        Button { editingMark = mk } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: mk.title.isEmpty ? "mappin.and.ellipse" : MoloMeta.tagIcon(mk.tag))
                                    .foregroundStyle(mk.isExcluded ? V5.amber : V5.accent)
                                    .frame(width: 24, height: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(mk.title.isEmpty && mk.tag == "custom" ? "快捷打点" : MoloMeta.tagLabel(mk.tag))
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(mk.isExcluded ? V5.amber : V5.accent)
                                        Text(mk.end_ms != nil ? "\(clock(mk.start_ms))–\(clock(mk.end_ms!))" : clock(mk.start_ms))
                                            .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(V5.sub)
                                        if let loc = mk.location, !loc.isEmpty {
                                            Text("· \(loc)").font(.system(size: 11.5)).foregroundStyle(V5.sub)
                                        }
                                        if mk.source == "ios_pending" {
                                            Text("待同步").font(.system(size: 10.5, weight: .bold)).foregroundStyle(V5.amber)
                                        }
                                    }
                                    Text(mk.title.isEmpty ? "待补充主题 · 点此编辑" : mk.title)
                                        .font(.system(size: 14.5, weight: mk.title.isEmpty ? .medium : .semibold))
                                        .foregroundStyle(mk.title.isEmpty ? V5.accent : V5.ink)
                                    if !mk.note.isEmpty {
                                        Text(mk.note).font(.system(size: 12.5)).foregroundStyle(V5.sub)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button(role: .destructive) { Task { await vm.deleteMark(mk) } } label: {
                            Image(systemName: "trash").font(.system(size: 13)).foregroundStyle(V5.sub)
                                .frame(width: 28, height: 28)
                        }.buttonStyle(.plain)
                    }
                    .padding(.vertical, 6)
                    if mk.id != allMarks.last?.id { Divider().opacity(0.5) }
                }
            }
            Button {
                Task { await vm.rerun(date: vm.selectedDate, stage: "both") }
            } label: {
                Label("按最新标记重跑当天复盘", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13.5, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(V5.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(V5.accent)
            }.buttonStyle(.plain)
        }
        .padding(15).frame(maxWidth: .infinity, alignment: .leading).porcelain(20)
    }

    // MARK: 1. 周/月复盘汇总

    private var periodicSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("周期", selection: $periodicType) {
                    Text("周复盘").tag("weekly")
                    Text("月复盘").tag("monthly")
                }
                .pickerStyle(.segmented)
                .onChange(of: periodicType) { _, t in Task { await vm.loadPeriodic(type: t) } }

                Button {
                    Task { await vm.generatePeriodic(type: periodicType) }
                } label: {
                    Text("生成").font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(V5.accent, in: Capsule()).foregroundStyle(.white)
                }.buttonStyle(.plain)
            }
            if vm.periodicItems.isEmpty {
                Text("暂无已生成的\(periodicType == "weekly" ? "周" : "月")复盘，点击右上角「生成」即可汇总每日复盘并同步 iCloud Markdown。")
                    .font(.system(size: 13.5)).foregroundStyle(V5.sub)
                    .padding(20).frame(maxWidth: .infinity).porcelain(20)
            } else {
                ForEach(vm.periodicItems) { it in
                    MoloPeriodicCardView(item: it)
                }
            }
        }
    }

    // MARK: 2. 经验库（全量审批 / 编辑 / 删除）

    private var playbookSection: some View {
        let inbox = vm.playbooks.relationship_inbox ?? []
        let work = vm.playbooks.work ?? []
        let social = vm.playbooks.social ?? []
        let rel = vm.playbooks.relationship ?? []
        let current: [MoloPlaybookCard] = {
            switch playbookCat {
            case "inbox": return inbox
            case "social": return social
            case "relationship": return rel
            default: return work
            }
        }()

        return VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    pbChip("inbox", "待审批 (\(inbox.count))")
                    pbChip("work", "工作经验 (\(work.count))")
                    pbChip("social", "社交秘诀 (\(social.count))")
                    pbChip("relationship", "亲密关系 (\(rel.count))")
                }
            }
            if current.isEmpty {
                Text(playbookCat == "inbox" ? "目前没有待审批的经验卡片。" : "该分类暂无经验卡片。")
                    .font(.system(size: 13.5)).foregroundStyle(V5.sub)
                    .padding(20).frame(maxWidth: .infinity).porcelain(20)
            } else {
                ForEach(current) { c in
                    MoloPlaybookCardView(
                        card: c,
                        onApprove: { Task { await vm.playbookAction(c, action: "approve") } },
                        onEdit: { editingCard = c },
                        onDelete: { Task { await vm.playbookAction(c, action: "delete") } }
                    )
                }
            }
        }
    }

    private func pbChip(_ key: String, _ title: String) -> some View {
        let sel = playbookCat == key
        return Button { playbookCat = key } label: {
            Text(title).font(.system(size: 12.5, weight: sel ? .bold : .medium))
                .foregroundStyle(sel ? .white : V5.ink)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(sel ? V5.accent : V5.card, in: Capsule())
        }.buttonStyle(.plain)
    }

    private var askAIBar: some View {
        Button { showAskAI = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(V5.accent)
                Text("问 AI：回顾某天说过的话或寻找线索…").font(.system(size: 13.5)).foregroundStyle(V5.sub)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(V5.border, lineWidth: 0.7))
        }.buttonStyle(.plain)
    }
}

// MARK: - 独立小视图（防 Swift 编译器超时）

struct MoloStageCardView: View {
    let title: String
    let stageKey: String
    let isWork: Bool
    let hasDayRecord: Bool
    let stage: MoloStageRun?
    @Binding var modelTab: Int
    var onRerun: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.system(size: 16.5, weight: .bold)).foregroundStyle(V5.ink)
                Spacer()
                Button("立即补跑") { onRerun() }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(V5.accentSoft, in: Capsule())
                    .foregroundStyle(V5.accent)
                    .buttonStyle(.plain)
            }
            contentBody
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .porcelain(20)
    }

    @ViewBuilder
    private var contentBody: some View {
        let st = stage?.status ?? "pending"
        if st == "pending" {
            Text(hasDayRecord
                 ? "已有当天记录，该阶段复盘尚未生成（等待音频转写定稿，或点击右上角立即补跑）"
                 : "当天暂无录音或尚未同步到 M1（回家连 Wi-Fi 上传后自动生成，也可点右上角手动尝试）")
                .font(.system(size: 13.5)).foregroundStyle(V5.sub)
        } else if st == "empty" {
            Text("该时段无有效对话记录").font(.system(size: 13.5)).foregroundStyle(V5.sub)
        } else if st != "done" {
            Text("状态：\(st == "deferred_quota" ? "额度受限已顺延，可点右上角立即补跑" : st)")
                .font(.system(size: 13.5)).foregroundStyle(V5.amber)
        } else if let p = stage?.primary {
            let hasGem = stage?.second_opinion?.status == "done"
            Picker("视角", selection: $modelTab) {
                Text("主视角 (\(p._model ?? "Codex"))").tag(0)
                Text("Gemini 第二视角\(hasGem ? " ✦" : "")").tag(1)
            }
            .pickerStyle(.segmented)

            if modelTab == 0 {
                primaryBody(p)
            } else {
                secondOpinionBody(stage?.second_opinion)
            }
        }
    }

    @ViewBuilder
    private func primaryBody(_ p: MoloPrimaryStageData) -> some View {
        if p._failover_from != nil {
            Text("主模型受限，已由 Gemini 自动兜底完成（未扣主模型额度）")
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(V5.green)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(V5.greenSoft, in: Capsule())
        }
        if let hl = isWork ? p.headline : p.life_headline, !hl.isEmpty {
            Text(hl).font(.system(size: 15, weight: .semibold)).foregroundStyle(V5.ink).lineSpacing(3)
        }
        if isWork {
            bulletGroup("核心推进", p.highlights)
            bulletGroup("AI + 新材料与项目管理", p.tech_and_project)
            bulletGroup("向上沟通与跨部门协同", p.communication_and_org)
            bulletGroup("个人长期成长洞察", p.growth_insights)
        } else {
            bulletGroup("晚间工作补充", p.work_supplement)
            if let coaches = p.relationship_coach, !coaches.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("亲密关系沟通教练").font(.system(size: 13.5, weight: .bold)).foregroundStyle(V5.accent)
                    ForEach(coaches) { c in
                        VStack(alignment: .leading, spacing: 4) {
                            if let s = c.scene { Text(s).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(V5.ink) }
                            if let q = c.quote { Text("原话：「\(q)」").font(.system(size: 12.5)).foregroundStyle(V5.sub) }
                            if let n = c.needs { Text("双方需求：\(n)").font(.system(size: 13)).foregroundStyle(V5.ink) }
                            if let b = c.better_phrasing { Text("替代话术：「\(b)」").font(.system(size: 13, weight: .medium)).foregroundStyle(V5.green) }
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(V5.cardSoft, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            bulletGroup("社交与向上表达", p.social_playbook)
            bulletGroup("个人长期成长洞察", p.growth_insights)
        }
    }

    @ViewBuilder
    private func secondOpinionBody(_ so: MoloSecondOpinion?) -> some View {
        if let so, so.status == "done" {
            bulletGroup("盲点与另一种解读", so.blind_spots)
            if let phs = so.better_phrasings, !phs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("高情商替代话术").font(.system(size: 13.5, weight: .bold)).foregroundStyle(V5.accent)
                    ForEach(phs) { ph in
                        VStack(alignment: .leading, spacing: 4) {
                            if let o = ph.original { Text("原话：「\(o)」").font(.system(size: 12.5)).foregroundStyle(V5.sub) }
                            if let s = ph.suggested { Text("建议：「\(s)」").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(V5.ink) }
                            if let w = ph.why { Text("原因：\(w)").font(.system(size: 12.5)).foregroundStyle(V5.sub) }
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(V5.cardSoft, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            if let t = so.long_term_takeaway, !t.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("长期成长建议").font(.system(size: 13.5, weight: .bold)).foregroundStyle(V5.accent)
                    Text(t).font(.system(size: 13.5)).foregroundStyle(V5.ink).lineSpacing(3)
                }
                .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                .background(V5.accentSoft, in: RoundedRectangle(cornerRadius: 12))
            }
        } else {
            Text(so?.note ?? "Gemini 第二视角尚未生成或正在后台补挂，可点击右上角「立即补跑」。")
                .font(.system(size: 13)).foregroundStyle(V5.sub)
        }
    }

    @ViewBuilder
    private func bulletGroup(_ heading: String, _ items: [String]?) -> some View {
        if let arr = items, !arr.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(heading).font(.system(size: 13.5, weight: .bold)).foregroundStyle(V5.accent)
                ForEach(arr, id: \.self) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•").foregroundStyle(V5.accent).fontWeight(.bold)
                        Text(line).font(.system(size: 13.5)).foregroundStyle(V5.ink).lineSpacing(3)
                    }
                }
            }
        }
    }
}

struct MoloTodoRowView: View {
    let td: MoloTodoItem
    var onAction: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    let synced = td.status == "synced"
                    Text(synced ? "已入 07:30 提醒" : td.status == "revoked" ? "已撤销" : "待确认候选")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(synced ? V5.green : V5.accent)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(synced ? V5.greenSoft : V5.accentSoft, in: Capsule())
                    Text("\(td.due_date ?? "") \(td.due_time ?? "07:30")")
                        .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(V5.sub)
                }
                Text(td.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(V5.ink)
                if let q = td.source_quote, !q.isEmpty {
                    Text("原话：「\(q)」").font(.system(size: 12)).foregroundStyle(V5.sub)
                }
                if let err = td.conflict_reason, !err.isEmpty {
                    Text("提示：\(err)").font(.system(size: 11.5)).foregroundStyle(V5.amber)
                }
            }
            Spacer(minLength: 6)
            if td.status == "candidate" || td.status == "revoked" || td.status == "failed" {
                Button("加入提醒") { onAction("promote") }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(V5.accent, in: Capsule()).foregroundStyle(.white)
                    .buttonStyle(.plain)
            } else if td.status == "synced" || td.status == "needs_recheck_source_changed" {
                Button("撤销") { onAction("revoke") }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(V5.cardSoft, in: Capsule()).foregroundStyle(V5.sub)
                    .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }
}

struct MoloPlaybookCardView: View {
    let card: MoloPlaybookCard
    var onApprove: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(card.title).font(.system(size: 15.5, weight: .bold)).foregroundStyle(V5.ink)
                Spacer()
                Text(card.date).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(V5.sub)
            }
            Text(card.insight).font(.system(size: 13.5)).foregroundStyle(V5.ink).lineSpacing(3)
            if let r = card.actionable_rule, !r.isEmpty {
                Text("准则：\(r)").font(.system(size: 13, weight: .semibold)).foregroundStyle(V5.accent)
            }
            if let q = card.source_quote, !q.isEmpty {
                Text("原话：「\(q)」").font(.system(size: 12)).foregroundStyle(V5.sub)
            }
            HStack(spacing: 10) {
                if card.status == "pending" {
                    Button("认可入库") { onApprove() }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(V5.accent, in: Capsule()).foregroundStyle(.white)
                        .buttonStyle(.plain)
                }
                Button("编辑") { onEdit() }
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(V5.cardSoft, in: Capsule()).foregroundStyle(V5.ink)
                    .buttonStyle(.plain)
                Button(card.status == "pending" ? "丢弃" : "删除") { onDelete() }
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(V5.redSoft, in: Capsule()).foregroundStyle(V5.red)
                    .buttonStyle(.plain)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).porcelain(18)
    }
}

struct MoloPlaybookEditSheet: View {
    let card: MoloPlaybookCard
    var onSave: ([String: Any]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var insight: String
    @State private var rule: String
    @State private var cat: String

    init(card: MoloPlaybookCard, onSave: @escaping ([String: Any]) -> Void) {
        self.card = card
        self.onSave = onSave
        _title = State(initialValue: card.title)
        _insight = State(initialValue: card.insight)
        _rule = State(initialValue: card.actionable_rule ?? "")
        _cat = State(initialValue: card.display_category)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("分类") {
                    Picker("分类", selection: $cat) {
                        Text("工作经验").tag("work")
                        Text("社交秘诀").tag("social")
                        Text("亲密关系").tag("relationship")
                    }.pickerStyle(.segmented)
                }
                Section("内容（保存后受人工保护，重跑复盘不会覆盖）") {
                    TextField("标题", text: $title)
                    TextField("核心洞察", text: $insight, axis: .vertical).lineLimit(3...6)
                    TextField("可执行准则", text: $rule, axis: .vertical).lineLimit(2...4)
                }
            }
            .navigationTitle("编辑经验卡片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(["title": title, "insight": insight, "actionable_rule": rule, "display_category": cat])
                        dismiss()
                    }.fontWeight(.semibold)
                }
            }
        }
    }
}

struct MoloPeriodicCardView: View {
    let item: MoloPeriodicItem

    var body: some View {
        let slug = item.period_key.split(separator: ":").last.map(String.init) ?? item.period_key
        let s = item.summary
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(slug)（\(item.start_date) ~ \(item.end_date)）")
                    .font(.system(size: 15, weight: .bold)).foregroundStyle(V5.ink)
                Spacer()
                Text(item.model ?? item.provider ?? "").font(.system(size: 11)).foregroundStyle(V5.sub)
            }
            if let h = s?.headline, !h.isEmpty {
                Text(h).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(V5.ink)
            }
            sec("工作与研发汇总", s?.work_summary)
            sec("生活与社交观察", s?.life_and_social)
            sec("反复出现的模式", s?.recurring_patterns)
            sec("亮点与经验沉淀", s?.growth_wins)
            sec("下一周期抓手", s?.next_period_focus)
        }
        .padding(15).frame(maxWidth: .infinity, alignment: .leading).porcelain(20)
    }

    @ViewBuilder
    private func sec(_ title: String, _ arr: [String]?) -> some View {
        if let list = arr, !list.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 13, weight: .bold)).foregroundStyle(V5.accent)
                ForEach(list, id: \.self) { x in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(V5.accent)
                        Text(x).font(.system(size: 13.5)).foregroundStyle(V5.ink)
                    }
                }
            }
        }
    }
}
