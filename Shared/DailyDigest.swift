import Foundation

/// 今日数字人生复盘：独立存于 `<dataRoot>/Digests/<yyyy-MM-dd>.json`，不膨胀 library.json。
nonisolated struct DailyDigest: Codable, Equatable, Identifiable, Sendable {
    var dayKey: String
    var generatedAt: Date
    var recordingIDs: [UInt32]
    var headline: String
    var timeline: [String]
    var highlights: [String]
    var blindSpotsAndAdvice: [String]
    var focusTomorrow: [String]
    var analyzedBy: String
    var llmTokens: Int

    var id: String { dayKey }

    static func key(for date: Date = .now) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func folder(in dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent("Digests", isDirectory: true)
    }

    private static func file(_ dayKey: String, in dataRoot: URL) -> URL {
        folder(in: dataRoot).appendingPathComponent("\(dayKey).json")
    }

    static func load(dayKey: String, in dataRoot: URL) -> DailyDigest? {
        guard let data = try? Data(contentsOf: file(dayKey, in: dataRoot)),
              let digest = try? JSONDecoder().decode(DailyDigest.self, from: data) else { return nil }
        return digest
    }

    static func loadAll(in dataRoot: URL) -> [String: DailyDigest] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(in: dataRoot),
                                                                   includingPropertiesForKeys: nil)) ?? []
        var out: [String: DailyDigest] = [:]
        for url in files where url.pathExtension.lowercased() == "json" {
            guard let data = try? Data(contentsOf: url),
                  let digest = try? JSONDecoder().decode(DailyDigest.self, from: data) else { continue }
            out[digest.dayKey] = digest
        }
        return out
    }

    @discardableResult
    static func save(_ digest: DailyDigest, in dataRoot: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder(in: dataRoot), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(digest)
            try data.write(to: file(digest.dayKey, in: dataRoot), options: .atomic)
            return true
        } catch { return false }
    }

    /// 从模型 JSON 里解析复盘。字段缺失按空数组处理，避免一次坏回复丢掉整天记录。
    static func parse(_ reply: String, dayKey: String, recordingIDs: [UInt32],
                      source: String, tokens: Int) throws -> DailyDigest {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"),
              let obj = try? JSONSerialization.jsonObject(with: Data(reply[start...end].utf8)) as? [String: Any] else {
            throw AnalyzerError.badReply(String(localized: "不是 JSON"))
        }
        func strings(_ key: String) -> [String] {
            (obj[key] as? [Any] ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        let headline = (obj["headline"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !headline.isEmpty else { throw AnalyzerError.badReply(String(localized: "没有今日总结")) }
        return DailyDigest(dayKey: dayKey, generatedAt: .now, recordingIDs: recordingIDs, headline: headline,
                           timeline: strings("timeline"), highlights: strings("highlights"),
                           blindSpotsAndAdvice: strings("blindSpotsAndAdvice"), focusTomorrow: strings("focusTomorrow"),
                           analyzedBy: source, llmTokens: tokens)
    }
}
