import Foundation
import SwiftData
import Testing
@testable import Scriberman

/// Pause and resume through the capture coordinator, over the fake Recording service.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CaptureCoordinatorPauseTests {
    private typealias Fixture = CaptureCoordinatorTests.Fixture

    private func makeFixture() throws -> Fixture { try CaptureCoordinatorTests.makeFixture() }

    // MARK: - Recording

    @Test
    func pauseAndResumeFromRecording() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let started = try await fixture.start()

        #expect(await fixture.coordinator.pause().succeeded)
        #expect(fixture.coordinator.phase == .paused)
        #expect(fixture.coordinator.current?.id == started.session.id)
        #expect(fixture.coordinator.hasRecording)
        #expect(fixture.recordingService.pauseCallCount == 1)

        #expect(await fixture.coordinator.resume().succeeded)
        #expect(fixture.coordinator.phase == .recording)
        #expect(fixture.recordingService.resumeCallCount == 1)
    }

    @Test
    func resumeWhileRecordingSucceedsAndChangesNothing() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()

        #expect(await fixture.coordinator.resume().succeeded)
        #expect(fixture.coordinator.phase == .recording)
    }

    @Test
    func pauseWhilePausedSucceedsAndChangesNothing() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        _ = await fixture.coordinator.pause()

        #expect(await fixture.coordinator.pause().succeeded)
        #expect(fixture.coordinator.phase == .paused)
    }

    /// A resume or stop during the pause's wait for microphone audio cancels the pause.
    @Test
    func aPauseThatDoesNotTakeEffectIsRefused() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        fixture.recordingService.pauseTakesEffect = false

        #expect(await fixture.coordinator.pause().failure == .notRecording)
        #expect(fixture.coordinator.phase == .recording)
    }

    @Test
    func stopWhilePausedSavesTheSession() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let started = try await fixture.start()
        _ = await fixture.coordinator.pause()

        let stopped = await fixture.coordinator.stop(context: fixture.context)

        #expect(stopped?.id == started.session.id)
        #expect(fixture.coordinator.phase == .idle)
        #expect(!fixture.coordinator.hasRecording)
    }

    // MARK: - Starting, stopping, idle

    @Test
    func pauseAndResumeAreRefusedWhileIdle() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        #expect(await fixture.coordinator.pause().failure == .notRecording)
        #expect(await fixture.coordinator.resume().failure == .notRecording)
        #expect(fixture.recordingService.calls.isEmpty)
        #expect(fixture.coordinator.phase == .idle)
    }

    @Test
    func pauseAndResumeAreRefusedWhileStarting() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.recordingService.startGate = gate
        let coordinator = fixture.coordinator
        let context = fixture.context
        let start = Task { await coordinator.start(CaptureChoice(title: "Starting"), origin: .window, context: context).succeeded }
        await gate.waitUntilHolding()
        #expect(coordinator.phase == .starting)

        #expect(await coordinator.pause().failure == .notRecording)
        #expect(await coordinator.resume().failure == .notRecording)
        await gate.open()
        #expect(await start.value)
        #expect(fixture.recordingService.calls.isEmpty)
        #expect(coordinator.phase == .recording)
    }

    @Test
    func pauseAndResumeAreRefusedWhileStopping() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.participant.endGate = gate
        try await fixture.start()
        _ = await fixture.coordinator.pause()
        let coordinator = fixture.coordinator
        let context = fixture.context
        let stop = Task { await coordinator.stop(context: context)?.id }
        await gate.waitUntilHolding()
        #expect(coordinator.phase == .stopping)

        #expect(await coordinator.pause().failure == .notRecording)
        #expect(await coordinator.resume().failure == .notRecording)
        await gate.open()
        #expect(await stop.value != nil)
        #expect(fixture.recordingService.calls == ["pause", "stop"])
    }

    // MARK: - Resume failure

    @Test
    func aFailedResumeStaysPausedWithItsErrorAndARetryClearsIt() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        _ = await fixture.coordinator.pause()
        fixture.recordingService.resumeError = RecordingResumeError.captureNotRestarted

        #expect(await fixture.coordinator.resume().failure == .resumeFailed)
        #expect(fixture.coordinator.phase == .paused)
        #expect(fixture.coordinator.resumeFailureMessage == "Recording could not be resumed.")

        fixture.recordingService.resumeError = nil
        #expect(await fixture.coordinator.resume().succeeded)
        #expect(fixture.coordinator.phase == .recording)
        #expect(fixture.coordinator.resumeFailureMessage == nil)
    }

    @Test
    func theResumeFailureIsForgottenWhenTheRecordingEnds() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        _ = await fixture.coordinator.pause()
        fixture.recordingService.resumeError = RecordingResumeError.captureNotRestarted
        _ = await fixture.coordinator.resume()

        _ = await fixture.coordinator.stop(context: fixture.context)

        #expect(fixture.coordinator.resumeFailureMessage == nil)
    }

    // MARK: - Elapsed time and meters

    @Test
    func elapsedTimeIsTheSnapshotElapsedWhilePaused() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        fixture.recordingService.update { $0.elapsed = 10 }
        #expect(await CaptureCoordinatorTests.eventually { fixture.coordinator.elapsedTime == 10 })

        _ = await fixture.coordinator.pause()
        fixture.recordingService.update { $0.elapsed = 12 }
        #expect(await CaptureCoordinatorTests.eventually { fixture.coordinator.elapsedTime == 12 })
    }

    @Test
    func meterLevelsReadZeroWhilePaused() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        fixture.recordingService.update { $0.levels = RecordingLevels(mic: 0.6, app: 0.4) }
        #expect(await CaptureCoordinatorTests.eventually { fixture.coordinator.meterLevels.mic > 0 })

        _ = await fixture.coordinator.pause()
        #expect(fixture.coordinator.meterLevels.mic == 0)
        #expect(fixture.coordinator.meterLevels.app == 0)

        _ = await fixture.coordinator.resume()
        #expect(fixture.coordinator.meterLevels.mic == 0.6)
    }

    // MARK: - Toggle

    /// The app's pause/resume controls are one toggle: it pauses a running recording and resumes a
    /// paused one.
    @Test
    func toggleAlternatesBetweenPauseAndResume() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()

        #expect(await fixture.coordinator.pauseOrResume().succeeded)
        #expect(fixture.coordinator.phase == .paused)
        #expect(await fixture.coordinator.pauseOrResume().succeeded)
        #expect(fixture.coordinator.phase == .recording)
        #expect(fixture.recordingService.pauseCallCount == 1)
        #expect(fixture.recordingService.resumeCallCount == 1)
    }

    @Test
    func toggleIsRefusedWithNoRecording() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        #expect(await fixture.coordinator.pauseOrResume().failure == .notRecording)
    }

    // MARK: - Phase

    @Test(arguments: [
        (CaptureCoordinator.Phase.idle, false),
        (.starting, false),
        (.recording, true),
        (.paused, true),
        (.stopping, false),
    ])
    func onlyARunningOrPausedRecordingCanBePausedOrResumed(phase: CaptureCoordinator.Phase, expected: Bool) {
        #expect(phase.canPauseOrResume == expected)
    }
}

private extension Result where Failure == CaptureCoordinator.TransitionError {
    var succeeded: Bool {
        if case .success = self { return true }
        return false
    }

    var failure: CaptureCoordinator.TransitionError? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

private extension Result where Success == CaptureStart, Failure == CaptureCoordinator.StartError {
    var succeeded: Bool {
        if case .success = self { return true }
        return false
    }
}
