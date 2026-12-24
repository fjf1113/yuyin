import SwiftUI

// MARK: - 场景标记编辑弹窗（支持新建、原地编辑快捷打点/已有标记、在线直发 & 离线排队、一键删除）

struct MoloMarkEditorSheet: View {
    var editingMark: MoloContextMark? = nil
    var defaultDate: Date = Date()
    var defaultStart: Date? = nil
    var defaultEnd: Date? = nil
    var onSaved: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var selectedDate: Date
    @State private var tag: String
    @State private var locationText: String
    @State private var startTime: Date
    @State private var endTime: Date
    @State private var useRange: Bool
    @State private var title: String
    @State private var note: String
    @State private var excludeFromReview: Bool
    @State private var saving: Bool = false
    @State private var deleting: Bool = false
    @State private var notice: String?

    init(
        editingMark: MoloContextMark? = nil,
        defaultDate: Date = Date(),
        defaultStart: Date? = nil,
        defaultEnd: Date? = nil,
        onSaved: @escaping () -> Void = {}
    ) {
        self.editingMark = editingMark
        self.defaultDate = defaultDate
        self.defaultStart = defaultStart
        self.defaultEnd = defaultEnd
        self.onSaved = onSaved

        let cal = Calendar.current
        if let mk = editingMark {
            let baseDate = MoloMeta.date(from: mk.date)
            let sDate = Date(timeIntervalSince1970: Double(mk.start_ms) / 1000.0)
            let dayEnd = cal.date(bySettingHour: 23, minute: 59, second: 0, of: baseDate) ?? sDate
            let fallbackEnd = min(dayEnd, cal.date(byAdding: .minute, value: 45, to: sDate) ?? sDate)
            let eDate = mk.end_ms.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? fallbackEnd
            _selectedDate = State(initialValue: baseDate)
            _tag = State(initialValue: mk.tag)
            _locationText = State(initialValue: mk.location ?? "")
            _startTime = State(initialValue: sDate)
            _endTime = State(initialValue: eDate)
            _useRange = State(initialValue: mk.end_ms != nil)
            _title = State(initialValue: mk.title)
            _note = State(initialValue: mk.note)
            _excludeFromReview = State(initialValue: mk.isExcluded)
        } else {
            let now = Date()
            let dayStart = cal.startOfDay(for: now)
            let back45 = cal.date(byAdding: .minute, value: -45, to: now) ?? now
            let safeStart = max(dayStart, back45)
            _selectedDate = State(initialValue: defaultDate)
            _tag = State(initialValue: "meeting")
            _locationText = State(initialValue: "")
            _startTime = State(initialValue: defaultStart ?? safeStart)
            _endTime = State(initialValue: defaultEnd ?? now)
            _useRange = State(initialValue: true)
            _title = State(initialValue: "")
            _note = State(initialValue: "")
            _excludeFromReview = State(initialValue: false)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let mk = editingMark, mk.title.isEmpty && mk.end_ms == nil {
                    Section {
                        Label("这是快捷打点，补全主题、地点或开启结束时间，AI 复盘会按此精准切题。", systemImage: "mappin.and.ellipse")
                            .font(.footnote)
                            .foregroundStyle(V5.accent)
                    }
                }
                Section("场景类型与日期") {
                    DatePicker("日期", selection: $selectedDate, in: ...Date(), displayedComponents: .date)
                    Picker("场景标签", selection: $tag) {
                        ForEach(MoloMeta.markTags, id: \.0) { item in
                            Label(item.1, systemImage: item.2).tag(item.0)
                        }
                    }
                    .onChange(of: tag) { _, newTag in
                        excludeFromReview = (newTag == "entertainment")
                    }
                }
                Section("地点（选填，将作为上下文发给 AI）") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(MoloMeta.presetLocations, id: \.self) { loc in
                                let sel = locationText == loc
                                Button {
                                    locationText = sel ? "" : loc
                                } label: {
                                    Text(loc)
                                        .font(.system(size: 12.5, weight: sel ? .semibold : .regular))
                                        .foregroundStyle(sel ? .white : V5.ink)
                                        .padding(.horizontal, 10).padding(.vertical, 5)
                                        .background(sel ? V5.accent : V5.cardSoft, in: Capsule())
                                }.buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    TextField("或输入自定义地点（如：302 会议室 / 客户现场）", text: $locationText)
                }
                Section("时间范围") {
                    Toggle("标注起止时间段", isOn: $useRange)
                    DatePicker(useRange ? "开始时间" : "打点时刻", selection: $startTime, displayedComponents: .hourAndMinute)
                    if useRange {
                        DatePicker("结束时间", selection: $endTime, displayedComponents: .hourAndMinute)
                    }
                }
                Section("主题与上下文（AI 复盘最高优先级依据）") {
                    TextField("主题（如：电热合金数据平台评审会 / 和张总沟通）", text: $title)
                    TextField("补充背景：参会人、谈话要点或结论…", text: $note, axis: .vertical)
                        .lineLimit(3...6)
                    Toggle("复盘时忽略此段（省 Token，适合刷视频/娱乐）", isOn: $excludeFromReview)
                }
                if let msg = notice {
                    Section {
                        Text(msg).font(.footnote).foregroundStyle(.orange)
                    }
                }
                if let mk = editingMark {
                    Section {
                        Button(role: .destructive) { deleteExisting(mk) } label: {
                            HStack {
                                Spacer()
                                Label(deleting ? "删除中…" : "删除这条标记", systemImage: "trash")
                                Spacer()
                            }
                        }
                        .disabled(deleting || saving)
                    }
                }
            }
            .navigationTitle(editingMark == nil ? "标记场景上下文" : "编辑场景标记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") { save() }
                        .disabled(saving || deleting)
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func hmPair(_ d: Date) -> (Int, Int) {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return (c.hour ?? 0, c.minute ?? 0)
    }

    private func save() {
        saving = true
        let dateStr = MoloMeta.dateKey(selectedDate)
        let sMs: Int = {
            if let mk = editingMark, mk.date == dateStr {
                let orig = Date(timeIntervalSince1970: Double(mk.start_ms) / 1000.0)
                if hmPair(orig) == hmPair(startTime) { return mk.start_ms }
            }
            return MoloMeta.combineDate(dateStr, time: startTime)
        }()
        let rawEMs: Int? = {
            guard useRange else { return nil }
            if let mk = editingMark, let origE = mk.end_ms, mk.date == dateStr {
                let orig = Date(timeIntervalSince1970: Double(origE) / 1000.0)
                if hmPair(orig) == hmPair(endTime) { return origE }
            }
            return MoloMeta.combineDate(dateStr, time: endTime)
        }()
        let finalS = rawEMs.map { min(sMs, $0) } ?? sMs
        let finalE = rawEMs.map { max(sMs, $0) }
        Task {
            let synced = await MoloMarkQueue.shared.submit(
                markId: editingMark?.mark_id,
                date: dateStr,
                startMs: finalS,
                endMs: finalE,
                tag: tag,
                location: locationText.trimmingCharacters(in: .whitespacesAndNewlines),
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                exclude: excludeFromReview
            )
            saving = false
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if !synced {
                notice = "当前未连上家里电脑，已暂存手机离线队列，回家连 Wi-Fi 自动同步。"
                onSaved()
                try? await Task.sleep(nanoseconds: 850_000_000)
                dismiss()
            } else {
                onSaved()
                dismiss()
            }
        }
    }

    private func deleteExisting(_ mk: MoloContextMark) {
        deleting = true
        Task {
            let synced = await MoloMarkQueue.shared.deleteMark(mk)
            deleting = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onSaved()
            if synced {
                dismiss()
            } else {
                notice = "已在本地移除，回家连 Wi-Fi 后会自动同步删除 M1 记录。"
                try? await Task.sleep(nanoseconds: 850_000_000)
                dismiss()
            }
        }
    }
}

// MARK: - 设备中心升级卡（三段式全链路同步进度 + 近 3 天复盘定稿状态 + 一键补跑）

struct MoloSyncOverviewCard: View {
    @EnvironmentObject var pendant: Pendant
    @EnvironmentObject var store: ChunkStore
    @ObservedObject private var markQ = MoloMarkQueue.shared

