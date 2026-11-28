import Foundation
import CoreAudio
import CoreGraphics
import SwiftData
import Testing
@testable import Scriberman

@MainActor
struct NewSessionViewModelTests {
    @MainActor
    private struct Fixture {
        let workspaceService: MockWorkspaceService
        let recordingService: FakeRecordingService
        let audioDeviceService: MockAudioDeviceService
        let appAudioService: MockAppAudioService
        let permissionService: MockPermissionService
        let menuBarSettings: MenuBarSettings
        let viewModel: NewSessionViewModel
        let coordinator: CaptureCoordinator
        let context: ModelContext
        let audioSyncStore: UserDefaults
        let cleanup: () -> Void

        var parts: (MockWorkspaceService, FakeRecordingService, MockAudioDeviceService, MockAppAudioService, MockPermissionService, MenuBarSettings, NewSessionViewModel, ModelContext, UserDefaults, () -> Void) {
            (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, audioSyncStore, cleanup)
        }

        /// Starts a recording of the window's selections through the capture coordinator.
        @discardableResult
        func start(title: String) async -> RecordingSession? {
            try? await coordinator.start(viewModel.windowChoice(title: title), origin: .window, context: context).get().session
        }

        func stop() async -> RecordingSession? {
            await coordinator.stop(context: context)
        }
    }

    private func makeFixture(
        screenRecordingStatus: PermissionStatus = .notDetermined,
        initialSelectedApp: CapturedApp? = nil,
        availableDisplays: [CaptureDisplay] = [],
        selectedDisplayID: CGDirectDisplayID? = nil,
        transcriber: (any LiveTranscribing)? = nil,
        saveContext: (@MainActor (ModelContext) throws -> Void)? = nil
    ) -> Fixture {
        let workspaceService = MockWorkspaceService()
        let recordingService = FakeRecordingService()
        let audioDeviceService = MockAudioDeviceService()
        let appAudioService = MockAppAudioService()
        let screenCaptureService = MockScreenCaptureService()
        screenCaptureService.availableDisplays = availableDisplays
        screenCaptureService.selectedDisplayID = selectedDisplayID
        let permissionService = MockPermissionService()
        permissionService.screenRecordingStatus = screenRecordingStatus
        appAudioService.selectedApp = initialSelectedApp
        let userDefaultsSuiteName = "NewSessionViewModelTests-\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: userDefaultsSuiteName) ?? .standard
        let workspace = Workspace(rootURL: URL(fileURLWithPath: "/tmp/workspace"))
        workspaceService.requireWritableResult = .success(workspace)

        let modelContainer = try! ModelContainer(
            for: RecordingSession.self, ImportedSession.self, RecordingTranscriptSegment.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(modelContainer)

        let viewModel = NewSessionViewModel(
            workspaceService: workspaceService,
            recordingService: recordingService,
            audioDeviceService: audioDeviceService,
            appAudioService: appAudioService,
            screenCaptureService: screenCaptureService,
            permissionService: permissionService,
            userDefaults: userDefaults,
            liveTranscriptionService: transcriber ?? IdleLiveTranscriber(),
            saveContext: saveContext ?? { try $0.save() }
        )
        let menuBarSettings = MenuBarSettings(userDefaults: userDefaults)
        viewModel.menuBarSettings = menuBarSettings
        recordingService.persistsSessionsIn = modelContainer
        let coordinator = CaptureCoordinator(
            recordingService: recordingService,
            participant: viewModel,
            workspaceService: workspaceService,
            permissionService: permissionService,
            menuBarSettings: menuBarSettings,
            modelsReady: { true }
        )

        return Fixture(
            workspaceService: workspaceService,
            recordingService: recordingService,
            audioDeviceService: audioDeviceService,
            appAudioService: appAudioService,
            permissionService: permissionService,
            menuBarSettings: menuBarSettings,
            viewModel: viewModel,
            coordinator: coordinator,
            context: context,
            audioSyncStore: userDefaults,
            cleanup: { userDefaults.removePersistentDomain(forName: userDefaultsSuiteName) }
        )
    }

    @Test
    func stopDrainsInFlightAudioAndPersistsFinalWordsAcrossTwoRecordings() async throws {
        let transcriber = SuspendedLiveTranscriber()
        let fixture = makeFixture(transcriber: transcriber)
        defer { fixture.cleanup() }
        var oldContinuation: AsyncStream<LiveAudioChunk>.Continuation?
        for index in 1...2 {
            let recording = RecordingSession(createdAt: .now, duration: 0, micAudioURL: "/tmp/live-test.wav", title: "Live", status: .recording)
            fixture.context.insert(recording)
            try fixture.context.save()
            fixture.recordingService.persistsSessionsIn = nil
            fixture.recordingService.sessionID = recording.id
            _ = await fixture.start(title: "Live")
            let continuation = try #require(fixture.recordingService.live?.audio.continuation)
            oldContinuation?.yield(LiveAudioChunk(samples: [99], source: .mic, sampleRate: 16_000, hostTime: nil))
            continuation.yield(LiveAudioChunk(samples: [Float(index)], source: .mic, sampleRate: 16_000, hostTime: nil))
            await transcriber.waitUntilProcessing()
            let stop = Task { await fixture.stop()?.id }
            let concurrentStop = Task { await fixture.stop()?.id }
            // Stop must wait until the fake's suspended inference completes.
            await Task.yield()
            #expect(await transcriber.stopCount == index - 1)
            await transcriber.releaseProcessing()
            #expect(await stop.value == recording.id)
            #expect(await concurrentStop.value == recording.id)
            #expect(await transcriber.stopCount == index)
            #expect(recording.transcriptSegments.map(\.text) == ["final words \(index)"])
            #expect(await transcriber.processed == Array(1...index).map(Float.init))
            oldContinuation = continuation
        }
    }

    // MARK: - Live segment save failures

    @Test
    func aFailedLiveSegmentSaveIsRetriedByTheNextSave() async throws {
        let saves = SaveScript(failing: [1])
        let (fixture, transcriber, recording) = try await startScriptedRecording(saves: saves)
        defer { fixture.cleanup() }

        await transcriber.emit("first")
        await waitForSaves(saves, count: 1)
        await transcriber.emit("second")
        await waitForSaves(saves, count: 2)

        #expect(try savedSegmentTexts(fixture.context) == ["first", "second"])
        _ = await fixture.stop()
        #expect(recording.transcriptSegments.count == 2)
        #expect(fixture.viewModel.unsavedTranscriptSegmentCount == 0)
    }

    @Test
    func stopFlushesSegmentsWhoseSavesFailedDuringRecording() async throws {
        let saves = SaveScript(failing: [1, 2])
        let (fixture, transcriber, _) = try await startScriptedRecording(saves: saves)
        defer { fixture.cleanup() }

        await transcriber.emit("first")
        await transcriber.emit("second")
        await waitForSaves(saves, count: 2)
        #expect(try savedSegmentTexts(fixture.context).isEmpty)

        _ = await fixture.stop()

        #expect(try savedSegmentTexts(fixture.context) == ["first", "second"])
        #expect(fixture.viewModel.unsavedTranscriptSegmentCount == 0)
    }

    @Test
    func stopRelabelsPersistedSegmentsByIDAndSavesVoiceprints() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-remap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let saves = SaveScript(failing: [])
        let (fixture, transcriber, recording) = try await startScriptedRecording(
            saves: saves,
            micAudioURL: directory.appendingPathComponent("mic.wav").path
        )
        defer { fixture.cleanup() }

        let earlyTurn = await transcriber.emit("early turn", speakerId: "speaker_mic_0")
        let earlyFallback = await transcriber.emit("early fallback", speakerId: "speaker_mic_cluster_S1")
        let laterTurn = await transcriber.emit("later turn", speakerId: "Alice")
        let someoneNew = await transcriber.emit("someone new", speakerId: "speaker_mic_1")
        await waitForSaves(saves, count: 4)
        await transcriber.setStopResult(LiveSessionResult(
            segments: [],
            finalSpeakerIDs: [
                earlyTurn: "Alice",
                earlyFallback: "Alice",
                laterTurn: "Alice",
                someoneNew: "speaker_mic_1"
            ],
            speakerEmbeddings: ["Alice": [0.1, 0.2], "speaker_mic_1": [0.3, 0.4]]
        ))

        _ = await fixture.stop()

        #expect(recording.transcriptSegments.sorted { $0.startTime < $1.startTime }.map(\.speakerId)
            == ["Alice", "Alice", "Alice", "speaker_mic_1"])
        let markdown = try String(contentsOf: directory.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(!markdown.contains("speaker_mic_0"))
        #expect(!markdown.contains("speaker_mic_cluster_S1"))
        #expect(markdown.lists("early turn", under: "Alice"))
        #expect(markdown.lists("early fallback", under: "Alice"))
        #expect(markdown.lists("someone new", under: "Speaker 2"))
        #expect(!markdown.contains("speaker_mic_1"))

        let transcript = try #require(recording.transcript)
        #expect(transcript.speakers.map(\.id) == ["Alice", "speaker_mic_1"])
        #expect(transcript.speakerEmbeddings == ["Alice": [0.1, 0.2], "speaker_mic_1": [0.3, 0.4]])
        #expect(transcript.speakerProfileIDs == nil)
        #expect(transcript.voiceprintSpace == VoiceprintSpace.current)
    }

