import AVFoundation
import CoreAudio
import Foundation
import ScreenCaptureKit
import SwiftData
import Testing
@testable import Scriberman

/// Pause and resume on `RecordingService`, with audio delivered through the capture handlers the
/// service itself created.
struct RecordingServicePauseTests {
    private static let before: Float = 0.25
    private static let paused: Float = 0.9
    private static let after: Float = -0.25

    // MARK: - Fixture

    /// Wall and host time of the recording under test, moved by hand.
    private final class ManualTime: @unchecked Sendable {
        private let lock = NSLock()
        private var millis: UInt64 = 0
        private static let hostBase: UInt64 = 1_000_000_000_000
        private static let dateBase = Date(timeIntervalSince1970: 1_774_708_200)

        func advance(ms: UInt64) { lock.withLock { millis += ms } }
        var host: HostNanoseconds {
            HostNanoseconds(nanoseconds: Self.hostBase + lock.withLock { millis } * 1_000_000)
        }
        var date: Date { Self.dateBase.addingTimeInterval(Double(lock.withLock { millis }) / 1_000) }
    }

    /// Holds one operation at a chosen suspension point until the test releases it.
    private final class Suspender: @unchecked Sendable {
        enum Point: Sendable { case captureStart, streamUpdate, streamStop }
        private let lock = NSLock()
        private var armed: [Point] = []
        private var waiting: CheckedContinuation<Void, Never>?
        private var isHolding = false

        func arm(_ point: Point) { lock.withLock { armed = [point] } }
        /// Holds each point once, in this order.
        func arm(_ points: [Point]) { lock.withLock { armed = points } }

        func checkpoint(_ point: Point) async {
            let hold = lock.withLock {
                guard armed.first == point else { return false }
                armed.removeFirst()
                isHolding = true
                return true
            }
            guard hold else { return }
            await withCheckedContinuation { continuation in
                lock.withLock { waiting = continuation }
            }
        }

        /// Waits until an operation is held, or times out.
        func waitUntilHolding() async -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if lock.withLock({ isHolding && waiting != nil }) { return true }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return false
        }