    @State private var srvStatus: MoloServerStatusResp?
    @State private var reviews: [MoloReviewListItem] = []
    @State private var loading = false
    @State private var toast: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Molo 全链路进度").font(.system(size: 16, weight: .bold)).foregroundStyle(V5.ink)
                Spacer()
                Button { Task { await load() } } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold)).foregroundStyle(V5.accent)
                }.buttonStyle(.plain)
            }
            pipelineRow
            if !markQ.pending.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "icloud.and.arrow.up").foregroundStyle(V5.amber)
                    Text("手机离线队列有 \(markQ.pending.count) 条场景标记待回家同步").font(.system(size: 12.5)).foregroundStyle(V5.amber)
                }
            }
            Divider().opacity(0.5)
            recentReviewsSection
            if let t = toast {
                Text(t).font(.system(size: 12)).foregroundStyle(V5.accent)
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .porcelain(20)
        .task { await load() }
    }

    private var pipelineRow: some View {
        let pendText = pendant.link == .connected ? (pendant.paused ? "已暂停" : "录播中") : "未连接"
        let phoneText = store.pendingMs > 0 ? "待传 \(dur(store.pendingMs))" : "已清空"
        let m1Text: String = {
            guard let st = srvStatus else { return "未连 M1" }
            let failed = st.failed_chunks ?? 0
            let q = st.pending_chunks ?? 0
            if failed > 0 { return "失败 \(failed) 包" }
            if q == 0 { return "转写已清零" }
            return "队列 \(q) 包"
        }()
        let m1Good = srvStatus != nil && (srvStatus?.pending_chunks ?? 1) == 0 && (srvStatus?.failed_chunks ?? 0) == 0
        return HStack(spacing: 8) {
            stageBadge(icon: "dot.radiowaves.left.and.right", title: "吊坠", value: pendText, good: pendant.link == .connected)
            stageBadge(icon: "iphone", title: "手机缓存", value: phoneText, good: store.pendingMs == 0)
            stageBadge(icon: "desktopcomputer", title: "M1 转写", value: m1Text, good: m1Good)
        }
    }

    private func stageBadge(icon: String, title: String, value: String, good: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11)).foregroundStyle(good ? V5.green : V5.amber)
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(V5.sub)
            }
            Text(value).font(.system(size: 12.5, weight: .bold)).foregroundStyle(V5.ink).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(V5.cardSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var recentReviewsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("近 3 天复盘与提醒状态").font(.system(size: 13, weight: .semibold)).foregroundStyle(V5.sub)
            if reviews.isEmpty {
                Text(loading ? "正在读取 M1 复盘状态…" : "暂未读取到复盘记录（回家连 Wi-Fi 后自动刷新）")
                    .font(.system(size: 12.5)).foregroundStyle(V5.faint)
            } else {
                ForEach(reviews.prefix(3)) { item in
                    HStack(spacing: 8) {
                        Text(String(item.date.suffix(5))).font(.system(size: 13, weight: .bold).monospacedDigit()).foregroundStyle(V5.ink)
                        statusPill("工", item.work_status)
                        statusPill("活", item.evening_status)
                        if item.has_gemini == true {
                            Text("✦双视角").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(V5.accent)
                        }
                        Spacer()
                        if item.work_status != "done" || item.evening_status != "done" {
                            Button("补跑") { rerun(item.date) }
                                .font(.system(size: 11.5, weight: .semibold))
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(V5.accentSoft, in: Capsule())
                                .foregroundStyle(V5.accent)
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func statusPill(_ prefix: String, _ st: String?) -> some View {
        let ok = st == "done" || st == "empty"
        let label = st == "done" ? "✓" : st == "empty" ? "空" : st == "deferred_quota" ? "顺延" : "待"
        return Text("\(prefix):\(label)")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(ok ? V5.green : V5.amber)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(ok ? V5.greenSoft : V5.amberSoft, in: Capsule())
    }

    private func load() async {
        loading = true
        defer { loading = false }
        async let st = try? MoloAPI.get("/v1/status", as: MoloServerStatusResp.self, timeout: 6)
        async let rv = try? MoloAPI.get("/v1/molo/reviews?limit=5", as: MoloReviewsListResp.self, timeout: 8)
        let (s, r) = await (st, rv)
        if let s { srvStatus = s }
        if let list = r?.reviews { reviews = list }
    }

    private func rerun(_ date: String) {
        Task {
            do {
                _ = try await MoloAPI.post("/v1/molo/reviews/rerun", json: ["date": date, "stage": "both"], as: MoloSimpleResp.self)
                toast = "已触发 \(date) 后台补跑"
            } catch {
                toast = "补跑失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 人物画像与声纹管理页（供设置页与总结页复用）

struct MoloPersonasView: View {
    @ObservedObject private var store = MoloPersonaStore.shared
    @State private var editingSpeakerId: String? = nil
    @State private var name: String = ""
    @State private var relation: String = "partner"
    @State private var note: String = ""
    @State private var saving = false
    @State private var toast: String?

    var body: some View {
        List {
            Section(editingSpeakerId == nil ? "新增人物画像" : "更新人物画像（点击取消返回新增）") {
                TextField("称呼（如：女朋友、陶总、杨工）", text: $name)
                Picker("关系", selection: $relation) {
                    ForEach(MoloMeta.speakerRelations, id: \.0) { item in
                        Text(item.1).tag(item.0)
                    }
                }
                TextField("画像备注（性格、沟通偏好、关注点）", text: $note, axis: .vertical)
                    .lineLimit(2...5)
                HStack {
                    Button(saving ? "保存中…" : (editingSpeakerId == nil ? "新增人物画像" : "保存更新")) { savePersona() }
                        .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if editingSpeakerId != nil {
                        Spacer()
                        Button("取消编辑") {
                            editingSpeakerId = nil; name = ""; relation = "partner"; note = ""
                        }.foregroundStyle(.secondary)
                    }
                }
            }
            if let t = toast {
                Section { Text(t).font(.footnote).foregroundStyle(V5.accent) }
            }
            Section("已配置人物与声纹库（\(store.personas.count) · 点行可编辑）") {
                if store.personas.isEmpty {
                    Text("暂无人物画像。新增后可在「今日」原话里点击「别人」为其录入声纹。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(store.personas) { p in
                    Button {
                        if p.speaker_id != "me" {
                            editingSpeakerId = p.speaker_id
                            name = p.display_name
                            relation = p.relation
                            note = p.persona_note ?? ""
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(p.display_name).font(.headline).foregroundStyle(.primary)
                                Text(MoloMeta.relationLabel(p.relation))
                                    .font(.caption).foregroundStyle(V5.sub)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(V5.cardSoft, in: Capsule())
                                Spacer()
                                if p.voice_enrolled == true {
                                    Text(String(format: "声纹 %.1fs", p.voice_seconds ?? 0))
                                        .font(.caption.weight(.semibold)).foregroundStyle(V5.green)
                                } else {
                                    Text("待录声纹").font(.caption).foregroundStyle(V5.faint)
                                }
                            }
                            if let n = p.persona_note, !n.isEmpty {
                                Text(n).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if p.speaker_id != "me" {
                            Button("删除", role: .destructive) { deletePersona(p.speaker_id) }
                        }
                    }
                }
            }
        }
        .navigationTitle("人物画像与声纹")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .task { await store.refresh() }
    }

    private func savePersona() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        saving = true
        let targetId = editingSpeakerId
        Task {
            defer { saving = false }
            do {
                var body: [String: Any] = [
                    "display_name": trimmed,
                    "relation": relation,
                    "persona_note": note.trimmingCharacters(in: .whitespacesAndNewlines),
                ]
                if let sid = targetId, !sid.isEmpty { body["speaker_id"] = sid }
                _ = try await MoloAPI.post("/v1/molo/speakers", json: body, as: MoloSimpleResp.self)
                editingSpeakerId = nil; name = ""; note = ""
                toast = "已保存「\(trimmed)」画像，可在「今日」原话中点击「别人」录入声纹。"
                await store.refresh()
            } catch {
                toast = "保存失败：\(error.localizedDescription)"
            }
        }
    }

    private func deletePersona(_ sid: String) {
        Task {
            do {
                _ = try await MoloAPI.post("/v1/molo/speakers/delete", json: ["speaker_id": sid], as: MoloSimpleResp.self)
                toast = "已删除人物与声纹"
                await store.refresh()
            } catch {
                toast = "删除失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 对话流点名认领声纹弹窗（选一句原话 -> 录给女朋友/领导）

struct MoloSpeakerClaimSheet: View {
    let lineId: Int
    let lineText: String
    var onEnrolled: (String) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = MoloPersonaStore.shared
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section("选中的原话") {
                    Text("「\(lineText)」").font(.subheadline)
                }
                Section("认领并录入声纹（建议选 ≥2 秒清晰原声）") {
                    if store.otherPersonas.isEmpty {
                        Text("还没有添加其他人物画像，请先去「设置 → 人物画像与声纹」添加。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(store.otherPersonas) { p in
                        Button {
                            enroll(p)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.display_name).foregroundStyle(.primary).fontWeight(.semibold)
                                    Text(MoloMeta.relationLabel(p.relation)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if p.voice_enrolled == true {
                                    Text(String(format: "已录 %.1fs", p.voice_seconds ?? 0)).font(.caption).foregroundStyle(V5.green)
                                }
                            }
                        }
                        .disabled(busy)
                    }
                }
                if let msg = message {
                    Section { Text(msg).font(.footnote).foregroundStyle(.orange) }
                }
            }
            .navigationTitle("这是谁说的？")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .task { await store.refresh() }
        }
    }

    private func enroll(_ p: MoloSpeakerPersona) {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let r = try await MoloAPI.post("/v1/molo/speakers/enroll", json: [
                    "speaker_id": p.speaker_id,
                    "ids": [lineId],
                    "display_name": p.display_name,
                    "relation": p.relation,
                    "persona_note": p.persona_note ?? "",
                ], as: MoloSimpleResp.self)
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                message = "已录入「\(p.display_name)」声纹（累计 \(String(format: "%.1f", r.seconds ?? 0))s），正在重标近 7 天对话！"
                await store.refresh()
                onEnrolled(p.speaker_id)
                try? await Task.sleep(nanoseconds: 900_000_000)
                dismiss()
            } catch {
                message = "录入失败：\(error.localizedDescription)（单句需 ≥2 秒清晰原声）"
            }
        }
    }
}