    /// Spec scenario "Match lost on one channel only": both channels were shown as Alice; at stop
    /// only the app speaker keeps the match. A name-keyed relabel could not separate them.
    @Test
    func stopSeparatesSpeakersThatSharedANameDuringRecording() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-split-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let saves = SaveScript(failing: [])
        let (fixture, transcriber, recording) = try await startScriptedRecording(
            saves: saves,
            micAudioURL: directory.appendingPathComponent("mic.wav").path
        )
        defer { fixture.cleanup() }

        let mic = await transcriber.emit("from the mic", speakerId: "Alice", source: .mic)
        let app = await transcriber.emit("from the app", speakerId: "Alice", source: .app)
        await waitForSaves(saves, count: 2)
        let micFinal = TranscriptSegment(id: mic, speakerId: "speaker_mic_0", text: "from the mic", startTime: 0, endTime: 1, audioSource: .mic, isFinal: true)
        let appFinal = TranscriptSegment(id: app, speakerId: "Alice", text: "from the app", startTime: 1, endTime: 2, audioSource: .app, isFinal: true)
        await transcriber.setStopResult(LiveSessionResult(
            segments: [micFinal, appFinal],
            finalSpeakerIDs: [mic: "speaker_mic_0", app: "Alice"]
        ))

        _ = await fixture.stop()

        let persisted = recording.transcriptSegments.sorted { $0.startTime < $1.startTime }
        #expect(persisted.map(\.speakerId) == ["speaker_mic_0", "Alice"])
        let markdown = try String(contentsOf: directory.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(markdown.lists("from the mic", under: "Speaker 2"))
        #expect(markdown.lists("from the app", under: "Alice"))
        #expect(!markdown.lists("from the mic", under: "Alice"))
        #expect(!markdown.contains("speaker_mic_0"))
        let transcript = try #require(recording.transcript)
        #expect(transcript.segments.map(\.speakerId) == ["speaker_mic_0", "Alice"])
    }

    /// Spec scenario "Turn diarizer failed": the source's unknown speaker is saved as `Speaker N`,
    /// with no voiceprint.
    @Test
    func unknownSpeakerIsSavedAsSpeakerN() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-unknown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let saves = SaveScript(failing: [])
        let (fixture, transcriber, recording) = try await startScriptedRecording(
            saves: saves,
            micAudioURL: directory.appendingPathComponent("mic.wav").path
        )
        defer { fixture.cleanup() }

        let app = await transcriber.emit("from the app", speakerId: "Alice", source: .app)
        let mic = await transcriber.emit("from the mic", speakerId: "speaker_mic_unknown", source: .mic)
        await waitForSaves(saves, count: 2)
        let appFinal = TranscriptSegment(id: app, speakerId: "Alice", text: "from the app", startTime: 0, endTime: 1, audioSource: .app, isFinal: true)
        let micFinal = TranscriptSegment(id: mic, speakerId: "speaker_mic_unknown", text: "from the mic", startTime: 1, endTime: 2, audioSource: .mic, isFinal: true)
        await transcriber.setStopResult(LiveSessionResult(
            segments: [appFinal, micFinal],
            finalSpeakerIDs: [app: "Alice"],
            speakerEmbeddings: ["Alice": [0.1, 0.2]]
        ))

        _ = await fixture.stop()