        func release() {
            let continuation = lock.withLock {
                let continuation = waiting
                waiting = nil
                isHolding = false
                return continuation
            }
            continuation?.resume()
        }
    }

    /// Runs `onStop` while the stream stops, when a real stream still drains queued buffers.
    private final class StubStream: UnifiedCaptureStreaming, @unchecked Sendable {
        let onStopping: @Sendable () async -> Void
        let onStop: @Sendable () -> Void
        let onUpdate: @Sendable (String?) async throws -> Void
        private let lock = NSLock()
        private var _isStopped = false
        var isStopped: Bool { lock.withLock { _isStopped } }
        init(
            onStopping: @escaping @Sendable () async -> Void = {},
            onStop: @escaping @Sendable () -> Void,
            onUpdate: @escaping @Sendable (String?) async throws -> Void
        ) {
            self.onStopping = onStopping
            self.onStop = onStop
            self.onUpdate = onUpdate
        }
        func addStreamOutput(_: SCStreamOutput, type _: SCStreamOutputType, sampleHandlerQueue _: DispatchQueue?) throws {}
        func startCapture() async throws {}
        func stopCapture() async throws {
            await onStopping()
            onStop()
            lock.withLock { _isStopped = true }
        }
        func updateConfiguration(_ configuration: SCStreamConfiguration) async throws {
            try await onUpdate(configuration.microphoneCaptureDeviceID)
        }
    }

    private struct StubFailure: Error {}

    /// Stands in for the service's snapshot sleep: each sleep waits until the test ticks.
    private final class Ticker: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Void, any Error>?
        private var cancelled = false
        private var _requested: [Duration] = []
        /// Every interval the service asked to sleep for, oldest first.
        var requested: [Duration] { lock.withLock { _requested } }
        var isSleeping: Bool { lock.withLock { waiting != nil } }

        func sleep(_ duration: Duration) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let alreadyCancelled = lock.withLock {
                        _requested.append(duration)
                        if cancelled { cancelled = false; return true }
                        waiting = continuation
                        return false
                    }
                    if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let continuation = lock.withLock {
                    let continuation = waiting
                    waiting = nil
                    if continuation == nil { cancelled = true }
                    return continuation
                }
                continuation?.resume(throwing: CancellationError())
            }
        }

        /// Ends the current sleep. False when nothing is sleeping.
        @discardableResult
        func tick() -> Bool {
            let continuation = lock.withLock {
                let continuation = waiting
                waiting = nil
                return continuation
            }
            continuation?.resume()
            return continuation != nil
        }
    }

    /// Stands in for the sleep between a pause's checks for the first microphone audio. Each sleep
    /// lasts 1 ms unless `holdsSleeps` is set, in which case it waits for `ticker`. A wait that
    /// never ends records an issue, so a test that pauses before any microphone audio fails
    /// instead of hanging.
    private final class PauseWait: @unchecked Sendable {
        let ticker = Ticker()
        private let lock = NSLock()
        private var _holdsSleeps = false
        private var sleeps = 0
        var holdsSleeps: Bool {
            get { lock.withLock { _holdsSleeps } }
            set { lock.withLock { _holdsSleeps = newValue } }
        }

        func sleep(_ duration: Duration) async throws {
            if holdsSleeps { return try await ticker.sleep(duration) }
            let count = lock.withLock { sleeps += 1; return sleeps }
            if count > 3_000 {
                Issue.record("A pause waited for microphone audio that never came")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Collects every event one subscription to the service's events receives.
    private final class SnapshotRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [RecordingEvent] = []
        private var task: Task<Void, Never>?
        var events: [RecordingEvent] { lock.withLock { _events } }
        var snapshots: [RecordingSnapshot] {
            events.compactMap { if case .snapshot(let snapshot) = $0 { snapshot } else { nil } }
        }
        var endings: [RecordingEnding] {
            events.compactMap { if case .ending(let ending) = $0 { ending } else { nil } }
        }
        var phases: [RecordingPhase] { snapshots.map(\.phase) }

        /// `onEnding` runs as each ending is received, before the next event is read.
        init(_ events: AsyncStream<RecordingEvent>, onEnding: (@Sendable (RecordingEnding) -> Void)? = nil) {
            task = Task { [weak self] in
                for await event in events {
                    if case .ending(let ending) = event { onEnding?(ending) }
                    self?.lock.withLock { self?._events.append(event) }
                }
            }
        }

        deinit { task?.cancel() }
    }

    /// Every failure log the service wrote, oldest first.
    private final class FailureLogs: @unchecked Sendable {
        private let lock = NSLock()
        private var _written: [SessionFailureLogWriter.Failure] = []
        var written: [SessionFailureLogWriter.Failure] { lock.withLock { _written } }
        func write(_ failure: SessionFailureLogWriter.Failure) { lock.withLock { _written.append(failure) } }
    }

    /// The sessions the service started, newest last.
    private final class Captures: @unchecked Sendable {
        private let lock = NSLock()
        private var _unified: [UnifiedCaptureSession] = []
        private var _streams: [StubStream] = []
        private var _onStop: (@Sendable () -> Void)?
        private var _failingStarts = 0
        private var _failingUpdates = 0
        private var _updatedMicDeviceUIDs: [String?] = []
        private var _refusedMicDeviceUIDs: Set<String> = []
        let suspender: Suspender
        init(suspender: Suspender) { self.suspender = suspender }
        var unified: [UnifiedCaptureSession] { lock.withLock { _unified } }
        var streams: [StubStream] { lock.withLock { _streams } }
        /// The microphone of every configuration update the streams accepted, oldest first.
        var updatedMicDeviceUIDs: [String?] { lock.withLock { _updatedMicDeviceUIDs } }
        /// Sessions still holding a running stream.
        var liveSessionCount: Int {
            unified.filter(\.isStreamLive).count
        }
        func setOnStop(_ body: @escaping @Sendable () -> Void) { lock.withLock { _onStop = body } }
        /// The next `count` starts throw.
        func failStarts(_ count: Int) { lock.withLock { _failingStarts = count } }
        /// The next `count` configuration updates throw.
        func failUpdates(_ count: Int) { lock.withLock { _failingUpdates = count } }
        /// Every update to `deviceUID` throws.
        func refuseUpdates(to deviceUID: String) { lock.withLock { _ = _refusedMicDeviceUIDs.insert(deviceUID) } }

        func start(_ start: RecordingService.CaptureSessionStart) async throws {
            await suspender.checkpoint(.captureStart)
            let stream = StubStream(
                onStopping: { [suspender] in await suspender.checkpoint(.streamStop) },
                onStop: { [weak self] in
                    guard let self else { return }
                    self.lock.withLock { self._onStop }?()
                },
                onUpdate: { [weak self] deviceUID in
                    guard let self else { return }
                    await self.suspender.checkpoint(.streamUpdate)
                    let fail = self.lock.withLock {
                        if let deviceUID, self._refusedMicDeviceUIDs.contains(deviceUID) { return true }
                        guard self._failingUpdates > 0 else { return false }
                        self._failingUpdates -= 1
                        return true
                    }
                    if fail { throw StubFailure() }
                    self.lock.withLock { self._updatedMicDeviceUIDs.append(deviceUID) }
                }
            )
            let fail = lock.withLock {
                guard _failingStarts > 0 else { return false }
                _failingStarts -= 1
                return true
            }
            switch start {
            case .unified(let session):
                lock.withLock { _unified.append(session) }

            }
            if fail { throw StubFailure() }
            lock.withLock { _streams.append(stream) }
            switch start {
            case .unified(let session):
                try await session.start(stream: stream)

            }
        }
    }

    private final class FakeHardware: AudioDeviceHardwareProviding, @unchecked Sendable {
        var devices: [(id: AudioDeviceID, uid: String)] = [(1, "device-a"), (2, "device-b"), (3, "device-c")]
        func unplug(_ uid: String) { devices.removeAll { $0.uid == uid } }
        /// A returning device gets a new id, as CoreAudio gives it.
        func plug(_ uid: String, id: AudioDeviceID) { devices.append((id, uid)) }
        func allDeviceIDs() throws -> [AudioDeviceID] { devices.map(\.id) }
        func inputChannelCount(deviceID _: AudioDeviceID) -> Int { 1 }
        func deviceUID(deviceID: AudioDeviceID) -> String? { devices.first { $0.id == deviceID }?.uid }
        func deviceName(deviceID: AudioDeviceID) -> String? { deviceUID(deviceID: deviceID).map { "Name of \($0)" } }
        func defaultInputDeviceID() -> AudioDeviceID? { devices.first?.id }
        func isAlive(deviceID _: AudioDeviceID) -> Bool { true }
        func isPrivateAggregate(deviceID _: AudioDeviceID) -> Bool { false }

        private let lock = NSLock()
        private var onChange: (@Sendable () async -> Void)?
        /// Whether the service observes hardware changes, as it does while a recording runs.
        var isObserved: Bool { lock.withLock { onChange != nil } }
        /// The service's hardware-change seam, wired to `change()`.
        var observe: RecordingService.HardwareChangeObserver {
            { [self] onChange in
                lock.withLock { self.onChange = onChange }
                return { [self] in lock.withLock { self.onChange = nil } }
            }
        }
        /// Reports a device or default-input change, as CoreAudio does, and returns once the
        /// service has handled it. Nothing happens while the service does not observe.
        func change() async {
            await lock.withLock { onChange }?()
        }
    }

    /// The starts the fixture made, newest last.
    private final class Starts: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [RecordingStart] = []
        var all: [RecordingStart] { lock.withLock { _all } }
        func append(_ start: RecordingStart) { lock.withLock { _all.append(start) } }
    }

    /// How the fixture's service checks a start.
    enum StartCheckMode { case passesAtOnce, heldByTicker }

    private struct Fixture: @unchecked Sendable {
        let service: RecordingService
        let container: ModelContainer
        let workspace: Workspace
        let time: ManualTime
        let captures: Captures
        let hardware: FakeHardware
        let suspender: Suspender
        let ticker: Ticker
        let pauseWait: PauseWait
        let healthTicker: Ticker
        let failureLogs: FailureLogs
        let finalizer: RecordingFinalizer
        /// Waits out each start check when the fixture holds them.
        let checkTicker: Ticker
        let flags: UserDefaults
        let starts: Starts

        /// The live audio of the last start.
        var audio: (stream: AsyncStream<LiveAudioChunk>, continuation: AsyncStream<LiveAudioChunk>.Continuation) {
            starts.all.last!.live.audio
        }
        var liveClock: LiveCaptureClock { starts.all.last!.live.clock }

        func request(
            appProcessID: pid_t? = nil, micDeviceID: AudioDeviceID? = nil, preferredMic: String? = nil
        ) -> RecordingRequest {
            RecordingRequest(
                workspace: workspace,
                title: "Paused",
                microphone: micDeviceID.flatMap { id in
                    hardware.deviceUID(deviceID: id).map { AudioInputDevice(id: id, uid: $0, name: "Name of \($0)") }
                },
                preferredMicrophoneUID: preferredMic,
                app: appProcessID.map { RecordingRequest.App(name: "App", processID: $0) },
                displayID: nil
            )
        }

        /// Starts with recovery as asked; the timeline mixdown is on.
        func startRecording(_ request: RecordingRequest, recovery: Bool = true) async throws -> RecordingStart {
            flags.set(true, forKey: AudioSyncConfig.FlagDefinitions.shipped.timelineMixdown.key)
            flags.set(recovery, forKey: AudioSyncConfig.FlagDefinitions.shipped.captureHealthRecovery.key)
            let started = try await service.start(request)
            starts.append(started)
            return started
        }

        func start(
            appProcessID: pid_t? = nil, recovery: Bool = true,
            micDeviceID: AudioDeviceID? = nil, preferredMic: String? = nil
        ) async throws -> UUID {
            try await startRecording(
                request(appProcessID: appProcessID, micDeviceID: micDeviceID, preferredMic: preferredMic),
                recovery: recovery
            ).sessionID
        }

        /// Starts with app audio alone written by the start check, so the check passes on it.
        /// Needs a fixture that holds start checks.
        func startOnAppAudioAlone(
            appProcessID: pid_t, micDeviceID: AudioDeviceID? = nil, preferredMic: String? = nil
        ) async throws -> UUID {
            let starting = Task {
                try await start(appProcessID: appProcessID, micDeviceID: micDeviceID, preferredMic: preferredMic)
            }
            await waitForStartCheck()
            try sendUnifiedAppOnly(RecordingServicePauseTests.before, to: try #require(captures.unified.last))
            await waitForAppFrames(960)
            checkTicker.tick()
            return try await starting.value
        }

        /// Waits until a start check waits, or 5 s.
        func waitForStartCheck() async {
            let deadline = Date().addingTimeInterval(5)
            while !checkTicker.isSleeping, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }

        /// Waits until the microphone writer has written `frames`, or times out.
        func waitForMicFrames(_ frames: Int64) async {
            let deadline = Date().addingTimeInterval(5)
            while (await service.captureFrameCounts().mic ?? 0) < frames, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        /// Waits until the app writer has written `frames`, or times out.
        func waitForAppFrames(_ frames: Int64) async {
            let deadline = Date().addingTimeInterval(5)
            while (await service.captureFrameCounts().app ?? 0) < frames, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        /// Feeds a 20 ms buffer captured now, and moves time past it.

        func sendMic(_ value: Float, rate: Double = 48_000) throws {
            let session = try #require(captures.unified.last)
            session.micHandler.processSampleBufferForTesting(
                try CaptureAudioGateTests.makeSampleBuffer(
                    Array(repeating: value, count: Int(rate / 50)), sampleRate: rate, hostTime: time.host
                )
            )
            time.advance(ms: 20)
        }

        /// Feeds 20 ms to both sources; the microphone at `micRate`.
        func sendUnified(_ value: Float, to session: UnifiedCaptureSession, micRate: Double = 48_000) throws {
            let buffer = try CaptureAudioGateTests.makeSampleBuffer(value20ms(value), sampleRate: 48_000, hostTime: time.host)
            let micBuffer = micRate == 48_000 ? buffer : try CaptureAudioGateTests.makeSampleBuffer(
                Array(repeating: value, count: Int(micRate / 50)), sampleRate: micRate, hostTime: time.host
            )
            session.micHandler.processSampleBufferForTesting(micBuffer)
            if session.hasAppSource { session.appHandler.processSampleBufferForTesting(buffer) }
            time.advance(ms: 20)
        }

        /// Feeds 20 ms of app audio only, as a stream whose microphone delivers nothing.
        func sendUnifiedAppOnly(_ value: Float, to session: UnifiedCaptureSession) throws {
            session.appHandler.processSampleBufferForTesting(
                try CaptureAudioGateTests.makeSampleBuffer(value20ms(value), sampleRate: 48_000, hostTime: time.host)
            )
            time.advance(ms: 20)
        }

        func value20ms(_ value: Float) -> [Float] { Array(repeating: value, count: 960) }

        func chunks() async -> [LiveAudioChunk] {
            var chunks: [LiveAudioChunk] = []
            for await chunk in audio.stream { chunks.append(chunk) }
            return chunks
        }

        func session(_ id: UUID) throws -> RecordingSession {
            try #require(try RecordingSession.fetch(id: id, in: ModelContext(container)))
        }

        func remove() { try? FileManager.default.removeItem(at: workspace.rootURL) }

        /// Runs one capture-health check and returns once the next wait began, or after 5 s.
        func healthTick() async {
            await waitForHealthWait()
            let sleeps = healthTicker.requested.count
            healthTicker.tick()
            let deadline = Date().addingTimeInterval(5)
            while healthTicker.requested.count == sleeps, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }

        /// Runs a capture-health check that ends the loop.
        func lastHealthTick() async {
            await waitForHealthWait()
            healthTicker.tick()
        }

        /// Waits until the capture-health loop waits for its next check, or 5 s.
        func waitForHealthWait() async {
            let deadline = Date().addingTimeInterval(5)
            while !healthTicker.isSleeping, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    private func makeFixture(
        permissionError: RecordingError? = nil,
        mixdown: any RecordingMixdownCoordinating = NoMixdown(),
        health: CaptureHealthMonitor.Configuration = .default,
        startCheck: StartCheckMode = .passesAtOnce
    ) async throws -> Fixture {
        let workspace = Workspace(
            rootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        )
        try FileManager.default.createDirectory(at: workspace.rootURL, withIntermediateDirectories: true)
        let container = try ModelContainer(
            for: RecordingSession.self, ImportedSession.self, RecordingTranscriptSegment.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let workspaceService = MockWorkspaceService()
        workspaceService.requireWritableResult = .success(workspace)
        let time = ManualTime()
        let suspender = Suspender()
        let captures = Captures(suspender: suspender)
        let hardware = FakeHardware()
        let ticker = Ticker()
        let pauseWait = PauseWait()
        let healthTicker = Ticker()
        let failureLogs = FailureLogs()
        let finalizer = RecordingFinalizer(mixdownCoordinator: mixdown, screenVideoMuxer: NoMux())
        let checkTicker = Ticker()
        let flags = UserDefaults(suiteName: "RecordingServicePauseTests-\(UUID().uuidString)")!
        let check = switch startCheck {
        case .passesAtOnce: RecordingService.startCheckPassesAtOnce
        case .heldByTicker: RecordingService.StartCheck(
            delay: .seconds(1), sleep: { try await checkTicker.sleep($0) }, verdict: RecordingService.StartCheck.standard.verdict
        )
        }
        let service = RecordingService(
            workspaceService: workspaceService,
            modelContainer: container,
            hardware: hardware,
            mixdownCoordinator: mixdown,
            screenVideoMuxer: NoMux(),
            finalizer: finalizer,
            permissionChecker: { () async throws(RecordingError) in
                if let permissionError { throw permissionError }
            },
            scopedAccessStarter: { _ in true },
            scopedAccessStopper: { _ in },
            now: { time.date },
            hostNow: { time.host },
            captureSessionStarter: { try await captures.start($0) },
            snapshotSleep: { try await ticker.sleep($0) },
            pauseWaitSleep: { try await pauseWait.sleep($0) },
            captureHealthConfiguration: health,
            captureHealthSleep: { try await healthTicker.sleep($0) },
            writeSessionFailureLog: { failure, _ in failureLogs.write(failure) },
            startCheck: check,
            audioSyncConfig: AudioSyncConfig(store: flags),
            hardwareChanges: hardware.observe
        )
        return Fixture(
            service: service, container: container, workspace: workspace, time: time, captures: captures,
            hardware: hardware, suspender: suspender, ticker: ticker, pauseWait: pauseWait,
            healthTicker: healthTicker, failureLogs: failureLogs, finalizer: finalizer,
            checkTicker: checkTicker, flags: flags, starts: Starts()
        )
    }

    @Test
    func micOnlyKeepsAppAbsentThroughRestartResumeAndFinalization() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let id = try await fixture.start(micDeviceID: 2, preferredMic: "device-b")
        let started = try fixture.session(id)
        #expect(started.appAudioURL == nil)
        #expect(fixture.captures.unified.count == 1)
        #expect(fixture.captures.unified.last?.hasAppSource == false)
        try fixture.sendMic(Self.before)
        #expect(await fixture.service.captureFrameCounts().app == nil)
        #expect(await fixture.service.captureArrivalCounts().app == nil)
        #expect(await fixture.service.restartAudioCaptureInPlace())
        #expect(fixture.captures.unified.last?.hasAppSource == false)
        await fixture.service.pause()
        #expect(await fixture.service.isPaused())
        try fixture.sendMic(Self.paused)
        try await fixture.service.resume()
        try fixture.sendMic(Self.after)
        #expect(await fixture.service.stopReturningSession() == id)
        let saved = try fixture.session(id)
        #expect(saved.appAudioURL == nil)
        #expect(try samples(saved.micAudioURL) == run(Self.before, 1) + run(Self.after, 1))
        let micURL = URL(fileURLWithPath: saved.micAudioURL)
        #expect(!FileManager.default.fileExists(atPath: micURL.deletingLastPathComponent().appendingPathComponent("app.wav").path))
        let chunks = await fixture.chunks()
        #expect(chunks.allSatisfy { $0.source == .mic })
    }

    /// Removal with a 1 s outage, a pause, and a return, on a mic-only recording: live chunks and
    /// the saved timing keep every buffer at its capture time, so transcript times match the audio.
    @Test
    func micOnlyLiveChunksAndTimingKeepCaptureTimesAcrossSwitchesAndAPause() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let id = try await fixture.start(micDeviceID: 2, preferredMic: "device-b")
        let start = fixture.time.host.nanoseconds
        try fixture.sendMic(Self.before)
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        fixture.time.advance(ms: 1_000)
        try fixture.sendMic(Self.after)
        await fixture.service.pause()
        #expect(await fixture.service.isPaused())
        try fixture.sendMic(Self.paused)
        try await fixture.service.resume()
        fixture.hardware.plug("device-b", id: 4)
        await fixture.hardware.change()
        try fixture.sendMic(Self.before)
        #expect(await fixture.service.stopReturningSession() == id)

        let chunks = await fixture.chunks()
        #expect(sequence(chunks, .mic) == ["audio", "audio", "1", "audio"])
        #expect(chunks.allSatisfy { $0.source == .mic })
        let audioTimes = chunks.compactMap { $0.hostTime?.nanoseconds }.map { ($0 - start) / 1_000_000 }
        // 0 ms, after the 1 s outage at 1 020 ms, then the paused 20 ms are removed: 1 040 ms.
        #expect(audioTimes == [0, 1_020, 1_040])

        let micURL = URL(fileURLWithPath: try fixture.session(id).micAudioURL)
        let sidecar = try #require(AudioFileStreamer.loadTimingSidecar(for: micURL))
        #expect(sidecar.segments.map { ($0.startHostTimeNanos - start) / 1_000_000 } == [0, 1_020, 1_040])
        #expect(sidecar.totalFrames == (try samples(micURL.path)).count)
    }

    enum StartFailure: CaseIterable, Sendable { case streamRefused, screenPermissionDenied, microphonePermissionDenied, noUsableMic }

    @Test(arguments: StartFailure.allCases)
    func micOnlyStartFailureKeepsItsReasonAndCreatesNoSession(kind: StartFailure) async throws {
        let permission: RecordingError? = switch kind {
        case .screenPermissionDenied: .failedToStart("Screen recording permission denied")
        case .microphonePermissionDenied: .microphoneDenied
        default: nil
        }
        let fixture = try await makeFixture(permissionError: permission)
        defer { fixture.remove() }
        if kind == .noUsableMic { fixture.hardware.devices = [] }
        if kind == .streamRefused { fixture.captures.failStarts(1) }
        do {
            _ = try await fixture.start()
            Issue.record("Expected recording start to fail")
        } catch {
            guard let recordingError = error as? RecordingError,
                  case .failedToStart(let reason) = recordingError else {
                Issue.record("Expected failedToStart")
                return
            }
            #expect(error.localizedDescription == "Failed to start recording: \(reason)")
        }
        #expect(await fixture.service.isRecording() == false)
        #expect(try ModelContext(fixture.container).fetch(FetchDescriptor<RecordingSession>()).isEmpty)
        #expect(fixture.captures.liveSessionCount == 0)
    }

    /// Reports no mixdown, so the finalizer keeps the raw files the tests read.
    private struct NoMixdown: RecordingMixdownCoordinating {
        func runMixdown(
            sessionID _: UUID, micURL _: URL, appURL _: URL?, mixdownURL _: URL,
            micStartHostTime _: HostNanoseconds, appStartHostTime _: HostNanoseconds?, timelineMixdown _: Bool
        ) async -> Bool { false }
    }

    private struct NoMux: ScreenVideoMuxing {
        func runMux(request _: ScreenVideoMuxRequest) async {}
    }

    private func samples(_ path: String?) throws -> [Float] {
        try CaptureAudioGateTests.readSamples(URL(fileURLWithPath: try #require(path)))
    }

    private func run(_ value: Float, _ buffers: Int) -> [Float] {
        Array(repeating: value, count: buffers * 960)
    }

    // MARK: - State

    @Test
    func pauseAndResumeAreASubStateOfRecordingAndCommandsThatDoNotApplyDoNothing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        await fixture.service.pause()
        try await fixture.service.resume()
        #expect(await fixture.service.stopReturningSession() == nil)
        #expect(await fixture.service.isPaused() == false)

        let id = try await fixture.start()
        try fixture.sendMic(Self.before)
        try await fixture.service.resume()
        #expect(await fixture.service.isPaused() == false)
        await fixture.service.pause()
        await fixture.service.pause()
        #expect(await fixture.service.isPaused())
        #expect(await fixture.service.isRecording())
        try await fixture.service.resume()
        #expect(await fixture.service.isPaused() == false)

        await fixture.service.pause()
        #expect(await fixture.service.stopReturningSession() == id)
        #expect(await fixture.service.isPaused() == false)
        await fixture.service.pause()
        try await fixture.service.resume()
        #expect(await fixture.service.stopReturningSession() == nil)
        #expect(await fixture.service.isPaused() == false)

        #expect(await eventually { recorder.phases.last == .idle && recorder.phases.count > 1 })
        #expect(recorder.phases.filter { $0 != .idle } == [.starting, .recording, .paused, .recording, .paused, .stopping])
        #expect(recorder.endings == [RecordingEnding(sessionID: id, reason: .requested)])
    }

    @Test
    func aNewRecordingStartsWithoutThePreviousPause() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.service.pause()
        _ = await fixture.service.stop()

        _ = try await fixture.start()
        #expect(await fixture.service.isPaused() == false)
        try fixture.sendMic(Self.before)
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(try samples(fixture.session(id).micAudioURL) == run(Self.before, 1))
    }

    @Test
    func levelsReadAsZeroWhilePaused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        func send(_ value: Float) throws {

                try fixture.sendUnified(value, to: try #require(fixture.captures.unified.last))

        }
        try send(Self.before)
        let deadline = Date().addingTimeInterval(5)
        while await fixture.service.audioLevel() == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await fixture.service.audioLevel() > 0)

        await fixture.service.pause()
        try send(Self.paused)
        let levels = await fixture.service.audioLevels()
        #expect(levels.mic == 0)
        #expect(levels.app == 0)
        #expect(await fixture.service.audioLevel() == 0)
        _ = await fixture.service.stop()
    }

    // MARK: - Capture paths

    @Test
    func unifiedRestartInPlaceKeepsTheClock() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let original = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: original)
        await fixture.service.pause()
        try fixture.sendUnified(Self.paused, to: original)

        #expect(await fixture.service.restartAudioCaptureInPlace())
        let replacement = try #require(fixture.captures.unified.last)
        #expect(replacement !== original)
        #expect(await fixture.service.isPaused())
        try fixture.sendUnified(Self.paused, to: replacement)
        try? await fixture.service.resume()
        try fixture.sendUnified(Self.after, to: replacement)
        let counts = await fixture.service.captureArrivalCounts()
        #expect(counts.mic == 4)
        #expect(counts.app == 4)

        let id = try #require(await fixture.service.stopReturningSession())
        let session = try fixture.session(id)
        let expected = run(Self.before, 1) + run(Self.after, 1)
        for path in [session.micAudioURL, try #require(session.appAudioURL)] {
            #expect(try samples(path) == expected)
            let sidecar = try #require(AudioFileStreamer.loadTimingSidecar(for: URL(fileURLWithPath: path)))
            #expect(sidecar.totalFrames == expected.count)
            #expect(sidecar.segments.count == 2)
            // The 40 ms pause is not an outage.
            #expect(sidecar.segments[1].startHostTimeNanos - sidecar.segments[0].startHostTimeNanos == 20_000_000)
        }
        #expect(await fixture.chunks().allSatisfy { !$0.samples.contains(Self.paused) })
    }

    @Test
    func anchorsAreAdjustedAndSkipAFirstBufferInsideAPause() async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let appStartedAt = fixture.time.host
        _ = try await fixture.startOnAppAudioAlone(appProcessID: 1)
        let session = try #require(fixture.captures.unified.last)
        let pausedAt = fixture.time.host
        await fixture.service.pause()
        #expect(await fixture.service.isPaused())
        try fixture.sendUnified(Self.paused, to: session)
        fixture.time.advance(ms: 480)
        try await fixture.service.resume()
        try fixture.sendUnified(Self.after, to: session)

        let deadline = Date().addingTimeInterval(5)
        while await fixture.service.capturedHostTimes().app == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        while await fixture.service.capturedHostTimes().mic == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let times = await fixture.service.capturedHostTimes()
        #expect(times.mic == pausedAt)
        #expect(times.app == appStartedAt)
        #expect(fixture.liveClock.anchor == appStartedAt)
        _ = await fixture.service.stop()
    }

    // MARK: - Stop

    @Test(arguments: [true, false])
    func buffersDeliveredWhileStoppingAreCutAtTheStop(whilePaused: Bool) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let session = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: session)
        if whilePaused {
            await fixture.service.pause()
            try fixture.sendUnified(Self.paused, to: session)
        }
        // Captured from 10 ms before the stop to 10 ms after it.
        let start = fixture.time.host
        fixture.time.advance(ms: 10)
        let late = try CaptureAudioGateTests.makeSampleBuffer(
            Array(repeating: whilePaused ? Self.paused : Self.before, count: 480) + Array(repeating: Self.paused, count: 480),
            sampleRate: 48_000, hostTime: start
        )
        let afterStop = try CaptureAudioGateTests.makeSampleBuffer(
            fixture.value20ms(Self.paused), sampleRate: 48_000,
            hostTime: HostNanoseconds(nanoseconds: start.nanoseconds + 20_000_000)
        )
        let lateBuffers = LateBuffers(buffers: [late, afterStop])
        fixture.captures.setOnStop {
            for buffer in lateBuffers.buffers {
                session.micHandler.processSampleBufferForTesting(buffer)
                if session.hasAppSource { session.appHandler.processSampleBufferForTesting(buffer) }
            }
        }

        let id = try #require(await fixture.service.stopReturningSession())
        let saved = try fixture.session(id)
        let expected = [Float](repeating: Self.before, count: whilePaused ? 960 : 1_440)
        #expect(try samples(saved.micAudioURL) == expected)
        #expect(try samples(saved.appAudioURL) == expected)
        for chunk in await fixture.chunks() { #expect(!chunk.samples.contains(Self.paused)) }
    }

    private struct LateBuffers: @unchecked Sendable {
        let buffers: [CMSampleBuffer]
    }

    @Test
    func savedDurationExcludesPauses() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        fixture.time.advance(ms: 9_980)
        await fixture.service.pause()
        fixture.time.advance(ms: 60_000)
        try? await fixture.service.resume()
        fixture.time.advance(ms: 5_000)
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(abs(try fixture.session(id).duration - 15) < 0.001)
    }

    @Test
    func savedDurationEndsAtThePauseWhenStoppedWhilePaused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        fixture.time.advance(ms: 9_980)
        await fixture.service.pause()
        fixture.time.advance(ms: 60_000)
        // Teardown takes time; it belongs to neither the recording nor the pause.
        let time = fixture.time
        fixture.captures.setOnStop { time.advance(ms: 3_000) }
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(abs(try fixture.session(id).duration - 10) < 0.001)
    }

    @Test
    func aLongPauseIsNotMissingCoverage() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        for _ in 0..<100 { try fixture.sendMic(Self.before) }
        let deadline = Date().addingTimeInterval(10)
        while (await fixture.service.captureFrameCounts().mic ?? 0) < 96_000, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await fixture.service.pause()
        fixture.time.advance(ms: 600_000)
        let id = try #require(await fixture.service.stopReturningSession())
        let session = try fixture.session(id)
        #expect(session.partiallyCoveredSources == nil)
        #expect(abs(session.duration - 2) < 0.001)
    }

    @Test
    func anOutageOutsideAPauseIsStillMissingCoverage() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        fixture.time.advance(ms: 60_000)
        await fixture.service.pause()
        fixture.time.advance(ms: 600_000)
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(try fixture.session(id).partiallyCoveredSources == ["mic"])
    }

    // MARK: - Pause markers

    /// Everything the service sends to live transcription, read while the recording runs.
    private final class LiveEvents: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [LiveAudioChunk] = []
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<LiveAudioChunk>) {
            task = Task { [weak self] in
                for await event in stream { self?.lock.withLock { self?.events.append(event) } }
            }
        }

        var all: [LiveAudioChunk] { lock.withLock { events } }

        func markers(_ source: AudioSource) -> [Int] {
            all.filter { $0.source == source }.compactMap(\.pauseNumber)
        }

        /// Waits until `source` has sent `count` markers, or times out.
        func waitForMarkers(_ source: AudioSource, count: Int) async -> [Int] {
            let deadline = Date().addingTimeInterval(5)
            while markers(source).count < count, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return markers(source)
        }

        func finished() async -> [LiveAudioChunk] {
            await task?.value
            return all
        }
    }

    /// Kinds of the source's events in order: "audio" or the marker number.
    private func sequence(_ events: [LiveAudioChunk], _ source: AudioSource) -> [String] {
        events.filter { $0.source == source }.map { $0.pauseNumber.map(String.init) ?? "audio" }
    }

    @Test
    func aSourceThatDeliversNothingDuringAPauseIsMarkedAtResume() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let live = LiveEvents(fixture.audio.stream)
        let session = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: session)
        await fixture.service.pause()
        // Only the microphone keeps delivering.
        session.micHandler.processSampleBufferForTesting(
            try CaptureAudioGateTests.makeSampleBuffer(fixture.value20ms(Self.paused), sampleRate: 48_000, hostTime: fixture.time.host)
        )
        fixture.time.advance(ms: 20)
        #expect(await live.waitForMarkers(.mic, count: 1) == [1])
        #expect(live.markers(.app).isEmpty)

        try? await fixture.service.resume()
        #expect(await live.waitForMarkers(.app, count: 1) == [1])
        try fixture.sendUnified(Self.after, to: session)
        _ = await fixture.service.stop()
        let events = await live.finished()
        #expect(sequence(events, .mic) == ["audio", "1", "audio"])
        #expect(sequence(events, .app) == ["audio", "1", "audio"])
    }

    @Test
    func sourcesThatDeliverNothingAreMarkedAtAStopWhilePaused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let live = LiveEvents(fixture.audio.stream)
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.service.pause()
        _ = await fixture.service.stop()
        let events = await live.finished()
        #expect(sequence(events, .mic) == ["audio", "1"])
        #expect(sequence(events, .app) == ["audio", "1"])
    }

    @Test
    func aRestartInPlaceDuringAPauseMarksBothSources() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let live = LiveEvents(fixture.audio.stream)
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.service.pause()
        #expect(await fixture.service.restartAudioCaptureInPlace())
        #expect(await live.waitForMarkers(.mic, count: 1) == [1])
        #expect(await live.waitForMarkers(.app, count: 1) == [1])

        try fixture.sendUnified(Self.paused, to: try #require(fixture.captures.unified.last))
        try? await fixture.service.resume()
        try fixture.sendUnified(Self.after, to: try #require(fixture.captures.unified.last))
        _ = await fixture.service.stop()
        let events = await live.finished()
        #expect(sequence(events, .mic) == ["audio", "1", "audio"])
        #expect(sequence(events, .app) == ["audio", "1", "audio"])
    }

    // MARK: - Resume checks

    private static let stallThresholdMs: UInt64 = 3_100

    @Test(arguments: [true, false], Source.allCases)
    func resumeRestartsADeadUnifiedCaptureInPlace(recovery: Bool, source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, recovery: recovery)
        let original = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: original)
        await fixture.service.pause()
        original.handleStreamStoppedForTesting(StubFailure())

        try await fixture.service.resume()
        #expect(fixture.captures.unified.count == 2)
        let replacement = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.after, to: replacement)
        let id = try #require(await fixture.service.stopReturningSession())
        let session = try fixture.session(id)
        let expected = run(Self.before, 1) + run(Self.after, 1)
        #expect(try samples(session.micAudioURL) == expected)
        if source == .micAndApp { #expect(try samples(session.appAudioURL) == expected) }
        #expect(session.captureInterruptionCount == 1)
    }

    @Test(arguments: Source.allCases)
    func resumeRestartsAUnifiedMicrophoneThatStoppedDelivering(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.service.pause()
        fixture.time.advance(ms: Self.stallThresholdMs)

        try await fixture.service.resume()
        #expect(fixture.captures.unified.count == 2)
        _ = await fixture.service.stop()
    }

    @Test
    func aRestartAtResumeOpensAWriterItsSourceNeverOpened() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let original = try #require(fixture.captures.unified.last)
        // Only the microphone delivers before the pause.
        original.micHandler.processSampleBufferForTesting(
            try CaptureAudioGateTests.makeSampleBuffer(fixture.value20ms(Self.before), sampleRate: 48_000, hostTime: fixture.time.host)
        )
        fixture.time.advance(ms: 20)
        await fixture.service.pause()
        original.handleStreamStoppedForTesting(StubFailure())

        try await fixture.service.resume()
        try fixture.sendUnified(Self.after, to: try #require(fixture.captures.unified.last))
        let id = try #require(await fixture.service.stopReturningSession())
        let session = try fixture.session(id)
        #expect(try samples(session.micAudioURL) == run(Self.before, 1) + run(Self.after, 1))
        #expect(try samples(session.appAudioURL) == run(Self.after, 1))
    }

    @Test
    func unifiedAppAudioThatStopsDeliveringIsNotDeadAtResume() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let session = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: session)
        await fixture.service.pause()
        fixture.time.advance(ms: Self.stallThresholdMs)
        session.micHandler.processSampleBufferForTesting(
            try CaptureAudioGateTests.makeSampleBuffer(fixture.value20ms(Self.paused), sampleRate: 48_000, hostTime: fixture.time.host)
        )

        try await fixture.service.resume()
        #expect(fixture.captures.unified.count == 1)
        _ = await fixture.service.stop()
    }

    // MARK: - Failed resume

    @Test(arguments: Source.allCases)
    func aUnifiedCaptureThatCannotRestartFailsResumeAndRetryWorks(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        let original = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: original)
        await fixture.service.pause()
        original.handleStreamStoppedForTesting(StubFailure())
        fixture.captures.failStarts(1)

        await #expect(throws: RecordingResumeError.captureNotRestarted) { try await fixture.service.resume() }
        #expect(await fixture.service.isPaused())
        try await fixture.service.resume()
        try fixture.sendUnified(Self.after, to: try #require(fixture.captures.unified.last))
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(try samples(fixture.session(id).micAudioURL) == run(Self.before, 1) + run(Self.after, 1))
    }

    enum Operation: CaseIterable, Sendable {
        case unifiedRetarget, unifiedHardwareChange, restartInPlace
        case unifiedResume, unifiedRemoval, unifiedReturn
    }

    enum Interleaving: CaseIterable, Sendable { case pause, resume, stop }

    /// Whether the recording captures an app besides the microphone.
    enum Source: CaseIterable, Sendable {
        case micAndApp, micOnly
        var pid: pid_t? { self == .micAndApp ? 1 : nil }
    }

    private func prepare(_ operation: Operation, paused: Bool, source: Source, _ fixture: Fixture) async throws {
        var micDeviceID: AudioDeviceID?
        var preferredMic: String?
        if operation == .unifiedRemoval { micDeviceID = 2; preferredMic = "device-b" }
        if operation == .unifiedReturn { fixture.hardware.unplug("device-b"); preferredMic = "device-b" }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: micDeviceID, preferredMic: preferredMic)
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        if operation == .unifiedHardwareChange {
            fixture.captures.failUpdates(1)
            await fixture.service.retargetMic(AudioInputDevice(id: 0, uid: "device-b", name: "device-b"))
        }
        if paused {
            await fixture.service.pause()
            try fixture.sendUnified(Self.paused, to: try #require(fixture.captures.unified.last))
        }
    }

    private func run(_ operation: Operation, _ fixture: Fixture) -> Task<Void, Never> {
        let service = fixture.service
        switch operation {
        case .unifiedRetarget, .unifiedHardwareChange: fixture.suspender.arm(.streamUpdate)
        case .restartInPlace: fixture.suspender.arm(.captureStart)
        case .unifiedResume:
            fixture.captures.unified.last?.handleStreamStoppedForTesting(StubFailure())
            fixture.suspender.arm(.captureStart)
        case .unifiedRemoval:
            fixture.hardware.unplug("device-b")
            fixture.suspender.arm(.streamUpdate)
        case .unifiedReturn:
            fixture.hardware.plug("device-b", id: 4)
            fixture.suspender.arm(.streamUpdate)
        }
        return Task {
            switch operation {
            case .unifiedRetarget: await service.retargetMic(AudioInputDevice(id: 0, uid: "device-b", name: "device-b"))
            case .unifiedHardwareChange, .unifiedRemoval, .unifiedReturn: await fixture.hardware.change()
            case .restartInPlace: _ = await service.restartAudioCaptureInPlace()
            case .unifiedResume: try? await service.resume()
            }
        }
    }

    @Test(arguments: Operation.allCases, Interleaving.allCases.flatMap { i in Source.allCases.map { (i, $0) } })
    func aSuspendedOperationStaysSafeAroundPauseResumeAndStop(
        operation: Operation, interleavingAndSource: (Interleaving, Source)
    ) async throws {
        let (interleaving, source) = interleavingAndSource
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let startsPaused = operation == .unifiedResume || interleaving == .resume
        try await prepare(operation, paused: startsPaused, source: source, fixture)

        let task = run(operation, fixture)
        #expect(await fixture.suspender.waitUntilHolding())
        let service = fixture.service
        let interleaved = Task { () -> UUID? in
            switch interleaving {
            case .pause: await service.pause()
            case .resume: try? await service.resume()
            case .stop: return await service.stopReturningSession()
            }
            return nil
        }
        // Let the interleaved call run as far as it goes before the operation continues.
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()
        await task.value
        let stoppedID = await interleaved.value

        switch interleaving {
        case .stop:
            #expect(stoppedID != nil)
            #expect(await fixture.service.isRecording() == false)
            #expect(fixture.captures.liveSessionCount == 0)
        case .pause, .resume:
            #expect(await fixture.service.isPaused() == (interleaving == .pause))
            if [.unifiedRetarget, .unifiedHardwareChange, .unifiedReturn].contains(operation) {
                #expect(fixture.captures.unified.last?.currentMicDeviceUID == "device-b")
            }
            if operation == .unifiedRemoval {
                #expect(fixture.captures.unified.last?.currentMicDeviceUID == nil)
                #expect(fixture.captures.updatedMicDeviceUIDs == [nil])
            }
            if [.unifiedRemoval, .unifiedReturn].contains(operation) { #expect(fixture.captures.unified.count == 1) }
            if interleaving == .pause {
                try fixture.sendUnified(Self.paused, to: try #require(fixture.captures.unified.last))
                try? await fixture.service.resume()
            }
            try fixture.sendUnified(Self.after, to: try #require(fixture.captures.unified.last))
            let id = try #require(await fixture.service.stopReturningSession())
            let session = try fixture.session(id)
            let expected = run(Self.before, 1) + run(Self.after, 1)
            #expect(try samples(session.micAudioURL) == expected)
            if source == .micAndApp { #expect(try samples(session.appAudioURL) == expected) }
            #expect(fixture.captures.liveSessionCount == 0)
        }
    }

    // MARK: - Operations suspended

    @Test(arguments: Source.allCases)
    func aUnifiedRetargetEndsOnTheNewestRequestedDevice(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        fixture.suspender.arm(.streamUpdate)
        let service = fixture.service
        let first = Task { await service.retargetMic(AudioInputDevice(id: 0, uid: "device-b", name: "device-b")) }
        #expect(await fixture.suspender.waitUntilHolding())
        let second = Task { await service.retargetMic(AudioInputDevice(id: 0, uid: "device-c", name: "device-c")) }
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()
        await first.value
        await second.value

        #expect(fixture.captures.unified.last?.currentMicDeviceUID == "device-c")
        _ = await service.stop()
    }

    @Test(arguments: Source.allCases)
    func concurrentRestartsInPlaceShareOneReplacement(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        fixture.suspender.arm(.captureStart)
        let service = fixture.service
        let first = Task { await service.restartAudioCaptureInPlace() }
        #expect(await fixture.suspender.waitUntilHolding())
        let second = Task { await service.restartAudioCaptureInPlace() }
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()

        #expect(await first.value)
        #expect(await second.value)
        #expect(fixture.captures.unified.count == 2)
        let id = try #require(await service.stopReturningSession())
        #expect(try fixture.session(id).captureInterruptionCount == 1)
    }

    // MARK: - Failures resume handled

    /// Waits until the service has counted `count` stream failures, which arrive through a task.
    private func waitForStreamFailures(_ count: Int, on service: RecordingService) async {
        let deadline = Date().addingTimeInterval(5)
        while await service.captureHealthSnapshot().streamFailureCount < count, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test(arguments: Source.allCases)
    func aFailureResumeHandledIsAcknowledgedAndALaterOneIsNot(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        let original = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: original)
        await fixture.service.pause()
        original.handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(1, on: fixture.service)

        try await fixture.service.resume()
        let afterResume = await fixture.service.captureHealthSnapshot()
        #expect(afterResume.streamFailureCount == 1)
        #expect(afterResume.handledStreamFailureCount == 1)

        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(2, on: fixture.service)
        let later = await fixture.service.captureHealthSnapshot()
        #expect(later.handledStreamFailureCount == 1)
        let recorder = SnapshotRecorder(await fixture.service.events())
        await fixture.service.stop()
        #expect(await eventually { recorder.endings.count == 1 })
        #expect(recorder.endings.first?.error == .captureInterrupted(detail: StubFailure().localizedDescription))
    }

    /// A stream failure a resume handled is spent with it: the ending carries no error.
    @Test(arguments: Source.allCases)
    func aFailureResumeHandledLeavesTheEndingWithoutAnError(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        let original = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: original)
        await fixture.service.pause()
        original.handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(1, on: fixture.service)
        try await fixture.service.resume()

        let recorder = SnapshotRecorder(await fixture.service.events())
        await fixture.service.stop()

        #expect(await eventually { recorder.endings.count == 1 })
        #expect(recorder.endings.first?.error == nil)
    }

    @Test(arguments: Source.allCases)
    func aFailureDuringARecordingThatIsNotPausedIsNotAcknowledged(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(1, on: fixture.service)

        // Not paused: the resume changes nothing and handles nothing.
        try await fixture.service.resume()
        #expect(await fixture.service.captureHealthSnapshot().handledStreamFailureCount == 0)
        _ = await fixture.service.stop()
    }

    // MARK: - Microphone removed and returned

    @Test(arguments: Source.allCases)
    func unifiedCaptureMovesToTheDefaultWhenItsMicIsRemovedAndBackWhenItReturns(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        let session = try #require(fixture.captures.unified.last)
        #expect(session.currentMicDeviceUID == "device-b")
        try fixture.sendUnified(Self.before, to: session)

        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(fixture.captures.updatedMicDeviceUIDs == [nil])
        try fixture.sendUnified(Self.after, to: session)

        fixture.hardware.plug("device-b", id: 4)
        await fixture.hardware.change()
        #expect(fixture.captures.updatedMicDeviceUIDs == [nil, "device-b"])
        try fixture.sendUnified(Self.before, to: session)

        #expect(fixture.captures.unified.count == 1)
        let id = try #require(await fixture.service.stopReturningSession())
        let expected = run(Self.before, 1) + run(Self.after, 1) + run(Self.before, 1)
        #expect(try samples(fixture.session(id).micAudioURL) == expected)
        if source == .micAndApp { #expect(try samples(fixture.session(id).appAudioURL) == expected) }
    }

    /// Removed and back under the same UID before the fallback was applied: the stream still names
    /// the UID and gets nothing from it until it is moved away and back.
    @Test(arguments: Source.allCases)
    func aUnifiedMicThatReturnsUnderTheSameUIDIsMovedAwayAndBack(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        let session = try #require(fixture.captures.unified.last)

        fixture.hardware.unplug("device-b")
        fixture.hardware.plug("device-b", id: 4)
        await fixture.hardware.change()

        #expect(fixture.captures.updatedMicDeviceUIDs == [nil, "device-b"])
        #expect(session.currentMicDeviceUID == "device-b")
        await fixture.hardware.change()
        #expect(fixture.captures.updatedMicDeviceUIDs == [nil, "device-b"])
        _ = await fixture.service.stop()
    }

    @Test(arguments: Source.allCases)
    func removalsAndSwitchesAreReportedToCaptureHealthButItsOwnRestartsAreNot(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(
            appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b"
        )
        let atStart = await fixture.service.captureHealthSnapshot().lastMicTransition

        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        let afterRemoval = try #require(await fixture.service.captureHealthSnapshot().lastMicTransition)
        #expect(afterRemoval.number > (atStart?.number ?? 0))

        #expect(await fixture.service.restartAudioCaptureInPlace())
        #expect(await fixture.service.captureHealthSnapshot().lastMicTransition == afterRemoval)

        fixture.hardware.plug("device-b", id: 4)
        await fixture.hardware.change()
        let afterReturn = try #require(await fixture.service.captureHealthSnapshot().lastMicTransition)
        #expect(afterReturn.number > afterRemoval.number)
        _ = await fixture.service.stop()
    }

    /// Polls `condition` for up to 5 s.
    private func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    @Test(arguments: Source.allCases)
    func aUnifiedRestartTargetsByTheRuleInsteadOfTheDeviceItReplaces(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))

        // No hardware event is handled: the restart alone must not target the absent device.
        fixture.hardware.unplug("device-b")
        #expect(await fixture.service.restartAudioCaptureInPlace())
        #expect(fixture.captures.unified.last?.currentMicDeviceUID == nil)
        try fixture.sendUnified(Self.after, to: try #require(fixture.captures.unified.last))

        fixture.hardware.plug("device-b", id: 4)
        #expect(await fixture.service.restartAudioCaptureInPlace())
        #expect(fixture.captures.unified.last?.currentMicDeviceUID == "device-b")
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))

        #expect(fixture.captures.updatedMicDeviceUIDs.isEmpty)
        let id = try #require(await fixture.service.stopReturningSession())
        let expected = run(Self.before, 1) + run(Self.after, 1) + run(Self.before, 1)
        #expect(try samples(fixture.session(id).micAudioURL) == expected)
    }

    // MARK: Two transitions overlapping

    enum Transition: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case removal, returnUnderNewID, restart, retargetToC
        var testDescription: String { rawValue }
    }

    /// Requests `transition` on a unified recording; held at its suspension point when armed.
    private func request(_ transition: Transition, _ fixture: Fixture, hold: Bool) -> Task<Void, Never> {
        let service = fixture.service
        switch transition {
        case .removal:
            fixture.hardware.unplug("device-b")
            if hold { fixture.suspender.arm(.streamUpdate) }
            return Task { await fixture.hardware.change() }
        case .returnUnderNewID:
            fixture.hardware.plug("device-b", id: 4)
            if hold { fixture.suspender.arm(.streamUpdate) }
            return Task { await fixture.hardware.change() }
        case .restart:
            if hold { fixture.suspender.arm(.captureStart) }
            return Task { _ = await service.restartAudioCaptureInPlace() }
        case .retargetToC:
            if hold { fixture.suspender.arm(.streamUpdate) }
            return Task { await service.retargetMic(AudioInputDevice(id: 0, uid: "device-c", name: "device-c")) }
        }
    }

    /// The device the unified stream must end on after both transitions, by the target rule.
    private func expectedDevice(after transitions: [Transition]) -> String? {
        var preferred = "device-b"
        var present: Set<String> = ["device-a", "device-b", "device-c"]
        for transition in transitions {
            switch transition {
            case .removal: present.remove("device-b")
            case .returnUnderNewID: present.insert("device-b")
            case .restart: break
            case .retargetToC: preferred = "device-c"
            }
        }
        if present.contains(preferred) { return preferred }
        // The recording started on device-b, the fallback while it is usable.
        return present.contains("device-b") ? "device-b" : nil
    }

    @Test(arguments: [
        (Transition.removal, Transition.restart), (.restart, .removal),
        (.removal, .retargetToC), (.retargetToC, .removal),
        (.removal, .returnUnderNewID), (.restart, .retargetToC), (.retargetToC, .restart),
    ], Source.allCases)
    func twoOverlappingUnifiedTransitionsEndOnTheTargetRulesDevice(
        transitions: (Transition, Transition), source: Source
    ) async throws {
        let (first, second) = transitions
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))

        let held = request(first, fixture, hold: true)
        #expect(await fixture.suspender.waitUntilHolding())
        let queued = request(second, fixture, hold: false)
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()
        await held.value
        await queued.value

        let device = expectedDevice(after: [first, second])
        let session = try #require(fixture.captures.unified.last)
        #expect(session.currentMicDeviceUID == device)
        #expect(await fixture.service.micCaptureTarget() == MicCaptureTarget(deviceUID: device))
        #expect(fixture.captures.liveSessionCount == 1)
        try fixture.sendUnified(Self.after, to: session)
        let id = try #require(await fixture.service.stopReturningSession())
        let expected = run(Self.before, 1) + run(Self.after, 1)
        #expect(try samples(fixture.session(id).micAudioURL) == expected)
        if source == .micAndApp { #expect(try samples(fixture.session(id).appAudioURL) == expected) }
    }

    @Test(arguments: Source.allCases)
    func anUpdateThatIsNoLongerTheTargetIsNotReportedAsCaptured(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        fixture.captures.refuseUpdates(to: "device-c")

        let removal = request(.removal, fixture, hold: true)
        #expect(await fixture.suspender.waitUntilHolding())
        let retarget = request(.retargetToC, fixture, hold: false)
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()
        await removal.value
        await retarget.value

        // The stream is on the default, which was no longer the target when its update finished.
        #expect(fixture.captures.updatedMicDeviceUIDs == [nil])
        #expect(await fixture.service.micCaptureTarget()?.deviceUID == "device-b")
        _ = await fixture.service.stop()
    }

    // MARK: Pause

    @Test(arguments: Source.allCases)
    func aRemovalDuringAPauseIsAppliedAtOnceAndWritesNothingUntilResume(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(
            appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b"
        )
        func send(_ value: Float) throws {

                try fixture.sendUnified(value, to: try #require(fixture.captures.unified.last))

        }
        try send(Self.before)
        await fixture.service.pause()
        try send(Self.paused)

        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()

            #expect(fixture.captures.updatedMicDeviceUIDs == [nil])

        #expect(await fixture.service.isPaused())
        try send(Self.paused)

        try await fixture.service.resume()
        try send(Self.after)
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(try samples(fixture.session(id).micAudioURL) == run(Self.before, 1) + run(Self.after, 1))
    }

    @Test(arguments: Source.allCases)
    func aSwitchRunningAtResumeCompletesBeforeTheClocksReopen(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(
            appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b"
        )
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.service.pause()
        let service = fixture.service
        fixture.hardware.unplug("device-b")
        fixture.suspender.arm(.streamUpdate)
        let removal = Task { await fixture.hardware.change() }
        #expect(await fixture.suspender.waitUntilHolding())

        let resume = Task { try await service.resume() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await service.isPaused())
        fixture.suspender.release()
        try await resume.value
        await removal.value

        #expect(await service.isPaused() == false)

            #expect(fixture.captures.unified.last?.currentMicDeviceUID == nil)

        _ = await service.stop()
    }

    @Test(arguments: Source.allCases)
    func aRemovalDuringTheResumesOwnRestartIsAppliedBeforeTheClocksReopen(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.service.pause()
        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        let service = fixture.service

        fixture.suspender.arm([.captureStart, .streamUpdate])
        let resume = Task { try await service.resume() }
        #expect(await fixture.suspender.waitUntilHolding())
        fixture.hardware.unplug("device-b")
        let removal = Task { await fixture.hardware.change() }
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()
        // The restart is done; the removal's update is held, and the clocks stay closed.
        #expect(await fixture.suspender.waitUntilHolding())
        try await Task.sleep(for: .milliseconds(50))
        #expect(await service.isPaused())
        fixture.suspender.release()
        try await resume.value

        // The replacement started on device-b; the removal queued behind it moved it before the
        // resume returned.
        let session = try #require(fixture.captures.unified.last)
        #expect(session.currentMicDeviceUID == nil)
        await removal.value
        try fixture.sendUnified(Self.after, to: session)
        let id = try #require(await service.stopReturningSession())
        #expect(try samples(fixture.session(id).micAudioURL) == run(Self.before, 1) + run(Self.after, 1))
    }

    @Test(arguments: Source.allCases)
    func aRejectedUnifiedFallbackFailsResumeWhenTheRestartFailsToo(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.service.pause()

        fixture.captures.failUpdates(1)
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(fixture.captures.unified.last?.currentMicDeviceUID == "device-b")

        fixture.captures.failStarts(1)
        await #expect(throws: RecordingResumeError.captureNotRestarted) { try await fixture.service.resume() }
        #expect(await fixture.service.isPaused())

        try await fixture.service.resume()
        let session = try #require(fixture.captures.unified.last)
        #expect(session.currentMicDeviceUID == nil)
        try fixture.sendUnified(Self.after, to: session)
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(try samples(fixture.session(id).micAudioURL) == run(Self.before, 1) + run(Self.after, 1))
    }

    // MARK: Start and stop

    @Test(arguments: Source.allCases)
    func aRemovalWhileUnifiedCaptureStartsIsAppliedOnceItRuns(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        fixture.suspender.arm(.captureStart)
        let start = Task { try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b") }
        #expect(await fixture.suspender.waitUntilHolding())
        fixture.hardware.unplug("device-b")
        fixture.suspender.release()
        _ = try await start.value

        #expect(fixture.captures.updatedMicDeviceUIDs == [nil])
        #expect(await fixture.service.micCaptureTarget() == MicCaptureTarget(deviceUID: nil))
        _ = await fixture.service.stop()
    }

    @Test(arguments: Source.allCases)
    func aHardwareChangeAfterStopDoesNothing(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        _ = await fixture.service.stop()
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(fixture.captures.updatedMicDeviceUIDs.isEmpty)
        #expect(fixture.captures.unified.count == 1)
    }

    // MARK: Failures

    @Test
    func aUnifiedFallbackThatDeliversNoMicBuffersKeepsRecordingAndReportsNoFirstBuffer() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1, micDeviceID: 2, preferredMic: "device-b")
        let session = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: session)

        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(fixture.captures.updatedMicDeviceUIDs == [nil])
        try fixture.sendUnifiedAppOnly(Self.after, to: session)

        #expect(await fixture.service.micCaptureTarget() == MicCaptureTarget(deviceUID: nil))
        #expect(await fixture.service.isRecording())
        #expect(fixture.captures.unified.count == 1)
        await fixture.waitForAppFrames(1_920)
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(try samples(fixture.session(id).micAudioURL) == run(Self.before, 1))
        #expect(try samples(fixture.session(id).appAudioURL) == run(Self.before, 1) + run(Self.after, 1))
    }

    @Test(arguments: Source.allCases)
    func aRejectedUnifiedFallbackIsLeftToARestartWhichTargetsTheDefault(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))

        fixture.captures.failUpdates(1)
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(fixture.captures.updatedMicDeviceUIDs.isEmpty)
        #expect(fixture.captures.unified.last?.currentMicDeviceUID == "device-b")
        #expect(await fixture.service.isRecording())

        // A failed restart keeps what was captured; the next one lands on the default.
        fixture.captures.failStarts(1)
        #expect(await fixture.service.restartAudioCaptureInPlace() == false)
        #expect(await fixture.service.restartAudioCaptureInPlace())
        let session = try #require(fixture.captures.unified.last)
        #expect(session.currentMicDeviceUID == nil)
        try fixture.sendUnified(Self.after, to: session)
        let id = try #require(await fixture.service.stopReturningSession())
        #expect(try samples(fixture.session(id).micAudioURL) == run(Self.before, 1) + run(Self.after, 1))
    }

    // MARK: Stale stream callbacks

    @Test(arguments: Source.allCases)
    func aDelayedCallbackFromAReplacedStreamIsIgnored(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        let original = try #require(fixture.captures.unified.last)
        #expect(await fixture.service.restartAudioCaptureInPlace())

        original.handleStreamStoppedForTesting(StubFailure())
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.service.captureHealthSnapshot().streamFailureCount == 0)

        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(1, on: fixture.service)
        #expect(await fixture.service.captureHealthSnapshot().streamFailureCount == 1)
        _ = await fixture.service.stop()
    }

    @Test
    func aDelayedCallbackFromThePreviousRecordingIsIgnored() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1, )
        let previousUnified = fixture.captures.unified.last
        _ = await fixture.service.stop()
        _ = try await fixture.start(appProcessID: 1, )

        previousUnified?.handleStreamStoppedForTesting(StubFailure())
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.service.captureHealthSnapshot().streamFailureCount == 0)
        _ = await fixture.service.stop()
    }

    // MARK: Sample rate across a switch

    @Test(arguments: Source.allCases)
    func aDefaultAtAnotherSampleRateIsWrittenAtItsRealLength(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        func send(_ value: Float, rate: Double) throws {

                try fixture.sendUnified(value, to: try #require(fixture.captures.unified.last), micRate: rate)

        }
        for _ in 0..<10 { try send(Self.before, rate: 48_000) }
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        for _ in 0..<10 { try send(Self.after, rate: 24_000) }

        let id = try #require(await fixture.service.stopReturningSession())
        let written = try samples(fixture.session(id).micAudioURL)
        #expect(Array(written.prefix(9_600)) == run(Self.before, 10))
        let rest = written.dropFirst(9_600)
        // 0.2 s at 48 kHz, give or take one buffer of converter latency; never doubled.
        #expect(abs(rest.count - 9_600) <= 960)
        #expect(rest.filter { abs($0 - Self.after) < 0.01 }.count >= 8_000)
        #expect(!rest.contains { abs($0 - Self.before) < 0.01 })
    }

    // MARK: What capture is aimed at (for reporting)

    @Test(arguments: Source.allCases)
    func theCaptureTargetFollowsTheSwitchAndItsFirstBuffer(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        func send(_ value: Float) throws {

                try fixture.sendUnified(value, to: try #require(fixture.captures.unified.last))

        }
        let service = fixture.service
        #expect(await service.micCaptureTarget() == MicCaptureTarget(deviceUID: "device-b"))
        let firstAt = fixture.time.host
        try send(Self.before)
        #expect(await eventually { await service.micCaptureTarget()?.firstBufferHostTime == firstAt })

        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(await service.micCaptureTarget() == MicCaptureTarget(deviceUID: nil))
        let fallbackAt = fixture.time.host
        try send(Self.after)
        #expect(await eventually {
            await service.micCaptureTarget() == MicCaptureTarget(deviceUID: nil, firstBufferHostTime: fallbackAt)
        })

        fixture.hardware.plug("device-b", id: 4)
        await fixture.hardware.change()
        #expect(await service.micCaptureTarget() == MicCaptureTarget(deviceUID: "device-b"))
        _ = await service.stop()
        #expect(await service.micCaptureTarget() == nil)
    }

    // MARK: Captured microphone (requirement 21)

    @Test(arguments: Source.allCases)
    func theFirstBufferMarksTheStartDeviceAsCaptured(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        let service = fixture.service
        #expect(await service.capturedMicrophone() == .switching)


            try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))


        #expect(await eventually {
            await service.capturedMicrophone()
                == .capturing(CapturedMicDevice(uid: "device-b", name: "Name of device-b", isSystemDefault: false))
        })
        _ = await service.stop()
        #expect(await service.capturedMicrophone() == nil)
    }

    @Test(arguments: Source.allCases)
    func aRemovedMicIsNotReportedWhileTheUpdateRuns(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        let service = fixture.service
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        #expect(await eventually { await service.capturedMicrophone() != .switching })

        let removal = request(.removal, fixture, hold: true)
        #expect(await fixture.suspender.waitUntilHolding())
        #expect(await service.capturedMicrophone() == .switching)
        fixture.suspender.release()
        await removal.value
        _ = await service.stop()
    }

    @Test(arguments: Source.allCases)
    func aRejectedUpdateKeepsReportingTheDeviceStillCaptured(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        let service = fixture.service
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        let deviceB = CapturedMicrophone.capturing(
            CapturedMicDevice(uid: "device-b", name: "Name of device-b", isSystemDefault: false)
        )
        #expect(await eventually { await service.capturedMicrophone() == deviceB })

        fixture.captures.refuseUpdates(to: "device-c")
        await service.retargetMic(AudioInputDevice(id: 0, uid: "device-c", name: "device-c"))

        #expect(fixture.captures.updatedMicDeviceUIDs.isEmpty)
        #expect(await service.capturedMicrophone() == deviceB)
        _ = await service.stop()
    }

    @Test(arguments: Source.allCases)
    func anUpdateLeftOffTheTargetIsReportedAsSwitching(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        let service = fixture.service
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        #expect(await eventually { await service.capturedMicrophone() != .switching })
        fixture.captures.refuseUpdates(to: "device-c")

        let removal = request(.removal, fixture, hold: true)
        #expect(await fixture.suspender.waitUntilHolding())
        let retarget = request(.retargetToC, fixture, hold: false)
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()
        await removal.value
        await retarget.value
        try fixture.sendUnified(Self.after, to: try #require(fixture.captures.unified.last))
        try await Task.sleep(for: .milliseconds(50))

        // The stream is on the default, an update no longer current when it finished (requirement 8).
        #expect(fixture.captures.updatedMicDeviceUIDs == [nil])
        #expect(await service.capturedMicrophone() == .switching)
        _ = await service.stop()
    }

    private static let capturingB = CapturedMicrophone.capturing(
        CapturedMicDevice(uid: "device-b", name: "Name of device-b", isSystemDefault: false)
    )
    /// The fake's default input is its first device.
    private static let capturingDefaultA = CapturedMicrophone.capturing(
        CapturedMicDevice(uid: "device-a", name: "Name of device-a", isSystemDefault: true)
    )

    @Test(arguments: Source.allCases)
    func aRemovalReportsTheDefaultFromItsFirstBufferAndAReturnReportsTheMicAgain(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        func send(_ value: Float) throws {

                try fixture.sendUnified(value, to: try #require(fixture.captures.unified.last))

        }
        let service = fixture.service
        try send(Self.before)
        #expect(await eventually { await service.capturedMicrophone() == Self.capturingB })

        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(await service.capturedMicrophone() == .switching)
        try send(Self.after)
        #expect(await eventually { await service.capturedMicrophone() == Self.capturingDefaultA })

        fixture.hardware.plug("device-b", id: 4)
        await fixture.hardware.change()
        #expect(await service.capturedMicrophone() == .switching)
        try send(Self.before)
        #expect(await eventually { await service.capturedMicrophone() == Self.capturingB })
        _ = await service.stop()
    }

    @Test(arguments: Source.allCases)
    func aPauseKeepsReportingTheMicCapturedWhenItBegan(source: Source) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid, micDeviceID: 2, preferredMic: "device-b")
        func send(_ value: Float) throws {

                try fixture.sendUnified(value, to: try #require(fixture.captures.unified.last))

        }
        let service = fixture.service
        try send(Self.before)
        #expect(await eventually { await service.capturedMicrophone() == Self.capturingB })

        await service.pause()
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        #expect(await service.capturedMicrophone() == Self.capturingB)
        try send(Self.paused)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await service.capturedMicrophone() == Self.capturingB)

        try await service.resume()
        try send(Self.after)
        #expect(await eventually { await service.capturedMicrophone() == Self.capturingDefaultA })
        _ = await service.stop()
    }

    @Test
    func aPauseBeforeAnyMicAudioDoesNotReportThePreviousRecordingsMic() async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let service = fixture.service
        let starting = Task { try await fixture.start(micDeviceID: 2, preferredMic: "device-b") }
        await fixture.waitForStartCheck()
        try fixture.sendMic(Self.before)
        await fixture.waitForMicFrames(960)
        fixture.checkTicker.tick()
        _ = try await starting.value
        #expect(await eventually { await service.capturedMicrophone() == Self.capturingB })
        _ = await service.stop()

        _ = try await fixture.startOnAppAudioAlone(appProcessID: 1, micDeviceID: 3, preferredMic: "device-c")
        await service.pause()
        #expect(await service.isPaused())

        #expect(await service.capturedMicrophone() == .switching)
        _ = await service.stop()
    }

    // MARK: - Dictation

    @Test
    @MainActor
    func dictationStaysBlockedWhilePaused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.service.pause()
        let coordinator = CaptureCoordinator(
            recordingService: fixture.service,
            participant: StubRecordingParticipant(),
            workspaceService: MockWorkspaceService(),
            permissionService: MockPermissionService(),
            menuBarSettings: MenuBarSettings(userDefaults: fixture.flags),
            modelsReady: { true }
        )
        for _ in 0..<5_000 where coordinator.phase != .paused {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(coordinator.phase == .paused)
        let capture = CountingDictationCapture()
        let dictation = DictationService(
            isRecording: { coordinator.phase.canPauseOrResume },
            captureSession: capture,
            insertText: { _ in .insertedDirectly }
        )

        await dictation.start(deviceID: nil)

        #expect(dictation.state == .idle)
        #expect(await capture.startCalls == 0)
        _ = await fixture.service.stop()
    }

    private actor CountingDictationCapture: DictationCapturing {
        private(set) var startCalls = 0
        func start(deviceID _: AudioDeviceID?) async throws -> AsyncThrowingStream<[Float], Error> {
            startCalls += 1
            return AsyncThrowingStream { $0.finish() }
        }
        func stop() async {}
        func setLevelHandler(_: @escaping @Sendable (Float) -> Void) async {}
    }
}

