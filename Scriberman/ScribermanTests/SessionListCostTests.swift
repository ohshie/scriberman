import Foundation
import SwiftData
import Testing
@testable import Scriberman

/// The session list is rebuilt on every switch, so its identifiers, its grouping and its fetch are
/// on the path of every click.
@MainActor
@Suite
struct SessionListCostTests {
    // MARK: Identifiers

    @Test
    func itemIdentifierIsItsKindAndUUID() {
        let session = makeRecording(createdAt: .now)

        #expect(JobsViewModel.SessionListItem.recording(session).id == .recording(session.id))
    }

    @Test
    func recordingAndImportWithTheSameUUIDAreDifferentItems() throws {
        let uuid = UUID()
        let recording = makeRecording(createdAt: .now)
        recording.id = uuid
        let imported = makeImported(createdAt: .now)
        imported.id = uuid

        #expect(JobsViewModel.SessionListItem.recording(recording) != .imported(imported))
    }

    // MARK: Sections cache

    @Test
    func sectionsAreComputedOnceForTheSameItemsOnTheSameDay() {
        var cache = SessionSectionsCache()
        let items = [JobsViewModel.SessionListItem.recording(makeRecording(createdAt: date(day: 28, hour: 9)))]
        var computed = 0
        let compute: ([JobsViewModel.SessionListItem]) -> [JobsViewModel.SessionDateSection] = { _ in
            computed += 1
            return []
        }

        _ = cache.sections(for: items, referenceDate: date(day: 28, hour: 10), calendar: calendar, compute: compute)
        _ = cache.sections(for: items, referenceDate: date(day: 28, hour: 23), calendar: calendar, compute: compute)

        #expect(computed == 1)
    }

    @Test
    func sectionsAreRecomputedWhenTheItemsChange() {
        var cache = SessionSectionsCache()
        let first = JobsViewModel.SessionListItem.recording(makeRecording(createdAt: date(day: 28, hour: 9)))
        let second = JobsViewModel.SessionListItem.recording(makeRecording(createdAt: date(day: 28, hour: 8)))
        var computed = 0
        let compute: ([JobsViewModel.SessionListItem]) -> [JobsViewModel.SessionDateSection] = { _ in
            computed += 1
            return []
        }

        _ = cache.sections(for: [first], referenceDate: date(day: 28, hour: 10), calendar: calendar, compute: compute)
        _ = cache.sections(for: [first, second], referenceDate: date(day: 28, hour: 10), calendar: calendar, compute: compute)

        #expect(computed == 2)
    }

    @Test
    func sectionsAreRecomputedOnANewDay() {
        var cache = SessionSectionsCache()
        let items = [JobsViewModel.SessionListItem.recording(makeRecording(createdAt: date(day: 28, hour: 9)))]
        var computed = 0
        let compute: ([JobsViewModel.SessionListItem]) -> [JobsViewModel.SessionDateSection] = { _ in
            computed += 1
            return []
        }

        _ = cache.sections(for: items, referenceDate: date(day: 28, hour: 23), calendar: calendar, compute: compute)
        _ = cache.sections(for: items, referenceDate: date(day: 29, hour: 0), calendar: calendar, compute: compute)

        #expect(computed == 2)
    }

    @Test
    func sectionsAreRecomputedWhenASessionDateChanges() {
        var cache = SessionSectionsCache()
        let session = makeRecording(createdAt: date(day: 28, hour: 9))
        let items = [JobsViewModel.SessionListItem.recording(session)]
        var computed = 0
        let compute: ([JobsViewModel.SessionListItem]) -> [JobsViewModel.SessionDateSection] = { _ in
            computed += 1
            return []
        }

        _ = cache.sections(for: items, referenceDate: date(day: 28, hour: 10), calendar: calendar, compute: compute)
        session.createdAt = date(day: 20, hour: 9)
        _ = cache.sections(for: items, referenceDate: date(day: 28, hour: 10), calendar: calendar, compute: compute)

        #expect(computed == 2)
    }

    // MARK: Fetch

    @Test
    func listFetchSkipsOnlyTheStoredBlobs() throws {
        let schema = Schema([RecordingSession.self, ImportedSession.self, RecordingTranscriptSegment.self])
        let recording = try #require(schema.entity(for: RecordingSession.self))
        let imported = try #require(schema.entity(for: ImportedSession.self))

        #expect(SessionListFetch.recordings.propertiesToFetch.count == recording.attributes.count - 5)
        #expect(SessionListFetch.imported.propertiesToFetch.count == imported.attributes.count - 3)
    }

    @Test
    func listFetchReturnsNewestFirstAndStillReadsTheTranscript() throws {
        let container = try ModelContainer(
            for: RecordingSession.self, ImportedSession.self, RecordingTranscriptSegment.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let writer = ModelContext(container)
        let older = makeRecording(createdAt: date(day: 20, hour: 9))
        let newer = makeRecording(createdAt: date(day: 28, hour: 9))
        newer.transcript = Transcript(fullText: "hello", segments: [], speakers: [])
        writer.insert(older)
        writer.insert(newer)
        try writer.save()

        let reader = ModelContext(container)
        let fetched = try reader.fetch(SessionListFetch.recordings)

        #expect(fetched.map(\.id) == [newer.id, older.id])
        #expect(fetched.first?.transcript?.fullText == "hello")
    }

    // MARK: Helpers

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    private func date(day: Int, hour: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour)) ?? .now
    }

    private func makeRecording(createdAt: Date) -> RecordingSession {
        RecordingSession(
            createdAt: createdAt,
            duration: 8,
            micAudioURL: "/tmp/audio.wav",
            mixdownURL: nil,
            title: "Session",
            status: .done
        )
    }

    private func makeImported(createdAt: Date) -> ImportedSession {
        ImportedSession(
            createdAt: createdAt,
            duration: 8,
            mixdownURL: "/tmp/imported.m4a",
            title: "Imported Session",
            originalFileName: "imported.m4a",
            originalFormat: "m4a",
            status: .done
        )
    }
}
