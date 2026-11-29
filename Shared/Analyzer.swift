import BeanKit
import Foundation

nonisolated struct Analysis: Sendable {
    var scene: Scene
    var title: String
    var summary: String
    var sections: [NoteSection]
    var todos: [String]
    var tags: [String]
    var people: [String]
    var source: String
}

nonisolated struct LLMChatResult: Sendable {
    var content: String
    var usage: LLMTokenUsage
    var config: LLMConfig
}

nonisolated struct DetailedAnalysis: Sendable {
    var analysis: Analysis
    var usage: LLMTokenUsage
    var config: LLMConfig
}

nonisolated enum AnalyzerError: LocalizedError {
    case notConfigured, http(Int, String), badReply(String), unreachable(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: String(localized: "还没有设置分析模型。")
        case .http(let code, let body): String(localized: "分析模型返回错误 \(code)：\(String(body.prefix(200)))")
        case .badReply(let why): String(localized: "分析模型的回答看不懂：\(why)")
        case .unreachable(let why): String(localized: "连不上分析模型：\(why)")
        }
    }
}

nonisolated struct LLMConfig: Sendable {
    var baseURL: String
    var model: String
    var key: String
    /// 豆仓自己起的本机模型。
    var builtIn = false

    var providerHost: String {
        builtIn ? "127.0.0.1" : LLMRouteEndpoint(baseURL: baseURL, model: model, key: key).providerHost
    }
}

