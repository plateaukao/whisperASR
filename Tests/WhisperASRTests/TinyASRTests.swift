import Foundation
import Testing
@testable import WhisperASR

struct TinyASRTests {
    @Test func testLanguagePacks() throws {
        let codes = TinyASRModels.languages
        #expect(codes.count == Set(codes).count)
        #expect(codes.contains(TinyASRModels.initialCode))
        for code in codes {
            let pack = try TinyASRModels.pack(for: code)
            #expect(pack.codes.contains(code))
        }
        #expect((try TinyASRModels.pack(for: "pl")).file == "pl-cs-sk.tzf")
        #expect((try TinyASRModels.pack(for: "uk")).file == "en-ru-uk.tzf")
        #expect((try TinyASRModels.pack(for: "zh-Hant")).file == "zh.tzf")
        #expect(throws: TranscriptionError.self) { try TinyASRModels.pack(for: "") }
        #expect(throws: TranscriptionError.self) { try TinyASRModels.pack(for: "en,pl") }
    }

    @Test func testCommitReplacesDraftAndStopClearsUncommittedText() throws {
        let transcript = LiveTranscript()
        func push(_ json: String, final: Bool = false) throws {
            let events = try JSONDecoder().decode([TinyASREngine.Event].self, from: Data(json.utf8))
            transcript.applyTinyASR(events, finishing: final)
        }
        try push(#"[{"type":"partial","open":[{"text":"Dzień","start":0,"end":0.4}],"tail":[]}]"#)
        #expect(transcript.sealedCount == 0)
        #expect(transcript.segments.first?.text == "Dzień")
        try push(#"[{"type":"commit","words":[{"text":"Dzień","start":0,"end":0.4},{"text":"dobry!","start":0.5,"end":1}]},{"type":"partial","open":[],"tail":[{"text":"a","start":1,"end":2}]}]"#)
        #expect(transcript.sealedCount == 1)
        #expect(transcript.segments.map(\.text).joined() == "Dzień dobry! a")
        try push(#"[{"type":"commit","words":[{"text":"Tak","start":1,"end":2},{"text":".","join":true,"start":2,"end":2}]}]"#, final: true)
        #expect(transcript.sealedCount == 2)
        #expect(transcript.segments.map(\.text).joined() == "Dzień dobry! Tak.")
        for segment in transcript.segments {
            #expect(segment.words?.map(\.text).joined() == segment.text)
        }
        #expect(transcript.segments.last?.end == 2)
    }
}
