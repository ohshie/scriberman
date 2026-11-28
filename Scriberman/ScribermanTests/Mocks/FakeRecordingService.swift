import CoreAudio
import CoreGraphics
import Foundation
import SwiftData
@testable import Scriberman

/// The Recording service's interface over a recording held in memory. Snapshots are sent on
/// every change, never on a timer. Its state lives on the main actor, where tests drive it.
final class FakeRecordingService: RecordingServiceProtocol, @unchecked Sendable {
    nonisolated init() {}

    // MARK: Start

    /// Every start asked for, oldest first.
    @MainActor private(set) var requests: [RecordingRequest] = []
    /// Every start asked for, in the terms of the old start call.
    @MainActor var startCalls: [StartCall] { requests.map(StartCall.init) }

    struct StartCall {
        let request: RecordingRequest
        var micDeviceID: AudioDeviceID? { request.microphone?.id }
        var preferredMicDeviceUID: String? { request.preferredMicrophoneUID }
        var captureDisplayID: CGDirectDisplayID? { request.displayID }
        var capturedAppName: String? { request.app?.name }
        var appProcessID: pid_t? { request.app?.processID }
        var title: String? { request.title }
    }

    /// When set, a start throws it.
    @MainActor var startError: (any Error)?
    /// When set, the start falls back to the microphone alone.
    @MainActor var startFallsBackToMicOnly = false
    /// When set, the start falls back to the system default microphone.
    @MainActor var startFallsBackToDefaultMic = false
    /// When set, whether screen capture started. Otherwise it started when a display was asked for.
    @MainActor var screenCaptured: Bool?
    /// When set, a start saves a recording session here, as the service does, and returns its id.
    @MainActor var persistsSessionsIn: ModelContainer?
    /// The session id a start returns when it saves none.
    @MainActor var sessionID = UUID()
    /// When set, a start waits here with the phase `starting`.
    @MainActor var startGate: AsyncGate?
    /// The microphone snapshots report once a start succeeds.
    @MainActor var capturedMicrophoneAtStart: CapturedMicrophone?
    /// The live session of the last start.
    @MainActor private(set) var live: LiveRecordingSession?

    // MARK: Commands

    /// Stop, pause and resume calls in the order they began.
    @MainActor private(set) var calls: [String] = []
    @MainActor var pauseCallCount: Int { calls.filter { $0 == "pause" }.count }
    @MainActor var resumeCallCount: Int { calls.filter { $0 == "resume" }.count }
    @MainActor private(set) var retargets: [AudioInputDevice?] = []
    /// When false, a pause leaves the recording running, as a pause cancelled while it waited for
    /// microphone audio does.
    @MainActor var pauseTakesEffect = true
    /// When set, a resume throws it and the recording stays paused.
    @MainActor var resumeError: (any Error)?
    @MainActor var pauseGate: AsyncGate?
    @MainActor var resumeGate: AsyncGate?
    @MainActor var stopGate: AsyncGate?

    // MARK: State

    @MainActor private(set) var snapshot = RecordingSnapshot.idle
    @MainActor private var recordingSessionID: UUID?
    @MainActor private var startCancelled = false
    @MainActor private var stopTask: Task<Void, Never>?
    @MainActor private var subscribers: [UUID: RecordingEventMailbox] = [:]
    /// Subscriptions to `events()` still open.
    @MainActor var subscriberCount: Int { subscribers.count }

    @MainActor
    func start(_ request: RecordingRequest) async throws -> RecordingStart {
        requests.append(request)
        startCancelled = false
        publish { $0 = .idle; $0.phase = .starting }
        if let startGate {
            await startGate.pass()
        }
        if startCancelled {
            publish { $0 = .idle }
            throw CancellationError()
        }
        if let startError {
            publish { $0 = .idle }
            throw startError
        }
        let appCaptured = request.app != nil && !startFallsBackToMicOnly && !startFallsBackToDefaultMic
        var id = sessionID
        if let persistsSessionsIn {
            let context = ModelContext(persistsSessionsIn)
            let session = RecordingSession(
                duration: 0,
                micAudioURL: "/tmp/fake-mic.wav",
                appAudioURL: appCaptured ? "/tmp/fake-app.wav" : nil,
                title: request.title ?? "",
                capturedAppName: appCaptured ? request.app?.name : nil,
                status: .recording
            )
            context.insert(session)
            try? context.save()
            id = session.id
        }
        recordingSessionID = id
        let live = LiveRecordingSession()
        self.live = live
        let startedAt = Date()
        let microphone = capturedMicrophoneAtStart
        publish {
            $0.phase = .recording
            $0.startedAt = startedAt
            $0.capturedMicrophone = microphone
        }
        return RecordingStart(
            sessionID: id,
            startedAt: startedAt,
            isAppCaptured: appCaptured,
            isScreenCaptured: screenCaptured ?? (request.displayID != nil),
            microphone: startFallsBackToDefaultMic ? nil : request.microphone,
            live: live
        )
    }

    @MainActor
    func stop() async {
        calls.append("stop")
        if let stopTask {
            return await stopTask.value
        }
        switch snapshot.phase {
        case .idle, .stopping:
            return
        case .starting:
            startCancelled = true
            await startGate?.open()
            return
        case .recording, .paused:
            let task = Task { @MainActor in await end(.requested) }
            stopTask = task
            await task.value
            stopTask = nil
        }
    }

    @MainActor
    func pause() async {
        calls.append("pause")
        guard snapshot.phase == .recording else { return }
        if let pauseGate {
            await pauseGate.pass()
        }
        guard pauseTakesEffect, snapshot.phase == .recording else { return }
        publish { $0.phase = .paused }
    }

