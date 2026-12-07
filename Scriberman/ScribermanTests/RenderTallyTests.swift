import Foundation
import Testing
@testable import Scriberman

@Suite
struct RenderTallyTests {
    @Test
    func busyWindowIsSummarisedWhenTheNextEventClosesIt() {
        var tally = RenderTally(window: 10, threshold: 3)
        #expect(tally.record("body.A", at: 0) == nil)
        #expect(tally.record("body.A", at: 1) == nil)
        #expect(tally.record("save.updated:RecordingSession", at: 2) == nil)
        #expect(tally.record("body.A", at: 3) == nil)

        let summary = tally.record("body.A", at: 10)

        #expect(summary == RenderTally.Summary(
            seconds: 10,
            counts: ["body.A": 3, "save.updated:RecordingSession": 1]
        ))
        #expect(summary?.line == "body.A=3 save.updated:RecordingSession=1")
    }

    @Test
    func quietWindowIsDropped() {
        var tally = RenderTally(window: 10, threshold: 3)
        _ = tally.record("body.A", at: 0)
        _ = tally.record("body.A", at: 1)

        #expect(tally.record("body.A", at: 11) == nil)
    }

    @Test
    func nonBodyEventsDoNotCountTowardTheThreshold() {
        var tally = RenderTally(window: 10, threshold: 2)
        _ = tally.record("player.tick", at: 0)
        _ = tally.record("player.tick", at: 1)
        _ = tally.record("player.tick", at: 2)

        #expect(tally.record("body.A", at: 10) == nil)
    }

    @Test
    func eventClosingAWindowStartsTheNextOne() {
        var tally = RenderTally(window: 10, threshold: 2)
        _ = tally.record("body.A", at: 0)
        _ = tally.record("body.A", at: 1)
        _ = tally.record("body.B", at: 10)
        _ = tally.record("body.B", at: 11)

        let summary = tally.record("body.B", at: 20)

        #expect(summary?.counts == ["body.B": 2])
    }
}