// MARK: - Snapshots

extension RecordingServicePauseTests {
    @Test
    func snapshotsAreSentOnEachTickWhileRecordingAndAtOnceOnEveryPhaseChange() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        #expect(await eventually { recorder.phases == [.idle] })

        _ = try await fixture.start()
        #expect(await eventually { recorder.phases == [.idle, .starting, .recording] })
        #expect(await eventually { fixture.ticker.isSleeping })

        fixture.ticker.tick()
        #expect(await eventually { recorder.phases == [.idle, .starting, .recording, .recording] })
        #expect(await eventually { fixture.ticker.isSleeping })
        fixture.ticker.tick()
        #expect(await eventually { recorder.phases.count == 5 })

        try fixture.sendMic(Self.before)
        await fixture.service.pause()

        #expect(await fixture.service.isPaused())
        #expect(await eventually { recorder.phases.last == .paused })
        try await fixture.service.resume()
        #expect(await eventually { recorder.phases.last == .recording })
        _ = await fixture.service.stop()
        #expect(await eventually { recorder.phases.suffix(2) == [.stopping, .idle] })
        #expect(recorder.phases == [.idle, .starting, .recording, .recording, .recording, .paused, .recording, .stopping, .idle])

        fixture.ticker.tick()
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.phases.count == 9)
        #expect(!fixture.ticker.isSleeping)
        #expect(Set(fixture.ticker.requested) == [.milliseconds(50)])
    }

    @Test
    func snapshotElapsedMatchesTheSavedDurationAcrossSeveralPauses() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        fixture.time.advance(ms: 9_980)
        await fixture.service.pause()
        fixture.time.advance(ms: 60_000)
        #expect(await eventually { fixture.ticker.isSleeping })
        fixture.ticker.tick()
        #expect(await eventually { recorder.phases.suffix(2) == [.paused, .paused] })
        #expect(recorder.snapshots.suffix(2).map(\.elapsed) == [10, 10])
        try? await fixture.service.resume()
        fixture.time.advance(ms: 5_000)
        await fixture.service.pause()
        fixture.time.advance(ms: 30_000)
        try? await fixture.service.resume()
        fixture.time.advance(ms: 2_000)
        #expect(await eventually { fixture.ticker.isSleeping })
        fixture.ticker.tick()
        #expect(await eventually { recorder.snapshots.last?.elapsed == 17 })
        let id = try #require(await fixture.service.stopReturningSession())

        let saved = try fixture.session(id).duration
        #expect(abs(saved - 17) < 0.001)
        let stopping = try #require(recorder.snapshots.last { $0.phase == .stopping })
        #expect(abs(stopping.elapsed - saved) < 0.001)
    }

    @Test
    func snapshotElapsedMatchesTheSavedDurationWhenStoppedWhilePaused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        _ = try await fixture.start(appProcessID: 1)
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        fixture.time.advance(ms: 3_980)
        await fixture.service.pause()
        fixture.time.advance(ms: 20_000)
        try? await fixture.service.resume()
        fixture.time.advance(ms: 6_000)
        await fixture.service.pause()
        fixture.time.advance(ms: 60_000)
        let time = fixture.time
        fixture.captures.setOnStop { time.advance(ms: 3_000) }
        let id = try #require(await fixture.service.stopReturningSession())

        let saved = try fixture.session(id).duration
        #expect(abs(saved - 10) < 0.001)
        let stopping = try #require(recorder.snapshots.last { $0.phase == .stopping })
        #expect(abs(stopping.elapsed - saved) < 0.001)
        #expect(recorder.snapshots.last { $0.phase == .paused }?.elapsed == 10)
    }

    @Test
    func snapshotsCarryTheStartAndLastResumeTimesAndSilenceWhilePaused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        fixture.time.advance(ms: 1_000)
        let startedAt = fixture.time.date
        _ = try await fixture.start()
        let recording = try #require(await eventually { recorder.phases.last == .recording } ? recorder.snapshots.last : nil)
        #expect(recording.startedAt == startedAt)
        #expect(recording.lastResumedAt == nil)
        #expect(recording.activityTimestamps == RecordingActivity(mic: nil, app: nil))

        try fixture.sendMic(0.5)
        fixture.ticker.tick()
        #expect(await eventually { (recorder.snapshots.last?.levels.mic ?? 0) > 0 })

        await fixture.service.pause()
        let paused = try #require(await eventually { recorder.phases.last == .paused } ? recorder.snapshots.last : nil)
        #expect(paused.levels == .silent)
        fixture.time.advance(ms: 4_000)
        let resumedAt = fixture.time.date
        try? await fixture.service.resume()
        let resumed = try #require(await eventually { recorder.phases.last == .recording } ? recorder.snapshots.last : nil)
        #expect(resumed.startedAt == startedAt)
        #expect(resumed.lastResumedAt == resumedAt)
        _ = await fixture.service.stop()
        #expect(await eventually { recorder.snapshots.last == .idle })
    }

    @Test
    func snapshotsShowTheMicrophoneSwitchingWhileASwitchRuns() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        _ = try await fixture.start(micDeviceID: 2, preferredMic: "device-b")
        try fixture.sendMic(Self.before)
        let deviceB = CapturedMicrophone.capturing(
            CapturedMicDevice(uid: "device-b", name: "Name of device-b", isSystemDefault: false)
        )
        #expect(await eventually {
            fixture.ticker.tick()
            return recorder.snapshots.last?.capturedMicrophone == deviceB
        })

        let removal = request(.removal, fixture, hold: true)
        #expect(await fixture.suspender.waitUntilHolding())
        #expect(await eventually {
            fixture.ticker.tick()
            return recorder.snapshots.last?.capturedMicrophone == .switching
        })
        fixture.suspender.release()
        await removal.value
        _ = await fixture.service.stop()
        #expect(await eventually { recorder.snapshots.last?.capturedMicrophone == nil })
    }
}