        let markdown = try String(contentsOf: directory.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(markdown.lists("from the mic", under: "Speaker 2"))
        #expect(!markdown.contains("speaker_mic_unknown"))
        let transcript = try #require(recording.transcript)
        #expect(transcript.speakers.map(\.label) == ["Alice", "Speaker 2"])
        #expect(transcript.speakerEmbeddings?["speaker_mic_unknown"] == nil)
    }

    @Test
    func aSaveFailureThatOutlastsStopIsReported() async throws {
        let saves = SaveScript(failingFrom: 1)
        let (fixture, transcriber, _) = try await startScriptedRecording(saves: saves)
        defer { fixture.cleanup() }

        await transcriber.emit("first")
        await transcriber.emit("second")
        await waitForSaves(saves, count: 2)

        _ = await fixture.stop()

        #expect(fixture.viewModel.unsavedTranscriptSegmentCount == 2)
    }

    // MARK: - Following the live transcript

    /// At the 100-segment cap a new segment replaces the oldest, so the count stays the same and
    /// only the newest segment's identity tells the view to follow.
    @Test
    func aNewSegmentAtTheCapChangesTheNewestSegment() async throws {
        let saves = SaveScript(failing: [])
        let (fixture, transcriber, _) = try await startScriptedRecording(saves: saves)
        defer { fixture.cleanup() }
        for index in 1...100 {
            await transcriber.emit("segment \(index)")
        }
        await waitUntil { fixture.viewModel.liveSegments.count == 100 }

        let newest = await transcriber.emit("segment 101")
        await waitUntil { fixture.viewModel.newestLiveSegmentID == newest }

        #expect(fixture.viewModel.newestLiveSegmentID == newest)
        #expect(fixture.viewModel.liveSegments.count == 100)
        _ = await fixture.stop()
    }

    private func startScriptedRecording(
        saves: SaveScript,
        micAudioURL: String = "/tmp/live-save-test/mic.wav"
    ) async throws -> (Fixture, ScriptedLiveTranscriber, RecordingSession) {
        let transcriber = ScriptedLiveTranscriber()
        let fixture = makeFixture(transcriber: transcriber, saveContext: { context in
            try saves.save(context)
        })
        let recording = RecordingSession(createdAt: .now, duration: 0, micAudioURL: micAudioURL, title: "Live", status: .recording)
        fixture.context.insert(recording)
        try fixture.context.save()
        fixture.recordingService.persistsSessionsIn = nil
        fixture.recordingService.sessionID = recording.id
        _ = await fixture.start(title: "Live")
        await transcriber.waitUntilStarted()
        return (fixture, transcriber, recording)
    }

    private func waitForSaves(_ saves: SaveScript, count: Int) async {
        for _ in 0..<500 where saves.calls < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(saves.calls >= count)
    }

    /// Segment texts as the store holds them, read through a fresh context so unsaved inserts in
    /// the view model's context do not count.
    private func savedSegmentTexts(_ context: ModelContext) throws -> [String] {
        try ModelContext(context.container)
            .fetch(FetchDescriptor<RecordingTranscriptSegment>(sortBy: [SortDescriptor(\.startTime)]))
            .map(\.text)
    }

