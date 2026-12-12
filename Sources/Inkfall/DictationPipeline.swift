import Foundation
import NaturalLanguage

enum SpeechFailureHint {
    case none, offerLocalModel, setupRequired
}

enum SpeechOutput: Equatable {
    case text(String)
    case failed(String, recovered: String? = nil, containsPreview: Bool = false, hint: SpeechFailureHint = .none)
}

struct DictationSegment {
    let samples: [Float]
    let original: String
}

enum DictationTextStyle: String, CaseIterable {
    case chat, original, document
    static let key = "dictationTextStyle"
    var title: String {
        switch self {
        case .chat: "日常聊天"
        case .original: "识别原文"
        case .document: "整理成文"
        }
    }

    fileprivate static func paragraphs(_ text: String) -> String {
        let transitions = ["首先", "其次", "另外", "最后", "另一方面", "第一点", "第二点", "第三点", "总的来说"]
        let tokenizer = NLTokenizer(unit: .sentence)
        var quoteDepth = 0, inStraightQuote = false
        return text.components(separatedBy: "\n").map { line in
            tokenizer.string = line
            var result = "", cursor = line.startIndex, length = 0, sentences = 0
            tokenizer.enumerateTokens(in: line.startIndex..<line.endIndex) { range, _ in
                result += line[cursor..<range.lowerBound]
                var sentence = line[range]
                let insideQuote = quoteDepth > 0 || inStraightQuote
                if !insideQuote, sentence.hasPrefix("呃，") || sentence.hasPrefix("呃,") {
                    let rest = sentence.dropFirst(2).drop(while: \.isWhitespace)
                    if rest.first?.isLetter == true { sentence = rest }
                }
                let lead = sentence.prefix(6).prefix(while: { !"，,：:".contains($0) })
                if !insideQuote, sentences > 0, transitions.contains(String(lead)) || length >= 180 || (length >= 90 && sentences >= 2) {
                    while result.last == " " || result.last == "\t" { result.removeLast() }
                    result += "\n\n"
                    length = 0
                    sentences = 0
                }
                result += sentence
                for mark in sentence {
                    switch mark {
                    case "“", "「", "『": quoteDepth += 1
                    case "”", "」", "』": quoteDepth = max(0, quoteDepth - 1)
                    case "\"": inStraightQuote.toggle()
                    default: break
                    }
                }
                length += sentence.count
                sentences += 1
                cursor = range.upperBound
                return true
            }
            return result + line[cursor...]
        }.joined(separator: "\n")
    }
}

enum DictationPunctuation {
    private static let openEndings: Set<Substring> = [
        "地", "得", "这", "那", "个", "位", "本", "份", "款", "种", "想", "要", "能", "去", "让",
        "觉得", "认为", "希望", "打算", "准备", "可以", "决定", "需要", "知道", "记得", "听说", "喜欢"
    ]
    private static let connectives: Set<Substring> = [
        "然后", "但是", "所以", "不过", "而且", "另外", "接着", "接下来", "否则", "因此"
    ]

    static func follows(turn: Int, previous: Int, pause: TimeInterval?) -> Bool {
        guard let pause else { return false }
        return turn == previous + 1 && (0...20).contains(pause)
    }

    static func separator(after previous: String, before next: String) -> String {
        if needsComma(after: previous, before: next) { return "，" }
        if let last = previous.last, let first = next.first, last.isASCII, first.isASCII,
           last.isLetter, first.isLetter { return " " }
        return ""
    }