// MARK: - Commands and endings

extension RecordingServicePauseTests {
    /// Holds each finalization's mixdown until the test opens the gate, so the job stays scheduled.
    private struct HeldMixdown: RecordingMixdownCoordinating {
        let gate = AsyncGate()
        func runMixdown(
            sessionID _: UUID, micURL _: URL, appURL _: URL?, mixdownURL _: URL,
            micStartHostTime _: HostNanoseconds, appStartHostTime _: HostNanoseconds?, timelineMixdown _: Bool
        ) async -> Bool {
            await gate.pass()
            return false
        }
    }

    /// What a subscriber found in the store and the finalizer when it received an ending.
    private final class EndingObservation: @unchecked Sendable {
        private let lock = NSLock()
        private var _status: RecordingStatus?
        private var _finalizing = false
        var status: RecordingStatus? { lock.withLock { _status } }
        var finalizing: Bool { lock.withLock { _finalizing } }
        func record(status: RecordingStatus?, finalizing: Bool) {
            lock.withLock { _status = status; _finalizing = finalizing }
        }
    }

    @Test
    func stopKeepsAppAudioDeliveredWhileTheStreamDrains() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let id = try await fixture.start(appProcessID: 1)
        let capture = try #require(fixture.captures.unified.last)
        let buffer = try CaptureAudioGateTests.makeSampleBuffer(
            fixture.value20ms(Self.before), sampleRate: 48_000, hostTime: fixture.time.host
        )
        capture.micHandler.processSampleBufferForTesting(buffer)
        fixture.time.advance(ms: 20)
        fixture.suspender.arm(.streamStop)
        defer { fixture.suspender.release() }
        let stopping = Task { await fixture.service.stopReturningSession() }
        try #require(await fixture.suspender.waitUntilHolding())
        capture.appHandler.processSampleBufferForTesting(buffer)
        fixture.suspender.release()
        #expect(await stopping.value == id)
        #expect(try samples(fixture.session(id).appAudioURL) == run(Self.before, 1))
    }

    @Test
    func twoConcurrentStopsShareOneStopAndSendOneEnding() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let id = try await fixture.start()
        try fixture.sendMic(Self.before)
        let recorder = SnapshotRecorder(await fixture.service.events())
        let service = fixture.service
        fixture.suspender.arm(.streamStop)

        let first = Task { await service.stopReturningSession() }
        #expect(await fixture.suspender.waitUntilHolding())
        let second = Task { await service.stopReturningSession() }
        // The second stop is held behind the first; nothing observable tells when it arrives.
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()

        #expect(await first.value == id)
        #expect(await second.value == id)
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(recorder.endings == [RecordingEnding(sessionID: id, reason: .requested)])
    }

    @Test
    func theEndingIsSentAfterTheSessionIsSavedAndItsFinalizationScheduled() async throws {
        let mixdown = HeldMixdown()
        let fixture = try await makeFixture(mixdown: mixdown)
        defer { fixture.remove() }
        let id = try await fixture.start()
        try fixture.sendMic(Self.before)
        let container = fixture.container
        let finalizer = fixture.finalizer
        let observation = EndingObservation()
        let recorder = SnapshotRecorder(await fixture.service.events()) { ending in
            let session = ending.sessionID.flatMap { try? RecordingSession.fetch(id: $0, in: ModelContext(container)) }
            observation.record(
                status: session?.status,
                finalizing: ending.sessionID.map { finalizer.isFinalizing(sessionID: $0) } ?? false
            )
        }
        let service = fixture.service
        fixture.suspender.arm(.streamStop)

        let stop = Task { await service.stopReturningSession() }
        #expect(await fixture.suspender.waitUntilHolding())
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.endings.isEmpty)
        fixture.suspender.release()

        #expect(await stop.value == id)
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(recorder.endings == [RecordingEnding(sessionID: id, reason: .requested)])
        #expect(observation.status == .recorded)
        #expect(observation.finalizing)
        await mixdown.gate.open()
    }

    @Test
    func aSubscriberThatFallsBehindStillReceivesTheEnding() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let events = await fixture.service.events()
        let id = try await fixture.start()
        try fixture.sendMic(Self.before)
        for _ in 0..<5 { fixture.ticker.tick(); await Task.yield() }
        #expect(await fixture.service.stopReturningSession() == id)

        // The idle snapshot is the last event sent.
        var received: [RecordingEvent] = []
        for await event in events {
            received.append(event)
            if event == .snapshot(.idle) { break }
        }
        #expect(received.count == 3)
        #expect(received.first.map { if case .snapshot(let snapshot) = $0 { snapshot.phase == .stopping } else { false } } == true)
        #expect(received.dropFirst().first == .ending(RecordingEnding(sessionID: id, reason: .requested)))
        #expect(received.last == .snapshot(.idle))
    }
}

