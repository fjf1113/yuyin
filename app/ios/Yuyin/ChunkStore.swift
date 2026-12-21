import Combine
import CryptoKit
import Foundation
import UIKit

/// 吊坠发来的蓝牙小包 → 拼成 Opus 帧 → 冻结为不可变待落盘 Chunk → 原子写入磁盘 → 内存索引严格串行上传 → 严格校验富 ACK（含 SHA-256 与网络代次）后删除。
/// 文件名：<这一包第一帧的时间毫秒>-<帧数>[-f].opk，-f 表示这一条流到此结束。
final class ChunkStore: ObservableObject {
    static let chunkFrames = 1000            // 一帧 10 毫秒，1000 帧 = 10 秒
    private static let maxPendingWritesInMemory = 60
    private static let backlogNotifyThresholdMs: Int64 = 10 * 60_000
    private static let writeBackoffSec: [TimeInterval] = [1, 2, 5, 10, 30]
    private static let uploadBackoffSec: [TimeInterval] = [2, 5, 10, 20, 30]
    private static let staleBackoffSec: [TimeInterval] = [60, 300, 900]
    private static let statusSeqBlockSize: Int64 = 100
    private static let legacyCleanupFailedKey = "molo.chunk.cleanupFailed"
    private static let droppedCountKey = "molo.chunk.droppedCount"
    private static let statusEpochKey = "molo.sync.statusEpoch"
    private static let statusSeqLimitKey = "molo.sync.statusSeqLimit"

    struct ChunkItem: Equatable {
        let url: URL
        let name: String
        let startMs: Int
        let frames: Int
        let isFinal: Bool
        var durationMs: Int64 { Int64(frames) * 10 }
        var endMs: Int { startMs + frames * 10 }
    }

    private struct PendingWrite {
        let startMs: Int
        let frames: Int
        let isFinal: Bool
        let streamGen: UInt64
        let data: Data
        let fileName: String
    }

    private struct ChunkACK: Decodable {
        let ok: Bool
        let device: String
        let start_ms: Int
        let sha256: String
    }

    /// P0-04 + NEW-P1-02：原子落盘的删除与隔离墓碑（删除区间永不按时间自动丢弃，仅在完整扫描确认清零后回收）
    private struct DeleteTombstones: Codable {
        var names: [String]
        var ranges: [[Int]]
        var quarantined: [String]?
    }

    struct StatusContext {
        let recordingState: String
        let pendantLink: String
        let pendantBattery: Int?
        let trackPending: Int
        let locationState: String
    }