    static func needsComma(after previous: String, before next: String) -> Bool {
        guard let last = previous.last, let first = next.first,
              last.isLetter, first.isLetter, !last.isNumber, !first.isNumber || next.hasPrefix("一会"),
              [last, first].contains(where: { $0.unicodeScalars.first?.properties.isIdeographic == true }) else { return false }

        let clauseBreak: (Character) -> Bool = { $0.isPunctuation || $0.isNewline }
        guard let left = previous.suffix(48).split(whereSeparator: clauseBreak).last,
              let right = next.prefix(48).split(whereSeparator: clauseBreak).first, right.count >= 2 else { return false }
        let context = String(left) + right
        let seam = context.index(context.startIndex, offsetBy: left.count)
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = context
        tagger.setLanguage(.simplifiedChinese, range: context.startIndex..<context.endIndex)
        let (lastTag, lastWord) = tagger.tag(at: context.index(before: seam), unit: .word, scheme: .lexicalClass)
        let (firstTag, firstWord) = tagger.tag(at: seam, unit: .word, scheme: .lexicalClass)
        let tail = context[lastWord], head = context[firstWord]
        let acknowledgement = ["好", "好的", "行", "对", "嗯", "是的", "没错"].contains(left)
        // 松键有时恰好落在一个词、动词的补语或数量短语中间。
        guard firstWord.lowerBound == seam, lastWord.upperBound == seam,
              !["的", "地", "得", "着", "了", "吗", "呢", "吧"].contains(head) else { return false }
        if !acknowledgement,
           openEndings.contains(tail) || [.adverb, .conjunction, .preposition].contains(lastTag)
            || tail.first?.isNumber == true || (tail == "的" && !left.contains("是")) { return false }
        if connectives.contains(head) {
            return left.count >= 2 || acknowledgement
        }
        let likelyObject = lastTag == .verb && (firstTag == .noun || head.hasPrefix("这") || head.hasPrefix("那"))
        guard firstTag != .conjunction, !likelyObject, !(lastTag == .pronoun && firstTag == .verb) else { return false }
        func hasPredicate(_ range: Range<String.Index>) -> Bool {
            var found = false
            tagger.enumerateTags(in: range, unit: .word, scheme: .lexicalClass) { tag, word in
                if context[word] == "的", word.upperBound < range.upperBound {
                    // “你推荐的耳机”整体仍是宾语，前面的动词属于定语。
                    found = false
                } else if tag == .verb || tag == .adjective || (context[word] == "在" && word.upperBound < range.upperBound) {
                    found = true
                }
                return true
            }
            return found
        }
        return (acknowledgement || left.hasSuffix("的话") || hasPredicate(context.startIndex..<seam))
            && (hasPredicate(seam..<context.endIndex) || right.hasSuffix("呢") || right.hasSuffix("吗"))
    }
}

struct DictationVocabulary {
    static let key = "dictationRetryWords"
    static let firstPassKey = "dictationUseWordsOnFirstPass"
    static let initial = "Mac, macOS, Safari, Chrome, Finder, Codex, GitHub, Xcode, 飞书, 微信"
    let terms: [String]

    init(_ raw: String) {
        var seen: Set<String> = []
        terms = raw.components(separatedBy: CharacterSet(charactersIn: ",，、;；\r\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    var validationError: String? {
        if terms.count > 32 || terms.joined().count > 320 { return "最多 32 个词，共 320 个字符" }
        if terms.joined(separator: "\n").utf8.count > 4096 { return "词语编码过长，请缩短后保存" }
        if terms.contains(where: { $0.rangeOfCharacter(from: .controlCharacters) != nil }) { return "词语中含有控制字符" }
        return nil
    }

    var prompt: String? {
        guard !terms.isEmpty, validationError == nil else { return nil }
        return "Preserve spelling: " + terms.joined(separator: ", ") + "."
    }

    func firstPassTerms(enabled: Bool) -> [String] {
        guard enabled, validationError == nil else { return [] }
        return terms.filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
    }

    func candidate(_ text: String, original: String) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.contains(where: { $0.isLetter || $0.isNumber }) else { return original }
        // 纯噪声有时会让模型照读整份提示；单个专名本身仍可能是有效的听写。
        func letters(_ string: String) -> String { string.lowercased().filter { $0.isLetter || $0.isNumber } }
        let output = letters(clean), list = letters(terms.joined())
        if output == "preservespelling" + list || (terms.count > 1 && output == list) { return original }
        return clean
    }
}

struct DictationLevelMeter {
    private static let window = 960
    private var sumOfSquares: Float = 0
    private var frames = 0
    private(set) var levels = Array(repeating: Float.zero, count: 9)
    private var previous = Array(repeating: Float.zero, count: 9)
    private(set) var transitionStart: TimeInterval = 0
    var targetEnergy: CGFloat { CGFloat(min(1, levels.reduce(0, +) * 1.6 / Float(levels.count))) }