    @MainActor
    func resume() async throws {
        calls.append("resume")
        guard snapshot.phase == .paused else { return }
        if let resumeGate {
            await resumeGate.pass()
        }
        if let resumeError {
            throw resumeError
        }
        guard snapshot.phase == .paused else { return }
        publish {
            $0.phase = .recording
            $0.lastResumedAt = Date()
        }
    }

    @MainActor
    func retargetMic(_ device: AudioInputDevice?) async {
        retargets.append(device)
    }

    @MainActor
    func events() async -> AsyncStream<RecordingEvent> {
        let mailbox = RecordingEventMailbox()
        let id = UUID()
        subscribers[id] = mailbox
        mailbox.send(.snapshot(snapshot))
        return mailbox.makeStream {
            Task { @MainActor [weak self] in self?.subscribers[id] = nil }
        }
    }

    // MARK: Driving

    /// Changes the recording under way and sends the snapshot, as the service's ticker does.
    @MainActor
    func update(_ change: (inout RecordingSnapshot) -> Void) {
        publish(change)
    }

    /// The error the next ending carries, as the service's pending capture error.
    @MainActor var pendingError: RecordingError?

    /// Stops the recording as the service does when capture cannot be recovered.
    @MainActor
    func failStop() async {
        await end(.failed(.restartsExhausted))
    }

    /// Finishes the live audio stream of the last start, as the service does at a stop.
    @MainActor
    private func end(_ reason: RecordingEnding.Reason) async {
        publish { $0.phase = .stopping }
        if let stopGate {
            await stopGate.pass()
        }
        live?.audio.continuation.finish()
        send(.ending(RecordingEnding(sessionID: recordingSessionID, reason: reason, error: pendingError)))
        pendingError = nil
        recordingSessionID = nil
        publish { $0 = .idle }
    }

    @MainActor
    private func publish(_ change: (inout RecordingSnapshot) -> Void) {
        change(&snapshot)
        if snapshot.phase != .recording && snapshot.phase != .paused {
            snapshot.capturedMicrophone = nil
        }
        send(.snapshot(snapshot))
    }

    @MainActor
    private func send(_ event: RecordingEvent) {
        for mailbox in subscribers.values { mailbox.send(event) }
    }
}

extension RecordingServiceProtocol {
    /// Stops the recording and returns the session its ending names, read from the events.
    @discardableResult
    func stopReturningSession() async -> UUID? {
        await stopReturningEnding()?.sessionID
    }

    /// Stops the recording and returns its ending, read from the events. Nil when nothing was
    /// recording or the stop sent no ending.
    @discardableResult
    func stopReturningEnding() async -> RecordingEnding? {
        let events = await events()
        await stop()
        var ending: RecordingEnding?
        for await event in events {
            switch event {
            case .ending(let value):
                ending = value
            case .snapshot(let snapshot) where snapshot.phase == .idle:
                return ending
            case .snapshot:
                continue
            }
        }
        return ending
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

/// A participant that builds requests from the choice alone and records what the coordinator
/// tells it.
@MainActor
final class StubRecordingParticipant: RecordingParticipant {
    let workspace = Workspace(rootURL: URL(fileURLWithPath: "/tmp/workspace"))
    /// When set, building a request throws it.
    var requestError: (any Error)?
    /// When set, building a request waits here.
    var requestGate: AsyncGate?
    /// When set, saving an ended recording's transcript waits here.
    var endGate: AsyncGate?

    private(set) var quickStartChoices: [(micDeviceUID: String?, appBundleID: String?, title: String)] = []
    private(set) var started: [UUID] = []
    private(set) var notStarted: [any Error] = []
    private(set) var snapshots: [RecordingSnapshot] = []
    private(set) var endedSessionIDs: [UUID?] = []
    private(set) var failedSessionIDs: [UUID?] = []
    /// What happened, in order: "ended", "failed".
    private(set) var log: [String] = []

    func quickStartChoice(micDeviceUID: String?, appBundleID: String?, title: String) -> CaptureChoice {
        quickStartChoices.append((micDeviceUID, appBundleID, title))
        let app = appBundleID.map { CapturedApp(bundleID: $0, name: "App \($0)", pid: 99, icon: nil) }
        let microphone = micDeviceUID.map { AudioInputDevice(id: 9, uid: $0, name: "Mic \($0)") }
        return CaptureChoice(title: title, microphone: microphone, app: app)
    }

    func recordingRequest(for choice: CaptureChoice) async throws -> RecordingRequest {
        if let requestGate {
            await requestGate.pass()
        }
        if let requestError {
            throw requestError
        }
        return RecordingRequest(
            workspace: workspace,
            title: choice.title,
            microphone: choice.microphone,
            preferredMicrophoneUID: choice.preferredMicrophoneUID ?? choice.microphone?.uid,
            app: choice.app.map { RecordingRequest.App(name: $0.name, processID: $0.pid) },
            displayID: choice.displayID
        )
    }

    func recordingStarted(_ start: RecordingStart, request: RecordingRequest, context: ModelContext) {
        started.append(start.sessionID)
    }

    func recordingNotStarted(_ error: any Error) {
        notStarted.append(error)
    }

    func recordingUpdated(_ snapshot: RecordingSnapshot) {
        snapshots.append(snapshot)
    }

    private(set) var endedErrors: [RecordingError?] = []

    func recordingEnded(sessionID: UUID?, error: RecordingError?, context: ModelContext) async {
        if let endGate {
            await endGate.pass()
        }
        endedSessionIDs.append(sessionID)
        endedErrors.append(error)
        log.append("ended")
    }

    func recordingFailed(sessionID: UUID?) {
        failedSessionIDs.append(sessionID)
        log.append("failed")
    }
}
