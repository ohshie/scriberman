import CoreAudio
import CoreGraphics
import Foundation
import SwiftData
@testable import Scriberman

final class MockRecordingService: RecordingServiceProtocol, @unchecked Sendable {
    var isRecordingOverride = false
    var audioLevelOverride: Float = 0
    var startShouldThrow: RecordingError?
    var startThrowSequence: [RecordingError] = []
    var startReturns: UUID = UUID()
    var stopReturns: UUID?
    var startCalls: [(workspace: Workspace, micDeviceID: AudioDeviceID?, preferredMicDeviceUID: String?, captureDisplayID: CGDirectDisplayID?, capturedAppName: String?, appProcessID: pid_t?, title: String?, audioSyncFlags: AudioSyncFlags)] = []
    var retargetMicCalls: [String?] = []
    var pendingError: RecordingError?

    var liveAudioContinuation: AsyncStream<LiveAudioChunk>.Continuation?

    /// When set, a successful start saves a recording session to this container, as the real
    /// service does, and returns its id instead of `startReturns`. Stop then returns that id
    /// unless `stopReturns` is set.
    var persistsSessionsIn: ModelContainer?
    private var persistedSessionID: UUID?
    /// When set, what `isScreenCaptureActive()` answers. Otherwise it answers whether the last
    /// successful start asked for a display.
    var screenCaptureActiveOverride: Bool?
    private var lastStartCapturedDisplay = false

    func isRecording() async -> Bool {
        isRecordingOverride
    }

    func audioLevel() async -> Float {
        max(audioLevelsOverride.mic, max(audioLevelsOverride.app, audioLevelOverride))
    }

    var audioLevelsOverride: (mic: Float, app: Float) = (0, 0)

    func audioLevels() async -> (mic: Float, app: Float) {
        (max(audioLevelsOverride.mic, audioLevelOverride), audioLevelsOverride.app)
    }

    var activityTimestampsOverride: (mic: Date?, app: Date?) = (nil, nil)

    func activityTimestamps() async -> (mic: Date?, app: Date?) {
        activityTimestampsOverride
    }

    /// Frame counts returned by `captureFrameCounts()`. Successive verification passes pop from
    /// the front when more than one is queued, so a test can model "dead, then healthy after the
    /// restart" without timing games.
    var frameCountQueue: [(mic: Int64?, app: Int64?)] = [(mic: 512, app: nil)]
    private(set) var frameCountCallCount = 0
    var writeFailureCounts: (mic: Int, app: Int) = (0, 0)

    func captureFrameCounts() async -> (mic: Int64?, app: Int64?, micWriteFailures: Int, appWriteFailures: Int) {
        frameCountCallCount += 1
        let counts = frameCountQueue.count > 1 ? frameCountQueue.removeFirst() : (frameCountQueue.first ?? (mic: 512, app: nil))
        return (counts.mic, counts.app, writeFailureCounts.mic, writeFailureCounts.app)
    }

    /// Snapshots returned by `captureHealthSnapshot()`. Deliberately separate state from
    /// `frameCountQueue`: capture-health evaluation and start verification run concurrently on the
    /// same recording, and sharing a pop-once queue would make each one consume the other's
    /// fixtures.
    var captureHealthSnapshotQueue: [CaptureHealthMonitor.Snapshot] = [
        CaptureHealthMonitor.Snapshot(micFrames: 512, appFrames: nil)
    ]
    private(set) var captureHealthSnapshotCallCount = 0

    /// When set, answers `captureHealthSnapshot()` in place of the queue.
    var captureHealthSnapshotProvider: (() -> CaptureHealthMonitor.Snapshot)?

    func captureHealthSnapshot() async -> CaptureHealthMonitor.Snapshot {
        captureHealthSnapshotCallCount += 1
        if let captureHealthSnapshotProvider {
            return captureHealthSnapshotProvider()
        }
        let fallback = CaptureHealthMonitor.Snapshot(micFrames: 512, appFrames: nil)
        guard captureHealthSnapshotQueue.count > 1 else {
            return captureHealthSnapshotQueue.first ?? fallback
        }
        return captureHealthSnapshotQueue.removeFirst()
    }

    var restartAudioCaptureResult = true
    private(set) var restartAudioCaptureCallCount = 0

    func restartAudioCapture() async -> Bool {
        restartAudioCaptureCallCount += 1
        return restartAudioCaptureResult
    }

    var restartAudioCaptureInPlaceResult = true
    private(set) var restartAudioCaptureInPlaceCallCount = 0

    func restartAudioCaptureInPlace() async -> Bool {
        restartAudioCaptureInPlaceCallCount += 1
        return restartAudioCaptureInPlaceResult
    }

    /// When set, a start waits at this gate before it records the call.
    var startGate: AsyncGate?

