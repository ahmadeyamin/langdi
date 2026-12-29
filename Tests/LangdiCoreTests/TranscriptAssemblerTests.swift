import Testing
@testable import LangdiCore

@Suite("TranscriptAssembler")
struct TranscriptAssemblerTests {
    @Test("Joins English words and attaches punctuation cleanly")
    func joinEnglishWithPunctuation() {
        let words = [
            ASRWord(text: "Hello", start: 0.0, end: 0.4),
            ASRWord(text: ",", start: 0.4, end: 0.45),
            ASRWord(text: "world", start: 0.5, end: 0.9),
            ASRWord(text: "!", start: 0.9, end: 1.0)
        ]
        #expect(TranscriptAssembler.join(words) == "Hello, world!")
    }

    @Test("Joins Bengali words and attaches dari cleanly")
    func joinBengaliWithDari() {
        let words = [
            ASRWord(text: "আমি", start: 0.0, end: 0.3),
            ASRWord(text: "বাংলায়", start: 0.3, end: 0.7),
            ASRWord(text: "কথা", start: 0.7, end: 1.0),
            ASRWord(text: "বলছি", start: 1.0, end: 1.4),
            ASRWord(text: "।", start: 1.4, end: 1.45)
        ]
        #expect(TranscriptAssembler.join(words) == "আমি বাংলায় কথা বলছি।")
    }

    @Test("Respects join flag and paragraph breaks")
    func joinFlagAndParagraphs() {
        let words = [
            ASRWord(text: "First", start: 0, end: 0.3),
            ASRWord(text: "line.", start: 0.3, end: 0.6),
            ASRWord(text: "\n\n", start: 0.6, end: 0.6, join: true),
            ASRWord(text: "Second", start: 0.7, end: 1.0),
            ASRWord(text: "line.", start: 1.0, end: 1.3)
        ]
        #expect(TranscriptAssembler.join(words) == "First line.\n\nSecond line.")
    }

    @Test("Parses commit, partial, replace, and eou events")
    func parseAndApplyEvents() {
        let json = """
        [
          {"type":"commit","words":[{"text":"Hello","start":0.0,"end":0.4}]},
          {"type":"partial","open":[{"text":"there","start":0.4,"end":0.7}],"tail":[{"text":"friend","start":0.7,"end":1.0}]},
          {"type":"eou","at":1.0,"p":0.94}
        ]
        """
        let events = TranscriptAssembler.parseEvents(json: json)
        #expect(events.count == 3)

        var state = TranscriptState()
        state.apply(events)
        #expect(state.committedText == "Hello")
        #expect(state.unstableText == "there friend")
        #expect(state.fullText == "Hello there friend")
        #expect(state.lastEOUProbability == 0.94)

        let replaceJSON = """
        [{"type":"replace","words":[{"text":"Hello,","start":0.0,"end":0.4},{"text":"there","start":0.4,"end":0.7},{"text":"friend.","start":0.7,"end":1.0}]}]
        """
        state.apply(TranscriptAssembler.parseEvents(json: replaceJSON))
        #expect(state.committedText == "Hello, there friend.")
        #expect(state.unstableText.isEmpty)
        #expect(state.fullText == "Hello, there friend.")
    }
}
