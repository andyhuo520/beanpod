import Foundation

// MARK: - 新声音的候选卡（纯值，分人结束后等场景确定再决定建不建卡）

nonisolated struct StrangerCandidate: Sendable {
    /// 一段干净的单人发言：自带起止时间和这段自己的声纹向量，建卡后直接当代表样本。
    struct Clip: Sendable, Equatable {
        var startMs: Int
        var endMs: Int
        var vector: [Float]
        var seconds: Double { Double(max(0, endMs - startMs)) / 1000 }
    }

    var localSpeaker: Int
    /// 清晰发言总时长（够不够建卡看这个）。
    var seconds: Double
    /// 代表原声：最长的至多 3 段，按时长降序。每段是一句连续的话，不是从第一次开口到最后一次的整段。
    var clips: [Clip]
    var channel: VoiceChannel

    /// 最长的一段：写「建议确认」时给它留回听入口。
    var longestClip: Clip? { clips.first }
}

nonisolated enum StrangerClips {
    static let maxCount = 3

    /// 代表原声的候选：必须带可懂度与声学质量，0 字噪声段不得入选。
    struct Candidate: Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var vector: [Float]
        var effectiveChars: Int
        var quality: Double
        var charRate: Double { Double(effectiveChars) / max(1, end - start) }
        var isIntelligible: Bool { effectiveChars >= 4 }
    }

    /// Candidates have already passed the acoustic gate. Count only intelligible
    /// time and only once where two windows cover the same audio.
    static func eligibleSeconds(_ items: [Candidate]) -> TimeInterval {
        let candidates = items.filter(\.isIntelligible).sorted { $0.start < $1.start }
        var coveredUntil: TimeInterval = 0
        var duration: TimeInterval = 0
        for clip in candidates {
            duration += max(0, clip.end - max(clip.start, coveredUntil))
            coveredUntil = max(coveredUntil, clip.end)
        }
        return duration
    }

    /// 精选：先挑「≥4 字 + 字速≥1.5 + 4–12 秒 + 高质量」的前 3 段；不足则从其余 ≥4 字段按质量补齐。
    /// 0 字噪声段永不入选。
    static func representative(_ items: [Candidate], limit: Int = maxCount) -> [StrangerCandidate.Clip] {
        func ideal(_ c: Candidate) -> Bool {
            c.isIntelligible && c.charRate >= 1.5 && c.end - c.start >= 4 && c.end - c.start <= 12
        }
        func byQuality(_ a: Candidate, _ b: Candidate) -> Bool {
            if a.quality != b.quality { return a.quality > b.quality }
            return (a.end - a.start) > (b.end - b.start)
        }
        let first = items.filter(ideal).sorted(by: byQuality)
        let fill = items.filter { $0.isIntelligible && !ideal($0) }.sorted(by: byQuality)
        return Array((first + fill).prefix(max(limit, 0)))
            .map { StrangerCandidate.Clip(startMs: Int($0.start * 1000), endMs: Int($0.end * 1000), vector: $0.vector) }
    }

    /// 旧调用方（只有时间与向量）：按历史口径取最长几段，保持既有行为不变。
    static func representative(_ items: [(start: TimeInterval, end: TimeInterval, vector: [Float])], limit: Int = maxCount) -> [StrangerCandidate.Clip] {
        items.map { StrangerCandidate.Clip(startMs: Int($0.start * 1000), endMs: Int($0.end * 1000), vector: $0.vector) }
            .filter { $0.seconds > 0 }
            .sorted { $0.seconds > $1.seconds || ($0.seconds == $1.seconds && $0.startMs < $1.startMs) }
            .prefix(max(limit, 0))
            .map { $0 }
    }
}

// MARK: - ASR 可懂度回筛

nonisolated enum SpeechIntelligibility {
    private static let fillers: Set<Character> = ["啊", "嗯", "呃", "哦", "唉", "哎", "嘿", "噢", "额", "哈", "呵"]

    /// 去掉标点、空白、单字语气词，以及同一字连读三次以上的幻觉，只留有效字词。
    static func effectiveText(_ text: String) -> String {
        let cleaned = text.filter { !$0.isPunctuation && !$0.isWhitespace && !fillers.contains($0) }
        var out: [Character] = []
        var last: Character?
        var run = 0
        for c in cleaned {
            if c == last { run += 1 } else { last = c; run = 1 }
            if run <= 2 { out.append(c) }
        }
        return String(out)
    }

    static func effectiveCharCount(_ text: String) -> Int { effectiveText(text).count }

    struct Stats: Sendable {
        var effectiveSeconds: Double = 0
        var totalSeconds: Double = 0
        var effectiveChars: Int = 0
        /// 建卡门槛：有效转写 ≥30 秒、有效占比 ≥0.35、整体有效字速 ≥1.8 字/秒。
        var qualifies: Bool {
            effectiveSeconds >= 30 && effectiveSeconds / max(totalSeconds, 1e-3) >= 0.35
                && Double(effectiveChars) / max(effectiveSeconds, 1e-3) >= 1.8
        }
    }
}

