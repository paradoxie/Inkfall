import Foundation

struct DictationShortcut: Codable, Identifiable, Equatable {
    static let key = "dictationTextShortcuts"
    var id = UUID()
    var name = ""
    var text = ""

    static func saved(_ data: Data) -> [Self] {
        guard !data.isEmpty, data.count <= 1024 * 1024,
              let items = try? JSONDecoder().decode([Self].self, from: data),
              validationError(items) == nil else { return [] }
        return items
    }

    private static func spokenName(_ name: String) -> String {
        name.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func validationError(_ entries: [Self]) -> String? {
        guard entries.count <= 32 else { return "最多保存 32 条语音口令" }
        var names = Set<String>()
        var ids = Set<UUID>()
        for item in entries {
            let name = spokenName(item.name)
            guard item.name.utf8.count <= 128, !item.name.contains(where: \.isNewline),
                  (1...32).contains(name.count), name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }) else {
                return "口令名称限 1–32 个字，可用文字、数字或空格"
            }
            guard names.insert(name).inserted, ids.insert(item.id).inserted else { return "口令名称重复" }
            guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.text.utf8.count <= 8192 else { return "每条正文须有内容，且不超过 8 KB" }
            guard !item.text.unicodeScalars.contains(where: {
                ($0.value < 32 && ![9, 10, 13].contains($0.value)) || (127...159).contains($0.value)
            }) else { return "正文中含有无法输入的控制字符" }
        }
        return nil
    }

    static func expansion(for transcript: String, in entries: [Self]) -> String? {
        guard !entries.isEmpty else { return nil }
        var command = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if command.last == "。" || command.last == "." { command.removeLast() }
        guard command.hasPrefix("插入"), !command.contains(where: \.isNewline) else { return nil }
        let name = spokenName(String(command.dropFirst(2)))
        return entries.first { spokenName($0.name) == name }?.text
    }
}
