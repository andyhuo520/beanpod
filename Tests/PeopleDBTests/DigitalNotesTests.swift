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
