import Foundation
import SwiftData
import Testing
@testable import Scriberman

/// Between Stop and the saved transcript, the detail shows the live transcript persisted so far.
@MainActor
@Suite
struct EndingTranscriptTests {
    /// Held by the suite: a container released mid-test resets its context under the session.
    private let container: ModelContainer

    init() throws {
        container = try ModelContainer(
            for: RecordingSession.self, ImportedSession.self, RecordingTranscriptSegment.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    @Test
    func stoppedRecordingShowsItsPersistedFinalSegmentsInTimeOrder() throws {
        let session = makeSession(status: .recorded)
        insertSegment("second", start: 2, into: session)
        insertSegment("first", start: 1, into: session)
        insertSegment("partial", start: 3, isFinal: false, into: session)

        let transcript = try #require(AppShellView.endingTranscript(of: session))

        #expect(transcript.segments.map(\.text) == ["first", "second"])
    }

    @Test
    func doneRecordingShowsNoEndingTranscript() throws {
        let session = makeSession(status: .done)
        insertSegment("hello", start: 1, into: session)

        #expect(AppShellView.endingTranscript(of: session) == nil)
    }

    @Test
    func stoppedRecordingWithASavedTranscriptShowsNoEndingTranscript() throws {
        let session = makeSession(status: .recorded)
        insertSegment("hello", start: 1, into: session)
        session.transcript = Transcript(fullText: "saved", segments: [], speakers: [])

        #expect(AppShellView.endingTranscript(of: session) == nil)
    }

    @Test
    func stoppedRecordingWithoutSegmentsShowsNoEndingTranscript() throws {
        let session = makeSession(status: .recorded)

        #expect(AppShellView.endingTranscript(of: session) == nil)
    }

    @Test
    func endingTranscriptMatchesTheTranscriptSavedAtStop() throws {
        let session = makeSession(status: .recorded)
        insertSegment("one", start: 1, speaker: "speaker_1", into: session)
        insertSegment("two", start: 2, speaker: "Alice", into: session)

        let shown = try #require(AppShellView.endingTranscript(of: session))
        let saved = NewSessionViewModel.liveTranscript(from: session.transcriptSegments)

        #expect(shown.fullText == saved.fullText)
        #expect(shown.speakers.map(\.label) == ["Alice", "Speaker 2"])
    }

    @Test
    func savingLiveTranscriptLastsFromStopUntilTheTranscriptIsSaved() {
        let session = makeSession(status: .recorded)
        insertSegment("hello", start: 1, into: session)
        #expect(session.isSavingLiveTranscript)

        session.transcript = Transcript(fullText: "hello", segments: [], speakers: [])
        session.status = .done

        #expect(!session.isSavingLiveTranscript)
    }

    @Test
    func recordedSessionWithoutLiveSegmentsIsNotSavingALiveTranscript() {
        let session = makeSession(status: .recorded)

        #expect(!session.isSavingLiveTranscript)
    }

    // MARK: Helpers

    private func makeSession(status: RecordingStatus) -> RecordingSession {
        let session = RecordingSession(duration: 10, micAudioURL: "/tmp/mic.wav", title: "Session", status: status)
        container.mainContext.insert(session)
        return session
    }

    private func insertSegment(
        _ text: String, start: Float, speaker: String = "speaker_1", isFinal: Bool = true,
        into session: RecordingSession
    ) {
        let segment = RecordingTranscriptSegment(
            speakerId: speaker, text: text, startTime: start, endTime: start + 1,
            audioSource: .mic, isFinal: isFinal, session: session
        )
        container.mainContext.insert(segment)
    }
}