// MARK: - Pausing before the first microphone audio

extension RecordingServicePauseTests {
    @Test
    func aPauseBeforeTheFirstMicrophoneAudioWaitsForItAndStartsWhenTheWaitEnds() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        fixture.pauseWait.holdsSleeps = true
        let service = fixture.service

        let pause = Task { await service.pause() }
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })
        #expect(await service.isPaused() == false)
        fixture.pauseWait.ticker.tick()
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })
        #expect(await service.isPaused() == false)

        try fixture.sendMic(Self.before)
        fixture.time.advance(ms: 980)
        #expect(await eventually { fixture.pauseWait.ticker.tick(); return await service.isPaused() })
        await pause.value
        fixture.time.advance(ms: 60_000)
        let id = try #require(await service.stopReturningSession())
        #expect(abs(try fixture.session(id).duration - 1) < 0.001)
    }

    @Test
    func twoPausesWhileWaitingShareOnePause() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        fixture.pauseWait.holdsSleeps = true
        let recorder = SnapshotRecorder(await fixture.service.events())
        let service = fixture.service

        let first = Task { await service.pause() }
        let second = Task { await service.pause() }
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })
        try fixture.sendMic(Self.before)
        #expect(await eventually { fixture.pauseWait.ticker.tick(); return await service.isPaused() })
        await first.value
        await second.value

        #expect(await eventually { recorder.phases.last == .paused })
        #expect(recorder.phases.filter { $0 == .paused }.count == 1)
        _ = await service.stop()
    }

    @Test
    func aResumeWhileAPauseWaitsCancelsThePauseAndALaterPauseWorks() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        fixture.pauseWait.holdsSleeps = true
        let service = fixture.service
        let cancelled = Task { await service.pause() }
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })

        try await service.resume()
        await cancelled.value
        try fixture.sendMic(Self.before)
        fixture.pauseWait.ticker.tick()
        #expect(await service.isPaused() == false)
        #expect(await service.isRecording())

        fixture.pauseWait.holdsSleeps = false
        await service.pause()
        #expect(await service.isPaused())
        _ = await service.stop()
    }

    @Test
    func aPauseRightAfterAResumeCancelledTheWaitPausesAgain() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        fixture.pauseWait.holdsSleeps = true
        let service = fixture.service
        let cancelled = Task { await service.pause() }
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })
        try fixture.sendMic(Self.before)
        #expect(await eventually { (await service.captureFrameCounts().mic ?? 0) > 0 })

        try await service.resume()
        await service.pause()

        #expect(await service.isPaused())
        await cancelled.value
        _ = await service.stop()
    }

    @Test
    func aStopWhileAPauseWaitsCancelsThePauseAndStops() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start()
        fixture.pauseWait.holdsSleeps = true
        let recorder = SnapshotRecorder(await fixture.service.events())
        let service = fixture.service
        let pause = Task { await service.pause() }
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })

        let stopped = await service.stopReturningSession()
        await pause.value

        #expect(await service.isRecording() == false)
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(!recorder.phases.contains(.paused))
        #expect(recorder.endings == [RecordingEnding(sessionID: stopped, reason: .requested)])
    }

    @Test
    func aStartCheckPassedOnAppAudioAloneLetsAPauseStartWithoutMicrophoneAudio() async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        _ = try await fixture.startOnAppAudioAlone(appProcessID: 1)
        fixture.pauseWait.holdsSleeps = true

        await fixture.service.pause()

        #expect(await fixture.service.isPaused())
        #expect(fixture.pauseWait.ticker.requested.isEmpty)
        _ = await fixture.service.stop()
    }

    @Test
    func appAudioAloneDoesNotEndTheWaitBeforeTheStartCheck() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: 1)
        let session = try #require(fixture.captures.unified.last)
        try fixture.sendUnifiedAppOnly(Self.before, to: session)
        await fixture.waitForAppFrames(960)
        fixture.pauseWait.holdsSleeps = true
        let service = fixture.service

        let pause = Task { await service.pause() }
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })
        fixture.pauseWait.ticker.tick()
        #expect(await eventually { fixture.pauseWait.ticker.isSleeping })
        #expect(await service.isPaused() == false)

        try fixture.sendUnified(Self.before, to: session)
        #expect(await eventually { fixture.pauseWait.ticker.tick(); return await service.isPaused() })
        await pause.value
        _ = await service.stop()
    }
}