    @Test
    func aStopSavesTheLiveTranscriptToTheSessionTheEndingNames() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }

        let started = try #require(await fixture.start(title: "Session"))
        #expect(fixture.coordinator.phase == .recording)
        let stopped = await fixture.stop()

        #expect(stopped?.id == started.id)
        #expect(stopped?.status == .done)
        #expect(stopped?.transcript != nil)
    }

    /// The service's pending capture error arrives on the ending and is shown after the stop.
    @Test
    func theEndingsCaptureErrorIsShownAfterTheStop() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        try #require(await fixture.start(title: "Session"))
        fixture.recordingService.pendingError = .captureInterrupted(detail: "stream stopped")

        _ = await fixture.stop()

        #expect(fixture.viewModel.errorMessage == RecordingError.captureInterrupted(detail: nil).localizedDescription)
    }

    @Test
    func testStartRecordingIncrementsUsageForSelectedDevice() async {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.micStatus = .granted
        let selectedDevice = AudioInputDevice(id: 7, uid: "uid-7", name: "Desk Mic")
        audioDeviceService.availableDevices = [selectedDevice]
        audioDeviceService.selectedDevice = selectedDevice
        viewModel.selectedDevice = selectedDevice

        await fixture.start(title: "Session")

        #expect(audioDeviceService.incrementUsageCalls == ["uid-7"])
    }

    @Test
    func testStartRecordingIncrementsUsageForSelectedApp() async {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.micStatus = .granted
        permissionService.screenRecordingStatus = .granted
        let app = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)
        appAudioService.runningApps = [app]
        viewModel.selectApp(app)

        await fixture.start(title: "Session")

        #expect(appAudioService.incrementUsageCalls == ["com.apple.Music"])
    }

    @Test
    func testRestoredSelectionOnLaunchEnablesAppAudioForRecording() async {
        let restoredApp = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)
        let fixture = makeFixture(
            screenRecordingStatus: .granted,
            initialSelectedApp: restoredApp
        )
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, audioDeviceService, appAudioService, menuBarSettings)

        permissionService.micStatus = .granted

        #expect(viewModel.recordAppAudio)
        #expect(viewModel.selectedApp?.bundleID == "com.apple.Music")

        await fixture.start(title: "Session")

        #expect(recordingService.startCalls.count == 1)
        #expect(recordingService.startCalls.first?.capturedAppName == "Music")
        #expect(recordingService.startCalls.first?.appProcessID == 123)
    }

    @Test
    func testStartRecordingPersistsLastUsedMicAndAppSelections() async {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, viewModel, context)

        permissionService.micStatus = .granted
        permissionService.screenRecordingStatus = .granted
        let device = AudioInputDevice(id: 7, uid: "uid-7", name: "Desk Mic")
        audioDeviceService.availableDevices = [device]
        viewModel.selectedDevice = device

        let app = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)
        appAudioService.runningApps = [app]
        viewModel.selectApp(app)

        await fixture.start(title: "Session")

        #expect(menuBarSettings.lastUsedMicUID == "uid-7")
        #expect(menuBarSettings.lastUsedAppBundleID == "com.apple.Music")
    }

    @Test
    func startingWhileThePreferredMicIsAbsentCarriesItSeparatelyFromTheStartDevice() async throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, appAudioService)
        permissionService.micStatus = .granted
        let builtIn = AudioInputDevice(id: 1, uid: "builtin", name: "Built-in Mic")
        audioDeviceService.availableDevices = [builtIn]
        audioDeviceService.selectedDevice = builtIn
        audioDeviceService.preferredDeviceUID = "airpods"

        await fixture.start(title: "Session")

        let call = try #require(recordingService.startCalls.first)
        #expect(call.micDeviceID == 1)
        #expect(call.preferredMicDeviceUID == "airpods")
        #expect(menuBarSettings.lastUsedMicUID == "airpods")
    }

    @Test
    func aStartRetriedOnTheDefaultInputKeepsThePreferredMic() async throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, appAudioService)
        permissionService.micStatus = .granted
        let device = AudioInputDevice(id: 7, uid: "uid-7", name: "Desk Mic")
        audioDeviceService.availableDevices = [device]
        viewModel.selectedDevice = device
        recordingService.startFallsBackToDefaultMic = true

        let started = try? await fixture.coordinator.start(viewModel.windowChoice(title: "Session"), origin: .window, context: context).get()

        #expect(recordingService.startCalls.map(\.micDeviceID) == [7])
        #expect(recordingService.startCalls.map(\.preferredMicDeviceUID) == ["uid-7"])
        #expect(menuBarSettings.lastUsedMicUID == "uid-7")
        #expect(started?.capture.microphoneUID == nil)
        #expect(viewModel.errorMessage == "Selected microphone unavailable. Falling back to system default microphone.")
    }

    @Test
    func aStartThatFellBackToTheMicrophoneAloneSaysSoAndStillCountsTheApp() async throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, audioDeviceService)
        permissionService.micStatus = .granted
        permissionService.screenRecordingStatus = .granted
        let app = CapturedApp(bundleID: "com.example.call", name: "Call", pid: 40, icon: nil)
        appAudioService.runningApps = [app]
        recordingService.startFallsBackToMicOnly = true

        let started = try? await fixture.coordinator.start(CaptureChoice(title: "Session", app: app), origin: .window, context: context).get()

        #expect(recordingService.startCalls.map(\.appProcessID) == [40])
        #expect(started?.capture.appBundleID == nil)
        #expect(appAudioService.incrementUsageCalls == ["com.example.call"])
        #expect(menuBarSettings.lastUsedAppBundleID == "com.example.call")
        #expect(viewModel.errorMessage == "App audio capture unavailable. Enable Scriberman in System Settings > Privacy & Security > Screen & System Audio Recording, then relaunch app. Falling back to microphone-only recording.")
    }

    @Test
    func testStartRecordingClearsLastUsedAppWhenNoAppSelected() async {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, viewModel, context)

        permissionService.micStatus = .granted
        permissionService.screenRecordingStatus = .granted
        menuBarSettings.lastUsedAppBundleID = "com.apple.OldApp"

        let app = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)
        appAudioService.runningApps = [app]
        viewModel.selectApp(app)
        viewModel.selectApp(nil)

        await fixture.start(title: "Session")

        #expect(menuBarSettings.lastUsedAppBundleID == nil)
    }

    @Test
    func testStartRecordingPassesTitleToService() async {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.micStatus = .granted
        let customTitle = "Meeting with Team"
        
        await fixture.start(title: customTitle)
        
        #expect(recordingService.startCalls.count == 1)
        #expect(recordingService.startCalls.first?.title == customTitle)
    }

    @Test
    func testStartRecordingPassesSelectedDisplayIDWhenScreenRecordingEnabled() async {
        let display = CaptureDisplay(displayID: 77, name: "Display 1", width: 1728, height: 1117)
        let fixture = makeFixture(
            screenRecordingStatus: .granted,
            availableDisplays: [display],
            selectedDisplayID: display.displayID
        )
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, audioDeviceService, appAudioService, permissionService, menuBarSettings, context)

        permissionService.micStatus = .granted
        viewModel.recordScreen = true

        await fixture.start(title: "Screen Session")

        #expect(recordingService.startCalls.count == 1)
        #expect(recordingService.startCalls.first?.captureDisplayID == 77)
    }

    @Test
    func testCanRecordRequiresGrantedMicrophonePermission() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.micStatus = .notDetermined
        #expect(!(viewModel.canRecord))

        permissionService.micStatus = .denied
        #expect(!(viewModel.canRecord))

        permissionService.micStatus = .granted
        #expect(viewModel.canRecord)
    }

    @Test
    func testCanRecordRequiresSelectedAppWhenAppAudioEnabled() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.micStatus = .granted
        permissionService.screenRecordingStatus = .granted
        viewModel.recordAppAudio = true
        viewModel.selectedApp = nil
        #expect(!(viewModel.canRecord))

        let app = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)
        viewModel.selectedApp = app
        #expect(viewModel.canRecord)
    }

    @Test
    func testCanRecordRequiresSelectedDisplayWhenScreenRecordingEnabled() {
        let display = CaptureDisplay(displayID: 55, name: "Display 1", width: 1512, height: 982)
        let fixture = makeFixture(
            screenRecordingStatus: .granted,
            availableDisplays: [display],
            selectedDisplayID: display.displayID
        )
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.micStatus = .granted
        viewModel.recordScreen = true
        #expect(viewModel.canRecord)

        viewModel.selectedDisplayID = nil
        #expect(!viewModel.canRecord)
    }

    @Test
    func testRecordAppAudioToggleRequestsScreenPermissionWhenNotGranted() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.screenRecordingStatus = .notDetermined

        viewModel.recordAppAudio = true

        #expect(permissionService.requestScreenRecordingCalls == 1)
        #expect(!(viewModel.recordAppAudio))
    }

    @Test
    func testRecordScreenToggleRequestsScreenPermissionWhenNotGranted() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.screenRecordingStatus = .notDetermined

        viewModel.recordScreen = true

        #expect(permissionService.requestScreenRecordingCalls == 1)
        #expect(!viewModel.recordScreen)
    }

    @Test
    func testSelectAppSetsSelectedAppAndEnablesAppAudioWhenPermissionGranted() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.screenRecordingStatus = .granted
        let app = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)
        appAudioService.runningApps = [app]

        viewModel.selectApp(app)

        #expect(viewModel.selectedApp?.bundleID == "com.apple.Music")
        #expect(viewModel.recordAppAudio)
    }

    @Test
    func testSelectAppNilDisablesAppAudioAndClearsSelection() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.screenRecordingStatus = .granted
        let app = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)
        appAudioService.runningApps = [app]
        viewModel.selectApp(app)

        viewModel.selectApp(nil)

        #expect(!(viewModel.recordAppAudio))
        #expect(viewModel.selectedApp == nil)
    }

    @Test
    func testSelectAppRequestsPermissionWhenNotGranted() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.screenRecordingStatus = .denied
        let app = CapturedApp(bundleID: "com.apple.Music", name: "Music", pid: 123, icon: nil)

        viewModel.selectApp(app)

        #expect(permissionService.requestScreenRecordingCalls == 1)
        #expect(!(viewModel.recordAppAudio))
        #expect(viewModel.selectedApp == nil)
    }

    @Test
    func testMicPermissionWarningTextTracksMicStatus() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.micStatus = .notDetermined
        #expect(viewModel.micPermissionWarningText == "Microphone access needed to record. Click to allow.")
        #expect(!viewModel.micPermissionDenied)

        permissionService.micStatus = .denied
        #expect(viewModel.micPermissionWarningText == "Microphone access is disabled. Click to open Privacy Settings.")
        #expect(viewModel.micPermissionDenied)

        permissionService.micStatus = .granted
        #expect(viewModel.micPermissionWarningText == nil)
        #expect(!viewModel.micPermissionDenied)
    }

    @Test
    func testScreenPermissionWarningTextTracksScreenStatus() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.screenRecordingStatus = .notDetermined
        #expect(viewModel.screenPermissionWarningText == "Screen Recording permission needed for app audio and screen capture. Click to allow.")
        #expect(!viewModel.screenPermissionDenied)

        permissionService.screenRecordingStatus = .denied
        #expect(viewModel.screenPermissionWarningText == "Screen Recording is disabled. Click to open Privacy Settings.")
        #expect(viewModel.screenPermissionDenied)

        permissionService.screenRecordingStatus = .granted
        #expect(viewModel.screenPermissionWarningText == nil)
        #expect(!viewModel.screenPermissionDenied)
    }

    @Test
    func testRequestMicrophonePermissionInvokesPermissionService() async {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.requestMicResult = true
        permissionService.micStatus = .notDetermined

        await viewModel.requestMicrophonePermission()

        #expect(permissionService.requestMicCalls == 1)
        #expect(viewModel.microphonePermissionGranted)
    }

    @Test
    func testRequestScreenRecordingPermissionInvokesPermissionService() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        viewModel.requestScreenRecordingPermission()
        #expect(permissionService.requestScreenRecordingCalls == 1)
    }

    @Test
    func testSingleAvailableDisplayCanBeUsedWithoutPicker() {
        let display = CaptureDisplay(displayID: 19, name: "Display 1", width: 2560, height: 1440)
        let fixture = makeFixture(
            screenRecordingStatus: .granted,
            availableDisplays: [display],
            selectedDisplayID: display.displayID
        )
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        viewModel.recordScreen = true

        #expect(viewModel.selectedDisplayID == display.displayID)
        #expect(!viewModel.showDisplayPicker)
    }

    @Test
    func testMultipleDisplaysShowPickerWhenScreenRecordingEnabled() {
        let displays = [
            CaptureDisplay(displayID: 1, name: "Display 1", width: 2560, height: 1440),
            CaptureDisplay(displayID: 2, name: "Display 2", width: 1920, height: 1080)
        ]
        let fixture = makeFixture(
            screenRecordingStatus: .granted,
            availableDisplays: displays,
            selectedDisplayID: displays[0].displayID
        )
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        viewModel.recordScreen = true

        #expect(viewModel.showDisplayPicker)
    }

    @Test
    func testRecheckPermissionsInvokesCheckAndVerifyMethods() async {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        await viewModel.recheckPermissions()
        #expect(permissionService.checkAllCalls == 1)
        #expect(permissionService.verifyMicCalls == 1)
        #expect(permissionService.verifyScreenRecordingCalls == 1)
    }

    @Test
    func testRefreshAudioDevicesOnAppearCallsAudioDeviceServiceRefresh() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        viewModel.refreshAudioDevicesOnAppear()
        #expect(audioDeviceService.refreshDevicesCalls == 1)
    }

    @Test
    func testRefreshAudioDevicesOnPanelExpandedCallsAudioDeviceServiceRefresh() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        viewModel.refreshAudioDevicesOnPanelExpanded()
        #expect(audioDeviceService.refreshDevicesCalls == 1)
    }

    @Test
    func testAppAudioToggleRemainsEnabledWhenScreenPermissionNotGranted() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        permissionService.screenRecordingStatus = .denied
        #expect(viewModel.appAudioToggleEnabled)
    }

    @Test
    func testAirPodsDisconnectScenarioUpdatesSelectedDeviceStateFromService() {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        let airPods = AudioInputDevice(id: 2, uid: "uid-airpods", name: "AirPods")
        let builtIn = AudioInputDevice(id: 1, uid: "uid-built-in", name: "Built-in Mic")
        audioDeviceService.availableDevices = [airPods, builtIn]
        audioDeviceService.selectedDevice = airPods
        #expect(viewModel.selectedDevice?.uid == "uid-airpods")

        // Simulate disconnect fallback emitted by AudioDeviceService.
        audioDeviceService.availableDevices = [builtIn]
        audioDeviceService.selectedDevice = builtIn
        #expect(viewModel.selectedDevice?.uid == "uid-built-in")

        // Simulate reconnect recovery emitted by AudioDeviceService.
        audioDeviceService.availableDevices = [airPods, builtIn]
        audioDeviceService.selectedDevice = airPods
        #expect(viewModel.selectedDevice?.uid == "uid-airpods")
    }

    @Test
    func aSelectedMicrophoneIsSentToTheRecordingService() async {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let device = AudioInputDevice(id: 7, uid: "uid-7", name: "Desk Mic")

        fixture.viewModel.selectedDevice = device

        #expect(await CaptureCoordinatorTests.eventually { fixture.recordingService.retargets == [device] })
    }

    // MARK: - Selections recorded through the coordinator

    @Test
    func aStartRecordsItsOwnChoiceAndLeavesTheWindowSelectionsAlone() async throws {
        let fixture = makeFixture(screenRecordingStatus: .granted)
        defer { fixture.cleanup() }
        let windowMic = AudioInputDevice(id: 1, uid: "mic-window", name: "Window Mic")
        let apiMic = AudioInputDevice(id: 2, uid: "mic-api", name: "API Mic")
        let windowApp = CapturedApp(bundleID: "com.example.window", name: "Window App", pid: 10, icon: nil)
        let apiApp = CapturedApp(bundleID: "com.example.api", name: "API App", pid: 20, icon: nil)
        fixture.audioDeviceService.availableDevices = [windowMic, apiMic]
        fixture.appAudioService.runningApps = [windowApp, apiApp]
        fixture.viewModel.selectedDevice = windowMic
        fixture.viewModel.selectApp(windowApp)

        let started = try await fixture.coordinator.start(
            CaptureChoice(title: "API", microphone: apiMic, app: apiApp),
            origin: .window,
            context: fixture.context
        ).get()

        let call = try #require(fixture.recordingService.startCalls.first)
        #expect(call.micDeviceID == 2)
        #expect(call.appProcessID == 20)
        #expect(call.title == "API")
        #expect(started.capture == CaptureSources(microphoneUID: "mic-api", appBundleID: "com.example.api", displayID: nil))
        #expect(fixture.viewModel.selectedDevice == windowMic)
        #expect(fixture.viewModel.selectedApp == windowApp)
    }

    @Test
    func aWindowStartRecordsTheWindowSelections() async throws {
        let fixture = makeFixture(screenRecordingStatus: .granted)
        defer { fixture.cleanup() }
        let mic = AudioInputDevice(id: 3, uid: "mic-desk", name: "Desk Mic")
        let app = CapturedApp(bundleID: "com.example.call", name: "Call", pid: 30, icon: nil)
        fixture.audioDeviceService.availableDevices = [mic]
        fixture.appAudioService.runningApps = [app]
        fixture.viewModel.selectedDevice = mic
        fixture.viewModel.selectApp(app)

        let started = try #require(await fixture.start(title: "Window"))

        let call = try #require(fixture.recordingService.startCalls.first)
        #expect(call.micDeviceID == 3)
        #expect(call.appProcessID == 30)
        #expect(fixture.coordinator.current?.id == started.id)
        #expect(fixture.coordinator.current?.capture == CaptureSources(microphoneUID: "mic-desk", appBundleID: "com.example.call", displayID: nil))
    }

    @Test
    func quickStartRecordsTheLastUsedMicrophoneAndAppUnderTheDefaultTitle() async throws {
        let fixture = makeFixture(screenRecordingStatus: .granted)
        defer { fixture.cleanup() }
        let mic = AudioInputDevice(id: 6, uid: "mic-last", name: "Last Mic")
        let app = CapturedApp(bundleID: "com.example.last", name: "Last App", pid: 60, icon: nil)
        fixture.audioDeviceService.availableDevices = [mic]
        fixture.appAudioService.runningApps = [app]
        fixture.menuBarSettings.lastUsedMicUID = "mic-last"
        fixture.menuBarSettings.lastUsedAppBundleID = "com.example.last"

        let started = try await fixture.coordinator.quickStart(origin: .menuBar, context: fixture.context).get()

        #expect(fixture.appAudioService.refreshCalls > 0)
        let call = try #require(fixture.recordingService.startCalls.first)
        #expect(call.micDeviceID == 6)
        #expect(call.appProcessID == 60)
        #expect(call.capturedAppName == "Last App")
        #expect(call.captureDisplayID == nil)
        #expect(call.title == "Untitled Session")
        #expect(started.capture == CaptureSources(microphoneUID: "mic-last", appBundleID: "com.example.last", displayID: nil))
    }

    /// The last-used mic is absent: the recording starts on the system default as before, carries
    /// the absent mic as its preference, and the saved choice is not overwritten by the fallback.
    @Test
    func quickStartWhileTheLastUsedMicIsAbsentKeepsAndCarriesThePreference() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let builtIn = AudioInputDevice(id: 1, uid: "builtin", name: "Built-in Mic")
        fixture.audioDeviceService.availableDevices = [builtIn]
        fixture.audioDeviceService.selectedDevice = builtIn
        fixture.audioDeviceService.preferredDeviceUID = "airpods"
        fixture.menuBarSettings.lastUsedMicUID = "airpods"

        _ = try await fixture.coordinator.quickStart(origin: .menuBar, context: fixture.context).get()

        let call = try #require(fixture.recordingService.startCalls.first)
        #expect(call.micDeviceID == nil)
        #expect(call.preferredMicDeviceUID == "airpods")
        #expect(fixture.audioDeviceService.preferredDeviceUID == "airpods")
        #expect(fixture.menuBarSettings.lastUsedMicUID == "airpods")
    }

    @Test
    func quickStartWithNoLastUsedSelectionsRecordsTheDefaultMicrophoneAlone() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        fixture.appAudioService.runningApps = [CapturedApp(bundleID: "com.example.other", name: "Other", pid: 70, icon: nil)]

        _ = try await fixture.coordinator.quickStart(origin: .menuBar, context: fixture.context).get()

        let call = try #require(fixture.recordingService.startCalls.first)
        #expect(call.micDeviceID == nil)
        #expect(call.appProcessID == nil)
    }

    @Test(.tags(.sourceLint))
    func testNewSessionPanelShowsMicPermissionWarningIndicator() throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        let source = try newSessionPanelSource()
        #expect(source.contains("if let warning = viewModel.micPermissionWarningText"))
        #expect(source.contains("exclamationmark.triangle.fill"))
        #expect(source.contains(".help(reason)"))
        #expect(source.contains("openPrivacySettings(pane: \"Privacy_Microphone\")"))
    }

    @Test(.tags(.sourceLint))
    func testNewSessionPanelPromptRequestsMicPermissionViaViewModel() throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        let source = try newSessionPanelSource()
        #expect(source.contains("await viewModel.requestMicrophonePermission()"))
    }

    @Test(.tags(.sourceLint))
    func testNewSessionPanelRefreshesAudioDevicesOnAppear() throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        let source = try newSessionPanelSource()
        #expect(source.contains("viewModel.refreshAudioDevicesOnAppear()"))
    }

    @Test(.tags(.sourceLint))
    func testNewSessionPanelHasNoPermissionBannerAndWarnsOnScreenRow() throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        let source = try newSessionPanelSource()
        #expect(!source.contains("permissionStatusWarningText"))
        #expect(!source.contains("Re-check Permissions"))
        #expect(!source.contains("Grant Microphone Access"))
        #expect(source.contains("if let warning = viewModel.screenPermissionWarningText"))
        #expect(source.contains("openPrivacySettings(pane: \"Privacy_ScreenCapture\")"))
    }

    @Test(.tags(.sourceLint))
    func testNewSessionPanelShowsRecordScreenControls() throws {
        let source = try newSessionPanelSource()
        #expect(source.contains("Text(\"Record app audio\")"))
        #expect(source.contains("Text(\"Record screen\")"))
        #expect(source.contains("viewModel.showDisplayPicker"))
        #expect(source.contains("Select display"))
    }

    @Test(.tags(.sourceLint))
    func testRefreshAudioDevicesOnAppearPreparesLiveTranscriptionWithWorkspace() throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        let source = try newSessionViewModelSource()
        #expect(source.contains("if let workspace = await workspaceService.currentWorkspace()"))
        #expect(source.contains("await liveTranscriptionService.prepare(workspace: workspace, config: pipelineConfig)"))
    }

    @Test(.tags(.sourceLint))
    func testInitializationFailureMessageDirectsUserToSettingsModels() throws {
        let fixture = makeFixture()
        let (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context, _, cleanup) = fixture.parts
        defer { cleanup() }
        _ = (workspaceService, recordingService, audioDeviceService, appAudioService, permissionService, menuBarSettings, viewModel, context)

        let source = try newSessionViewModelSource()
        #expect(source.contains("catch LiveTranscriptionError.initializationFailed"))
        #expect(source.contains("Open Settings → Models to install ASR and Speaker Diarization models."))
    }

    private func newSessionPanelSource() throws -> String {
        try readSourceFile(relativePathFromTests: "../UI/NewSessionPanelView.swift")
    }

    private func newSessionViewModelSource() throws -> String {
        try readSourceFile(relativePathFromTests: "../ViewModels/NewSessionViewModel.swift")
    }

    private func readSourceFile(relativePathFromTests: String) throws -> String {
        let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let fileURL = testsDirectory.appendingPathComponent(relativePathFromTests)
        return try String(contentsOf: fileURL, encoding: .utf8)
    }

    // MARK: - Start verification and retry

    /// Polls until `condition` holds, or gives up. The verification delay is compressed to
    /// milliseconds by the tests, so the only real cost here is the failure path's log write.
    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(20),
        _ condition: () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Idle prompt over the coordinator's snapshots

    private func idleSettings(threshold: TimeInterval, allIdle: Bool = true, autoStop: Bool = false) -> IdlePromptSettings {
        IdlePromptSettings(
            isEnabled: true,
            watchAppAudio: true,
            watchMicAudio: true,
            watchUserInput: false,
            requiresAllSourcesIdle: allIdle,
            idleThreshold: threshold,
            autoStopEnabled: autoStop,
            autoStopDelay: 0.05
        )
    }

    /// Starts a recording that captures app audio, which the idle prompt needs.
    private func startWithApp(_ fixture: Fixture) async throws -> RecordingSession {
        fixture.permissionService.micStatus = .granted
        fixture.permissionService.screenRecordingStatus = .granted
        let app = CapturedApp(bundleID: "com.example.call", name: "Call", pid: 40, icon: nil)
        fixture.appAudioService.runningApps = [app]
        return try await fixture.coordinator.start(
            CaptureChoice(title: "Paused", app: app), origin: .window, context: fixture.context
        ).get().session
    }

    @Test(arguments: [true, false])
    func theIdlePromptAppearsDuringAPauseAndAResumeClosesIt(allIdle: Bool) async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        // Long enough that a slow snapshot after the resume still sees the resume as recent.
        let rules = idleSettings(threshold: 30, allIdle: allIdle)
        fixture.viewModel.idlePromptPreferencesProvider = { rules }
        try await startWithApp(fixture)
        _ = await fixture.coordinator.pause()

        // Both sources were last active at the start, an hour ago; nothing heard while paused counts.
        let startedAt = Date().addingTimeInterval(-3_600)
        fixture.recordingService.update {
            $0.startedAt = startedAt
            $0.activityTimestamps = RecordingActivity(mic: startedAt, app: startedAt)
        }
        await waitUntil { fixture.viewModel.isIdlePromptVisible }
        #expect(fixture.viewModel.isIdlePromptVisible)

        _ = await fixture.coordinator.resume()
        await waitUntil { !fixture.viewModel.isIdlePromptVisible }
        #expect(!fixture.viewModel.isIdlePromptVisible)
    }

    /// With no activity on either source, idleness counts from the snapshot's start time.
    @Test
    func theIdlePromptMeasuresIdlenessFromTheSnapshotStartTime() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let rules = idleSettings(threshold: 600)
        fixture.viewModel.idlePromptPreferencesProvider = { rules }
        try await startWithApp(fixture)

        fixture.recordingService.update { $0.startedAt = Date().addingTimeInterval(-3_600) }

        await waitUntil { fixture.viewModel.isIdlePromptVisible }
        #expect(fixture.viewModel.isIdlePromptVisible)
    }

    @Test
    func theIdleAutoStopStopsAPausedRecording() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let rules = idleSettings(threshold: 0.1, autoStop: true)
        fixture.viewModel.idlePromptPreferencesProvider = { rules }
        let coordinator = fixture.coordinator
        let context = fixture.context
        var stopped: UUID?
        fixture.viewModel.onIdlePromptStopRequested = { stopped = await coordinator.stop(context: context)?.id }
        let started = try await startWithApp(fixture)
        _ = await coordinator.pause()

        // The service sends a snapshot every 50 ms; the fake sends one per change.
        for _ in 0..<400 where stopped == nil {
            if fixture.recordingService.snapshot.phase == .paused {
                fixture.recordingService.update { $0.elapsed += 0.05 }
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(stopped == started.id)
        #expect(coordinator.phase == .idle)
    }

    /// The failure panel's Open needs to know which session failed, so the window can show it.
    @Test
    @MainActor
    func testFailedStartRemembersTheSessionUntilDismissed() async {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        let failed = UUID()
        fixture.recordingService.startError = RecordingStartCheckFailure(sessionID: failed)
        var presentations: [Bool] = []
        fixture.viewModel.onRecordingStartFailurePresentationChanged = { presentations.append($0) }

        let started = await fixture.start(title: "t")

        #expect(started == nil)
        #expect(fixture.viewModel.didFailToStartRecording)
        #expect(presentations == [true])
        #expect(fixture.viewModel.errorMessage == nil)
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.viewModel.failedStartSessionID == failed)

        fixture.viewModel.dismissRecordingStartFailure()
        #expect(fixture.viewModel.failedStartSessionID == nil)
    }

    // MARK: - Recording start failure panel

    @Test
    @MainActor
    func testDismissingStartFailureHidesPanelAndClearsFlag() {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        var presentations: [Bool] = []
        fixture.viewModel.didFailToStartRecording = true
        fixture.viewModel.onRecordingStartFailurePresentationChanged = { presentations.append($0) }

        fixture.viewModel.dismissRecordingStartFailure()

        #expect(presentations == [false])
        #expect(!fixture.viewModel.didFailToStartRecording)
    }

    /// A reset must not leave a stale failure panel on screen.
    @Test
    @MainActor
    func testResetClearsAnOutstandingStartFailure() {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        var presentations: [Bool] = []
        fixture.viewModel.didFailToStartRecording = true
        fixture.viewModel.onRecordingStartFailurePresentationChanged = { presentations.append($0) }

        fixture.viewModel.reset()

        #expect(presentations == [false])
        #expect(!fixture.viewModel.didFailToStartRecording)
    }

    @Test
    @MainActor
    func testDismissWithNoOutstandingFailureStillHidesThePanel() {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        var presentations: [Bool] = []
        fixture.viewModel.onRecordingStartFailurePresentationChanged = { presentations.append($0) }

        fixture.viewModel.dismissRecordingStartFailure()

        #expect(presentations == [false])
    }

    // MARK: - Capture loss

    /// A recording the service failed is presented the way a failed start is, and its session is
    /// kept as recorded.
    @Test
    @MainActor
    func testAFailedEndingPresentsTheCaptureLossFailure() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        var presentations: [Bool] = []
        fixture.viewModel.onRecordingStartFailurePresentationChanged = { presentations.append($0) }
        let started = try #require(await fixture.start(title: "Interrupted"))

        await fixture.recordingService.failStop()
        await waitUntil { fixture.viewModel.didFailToStartRecording && fixture.coordinator.phase == .idle }

        #expect(fixture.viewModel.didFailToStartRecording)
        #expect(fixture.viewModel.failedStartSessionID == started.id)
        #expect(presentations == [true])
        #expect(fixture.coordinator.phase == .idle)
        // Kept for finalization, not marked failed as a start that captured nothing is.
        let sessions = try fixture.context.fetch(FetchDescriptor<RecordingSession>())
        #expect(sessions.contains { $0.id == started.id })
        if case .error = started.status {
            Issue.record("a recording that captured audio must not be finalized as an error")
        }
    }

    /// A requested ending is not a failure.
    @Test
    @MainActor
    func testARequestedEndingPresentsNoFailure() async throws {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        var presentations: [Bool] = []
        fixture.viewModel.onRecordingStartFailurePresentationChanged = { presentations.append($0) }
        try #require(await fixture.start(title: "t"))

        _ = await fixture.stop()

        #expect(fixture.coordinator.phase == .idle)
        #expect(!fixture.viewModel.didFailToStartRecording)
        #expect(presentations.isEmpty)
    }

}

