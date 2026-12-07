import Foundation
import Testing
@testable import Scriberman

@Suite
struct MainThreadBusyTrackerTests {
    @Test
    func longIterationIsReportedWhenTheNextWakeComesAfterAGap() {
        var tracker = MainThreadBusyTracker(mergeGap: 0.05, threshold: 0.25)
        #expect(tracker.wake(at: 0) == nil)
        tracker.record("shell.selectionChanged")
        tracker.record("body.TranscriptDetailView")
        tracker.sleep(at: 0.4)

        let span = tracker.wake(at: 1)

        #expect(span == MainThreadBusyTracker.Span(
            busy: 0.4,
            wall: 0.4,
            counts: ["shell.selectionChanged": 1, "body.TranscriptDetailView": 1]
        ))
    }

    @Test
    func iterationsSeparatedByShortWaitsAddUpToOneSpan() {
        var tracker = MainThreadBusyTracker(mergeGap: 0.05, threshold: 0.25)
        _ = tracker.wake(at: 0)
        tracker.sleep(at: 0.25)
        #expect(tracker.wake(at: 0.265625) == nil)
        tracker.record("body.AppShellView")
        tracker.sleep(at: 0.515625)

        let span = tracker.wake(at: 2)

        #expect(span?.busy == 0.5)
        #expect(span?.wall == 0.515625)
        #expect(span?.counts == ["body.AppShellView": 1])
    }

    @Test
    func shortSpanIsDropped() {
        var tracker = MainThreadBusyTracker(mergeGap: 0.05, threshold: 0.25)
        _ = tracker.wake(at: 0)
        tracker.record("body.JobsView")
        tracker.sleep(at: 0.1)

        #expect(tracker.wake(at: 1) == nil)
    }

    @Test
    func eventsOfADroppedSpanDoNotCarryIntoTheNext() {
        var tracker = MainThreadBusyTracker(mergeGap: 0.05, threshold: 0.25)
        _ = tracker.wake(at: 0)
        tracker.record("body.JobsView")
        tracker.sleep(at: 0.1)
        _ = tracker.wake(at: 1)
        tracker.record("player.load")
        tracker.sleep(at: 1.5)

        #expect(tracker.wake(at: 3)?.counts == ["player.load": 1])
    }

    @Test
    func lineListsBusiestEventsFirst() {
        let span = MainThreadBusyTracker.Span(
            busy: 1.234,
            wall: 2.5,
            counts: ["player.load": 1, "body.AppShellView": 3]
        )

        #expect(span.line == "busy 1.23 s of 2.50 s: body.AppShellView=3 player.load=1")
    }
}
