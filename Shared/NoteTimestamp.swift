import Foundation

/// 从金句里提取 `[MM:SS]` / `[HH:MM:SS]` 时间戳，供点击直达音频位置。
nonisolated enum NoteTimestamp {
    public struct Mark: Equatable, Sendable {
        public var range: Range<Int>          // 以 Character 下标计，方便 SwiftUI 分片
        public var seconds: Double
        public var text: String
    }

    /// 用 Character 数组扫描，避免 Swift String.Index 跨平台传递。
    static func marks(in text: String) -> [Mark] {
        let chars = Array(text)
        var out: [Mark] = []
        var i = 0
        while i < chars.count {
            guard chars[i] == "[", i + 1 < chars.count, chars[i + 1].isNumber else { i += 1; continue }
            var j = i + 1
            var parts: [String] = []
            var current = ""
            while j < chars.count, chars[j] != "]" {
                if chars[j] == ":" {
                    parts.append(current); current = ""
                } else if chars[j].isNumber {
                    current.append(chars[j])
                } else {
                    break
                }
                j += 1
            }
            if j < chars.count, chars[j] == "]", !current.isEmpty {
                parts.append(current)
                let numbers = parts.compactMap { Int($0) }
                if (parts.count == 2 || parts.count == 3), numbers.count == parts.count {
                    let seconds = numbers.reduce(0) { $0 * 60 + Double($1) }
                    out.append(Mark(range: i..<(j + 1), seconds: seconds, text: String(chars[i...j])))
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
        return out
    }

    static func first(_ text: String) -> Double? { marks(in: text).first?.seconds }
}
