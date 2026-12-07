import Foundation
import Testing
@testable import Scriberman

@Suite
struct TranscriptDecodeCacheTests {
    private func encoded(_ text: String) throws -> Data {
        let segment = TranscriptSegment(speakerId: "A", text: text, startTime: 0, endTime: 1)
        return try JSONEncoder().encode(Transcript(fullText: text, segments: [segment], speakers: []))
    }

    @Test
    func sameBytesDecodeToTheSameTranscript() throws {
        let data = try encoded("первая встреча")

        let first = TranscriptDecodeCache.transcript(from: data)
        let second = TranscriptDecodeCache.transcript(from: data)

        #expect(first?.fullText == "первая встреча")
        #expect(second == first)
    }

    @Test
    func changedBytesDecodeAfresh() throws {
        let before = TranscriptDecodeCache.transcript(from: try encoded("before"))
        let after = TranscriptDecodeCache.transcript(from: try encoded("after"))

        #expect(before?.fullText == "before")
        #expect(after?.fullText == "after")
    }

    @Test
    func invalidBytesDecodeToNil() {
        #expect(TranscriptDecodeCache.transcript(from: Data("not json".utf8)) == nil)
    }
}