    mutating func append(_ samples: [Float], at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let updated = samples.count >= Self.window - frames
        if updated {
            let mix = blend(at: time)
            for i in previous.indices { previous[i] += (levels[i] - previous[i]) * mix }
            transitionStart = time
        }
        for sample in samples {
            sumOfSquares += sample * sample
            frames += 1
            if frames == Self.window {
                let db = 10 * log10(max(sumOfSquares / Float(Self.window), 1e-9))
                levels.removeFirst()
                levels.append(max(0, min(1, (db + 64) / 54)))
                sumOfSquares = 0
                frames = 0
            }
        }
        return updated
    }

    private func blend(at time: TimeInterval) -> Float {
        let x = Float(min(1, max(0, (time - transitionStart) * 16_000 / Double(Self.window))))
        return x * x * (3 - 2 * x)
    }

    func level(forDot dot: Int, of count: Int, at time: TimeInterval) -> Float {
        let index = count > 1 ? dot * (levels.count - 1) / (count - 1) : levels.count - 1
        return previous[index] + (levels[index] - previous[index]) * blend(at: time)
    }
}

/// 录音按键不能等待上一次推理。所有状态都由主线程推进，识别结果按录音顺序提交。
final class DictationPipeline {
    typealias Decode = ([Float], [String], Progress?, @escaping (SpeechOutput) -> Void) -> Void
    private final class Turn {
        struct Segment {
            var nextPreview = 6_400
            var preview: (range: Range<Int>, text: String)?
            var previewPrefix = (end: 0, text: "")
            var previewAttemptEnd = 0
            var scanned = 0
            var quietFrames = 0
            var quietEnergy: Float = 0
            var lastSpeechEnd = 0
        }
        let terms: [String]
        let style: DictationTextStyle
        var onRawFinal: ((String) -> Void)?
        let onResult: (SpeechOutput, [DictationSegment]) -> Void
        var recorded: [DictationSegment]?
        var recordedFrames = 0
        var stoppedForCapacity = false
        var samples: [Float] = []
        var confirmed = ""
        var error: String?
        var failureHint: SpeechFailureHint = .none
        var gap = false
        var containsPreview = false
        var recoveredPastBoundary = 0
        var part = 0
        var seg = Segment()
        var hardLimit = 24 * 16_000
        var recentPeak: Float = 0
        var lastNonzeroEnd = 0
        // 只折叠完全为零的填充，留下 400 毫秒尾部；哪怕一个非零采样也会使旧定稿失效。
        var recognitionEnd: Int { lastNonzeroEnd == 0 ? 0 : min(samples.count, lastNonzeroEnd + 6_400) }
        var cancelled = false
        var closing = false

        init(keepingAudio: Bool, terms: [String], style: DictationTextStyle, onResult: @escaping (SpeechOutput, [DictationSegment]) -> Void) {
            self.terms = terms; self.style = style; self.onResult = onResult
            recorded = keepingAudio ? [] : nil
        }

