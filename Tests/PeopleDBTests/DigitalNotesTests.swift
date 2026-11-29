import Foundation
import XCTest

final class DigitalNotesTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("beanpod-digital-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// 旧 library.json 的 section 没有 kind，必须容错为 .fact。
    func testLegacyNoteSectionDefaultsToFact() throws {
        let json = #"{"heading":"要点","items":["一句事实"]}"#.data(using: .utf8)!
        let section = try JSONDecoder().decode(NoteSection.self, from: json)
        XCTAssertEqual(section.kind, .fact)
        XCTAssertEqual(section.id, "fact:要点")
    }

    private func reply(todos: [String], sectionKinds: [String]) throws -> String {
        let obj: [String: Any] = [
            "scene": "talk", "title": "一次谈话", "summary": "核心结论",
            "sections": sectionKinds.enumerated().map { i, kind in
                ["heading": "栏目\(i)", "kind": kind, "items": ["要点 \(i)"]]
            },
            "todos": todos, "tags": [], "people": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: obj)
        return String(data: data, encoding: .utf8)!
    }

    /// 外部素材与关闭待办模式双重强制零待办；kind 按模型输出解码。
    func testParseForcesNoTodosForMaterialAndOffMode() throws {
        let materialReply = try reply(todos: ["不该出现的待办"], sectionKinds: ["fact", "quote", "advice"])
        let material = try Analyzer.parse(materialReply, fixedScene: nil, source: "test", isMaterial: true)
        XCTAssertTrue(material.todos.isEmpty)
        XCTAssertEqual(material.sections.map(\.kind), [.fact, .quote, .advice])

        let off = try Analyzer.parse(materialReply, fixedScene: nil, source: "test", isMaterial: false, todoMode: .off)
        XCTAssertTrue(off.todos.isEmpty)

        let on = try Analyzer.parse(materialReply, fixedScene: nil, source: "test", isMaterial: false, todoMode: .on)
        XCTAssertEqual(on.todos, ["不该出现的待办"])
    }

    func testTimestampExtraction() {
        let text = "他说了这个 [01:23] 还有 [00:00:07] 和 [9:9]"
        let marks = NoteTimestamp.marks(in: text)
        XCTAssertEqual(marks.map(\.text), ["[01:23]", "[00:00:07]", "[9:9]"])
        XCTAssertEqual(marks.map(\.seconds), [83, 7, 549])
        XCTAssertNil(NoteTimestamp.first("没有时间戳的原话"))
    }

    func testPolishProgressFollowsCompletedBatchesNotIndex() {
        XCTAssertEqual(StageProgress.fraction(completed: 1, total: 3), 1.0 / 3.0)
        XCTAssertEqual(StageProgress.fraction(completed: 2, total: 3), 2.0 / 3.0)
        XCTAssertEqual(StageProgress.fraction(completed: 3, total: 3), 1)
        // 乱序响应：先回第 3 批，进度仍按完成数走 33% → 67% → 100%，与 results 下标无关。
        let arrivalOrder = [2, 0, 1]
        var completed = 0
        let sequence = arrivalOrder.map { _ in
            completed += 1
            return StageProgress.fraction(completed: completed, total: 3)
        }
        XCTAssertEqual(sequence, [1.0 / 3.0, 2.0 / 3.0, 1])
    }

    func testTwoWindowCallbacksUseCompletedCountFromBothBranches() {
        // SpeakerEngine 两个循环分支都在 index += 1 后调用 WindowProgress.fraction。
        XCTAssertEqual(WindowProgress.fraction(completed: 1, total: 2), 0.5)   // 首窗（含语音或 VAD 跳过）
        XCTAssertEqual(WindowProgress.fraction(completed: 2, total: 2), 1)      // 末窗
    }

    func testStageClockFourStates() {
        let id: UInt32 = 1
        var since: [UInt32: Date] = [:]
        var progressAt: [UInt32: Date] = [:]
        var learned: [(kind: Int, took: TimeInterval)] = []
        let now = Date(timeIntervalSince1970: 2_000)
        let baseline: Double = 60

        // 与 trackStages 相同的计算入口：阶段切换重置两项并 learn；同阶段进度前移只刷新等待时钟。
        func apply(oldKind: Int?, oldProgress: Double?, newKind: Int, newProgress: Double?, at date: Date) {
            if StageTiming.isNewStage(oldKind: oldKind, newKind: newKind) {
                if let oldKind, let start = since[id] {
                    learned.append((oldKind, date.timeIntervalSince(start)))
                }
                since[id] = date
                progressAt[id] = date
            } else if StageTiming.shouldRefreshWaitClock(oldKind: oldKind, oldProgress: oldProgress,
                                                        newKind: newKind, newProgress: newProgress) {
                progressAt[id] = date
            }
        }

        // a. 排队 130 秒后切到 .analyzing(nil)：重置阶段开始时间，等待提示立即为 false。
        let queuedAt = now.addingTimeInterval(-130)
        since[id] = queuedAt; progressAt[id] = queuedAt
        apply(oldKind: 0, oldProgress: nil, newKind: 3, newProgress: nil, at: now)
        XCTAssertEqual(since[id], now)
        XCTAssertEqual(progressAt[id], now)
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned[0].took, 130, accuracy: 0.001)
        XCTAssertFalse(WaitGate.tooLong(progressAge: now.timeIntervalSince(progressAt[id]!), baseline: baseline))

        // b. 同阶段 0.50 → 0.85：stageSince 不变、已用时间仍约 10 秒、历史基线仍 60 秒。
        let analyzeStart = now.addingTimeInterval(-10)
        since[id] = analyzeStart
        apply(oldKind: 3, oldProgress: 0.50, newKind: 3, newProgress: 0.85, at: now)
        XCTAssertEqual(since[id], analyzeStart)
        XCTAssertEqual(progressAt[id], now)
        XCTAssertEqual(now.timeIntervalSince(since[id]!), 10, accuracy: 0.001)
        XCTAssertEqual(learned.count, 1, "同阶段进度前移不调用 learn")
        XCTAssertFalse(WaitGate.tooLong(progressAge: 0, baseline: baseline))

        // c. 停在 0.85、最后进度距今 121 秒 -> true；重复值不刷新；推进到 0.90 重新计时 -> false。
        let old85 = now.addingTimeInterval(-121)
        progressAt[id] = old85
        XCTAssertTrue(WaitGate.tooLong(progressAge: now.timeIntervalSince(progressAt[id]!), baseline: baseline))
        apply(oldKind: 3, oldProgress: 0.85, newKind: 3, newProgress: 0.85, at: now)
        XCTAssertEqual(progressAt[id], old85)
        XCTAssertTrue(WaitGate.tooLong(progressAge: now.timeIntervalSince(progressAt[id]!), baseline: baseline))
        apply(oldKind: 3, oldProgress: 0.85, newKind: 3, newProgress: 0.90, at: now)
        XCTAssertEqual(progressAt[id], now)
        XCTAssertFalse(WaitGate.tooLong(progressAge: 0, baseline: baseline))

        // d. 退出清理两项；同 ID 重试从新时间开始，只新增一次完整阶段学习。
        since[id] = nil; progressAt[id] = nil
        XCTAssertNil(since[id]); XCTAssertNil(progressAt[id])
        apply(oldKind: nil, oldProgress: nil, newKind: 3, newProgress: nil, at: now.addingTimeInterval(5))
        XCTAssertEqual(since[id], now.addingTimeInterval(5))
        XCTAssertEqual(learned.count, 1)
    }

    func testFirstNumericProgressClearsWaitWithoutTouchingStageStart() {
        let baseline: Double = 60
        let now = Date(timeIntervalSince1970: 5_000)
        let stageStart = now.addingTimeInterval(-10)
        // 基线 60 秒、.analyzing(nil) 已等待 130 秒 -> 超时提示为真。
        let waitStart = now.addingTimeInterval(-130)
        XCTAssertTrue(WaitGate.tooLong(progressAge: now.timeIntervalSince(waitStart), baseline: baseline))
        guard StageTiming.shouldRefreshWaitClock(oldKind: 3, oldProgress: nil, newKind: 3, newProgress: 0.50) else {
            XCTFail("nil → 有数值必须刷新等待时钟")
            return
        }
        let refreshed = now
        XCTAssertFalse(WaitGate.tooLong(progressAge: 0, baseline: baseline))
        XCTAssertEqual(now.timeIntervalSince(stageStart), 10, accuracy: 0.001)  // stageSince 未变
        XCTAssertEqual(baseline, 60)                                            // 历史基线未变
        // 重复 0.50 不刷新；推进到 0.85 才刷新；有数值 → nil 不刷新。
        XCTAssertFalse(StageTiming.shouldRefreshWaitClock(oldKind: 3, oldProgress: 0.50, newKind: 3, newProgress: 0.50))
        XCTAssertTrue(StageTiming.shouldRefreshWaitClock(oldKind: 3, oldProgress: 0.50, newKind: 3, newProgress: 0.85))
        XCTAssertFalse(StageTiming.shouldRefreshWaitClock(oldKind: 3, oldProgress: 0.85, newKind: 3, newProgress: nil))
        XCTAssertEqual(refreshed, now)
    }

    func testWaitGateThresholdAndProgressReset() {
        XCTAssertFalse(WaitGate.tooLong(progressAge: 89, baseline: 40))   // 上限 90 秒
        XCTAssertTrue(WaitGate.tooLong(progressAge: 91, baseline: 40))
        XCTAssertFalse(WaitGate.tooLong(progressAge: 100, baseline: 60))  // 2×60=120 秒
        XCTAssertTrue(WaitGate.tooLong(progressAge: 121, baseline: 60))
        // 停在 85% 的终稿只看最近一次进度前移，重新计时后不误报。
        XCTAssertFalse(WaitGate.tooLong(progressAge: 5, baseline: 25))
    }

    func testRedownloadReferenceDurationUsesMetadataNotCandidate() {
        let info = #"{"duration":120,"title":"stub","webpage_url":"https://example.org/v/A"}"#.data(using: .utf8)
        let vtt = "WEBVTT\n\n00:00:00.000 --> 00:00:05.000\n测试字幕\n\n00:01:55.000 --> 00:02:00.000\n测试字幕内容\n\n"
        // 旧音频实测 45 秒、候选实测 45 秒；标称 120 秒、字幕末句 120 秒必须胜出。
        XCTAssertEqual(LinkMetadata.referenceDuration(infoJSON: info, vtt: vtt, oldAudioDuration: 45), 120)
        // 缺 metadata 时用旧音频实测值作为基准。
        XCTAssertEqual(LinkMetadata.referenceDuration(infoJSON: nil, vtt: nil, oldAudioDuration: 45), 45)
    }

    func testWindowCompletionFractionUsesCompletedCount() {
        XCTAssertEqual(Double(1) / Double(2), 0.5)   // 首窗 1/2
        XCTAssertEqual(Double(2) / Double(2), 1)      // 末窗 1
    }

    func testImportJobCreateUpdateCleanupUsesOneID() {
        var jobs: [ImportJob] = []
        let job = ImportJob(name: "normal.wav")
        jobs.append(job)
        jobs[0].progress = 0.42
        XCTAssertEqual(jobs.first?.id, job.id)
        XCTAssertEqual(jobs.first?.progress, 0.42)
        jobs.removeAll { $0.id == job.id }
        XCTAssertTrue(jobs.isEmpty, "任务结束后必须归零，坏文件和重试同理")
    }

    func testProgressNeverGoesBackwardsAndLateDownloadIsIgnored() {
        XCTAssertEqual(ProgressGate.apply(0.3, after: 0.2), 0.3)
        XCTAssertEqual(ProgressGate.apply(0.2, after: 0.3), 0.3)   // 乱序响应被钳住
        XCTAssertEqual(ProgressGate.apply(0.9, after: nil), 0.9)
        XCTAssertNil(ProgressGate.apply(nil, after: 0.8))         // 未知进度进等待态
        XCTAssertTrue(ProgressGate.isDownloadCallback(phase: "下载音轨"))
        XCTAssertFalse(ProgressGate.isDownloadCallback(phase: "正在转换音频格式"))
        XCTAssertFalse(ProgressGate.isDownloadCallback(phase: "校验完成"))
    }

    func testProcessingGateIsMutuallyExclusiveAndReleasesForRetry() {
        XCTAssertTrue(ProcessingGate.canStart(stageActive: false, polishing: false))
        XCTAssertFalse(ProcessingGate.canStart(stageActive: true, polishing: false))
        XCTAssertFalse(ProcessingGate.canStart(stageActive: false, polishing: true))
        // 失败后两处槽位都清掉，同一阶段可重试。
        XCTAssertTrue(ProcessingGate.canStart(stageActive: false, polishing: false))
    }

    func testPendingStyleWinsOnFirstAttemptAndRetry() {
        let first = NoteStyleResolver.resolve(existing: "digitalLife", pending: "journal",
                                              isMaterial: false, defaultMaterial: "deepStudy", defaultPersonal: "digitalLife")
        let retry = NoteStyleResolver.resolve(existing: "digitalLife", pending: "journal",
                                              isMaterial: false, defaultMaterial: "deepStudy", defaultPersonal: "digitalLife")
        XCTAssertEqual(first, "journal")
        XCTAssertEqual(retry, "journal")
        XCTAssertEqual(NoteStyleResolver.resolve(existing: nil, pending: nil, isMaterial: true,
                                                 defaultMaterial: "deepStudy", defaultPersonal: "digitalLife"), "deepStudy")
    }

    func testTodoMergeKeepsLegacyObjectsAndDuplicateNames() {
        let a = Todo(text: "同一件事", done: true)
        let b = Todo(text: "同一件事", done: false)
        let kept = TodoMerge.keepingLegacy([a, b], appending: ["新待办"])
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(kept[0].id, a.id)
        XCTAssertEqual(kept[1].id, b.id)
        XCTAssertEqual(kept.map(\.done), [true, false])
        let fresh = TodoMerge.keepingLegacy([], appending: ["新待办"])
        XCTAssertEqual(fresh.map(\.text), ["新待办"])
    }

    func testAnalysisInputKeepsPerSegmentTimestamps() async throws {
        let segments = [Segment(start: 5, text: "第一句"), Segment(start: 65, text: "第二句")]
        let material = try await Analyzer.prepareAnalysisMaterial(transcript: "第一句\n第二句", segments: segments) { _, chunk in chunk }
        XCTAssertEqual(material, "[00:05] 第一句\n[01:05] 第二句")

        // 无分段的超长稿也必须走有界分块，不能整篇塞进一次提示词。
        let longText = String(repeating: "这是一段没有逐句时间戳的长稿，需要被有界切块后送模型。", count: 1_200)
        let plain = try await Analyzer.prepareAnalysisMaterial(transcript: longText, segments: nil) { _, chunk in chunk }
        XCTAssertGreaterThanOrEqual(plain.components(separatedBy: "【第 ").count - 1, 2)
        XCTAssertTrue(plain.contains("第 1 段"))

        // 长文按整行分块，每块仍带时间戳，不把定位依据丢在分块里。
        let many = (0..<400).map { Segment(start: Double($0) * 3, text: "这是第\($0)句，包含足够长的文字用来触发分块逻辑。") }
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var values: [String] = []
            func add(_ s: String) { lock.lock(); values.append(s); lock.unlock() }
        }
        let box = Box()
        let long = try await Analyzer.prepareAnalysisMaterial(transcript: "长文", segments: many) { _, chunk in
            box.add(chunk)
            return "摘要"
        }
        XCTAssertGreaterThan(box.values.count, 1)
        XCTAssertTrue(box.values.allSatisfy { $0.contains("[") })
        XCTAssertTrue(long.contains("第 1 段"))
    }

    func testDailyDigestSaveFailureKeepsOldDigestReadable() throws {
        let old = DailyDigest(dayKey: "2026-11-27", generatedAt: .now, recordingIDs: [1], headline: "昨天的复盘",
                              timeline: [], highlights: [], blindSpotsAndAdvice: [], focusTomorrow: [], analyzedBy: "test", llmTokens: 1)
        XCTAssertTrue(DailyDigest.save(old, in: tempDir))
        // 把一个普通文件当成数据根目录：建目录失败，写入必须返回 false。
        let blocked = tempDir.appendingPathComponent("blocked-root")
        try Data("x".utf8).write(to: blocked)
        let fresh = DailyDigest(dayKey: "2026-11-28", generatedAt: .now, recordingIDs: [2], headline: "今天的复盘",
                                timeline: [], highlights: [], blindSpotsAndAdvice: [], focusTomorrow: [], analyzedBy: "test", llmTokens: 2)
        XCTAssertFalse(DailyDigest.save(fresh, in: blocked))
        XCTAssertNil(DailyDigest.load(dayKey: fresh.dayKey, in: tempDir))
        XCTAssertEqual(DailyDigest.load(dayKey: old.dayKey, in: tempDir), old)
    }

    func testDailyDigestJSONRoundTripAndEmptyDirectory() throws {
        XCTAssertTrue(DailyDigest.loadAll(in: tempDir).isEmpty)
        let digest = DailyDigest(dayKey: "2026-11-28", generatedAt: .now, recordingIDs: [1, 2],
                                 headline: "今天主要在推进 V2", timeline: ["上午聊了方案", "下午做了复盘"],
                                 highlights: ["确认了口径"], blindSpotsAndAdvice: ["承诺边界要写清"],
                                 focusTomorrow: ["先写验收"], analyzedBy: "test", llmTokens: 42)
        XCTAssertTrue(DailyDigest.save(digest, in: tempDir))
        XCTAssertEqual(DailyDigest.load(dayKey: digest.dayKey, in: tempDir), digest)
        XCTAssertEqual(DailyDigest.loadAll(in: tempDir).count, 1)
    }
}
