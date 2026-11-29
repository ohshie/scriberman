import Foundation
import SwiftData
import Testing
@testable import Scriberman

/// `POST /v1/recordings/pause` and `/resume`, and the `paused` state, through signed requests to
/// the handler with a real capture coordinator over mock capture services.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ExtensionAPIPauseTests {
    typealias Fixture = ExtensionAPIRecordingTests.Fixture
    typealias StatusBody = ExtensionAPIRecordingTests.StatusBody
    typealias StartBody = ExtensionAPIRecordingTests.StartBody
    typealias SessionBody = ExtensionAPIRecordingTests.SessionBody

    struct TransitionBody: Decodable {
        let session: SessionBody
    }

    struct DetailBody: Decodable {
        let id: String
        let transcript: String?
    }

    nonisolated static let transitionRoutes = ["/v1/recordings/pause", "/v1/recordings/resume"]

    // MARK: - Helpers

    private func decode<T: Decodable>(_ type: T.Type, _ response: HTTPResponse) throws -> T {
        try JSONDecoder().decode(type, from: response.body)
    }

    private func makeFixture(transcriber: any LiveTranscribing = IdleLiveTranscriber()) async throws -> Fixture {
        let fixture = try Fixture(transcriber: transcriber)
        try await fixture.pair()
        return fixture
    }

    @discardableResult
    private func start(_ fixture: Fixture) async throws -> SessionBody {
        let response = await fixture.send("POST", "/v1/recordings", json: #"{"title": "Call"}"#)
        try #require(response.status == 200)
        return try decode(StartBody.self, response).session
    }

    private func state(_ fixture: Fixture) async throws -> String {
        try decode(StatusBody.self, await fixture.send("GET", "/v1/status")).state
    }

    // MARK: - Recording

    @Test
    func pauseWhileRecordingPausesAndAnswersTheSession() async throws {
        let fixture = try await makeFixture()
        let started = try await start(fixture)

        let response = await fixture.send("POST", "/v1/recordings/pause")

        #expect(response.status == 200)
        #expect(try decode(TransitionBody.self, response).session == started)
        #expect(fixture.coordinator.phase == .paused)
        #expect(fixture.recordingService.pauseCallCount == 1)
    }

    @Test
    func resumeWhileRecordingSucceedsAndChangesNothing() async throws {
        let fixture = try await makeFixture()
        let started = try await start(fixture)

        let response = await fixture.send("POST", "/v1/recordings/resume")

        #expect(response.status == 200)
        #expect(try decode(TransitionBody.self, response).session == started)
        #expect(fixture.coordinator.phase == .recording)
        #expect(try await state(fixture) == "recording")
    }

    // MARK: - Paused

    @Test
    func statusWhilePausedReportsPausedWithTheSessionAndCapture() async throws {
        let fixture = try await makeFixture()
        let started = try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)

        let response = await fixture.send("GET", "/v1/status")

        #expect(response.status == 200)
        let body = try decode(StatusBody.self, response)
        #expect(body.state == "paused")
        #expect(body.session == started)
        #expect(body.capture == ExtensionAPIRecordingTests.CaptureBody(microphoneUid: nil, appBundleId: nil, displayId: nil))
    }

    @Test
    func resumeWhilePausedResumesAndAnswersTheSession() async throws {
        let fixture = try await makeFixture()
        let started = try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)

        let response = await fixture.send("POST", "/v1/recordings/resume")

        #expect(response.status == 200)
        #expect(try decode(TransitionBody.self, response).session == started)
        #expect(fixture.coordinator.phase == .recording)
        #expect(fixture.recordingService.resumeCallCount == 1)
        #expect(try await state(fixture) == "recording")
    }

    @Test
    func pauseWhilePausedSucceedsAndChangesNothing() async throws {
        let fixture = try await makeFixture()
        let started = try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)

        let response = await fixture.send("POST", "/v1/recordings/pause")

        #expect(response.status == 200)
        #expect(try decode(TransitionBody.self, response).session == started)
        #expect(fixture.coordinator.phase == .paused)
        #expect(try await state(fixture) == "paused")
    }

    @Test
    func pauseAndResumeCanRepeat() async throws {
        let fixture = try await makeFixture()
        try await start(fixture)

        for _ in 0..<3 {
            #expect(await fixture.send("POST", "/v1/recordings/pause").status == 200)
            #expect(try await state(fixture) == "paused")
            #expect(await fixture.send("POST", "/v1/recordings/resume").status == 200)
            #expect(try await state(fixture) == "recording")
        }
        #expect(fixture.recordingService.pauseCallCount == 3)
        #expect(fixture.recordingService.resumeCallCount == 3)
    }

    @Test
    func aFailedResumeIsReportedAndTheRecordingStaysPaused() async throws {
        let fixture = try await makeFixture()
        try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)
        fixture.recordingService.resumeError = RecordingResumeError.captureNotRestarted

        let response = await fixture.send("POST", "/v1/recordings/resume")

        #expect(response.status == 500)
        let error = try decode(ExtensionAPIErrorBody.self, response)
        #expect(error.code == "resume_failed")
        #expect(error.message == CaptureCoordinator.resumeFailedMessage)
        #expect(fixture.coordinator.phase == .paused)
        #expect(try await state(fixture) == "paused")
    }

    @Test
    func aResumeAfterAFailedOneCanSucceed() async throws {
        let fixture = try await makeFixture()
        let started = try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)
        fixture.recordingService.resumeError = RecordingResumeError.captureNotRestarted
        try #require(await fixture.send("POST", "/v1/recordings/resume").status == 500)
        fixture.recordingService.resumeError = nil

        let response = await fixture.send("POST", "/v1/recordings/resume")

        #expect(response.status == 200)
        #expect(try decode(TransitionBody.self, response).session == started)
        #expect(try await state(fixture) == "recording")
    }

    @Test
    func stopWhilePausedSavesTheSession() async throws {
        let fixture = try await makeFixture()
        let started = try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)

        let response = await fixture.send("POST", "/v1/recordings/stop")

        #expect(response.status == 200)
        #expect(try decode(TransitionBody.self, response).session.id == started.id)
        #expect(fixture.coordinator.phase == .idle)
        #expect(try fixture.persistedSessions().count == 1)
        #expect(try await state(fixture) == "idle")
    }

    @Test(arguments: ["/v1/recordings", "/v1/recordings/quick-start"])
    func aStartWhilePausedIsRefused(target: String) async throws {
        let fixture = try await makeFixture()
        try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)

        let response = await fixture.send("POST", target, json: "{}")

        #expect(response.status == 409)
        #expect(errorCode(response) == "already_recording")
        #expect(fixture.coordinator.phase == .paused)
        #expect(try fixture.persistedSessions().count == 1)
    }

    @Test
    func renameAndTagThroughTheAPIWhilePausedAppearInTheStatus() async throws {
        let fixture = try await makeFixture()
        let ops = try fixture.tag("Ops")
        try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)

        let update = await fixture.send(
            "PATCH", "/v1/recordings/current",
            json: #"{"title": "Paused call", "tagIds": ["\#(ops.id.uuidString)"]}"#
        )

        #expect(update.status == 200)
        let status = try decode(StatusBody.self, await fixture.send("GET", "/v1/status"))
        #expect(status.state == "paused")
        #expect(status.session?.title == "Paused call")
        #expect(status.session?.tags.map(\.id) == [ops.id.uuidString])
    }

    // MARK: - Idle, starting, stopping

    @Test(arguments: transitionRoutes)
    func aTransitionWhileIdleIsRefused(target: String) async throws {
        let fixture = try await makeFixture()

        let response = await fixture.send("POST", target)

        #expect(response.status == 409)
        #expect(errorCode(response) == "not_recording")
        #expect(fixture.recordingService.pauseCallCount == 0)
        #expect(fixture.recordingService.resumeCallCount == 0)
    }

    @Test(arguments: transitionRoutes)
    func aTransitionWhileStartingIsRefused(target: String) async throws {
        let fixture = try await makeFixture()
        fixture.workspaceService.holdNextCall()
        let starting = Task { await fixture.send("POST", "/v1/recordings/quick-start") }
        await fixture.workspaceService.waitUntilHeld()

        let response = await fixture.send("POST", target)
        fixture.workspaceService.release()
        _ = await starting.value

        #expect(response.status == 409)
        #expect(errorCode(response) == "not_recording")
        #expect(fixture.coordinator.phase == .recording)
        #expect(fixture.recordingService.pauseCallCount == 0)
    }

    @Test(arguments: transitionRoutes)
    func aTransitionWhileStoppingIsRefused(target: String) async throws {
        let transcriber = GatedStopLiveTranscriber()
        let fixture = try await makeFixture(transcriber: transcriber)
        try await start(fixture)
        await transcriber.waitUntilStarted()
        let stop = Task { await fixture.coordinator.stop(context: fixture.context)?.id }
        await transcriber.waitUntilStopping()

        let response = await fixture.send("POST", target)
        await transcriber.releaseStop()
        _ = await stop.value

        #expect(response.status == 409)
        #expect(errorCode(response) == "not_recording")
        #expect(fixture.recordingService.pauseCallCount == 0)
        #expect(fixture.recordingService.resumeCallCount == 0)
    }

    @Test(arguments: transitionRoutes)
    func aTransitionWhilePausedAndStoppingIsRefused(target: String) async throws {
        let transcriber = GatedStopLiveTranscriber()
        let fixture = try await makeFixture(transcriber: transcriber)
        try await start(fixture)
        await transcriber.waitUntilStarted()
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)
        let stop = Task { await fixture.coordinator.stop(context: fixture.context)?.id }
        await transcriber.waitUntilStopping()

        let response = await fixture.send("POST", target)
        let status = try await state(fixture)
        await transcriber.releaseStop()
        _ = await stop.value

        #expect(status == "stopping")
        #expect(response.status == 409)
        #expect(errorCode(response) == "not_recording")
        #expect(fixture.recordingService.resumeCallCount == 0)
    }

    // MARK: - A pause that does not take

    /// The Recording service leaves the recording running when a resume or stop cancels a pause
    /// still waiting for microphone audio.
    @Test
    func aPauseThatDoesNotTakeIsRefusedAsNotRecording() async throws {
        let fixture = try await makeFixture()
        try await start(fixture)
        fixture.recordingService.pauseTakesEffect = false

        let response = await fixture.send("POST", "/v1/recordings/pause")

        #expect(response.status == 409)
        #expect(errorCode(response) == "not_recording")
        #expect(try await state(fixture) == "recording")
    }

    @Test
    func statusWhileResumingReportsPaused() async throws {
        let fixture = try await makeFixture()
        try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)
        let gate = AsyncGate()
        fixture.recordingService.resumeGate = gate
        let resume = Task { await fixture.send("POST", "/v1/recordings/resume") }
        await gate.waitUntilHolding()

        let status = try await state(fixture)
        await gate.open()
        let resumed = await resume.value

        #expect(status == "paused")
        #expect(resumed.status == 200)
        #expect(try await state(fixture) == "recording")
    }

    @Test
    func aClientRevokedDuringAResumeGetsUnauthorized() async throws {
        let fixture = try await makeFixture()
        try await start(fixture)
        try #require(await fixture.send("POST", "/v1/recordings/pause").status == 200)
        let gate = AsyncGate()
        fixture.recordingService.resumeGate = gate
        let resume = Task { await fixture.send("POST", "/v1/recordings/resume") }
        await gate.waitUntilHolding()

        fixture.api.store.revoke(fixture.signer.clientID)
        await gate.open()
        let response = await resume.value

        #expect(response.status == 401)
        #expect(errorCode(response) == "unauthorized")
    }

    @Test(arguments: transitionRoutes)
    func aTransitionRouteAcceptsOnlyPost(target: String) async throws {
        let fixture = try await makeFixture()

        let response = await fixture.send("GET", target)

        #expect(response.status == 405)
        #expect(errorCode(response) == "invalid_request")
        #expect(response.headers.first { $0.name == "Allow" }?.value == "POST")
    }

    // MARK: - Transcript

    /// Speech heard during a pause is in no transcript the API answers for the session.
    @Test
    func transcriptResponsesHoldNothingFromAPause() async throws {
        let speech = try await LivePauseEndToEndTests.serviceWithSpeechAroundAPause()
        let fixture = try await makeFixture(transcriber: CapturedSpeechTranscriber(service: speech.service, events: speech.events))
        fixture.api.renderTranscript = { session in
            session.displayedTranscript.map { MarkdownRenderer().renderMarkdown(session: session, transcript: $0) }
        }
        let started = try await start(fixture)
        #expect(await fixture.send("POST", "/v1/recordings/pause").status == 200)
        #expect(await fixture.send("POST", "/v1/recordings/resume").status == 200)
        #expect(await fixture.send("POST", "/v1/recordings/pause").status == 200)
        #expect(await fixture.send("POST", "/v1/recordings/stop").status == 200)

        let detail = await fixture.send("GET", "/v1/sessions/\(started.id)")
        let latest = await fixture.send("GET", "/v1/sessions/latest")

        for response in [detail, latest] {
            #expect(response.status == 200)
            let body = try decode(DetailBody.self, response)
            #expect(body.id == started.id)
            let transcript = try #require(body.transcript)
            #expect(transcript.contains("speech"))
            #expect(!transcript.contains("sentinel"))
        }
    }
}

/// Feeds a recording's live transcription with captured events when it starts, in place of the
/// mock recording service's audio, which has none.
actor CapturedSpeechTranscriber: LiveTranscribing {
    private let service: LiveTranscriptionService
    private let events: [LiveAudioChunk]

    init(service: LiveTranscriptionService, events: [LiveAudioChunk]) {
        self.service = service
        self.events = events
    }

    func prepare(workspace: Workspace, config: LiveTranscriptionPipelineSettings) async {}

    func start(
        workspace: Workspace,
        config: LiveTranscriptionPipelineSettings,
        resultContinuation: AsyncStream<TranscriptSegment>.Continuation
    ) async throws {
        await service.setResultContinuationForTesting(resultContinuation)
        let anchor = events.first?.hostTime
        for event in events {
            await service.process(event, anchor: anchor)
        }
    }

    func process(_ chunk: LiveAudioChunk, anchor: HostNanoseconds?) async {}

    func stop() async -> LiveSessionResult {
        await service.stop()
    }
}
