import Foundation
import Testing
@testable import Scriberman

struct SessionCaveatTests {
    private static let end = Date(timeIntervalSince1970: 1_800_000_000)
    private static let hour: TimeInterval = 3_600

    private func makeSession(status: RecordingStatus = .done) -> RecordingSession {
        RecordingSession(
            createdAt: Self.end.addingTimeInterval(-90),
            duration: 90,
            micAudioURL: "/tmp/audio.wav",
            mixdownURL: nil,
            title: "Session",
            status: status
        )
    }

    // MARK: - Wording

    /// The wording is the row's, unchanged.
    @Test
    func caveatTextKeepsTheRowWording() {
        #expect(SessionCaveat.screenRecordingFailed.text == "Screen recording failed")
        #expect(SessionCaveat.captureInterrupted.text == "Capture was interrupted and resumed")
        #expect(SessionCaveat.segmentsMayBeMissing.text == "Recorded, but some segments may be missing")
        #expect(SessionCaveat.screenVideoFinalizationFailed.text == "Errors in screen recording occurred")
    }

    // MARK: - Which caveats a session has

    @Test
    func aCleanRecordingHasNoCaveats() {
        #expect(makeSession().caveats.isEmpty)
    }

    /// The four conditions are independent: a recording that hit all of them shows all of them,
    /// in the row's order.
    @Test
    func allFourCaveatsAppearTogetherInRowOrder() {
        let session = makeSession()
        session.screenCaptureWarning = "Screen recording failed — the display may have been off."
        session.captureInterruptionCount = 2
        session.captureWriteFailureCount = 1
        session.screenMuxState = ScreenMuxState.failed.rawValue
        #expect(session.caveats == [
            .screenRecordingFailed,
            .captureInterrupted,
            .segmentsMayBeMissing,
            .screenVideoFinalizationFailed,
        ])
    }

    @Test
    func eachConditionAddsOnlyItsOwnCaveat() {
        let screen = makeSession()
        screen.screenCaptureWarning = "warning"
        #expect(screen.caveats == [.screenRecordingFailed])

        let interrupted = makeSession()
        interrupted.captureInterruptionCount = 1
        #expect(interrupted.caveats == [.captureInterrupted])

        let partial = makeSession()
        partial.partiallyCoveredSources = ["app"]
        #expect(partial.caveats == [.segmentsMayBeMissing])

        let mux = makeSession()
        mux.screenMuxState = ScreenMuxState.failed.rawValue
        #expect(mux.caveats == [.screenVideoFinalizationFailed])
    }

    /// The anchor is the end of the recording, not its start.
    @Test
    func recordingEndIsTheStartPlusTheDuration() {
        #expect(makeSession().recordingEnd == Self.end)
    }

    // MARK: - Fade

    private func opacity(after elapsed: TimeInterval, isRecording: Bool = false) -> Double? {
        SessionCaveat.rowOpacity(
            recordingEnd: Self.end,
            now: Self.end.addingTimeInterval(elapsed),
            isRecording: isRecording
        )
    }

    @Test
    func fullyOpaqueWhenTheRecordingHasJustEnded() {
        #expect(opacity(after: 0) == 1)
    }

    @Test
    func halfwayThroughTheDayIsHalfOpaque() throws {
        let value = try #require(opacity(after: 12 * Self.hour))
        #expect(abs(value - 0.5) < 0.000_1)
    }

    @Test
    func justUnderADayIsStillShownButNearlyTransparent() throws {
        let value = try #require(opacity(after: 24 * Self.hour - 60))
        #expect(value > 0)
        #expect(value < 0.001)
    }

    @Test
    func aDayAfterTheEndTheCaveatsAreGone() {
        #expect(opacity(after: 24 * Self.hour) == nil)
        #expect(opacity(after: 30 * 24 * Self.hour) == nil)
    }

    /// A clock that reads earlier than the recording's end never makes the caveats brighter than
    /// full.
    @Test
    func beforeTheEndIsFullyOpaque() {
        #expect(opacity(after: -Self.hour) == 1)
    }

    @Test
    func fullyOpaqueWhileRecording() {
        #expect(opacity(after: 0, isRecording: true) == 1)
        #expect(opacity(after: 12 * Self.hour, isRecording: true) == 1)
        #expect(opacity(after: 48 * Self.hour, isRecording: true) == 1)
    }

    // MARK: - Session-view reminder

    @Test
    func noReminderWithoutCaveats() {
        #expect(SessionCaveat.reminderText(for: []) == nil)
    }

    @Test
    func theReminderListsTheCaveatsOnePerLine() {
        let text = SessionCaveat.reminderText(for: [.captureInterrupted, .screenVideoFinalizationFailed])
        #expect(text == "Capture was interrupted and resumed\nErrors in screen recording occurred")
    }

    // MARK: - Session-view popover

    /// The screen caveat shows the full message the session saved.
    @Test
    func thePopoverUsesTheStoredScreenWarning() {
        let lines = SessionCaveat.popoverLines(
            for: [.screenRecordingFailed],
            screenCaptureWarning: "Screen recording failed — the display may have been off."
        )
        #expect(lines == ["Screen recording failed — the display may have been off."])
    }

    @Test
    func thePopoverFallsBackToTheRowTextForAnEmptyScreenWarning() {
        for warning in [nil, "", "  \n"] as [String?] {
            let lines = SessionCaveat.popoverLines(for: [.screenRecordingFailed], screenCaptureWarning: warning)
            #expect(lines == ["Screen recording failed"])
        }
    }

    /// Every other caveat keeps its row text, and the lines follow the caveats' order.
    @Test
    func thePopoverListsEveryCaveatInOrder() {
        let lines = SessionCaveat.popoverLines(
            for: SessionCaveat.allCases,
            screenCaptureWarning: "The display was off."
        )
        #expect(lines == [
            "The display was off.",
            "Capture was interrupted and resumed",
            "Recorded, but some segments may be missing",
            "Errors in screen recording occurred",
        ])
    }

    @Test
    func theSessionGivesThePopoverItsOwnWarning() {
        let session = makeSession()
        session.screenCaptureWarning = "The display was off."
        session.captureInterruptionCount = 1
        #expect(session.caveatPopoverLines == ["The display was off.", "Capture was interrupted and resumed"])
    }

    // MARK: - Call sites

    private func uiSource(_ fileName: String) throws -> String {
        let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return try String(contentsOf: testsDirectory.appendingPathComponent("../UI/\(fileName)"), encoding: .utf8)
    }

    /// The row takes its caveats and their wording from `SessionCaveat`, so the row and the
    /// session view cannot drift apart.
    @Test(.tags(.sourceLint))
    func theRowRendersTheSharedCaveats() throws {
        let row = try uiSource("RecordingSessionRow.swift")
        #expect(row.contains("session.caveats"))
        #expect(row.contains("Label(caveat.text, systemImage: \"exclamationmark.triangle.fill\")"))
        #expect(!row.contains("Label(\"Screen recording failed\""))
        #expect(!row.contains("Label(\"Capture was interrupted and resumed\""))
        #expect(!row.contains("Label(\"Recorded, but some segments may be missing\""))
        #expect(!row.contains("Label(\"Errors in screen recording occurred\""))
    }

    /// The fade re-evaluates on a coarse schedule, with no per-frame animation.
    @Test(.tags(.sourceLint))
    func theRowFadesOnAMinuteTimeline() throws {
        let row = try uiSource("RecordingSessionRow.swift")
        #expect(row.contains("TimelineView(.everyMinute)"))
        #expect(row.contains("SessionCaveat.rowOpacity("))
        #expect(!row.contains("TimelineView(.animation"))
    }

    /// A caveat is not a failure: orange, never the error look.
    @Test(.tags(.sourceLint))
    func rowCaveatsAreNotShownAsErrors() throws {
        let row = try uiSource("RecordingSessionRow.swift")
        let start = try #require(row.range(of: "Label(caveat.text"))
        let block = row[start.lowerBound...].prefix(300)
        #expect(block.contains(".foregroundStyle(.orange)"))
        #expect(!block.contains("xmark"))
        #expect(!block.contains(".red"))
    }

    /// The header reminder: a plain button showing an orange triangle, with the caveats as its
    /// tooltip and accessibility label, that opens a popover listing them.
    @Test(.tags(.sourceLint))
    func theHeaderShowsACaveatReminder() throws {
        let detail = try uiSource("TranscriptDetailView.swift")
        #expect(detail.contains("SessionCaveat.reminderText(for:"))
        let start = try #require(detail.range(of: "if let caveatReminder"))
        let block = detail[start.lowerBound...].prefix(900)
        #expect(block.contains("Button {"))
        #expect(block.contains("Image(systemName: \"exclamationmark.triangle.fill\")"))
        #expect(block.contains(".foregroundStyle(.orange)"))
        #expect(block.contains(".buttonStyle(.plain)"))
        #expect(block.contains(".help(caveatReminder)"))
        #expect(block.contains(".accessibilityLabel(caveatReminder)"))
        #expect(block.contains(".popover(isPresented: $isShowingCaveats"))
    }

    /// The popover lists the session's lines, each as an orange triangle label.
    @Test(.tags(.sourceLint))
    func thePopoverRendersTheCaveatLines() throws {
        let detail = try uiSource("TranscriptDetailView.swift")
        #expect(detail.contains(".caveatPopoverLines"))
        let start = try #require(detail.range(of: "Label(line, systemImage: \"exclamationmark.triangle.fill\")"))
        let block = detail[start.lowerBound...].prefix(200)
        #expect(block.contains(".foregroundStyle(.orange)"))
    }
}
