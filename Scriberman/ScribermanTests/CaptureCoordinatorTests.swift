import CoreAudio
import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import Scriberman

/// The capture coordinator over the fake Recording service and a stub participant.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CaptureCoordinatorTests {
    @MainActor
    struct Fixture {
        let recordingService: FakeRecordingService
        let participant: StubRecordingParticipant
        let workspaceService: MockWorkspaceService
        let permissionService: MockPermissionService
        let menuBarSettings: MenuBarSettings
        let coordinator: CaptureCoordinator
        let context: ModelContext
        let readiness: ReadinessState
        let cleanup: () -> Void

        @discardableResult
        func start(_ choice: CaptureChoice = CaptureChoice(title: "Call"), origin: CaptureCoordinator.StartOrigin = .window) async throws -> CaptureStart {
            try await coordinator.start(choice, origin: origin, context: context).get()
        }
    }

    @MainActor
    final class ReadinessState {
        var modelsReady = true
        var discardedPendingSessions = 0
    }

    static func makeFixture() throws -> Fixture {
        let recordingService = FakeRecordingService()
        let participant = StubRecordingParticipant()
        let workspaceService = MockWorkspaceService()
        let permissionService = MockPermissionService()
        permissionService.micStatus = .granted
        let suiteName = "CaptureCoordinatorTests-\(UUID().uuidString)"
        let userDefaults = try #require(UserDefaults(suiteName: suiteName))
        workspaceService.requireWritableResult = .success(participant.workspace)
        let container = try ModelContainer(
            for: RecordingSession.self, ImportedSession.self, RecordingTranscriptSegment.self, RecordingTag.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        recordingService.persistsSessionsIn = container
        let menuBarSettings = MenuBarSettings(userDefaults: userDefaults)
        let readiness = ReadinessState()
        let coordinator = CaptureCoordinator(
            recordingService: recordingService,
            participant: participant,
            workspaceService: workspaceService,
            permissionService: permissionService,
            menuBarSettings: menuBarSettings,
            modelsReady: { readiness.modelsReady }
        )
        coordinator.discardPendingSession = { readiness.discardedPendingSessions += 1 }
        return Fixture(
            recordingService: recordingService,
            participant: participant,
            workspaceService: workspaceService,
            permissionService: permissionService,
            menuBarSettings: menuBarSettings,
            coordinator: coordinator,
            context: ModelContext(container),
            readiness: readiness,
            cleanup: { userDefaults.removePersistentDomain(forName: suiteName) }
        )
    }

    private func makeFixture() throws -> Fixture { try Self.makeFixture() }

    /// Waits for `condition`, which a snapshot the coordinator has not read yet makes true.
    static func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<10_000 {
            if condition() { return true }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    // MARK: - Starting

    @Test
    func aStartRecordsTheChosenSessionAndReportsItAsCurrent() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let started = try await fixture.start(CaptureChoice(title: "Standup"))

        #expect(started.session.title == "Standup")
        #expect(fixture.coordinator.phase == .recording)
        #expect(fixture.coordinator.current?.id == started.session.id)
        #expect(fixture.coordinator.current?.title == "Standup")
        #expect(fixture.recordingService.requests.map(\.title) == ["Standup"])
        #expect(fixture.participant.started == [started.session.id])
    }

    @Test
    func theCurrentSessionStartsWhenCaptureStarted() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        try await fixture.start()

        #expect(fixture.coordinator.current?.startedAt == fixture.recordingService.snapshot.startedAt)
    }

    @Test
    func theServicesStartErrorGoesToTheParticipantAndTheStartReportsNotStarted() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.recordingService.startError = RecordingError.noAudioAtStart

        let result = await fixture.coordinator.start(CaptureChoice(title: "Call"), origin: .window, context: fixture.context)

        #expect(result.refusal == .notStarted)
        #expect(fixture.participant.notStarted.map { $0 as? RecordingError } == [.noAudioAtStart])
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.coordinator.current == nil)
    }

    @Test
    func aRequestThatCannotBeBuiltNeverReachesTheService() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.participant.requestError = WorkspaceError.notConfigured

        let result = await fixture.coordinator.start(CaptureChoice(title: "Call"), origin: .window, context: fixture.context)

        #expect(result.refusal == .notStarted)
        #expect(fixture.participant.notStarted.count == 1)
        #expect(fixture.recordingService.requests.isEmpty)
    }

    // MARK: - One recording at a time

    @Test
    func twoStartsAtOnceGiveOneSessionAndOneRefusal() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let coordinator = fixture.coordinator
        let context = fixture.context
        let first = Task { await coordinator.start(CaptureChoice(title: "First"), origin: .window, context: context).outcome }
        let second = Task { await coordinator.start(CaptureChoice(title: "Second"), origin: .api, context: context).outcome }
        let results = [await first.value, await second.value]

        #expect(results.compactMap(\.sessionID).count == 1)
        #expect(results.compactMap(\.refusal) == [.alreadyRecording])
        #expect(fixture.recordingService.requests.count == 1)
        #expect(try fixture.context.fetch(FetchDescriptor<RecordingSession>()).count == 1)
    }

    @Test
    func aStartWhileRecordingIsRefused() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()

        let quick = await fixture.coordinator.quickStart(origin: .menuBar, context: fixture.context)
        let api = await fixture.coordinator.start(CaptureChoice(title: "Second"), origin: .api, context: fixture.context)

        #expect(quick.refusal == .alreadyRecording)
        #expect(api.refusal == .alreadyRecording)
        #expect(fixture.readiness.discardedPendingSessions == 0)
        #expect(fixture.recordingService.requests.count == 1)
    }

    @Test
    func aStartWhileTheTranscriptIsSavedIsRefusedAndASecondStopJoinsTheFirst() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.participant.endGate = gate
        let started = try await fixture.start()

        let coordinator = fixture.coordinator
        let context = fixture.context
        let firstStop = Task { await coordinator.stop(context: context)?.id }
        await gate.waitUntilHolding()
        #expect(coordinator.phase == .stopping)
        #expect(coordinator.current?.id == started.session.id)

        let refused = await coordinator.start(CaptureChoice(title: "Next"), origin: .api, context: context)
        let secondStop = Task { await coordinator.stop(context: context)?.id }
        await gate.open()

        #expect(refused.refusal == .alreadyRecording)
        #expect(await firstStop.value == started.session.id)
        #expect(await secondStop.value == started.session.id)
        #expect(coordinator.phase == .idle)
        #expect(coordinator.current == nil)
        #expect(fixture.recordingService.requests.count == 1)
    }

    // MARK: - Stopping

    @Test
    func aStopReturnsTheSessionItsEndingNamesAndTheParticipantSavesToIt() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let started = try await fixture.start()

        let stopped = await fixture.coordinator.stop(context: fixture.context)

        #expect(stopped?.id == started.session.id)
        #expect(fixture.participant.endedSessionIDs == [started.session.id])
        #expect(fixture.participant.failedSessionIDs.isEmpty)
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.coordinator.current == nil)
    }

    @Test
    func theEndingsCaptureErrorReachesTheParticipant() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        fixture.recordingService.pendingError = .captureInterrupted(detail: "stream stopped")

        _ = await fixture.coordinator.stop(context: fixture.context)

        #expect(fixture.participant.endedErrors == [.captureInterrupted(detail: "stream stopped")])
    }

    @Test
    func aStopWhileIdleReturnsNoSession() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        #expect(await fixture.coordinator.stop(context: fixture.context) == nil)
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.participant.endedSessionIDs.isEmpty)
    }

    @Test
    func aStopWhileTheServiceStartsCancelsTheStart() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.recordingService.startGate = gate
        let coordinator = fixture.coordinator
        let context = fixture.context
        let start = Task { await coordinator.start(CaptureChoice(title: "Call"), origin: .window, context: context).refusal }
        await gate.waitUntilHolding()
        #expect(coordinator.phase == .starting)

        #expect(await coordinator.stop(context: context) == nil)

        #expect(await start.value == .notStarted)
        #expect(fixture.participant.notStarted.map { $0 is CancellationError } == [true])
        #expect(coordinator.phase == .idle)
    }

    @Test
    func aStopWhileTheStartIsPreparedKeepsItFromReachingTheService() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.participant.requestGate = gate
        let coordinator = fixture.coordinator
        let context = fixture.context
        let start = Task { await coordinator.start(CaptureChoice(title: "Call"), origin: .window, context: context).refusal }
        await gate.waitUntilHolding()
        #expect(coordinator.phase == .starting)

        #expect(await coordinator.stop(context: context) == nil)
        await gate.open()

        #expect(await start.value == .notStarted)
        #expect(fixture.recordingService.requests.isEmpty)
        #expect(coordinator.phase == .idle)
    }

    // MARK: - Fail-stop

    @Test
    func aFailStopSavesTheTranscriptThenShowsTheFailure() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let gate = AsyncGate()
        fixture.participant.endGate = gate
        let started = try await fixture.start()

        await fixture.recordingService.failStop()
        await gate.waitUntilHolding()
        #expect(fixture.coordinator.phase == .stopping)
        await gate.open()

        #expect(await Self.eventually { fixture.participant.log == ["ended", "failed"] })
        #expect(fixture.participant.endedSessionIDs == [started.session.id])
        #expect(fixture.participant.failedSessionIDs == [started.session.id])
        #expect(fixture.coordinator.phase == .idle)
    }

    // MARK: - Snapshot

    @Test
    func phaseElapsedLevelsAndMicrophoneComeFromTheLatestSnapshot() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        let device = CapturedMicDevice(uid: "mic-desk", name: "Desk Mic", isSystemDefault: false)

        fixture.recordingService.update {
            $0.elapsed = 12.7
            $0.levels = RecordingLevels(mic: 0.6, app: 0.3)
            $0.capturedMicrophone = .capturing(device)
        }

        #expect(await Self.eventually { fixture.coordinator.elapsedTime == 12 })
        #expect(fixture.coordinator.meterLevels.mic == 0.6)
        #expect(fixture.coordinator.meterLevels.app == 0.3)
        #expect(fixture.coordinator.capturedMicrophone == .capturing(device))
        #expect(fixture.coordinator.hasCapturedMicrophone)
    }

    @Test
    func aSwitchKeepsTheCapturedFlagAndANewRecordingClearsIt() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        let device = CapturedMicDevice(uid: "mic-desk", name: "Desk Mic", isSystemDefault: false)
        fixture.recordingService.update { $0.capturedMicrophone = .capturing(device) }
        #expect(await Self.eventually { fixture.coordinator.hasCapturedMicrophone })

        fixture.recordingService.update { $0.capturedMicrophone = .switching }
        #expect(await Self.eventually { fixture.coordinator.capturedMicrophone == .switching })
        #expect(fixture.coordinator.hasCapturedMicrophone)

        _ = await fixture.coordinator.stop(context: fixture.context)
        try await fixture.start()
        #expect(!fixture.coordinator.hasCapturedMicrophone)
        #expect(fixture.coordinator.capturedMicrophone == nil)
    }

    @Test
    func theParticipantSeesTheSnapshotsOfTheRecordingUnderWay() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()

        fixture.recordingService.update { $0.elapsed = 3 }

        #expect(await Self.eventually { fixture.participant.snapshots.last?.elapsed == 3 })
        #expect(fixture.participant.snapshots.allSatisfy { $0.phase == .recording })
    }

    @Test
    func aMicrophoneChoiceIsSentToTheService() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let mic = AudioInputDevice(id: 3, uid: "mic-desk", name: "Desk Mic")

        await fixture.coordinator.retargetMic(mic)
        await fixture.coordinator.retargetMic(nil)

        #expect(fixture.recordingService.retargets == [mic, nil])
    }

    // MARK: - Readiness

    @Test
    func anAPIStartIsRefusedWhenModelsAreMissing() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.readiness.modelsReady = false

        let result = await fixture.coordinator.start(CaptureChoice(title: "API"), origin: .api, context: fixture.context)

        #expect(result.refusal == .modelsMissing)
        #expect(fixture.recordingService.requests.isEmpty)
        #expect(fixture.coordinator.phase == .idle)
    }

    @Test
    func anAPIStartIsRefusedWithoutAWorkspace() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.workspaceService.requireWritableResult = .failure(.notConfigured)

        let result = await fixture.coordinator.start(CaptureChoice(title: "API"), origin: .api, context: fixture.context)

        #expect(result.refusal == .workspaceUnavailable)
        #expect(fixture.recordingService.requests.isEmpty)
    }

    @Test
    func anAPIStartIsRefusedWithoutMicrophonePermission() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.permissionService.micStatus = .denied

        let result = await fixture.coordinator.start(CaptureChoice(title: "API"), origin: .api, context: fixture.context)

        #expect(result.refusal == .permissionMissing)
        #expect(fixture.recordingService.requests.isEmpty)
    }

    @Test
    func windowAndMenuBarStartsRecordWhenModelsAreMissing() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.readiness.modelsReady = false

        try await fixture.start(origin: .window)
        _ = await fixture.coordinator.stop(context: fixture.context)
        _ = try await fixture.coordinator.quickStart(origin: .menuBar, context: fixture.context).get()

        #expect(fixture.recordingService.requests.count == 2)
    }

    // MARK: - What was captured

    @Test
    func theStartReportsMicrophoneOnlyWhenAppAudioFallsBack() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let mic = AudioInputDevice(id: 4, uid: "mic-usb", name: "USB Mic")
        let app = CapturedApp(bundleID: "com.example.call", name: "Call", pid: 40, icon: nil)
        fixture.recordingService.startFallsBackToMicOnly = true

        let started = try await fixture.start(CaptureChoice(title: "API", microphone: mic, app: app), origin: .api)

        #expect(started.capture == CaptureSources(microphoneUID: "mic-usb", appBundleID: nil, displayID: nil))
        #expect(fixture.recordingService.requests.map(\.app?.processID) == [40])
    }

    @Test
    func theStartReportsTheChosenMicrophoneAndApp() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let mic = AudioInputDevice(id: 4, uid: "mic-usb", name: "USB Mic")
        let app = CapturedApp(bundleID: "com.example.call", name: "Call", pid: 40, icon: nil)

        let started = try await fixture.start(CaptureChoice(title: "API", microphone: mic, app: app), origin: .api)

        #expect(started.capture == CaptureSources(microphoneUID: "mic-usb", appBundleID: "com.example.call", displayID: nil))
        #expect(fixture.coordinator.current?.capture == started.capture)
    }

    @Test
    func theStartReportsTheDefaultMicrophoneWhenTheChosenOneFails() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let mic = AudioInputDevice(id: 5, uid: "mic-gone", name: "Gone Mic")
        fixture.recordingService.startFallsBackToDefaultMic = true

        let started = try await fixture.start(CaptureChoice(title: "API", microphone: mic), origin: .api)

        #expect(started.capture == CaptureSources(microphoneUID: nil, appBundleID: nil, displayID: nil))
    }

    @Test
    func theStartReportsNoScreenWhenScreenCaptureDoesNotStart() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.recordingService.screenCaptured = false

        let started = try await fixture.start(CaptureChoice(title: "API", displayID: 77), origin: .api)

        #expect(fixture.recordingService.requests.first?.displayID == 77)
        #expect(started.capture.displayID == nil)
    }

    @Test
    func theStartReportsTheScreenWhenItIsCaptured() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let started = try await fixture.start(CaptureChoice(title: "API", displayID: 77), origin: .api)

        #expect(started.capture.displayID == 77)
    }

    // MARK: - Tags

    @Test
    func theChosenTagsAreAppliedAndReportedAsCurrent() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let tag = RecordingTag(name: "Work", colorHex: "336699")
        fixture.context.insert(tag)
        try fixture.context.save()

        let started = try await fixture.start(CaptureChoice(title: "Tagged", tagIDs: [tag.id]), origin: .api)

        #expect(started.session.tags.map(\.id) == [tag.id])
        #expect(fixture.coordinator.current?.tagIDs == [tag.id])
    }

    // MARK: - Quick start

    @Test
    func quickStartDiscardsThePendingSessionAndRecordsTheLastUsedMicrophoneAndAppUnderTheDefaultTitle() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.menuBarSettings.lastUsedMicUID = "mic-last"
        fixture.menuBarSettings.lastUsedAppBundleID = "com.example.last"

        let started = try await fixture.coordinator.quickStart(origin: .menuBar, context: fixture.context).get()

        #expect(fixture.readiness.discardedPendingSessions == 1)
        let asked = try #require(fixture.participant.quickStartChoices.first)
        #expect(asked.micDeviceUID == "mic-last")
        #expect(asked.appBundleID == "com.example.last")
        #expect(asked.title == "Untitled Session")
        #expect(started.session.title == "Untitled Session")
        #expect(fixture.recordingService.requests.first?.microphone?.uid == "mic-last")
    }

    @Test
    func anAPIQuickStartIsCheckedForReadiness() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        fixture.readiness.modelsReady = false

        let result = await fixture.coordinator.quickStart(origin: .api, context: fixture.context)

        #expect(result.refusal == .modelsMissing)
        #expect(fixture.recordingService.requests.isEmpty)
    }

    // MARK: - Observation

    /// Changes the levels and waits until the coordinator has read each one, so a negative
    /// assertion afterwards cannot pass because no snapshot was read.
    private func confirmSnapshots(_ fixture: Fixture, passes: Int = 5) async {
        for pass in 1...passes {
            let mic = Float(pass) / 10
            let app = Float(pass) / 20
            fixture.recordingService.update { $0.levels = RecordingLevels(mic: mic, app: app) }
            let levels = fixture.coordinator.meterLevels
            #expect(await Self.eventually { levels.mic == mic && levels.app == app })
        }
    }

    @Test
    func levelChangesNotifyNoReaderOfTheCoordinator() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        let coordinator = fixture.coordinator
        let readers = ObservationCounter {
            _ = coordinator.phase
            _ = coordinator.current
            _ = coordinator.elapsedTime
            _ = coordinator.capturedMicrophone
            _ = coordinator.hasCapturedMicrophone
            _ = coordinator.resumeFailureMessage
        }

        await confirmSnapshots(fixture)

        #expect(readers.count == 0)
    }

    @Test
    func startAndStopNotifyReadersOfThePhase() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let phaseReaders = ObservationCounter { _ = fixture.coordinator.phase }

        try await fixture.start()
        #expect(phaseReaders.count >= 1)
        let afterStart = phaseReaders.count
        _ = await fixture.coordinator.stop(context: fixture.context)

        #expect(phaseReaders.count > afterStart)
        #expect(fixture.coordinator.phase == .idle)
    }

    @Test
    func elapsedTimeNotifiesReadersOnlyWhenTheWholeSecondChanges() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        let elapsedReaders = ObservationCounter { _ = fixture.coordinator.elapsedTime }

        fixture.recordingService.update { $0.elapsed = 0.4 }
        await confirmSnapshots(fixture)
        fixture.recordingService.update { $0.elapsed = 0.9 }
        await confirmSnapshots(fixture)

        #expect(elapsedReaders.count == 0)
        #expect(fixture.coordinator.elapsedTime == 0)

        fixture.recordingService.update { $0.elapsed = 1.1 }
        #expect(await Self.eventually { fixture.coordinator.elapsedTime == 1 })
        #expect(elapsedReaders.count >= 1)
    }

    @Test
    func aSecondRecordingsElapsedTimeStartsFromZero() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try await fixture.start()
        fixture.recordingService.update { $0.elapsed = 90 }
        #expect(await Self.eventually { fixture.coordinator.elapsedTime == 90 })
        _ = await fixture.coordinator.stop(context: fixture.context)

        try await fixture.start()

        #expect(fixture.coordinator.elapsedTime == 0)
    }

    // MARK: - Recording timer

    @Test
    func theRecordingTimerShowsElapsedTimeWhileRecording() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let session = RecordingSession(createdAt: .now, duration: 3_600, micAudioURL: "/tmp/mic.wav", title: "Saved", status: .recording)
        try await fixture.start()
        fixture.recordingService.update { $0.elapsed = 42 }
        #expect(await Self.eventually { fixture.coordinator.elapsedTime == 42 })

        #expect(RecordingTimerView.displayedDuration(coordinator: fixture.coordinator, session: session) == 42)
    }

    @Test
    func theRecordingTimerShowsTheSavedDurationWhenNotRecording() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let session = RecordingSession(createdAt: .now, duration: 125, micAudioURL: "/tmp/mic.wav", title: "Saved", status: .done)

        #expect(RecordingTimerView.displayedDuration(coordinator: fixture.coordinator, session: session) == 125)
    }
}