        func nextBoundary() -> Int? {
            let frame = 320
            while seg.scanned + frame <= min(samples.count, hardLimit) {
                let end = seg.scanned + frame
                let energy = samples[seg.scanned..<end].reduce(Float.zero) { $0 + $1 * $1 }
                var quiet = min(recentPeak * 0.01, Float(frame) * 0.012 * 0.012)
                if seg.quietFrames >= 12 { quiet = min(quiet, max(seg.quietEnergy * 6, Float(frame) / (32_768 * 32_768))) }
                seg.scanned = end
                if energy > quiet {
                    // 首次预览从起音算起，避免把按键后的静音当成半个字送去识别。
                    if part == 0, seg.lastSpeechEnd == 0, !closing { seg.nextPreview = end - frame + 4_800 }
                    recentPeak = max(energy, recentPeak * 0.99); seg.lastSpeechEnd = end; seg.quietFrames = 0
                } else {
                    seg.quietEnergy = seg.quietFrames == 0 ? energy : 0.9 * seg.quietEnergy + 0.1 * energy
                    seg.quietFrames += 1
                    // 长句在明显停顿中间定稿，切点两侧都保留尾音和下一句的起音。
                    let minimumSeconds = part == 0 ? 14 : 9, pauseFrames = 40
                    if !closing, seg.quietFrames == pauseFrames, seg.lastSpeechEnd >= minimumSeconds * 16_000 {
                        let cut = seg.lastSpeechEnd + (pauseFrames / 2) * frame
                        // 保留原来的 24 秒切点，提前定稿不能让长录音在松键时剩下更多待识别音频。
                        if cut <= hardLimit - 6 * 16_000 { hardLimit -= cut; return cut }
                    }
                }
            }
            guard samples.count >= hardLimit else { return nil }
            let cut = DictationPipeline.quietBoundary(samples, limit: hardLimit)
            hardLimit = 24 * 16_000
            return cut
        }
    }
    private struct Part {
        let turn: Turn
        let samples: [Float]
        let recognitionEnd: Int
        let visiblePreview: String?
        var previewOverhang = 0
        let last: Bool
    }
    private let decode: Decode
    private var active: Turn?
    private var runningPreview: (turn: Turn, range: Range<Int>, progress: Progress)?
    private var pending: [Part] = []
    static let maximumQueuedFrames = 90 * 16_000
    private(set) var queuedFrames = 0
    var canBegin: Bool { queuedFrames < Self.maximumQueuedFrames - 24 * 16_000 }
    var onCapacityReached: (() -> Void)?
    var onSetupRequired: ((String) -> Void)?
    private var busy = false
    var isProcessing: Bool { active != nil || busy || !pending.isEmpty }
    private var generation = 0
    private(set) var stablePrefix = ""
    var onPreview: ((String) -> Void)?
    var onResult: ((SpeechOutput) -> Void)?

    init(decode: @escaping Decode) { self.decode = decode }

    func begin(onResult handler: ((SpeechOutput) -> Void)? = nil) {
        let result = handler ?? onResult
        begin(keepingAudio: false) { output, _ in result?(output) }
    }

    func begin(keepingAudio: Bool, terms: [String] = [], style: DictationTextStyle = .chat,
               onRawFinal: ((String) -> Void)? = nil, completion: @escaping (SpeechOutput, [DictationSegment]) -> Void) {
        precondition(active == nil)
        stablePrefix = ""
        active = Turn(keepingAudio: keepingAudio, terms: terms, style: style, onResult: completion)
        active?.onRawFinal = onRawFinal
    }

    func abandonUnopenedTurn() {
        assert(active?.samples.isEmpty == true)
        active = nil
    }

    func append(_ samples: [Float]) {
        guard let turn = active, !samples.isEmpty, !turn.stoppedForCapacity, turn.failureHint != .setupRequired else { return }
        let room = max(0, Self.maximumQueuedFrames - queuedFrames - turn.samples.count)
        if samples.count > room {
            if room > 0 { append(Array(samples.prefix(room))) }
            turn.stoppedForCapacity = true
            turn.error = "待识别录音已满，请取回已收下的内容后再继续"
            onCapacityReached?()
            return
        }
        if let last = samples.lastIndex(where: { $0 != 0 }) { turn.lastNonzeroEnd = turn.samples.count + last + 1 }
        turn.samples.append(contentsOf: samples)
        // 在最近的低能量音频处切段，保留切点两侧的全部采样。
        while let cut = turn.nextBoundary() {
            if runningPreview?.turn === turn { runningPreview?.progress.cancel() }
            pending.append(Part(turn: turn, samples: Array(turn.samples[..<cut]), recognitionEnd: min(cut, turn.recognitionEnd),
                                visiblePreview: turn.seg.preview?.text, previewOverhang: max(0, (turn.seg.preview?.range.upperBound ?? 0) - cut), last: false))
            queuedFrames += cut
            turn.samples.removeFirst(cut)
            turn.lastNonzeroEnd = max(0, turn.lastNonzeroEnd - cut)
            turn.part += 1
            turn.seg = .init()
            if turn.closing { turn.seg.nextPreview = .max }
        }
        pump()
    }

