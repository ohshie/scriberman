import CoreAudio
import CoreGraphics
import Foundation
import SwiftData
@testable import Scriberman

final class MockRecordingService: RecordingServiceProtocol, @unchecked Sendable {
    var isRecordingOverride = false
    var audioLevelOverride: Float = 0
    var startShouldThrow: RecordingError?
    var startReturns: UUID = UUID()
    var stopReturns: UUID?
    /// Every start asked for, oldest first.
    var startCalls: [StartCall] = []
    /// When set, the start falls back to the microphone alone, as the service does when the app
    /// cannot be captured.
    var startFallsBackToMicOnly = false
    /// When set, the start falls back to the system default microphone, as the service does when
    /// the chosen microphone cannot be captured.
    var startFallsBackToDefaultMic = false
    /// When set, the start fails its start check with this session.
    var startCheckFailsWithSessionID: UUID?

    struct StartCall {
        let request: RecordingRequest
        var workspace: Workspace { request.workspace }
        var micDeviceID: AudioDeviceID? { request.microphone?.id }
        var preferredMicDeviceUID: String? { request.preferredMicrophoneUID }
        var captureDisplayID: CGDirectDisplayID? { request.displayID }
        var capturedAppName: String? { request.app?.name }
        var appProcessID: pid_t? { request.app?.processID }
        var title: String? { request.title }
    }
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

    /// When set, a start waits at this gate before it records the call.
    var startGate: AsyncGate?

    func start(_ request: RecordingRequest) async throws -> RecordingStart {
        if let startGate {
            await startGate.pass()
        }
        startCalls.append(StartCall(request: request))
        if let startShouldThrow {
            throw startShouldThrow
        }
        if let startCheckFailsWithSessionID {
            throw RecordingStartCheckFailure(sessionID: startCheckFailsWithSessionID)
        }
        let live = LiveRecordingSession()
        self.liveAudioContinuation = live.audio.continuation
        lastStartCapturedDisplay = request.displayID != nil
        elapsedOverride = 0
        let startedAt = Date()
        self.startedAt = startedAt
        lastResumedAt = nil
        let appCaptured = request.app != nil && !startFallsBackToMicOnly && !startFallsBackToDefaultMic
        var sessionID = startReturns
        if let persistsSessionsIn {
            let context = ModelContext(persistsSessionsIn)
            let session = RecordingSession(
                duration: 0,
                micAudioURL: "/tmp/mock-mic.wav",
                appAudioURL: appCaptured ? "/tmp/mock-app.wav" : nil,
                title: request.title ?? "",
                capturedAppName: appCaptured ? request.app?.name : nil,
                status: .recording
            )
            context.insert(session)
            try? context.save()
            persistedSessionID = session.id
            sessionID = session.id
        }
        return RecordingStart(
            sessionID: sessionID,
            startedAt: startedAt,
            isAppCaptured: appCaptured,
            isScreenCaptured: screenCaptureActiveOverride ?? (request.displayID != nil),
            microphone: startFallsBackToDefaultMic ? nil : request.microphone,
            live: live
        )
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

    private var subscribers: [UUID: RecordingEventMailbox] = [:]
    /// Subscriptions to `events()` still open.
    @MainActor var subscriberCount: Int { subscribers.count }

    func events() async -> AsyncStream<RecordingEvent> {
        // Endings are never dropped, as on the real service.
        let mailbox = RecordingEventMailbox()
        let id = UUID()
        // On the main actor, where tests set the overrides.
        let task = Task { @MainActor [weak self] in
            self?.subscribers[id] = mailbox
            while !Task.isCancelled {
                guard let snapshot = self?.snapshot, let interval = self?.snapshotInterval else { break }
                mailbox.send(.snapshot(snapshot))
                try? await Task.sleep(for: interval)
            }
            mailbox.finish()
        }
        return mailbox.makeStream {
            task.cancel()
            Task { @MainActor [weak self] in self?.subscribers[id] = nil }
        }
    }

    /// Sends `ending` to every subscriber, as the service does when a recording ends.
    @MainActor
    func sendEnding(_ ending: RecordingEnding) {
        for mailbox in subscribers.values { mailbox.send(.ending(ending)) }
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

extension RecordingService {
    /// For tests that build a real service and do not check capture health: the health loop waits
    /// until the recording ends, so it never restarts or stops capture on its own.
    static let healthChecksNever: SnapshotSleep = { _ in try await Task.sleep(for: .seconds(86_400)) }
    /// For tests that do not check the failure log. The real writer reads the unified log for
    /// seconds.
    static let failureLogDiscarded: FailureLogWriter = { _, _ in }
}

extension RecordingService {
    /// For tests that build a real service and do not check the start: the check passes at once,
    /// with or without audio written.
    static let startCheckPassesAtOnce = StartCheck(delay: .zero, sleep: { _ in }, verdict: { _, _ in .unverifiable })

    /// Starts a recording of a request built from these values and returns its session.
    @discardableResult
    func start(
        in workspace: Workspace,
        micDeviceID: AudioDeviceID? = nil,
        preferredMicDeviceUID: String? = nil,
        captureDisplayID: CGDirectDisplayID? = nil,
        capturedAppName: String? = nil,
        appProcessID: pid_t? = nil,
        title: String? = nil
    ) async throws -> UUID {
        try await start(RecordingRequest(
            workspace: workspace,
            title: title,
            microphone: micDeviceID.map { AudioInputDevice(id: $0, uid: "device-\($0)", name: "Device \($0)") },
            preferredMicrophoneUID: preferredMicDeviceUID,
            app: appProcessID.map { RecordingRequest.App(name: capturedAppName ?? "App", processID: $0) },
            displayID: captureDisplayID
        )).sessionID
    }
}
