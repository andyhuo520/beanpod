import Foundation
import XCTest
import BeanKit

final class PolishReplyTests: XCTestCase {
    private let config = LLMConfig(baseURL: "http://127.0.0.1", model: "fixture", key: "")
    private let usage = LLMTokenUsage(promptTokens: 10, completionTokens: 5, estimated: false)

    func testMultibatchUsesDistinctStableIDsAndReordersReplies() throws {
        let batches = Analyzer.polishBatches(Array(repeating: "same text", count: 36), size: 12)
        XCTAssertEqual(batches.count, 3)
        XCTAssertEqual(batches.flatMap { $0.map(\.id) }, Array(1...36))
        for batch in batches {
            let lines = batch.reversed().map { Analyzer.PolishLine(id: $0.id, text: "edited \($0.id)") }
            let response = String(decoding: try JSONEncoder().encode(["lines": lines]), as: UTF8.self)
            XCTAssertEqual(try Analyzer.decodePolishReply(response, batch: batch), batch.map { "edited \($0.id)" })
        }
    }

    func testMissingDuplicateAndForeignIDsAreRejected() throws {
        let batch = try XCTUnwrap(Analyzer.polishBatches(["first", "second"], size: 12).first)
        for response in [
            #"{"lines":[{"id":1,"text":"one"}]}"#,
            #"{"lines":[{"id":1,"text":"one"},{"id":1,"text":"two"}]}"#,
            #"{"lines":[{"id":1,"text":"one"},{"id":3,"text":"two"}]}"#,
            #"{"lines":[{"id":1,"text":""},{"id":2,"text":"two"}]}"#,
        ] {
            XCTAssertThrowsError(try Analyzer.decodePolishReply(response, batch: batch))
        }
    }

    func testMalformedBatchRetriesSmallerOnceWithOriginalIDs() async throws {
        let batch = try XCTUnwrap(Analyzer.polishBatches(["a", "b", "c", "d"], size: 12).first)
        var requests: [[Int]] = []
        let result = try await Analyzer.polishBatch(batch) { lines in
            requests.append(lines.map(\.id))
            let encoded = try JSONEncoder().encode(["lines": lines.count > 2 ? [] : lines])
            return LLMChatResult(content: String(decoding: encoded, as: UTF8.self), usage: usage, config: config)
        }
        XCTAssertEqual(requests, [[1, 2, 3, 4], [1, 2], [3, 4]])
        XCTAssertEqual(result.lines, ["a", "b", "c", "d"])
        XCTAssertEqual(result.usage.totalTokens, 45)
    }

    func testBadSubBatchIsNotRetriedAgainAndCanBeRetriedByCaller() async throws {
        let batch = try XCTUnwrap(Analyzer.polishBatches(["a", "b", "c", "d"], size: 12).first)
        var requests: [[Int]] = []
        do {
            _ = try await Analyzer.polishBatch(batch) { lines in
                requests.append(lines.map(\.id))
                return LLMChatResult(content: #"{"lines":[]}"#, usage: usage, config: config)
            }
            XCTFail("Invalid reply must not yield cleaned text")
        } catch AnalyzerError.badReply {
            XCTAssertEqual(requests, [[1, 2, 3, 4], [1, 2]])
        }
        let retry = try await Analyzer.polishBatch(batch) { lines in
            let encoded = try JSONEncoder().encode(["lines": lines])
            return LLMChatResult(content: String(decoding: encoded, as: UTF8.self), usage: usage, config: config)
        }
        XCTAssertEqual(retry.lines, batch.map(\.text))
    }
}
