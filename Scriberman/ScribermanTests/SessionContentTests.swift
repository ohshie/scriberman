import Foundation
import SwiftData
import Testing
@testable import Scriberman

/// Transcript blobs live in their own models, so the session list's fetch does not carry them.
@MainActor
@Suite
struct SessionContentTests {
    private let blob = Data("transcript".utf8)
    /// Held by the suite: a container released mid-test resets its context under the sessions.
    private let container: ModelContainer

    init() throws {
        container = try ModelContainer(
            for: RecordingSession.self, ImportedSession.self, RecordingTranscriptSegment.self,
            RecordingSessionContent.self, ImportedSessionContent.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    @Test
    func newRecordingStoresItsContentOutsideItsRow() throws {
        let session = RecordingSession(duration: 1, micAudioURL: "/tmp/mic.wav", title: "S", transcriptData: blob)

        #expect(session.inlineTranscriptData == nil)
        #expect(session.content?.transcriptData == blob)
        #expect(session.transcriptData == blob)
    }

    @Test
    func contentStoredInTheRowIsReadUntilItIsMoved() throws {
        let session = insertRecordingWithInlineContent()

        #expect(session.content == nil)
        #expect(session.transcriptData == blob)
        #expect(session.originalTranscriptData == blob)
        #expect(session.hasInlineContent)
    }

    @Test
    func writingContentMovesWhatTheRowHeld() throws {
        let session = insertRecordingWithInlineContent()

        session.retranscriptData = Data("again".utf8)

        #expect(session.inlineTranscriptData == nil)
        #expect(session.inlineOriginalTranscriptData == nil)
        #expect(session.transcriptData == blob)
        #expect(session.originalTranscriptData == blob)
        #expect(session.retranscriptData == Data("again".utf8))
    }

    @Test
    func migrationMovesRecordingsAndImportsOnceAndSaves() throws {
        let recording = insertRecordingWithInlineContent()
        let imported = ImportedSession(duration: 1, title: "I", originalFileName: "a.m4a", originalFormat: "m4a")
        imported.inlineAiTransformationsData = blob
        container.mainContext.insert(imported)
        try container.mainContext.save()

        let first = try SessionContentMigration.moveInlineContent(in: container.mainContext)
        let second = try SessionContentMigration.moveInlineContent(in: container.mainContext)

        #expect(first == .init(recordingsMoved: 1, importsMoved: 1))
        #expect(second == .init(recordingsMoved: 0, importsMoved: 0))
        #expect(!container.mainContext.hasChanges)

        let reader = ModelContext(container)
        let id = recording.id
        let fetched = try #require(try reader.fetch(FetchDescriptor<RecordingSession>(predicate: #Predicate { $0.id == id })).first)
        #expect(fetched.inlineTranscriptData == nil)
        #expect(fetched.content?.transcriptData == blob)
        #expect(try reader.fetch(FetchDescriptor<ImportedSession>()).first?.aiTransformationsData == blob)
    }

    @Test
    func migrationLeavesSessionsWithNothingStoredAlone() throws {
        container.mainContext.insert(RecordingSession(duration: 1, micAudioURL: "/tmp/mic.wav", title: "S"))
        try container.mainContext.save()

        let result = try SessionContentMigration.moveInlineContent(in: container.mainContext)

        #expect(result == .init(recordingsMoved: 0, importsMoved: 0))
        #expect(try container.mainContext.fetchCount(FetchDescriptor<RecordingSessionContent>()) == 0)
    }

    @Test
    func contentIsSavedAndDeletedWithItsSession() throws {
        let session = RecordingSession(duration: 1, micAudioURL: "/tmp/mic.wav", title: "S")
        session.transcript = Transcript(fullText: "hello", segments: [], speakers: [])
        container.mainContext.insert(session)
        try container.mainContext.save()
        #expect(try container.mainContext.fetchCount(FetchDescriptor<RecordingSessionContent>()) == 1)

        container.mainContext.delete(session)
        try container.mainContext.save()

        #expect(try container.mainContext.fetchCount(FetchDescriptor<RecordingSessionContent>()) == 0)
    }

    @Test
    func transcriptSetOnAnUnsavedSessionIsReadBackAfterSaving() throws {
        let session = RecordingSession(duration: 1, micAudioURL: "/tmp/mic.wav", title: "S")
        session.transcript = Transcript(fullText: "hello", segments: [], speakers: [])
        container.mainContext.insert(session)
        try container.mainContext.save()

        let reader = ModelContext(container)
        let fetched = try reader.fetch(FetchDescriptor<RecordingSession>()).first
        #expect(fetched?.transcript?.fullText == "hello")
        #expect(fetched?.searchableText == "hello")
    }

    // MARK: Helpers

    private func insertRecordingWithInlineContent() -> RecordingSession {
        let session = RecordingSession(duration: 1, micAudioURL: "/tmp/mic.wav", title: "S")
        session.inlineTranscriptData = blob
        session.inlineOriginalTranscriptData = blob
        container.mainContext.insert(session)
        return session
    }
}