// MARK: - Commands joining a resume

extension RecordingServicePauseTests {
    /// Starts a recording, pauses it after microphone audio, and kills its stream, so the next
    /// resume restarts capture and can be held at the restart's capture start.
    private func pausedWithDeadCapture(_ fixture: Fixture) async throws -> UUID {
        let id = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.service.pause()
        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        return id
    }

    @Test(arguments: [true, false])
    func twoResumesShareOneResumeAndItsResult(restartFails: Bool) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await pausedWithDeadCapture(fixture)
        if restartFails { fixture.captures.failStarts(1) }
        let service = fixture.service
        fixture.suspender.arm(.captureStart)

        let first = Task { try await service.resume() }
        #expect(await fixture.suspender.waitUntilHolding())
        let second = Task { try await service.resume() }
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()

        for resume in [first, second] {
            if restartFails {
                await #expect(throws: RecordingResumeError.captureNotRestarted) { try await resume.value }
            } else {
                try await resume.value
            }
        }
        #expect(fixture.captures.unified.count == 2)
        #expect(await service.isPaused() == restartFails)
        _ = await service.stop()
    }

    @Test(arguments: [true, false])
    func aPauseDuringAResumeWaitsForItThenPauses(restartFails: Bool) async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await pausedWithDeadCapture(fixture)
        if restartFails { fixture.captures.failStarts(1) }
        let recorder = SnapshotRecorder(await fixture.service.events())
        let service = fixture.service
        fixture.suspender.arm(.captureStart)

        let resume = Task { try await service.resume() }
        #expect(await fixture.suspender.waitUntilHolding())
        let pause = Task { await service.pause() }
        try await Task.sleep(for: .milliseconds(50))
        fixture.suspender.release()

        _ = try? await resume.value
        await pause.value
        #expect(await service.isPaused())
        #expect(await eventually { recorder.phases.last == .paused })
        #expect(recorder.phases.filter { $0 != .paused } == (restartFails ? [] : [.recording]))
        _ = await service.stop()
    }

    @Test
    func aStopDuringAResumeWaitsForItThenStops() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let id = try await pausedWithDeadCapture(fixture)
        let recorder = SnapshotRecorder(await fixture.service.events())
        let service = fixture.service
        fixture.suspender.arm(.captureStart)

        let resume = Task { try await service.resume() }
        #expect(await fixture.suspender.waitUntilHolding())
        let stop = Task { await service.stopReturningSession() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!recorder.phases.contains(.stopping))
        fixture.suspender.release()

        try await resume.value
        #expect(await stop.value == id)
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(recorder.phases == [.paused, .recording, .stopping, .idle])
    }
}

