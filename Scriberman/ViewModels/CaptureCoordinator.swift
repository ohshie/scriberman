import CoreGraphics
import Foundation
import Observation
import OSLog
import SwiftData

/// Everything a start captures, chosen as one value so one caller's choice cannot be changed by
/// another caller's selections.
struct CaptureChoice {
    var title: String
    /// `nil` records from the system default microphone.
    var microphone: AudioInputDevice?
    /// `nil` records no app audio.
    var app: CapturedApp?
    /// `nil` records no screen.
    var displayID: CGDirectDisplayID?
    var tagIDs: [UUID] = []
    /// The microphone the recording prefers, when it differs from `microphone` because that is a
    /// fallback for an absent device. `nil` prefers `microphone`.
    var preferredMicrophoneUID: String?
}

/// What a started recording actually captures, after any fallback.
struct CaptureSources: Equatable {
    /// `nil` when the system default microphone is recorded.
    var microphoneUID: String?
    var appBundleID: String?
    var displayID: CGDirectDisplayID?
}

struct CaptureStart {
    let session: RecordingSession
    let capture: CaptureSources
}

/// What the window does around a recording the coordinator runs: it turns a choice into a request
/// from its own selections, follows the live transcript, saves it when the recording ends, and
/// shows why a start failed. `NewSessionViewModel` is the one in the app.
@MainActor
protocol RecordingParticipant: AnyObject {
    /// Applies the menu bar's last-used microphone and app, with no screen, to the window and
    /// returns them as the choice to record under `title`.
    func quickStartChoice(micDeviceUID: String?, appBundleID: String?, title: String) -> CaptureChoice
    /// The request for `choice`, after clearing what the last start showed. Throws when no
    /// workspace is authorized.
    func recordingRequest(for choice: CaptureChoice) async throws -> RecordingRequest
    /// The recording started: count its usage, report any fallback and follow its live transcript.
    func recordingStarted(_ start: RecordingStart, request: RecordingRequest, context: ModelContext)
    /// The start failed with `error`; a cancelled start shows nothing.
    func recordingNotStarted(_ error: any Error)
    /// The latest snapshot of the recording under way.
    func recordingUpdated(_ snapshot: RecordingSnapshot)
    /// The recording ended: drain its live transcript, save it to `sessionID`, and show `error`,
    /// what capture last reported. Concurrent calls for one recording share the drain.
    func recordingEnded(sessionID: UUID?, error: RecordingError?, context: ModelContext) async
    /// The Recording service stopped the recording because capture could not be recovered.
    func recordingFailed(sessionID: UUID?)
}

/// The one place recordings are started, paused, resumed and stopped, shared by the window, the
/// menu-bar item, app lifecycle and the extension API, so they cannot start two recordings or stop
/// one twice. The only reader of recording state: it holds the Recording service's latest snapshot.
@MainActor
@Observable
final class CaptureCoordinator {
    enum Phase: Equatable {
        case idle
        case starting
        /// Also while a pause waits for the first microphone audio.
        case recording
        /// Also while a resume runs.
        case paused
        case stopping

        /// A recording runs or is paused, so pause and resume can act.
        var canPauseOrResume: Bool {
            self == .recording || self == .paused
        }
    }

    /// Why a pause or resume did not happen.
    enum TransitionError: Error, Equatable {
        /// No recording is running or paused: idle, starting, stopping, or a resume or stop ended
        /// a pause's wait for the first microphone audio.
        case notRecording
        /// Capture could not be restarted. The recording stays paused.
        case resumeFailed
    }

    enum StartOrigin {
        case window
        case menuBar
        /// The extension API. Only these starts run the readiness check.
        case api
    }

    enum StartError: Error, Equatable {
        case alreadyRecording
        case workspaceUnavailable
        case permissionMissing
        case modelsMissing
        /// Capture did not start. The participant shows the reason, as before.
        case notStarted
    }

    struct CurrentSession: Equatable {
        let id: UUID
        let title: String
        let startedAt: Date
        let tagIDs: [UUID]
        /// What is actually being captured, after any fallback.
        let capture: CaptureSources
    }

    /// The title of a menu-bar quick start.
    static let quickStartTitle = "Untitled Session"
    nonisolated static let resumeFailedMessage = "Recording could not be resumed."

    private let recordingService: RecordingServiceProtocol
    private let participant: RecordingParticipant
    private let workspaceService: WorkspaceServiceProtocol
    private let permissionService: PermissionServiceProtocol
    private let menuBarSettings: MenuBarSettings
    private let modelsReady: @MainActor () -> Bool
    private let tagService = TagService()
    private let logger = Logger(subsystem: "Scriberman", category: "CaptureCoordinator")

    /// Discards the window's pending session, if there is one. Set by `AppState`.
    @ObservationIgnored var discardPendingSession: (@MainActor () -> Void)?