    private final class UploadSessionDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let origHost = task.originalRequest?.url?.host,
               let newHost = request.url?.host,
               origHost.lowercased() == newHost.lowercased(),
               task.originalRequest?.url?.scheme?.lowercased() == request.url?.scheme?.lowercased() {
                completionHandler(request)
            } else {
                log("拦截跨主机重定向：\(request.url?.absoluteString ?? "")")
                completionHandler(nil)
            }
        }
    }

    @Published var pendingMs = 0
    @Published var uploading = false
    @Published var lastUpload: Date?
    @Published var lastError: String?
    @Published var storageError: String?
    @Published var failedChunks = 0
    @Published var packetsPerSec = 0
    @Published var lost = 0
    @Published var levels: [Double] = Array(repeating: 0, count: 16)

    /// 有效音频成功原子落盘时回调（传递本包所属连接/流 generation，用于 P1-09 失联哨兵因果续期）
    var onAudioPersisted: ((UInt64) -> Void)?
    /// 提供当前吊坠/定位原子快照，用于拼装 /v1/molo/client_status
    var statusContextProvider: (() -> StatusContext)?

    private let q = DispatchQueue(label: "yuyin.chunks")
    private var started = false
    private let dir: URL
    private let quarantineDir: URL
    private let tombstoneFile: URL
    private let uploadDelegate = UploadSessionDelegate()
    private lazy var uploadSession: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 1
        c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 30
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c, delegate: uploadDelegate, delegateQueue: nil)
    }()

    // 录音拼帧状态（严格仅在 q 上读写，含 P1-09 因果 streamGen）
    private var cur = Data(), frames: [Data] = []
    private var lastID: Int?, streamStart = 0, closedFrames = 0, streamOpen = false
    private var secPackets = 0, secBytes = 0, lostTotal = 0
    private var streamGen: UInt64 = 1

    // 不可变待落盘队列
    private var pendingWrites: [PendingWrite] = []
    private var writeAttempts = 0
    private var nextWriteAllowedAt = Date.distantPast
    private var droppedChunksCount: Int

    // O(1) 摊销有序待传队列
    private var initializing = true
    private var scanFailed = false
    private var nextScanRetryAt = Date.distantPast
    private var items: [ChunkItem] = []
    private var head = 0
    private var pendingDiskMs: Int64 = 0
    private var inFlight: ChunkItem?
    private var inFlightTask: URLSessionUploadTask?
    private var uploadGen: UInt64 = 0
    private var uploadAttempts = 0
    private var softBackoffUntil = Date.distantPast
    private var hardBlockedUntil = Date.distantPast
    private var bgExpired = false

    // P0-04 + NEW-P1-02：原子墓碑 + 隔离失败持久化追踪
    private var cleanupFailedNames: Set<String> = []
    private var deleteRanges: [[Int]] = []
    private var tombstoneLoadFailed = false
    private var tombstonePersistFailed = false
    private var unmovedQuarantineNames: Set<String> = []
    private var failedChunksInternal = 0
    private var storageErrorInternal: String?

    // 观测与崩溃单调版本化同步状态（P1-11 + P1-13）
    private var statusEpoch: String
    private var statusSeq: Int64
    private var statusSeqPersistedLimit: Int64
    private var staleConsecutiveCount = 0
    private var nextClientStatusAllowedAt = Date.distantPast
    private var lastAudioPacketMs: Int?
    private var lastPersistedEndMs: Int?
    private var lastAckedEndMs: Int?
    private var lastUploadAtInternal: Date?
    private var lastClientStatusAt = Date.distantPast
    private var clientStatusInFlight = false
    private var clientStatusDirty = false
    private var backlogPeakMs: Int64 = 0
    private var uploadedSinceLog = 0
    private var lastPublishAt = Date.distantPast
    private var lastPublishedUploading = false

    // 批次级后台任务（主线程维护，到期回调同步归还，P1-04）
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var bgTaskGen: UInt64 = 0
    private var timer: DispatchSourceTimer?, ticks = 0

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("chunks")
        quarantineDir = dir.appendingPathComponent("quarantine")
        tombstoneFile = base.appendingPathComponent("delete_tombstones.json")
        let d = UserDefaults.standard
        if let ep = d.string(forKey: Self.statusEpochKey), !ep.isEmpty {
            statusEpoch = ep
        } else {
            let ep = UUID().uuidString.lowercased()
            d.set(ep, forKey: Self.statusEpochKey)
            statusEpoch = ep
        }
        let savedLimit = Int64(d.integer(forKey: Self.statusSeqLimitKey))
        statusSeq = savedLimit
        statusSeqPersistedLimit = savedLimit + Self.statusSeqBlockSize
        d.set(Int(statusSeqPersistedLimit), forKey: Self.statusSeqLimitKey)

        droppedChunksCount = d.integer(forKey: Self.droppedCountKey)
        if let legacy = d.array(forKey: Self.legacyCleanupFailedKey) as? [String] {
            cleanupFailedNames = Set(legacy)
        }

        if Config.demo {
            initializing = false
            levels = (0..<16).map { 0.25 + 0.5 * abs(sin(Double($0) * 1.3)) }
            packetsPerSec = 100
            return
        }
    }

    /// P1-09：在 q 内原子封尾旧流并递增 streamGen，向调用方返回封尾前的旧 generation
    func endStreamAndAdvanceGen(completion: @escaping (UInt64) -> Void) {
        q.async {
            let oldGen = self.streamGen
            self.flushCur()
            if !self.frames.isEmpty { self.closeChunk(final: true) }
            self.streamOpen = false
            self.lastID = nil
            self.streamGen &+= 1
            completion(oldGen)
        }
    }

    /// 在 AppModel 安装完全部回调后调用，启动磁盘扫描与心跳定时器
    func start() {
        guard !Config.demo else { return }
        q.async {
            guard !self.started else { return }
            self.started = true
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.everySecond() }
            t.resume()
            self.timer = t
            self.bootstrapDiskQueue()
        }
    }

    // MARK: 原子删除墓碑（P0-04）

    private func loadTombstonesLocked() -> Bool {
        do {
            let data = try Data(contentsOf: tombstoneFile)
            let decoded = try JSONDecoder().decode(DeleteTombstones.self, from: data)
            cleanupFailedNames.formUnion(decoded.names)
            if let qn = decoded.quarantined { unmovedQuarantineNames.formUnion(qn) }
            for r in decoded.ranges where r.count == 2 {
                if !deleteRanges.contains(r) { deleteRanges.append(r) }
            }
            tombstoneLoadFailed = false
            return true
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError {
            tombstoneLoadFailed = false
            return true
        } catch {
            tombstoneLoadFailed = true
            log("⚠️ 读取删除墓碑失败（暂停上传且禁止覆写原墓碑）：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func persistTombstonesLocked() -> Bool {
        // P0-04：原墓碑读取失败期间绝不允许覆写旧文件，防止丢失此前删除记录
        guard !tombstoneLoadFailed else {
            tombstonePersistFailed = true
            return false
        }
        let obj = DeleteTombstones(
            names: Array(cleanupFailedNames).sorted(),
            ranges: deleteRanges,
            quarantined: Array(unmovedQuarantineNames).sorted()
        )
        do {
            let data = try JSONEncoder().encode(obj)
            try FileManager.default.createDirectory(at: tombstoneFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: tombstoneFile, options: .atomic)
            tombstonePersistFailed = false
            return true
        } catch {
            tombstonePersistFailed = true
            let msg = "删除记录落盘失败（已暂停受影响上传防复活）：\(error.localizedDescription)"
            log("⚠️ \(msg)")
            publishNow(storageErr: .some(msg))
            return false
        }
    }

    private func matchesDeleteRange(_ item: ChunkItem) -> Bool {
        for r in deleteRanges where r.count == 2 {
            if item.endMs > r[0] && item.startMs <= r[1] { return true }
        }
        return false
    }

    // MARK: 启动一次性扫描与失败自动重扫（P1-01）

    private func bootstrapDiskQueue() {
        let fm = FileManager.default
        guard loadTombstonesLocked() else {
            scanFailed = true
            initializing = false
            nextScanRetryAt = Date().addingTimeInterval(10)
            publishNow(storageErr: .some("读取删除保护记录失败，稍后重试"))
            return
        }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
        } catch {
            let msg = "无法创建本地音频目录：\(error.localizedDescription)"
            log("⚠️ \(msg)")
            scanFailed = true
            initializing = false
            nextScanRetryAt = Date().addingTimeInterval(10)
            publishNow(storageErr: .some(msg))
            return
        }

        var loaded: [ChunkItem] = []
        var badCount = 0
        var tombstonesChanged = false
        do {
            let urls = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            for u in urls where u.pathExtension == "opk" {
                let name = u.lastPathComponent
                if cleanupFailedNames.contains(name) {
                    tryRemoveCleanedFile(u)
                    continue
                }
                if unmovedQuarantineNames.contains(name) {
                    if quarantineFile(u, reason: "重试隔离") {
                        unmovedQuarantineNames.remove(name)
                        tombstonesChanged = true
                    }
                    continue
                }
                if let item = Self.parseItem(url: u) {
                    if matchesDeleteRange(item) {
                        cleanupFailedNames.insert(name)
                        tombstonesChanged = true
                        tryRemoveCleanedFile(u)
                        continue
                    }
                    loaded.append(item)
                } else {
                    if !quarantineFile(u, reason: "非法文件名") {
                        unmovedQuarantineNames.insert(name)
                        tombstonesChanged = true
                    }
                }
            }
            // P0-04：仅在完整扫描磁盘成功且无残留删除区间文件时，才回收已兑现的 deleteRanges
            if !deleteRanges.isEmpty && cleanupFailedNames.isEmpty {
                deleteRanges.removeAll()
                tombstonesChanged = true
            }
            if let qUrls = try? fm.contentsOfDirectory(at: quarantineDir, includingPropertiesForKeys: nil) {
                badCount = qUrls.filter { $0.pathExtension == "opk" }.count + unmovedQuarantineNames.count
            } else {
                badCount = unmovedQuarantineNames.count
            }
        } catch {
            let msg = "扫描本地音频目录失败：\(error.localizedDescription)"
            log("⚠️ \(msg)")
            scanFailed = true
            initializing = false
            nextScanRetryAt = Date().addingTimeInterval(10)
            publishNow(storageErr: .some(msg))
            return
        }

        if tombstonesChanged { _ = persistTombstonesLocked() }

        var merged = loaded
        var seenNames = Set(loaded.map(\.name))
        for idx in head..<items.count {
            let it = items[idx]
            if !seenNames.contains(it.name) && !cleanupFailedNames.contains(it.name) && !unmovedQuarantineNames.contains(it.name) && !matchesDeleteRange(it) {
                merged.append(it)
                seenNames.insert(it.name)
            }
        }
        merged.sort { a, b in
            if a.startMs != b.startMs { return a.startMs < b.startMs }
            return a.name < b.name
        }
        items = merged
        head = 0
        pendingDiskMs = merged.reduce(0) { $0 + $1.durationMs }
        failedChunksInternal = badCount
        scanFailed = false
        initializing = false
        let dropErr: String? = droppedChunksCount > 0 ? "此前因存储/文件异常丢失 \(droppedChunksCount) 包录音，请检查手机空间" : nil
        storageErrorInternal = tombstonePersistFailed ? "删除保护记录未落盘，请检查手机空间" : dropErr
        DispatchQueue.main.async { self.failedChunks = badCount }
        if totalPendingMs() >= Self.backlogNotifyThresholdMs {
            backlogPeakMs = max(backlogPeakMs, totalPendingMs())
        }
        log("初始化完成：待传 \(activeItemCount()) 包（\(dur(Int(min(pendingDiskMs, Int64(Int.max)))))），隔离 \(badCount) 包")
        publishNow(storageErr: .some(storageErrorInternal))
        uploadNext()
        sendClientStatusIfNeeded(force: true)
    }

    private static func parseItem(url: URL) -> ChunkItem? {
        let stem = url.deletingPathExtension().lastPathComponent
        let parts = stem.split(separator: "-")
        guard parts.count == 2 || (parts.count == 3 && parts[2] == "f"),
              let start = Int(parts[0]), start >= 0,
              let frames = Int(parts[1]), frames > 0, frames <= 6000 else {
            return nil
        }
        return ChunkItem(url: url, name: url.lastPathComponent, startMs: start, frames: frames, isFinal: parts.count == 3)
    }

    // MARK: 收包与不可变落盘

    func ingest(_ d: Data) { q.async { self._ingest([UInt8](d)) } }

    private func _ingest(_ b: [UInt8]) {
        guard b.count > 3 else { return }
        let now = nowMs()
        lastAudioPacketMs = now
        let pid = Int(b[0]) | (Int(b[1]) << 8), frag = b[2]
        if !streamOpen { streamOpen = true; streamStart = now; closedFrames = 0 }
        if let l = lastID {
            let gap = (pid - l - 1) & 0xFFFF
            if gap > 0 && gap < 50 {
                flushCur()
                frames.append(contentsOf: Array(repeating: Data(), count: gap))
                lostTotal += gap
            }
        }
        lastID = pid
        if frag == 0 { flushCur() }
        cur.append(contentsOf: b[3...])
        if frag == 0 && b.count < 180 { flushCur() }
        secPackets += 1; secBytes += b.count - 3
        if frames.count >= Self.chunkFrames { closeChunk(final: false) }
    }

    private func flushCur() { if !cur.isEmpty { frames.append(cur); cur = Data() } }

    func endStream() {
        q.async {
            self.flushCur()
            if !self.frames.isEmpty { self.closeChunk(final: true) }
            self.streamOpen = false; self.lastID = nil
        }
    }

    func flushNow() {
        q.async {
            if !self.frames.isEmpty { self.closeChunk(final: false) }
            else { self.drainPendingWrites(); self.uploadNext() }
        }
    }

    func position() async -> Int? {
        await withCheckedContinuation { [weak self] c in
            guard let self else { c.resume(returning: nil); return }
            self.q.async {
                c.resume(returning: self.streamOpen ? self.streamStart + (self.closedFrames + self.frames.count) * 10 : nil)
            }
        }
    }

    private func recordAudioLossLocked(_ reason: String) {
        droppedChunksCount += 1
        UserDefaults.standard.set(droppedChunksCount, forKey: Self.droppedCountKey)
        let msg = "\(reason)（累计丢失 \(droppedChunksCount) 包）"
        log("⚠️ \(msg)")
        publishNow(storageErr: .some(msg))
    }

    private func closeChunk(final: Bool) {
        let n = final ? frames.count : min(frames.count, Self.chunkFrames)
        guard n > 0 else { return }
        var body = Data(capacity: n * 48)
        for f in frames[0..<n] {
            body.append(UInt8(f.count & 0xFF)); body.append(UInt8(f.count >> 8)); body.append(f)
        }
        frames.removeFirst(n)
        let start = streamStart + closedFrames * 10
        closedFrames += n
        let name = "\(start)-\(n)\(final ? "-f" : "").opk"

        if pendingWrites.count >= Self.maxPendingWritesInMemory {
            let dropped = pendingWrites.removeFirst()
            recordAudioLossLocked("手机存储持续不可写，丢弃最旧未落盘包 \(dropped.fileName)")
        }
        pendingWrites.append(PendingWrite(startMs: start, frames: n, isFinal: final, streamGen: streamGen, data: body, fileName: name))
        drainPendingWrites()
        publishThrottled()
        uploadNext()
    }

    private func drainPendingWrites() {
        guard !pendingWrites.isEmpty, Date() >= nextWriteAllowedAt else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var wroteAny = false
        while let pw = pendingWrites.first {
            guard let (target, actualStartMs) = uniqueURL(startMs: pw.startMs, frames: pw.frames, isFinal: pw.isFinal) else {
                let msg = "音频文件名碰撞超限，暂停写盘防覆盖"
                log("⚠️ \(msg)")
                nextWriteAllowedAt = Date().addingTimeInterval(10)
                publishNow(storageErr: .some(msg))
                return
            }
            do {
                try pw.data.write(to: target, options: .atomic)
                pendingWrites.removeFirst()
                writeAttempts = 0
                nextWriteAllowedAt = .distantPast
                let item = ChunkItem(url: target, name: target.lastPathComponent, startMs: actualStartMs, frames: pw.frames, isFinal: pw.isFinal)
                insertItem(item)
                lastPersistedEndMs = max(lastPersistedEndMs ?? 0, item.endMs)
                wroteAny = true
                if totalPendingMs() >= Self.backlogNotifyThresholdMs {
                    backlogPeakMs = max(backlogPeakMs, totalPendingMs())
                }
                let persistedGen = pw.streamGen
                let cb = onAudioPersisted
                DispatchQueue.main.async { cb?(persistedGen) }
            } catch {
                let idx = min(writeAttempts, Self.writeBackoffSec.count - 1)
                let delay = Self.writeBackoffSec[idx]
                writeAttempts += 1
                nextWriteAllowedAt = Date().addingTimeInterval(delay)
                let msg = "手机写盘失败（\(error.localizedDescription)），\(Int(delay)) 秒后重试"
                log("⚠️ \(msg)")
                publishNow(storageErr: .some(msg))
                return
            }
        }
        if wroteAny && !scanFailed && droppedChunksCount == 0 && !tombstonePersistFailed && unmovedQuarantineNames.isEmpty {
            publishThrottled(storageErr: .some(nil))
        }
    }

    private func uniqueURL(startMs: Int, frames: Int, isFinal: Bool) -> (URL, Int)? {
        let fm = FileManager.default
        let suffix = "-\(frames)\(isFinal ? "-f" : "").opk"
        for offset in 0..<200 {
            let s = startMs + offset
            let name = "\(s)\(suffix)"
            let cand = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: cand.path) && !cleanupFailedNames.contains(name) && !unmovedQuarantineNames.contains(name) {
                return (cand, s)
            }
        }
        return nil
    }

    // MARK: O(1) 队列维护

    private func activeItemCount() -> Int { max(0, items.count - head) }

    private func totalPendingMs() -> Int64 {
        let memMs = pendingWrites.reduce(Int64(0)) { $0 + Int64($1.frames) * 10 }
        return pendingDiskMs + memMs
    }

    private func insertItem(_ item: ChunkItem) {
        if let last = items.last, head < items.count {
            if item.startMs > last.startMs || (item.startMs == last.startMs && item.name >= last.name) {
                items.append(item)
            } else {
                var idx = items.count
                while idx > head && (items[idx - 1].startMs > item.startMs || (items[idx - 1].startMs == item.startMs && items[idx - 1].name > item.name)) {
                    idx -= 1
                }
                items.insert(item, at: idx)
            }
        } else {
            items.append(item)
        }
        pendingDiskMs += item.durationMs
    }

    private func removeItemAtHead(_ expected: ChunkItem) {
        if head < items.count && items[head] == expected {
            pendingDiskMs = max(0, pendingDiskMs - expected.durationMs)
            head += 1
            compactIfNeeded()
        } else if let idx = items[head...].firstIndex(of: expected) {
            pendingDiskMs = max(0, pendingDiskMs - expected.durationMs)
            items.remove(at: idx)
            compactIfNeeded()
        }
    }

    private func compactIfNeeded() {
        if head >= 256 && head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        } else if head >= items.count && !items.isEmpty {
            items.removeAll(keepingCapacity: true)
            head = 0
        }
    }

    private func oldestPendingStartMs() -> Int? {
        var best: Int? = head < items.count ? items[head].startMs : nil
        if let pw = pendingWrites.first {
            best = best.map { min($0, pw.startMs) } ?? pw.startMs
        }
        return best
    }

    private func newestPendingEndMs() -> Int? {
        var best: Int? = head < items.count ? items.last?.endMs : nil
        if let pw = pendingWrites.last {
            let e = pw.startMs + pw.frames * 10
            best = best.map { max($0, e) } ?? e
        }
        return best
    }

    // MARK: 严格串行上传与富 ACK 校验（P0-02 + P0-05）

    func kick() {
        q.async {
            self.softBackoffUntil = .distantPast
            if self.tombstonePersistFailed { _ = self.persistTombstonesLocked() }
            if self.scanFailed { self.bootstrapDiskQueue() }
            self.drainPendingWrites()
            self.retryPendingCleanups()
            self.retryUnmovedQuarantines()
            self.uploadNext()
            self.sendClientStatusIfNeeded(force: false)
        }
    }

    func onProtectedDataAvailable() {
        q.async {
            self.softBackoffUntil = .distantPast
            self.nextWriteAllowedAt = .distantPast
            if self.tombstonePersistFailed { _ = self.persistTombstonesLocked() }
            if self.scanFailed { self.bootstrapDiskQueue() }
            self.drainPendingWrites()
            self.retryPendingCleanups()
            self.retryUnmovedQuarantines()
            self.uploadNext()
            self.sendClientStatusIfNeeded(force: true)
        }
    }

    func onEnterBackground() {
        q.async {
            self.bgExpired = false
            if self.activeItemCount() > 0 || !self.pendingWrites.isEmpty {
                self.beginBatchBackgroundTask()
                self.drainPendingWrites()
                self.uploadNext()
            }
        }
    }

    func onEnterForeground() {
        q.async {
            self.bgExpired = false
            self.endBatchBackgroundTask()
            self.softBackoffUntil = .distantPast
            self.nextWriteAllowedAt = .distantPast
            if self.tombstonePersistFailed { _ = self.persistTombstonesLocked() }
            if self.scanFailed { self.bootstrapDiskQueue() }
            self.drainPendingWrites()
            self.retryPendingCleanups()
            self.retryUnmovedQuarantines()
            self.uploadNext()
            self.sendClientStatusIfNeeded(force: true)
        }
    }

    private func beginBatchBackgroundTask() {
        DispatchQueue.main.async {
            guard self.bgTaskID == .invalid else { return }
            self.bgTaskGen &+= 1
            let myGen = self.bgTaskGen
            var taskID: UIBackgroundTaskIdentifier = .invalid
            taskID = UIApplication.shared.beginBackgroundTask(withName: "molo.chunk.upload") { [weak self] in
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                }
                guard let self else { return }
                if self.bgTaskGen == myGen {
                    self.bgTaskID = .invalid
                }
                self.q.async {
                    log("后台上传窗口已到期，暂停派发新包并安全保留剩余队列")
                    self.bgExpired = true
                }
            }
            if taskID != .invalid {
                self.bgTaskID = taskID
            }
        }
    }

    private func endBatchBackgroundTask() {
        DispatchQueue.main.async {
            guard self.bgTaskID != .invalid else { return }
            let id = self.bgTaskID
            self.bgTaskID = .invalid
            self.bgTaskGen &+= 1
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func nextStatusSeq() -> Int64 {
        statusSeq += 1
        if statusSeq > statusSeqPersistedLimit {
            statusSeqPersistedLimit = statusSeq + Self.statusSeqBlockSize
            UserDefaults.standard.set(Int(statusSeqPersistedLimit), forKey: Self.statusSeqLimitKey)
        }
        return statusSeq
    }

    private func rotateStatusEpoch() {
        let ep = UUID().uuidString.lowercased()
        statusEpoch = ep
        statusSeq = 0
        statusSeqPersistedLimit = Self.statusSeqBlockSize
        let d = UserDefaults.standard
        d.set(ep, forKey: Self.statusEpochKey)
        d.set(Int(statusSeqPersistedLimit), forKey: Self.statusSeqLimitKey)
    }

    private func uploadNext() {
        guard !initializing, !scanFailed, !bgExpired, !tombstonePersistFailed else { return }
        guard inFlight == nil else { return }
        let now = Date()
        guard now >= softBackoffUntil && now >= hardBlockedUntil else { return }
        guard head < items.count else {
            endBatchBackgroundTask()
            publishNow(uploading: false, error: .some(nil))
            maybeNotifyBatchCleared()
            return
        }
        // P0-02 + P0-05：一次性原子读取路由快照（地址 + 网络代次 + 蜂窝策略）
        guard let route = uploadRoute.value, !Config.token.isEmpty else {
            endBatchBackgroundTask()
            Task { @MainActor in ServerLink.shared.nudge() }
            publishThrottled(uploading: false, error: .some(holdReason.value))
            return
        }

        let item = items[head]
        if matchesDeleteRange(item) || cleanupFailedNames.contains(item.name) {
            removeItemAtHead(item)
            tryRemoveCleanedFile(item.url)
            uploadNext()
            return
        }

        let fileData: Data
        do {
            fileData = try Data(contentsOf: item.url)
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError {
            // NEW-P1-01：未确认上传的本地音频缺失必须计入持久化丢包告警，禁止后续发无损清空通知
            removeItemAtHead(item)
            recordAudioLossLocked("本地未上传音频文件缺失 \(item.name)")
            uploadNext()
            return
        } catch {
            let delay = Self.uploadBackoffSec[min(uploadAttempts, Self.uploadBackoffSec.count - 1)]
            uploadAttempts += 1
            softBackoffUntil = Date().addingTimeInterval(delay)
            publishNow(uploading: false, error: .some("读取本地音频失败（\(error.localizedDescription)）"))
            return
        }
        let expectedDigest = SHA256.hash(data: fileData).map { String(format: "%02x", $0) }.joined()

        var c = URLComponents(url: route.base.appendingPathComponent("v1/chunks"), resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "device", value: Config.deviceID),
            .init(name: "start_ms", value: String(item.startMs)),
            .init(name: "final", value: item.isFinal ? "1" : "0"),
        ]
        guard let url = c.url else { return }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.allowsExpensiveNetworkAccess = route.allowsExpensive
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let seq = nextStatusSeq()
        let remChunks = activeItemCount() + pendingWrites.count
        let remMs = totalPendingMs()
        r.setValue(statusEpoch, forHTTPHeaderField: "X-Molo-Status-Epoch")
        r.setValue(String(seq), forHTTPHeaderField: "X-Molo-Status-Seq")
        r.setValue(String(remChunks), forHTTPHeaderField: "X-Molo-Pending-Chunks")
        r.setValue(String(remMs), forHTTPHeaderField: "X-Molo-Pending-Ms")
        r.setValue(String(nowMs()), forHTTPHeaderField: "X-Molo-Observed-Ms")
        if let oldest = oldestPendingStartMs() {
            r.setValue(String(oldest), forHTTPHeaderField: "X-Molo-Oldest-Pending-Ms")
        }
        r.setValue(String(item.startMs), forHTTPHeaderField: "X-Molo-Uploading-Ms")

        inFlight = item
        let myGen = uploadGen
        let expectedDevice = Config.deviceID
        publishThrottled(uploading: true)

        let task = uploadSession.uploadTask(with: r, fromFile: item.url) { [weak self] data, resp, err in
            guard let self else { return }
            self.q.async {
                guard myGen == self.uploadGen else { return }
                self.inFlight = nil
                self.inFlightTask = nil

                // P0-05：在任何响应分类前先拦截跨网过期回调，绝不让旧网络 400/409/401/429/507/error 污染新网络状态！
                guard route.gen == uploadNetworkGen.value else {
                    log("忽略跨网过期上传回调：\(item.name)")
                    self.publishNow(uploading: false)
                    self.uploadNext()
                    return
                }

                let http = resp as? HTTPURLResponse
                let code = http?.statusCode ?? 0

                if err == nil,
                   code == 200,
                   let data,
                   let ack = try? JSONDecoder().decode(ChunkACK.self, from: data),
                   ack.ok,
                   ack.device == expectedDevice,
                   ack.start_ms == item.startMs,
                   ack.sha256.lowercased() == expectedDigest {
                    self.uploadAttempts = 0
                    self.softBackoffUntil = .distantPast
                    self.hardBlockedUntil = .distantPast
                    self.lastAckedEndMs = max(self.lastAckedEndMs ?? 0, item.endMs)
                    self.lastUploadAtInternal = Date()
                    self.removeItemAtHead(item)
                    self.removeUploadedFile(item.url)
                    self.uploadedSinceLog += 1
                    if self.uploadedSinceLog >= 50 || self.activeItemCount() == 0 {
                        log("已上传 \(self.uploadedSinceLog) 包（最新 \(item.name)），手机剩 \(self.activeItemCount()) 包")
                        self.uploadedSinceLog = 0
                    }
                    let drained = self.activeItemCount() == 0
                    if drained {
                        self.publishNow(uploading: false, error: .some(nil), done: true)
                        self.endBatchBackgroundTask()
                        self.maybeNotifyBatchCleared()
                        self.sendClientStatusIfNeeded(force: true)
                    } else {
                        self.publishThrottled(error: .some(nil), done: true)
                        self.uploadNext()
                    }
                    return
                }

                let why: String
                if code == 200 {
                    let delay = Self.uploadBackoffSec[min(self.uploadAttempts, Self.uploadBackoffSec.count - 1)]
                    self.uploadAttempts += 1
                    self.softBackoffUntil = Date().addingTimeInterval(delay)
                    why = String(localized: "服务端回执校验未通过（请确认 M1 已升级），已安全保留手机录音")
                    log("⚠️ 拒绝不完整 ACK，保留本地文件 \(item.name)")
                } else if code == 401 {
                    why = String(localized: "钥匙不对")
                    self.hardBlockedUntil = Date().addingTimeInterval(60)
                } else if code == 429 {
                    let retryAfter = (http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)) ?? 600
                    why = String(localized: "试错太多次，\(Int(max(60, retryAfter) / 60)) 分钟后再试")
                    self.hardBlockedUntil = Date().addingTimeInterval(max(60, retryAfter))
                } else if code == 507 {
                    why = String(localized: "家里的电脑磁盘空间不足，录音已安全留在手机")
                    self.hardBlockedUntil = Date().addingTimeInterval(60)
                } else if code == 400 || code == 409 {
                    let moved = self.quarantineFile(item.url, reason: "HTTP \(code)")
                    self.removeItemAtHead(item)
                    if !moved {
                        self.unmovedQuarantineNames.insert(item.name)
                        _ = self.persistTombstonesLocked()
                        self.refreshQuarantineCountLocked()
                    }
                    why = code == 409
                        ? String(localized: "发现重复内容冲突包（已隔离保留，未删除）")
                        : String(localized: "发现损坏音频包（已隔离保留，未删除）")
                    log("⚠️ \(why): \(item.name)")
                    self.publishNow(uploading: false, error: .some(why), storageErr: moved ? nil : .some("异常包隔离移动失败，已保留原文件"))
                    self.sendClientStatusIfNeeded(force: true)
                    self.uploadNext()
                    return
                } else {
                    let idx = min(self.uploadAttempts, Self.uploadBackoffSec.count - 1)
                    let delay = Self.uploadBackoffSec[idx]
                    self.uploadAttempts += 1
                    self.softBackoffUntil = Date().addingTimeInterval(delay)
                    why = err != nil
                        ? String(localized: "家里连不上，先存在手机里")
                        : String(localized: "家里的服务出错了（\(code)）")
                    log("上传 \(item.name) 失败 → code=\(code) err=\(err?.localizedDescription ?? "无")，\(Int(delay))s 后重试")
                    if err != nil {
                        Task { @MainActor in ServerLink.shared.reprobeSoon() }
                    }
                }
                self.publishNow(uploading: false, error: .some(why))
            }
        }
        inFlightTask = task
        task.resume()
    }

    private func removeUploadedFile(_ url: URL) {
        let name = url.lastPathComponent
        do {
            try FileManager.default.removeItem(at: url)
            if cleanupFailedNames.remove(name) != nil { _ = persistTombstonesLocked() }
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError {
            if cleanupFailedNames.remove(name) != nil { _ = persistTombstonesLocked() }
        } catch {
            log("⚠️ 本地删除失败，已写入原子墓碑排除上传并稍后重试：\(name) \(error.localizedDescription)")
            cleanupFailedNames.insert(name)
            _ = persistTombstonesLocked()
        }
    }

    private func tryRemoveCleanedFile(_ url: URL) {
        let name = url.lastPathComponent
        do {
            try FileManager.default.removeItem(at: url)
            if cleanupFailedNames.remove(name) != nil { _ = persistTombstonesLocked() }
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError {
            if cleanupFailedNames.remove(name) != nil { _ = persistTombstonesLocked() }
        } catch {
            // 保留在墓碑名单中，绝不重新入队上传
        }
    }

    private func retryPendingCleanups() {
        guard !cleanupFailedNames.isEmpty else { return }
        for name in Array(cleanupFailedNames) {
            tryRemoveCleanedFile(dir.appendingPathComponent(name))
        }
    }

    private func retryUnmovedQuarantines() {
        guard !unmovedQuarantineNames.isEmpty else { return }
        var changed = false
        for name in Array(unmovedQuarantineNames) {
            let u = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: u.path) || quarantineFile(u, reason: "重试隔离") {
                unmovedQuarantineNames.remove(name)
                changed = true
            }
        }
        if changed { _ = persistTombstonesLocked() }
        refreshQuarantineCountLocked()
    }

    @discardableResult
    private func quarantineFile(_ url: URL, reason: String) -> Bool {
        let fm = FileManager.default
        var moved = false
        do {
            try fm.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
            var dst = quarantineDir.appendingPathComponent(url.lastPathComponent)
            if fm.fileExists(atPath: dst.path) {
                dst = quarantineDir.appendingPathComponent("\(nowMs())-\(url.lastPathComponent)")
            }
            try fm.moveItem(at: url, to: dst)
            moved = true
            log("已隔离异常音频包（\(reason)）：\(dst.lastPathComponent)")
        } catch {
            log("⚠️ 隔离文件失败（保留原文件不丢索引）：\(url.lastPathComponent) \(error.localizedDescription)")
        }
        refreshQuarantineCountLocked()
        return moved
    }

    private func refreshQuarantineCountLocked() {
        let fm = FileManager.default
        let qCnt = ((try? fm.contentsOfDirectory(at: quarantineDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "opk" }.count
        let total = qCnt + unmovedQuarantineNames.count
        failedChunksInternal = total
        DispatchQueue.main.async { self.failedChunks = total }
    }

    private func maybeNotifyBatchCleared() {
        guard backlogPeakMs >= Self.backlogNotifyThresholdMs else { return }
        guard !initializing, !scanFailed, !tombstonePersistFailed, activeItemCount() == 0, inFlight == nil,
              pendingWrites.isEmpty, failedChunksInternal == 0, droppedChunksCount == 0,
              storageErrorInternal == nil else { return }
        let peak = backlogPeakMs
        backlogPeakMs = 0
        let label = dur(Int(min(peak, Int64(Int.max))))
        Task { @MainActor in
            Notifier.shared.sendCritical(
                id: "molo-batch-cleared",
                title: String(localized: "Molo · 录音已传回 Mac"),
                body: String(localized: "已安全上传 \(label) 录音并清理手机缓存，M1 正在后台转写。")
            )
        }
    }

    // MARK: 完整同步状态上报 (/v1/molo/client_status)

    func reportClientStatusNow() {
        q.async { self.sendClientStatusIfNeeded(force: true) }
    }

    private func sendClientStatusIfNeeded(force: Bool) {
        guard !Config.demo else { return }
        if clientStatusInFlight {
            if force { clientStatusDirty = true }
            return
        }
        guard Date() >= nextClientStatusAllowedAt else { return }
        guard let route = uploadRoute.value, !Config.token.isEmpty else { return }
        if !force && Date().timeIntervalSince(lastClientStatusAt) < 60 { return }

        let ctx = statusContextProvider?()
        let seq = nextStatusSeq()
        let remChunks = activeItemCount() + pendingWrites.count
        let remMs = totalPendingMs()
        let recState: String = {
            if initializing { return "initializing" }
            if scanFailed || tombstonePersistFailed || droppedChunksCount > 0 || !unmovedQuarantineNames.isEmpty || (!pendingWrites.isEmpty && writeAttempts > 0) {
                return "storage_error"
            }
            return ctx?.recordingState ?? "unknown"
        }()

        var body: [String: Any] = [
            "schema_version": 1,
            "device": Config.deviceID,
            "status_epoch": statusEpoch,
            "status_seq": seq,
            "observed_ms": nowMs(),
            "pending_chunks": remChunks,
            "pending_ms": remMs,
            "recording_state": recState,
            "pendant_link": ctx?.pendantLink ?? "unknown",
            "failed_chunks": failedChunksInternal,
            "track_pending": ctx?.trackPending ?? 0,
            "location_state": ctx?.locationState ?? "unknown",
            "app_version": (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "",
            "app_build": (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "",
        ]
        if let v = oldestPendingStartMs() { body["oldest_pending_start_ms"] = v }
        if let v = newestPendingEndMs() { body["newest_pending_end_ms"] = v }
        if let v = inFlight?.startMs { body["uploading_start_ms"] = v }
        if let v = lastAckedEndMs { body["last_acked_end_ms"] = v }
        if let v = lastAudioPacketMs { body["last_audio_packet_ms"] = v }
        if let v = lastPersistedEndMs { body["last_persisted_end_ms"] = v }
        if let v = ctx?.pendantBattery { body["pendant_battery"] = v }
        if let se = storageErrorInternal { body["storage_error"] = String(se.prefix(180)) }
        else if !pendingWrites.isEmpty && writeAttempts > 0 { body["storage_error"] = "disk_write_retry" }

        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var r = URLRequest(url: route.base.appendingPathComponent("v1/molo/client_status"))
        r.httpMethod = "POST"
        r.timeoutInterval = 10
        r.allowsExpensiveNetworkAccess = route.allowsExpensive
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = data

        clientStatusInFlight = true
        clientStatusDirty = false
        lastClientStatusAt = Date()
        uploadSession.dataTask(with: r) { [weak self] data, resp, _ in
            guard let self else { return }
            self.q.async {
                self.clientStatusInFlight = false
                guard route.gen == uploadNetworkGen.value else { return }
                if let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let data,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if (obj["stale"] as? Bool) == true {
                        // P1-11：最多立即轮换重试 1 次，连续 stale 进入指数退避（60/300/900s），杜绝无限循环
                        self.staleConsecutiveCount += 1
                        if self.staleConsecutiveCount == 1 {
                            self.rotateStatusEpoch()
                            self.clientStatusDirty = true
                        } else {
                            let idx = min(self.staleConsecutiveCount - 2, Self.staleBackoffSec.count - 1)
                            let delay = Self.staleBackoffSec[idx]
                            self.nextClientStatusAllowedAt = Date().addingTimeInterval(delay)
                            log("⚠️ 连续 \(self.staleConsecutiveCount) 次状态上报被判 stale，退避 \(Int(delay))s")
                        }
                    } else if (obj["ok"] as? Bool) == true {
                        self.staleConsecutiveCount = 0
                        self.nextClientStatusAllowedAt = .distantPast
                    }
                }
                if self.clientStatusDirty && Date() >= self.nextClientStatusAllowedAt {
                    self.clientStatusDirty = false
                    self.sendClientStatusIfNeeded(force: true)
                }
            }
        }.resume()
    }

    // MARK: 定时心跳（零磁盘扫描）

    private func everySecond() {
        let avg = secPackets > 0 ? Double(secBytes) / Double(secPackets) : 0
        let level = secPackets > 0 ? max(0.04, min(1, (avg - 12) / 60)) : 0
        let pps = secPackets, lostNow = lostTotal
        secPackets = 0; secBytes = 0
        ticks += 1
        if scanFailed && Date() >= nextScanRetryAt {
            bootstrapDiskQueue()
        }
        if ticks % 30 == 0, pps > 0 || lostNow > 0 {
            log("每秒 \(pps) 包，累计丢 \(lostNow) 包，待传 \(activeItemCount()) 包（待落盘 \(pendingWrites.count)）")
        }
        if !pendingWrites.isEmpty { drainPendingWrites() }
        if ticks % 15 == 0 {
            if tombstonePersistFailed { _ = persistTombstonesLocked() }
            retryPendingCleanups()
            retryUnmovedQuarantines()
            uploadNext()
        }
        if ticks % 60 == 0 {
            sendClientStatusIfNeeded(force: false)
        }
        DispatchQueue.main.async {
            if self.packetsPerSec != pps { self.packetsPerSec = pps }
            if self.lost != lostNow { self.lost = lostNow }
            if level > 0 || self.levels.contains(where: { $0 > 0 }) {
                self.levels.removeFirst(); self.levels.append(level)
            }
        }
    }

    // MARK: 发布到界面（P1-05：严格节流含 lastUpload，批量 4,000 包最多 4 次/秒 UI 更新）

    private func publishThrottled(uploading u: Bool? = nil, error: String?? = nil, storageErr: String?? = nil, done: Bool = false) {
        let now = Date()
        let uploadingChanged = (u != nil && u != lastPublishedUploading)
        if now.timeIntervalSince(lastPublishAt) < 0.25 && !uploadingChanged && storageErr == nil {
            return
        }
        publishNow(uploading: u, error: error, storageErr: storageErr, done: done)
    }

    private func publishNow(uploading u: Bool? = nil, error: String?? = nil, storageErr: String?? = nil, done: Bool = false) {
        lastPublishAt = Date()
        if let u { lastPublishedUploading = u }
        if let storageErr { storageErrorInternal = storageErr }
        let ms = Int(min(totalPendingMs(), Int64(Int.max)))
        let lastUp = lastUploadAtInternal
        DispatchQueue.main.async {
            if self.pendingMs != ms { self.pendingMs = ms }
            if let u, self.uploading != u { self.uploading = u }
            if let error, self.lastError != error { self.lastError = error }
            if let storageErr, self.storageError != storageErr { self.storageError = storageErr }
            if done, let lastUp, self.lastUpload != lastUp { self.lastUpload = lastUp }
        }
    }

    /// P0-04：删掉手机里最近 N 分钟还没传回家的声音（原子持久化删除区间墓碑，即便扫描失败期间删除也不会在重扫后复活）。
    func deleteRecent(minutes: Int = 10) {
        q.async {
            let now = nowMs()
            let cut = now - minutes * 60_000
            self.frames.removeAll()
            self.cur = Data()
            self.streamOpen = false
            self.lastID = nil

            if let inflight = self.inFlight, inflight.endMs > cut {
                self.uploadGen += 1
                self.inFlightTask?.cancel()
                self.inFlightTask = nil
                self.inFlight = nil
            }

            self.pendingWrites.removeAll { ($0.startMs + $0.frames * 10) > cut }
            self.deleteRanges.append([cut, now])

            var kept: [ChunkItem] = []
            var toDelete: [ChunkItem] = []
            var newDiskMs: Int64 = 0
            for idx in self.head..<self.items.count {
                let it = self.items[idx]
                if it.endMs > cut {
                    toDelete.append(it)
                    self.cleanupFailedNames.insert(it.name)
                } else {
                    kept.append(it)
                    newDiskMs += it.durationMs
                }
            }
            // 先原子持久化删除区间与排除名单；即便写墓碑失败也会置 tombstonePersistFailed=true 阻止继续上传
            let saved = self.persistTombstonesLocked()
            if saved {
                for it in toDelete {
                    self.tryRemoveCleanedFile(it.url)
                }
            }
            self.items = kept
            self.head = 0
            self.pendingDiskMs = newDiskMs

            if self.activeItemCount() == 0 {
                self.backlogPeakMs = 0
            }
            self.publishNow(uploading: self.inFlight != nil)
            self.sendClientStatusIfNeeded(force: true)
            if saved && self.inFlight == nil && self.activeItemCount() > 0 {
                self.uploadNext()
            }
        }
    }
}