// MARK: - Capture health

extension RecordingServicePauseTests {
    private static func health(
        stallThreshold: TimeInterval = 1, consecutiveRestartLimit: Int = 3, totalRestartLimit: Int = 10
    ) -> CaptureHealthMonitor.Configuration {
        CaptureHealthMonitor.Configuration(
            stallThreshold: stallThreshold,
            consecutiveRestartLimit: consecutiveRestartLimit,
            totalRestartLimit: totalRestartLimit
        )
    }

    @Test(arguments: Source.allCases)
    func aStalledMicrophoneIsRestartedInPlaceWithNoLostFrames(source: Source) async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1))
        defer { fixture.remove() }
        _ = try await fixture.start(appProcessID: source.pid)
        let original = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.before, to: original)
        await fixture.healthTick()
        fixture.time.advance(ms: 1_100)

        await fixture.healthTick()

        #expect(fixture.captures.unified.count == 2)
        let replacement = try #require(fixture.captures.unified.last)
        try fixture.sendUnified(Self.after, to: replacement)
        let id = try #require(await fixture.service.stopReturningSession())
        let session = try fixture.session(id)
        let expected = run(Self.before, 1) + run(Self.after, 1)
        #expect(try samples(session.micAudioURL) == expected)
        if source == .micAndApp { #expect(try samples(session.appAudioURL) == expected) }
        #expect(session.captureInterruptionCount == 1)
    }

    @Test
    func aMicrophoneThatStallsAcrossSleepFailStopsWithSavedAudioAndAFailureLog() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1, consecutiveRestartLimit: 1))
        defer { fixture.remove() }
        let id = try await fixture.start(appProcessID: 1)
        let recorder = SnapshotRecorder(await fixture.service.events())
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.waitForMicFrames(960)
        await fixture.waitForAppFrames(960)
        await fixture.healthTick()

        // Simulate capture delivering nothing while asleep, with no health checks until wake.
        fixture.time.advance(ms: 8 * 60 * 60 * 1_000)
        await fixture.healthTick()

        #expect(fixture.captures.unified.count == 2)
        #expect(await fixture.service.isRecording())
        #expect(fixture.failureLogs.written.isEmpty)
        // The replacement also delivers nothing. The next stall exhausts its restart budget.
        fixture.time.advance(ms: 1_100)
        await fixture.lastHealthTick()

        #expect(await eventually { recorder.endings.count == 1 })
        #expect(recorder.endings == [RecordingEnding(sessionID: id, reason: .failed(.restartsExhausted))])
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(fixture.captures.liveSessionCount == 0)
        let session = try fixture.session(id)
        #expect(session.status == .recorded)
        #expect(session.captureInterruptionCount == 1)
        #expect(try samples(session.micAudioURL) == run(Self.before, 1))
        #expect(try samples(session.appAudioURL) == run(Self.before, 1))
        let failure = try #require(fixture.failureLogs.written.first)
        #expect(fixture.failureLogs.written.count == 1)
        #expect(failure.kind == .restartsExhausted)
        #expect(failure.sessionID == id)
        #expect(failure.micFrames == 960)
        #expect(failure.appFrames == 960)
        #expect(failure.restartAttempted)
    }

    @Test
    func exhaustedRestartsFailStopWithTheSessionSavedAndTheFailureLogWritten() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1, consecutiveRestartLimit: 1))
        defer { fixture.remove() }
        let startedAt = fixture.time.date
        let id = try await fixture.start(appProcessID: 1)
        let service = fixture.service
        let recorder = SnapshotRecorder(await service.events(), onEnding: { ending in
            // The session is saved and its finalization scheduled before the ending is sent.
            let saved = try? RecordingSession.fetch(id: id, in: ModelContext(fixture.container))
            #expect(saved?.status == .recorded)
        })
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.healthTick()
        fixture.time.advance(ms: 1_100)
        await fixture.healthTick()
        #expect(fixture.captures.unified.count == 2)

        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(1, on: service)
        await fixture.lastHealthTick()

        #expect(await eventually { recorder.endings.count == 1 })
        #expect(recorder.endings == [RecordingEnding(sessionID: id, reason: .failed(.restartsExhausted))])
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(await service.isRecording() == false)
        #expect(fixture.captures.liveSessionCount == 0)
        let session = try fixture.session(id)
        #expect(session.status == .recorded)
        #expect(session.captureInterruptionCount == 1)
        #expect(try samples(session.micAudioURL) == run(Self.before, 1))

        let failure = try #require(fixture.failureLogs.written.first)
        #expect(fixture.failureLogs.written.count == 1)
        #expect(failure.kind == .restartsExhausted)
        #expect(failure.sessionID == id)
        #expect(failure.startedAt == startedAt)
        #expect(failure.micFrames == 960)
        #expect(failure.appFrames == 960)
        #expect(failure.micWriteFailures == 0)
        #expect(failure.appWriteFailures == 0)
        #expect(failure.restartAttempted)
        #expect(failure.lastError == StubFailure().localizedDescription)
    }

    @Test
    func withRecoveryOffAStallIsNeitherRestartedNorStopped() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1, consecutiveRestartLimit: 1))
        defer { fixture.remove() }
        _ = try await fixture.start(recovery: false)
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        for _ in 0..<3 {
            fixture.time.advance(ms: 1_100)
            await fixture.healthTick()
        }

        #expect(fixture.captures.unified.count == 1)
        #expect(await fixture.service.isRecording())
        #expect(fixture.failureLogs.written.isEmpty)
        _ = await fixture.service.stop()
    }

    @Test
    func aStreamFailureIsRestartedWithoutWaitingForAStall() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 3_600))
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(1, on: fixture.service)

        await fixture.healthTick()

        #expect(fixture.captures.unified.count == 2)
        _ = await fixture.service.stop()
    }

    @Test
    func microphoneAudioThatKeepsArrivingIsNeverRestarted() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1))
        defer { fixture.remove() }
        _ = try await fixture.start()
        for _ in 0..<10 {
            for _ in 0..<50 { try fixture.sendMic(Self.before) }
            await fixture.healthTick()
        }

        #expect(fixture.captures.unified.count == 1)
        _ = await fixture.service.stop()
    }

    @Test
    func healthIsNotJudgedWhilePaused() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1, consecutiveRestartLimit: 1))
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        await fixture.service.pause()
        for _ in 0..<5 {
            fixture.time.advance(ms: 1_100)
            await fixture.healthTick()
        }

        #expect(fixture.captures.unified.count == 1)
        #expect(await fixture.service.isPaused())
        _ = await fixture.service.stop()
    }

    /// No frames are written during a pause, so the time it lasted is not a stall.
    @Test
    func aLongPauseDoesNotMakeTheMicrophoneLookStalledAtResume() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1))
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        await fixture.service.pause()
        fixture.time.advance(ms: 5_000)
        // Still delivering during the pause, so the resume does not restart it.
        try fixture.sendMic(Self.paused)
        try await fixture.service.resume()

        await fixture.healthTick()

        #expect(fixture.captures.unified.count == 1)
        _ = await fixture.service.stop()
    }

    /// The resume check uses the same stall rule and configuration as the health loop.
    @Test
    func resumeJudgesAStalledMicrophoneByTheInjectedThreshold() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1))
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.service.pause()
        fixture.time.advance(ms: 1_500)

        try await fixture.service.resume()

        #expect(fixture.captures.unified.count == 2)
        _ = await fixture.service.stop()
    }

    @Test
    func aMicrophoneStallRightAfterARemovalGetsAGracePeriodBeforeARestart() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1))
        defer { fixture.remove() }
        _ = try await fixture.start(micDeviceID: 2, preferredMic: "device-b")
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()

        fixture.time.advance(ms: 1_100)
        await fixture.healthTick()
        fixture.time.advance(ms: 4_000)
        await fixture.healthTick()
        #expect(fixture.captures.unified.count == 1)

        fixture.time.advance(ms: 1_100)
        await fixture.healthTick()
        #expect(fixture.captures.unified.count == 2)
        _ = await fixture.service.stop()
    }

    /// App frames do not reset the microphone's own restart limit, so a dead microphone with live
    /// app audio still fail-stops.
    @Test
    func aDeadMicrophoneWithLiveAppAudioFailStopsAtItsOwnRestartLimit() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1, consecutiveRestartLimit: 2))
        defer { fixture.remove() }
        let id = try await fixture.start(appProcessID: 1)
        let recorder = SnapshotRecorder(await fixture.service.events())
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.healthTick()
        for restarts in 1...2 {
            for _ in 0..<55 { try fixture.sendUnifiedAppOnly(Self.after, to: try #require(fixture.captures.unified.last)) }
            await fixture.healthTick()
            #expect(fixture.captures.unified.count == restarts + 1)
        }

        for _ in 0..<55 { try fixture.sendUnifiedAppOnly(Self.after, to: try #require(fixture.captures.unified.last)) }
        await fixture.lastHealthTick()

        #expect(await eventually { recorder.endings.count == 1 })
        #expect(recorder.endings.first == RecordingEnding(sessionID: id, reason: .failed(.restartsExhausted)))
        #expect(fixture.captures.unified.count == 3)
    }

    /// A restart that will not start is not a recovery: the budget keeps counting.
    @Test
    func restartsThatDoNotTakeStillExhaustTheBudget() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1, consecutiveRestartLimit: 2))
        defer { fixture.remove() }
        let id = try await fixture.start()
        let recorder = SnapshotRecorder(await fixture.service.events())
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        fixture.captures.failStarts(2)
        for attempts in 1...2 {
            fixture.time.advance(ms: 1_100)
            await fixture.healthTick()
            #expect(fixture.captures.unified.count == attempts + 1)
        }

        fixture.time.advance(ms: 1_100)
        await fixture.lastHealthTick()

        #expect(await eventually { recorder.endings.count == 1 })
        #expect(recorder.endings.first == RecordingEnding(sessionID: id, reason: .failed(.restartsExhausted)))
        #expect(try fixture.session(id).status == .recorded)
    }

    /// A stop ends the checks, and the next recording is judged from a fresh start.
    @Test
    func theNextRecordingIsJudgedFromAFreshStart() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 1))
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        _ = await fixture.service.stop()
        #expect(await eventually { !fixture.healthTicker.isSleeping })

        fixture.time.advance(ms: 10_000)
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.healthTick()

        #expect(fixture.captures.unified.count == 2)
        _ = await fixture.service.stop()
    }

    /// A stream failure the resume already restarted for is not restarted for again.
    @Test
    func aFailureTheResumeHandledIsNotRestartedForAgain() async throws {
        let fixture = try await makeFixture(health: Self.health(stallThreshold: 60))
        defer { fixture.remove() }
        _ = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.healthTick()
        await fixture.service.pause()
        try #require(fixture.captures.unified.last).handleStreamStoppedForTesting(StubFailure())
        await waitForStreamFailures(1, on: fixture.service)
        try await fixture.service.resume()
        #expect(fixture.captures.unified.count == 2)

        try fixture.sendMic(Self.after)
        await fixture.healthTick()

        #expect(fixture.captures.unified.count == 2)
        _ = await fixture.service.stop()
    }
}