    func finish() {
        guard let turn = active else { return }
        cancelStalePreview(for: turn)
        active = nil
        pending.append(Part(turn: turn, samples: turn.samples, recognitionEnd: turn.recognitionEnd, visiblePreview: turn.seg.preview?.text, last: true))
        queuedFrames += turn.samples.count
        turn.samples = []
        pump()
    }

    func prepareToFinish() {
        guard let turn = active, !turn.closing else { return }
        cancelStalePreview(for: turn)
        turn.closing = true
        turn.seg.nextPreview = turn.samples.count
        pump()
    }

    func markInterrupted(_ reason: String) {
        active?.error = reason
        active?.recorded = nil
    }

    func cancel() {
        generation += 1
        runningPreview?.progress.cancel()
        active = nil
        pending.removeAll()
        queuedFrames = 0
        clearIdlePreview()
    }

    func clearIdlePreview() {
        if active == nil { stablePrefix = "" }
    }

    func cancelCurrent() {
        guard let turn = active else { return }
        turn.cancelled = true
        if runningPreview?.turn === turn { runningPreview?.progress.cancel() }
        queuedFrames -= pending.filter { $0.turn === turn }.reduce(0) { $0 + $1.samples.count }
        pending.removeAll { $0.turn === turn }
        active = nil
        clearIdlePreview()
    }

    private func cancelStalePreview(for turn: Turn) {
        if let preview = runningPreview, preview.turn === turn, preview.range != 0..<turn.recognitionEnd {
            preview.progress.cancel()
        }
    }

    private static func quietBoundary(_ samples: [Float], limit: Int) -> Int {
        let window = 2_560
        var best = 0, lowest = Float.infinity
        for i in stride(from: limit - 4 * 16_000, through: limit - window, by: 320) {
            let energy = samples[i ..< i + window].reduce(Float.zero) { $0 + $1 * $1 }
            if energy <= lowest { lowest = energy; best = i + window / 2 }
        }
        return best
    }

    private static func previewPause(in samples: [Float], after start: Int, lastPreviewEnd: Int) -> Int? {
        let rate = 16_000, frame = 320
        guard samples.count - start >= 2 * rate else { return nil }
        let scan = samples.count - 2 * rate
        let energies = stride(from: scan, through: samples.count - frame, by: frame).map { i in
            samples[i ..< i + frame].reduce(Float.zero) { $0 + $1 * $1 }
        }
        // 只有连续 160 毫秒都比附近语音安静，才在这里切开预览，避免截断轻声的字。
        guard let peak = energies.max(), peak > 0 else { return nil }
        let quiet = min(peak * 0.01, Float(frame) * 0.02 * 0.02)
        let earliest = max(start + rate, lastPreviewEnd + 1, samples.count - rate)
        var run = 0
        for i in energies.indices.reversed() {
            run = energies[i] <= quiet ? run + 1 : 0
            if run == 8 {
                let middle = scan + (i + 4) * frame
                return middle >= earliest ? middle : nil
            }
        }
        return nil
    }

    private static func join(_ prefix: String, _ suffix: String) -> String {
        let next = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = prefix.last, let first = next.first else { return prefix + next }
        let space = last.isASCII && first.isASCII && (last.isLetter || last.isNumber || ".?!,:;".contains(last)) && (first.isLetter || first.isNumber)
        return prefix + (space ? " " : "") + next
    }

    // 汉字可以紧贴缩写。保留拉丁词、数字和标识符的边界，只取独立大写字母之间的空格。
    private static let spelledLetterSpaces = try! NSRegularExpression(
        pattern: #"(?<![\p{Latin}\p{M}\p{N}_])(?<!\p{Latin}['’])([A-ZＡ-Ｚ])\p{Zs}(?=[A-ZＡ-Ｚ](?![\p{Latin}\p{M}\p{N}_]))"#
    )

