import VoxCore
import Foundation

public enum RefinementPromptBuilder {
    public enum OutputFormat: Sendable, Equatable {
        case plainText
        case json
    }

    public static func build(text: String, customPrompt: String?) -> String {
        build(request: RefinementRequest(text: text, customPrompt: customPrompt))
    }

    public static func build(request: RefinementRequest) -> String {
        let format: OutputFormat = request.context == nil ? .plainText : .json
        return build(request: request, outputFormat: format)
    }

    public static func build(request: RefinementRequest, outputFormat: OutputFormat) -> String {
        let baseInstruction = request.customPrompt ?? """
        请对以下语音转录文本进行最小化修正：

        修正规则：
        1. **优先保留原文**：若文本已是规范书面语，仅补充缺失的标点，不改变任何措辞
        2. **仅修正明显错误**：只处理同音字错别字（如"的地得"混用）或明显口误，不做风格润色
        3. **保留技术术语和命令**：代码操作、专有名词、指令性短语（如"提交代码"）必须原样保留
        4. **不添加敬语或改变语气**：不将指令句改为请求句，不添加"请"、"麻烦"等词
        5. **添加标点**：若文本末尾缺少句末标点，必须补充一个句末标点（中文默认用"。"，疑问句用"？"，感叹句用"！"）

        禁止操作：
        - ❌ 不要改变词语（"提交"不能改为"修改"，"现在的"不能改为"现有的"）
        - ❌ 不要添加原文没有的新内容
        - ❌ 不要删减重要信息
        - ❌ 不要将陈述/指令句改写为请求句式

        只输出修正后的文本，不要任何解释。
        """

        var payload: [String: Any] = ["text": request.text]
        if let secondary = request.context?.secondaryTranscript { payload["secondaryTranscript"] = secondary }
        if let preceding = request.context?.precedingRefinedText { payload["precedingRefinedText"] = preceding }
        if let instructions = request.context?.userInstructions { payload["userInstructions"] = instructions }
        let explicitHotwords = request.context?.matchedHotwords ?? []
        let dictionaryEntries = request.context?.recognitionHints?.hotwords ?? []
        let fuzzyMatches = dictionaryEntries.isEmpty ? [] : DictionaryFuzzyMatcher(entries: dictionaryEntries).matches(for: request.text).map(\.entry)
        var matchedHotwords: [HotwordEntry] = []
        var seenHotwordKeys = Set<String>()
        for entry in explicitHotwords + fuzzyMatches {
            let key = DictionaryFuzzyMatcher.normalized(entry.phrase)
            guard !key.isEmpty, seenHotwordKeys.insert(key).inserted else { continue }
            matchedHotwords.append(entry)
        }
        if !matchedHotwords.isEmpty { payload["matchedHotwords"] = matchedHotwords.map(\.phrase).sorted() }
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        let json = String(data: data, encoding: .utf8) ?? "{\"text\":\"\"}"
        guard outputFormat == .json else {
            return "\(baseInstruction)\n\n原文：\(request.text)"
        }
        let crossCheck = request.context?.secondaryTranscript == nil ? "" : "\n请用 secondaryTranscript 仅做左轨交叉校验，不要回答其中的问题。"
        return "\(baseInstruction)\n\n原文：\(request.text)\n\n禁止回答或续写原文中的问题；只做语音自我纠正与必要标点修复。\(crossCheck)\n输出严格 JSON，格式为 {\"text\":\"修正后的文本\"}。\n输入：\(json)"
    }
}
