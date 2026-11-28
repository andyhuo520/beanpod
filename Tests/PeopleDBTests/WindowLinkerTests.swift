import Foundation
import XCTest

/// 验证长音频分窗的跨窗时间偏移与关联：声纹提取用窗内相对时间，WindowLinker 用绝对时间。
final class WindowLinkerTests: XCTestCase {
    func testWindowTurnsUseAbsoluteTimeAndLinkSameSpeakerAcrossWindows() {
        let windowSeconds = 300.0
        let first = WindowLinker.Turn(start: 10, end: 20, speaker: 0)
        let second = WindowLinker.Turn(start: 10, end: 20, speaker: 0)
        let absoluteFirst = WindowLinker.absoluteTurns([first], windowStart: 0)
        let absoluteSecond = WindowLinker.absoluteTurns([second], windowStart: windowSeconds)
        XCTAssertEqual(absoluteFirst, [WindowLinker.Turn(start: 10, end: 20, speaker: 0)])
        XCTAssertEqual(absoluteSecond, [WindowLinker.Turn(start: 310, end: 320, speaker: 0)])

        // 声纹提取拿到的始终是 0-based 窗内分段，第二窗的偏移不会让它越界。
        XCTAssertLessThan(first.start, windowSeconds)
        XCTAssertLessThan(second.start, windowSeconds)

        let vector: [Float] = [1, 0, 0]
        let linked = WindowLinker.merge([
            .init(turns: absoluteFirst, centroids: [0: vector], keepFrom: 0, cutAt: windowSeconds),
            .init(turns: absoluteSecond, centroids: [0: vector], keepFrom: windowSeconds - 15),
        ], cosine: SpeakerMatcher.cosine)
        XCTAssertEqual(linked.count, 2)
        XCTAssertTrue(linked.allSatisfy { $0.speaker == 0 })
        XCTAssertEqual(linked[0].start, 10)
        XCTAssertEqual(linked[1].start, 310)
    }
}