private actor SuspendedLiveTranscriber: LiveTranscribing {
    private var results: AsyncStream<TranscriptSegment>.Continuation?
    private var processing: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var processed: [Float] = []
    private(set) var stopCount = 0

    func prepare(workspace: Workspace, config: LiveTranscriptionPipelineSettings) async {}
    func start(workspace: Workspace, config: LiveTranscriptionPipelineSettings, resultContinuation: AsyncStream<TranscriptSegment>.Continuation) async throws {
        results = resultContinuation
    }
    func process(_ chunk: LiveAudioChunk, anchor: HostNanoseconds?) async {
        await withCheckedContinuation { continuation in
            processing = continuation
            waiting?.resume()
            waiting = nil
        }
        processed.append(contentsOf: chunk.samples)
    }
    func waitUntilProcessing() async {
        if processing != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }
    func releaseProcessing() {
        processing?.resume()
        processing = nil
    }
    func stop() async -> LiveSessionResult {
        stopCount += 1
        let segment = TranscriptSegment(speakerId: "speaker", text: "final words \(stopCount)", startTime: 0, endTime: 1, audioSource: .mic, isFinal: true)
        results?.yield(segment)
        results?.finish()
        // No backfill: this test requires the result consumer to persist the segment.
        return LiveSessionResult(segments: [])
    }
}