private extension Result where Success == CaptureStart, Failure == CaptureCoordinator.StartError {
    var refusal: CaptureCoordinator.StartError? {
        if case .failure(let error) = self { return error }
        return nil
    }

    /// The result reduced to values that can leave the main actor.
    var outcome: StartOutcome {
        switch self {
        case .success(let started): StartOutcome(sessionID: started.session.id, refusal: nil)
        case .failure(let error): StartOutcome(sessionID: nil, refusal: error)
        }
    }
}

private struct StartOutcome: Sendable {
    let sessionID: UUID?
    let refusal: CaptureCoordinator.StartError?
}

/// A live transcriber whose stop waits to be released, so a test can act while a stop is under way.
actor GatedStopLiveTranscriber: LiveTranscribing {
    private var results: AsyncStream<TranscriptSegment>.Continuation?
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var stopWaiter: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    private var isStopping = false

    func prepare(workspace: Workspace, config: LiveTranscriptionPipelineSettings) async {}
    func start(workspace: Workspace, config: LiveTranscriptionPipelineSettings, resultContinuation: AsyncStream<TranscriptSegment>.Continuation) async throws {
        results = resultContinuation
        startWaiter?.resume()
        startWaiter = nil
    }
    func process(_ chunk: LiveAudioChunk, anchor: HostNanoseconds?) async {}
    func waitUntilStarted() async {
        if results != nil { return }
        await withCheckedContinuation { startWaiter = $0 }
    }
    func waitUntilStopping() async {
        if isStopping { return }
        await withCheckedContinuation { stopWaiter = $0 }
    }
    func releaseStop() {
        release?.resume()
        release = nil
    }
    func stop() async -> LiveSessionResult {
        isStopping = true
        stopWaiter?.resume()
        stopWaiter = nil
        await withCheckedContinuation { release = $0 }
        results?.finish()
        return LiveSessionResult(segments: [])
    }
}

/// A live transcriber that does nothing, so a test's recording never loads models.
actor IdleLiveTranscriber: LiveTranscribing {
    private var results: AsyncStream<TranscriptSegment>.Continuation?

    func prepare(workspace: Workspace, config: LiveTranscriptionPipelineSettings) async {}
    func start(workspace: Workspace, config: LiveTranscriptionPipelineSettings, resultContinuation: AsyncStream<TranscriptSegment>.Continuation) async throws {
        results = resultContinuation
    }
    func process(_ chunk: LiveAudioChunk, anchor: HostNanoseconds?) async {}
    func stop() async -> LiveSessionResult {
        results?.finish()
        return LiveSessionResult(segments: [])
    }
}

/// Counts how often observers of one value are told it changed. `withObservationTracking`
/// fires once per registration, so the counter re-arms after every notification.
@MainActor
final class ObservationCounter {
    private(set) var count = 0
    private let read: @MainActor () -> Void

    init(_ read: @escaping @MainActor () -> Void) {
        self.read = read
        arm()
    }

    private func arm() {
        withObservationTracking {
            read()
        } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.count += 1 }
            Task { @MainActor in self?.arm() }
        }
    }
}
