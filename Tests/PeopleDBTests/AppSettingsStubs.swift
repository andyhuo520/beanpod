import Foundation

/// 测试目标只编译 Analyzer/Domain 等纯逻辑源码，这里给出笔记风格枚举的最小替身，
/// 让 Analyzer.parse 能按真实 API 签名被单测；App 中的完整定义见 Shared/Settings.swift。
nonisolated struct Study: Codable, Equatable {}
nonisolated struct Translation: Codable, Equatable {
    var language = ""
    var style = ""
    var lines: [String] = []
}

final class AppSettings {
    enum Appearance: String, CaseIterable { case system, light, dark }
    enum TodoExtractMode: String, CaseIterable { case off, explicitOnly, on }
    enum MaterialNoteStyle: String, CaseIterable { case deepStudy, teardown, brief, custom }
    enum PersonalNoteStyle: String, CaseIterable { case digitalLife, workMeeting, journal, custom }
}