// MARK: - Start

extension RecordingServicePauseTests {
    private static let capturedB = AudioInputDevice(id: 2, uid: "device-b", name: "Name of device-b")

    @Test
    func aStartReturnsWhatWasCapturedOnlyAfterTheStartCheckPasses() async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        let startedAt = fixture.time.date
        let starting = Task {
            try await fixture.startRecording(fixture.request(appProcessID: 7, micDeviceID: 2, preferredMic: "device-b"))
        }
        await fixture.waitForStartCheck()
        #expect(await eventually { recorder.phases.last == .starting })
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.waitForMicFrames(960)
        #expect(recorder.phases.filter { $0 != .idle } == [.starting])

        fixture.checkTicker.tick()
        let started = try await starting.value

        #expect(fixture.checkTicker.requested == [.seconds(1)])
        #expect(started.startedAt == startedAt)
        #expect(started.isAppCaptured)
        #expect(!started.isScreenCaptured)
        #expect(started.microphone == Self.capturedB)
        #expect(try fixture.session(started.sessionID).status == .recording)
        #expect(await eventually { recorder.phases.last == .recording })
        #expect(await fixture.service.stopReturningSession() == started.sessionID)
        let chunks = await fixture.chunks()
        #expect(chunks.filter { $0.pauseNumber == nil }.count == 2)
    }

    @Test(arguments: [false, true])
    func aStartWithNothingWrittenRestartsCaptureOnceAndPassesWhenAudioArrives(withApp: Bool) async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        let starting = Task { try await fixture.start(appProcessID: withApp ? 7 : nil) }
        await fixture.waitForStartCheck()
        fixture.checkTicker.tick()
        #expect(await eventually { fixture.captures.unified.count == 2 })
        await fixture.waitForStartCheck()
        try fixture.sendUnified(Self.before, to: try #require(fixture.captures.unified.last))
        await fixture.waitForMicFrames(960)
        #expect(recorder.phases.filter { $0 != .idle } == [.starting])
        fixture.checkTicker.tick()
        let id = try await starting.value

        #expect(fixture.captures.unified.map(\.hasAppSource) == [withApp, withApp])
        #expect(fixture.failureLogs.written.isEmpty)
        _ = await fixture.service.stop()
        let saved = try fixture.session(id)
        #expect((saved.appAudioURL != nil) == withApp)
        #expect(try samples(saved.micAudioURL) == run(Self.before, 1))
    }

    @Test(arguments: [false, true])
    func aStartThatStaysSilentFailsAfterTheFailureLogAndKeepsItsSessionMarkedFailed(restartFails: Bool) async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        let startedAt = fixture.time.date
        let starting = Task { try await fixture.start() }
        await fixture.waitForStartCheck()
        if restartFails { fixture.captures.failStarts(1) }
        fixture.checkTicker.tick()
        if !restartFails {
            #expect(await eventually { fixture.captures.unified.count == 2 })
            await fixture.waitForStartCheck()
            fixture.checkTicker.tick()
        }

        var failedSessionID: UUID?
        do {
            _ = try await starting.value
            Issue.record("Expected the start to fail")
        } catch let failure as RecordingStartCheckFailure {
            failedSessionID = failure.sessionID
        }
        let sessionID = try #require(failedSessionID)

        let log = try #require(fixture.failureLogs.written.first)
        #expect(fixture.failureLogs.written.count == 1)
        #expect(log.kind == .startVerification)
        #expect(log.sessionID == sessionID)
        #expect(log.startedAt == startedAt)
        #expect(log.micFrames == 0)
        #expect(log.appFrames == nil)
        #expect(log.restartAttempted == !restartFails)
        #expect(log.lastError == nil)
        let session = try fixture.session(sessionID)
        #expect(session.status == .error("Recording produced no audio."))
        #expect(session.errorMessage == "Recording produced no audio.")
        #expect(await fixture.service.isRecording() == false)
        #expect(fixture.captures.liveSessionCount == 0)
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(recorder.phases.filter { $0 != .idle } == [.starting])
        #expect(recorder.endings.isEmpty)
    }

    @Test
    func aFailedAppCaptureFallsBackToTheMicrophoneAlone() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        fixture.captures.failStarts(1)
        let started = try await fixture.startRecording(fixture.request(appProcessID: 7, micDeviceID: 2, preferredMic: "device-b"))

        #expect(!started.isAppCaptured)
        #expect(started.microphone == Self.capturedB)
        #expect(fixture.captures.unified.map(\.hasAppSource) == [true, false])
        #expect(fixture.captures.unified.map(\.currentMicDeviceUID) == ["device-b", "device-b"])
        #expect(try fixture.session(started.sessionID).appAudioURL == nil)
        _ = await fixture.service.stop()
    }

    @Test
    func aFailedChosenMicrophoneFallsBackToTheSystemDefaultAndKeepsThePreferredMicForItsReturn() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        fixture.captures.failStarts(1)
        let started = try await fixture.startRecording(fixture.request(micDeviceID: 2, preferredMic: "device-b"))

        #expect(started.microphone == nil)
        #expect(fixture.captures.unified.map(\.currentMicDeviceUID) == ["device-b", nil])
        fixture.hardware.unplug("device-b")
        await fixture.hardware.change()
        fixture.hardware.plug("device-b", id: 4)
        await fixture.hardware.change()
        #expect(fixture.captures.unified.last?.currentMicDeviceUID == "device-b")
        _ = await fixture.service.stop()
    }

    @Test
    func aStartThatFailsWithTheAppAndTheChosenMicrophoneTriesThreeTimesAndThrowsTheLastError() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        fixture.captures.failStarts(3)
        do {
            _ = try await fixture.startRecording(fixture.request(appProcessID: 7, micDeviceID: 2, preferredMic: "device-b"))
            Issue.record("Expected the start to fail")
        } catch {
            guard case RecordingError.failedToStart(let reason)? = error as? RecordingError else {
                Issue.record("Expected failedToStart, got \(error)")
                return
            }
            #expect(error.localizedDescription == "Failed to start recording: \(reason)")
        }
        #expect(fixture.captures.unified.map(\.hasAppSource) == [true, false, false])
        #expect(fixture.captures.unified.map(\.currentMicDeviceUID) == ["device-b", "device-b", nil])
        #expect(try ModelContext(fixture.container).fetch(FetchDescriptor<RecordingSession>()).isEmpty)
        #expect(await fixture.service.isRecording() == false)
    }

    @Test(arguments: [false, true])
    func aStopWhileTheStartIsCheckedSavesTheRecordingAsARequestedStop(duringRestart: Bool) async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let recorder = SnapshotRecorder(await fixture.service.events())
        let starting = Task { try await fixture.start() }
        await fixture.waitForStartCheck()
        if duringRestart {
            // Nothing written: the check restarts capture, and the stop arrives during the restart.
            fixture.suspender.arm(.captureStart)
            fixture.checkTicker.tick()
            try #require(await fixture.suspender.waitUntilHolding())
        } else {
            try fixture.sendMic(Self.before)
            await fixture.waitForMicFrames(960)
        }

        let service = fixture.service
        let stopping = Task { await service.stopReturningSession() }
        if duringRestart { fixture.suspender.release() }
        let stopped = await stopping.value
        do {
            _ = try await starting.value
            Issue.record("Expected the start to end without a RecordingStart")
        } catch {
            #expect(error is CancellationError)
        }

        let sessions = try ModelContext(fixture.container).fetch(FetchDescriptor<RecordingSession>())
        if duringRestart {
            // No audio was written, so the start counts as cancelled.
            #expect(stopped == nil)
            #expect(sessions.isEmpty)
            #expect(recorder.endings.isEmpty)
        } else {
            let id = try #require(stopped)
            #expect(sessions.map(\.id) == [id])
            let session = try fixture.session(id)
            #expect(session.status == .recorded)
            #expect(try samples(session.micAudioURL) == run(Self.before, 1))
            #expect(await eventually { recorder.endings == [RecordingEnding(sessionID: id, reason: .requested)] })
        }
        #expect(fixture.failureLogs.written.isEmpty)
        #expect(await fixture.service.isRecording() == false)
        #expect(await eventually { fixture.captures.liveSessionCount == 0 })
        #expect(await eventually { recorder.phases.last == .idle })
        #expect(!recorder.phases.contains(.recording))

        let next = Task { try await fixture.start() }
        await fixture.waitForStartCheck()
        try fixture.sendMic(Self.after)
        await fixture.waitForMicFrames(960)
        fixture.checkTicker.tick()
        let id = try await next.value
        #expect(await fixture.service.stopReturningSession() == id)
    }

    @Test
    func pauseAndResumeDoNothingWhileTheStartIsChecked() async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let starting = Task { try await fixture.start() }
        await fixture.waitForStartCheck()
        try fixture.sendMic(Self.before)
        await fixture.waitForMicFrames(960)

        await fixture.service.pause()
        #expect(await fixture.service.isPaused() == false)
        try await fixture.service.resume()

        fixture.checkTicker.tick()
        _ = try await starting.value
        #expect(await fixture.service.isPaused() == false)
        _ = await fixture.service.stop()
    }

    @Test
    func theHealthLoopStartsOnlyAfterTheStartCheckPasses() async throws {
        let fixture = try await makeFixture(startCheck: .heldByTicker)
        defer { fixture.remove() }
        let starting = Task { try await fixture.start() }
        await fixture.waitForStartCheck()
        try fixture.sendMic(Self.before)
        await fixture.waitForMicFrames(960)
        #expect(fixture.healthTicker.requested.isEmpty)

        fixture.checkTicker.tick()
        _ = try await starting.value
        await fixture.waitForHealthWait()
        #expect(fixture.healthTicker.requested == [RecordingService.captureHealthInterval])
        _ = await fixture.service.stop()
    }

    @Test
    func eachStartReadsTheAudioSyncFlagsCurrentAtItsStart() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let first = try await fixture.start(recovery: false)
        _ = await fixture.service.stop()
        let second = try await fixture.start(recovery: true)
        _ = await fixture.service.stop()

        #expect(try fixture.session(first).audioSyncFlags == AudioSyncFlags(isTimelineMixdownEnabled: true, isCaptureHealthRecoveryEnabled: false))
        #expect(try fixture.session(second).audioSyncFlags == AudioSyncFlags(isTimelineMixdownEnabled: true, isCaptureHealthRecoveryEnabled: true))
    }
}

// MARK: - Reached through the fakes

/// States the removed test hooks used to set, reached by driving the fake capture and hardware.
extension RecordingServicePauseTests {
    @Test
    func aStopOfARecordingWhoseSessionRowIsGoneFinishesTheLiveAudioAndNamesNoSession() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let id = try await fixture.start()
        let context = ModelContext(fixture.container)
        context.delete(try #require(try RecordingSession.fetch(id: id, in: context)))
        try context.save()
        let recorder = SnapshotRecorder(await fixture.service.events())

        await fixture.service.stop()

        #expect(await eventually { recorder.endings.count == 1 })
        #expect(recorder.endings.first?.sessionID == nil)
        var live = fixture.audio.stream.makeAsyncIterator()
        while await live.next() != nil {}
    }

    @Test
    func aRetargetWhileIdleDoesNothing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(micDeviceID: 1, preferredMic: "device-a")
        await fixture.service.stop()

        await fixture.service.retargetMic(AudioInputDevice(id: 2, uid: "device-b", name: "device-b"))

        #expect(fixture.captures.updatedMicDeviceUIDs.isEmpty)
        #expect(fixture.captures.unified.count == 1)
    }

    @Test
    func aHardwareChangeWhileOnThePreferredMicChangesNothing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(micDeviceID: 1, preferredMic: "device-a")
        try fixture.sendMic(Self.before)
        #expect(fixture.hardware.isObserved)

        await fixture.hardware.change()

        #expect(fixture.captures.updatedMicDeviceUIDs.isEmpty)
        #expect(fixture.captures.unified.count == 1)
        await fixture.service.stop()
        #expect(!fixture.hardware.isObserved)
    }

    @Test
    func aHardwareChangeWhileThePreferredMicIsAbsentStaysOnTheMicCaptured() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        _ = try await fixture.start(micDeviceID: 1, preferredMic: "device-z")
        try fixture.sendMic(Self.before)

        await fixture.hardware.change()

        #expect(fixture.captures.updatedMicDeviceUIDs.isEmpty)
        #expect(fixture.captures.unified.last?.currentMicDeviceUID == "device-a")
        await fixture.service.stop()
    }

    @Test
    func writeFailuresDuringARecordingAreSavedAsItsMarker() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let id = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.waitForMicFrames(960)
        let session = try #require(fixture.captures.unified.last)
        session.micHandler.streamer.close()
        for _ in 0..<3 { try fixture.sendMic(Self.before) }
        let deadline = Date().addingTimeInterval(5)
        while session.micWriteFailureCount < 3, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        await fixture.service.stop()

        let saved = try fixture.session(id)
        #expect(saved.captureWriteFailureCount == 3)
        #expect(saved.hadCaptureWriteFailures)
        // A caveat, not a failure: the audio it captured is intact.
        #expect(saved.status == .recorded)
    }

    @Test
    func restartsDuringARecordingAreSavedAsItsInterruptionCountAndTheNextRecordingStartsClean() async throws {
        let fixture = try await makeFixture()
        defer { fixture.remove() }
        let first = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.waitForMicFrames(960)
        #expect(await fixture.service.restartAudioCaptureInPlace())
        #expect(await fixture.service.restartAudioCaptureInPlace())
        await fixture.service.stop()

        let second = try await fixture.start()
        try fixture.sendMic(Self.before)
        await fixture.waitForMicFrames(960)
        await fixture.service.stop()

        #expect(try fixture.session(first).captureInterruptionCount == 2)
        #expect(try fixture.session(first).wasCaptureInterrupted)
        #expect(try fixture.session(second).captureInterruptionCount == nil)
    }
}