    // 后续语音可能让末尾的句号变成句间断句，因此只处理展示和写入的整句。
    private static func formattedTranscript(_ raw: String, style: DictationTextStyle) -> String {
        if style == .original { return raw }
        let text = spelledLetterSpaces.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "$1")
        if style == .document { return DictationTextStyle.paragraphs(text) }
        guard text.last == "。" else { return text }
        let body = text.dropLast()
        guard let end = body.lastIndex(where: { !$0.isWhitespace }), body[end] != "。" else { return text }
        return String(body[...end])
    }

    @MainActor static func retry(_ segments: [DictationSegment], vocabulary: DictationVocabulary, style: DictationTextStyle = .chat,
                                 decode: ([Float], String) async -> SpeechOutput) async -> SpeechOutput {
        guard let prompt = vocabulary.prompt, !segments.isEmpty else { return .failed("请先设置听写常用词") }
        var result = ""
        for segment in segments {
            if Task.isCancelled { return .failed("已取消重识别") }
            let decoded = await decode(segment.samples, prompt)
            if Task.isCancelled { return .failed("已取消重识别") }
            switch decoded {
            case .failed(let message, _, _, let hint): return .failed(message, hint: hint)
            case .text(let text): result = join(result, vocabulary.candidate(text, original: segment.original))
            }
        }
        return .text(formattedTranscript(result, style: style))
    }

