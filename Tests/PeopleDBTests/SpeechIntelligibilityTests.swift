import Foundation
import XCTest

final class SpeechIntelligibilityTests: XCTestCase {
    func testEffectiveTextStripsPunctuationFillersAndHallucinationRuns() {
        let text = "啊，嗯呃呃呃这这个是真的！……哈哈呵"
        XCTAssertEqual(SpeechIntelligibility.effectiveText(text), "这这个是真的")
        XCTAssertEqual(SpeechIntelligibility.effectiveCharCount("啊嗯呃哦"), 0)
    }

    func testStatsRequireDurationRatioAndCharRate() {
        var good = SpeechIntelligibility.Stats(effectiveSeconds: 40, totalSeconds: 100, effectiveChars: 100)
        XCTAssertTrue(good.qualifies)
        // 0 字噪声段：有效时长和字速都为 0，不建卡。
        let zero = SpeechIntelligibility.Stats(effectiveSeconds: 0, totalSeconds: 120, effectiveChars: 0)
        XCTAssertFalse(zero.qualifies)
        // 有效占比不足。
        let sparse = SpeechIntelligibility.Stats(effectiveSeconds: 30, totalSeconds: 120, effectiveChars: 80)
        XCTAssertFalse(sparse.qualifies)
        // 字速不足。
        let slow = SpeechIntelligibility.Stats(effectiveSeconds: 40, totalSeconds: 90, effectiveChars: 40)
        XCTAssertFalse(slow.qualifies)
        good.effectiveChars = 30
        XCTAssertFalse(good.qualifies)
    }

    func testRepresentativeNeverPicksZeroCharClips() {
        let vector: [Float] = [1, 0, 0]
        let items: [StrangerClips.Candidate] = [
            .init(start: 0, end: 30, vector: vector, effectiveChars: 0, quality: 1),
            .init(start: 40, end: 48, vector: vector, effectiveChars: 12, quality: 0.9),
            .init(start: 60, end: 64, vector: vector, effectiveChars: 8, quality: 0.7),
        ]
        let picked = StrangerClips.representative(items)
        XCTAssertEqual(picked.count, 2)
        XCTAssertEqual(picked[0].startMs, 40_000)   // 质量分高的优先
        XCTAssertTrue(picked.allSatisfy { $0.seconds >= 4 })
        XCTAssertTrue(StrangerClips.representative([items[0]]).isEmpty)

        // 不足 3 段时从其余 ≥4 字的片段按质量补齐，仍不碰 0 字段。
        let filled = StrangerClips.representative([
            .init(start: 0, end: 20, vector: vector, effectiveChars: 20, quality: 0.5),   // 字速低
            .init(start: 30, end: 38, vector: vector, effectiveChars: 20, quality: 0.8),   // 理想
            .init(start: 50, end: 80, vector: vector, effectiveChars: 0, quality: 1.0),    // 噪声
        ])
        XCTAssertEqual(filled.count, 2)
        XCTAssertEqual(filled.map(\.startMs), [30_000, 0])
    }

    func testEligibleDurationDoesNotBorrowUnintelligibleOrOverlappingTime() {
        let clips: [StrangerClips.Candidate] = [
            .init(start: 19, end: 34, vector: [1], effectiveChars: 15, quality: 1),
            .init(start: 5, end: 18, vector: [1], effectiveChars: 17, quality: 1),
            .init(start: 8, end: 17, vector: [1], effectiveChars: 8, quality: 1),
            .init(start: 45, end: 105, vector: [1], effectiveChars: 0, quality: 1),
        ]
        XCTAssertEqual(StrangerClips.eligibleSeconds(clips), 28)
        let additional = StrangerClips.Candidate(start: 33, end: 36, vector: [1], effectiveChars: 8, quality: 1)
        XCTAssertEqual(StrangerClips.eligibleSeconds(clips + [additional]), 30)
    }
}