    /// The phase of the Recording service's latest snapshot. Its other fields are kept apart,
    /// each published only when it changes, so the 50 ms snapshots reach only their readers.
    private var servicePhase = RecordingPhase.idle
    /// The microphone the current recording is capturing. Nil outside a recording.
    private(set) var capturedMicrophone: CapturedMicrophone?
    /// The levels sit outside observation: the wave reads them on each frame it draws, so a level
    /// change invalidates no view.
    @ObservationIgnored let meterLevels = MeterLevelBox()
    /// Whole seconds of the recording's elapsed time, published only when the second changes, so
    /// the 50 ms snapshots reach the timer and nothing else.
    private(set) var elapsedTime: TimeInterval = 0
    /// True once the recording has captured microphone audio from a known device.
    private(set) var hasCapturedMicrophone = false
    /// Set when a resume fails, which leaves the recording paused. Cleared by the next resume that
    /// ends the pause and when the recording ends.
    private(set) var resumeFailureMessage: String?

    /// A start is being prepared: checked, its request built. The service has not started yet.
    private var isPreparingStart = false
    /// A stop arrived while a start was being prepared, so that start must not reach the service.
    @ObservationIgnored private var isPreparedStartCancelled = false
    /// Recordings that ended and whose live transcript is still being saved.
    private var endingsInProgress = 0
    /// The session of the recording whose transcript is being saved.
    @ObservationIgnored private var endingSessionID: UUID?
    /// Stops that arrived while a transcript was being saved, waiting for the save.
    @ObservationIgnored private var endingWaiters: [CheckedContinuation<Void, Never>] = []
    private var startedSession: CurrentSession?
    @ObservationIgnored private var recordingContext: ModelContext?
    @ObservationIgnored private var snapshotWaiters: [CheckedContinuation<Void, Never>] = []
    /// Follows the Recording service's events for the life of the coordinator.
    // nonisolated(unsafe): set once in `init`; read again only by `deinit`.
    @ObservationIgnored nonisolated(unsafe) private var followTask: Task<Void, Never>?