/// A save that fails on chosen calls, counting from 1, and saves for real otherwise.
@MainActor
private final class SaveScript {
    private let shouldFail: (Int) -> Bool
    private(set) var calls = 0

    init(failing calls: Set<Int>) {
        shouldFail = { calls.contains($0) }
    }

    init(failingFrom first: Int) {
        shouldFail = { $0 >= first }
    }

    func save(_ context: ModelContext) throws {
        calls += 1
        if shouldFail(calls) { throw CocoaError(.fileWriteUnknown) }
        try context.save()
    }
}

/// Emits final segments when told to, so a test controls when each live save happens.
private actor ScriptedLiveTranscriber: LiveTranscribing {
    private var results: AsyncStream<TranscriptSegment>.Continuation?
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var emitted: Float = 0
    private var stopResult = LiveSessionResult(segments: [])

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
    @discardableResult
    func emit(_ text: String, speakerId: String = "S1", source: AudioSource = .mic) -> UUID {
        let segment = TranscriptSegment(speakerId: speakerId, text: text, startTime: emitted, endTime: emitted + 1, audioSource: source, isFinal: true)
        results?.yield(segment)
        emitted += 1
        return segment.id
    }
    func setStopResult(_ result: LiveSessionResult) {
        stopResult = result
    }
    func stop() async -> LiveSessionResult {
        results?.finish()
        return stopResult
    }
}

private extension String {
    /// True when this Markdown has a block under `label` whose text is `text`.
    func lists(_ text: String, under label: String) -> Bool {
        let lines = components(separatedBy: "\n")
        return zip(lines, lines.dropFirst()).contains { heading, body in
            heading.hasPrefix("**\(label)** [") && body == text
        }
    }
}