    func startRecording(
        in workspace: Workspace,
        micDeviceID: AudioDeviceID?,
        preferredMicDeviceUID: String?,
        captureDisplayID: CGDirectDisplayID?,
        capturedAppName: String?,
        appProcessID: pid_t?,
        title: String?,
        liveAudioContinuation: AsyncStream<LiveAudioChunk>.Continuation?,
        liveAudioClock: LiveCaptureClock?,
        audioSyncFlags: AudioSyncFlags
    ) async throws(RecordingError) -> UUID {
        if let startGate {
            await startGate.pass()
        }
        startCalls.append((
            workspace: workspace,
            micDeviceID: micDeviceID,
            preferredMicDeviceUID: preferredMicDeviceUID,
            captureDisplayID: captureDisplayID,
            capturedAppName: capturedAppName,
            appProcessID: appProcessID,
            title: title,
            audioSyncFlags: audioSyncFlags
        ))
        if !startThrowSequence.isEmpty {
            throw startThrowSequence.removeFirst()
        }
        if let startShouldThrow {
            throw startShouldThrow
        }
        self.liveAudioContinuation = liveAudioContinuation
        lastStartCapturedDisplay = captureDisplayID != nil
        elapsedOverride = 0
        startedAt = Date()
        lastResumedAt = nil
        guard let persistsSessionsIn else {
            return startReturns
        }
        let context = ModelContext(persistsSessionsIn)
        let session = RecordingSession(
            duration: 0,
            micAudioURL: "/tmp/mock-mic.wav",
            appAudioURL: appProcessID != nil ? "/tmp/mock-app.wav" : nil,
            title: title ?? "",
            capturedAppName: capturedAppName,
            status: .recording
        )
        context.insert(session)
        try? context.save()
        persistedSessionID = session.id
        return session.id
    }

    /// On the main actor, so concurrent callers are serialized as the real actor serializes them.
    @MainActor
    @discardableResult
    func stop() async -> UUID? {
        calls.append("stop")
        isPausedValue = false
        liveAudioContinuation?.finish()
        liveAudioContinuation = nil
        defer { persistedSessionID = nil }
        return stopReturns ?? persistedSessionID
    }

    func isScreenCaptureActive() async -> Bool {
        screenCaptureActiveOverride ?? lastStartCapturedDisplay
    }

    func consumePendingError() async -> RecordingError? {
        defer { pendingError = nil }
        return pendingError
    }

    func retargetMic(desiredDeviceUID: String?) async {
        retargetMicCalls.append(desiredDeviceUID)
    }

    // MARK: - Pause and resume

    /// The order of pause, resume and stop calls, each recorded when the call begins.
    private(set) var calls: [String] = []
    var pauseCallCount: Int { calls.filter { $0 == "pause" }.count }
    var resumeCallCount: Int { calls.filter { $0 == "resume" }.count }
    var pauseResult = true
    var resumeResult = true
    /// When set, a resume waits at this gate before it answers.
    var resumeGate: AsyncGate?
    private(set) var isPausedValue = false

    @MainActor
    func pause() async {
        calls.append("pause")
        if pauseResult {
            isPausedValue = true
        }
    }

    @MainActor
    func resume() async throws {
        calls.append("resume")
        if let resumeGate {
            await resumeGate.pass()
        }
        calls.append("resumed")
        guard resumeResult else { throw RecordingResumeError.captureNotRestarted }
        if isPausedValue { lastResumedAt = Date() }
        isPausedValue = false
    }

    private(set) var startCheckPassedOnAppAudioAloneNoted = false

    func noteStartCheckPassedOnAppAudioAlone() async {
        startCheckPassedOnAppAudioAloneNoted = true
    }

    func isPaused() async -> Bool {
        isPausedValue
    }

    var capturedMicrophoneOverride: CapturedMicrophone?

    func capturedMicrophone() async -> CapturedMicrophone? {
        capturedMicrophoneOverride
    }

    // MARK: - Snapshots

    /// Elapsed time of the current recording. Each successful start resets it to zero.
    var elapsedOverride: TimeInterval = 0
    /// When set, the start time snapshots carry. Otherwise the time of the last successful start.
    var startedAtOverride: Date?
    private var startedAt: Date?
    private var lastResumedAt: Date?
    /// How often a subscription receives a snapshot.
    var snapshotInterval: Duration = .milliseconds(50)

    /// A snapshot built from the overrides. The phase follows `isRecordingOverride` and pause.
    var snapshot: RecordingSnapshot {
        guard isRecordingOverride else { return .idle }
        let levels = isPausedValue ? RecordingLevels.silent : RecordingLevels(
            mic: max(audioLevelsOverride.mic, audioLevelOverride), app: audioLevelsOverride.app
        )
        return RecordingSnapshot(
            phase: isPausedValue ? .paused : .recording,
            elapsed: elapsedOverride,
            capturedMicrophone: capturedMicrophoneOverride,
            levels: levels,
            activityTimestamps: RecordingActivity(mic: activityTimestampsOverride.mic, app: activityTimestampsOverride.app),
            startedAt: startedAtOverride ?? startedAt,
            lastResumedAt: lastResumedAt
        )
    }

    func events() async -> AsyncStream<RecordingEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: RecordingEvent.self, bufferingPolicy: .bufferingNewest(1))
        // On the main actor, where tests set the overrides.
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let snapshot = self?.snapshot, let interval = self?.snapshotInterval else { break }
                continuation.yield(.snapshot(snapshot))
                try? await Task.sleep(for: interval)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

/// Holds whoever calls `pass()` until `open()`. `waitUntilHolding()` returns once someone waits.
actor AsyncGate {
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            held.append(continuation)
            watchers.forEach { $0.resume() }
            watchers = []
        }
    }

    func waitUntilHolding() async {
        guard held.isEmpty, !isOpen else { return }
        await withCheckedContinuation { watchers.append($0) }
    }

    func open() {
        isOpen = true
        held.forEach { $0.resume() }
        held = []
    }
}