// MARK: - 人物交互的纯决策（可单测）

nonisolated enum PersonInteractionRules {
    enum RenameAction: Equatable { case writePerson, myVoiceHint, localOnly }

    /// 文字稿改名：绑定「我」不改名；pending/confirmed 写回人物库；未绑定只改本条标签。
    static func renameAction(status: PersonStatus?, isMe: Bool, hasPerson: Bool) -> RenameAction {
        guard hasPerson, let status else { return .localOnly }
        if isMe { return .myVoiceHint }
        switch status {
        case .pending, .confirmed: return .writePerson
        case .ignored: return .localOnly
        }
    }

    enum ClaimAction: Equatable { case mergeInto(UUID), createMeThenMerge, unavailable }

    static func claimAction(meID: UUID?, dbReady: Bool, isPending: Bool) -> ClaimAction {
        guard dbReady, isPending else { return .unavailable }
        if let meID { return .mergeInto(meID) }
        return .createMeThenMerge
    }
}

// MARK: - 分窗与阶段计时的公共计算入口

nonisolated enum WindowProgress {
    /// 两个循环分支都在 `index += 1` 之后调用这里，completed 已经是已完成窗数。
    static func fraction(completed: Int, total: Int) -> Double {
        guard total > 0 else { return 1 }
        return min(1, max(0, Double(completed) / Double(total)))
    }
}

nonisolated enum StageTiming {
    /// 首次设阶段或阶段 kind 改变：重建阶段开始时间，并对上一阶段做一次完整耗时学习。
    static func isNewStage(oldKind: Int?, newKind: Int) -> Bool {
        oldKind == nil || oldKind != newKind
    }

    /// 等待时钟：新阶段必须初始化；同阶段只有百分比真正前进才刷新，重复/倒退不刷新。
    static func shouldRefreshWaitClock(oldKind: Int?, oldProgress: Double?, newKind: Int, newProgress: Double?) -> Bool {
        if isNewStage(oldKind: oldKind, newKind: newKind) { return true }
        // 有数值 → nil 不刷新；nil → 有数值（首个百分比）必须刷新等待时钟。
        guard let newProgress else { return false }
        guard let oldProgress else { return true }
        return newProgress > oldProgress
    }
}

// MARK: - 无分析模型时的场景兜底

nonisolated enum FallbackSceneRule {
    /// 判不出场景的短录音默认当「灵感」（一个人自言自语）。
    /// 但分人已经听出两个以上的人在说话，就不是自言自语，保持「其他」，不然多人短对话建不了卡。
    static func looksLikeMemo(duration: TimeInterval, localSpeakers: Int) -> Bool {
        duration < 90 && localSpeakers < 2
    }
}

// MARK: - 「听一段」的记账

/// 就地试听一段原声时的状态：正在听哪一段、听到哪里停。界面读 `activeSpan` 决定这一行显示「听」还是「停」。
nonisolated struct SpanPlayback: Equatable, Sendable {
    /// 正在听的那一段；没在听就是 nil。
    private(set) var activeSpan: ClosedRange<TimeInterval>?
    /// 「这句再听」：播到这里自己停。
    private(set) var stopAt: TimeInterval?

    /// 开始听一段。循环听没有停点（到句尾由循环逻辑跳回句首）。
    /// 录音结尾留一点余量，不然 100ms 一次的检查容易错过、播放器先自己停了。
    mutating func begin(_ span: ClosedRange<TimeInterval>, loop: Bool, duration: TimeInterval) {
        let end = max(span.lowerBound + 0.3, min(span.upperBound, duration - 0.15))
        activeSpan = span.lowerBound...end
        stopAt = loop ? nil : end
    }

    /// 播放头跳到了正在听的这一段之外：这段算听完了，停点也一起作废。
    /// 首尾各留 0.25 秒容差：AVAudioPlayer 的 currentTime 会因帧对齐略小于句首，别在第一帧就误清。
    mutating func leaveIfOutside(at time: TimeInterval) {
        if let s = activeSpan, time < s.lowerBound - 0.25 || time > s.upperBound + 0.25 { clear() }
    }

    mutating func clear() {
        activeSpan = nil
        stopAt = nil
    }
}