    private func pump() {
        guard !busy else { return }
        let epoch = generation
        if !pending.isEmpty {
            let part = pending.removeFirst()
            queuedFrames -= part.samples.count
            let turn = part.turn
            let skip = min(turn.recoveredPastBoundary, part.samples.count)
            turn.recoveredPastBoundary -= skip
            busy = true
            let finishPart: (SpeechOutput) -> Void = { [weak self] output in
                guard let self else { return }
                self.busy = false
                if self.generation == epoch, !turn.cancelled {
                    switch output {
                    case .text(let text):
                        if turn.gap, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if !turn.confirmed.isEmpty { turn.confirmed += "\n" }
                            turn.gap = false
                        }
                        turn.confirmed = Self.join(turn.confirmed, text)
                        if turn.recorded != nil {
                            turn.recordedFrames += part.samples.count
                            // 为第二遍识别最多保留五分钟音频，超长听写仍完整提交第一遍结果。
                            if turn.recordedFrames > 5 * 60 * 16_000 { turn.recorded = nil }
                            else if !text.isEmpty { turn.recorded?.append(DictationSegment(samples: part.samples, original: text)) }
                        }
                    case .failed(let error, let recovered, let containsPreview, let hint):
                        let visible = part.last ? (turn.seg.preview?.text ?? part.visiblePreview) : part.visiblePreview
                        if let partial = recovered ?? (skip == 0 ? visible : nil), !partial.isEmpty {
                            if recovered == nil { turn.recoveredPastBoundary = part.previewOverhang }
                            turn.containsPreview = turn.containsPreview || containsPreview || recovered == nil
                            if turn.gap, !turn.confirmed.isEmpty { turn.confirmed += "\n" }
                            turn.confirmed = Self.join(turn.confirmed, partial)
                        }
                        if turn.failureHint == .none || hint == .setupRequired {
                            turn.error = error; turn.failureHint = hint
                        }
                        turn.gap = true; turn.recorded = nil
                        if hint == .setupRequired, self.active === turn, !turn.closing { self.onSetupRequired?(error) }
                    }
                    if part.last {
                        let text = Self.formattedTranscript(turn.confirmed, style: turn.style)
                        if let error = turn.error {
                            turn.onResult(.failed(error, recovered: text.isEmpty ? nil : text, containsPreview: turn.containsPreview, hint: turn.failureHint), [])
                        } else {
                            turn.onRawFinal?(turn.confirmed)
                            turn.onResult(.text(text), turn.recorded ?? [])
                        }
                    } else if self.active === turn {
                        self.stablePrefix = Self.formattedTranscript(turn.confirmed, style: turn.style)
                        self.onPreview?(self.stablePrefix)
                    }
                }
                self.pump()
            }
            // 预览也使用整段离线识别。只有最后一帧完全相同时才复用结果。
            // 跨停顿拼接的预览只用于显示，写入时需要从第一帧核对。
            if turn.failureHint == .setupRequired, let message = turn.error {
                finishPart(.failed(message, hint: .setupRequired))
            } else if skip == 0, part.last, let preview = turn.seg.preview, preview.range == 0..<part.recognitionEnd {
                finishPart(.text(preview.text))
            } else {
                let audio = skip == 0 && part.recognitionEnd == part.samples.count ? part.samples
                    : Array(part.samples[min(skip, part.recognitionEnd)..<part.recognitionEnd])
                recognize(audio, terms: turn.terms, completion: finishPart)
            }
        } else if let turn = active, turn.failureHint != .setupRequired, turn.samples.count >= turn.seg.nextPreview {
            let part = turn.part, count = turn.samples.count, end = turn.recognitionEnd, full = turn.closing || end < count
            guard end > 0, !full || turn.seg.preview?.range != 0..<end else { return }
            if !full, turn.seg.quietFrames >= 12, turn.seg.lastSpeechEnd <= turn.seg.previewAttemptEnd { return }
            if !turn.closing, end < count, turn.seg.previewAttemptEnd == end { return }
            let prefix = full ? (end: 0, text: "") : turn.seg.previewPrefix
            let pause = full ? nil : Self.previewPause(in: turn.samples, after: prefix.end, lastPreviewEnd: turn.seg.previewAttemptEnd)
            let range = prefix.end ..< (pause ?? end)
            turn.seg.previewAttemptEnd = range.upperBound
            // 长句降低重算频率，让已松键的录音优先完成。
            // 停顿前已显示的文字不应拉长下一句的等待；推理繁忙时只追最新一帧。
            let interval = min(9_600, max(5_120, range.count / 10))
            turn.seg.nextPreview = turn.closing ? .max : max(count + 1, range.upperBound + interval)
            busy = true
            let progress = Progress(parent: nil, userInfo: nil)
            runningPreview = (turn, range, progress)
            let audio = range == turn.samples.indices ? turn.samples : Array(turn.samples[range])
            recognize(audio, terms: turn.terms, preview: progress) { [weak self, weak turn] output in
                guard let self else { return }
                self.busy = false; self.runningPreview = nil
                if let turn, !progress.isCancelled, self.generation == epoch, !turn.cancelled, turn.part == part {
                    switch output {
                    case .failed(let message, let partial, _, .setupRequired):
                        turn.error = message; turn.failureHint = .setupRequired
                        if let partial, !partial.isEmpty { turn.seg.preview = (range, Self.join(prefix.text, partial)) }
                        if self.active === turn, !turn.closing { self.onSetupRequired?(message) }
                    case .text(let text):
                        let previous = Self.formattedTranscript(Self.join(turn.confirmed, turn.seg.preview?.text ?? ""), style: turn.style)
                        let previewText = Self.join(prefix.text, text)
                        turn.seg.preview = (range, previewText)
                        if let pause, !text.isEmpty { turn.seg.previewPrefix = (pause, previewText) }
                        if self.active === turn, !turn.closing {
                            let current = Self.formattedTranscript(Self.join(turn.confirmed, previewText), style: turn.style)
                            self.stablePrefix = String(zip(previous, current).prefix(while: { $0 == $1 }).map(\.0))
                            self.onPreview?(current)
                        }
                    default: break
                    }
                }
                self.pump()
            }
        }
    }

    private func recognize(_ samples: [Float], terms: [String], preview: Progress? = nil, completion: @escaping (SpeechOutput) -> Void) {
        guard samples.contains(where: { abs($0) > 1 / 32768.0 }) else { completion(.text("")); return }
        decode(samples, terms, preview, completion)
    }
}