/// 把文字稿整理成：场景、标题、摘要、分栏要点、待办、标签、人物。
nonisolated enum Analyzer {
    // MARK: 调模型

    static func chat(_ config: LLMConfig, system: String, user: String, json: Bool) async throws -> String {
        try await chatDetailed(config, system: system, user: user, json: json).content
    }

    static func chatDetailed(_ config: LLMConfig, system: String, user: String, json: Bool) async throws -> LLMChatResult {
        guard let url = URL(string: config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) + "/chat/completions") else {
            throw AnalyzerError.notConfigured
        }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.key.isEmpty { request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization") }
        var body: [String: Any] = [
            "model": config.model,
            "temperature": 0.2,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
        ]
        if json { body["response_format"] = ["type": "json_object"] }
        if config.builtIn { body["chat_template_kwargs"] = ["enable_thinking": false]; body["model"] = "local" }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw AnalyzerError.unreachable(error.localizedDescription) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw AnalyzerError.http(code, String(decoding: data, as: UTF8.self)) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AnalyzerError.badReply(String(localized: "没有 choices"))
        }
        let cleaned = stripThinking(content)
        let usage = LLMTokenUsage.parse(
            responseJSONData: data,
            promptText: system + "\n" + user,
            completionText: cleaned
        )
        return LLMChatResult(content: cleaned, usage: usage, config: config)
    }

    /// 有些模型会把思考过程包在 <think> 里一起吐出来，去掉。
    static func stripThinking(_ text: String) -> String {
        var s = text
        while let a = s.range(of: "<think>"), let b = s.range(of: "</think>", range: a.upperBound..<s.endIndex) {
            s.removeSubrange(a.lowerBound..<b.upperBound)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func listModels(baseURL: String, key: String) async -> [String] {
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) + "/models") else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 6)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }.sorted()
    }

    // MARK: 整理

    static func summarizeChunk(index: Int, chunk: String, config: LLMConfig,
                               isMaterial: Bool = false,
                               todoMode: AppSettings.TodoExtractMode = .off) async throws -> LLMChatResult {
        let todoRule = (isMaterial || todoMode == .off)
            ? "不要提取任何待办。"
            : todoMode == .explicitOnly ? "只记录说话人明确口头答应别人、带动作对象的承诺，不推测待办。" : "列出这一段里明确提到的待办。"
        let focus = isMaterial
            ? "保留时间戳线索 [MM:SS]、关键数据、人名和双方沟通态度，供后续提炼金句与知识框架。"
            : "保留事实、观点、数字、人名、双方沟通态度和时间戳线索。"
        return try await chatDetailed(config,
            system: "你在帮人整理一段长录音的文字稿。这是其中第 \(index + 1) 段。用\(NotesLanguage.promptName)列出这一段里的事实、观点、数字、人名和约定，每条一行，不要评论，不要编造。\(focus)\(todoRule)",
            user: chunk, json: false)
    }

    private static func stamp(_ start: TimeInterval) -> String {
        let total = Int(max(0, start))
        return String(format: "[%02d:%02d]", total / 60, total % 60)
    }

    /// 把带逐句时间戳的文字稿喂给模型：每句前保留 `[MM:SS]`，长文分块也按行切，定位依据不丢。
    static func prepareAnalysisMaterial(
        transcript: String,
        segments: [Segment]? = nil,
        cloud: Bool = false,
        summarizeWith: @Sendable @escaping (Int, String) async throws -> String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        let lines: [String]
        if let segments, !segments.isEmpty {
            lines = segments.map { stamp($0.start) + " " + $0.text }
        } else if transcript.count <= 9000 {
            return transcript
        } else {
            // 没有分段时间戳的长稿：沿用有界分块，不把整篇一次性塞进提示词。
            lines = split(transcript, size: 6_000)
        }
        let stamped = lines.joined(separator: "\n")
        if stamped.count <= 9000 { return stamped }

        // 按整行切块，绝不把一句的时间戳和正文拆散。
        var chunks: [String] = []
        var current = ""
        for line in lines {
            if !current.isEmpty, current.count + line.count + 1 > 6_000 {
                chunks.append(current)
                current = line
            } else {
                current += (current.isEmpty ? "" : "\n") + line
            }
        }
        if !current.isEmpty { chunks.append(current) }
        guard chunks.count > 1 else { return chunks.first ?? stamped }

        if cloud {
            var notes = [String](repeating: "", count: chunks.count)
            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                var iterator = chunks.enumerated().makeIterator()
                for _ in 0..<min(3, chunks.count) {
                    guard let (i, chunk) = iterator.next() else { break }
                    group.addTask { (i, try await summarizeWith(i, chunk)) }
                }
                var done = 0
                for try await (i, note) in group {
                    notes[i] = "【第 \(i + 1) 段】\n" + note
                    done += 1
                    onProgress?(Double(done) / Double(chunks.count))
                    if let (j, chunk) = iterator.next() { group.addTask { (j, try await summarizeWith(j, chunk)) } }
                }
            }
            return notes.joined(separator: "\n\n")
        }
        // 本机 llama-server 是 -np 1：并发只会排队，保持严格串行。
        var notes: [String] = []
        for (i, chunk) in chunks.enumerated() {
            let note = try await summarizeWith(i, chunk)
            notes.append("【第 \(i + 1) 段】\n" + note)
            onProgress?(Double(i + 1) / Double(chunks.count))
        }
        return notes.joined(separator: "\n\n")
    }

    static func synthesizeDetailed(
        material: String,
        duration: TimeInterval,
        profession: Profession,
        fixedScene: Scene?,
        config: LLMConfig,
        isMaterial: Bool = false,
        personalStyle: AppSettings.PersonalNoteStyle = .digitalLife,
        materialStyle: AppSettings.MaterialNoteStyle = .deepStudy,
        todoMode: AppSettings.TodoExtractMode = .off,
        customPrompt: String? = nil
    ) async throws -> DetailedAnalysis {
        let sceneGuide = Scene.allCases.map { "- \($0.rawValue)（\($0.promptName)）：\($0.definition)。栏目：\($0.headings.joined(separator: "、"))" }
            .joined(separator: "\n")
        let sceneRule = fixedScene.map { "场景已经确定是 \($0.rawValue)，不要改。" }
            ?? "先判断场景，从下面的英文代号里选一个。"

        let style: String
        if let customPrompt, !customPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            style = "严格按用户的自定义要求整理：\n\(customPrompt)"
        } else if isMaterial {
            switch materialStyle {
            case .deepStudy:
                style = """
                轨道 A · 深度知识笔记：summary 写 1–3 句核心观点（Thesis），直接讲清中心论点与适用结论；
                sections 按内容实际逻辑自适应生成 2–4 个贴切主题栏目（如「底层模型与架构」「关键数据与对比实验」「实操路径」），kind 一律 "fact"，每条带事实依据；
                另出一栏 kind "quote" 的原话金句（3–6 句，尽量带 [MM:SS] 或 [HH:MM:SS] 时间戳）；
                另出一栏 kind "advice" 的「AI 延伸思考与局限」，标明 AI 视角：隐含前提、适用边界、反方观点、1–2 条可迁移启发。
                """
            case .teardown:
                style = """
                轨道 A · 内容结构拆解：summary 一句话说清内容；sections 自适应栏目拆解钩子、节奏、金句（kind "quote"）、可借用写法（kind "advice"），
                金句尽量带时间戳；不写待办。
                """
            case .brief:
                style = """
                轨道 A · 极简速览：summary 一句话结论；sections 只出一栏 kind "fact"，列 3–5 条核心要点；金句与建议没有就省略。
                """
            case .custom:
                style = "轨道 A · 外部素材笔记：只输出结论、事实要点和带时间戳的金句，不写待办。"
            }
        } else {
            switch personalStyle {
            case .digitalLife:
                style = """
                轨道 B · 数字人生复盘，严格分两层，绝不混写：
                第一层「事实沉淀」：summary 写 2–4 句核心脉络（与谁、为什么事、形成什么关键结果），1–3 个自适应栏目 kind "fact"，100% 忠于原话，禁止脑补；
                第二层「复盘与 AI 视角」：kind "reflection" 写亮点与认知沉淀，kind "advice" 写盲区提醒与 1–2 条具体可执行的改善动作。
                信息不足或只是短闲聊时，reflection/advice 宁可留空，禁止强行说教。
                """
            case .workMeeting:
                style = "轨道 B · 精简工作纪要：按场景栏目提取结论、事项与责任人，事实优先，不写 AI 评论。"
            case .journal:
                style = "轨道 B · 个人日记与思路整理：summary 写今天发生了什么与自己的感受，sections 用自适应栏目 kind \"fact\" 记录思路与决定；不评价、不建议。"
            case .custom:
                style = "轨道 B · 个人笔记：忠于原话，事实与评价分开，不写待办。"
            }
        }
        let todoRule = (isMaterial || todoMode == .off)
            ? "\"todos\" 必须固定输出空数组 []。"
            : todoMode == .explicitOnly
                ? "只在说话人明确口头答应别人且带动作对象时写 todos，不推测。"
                : "把明确要做的事写进 todos，写清谁、做什么、什么时候。"

        let system = """
        你是录音整理助手。使用者的职业是「\(profession.promptName)」，\(profession.promptFocus)

        \(sceneRule)
        场景代号参考：\(sceneGuide)

        \(style)

        只输出一个 JSON 对象，不要任何别的文字：
        {
          "scene": "场景的英文代号",
          "title": "\(NotesLanguage.isEnglish ? "一句话英文标题，不超过 10 个单词" : "一句话标题，不超过 18 个字")",
          "summary": "核心观点或核心脉络，先说结论",
          "sections": [{"heading": "贴切的自适应栏目名", "kind": "fact 或 quote 或 reflection 或 advice", "items": ["这一栏下的要点，每条一句完整的话"]}],
          "todos": [],
          "tags": ["2 到 5 个主题标签，名词，不带 #"],
          "people": ["出现的人名或称呼；没有就给空数组"]
        }

        要求：
        - sections 的 heading 按真实内容命名，不要硬套固定栏目；某一栏没有内容就不输出。
        - 事实与 AI 视角必须分开：kind "fact"/"quote" 只写原话事实，"reflection"/"advice" 才是 AI 观察。
        - \(todoRule)
        - 只写录音里真有的内容。数字、金额、日期、人名照原样写，听不清的不要猜。
        - \(NotesLanguage.rule)
        """
        let user = "录音时长：\(promptDuration(duration))\n\n文字稿：\n\(material)"
        let res = try await chatDetailed(config, system: system, user: user, json: true)
        let analysis = try parse(res.content, fixedScene: fixedScene, source: config.model,
                                 isMaterial: isMaterial, todoMode: todoMode)
        return DetailedAnalysis(analysis: analysis, usage: res.usage, config: config)
    }

    static func analyze(transcript: String, duration: TimeInterval, profession: Profession, fixedScene: Scene?,
                        config: LLMConfig) async throws -> Analysis {
        let material = try await prepareAnalysisMaterial(transcript: transcript) { i, chunk in
            try await summarizeChunk(index: i, chunk: chunk, config: config).content
        }
        return try await synthesizeDetailed(
            material: material,
            duration: duration,
            profession: profession,
            fixedScene: fixedScene,
            config: config
        ).analysis
    }

    static func parse(_ reply: String, fixedScene: Scene?, source: String,
                      isMaterial: Bool = false, todoMode: AppSettings.TodoExtractMode = .off) throws -> Analysis {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"),
              let obj = try? JSONSerialization.jsonObject(with: Data(reply[start...end].utf8)) as? [String: Any] else {
            throw AnalyzerError.badReply(String(localized: "不是 JSON"))
        }
        func strings(_ any: Any?) -> [String] {
            (any as? [Any] ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let sceneText = (obj["scene"] as? String ?? "").lowercased()
        let scene = fixedScene ?? Scene(rawValue: sceneText) ?? Scene.allCases.first { $0.promptName == sceneText || $0.name == sceneText } ?? .other
        let summary = (obj["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { throw AnalyzerError.badReply(String(localized: "没有摘要")) }
        let sections = (obj["sections"] as? [[String: Any]] ?? []).compactMap { s -> NoteSection? in
            let items = strings(s["items"])
            guard let heading = s["heading"] as? String, !items.isEmpty else { return nil }
            let kind = (s["kind"] as? String).flatMap(NoteSection.Kind.init(rawValue:)) ?? .fact
            return NoteSection(heading: heading, items: items, kind: kind)
        }
        // 双护栏：提示词要求 + 解析时强制，素材/关闭模式绝不带出待办。
        let parsedTodos = (isMaterial || todoMode == .off) ? [] : strings(obj["todos"])
        return Analysis(scene: scene,
                        title: String((obj["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(30)),
                        summary: summary, sections: sections, todos: parsedTodos,
                        tags: Array(strings(obj["tags"]).map { $0.replacingOccurrences(of: "#", with: "") }.prefix(6)),
                        people: Array(strings(obj["people"]).prefix(12)), source: source)
    }

    // MARK: 没有模型时的粗整理

    /// 只靠关键词猜场景、截取开头当摘要。结果很粗，界面上会标明。
    /// - Parameter localSpeakers: 分人听出的说话人数。两个以上的人在说话就不是自言自语，不按短录音兜底成「灵感」。
    static func fallback(transcript: String, duration: TimeInterval, fixedScene: Scene?, localSpeakers: Int = 0) -> Analysis {
        let scored = Scene.allCases.map { s in (s, s.keywords.reduce(0) { $0 + transcript.components(separatedBy: $1).count - 1 }) }
        var scene = scored.max { $0.1 < $1.1 }.flatMap { $0.1 > 0 ? $0.0 : nil } ?? .other
        if scene == .other, FallbackSceneRule.looksLikeMemo(duration: duration, localSpeakers: localSpeakers) { scene = .memo }
        let sentences = transcript.split(whereSeparator: { "。！？!?\n".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 3 }
        return Analysis(scene: fixedScene ?? scene,
                        title: String((sentences.first ?? "").prefix(16)),
                        summary: sentences.prefix(2).joined(separator: "。") + (sentences.isEmpty ? "" : "。"),
                        sections: [], todos: [], tags: [], people: [], source: "关键词规则")
    }

    static func split(_ text: String, size: Int) -> [String] {
        var out: [String] = []
        var rest = Substring(text)
        while rest.count > size {
            let cut = rest.index(rest.startIndex, offsetBy: size)
            // 尽量在句号处断开
            let window = rest[rest.index(cut, offsetBy: -min(400, size / 4))..<cut]
            let at = window.lastIndex(where: { "。！？\n".contains($0) }).map { rest.index(after: $0) } ?? cut
            out.append(String(rest[..<at]))
            rest = rest[at...]
        }
        if !rest.isEmpty { out.append(String(rest)) }
        return out
    }

    // MARK: 润色

    struct PolishLine: Codable, Sendable, Equatable {
        let id: Int
        let text: String
    }

    static func polishBatches(_ lines: [String], size: Int) -> [[PolishLine]] {
        let identified = lines.enumerated().map { PolishLine(id: $0.offset + 1, text: $0.element) }
        return stride(from: 0, to: identified.count, by: size).map {
            Array(identified[$0..<min($0 + size, identified.count)])
        }
    }

    static func polish(_ lines: [String], config: LLMConfig) async throws -> [String] {
        let batches = polishBatches(lines, size: config.builtIn ? 12 : 30)
        guard !config.builtIn else {
            var out: [String] = []
            for batch in batches { out += try await polishBatch(batch, config: config).lines }
            return out
        }
        var results = [[String]](repeating: [], count: batches.count)
        try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            var iterator = batches.enumerated().makeIterator()
            for _ in 0..<min(3, batches.count) {
                guard let (i, batch) = iterator.next() else { break }
                group.addTask { (i, try await polishBatch(batch, config: config).lines) }
            }
            for try await (i, cleaned) in group {
                results[i] = cleaned
                if let (j, batch) = iterator.next() { group.addTask { (j, try await polishBatch(batch, config: config).lines) } }
            }
        }
        return results.flatMap { $0 }
    }

    private struct PolishReply: Decodable { let lines: [PolishLine] }

    static func decodePolishReply(_ reply: String, batch: [PolishLine]) throws -> [String] {
        let error = AnalyzerError.badReply(String(localized: "润色结果的句子编号缺失、重复或不匹配"))
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start <= end,
              let decoded = try? JSONDecoder().decode(PolishReply.self, from: Data(reply[start...end].utf8)),
              decoded.lines.count == batch.count else { throw error }
        var byID: [Int: String] = [:]
        for line in decoded.lines {
            guard byID.updateValue(line.text.trimmingCharacters(in: .whitespacesAndNewlines), forKey: line.id) == nil else {
                throw error
            }
        }
        return try batch.map { line in
            guard let text = byID[line.id], !text.isEmpty || line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw error }
            return text
        }
    }

    /// Only malformed response structure triggers a single split. Both halves must validate,
    /// and their original IDs stay stable across the recovery requests.
    static func polishBatch(_ batch: [PolishLine], request: ([PolishLine]) async throws -> LLMChatResult) async throws -> (lines: [String], usage: LLMTokenUsage) {
        var usage = LLMTokenUsage(promptTokens: 0, completionTokens: 0, estimated: false)
        func requestLines(_ lines: [PolishLine]) async throws -> [String] {
            try Task.checkCancellation()
            let reply = try await request(lines)
            usage.promptTokens += reply.usage.promptTokens
            usage.completionTokens += reply.usage.completionTokens
            usage.totalTokens += reply.usage.totalTokens
            usage.estimated = usage.estimated || reply.usage.estimated
            return try decodePolishReply(reply.content, batch: lines)
        }
        let lines: [String]
        do {
            lines = try await requestLines(batch)
        } catch AnalyzerError.badReply where batch.count > 1 {
            let middle = batch.count / 2
            let left = try await requestLines(Array(batch[..<middle]))
            let right = try await requestLines(Array(batch[middle...]))
            lines = left + right
        }
        return (lines, usage)
    }

    static func polishBatch(_ batch: [PolishLine], config: LLMConfig) async throws -> (lines: [String], usage: LLMTokenUsage) {
        try await polishBatch(batch) { lines in
            let payload = String(decoding: try JSONEncoder().encode(lines), as: UTF8.self)
            return try await chatDetailed(config,
                system: """
                    把文字稿逐句理顺：去口头禅、结巴和句内重复，补标点，改明显同音错字。
                    保留原语言、意思和全部信息。每条独立处理，输入重复的句子也都要输出。
                    输入有\(lines.count)条，每条含 id 和 text。只输出 JSON 对象 {"lines":[{"id":1,"text":"润色后的句子"}]}。
                    示例 id 只是格式。每条用对应的原 id，所有 id 各返回一次，不得合并、拆分、重编号或漏掉。
                    """,
                user: payload, json: true)
        }
    }

    // MARK: 改写

    static func rewriteDetailed(material: String, instruction: String, profession: Profession, config: LLMConfig) async throws -> LLMChatResult {
        try await chatDetailed(config,
            system: """
            你是一位文字编辑。使用者的职业是「\(profession.promptName)」。下面是他一段录音的内容，请按要求改写。
            要求：\(instruction)
            只用录音里有的事实、观点和例子，不要编造数据或经历。录音里的口语垫词不要带进成品。
            直接输出成品，不要解释你做了什么。
            """,
            user: material, json: false)
    }

    static func rewrite(material: String, instruction: String, profession: Profession, config: LLMConfig) async throws -> String {
        try await rewriteDetailed(material: material, instruction: instruction, profession: profession, config: config).content
    }

    // MARK: 问知识库

    static func answerDetailed(question: String, context: [(title: String, text: String)], config: LLMConfig) async throws -> LLMChatResult {
        let material = context.enumerated().map { "[\($0.offset + 1)]《\($0.element.title)》\n\($0.element.text)" }.joined(separator: "\n\n")
        return try await chatDetailed(config,
            system: "你根据用户自己的录音记录回答问题。只用下面给出的材料，材料里没有就直说没有记录到，不要编。回答简洁，用提问所用的语言回答，在相关句子后面用 [编号] 标出依据。",
            user: "材料：\n\(material)\n\n问题：\(question)", json: false)
    }

    static func answer(question: String, context: [(title: String, text: String)], config: LLMConfig) async throws -> String {
        try await answerDetailed(question: question, context: context, config: config).content
    }
}


/// 纪要用什么语言写（设置 → 通用 → 语言里的「纪要语言」）：默认跟着界面语言，也可以固定中文或英文。
/// 只管模型写的纪要、标题、摘要、待办、标签和长录音的分段要点；英语学习模式的讲解仍用中文（给中文母语者学英语用）。
nonisolated enum NotesLanguage {
    /// UserDefaults "notesLanguage"：auto（默认）/ zh-Hans / en
    static var isEnglish: Bool {
        switch UserDefaults.standard.string(forKey: "notesLanguage") ?? "auto" {
        case "en": return true
        case "zh-Hans": return false
        default: return (Bundle.main.preferredLocalizations.first ?? "zh-Hans").hasPrefix("en")
        }
    }

    static var promptName: String { isEnglish ? "英文（English）" : "简体中文" }

    /// 写进整理提示词的那一条要求
    static var rule: String {
        isEnglish
            ? "全部用英文（English）写：title、summary、sections 的 heading 和 items、todos、tags 都用英文；heading 把所选场景的栏目名译成英文。人名、专有名词照原样。"
            : "全部用简体中文。"
    }
}