    init(
        recordingService: RecordingServiceProtocol,
        participant: RecordingParticipant,
        workspaceService: WorkspaceServiceProtocol,
        permissionService: PermissionServiceProtocol,
        menuBarSettings: MenuBarSettings,
        modelsReady: @escaping @MainActor () -> Bool
    ) {
        self.recordingService = recordingService
        self.participant = participant
        self.workspaceService = workspaceService
        self.permissionService = permissionService
        self.menuBarSettings = menuBarSettings
        self.modelsReady = modelsReady
        followTask = Task { [weak self, recordingService] in
            let events = await recordingService.events()
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    deinit {
        followTask?.cancel()
    }

    var phase: Phase {
        if endingsInProgress > 0 { return .stopping }
        switch servicePhase {
        case .idle: return isPreparingStart ? .starting : .idle
        case .starting: return .starting
        case .recording: return .recording
        case .paused: return .paused
        case .stopping: return .stopping
        }
    }

    /// A recording runs, is paused or is stopping: one was started and has not finished.
    var hasRecording: Bool {
        switch phase {
        case .recording, .paused, .stopping: true
        case .idle, .starting: false
        }
    }

    /// The recording under way, or nil while idle or starting.
    var current: CurrentSession? {
        hasRecording ? startedSession : nil
    }

    /// Starts recording `choice`. Refused unless idle.
    func start(
        _ choice: CaptureChoice,
        origin: StartOrigin,
        context: ModelContext
    ) async -> Result<CaptureStart, StartError> {
        await run(origin: origin, context: context) { choice }
    }

    /// Starts recording as the menu-bar item always has: the pending session is discarded, the
    /// running apps refreshed, and the last-used microphone and app recorded under the default title.
    func quickStart(origin: StartOrigin, context: ModelContext) async -> Result<CaptureStart, StartError> {
        guard phase == .idle else { return .failure(.alreadyRecording) }
        discardPendingSession?()
        let micDeviceUID = menuBarSettings.lastUsedMicUID
        let appBundleID = menuBarSettings.lastUsedAppBundleID
        return await run(origin: origin, context: context) { [participant] in
            participant.quickStartChoice(micDeviceUID: micDeviceUID, appBundleID: appBundleID, title: Self.quickStartTitle)
        }
    }

    /// Stops the recording under way, paused or not, and returns its session, fetched by the id
    /// its ending carries. A stop while stopping joins that stop; a stop while starting cancels the
    /// start. The Recording service cancels a pause waiting for microphone audio, and waits for a
    /// resume.
    func stop(context: ModelContext) async -> RecordingSession? {
        if endingsInProgress > 0 {
            let sessionID = endingSessionID
            await withCheckedContinuation { endingWaiters.append($0) }
            return session(sessionID, in: context)
        }
        RenderDiagnostics.milestone("capture.stopRequested")
        if isPreparingStart { isPreparedStartCancelled = true }
        let fallbackID = startedSession?.id
        let events = await recordingService.events()
        await recordingService.stop()
        RenderDiagnostics.milestone("capture.serviceStopped")
        let ended = await Self.ending(in: events)
        let sessionID = ended.wasRecording ? ended.ending?.sessionID ?? fallbackID : nil
        if ended.wasRecording {
            await finish(sessionID: sessionID, error: ended.ending?.error, context: context)
            RenderDiagnostics.milestone("capture.finished")
        }
        await settle()
        RenderDiagnostics.milestone("capture.settled")
        return session(sessionID, in: context)
    }

    /// Pauses the recording. Succeeds when it is paused, including when it already was. The
    /// Recording service waits for the first microphone audio first and joins a pause or resume in
    /// flight; a resume or stop during that wait cancels the pause. Refused unless a recording runs
    /// or is paused.
    func pause() async -> Result<Void, TransitionError> {
        guard phase.canPauseOrResume else { return .failure(.notRecording) }
        await recordingService.pause()
        await settle()
        return phase == .paused ? .success(()) : .failure(.notRecording)
    }

    /// Resumes the recording. Succeeds when it runs, including when it was not paused. Cancels a
    /// pause that is still waiting for microphone audio. A resume during a resume joins it. A
    /// failed resume leaves the recording paused and sets `resumeFailureMessage`. Refused unless a
    /// recording runs or is paused.
    func resume() async -> Result<Void, TransitionError> {
        guard phase.canPauseOrResume else { return .failure(.notRecording) }
        let wasPaused = phase == .paused
        do {
            try await recordingService.resume()
        } catch {
            await settle()
            if phase != .idle {
                resumeFailureMessage = Self.resumeFailedMessage
            }
            return .failure(.resumeFailed)
        }
        await settle()
        if wasPaused, phase != .paused {
            resumeFailureMessage = nil
        }
        return .success(())
    }

    /// Resumes a paused recording, otherwise pauses it. The app's pause/resume controls call this.
    func pauseOrResume() async -> Result<Void, TransitionError> {
        phase == .paused ? await resume() : await pause()
    }

    /// Moves microphone capture of the recording under way to `device`, nil for the system default.
    func retargetMic(_ device: AudioInputDevice?) async {
        await recordingService.retargetMic(device)
    }

    private func run(
        origin: StartOrigin,
        context: ModelContext,
        choice makeChoice: @MainActor () -> CaptureChoice
    ) async -> Result<CaptureStart, StartError> {
        guard phase == .idle else { return .failure(.alreadyRecording) }
        isPreparingStart = true
        isPreparedStartCancelled = false
        startedSession = nil
        let result = await performStart(origin: origin, context: context, choice: makeChoice)
        // Cleared once the snapshot held here shows the service's phase, so a start arriving in
        // between is refused.
        await settle()
        isPreparingStart = false
        return result
    }

    private func performStart(
        origin: StartOrigin,
        context: ModelContext,
        choice makeChoice: @MainActor () -> CaptureChoice
    ) async -> Result<CaptureStart, StartError> {
        if origin == .api, let refusal = await readinessRefusal() {
            logger.notice("Refused an API start: \(String(describing: refusal), privacy: .public)")
            return .failure(refusal)
        }

        let choice = makeChoice()
        let request: RecordingRequest
        do {
            request = try await participant.recordingRequest(for: choice)
        } catch {
            participant.recordingNotStarted(error)
            return .failure(.notStarted)
        }
        guard !isPreparedStartCancelled else {
            participant.recordingNotStarted(CancellationError())
            return .failure(.notStarted)
        }

        let started: RecordingStart
        do {
            started = try await recordingService.start(request)
        } catch {
            participant.recordingNotStarted(error)
            return .failure(.notStarted)
        }
        resetRecordingState()
        recordingContext = context
        participant.recordingStarted(started, request: request, context: context)
        guard let session = session(started.sessionID, in: context) else {
            return .failure(.notStarted)
        }

        let capture = CaptureSources(
            microphoneUID: started.microphone?.uid,
            appBundleID: started.isAppCaptured ? choice.app?.bundleID : nil,
            displayID: started.isScreenCaptured ? request.displayID : nil
        )
        let tagIDs = assignTags(choice.tagIDs, to: session, in: context)
        startedSession = CurrentSession(
            id: session.id,
            title: session.title,
            startedAt: started.startedAt,
            tagIDs: tagIDs,
            capture: capture
        )
        return .success(CaptureStart(session: session, capture: capture))
    }

    private func readinessRefusal() async -> StartError? {
        do {
            _ = try await workspaceService.requireAuthorizedWorkspace()
        } catch {
            return .workspaceUnavailable
        }
        guard permissionService.micStatus == .granted else {
            return .permissionMissing
        }
        guard modelsReady() else {
            return .modelsMissing
        }
        return nil
    }

    /// Applies the chosen tags and returns the session's tags other than the default.
    private func assignTags(_ ids: [UUID], to session: RecordingSession, in context: ModelContext) -> [UUID] {
        for id in ids {
            let descriptor = FetchDescriptor<RecordingTag>(predicate: #Predicate { $0.id == id })
            guard let tag = try? context.fetch(descriptor).first else { continue }
            do {
                try tagService.assign(tag, to: session, in: context)
            } catch {
                logger.error("Assigning a tag at start failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return session.tags.filter { !$0.isDefault }.map(\.id)
    }

    private func session(_ id: UUID?, in context: ModelContext) -> RecordingSession? {
        guard let id else { return nil }
        return try? RecordingSession.fetch(id: id, in: context)
    }

    // MARK: - Snapshots

    private func handle(_ event: RecordingEvent) {
        switch event {
        case .snapshot(let snapshot):
            apply(snapshot)
        case .ending(let ending):
            if case .failed = ending.reason {
                Task { await self.endAfterFailure(ending) }
            }
        }
    }

    private func apply(_ snapshot: RecordingSnapshot) {
        if snapshot.phase != servicePhase {
            servicePhase = snapshot.phase
        }
        if snapshot.capturedMicrophone != capturedMicrophone {
            CaptureTrace.log("uiCapturedMic", "state=\(String(describing: snapshot.capturedMicrophone))")
            capturedMicrophone = snapshot.capturedMicrophone
        }
        let levels = snapshot.phase == .paused ? RecordingLevels.silent : snapshot.levels
        meterLevels.mic = levels.mic
        meterLevels.app = levels.app
        if case .capturing = snapshot.capturedMicrophone, !hasCapturedMicrophone {
            hasCapturedMicrophone = true
        }
        let wholeSeconds = snapshot.elapsed.rounded(.down)
        if wholeSeconds != elapsedTime {
            elapsedTime = wholeSeconds
        }
        switch snapshot.phase {
        case .idle:
            hasCapturedMicrophone = false
        case .starting:
            break
        case .recording, .paused, .stopping:
            participant.recordingUpdated(snapshot)
        }
        let waiters = snapshotWaiters
        snapshotWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Returns once the snapshot held here has the Recording service's current phase, so a caller
    /// reads the outcome of the command that just returned.
    private func settle() async {
        while true {
            let current = await Self.firstSnapshot(of: recordingService.events())
            if current.phase == servicePhase { return }
            await withCheckedContinuation { snapshotWaiters.append($0) }
        }
    }

    private static func firstSnapshot(of events: AsyncStream<RecordingEvent>) async -> RecordingSnapshot {
        for await event in events {
            if case .snapshot(let snapshot) = event { return snapshot }
        }
        return .idle
    }

    /// Reads `events` until the phase is idle. `wasRecording` is false when it already was.
    private static func ending(in events: AsyncStream<RecordingEvent>) async -> (ending: RecordingEnding?, wasRecording: Bool) {
        var ending: RecordingEnding?
        var wasRecording = false
        for await event in events {
            switch event {
            case .ending(let value):
                ending = value
                wasRecording = true
            case .snapshot(let snapshot):
                if snapshot.phase == .idle { return (ending, wasRecording) }
                wasRecording = true
            }
        }
        return (ending, wasRecording)
    }

    // MARK: - Endings

    private func endAfterFailure(_ ending: RecordingEnding) async {
        guard let context = recordingContext else { return }
        let sessionID = ending.sessionID ?? startedSession?.id
        await finish(sessionID: sessionID, error: ending.error, context: context)
        participant.recordingFailed(sessionID: sessionID)
    }

    /// Saves the ended recording's live transcript; the phase stays `stopping` meanwhile.
    private func finish(sessionID: UUID?, error: RecordingError?, context: ModelContext) async {
        endingsInProgress += 1
        endingSessionID = sessionID
        await participant.recordingEnded(sessionID: sessionID, error: error, context: context)
        endingsInProgress -= 1
        guard endingsInProgress == 0 else { return }
        if servicePhase == .idle {
            startedSession = nil
            recordingContext = nil
            resumeFailureMessage = nil
        }
        endingSessionID = nil
        let waiters = endingWaiters
        endingWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Forgets what the last recording showed.
    private func resetRecordingState() {
        resumeFailureMessage = nil
        hasCapturedMicrophone = false
        elapsedTime = 0
        meterLevels.mic = 0
        meterLevels.app = 0
    }
}
