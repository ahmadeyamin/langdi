import Foundation

public struct ASRWord: Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public let join: Bool

    public init(text: String, start: Double, end: Double, join: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.join = join
    }
}

public enum ASREvent: Equatable, Sendable {
    case commit([ASRWord])
    case replace([ASRWord])
    case partial(open: [ASRWord], tail: [ASRWord])
    case eou(at: Double, p: Double)
}

public struct TranscriptState: Equatable, Sendable {
    public var committed: [ASRWord] = []
    public var open: [ASRWord] = []
    public var tail: [ASRWord] = []
    public var lastEOUProbability: Double?

    public init() {}

    public mutating func apply(_ events: [ASREvent]) {
        for event in events {
            switch event {
            case let .commit(words):
                committed.append(contentsOf: words)
                open.removeAll(keepingCapacity: true)
                tail.removeAll(keepingCapacity: true)
            case let .replace(words):
                committed = words
                open.removeAll(keepingCapacity: true)
                tail.removeAll(keepingCapacity: true)
            case let .partial(newOpen, newTail):
                open = newOpen
                tail = newTail
            case let .eou(_, p):
                lastEOUProbability = p
            }
        }
    }

    public mutating func reset() {
        committed.removeAll(keepingCapacity: true)
        open.removeAll(keepingCapacity: true)
        tail.removeAll(keepingCapacity: true)
        lastEOUProbability = nil
    }

    public var committedText: String {
        TranscriptAssembler.join(committed)
    }

    public var unstableText: String {
        TranscriptAssembler.join(open + tail)
    }

    public var fullText: String {
        TranscriptAssembler.join(committed + open + tail)
    }
}

public enum TranscriptAssembler {
    private struct RawWord: Decodable {
        let text: String
        let start: Double?
        let end: Double?
        let join: Bool?
    }

    private struct RawEvent: Decodable {
        let type: String
        let words: [RawWord]?
        let open: [RawWord]?
        let tail: [RawWord]?
        let at: Double?
        let p: Double?
    }

    public static func parseEvents(json: String) -> [ASREvent] {
        guard let data = json.data(using: .utf8), !data.isEmpty else { return [] }
        guard let rawEvents = try? JSONDecoder().decode([RawEvent].self, from: data) else {
            return []
        }

        var events: [ASREvent] = []
        events.reserveCapacity(rawEvents.count)
        for raw in rawEvents {
            switch raw.type {
            case "commit":
                let words = (raw.words ?? []).map(convert)
                if !words.isEmpty {
                    events.append(.commit(words))
                }
            case "replace":
                let words = (raw.words ?? []).map(convert)
                events.append(.replace(words))
            case "partial":
                let openWords = (raw.open ?? []).map(convert)
                let tailWords = (raw.tail ?? []).map(convert)
                events.append(.partial(open: openWords, tail: tailWords))
            case "eou":
                if let at = raw.at, let p = raw.p {
                    events.append(.eou(at: at, p: p))
                }
            default:
                break
            }
        }
        return events
    }

    public static func parseWords(json: String) -> [ASRWord] {
        guard let data = json.data(using: .utf8), !data.isEmpty else { return [] }
        guard let rawWords = try? JSONDecoder().decode([RawWord].self, from: data) else {
            return []
        }
        return rawWords.map(convert)
    }

    private static func convert(_ raw: RawWord) -> ASRWord {
        ASRWord(
            text: raw.text,
            start: raw.start ?? 0,
            end: raw.end ?? 0,
            join: raw.join ?? false
        )
    }

    /// Joins TinyASR words preserving `join: true`, paragraph markers (`\n`, `\n\n`),
    /// and avoiding spaces before punctuation in English and Bengali.
    public static func join(_ words: [ASRWord]) -> String {
        var result = ""
        for word in words {
            let text = word.text
            if text.isEmpty { continue }

            let isNewline = text == "\n" || text == "\n\n"
            if result.isEmpty {
                if !isNewline {
                    result.append(text)
                }
                continue
            }

            if isNewline {
                while result.hasSuffix(" ") {
                    result.removeLast()
                }
                result.append(text)
                continue
            }

            let endsWithWhitespace = result.hasSuffix("\n") || result.hasSuffix(" ") || result.hasSuffix("\t")
            let startsWithPunctuation = shouldAttachWithoutSpace(text)

            if !word.join && !endsWithWhitespace && !startsWithPunctuation {
                result.append(" ")
            }
            result.append(text)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shouldAttachWithoutSpace(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        switch first {
        case ".", ",", "!", "?", ";", ":", ")", "]", "}", "।", "॥", "%", "…", "’", "”",
             // CJK punctuation
             "。", "，", "！", "？", "、", "；", "：", "）", "】", "」", "》", "』", "〕", "〉",
             // Arabic / Persian / Urdu punctuation
             "،", "؛", "؟":
            return true
        default:
            return false
        }
    }
}
