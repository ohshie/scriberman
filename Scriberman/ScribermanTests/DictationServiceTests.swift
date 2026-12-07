import CoreAudio
import FluidAudio
import Foundation
import Testing
@testable import Scriberman

@MainActor
@Suite
struct DictationServiceTests {
    private func makeService(
        capture: MockDictationCapture,
        isRecording: Bool = false,
        insertText: @escaping @MainActor (String) -> InsertionOutcome = { _ in .insertedDirectly }
    ) -> DictationService {
        DictationService(
            isRecording: { isRecording },
            captureSession: capture,
            insertText: insertText
        )
    }

    @Test
    func quickTapReturnsToIdleAndStaysResponsive() async {
        let capture = MockDictationCapture()
        await capture.setStartDelay(50_000_000)
        let service = makeService(capture: capture)
        service.transcribeHookForTesting = { _ in "hello" }

        // Mirror AppState's wiring: keyDown and keyUp fire as independent tasks.
        let startTask = Task { await service.start(deviceID: nil) }
        let stopTask = Task { await service.stop() }
        await startTask.value
        await stopTask.value

        #expect(service.state == .idle)

        // The service must remain responsive: a second session runs fully.
        let texts = InsertedTextRecorder()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 8_000)])
        let service2 = makeService(capture: capture) { text in
            texts.record(text)
            return .insertedDirectly
        }
        service2.transcribeHookForTesting = { _ in "second session" }
        await service2.start(deviceID: nil)
        await service2.stop()

        #expect(texts.texts == ["second session"])
        #expect(await capture.startCallCount() == 2)
    }

    @Test
    func missingModelReportsNoModelOutcome() async {
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 8_000)])
        let service = makeService(capture: capture)

        await service.start(deviceID: nil)
        await service.stop()

        #expect(service.lastOutcome == .failed(.noModel))
        #expect(service.state == .idle)
    }

    @Test
    func shortBufferIsPaddedToTheASRMinimum() async {
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 1_000)])
        let service = makeService(capture: capture)

        let observedCounts = SampleCountRecorder()
        service.transcribeHookForTesting = { samples in
            observedCounts.record(samples.count)
            return "hi"
        }

        await service.start(deviceID: nil)
        await service.stop()

        #expect(observedCounts.counts == [DictationService.minimumSampleCount])
    }

    @Test
    func padToMinimumLeavesLongBuffersUntouched() {
        #expect(DictationService.padToMinimum([Float](repeating: 1, count: 1_000)).count == DictationService.minimumSampleCount)
        let long = [Float](repeating: 1, count: 10_000)
        #expect(DictationService.padToMinimum(long).count == 10_000)
    }

    @Test
    func sessionProgressesThroughStatesAndPublishesOutcome() async {
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 8_000)])

        let box = ServiceBox()
        let statesAtInsert = StateRecorder()
        let service = makeService(capture: capture) { _ in
            if let state = box.service?.state {
                statesAtInsert.record(state)
            }
            return .typedOut
        }
        box.service = service

        let statesAtTranscribe = StateRecorder()
        service.transcribeHookForTesting = { _ in
            await MainActor.run {
                if let state = box.service?.state {
                    statesAtTranscribe.record(state)
                }
            }
            return "state check"
        }

        await service.start(deviceID: nil)
        #expect(service.state == .listening)
        await service.stop()

        #expect(statesAtTranscribe.states == [.transcribing])
        #expect(statesAtInsert.states == [.inserting])
        #expect(service.lastOutcome == .typedOut)
        #expect(service.state == .idle)
    }

    @Test
    func emptyTranscriptIsAReportedFailure() async {
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 8_000)])
        let service = makeService(capture: capture)
        service.transcribeHookForTesting = { _ in nil }

        await service.start(deviceID: nil)
        await service.stop()

        #expect(service.lastOutcome == .failed(.emptyTranscript))
    }

    @Test
    func releaseBeforeFirstBufferIsTooShortNotCaptureFailure() async {
        let capture = MockDictationCapture()
        // No samplesOnStop: the stream finishes without ever yielding audio,
        // as happens when the hotkey is released within milliseconds.
        let service = makeService(capture: capture)
        service.transcribeHookForTesting = { _ in "should never run" }

        await service.start(deviceID: nil)
        await service.stop()

        #expect(service.lastOutcome == .failed(.tooShort))
        #expect(service.state == .idle)
    }

    @Test
    func dictationBlockedWhileRecordingIsActive() async {
        let capture = MockDictationCapture()
        let service = makeService(capture: capture, isRecording: true)

        await service.start(deviceID: nil)

        #expect(service.state == .idle)
        #expect(await capture.startCallCount() == 0)
    }

    @Test
    func captureFailureIsAReportedOutcome() async {
        let capture = MockDictationCapture()
        await capture.setStartError(DictationCaptureError.invalidFormat)
        let service = makeService(capture: capture)

        await service.start(deviceID: nil)

        #expect(service.lastOutcome == .failed(.captureFailed))
        #expect(service.state == .idle)
    }
}

// MARK: - Test doubles

private actor MockDictationCapture: DictationCapturing {
    private var continuation: AsyncThrowingStream<[Float], Error>.Continuation?
    private var startCalls = 0
    private var startDelayNanoseconds: UInt64 = 0
    private var samplesOnStop: [[Float]] = []
    private var startError: Error?

    func setStartDelay(_ nanoseconds: UInt64) {
        startDelayNanoseconds = nanoseconds
    }

    func setSamplesOnStop(_ samples: [[Float]]) {
        samplesOnStop = samples
    }

    func setStartError(_ error: Error) {
        startError = error
    }

    func startCallCount() -> Int {
        startCalls
    }

    func start(deviceID: AudioDeviceID?) async throws -> AsyncThrowingStream<[Float], Error> {
        startCalls += 1
        if let startError {
            throw startError
        }
        if startDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: startDelayNanoseconds)
        }
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() {
        for chunk in samplesOnStop {
            continuation?.yield(chunk)
        }
        continuation?.finish()
        continuation = nil
    }

    /// Delivers audio during the hold, as the microphone does while the hotkey is down.
    func yield(_ samples: [Float]) {
        continuation?.yield(samples)
    }

    func setLevelHandler(_ handler: @escaping @Sendable (Float) -> Void) {}
}

@MainActor
private final class ServiceBox {
    weak var service: DictationService?
}

private final class InsertedTextRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var texts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func record(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(text)
    }
}

private final class SampleCountRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int] = []
    var counts: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func record(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(count)
    }
}

private final class StateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DictationState] = []
    var states: [DictationState] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func record(_ state: DictationState) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(state)
    }
}

@MainActor
struct DictationConversionFailureTests {
    @Test
    func failedConverterReportsCaptureFailureAndInsertsNothing() async {
        let capture = FailingConversionCapture()
        let inserted = InsertedTextRecorder()
        let service = DictationService(captureSession: capture) { text in
            inserted.record(text)
            return .insertedDirectly
        }
        service.transcribeHookForTesting = { _ in "must not insert" }
        await service.start(deviceID: nil)
        await service.stop()
        #expect(service.lastOutcome == .failed(.captureFailed))
        #expect(service.state == .idle)
        #expect(inserted.texts.isEmpty)
    }
}

private actor FailingConversionCapture: DictationCapturing {
    private var pipeline: DictationAudioPipeline?
    func start(deviceID: AudioDeviceID?) async throws -> AsyncThrowingStream<[Float], Error> {
        let pipeline = DictationAudioPipeline(converter: FailingDictationConverter())
        self.pipeline = pipeline
        pipeline.append([1], generation: pipeline.generation)
        return pipeline.stream
    }
    func stop() async { await pipeline?.stop() }
    func setLevelHandler(_ handler: @escaping @Sendable (Float) -> Void) async {}
}

private struct FailingDictationConverter: DictationAudioConverting {
    func convert(_ samples: [Float]) throws -> [Float] {
        throw AudioResamplerError.conversionFailed("Injected failure")
    }
    func finish() throws -> [Float] { [] }
}

@MainActor
struct DictationPrewarmTests {
    private let workspace = Workspace(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))

    @Test
    func pressDuringPrewarmWaitsForThatLoad() async throws {
        let loads = AsrLoadProbe()
        let service = DictationService(
            captureSession: MockDictationCapture(),
            loadAsr: loads.load
        )

        let prewarm = Task { await service.prewarm(workspace: workspace) }
        #expect(await loads.waitForLoads(1))
        #expect(service.state == .prewarming)

        let press = Task { await service.start(deviceID: nil) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(service.state == .prewarming)

        loads.release()
        await prewarm.value
        await press.value

        #expect(loads.count == 1)
        #expect(service.state == .listening)
        await service.stop()
    }

    @Test
    func concurrentPrewarmsShareOneLoad() async {
        let loads = AsrLoadProbe()
        let service = DictationService(
            captureSession: MockDictationCapture(),
            loadAsr: loads.load
        )

        let first = Task { await service.prewarm(workspace: workspace) }
        let second = Task { await service.prewarm(workspace: workspace) }
        #expect(await loads.waitForLoads(1))
        loads.release()
        await first.value
        await second.value
        await service.prewarm(workspace: workspace)

        #expect(loads.count == 1)
        #expect(service.state == .idle)
    }

    @Test
    func changingWorkspaceDropsLoadedModels() async {
        let loads = AsrLoadProbe()
        loads.release()
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 8_000)])
        let service = DictationService(captureSession: capture, loadAsr: loads.load)
        await service.prewarm(workspace: workspace)
        let other = Workspace(rootURL: workspace.rootURL.appendingPathComponent("other"))
        service.prepare(for: other)
        await service.start(deviceID: nil)
        await service.stop()
        #expect(service.lastOutcome == .failed(.noModel))
        await service.prewarm(workspace: other)
        #expect(loads.count == 2)
    }

    @Test
    func cancelledWorkspaceLoadCannotRestoreOldModels() async {
        let loads = AsrLoadProbe()
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 8_000)])
        let service = DictationService(captureSession: capture, loadAsr: loads.load)
        let oldLoad = Task { await service.prewarm(workspace: workspace) }
        #expect(await loads.waitForLoads(1))
        service.prepare(for: Workspace(rootURL: workspace.rootURL.appendingPathComponent("other")))
        loads.release()
        await oldLoad.value
        await service.start(deviceID: nil)
        await service.stop()
        #expect(service.lastOutcome == .failed(.noModel))
        #expect(service.state == .idle)
    }

    @Test
    func prewarmForAnotherProcessorLoadsAgainAndTheSameProcessorJoins() async {
        let loads = AsrLoadProbe()
        loads.release()
        let processor = ProcessorBox(.gpu)
        let service = DictationService(
            captureSession: MockDictationCapture(),
            loadAsr: loads.load,
            processor: { processor.value }
        )

        await service.prewarm(workspace: workspace)
        await service.prewarm(workspace: workspace)
        #expect(loads.count == 1)

        processor.value = .neuralEngine
        await service.prewarm(workspace: workspace)
        #expect(loads.count == 2)
        #expect(loads.processors == [.gpu, .neuralEngine])
    }

    @Test
    func pressDuringProcessorReloadUsesTheLoadedModel() async throws {
        let loads = AsrLoadProbe()
        loads.release()
        let processor = ProcessorBox(.gpu)
        let capture = MockDictationCapture()
        let service = DictationService(
            captureSession: capture,
            loadAsr: loads.load,
            processor: { processor.value }
        )
        await service.prewarm(workspace: workspace)
        let gpuModel = try #require(service.pressModelForTesting ?? service.loadedModelForTesting)

        loads.hold()
        processor.value = .neuralEngine
        let reload = Task { await service.prewarm(workspace: workspace) }
        #expect(await loads.waitForLoads(2))
        #expect(service.state == .idle)

        // The press starts without waiting for the reload and keeps the GPU model.
        await service.start(deviceID: nil)
        #expect(service.state == .listening)
        #expect(service.pressModelForTesting === gpuModel)
        loads.release()
        await reload.value
        #expect(service.pressModelForTesting === gpuModel)
        await service.stop()

        let neuralEngineModel = try #require(service.loadedModelForTesting)
        #expect(neuralEngineModel !== gpuModel)
        await service.start(deviceID: nil)
        #expect(service.pressModelForTesting === neuralEngineModel)
        await service.stop()
    }

    @Test
    func failedPrewarmIsRetried() async {
        let loads = AsrLoadProbe(failures: 1)
        loads.release()
        let service = DictationService(
            captureSession: MockDictationCapture(),
            loadAsr: loads.load
        )

        await service.prewarm(workspace: workspace)
        await service.prewarm(workspace: workspace)

        #expect(loads.count == 2)
        #expect(service.state == .idle)
    }
}

/// Counts ASR loads; each load waits until `release()` and the first
/// `failures` loads throw.
private final class AsrLoadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var loads = 0
    private var failures: Int
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var loadedProcessors: [AsrProcessor] = []

    var processors: [AsrProcessor] {
        lock.lock()
        defer { lock.unlock() }
        return loadedProcessors
    }

    /// Makes later loads wait again until the next `release()`.
    func hold() {
        lock.lock()
        released = false
        lock.unlock()
    }

    init(failures: Int = 0) {
        self.failures = failures
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return loads
    }

    func release() {
        lock.lock()
        released = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }

    func waitForLoads(_ expected: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while count < expected, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return count >= expected
    }

    var load: @Sendable (Workspace, AsrProcessor) async throws -> AsrManager {
        { _, processor in
            let shouldFail = self.begin(processor)
            await withCheckedContinuation { continuation in
                self.lock.lock()
                if self.released {
                    self.lock.unlock()
                    continuation.resume()
                } else {
                    self.waiters.append(continuation)
                    self.lock.unlock()
                }
            }
            if shouldFail { throw AsrLoadProbeError.failed }
            return AsrManager(config: ASRConfig())
        }
    }

    private func begin(_ processor: AsrProcessor) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        loads += 1
        loadedProcessors.append(processor)
        guard failures > 0 else { return false }
        failures -= 1
        return true
    }
}

private final class ProcessorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AsrProcessor

    init(_ value: AsrProcessor) {
        stored = value
    }

    var value: AsrProcessor {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

private enum AsrLoadProbeError: Error {
    case failed
}

@MainActor
struct ProgressiveDictationServiceTests {
    private let second = [Float](repeating: 0.05, count: 16_000)

    private func makeService(
        capture: MockDictationCapture,
        mode: DictationModeBox = DictationModeBox(.progressive),
        canTypeDuringHold: Bool = true,
        insertText: @escaping @MainActor (String) -> InsertionOutcome
    ) -> DictationService {
        DictationService(
            captureSession: capture,
            insertText: insertText,
            mode: { mode.mode },
            canTypeDuringHold: { canTypeDuringHold }
        )
    }

    private func word(_ text: String, _ start: TimeInterval, _ end: TimeInterval) -> WordTiming {
        WordTiming(word: text, startTime: start, endTime: end)
    }

    /// Polls until `condition` holds. The deadline only guards against a hang: in a full parallel
    /// run the main actor these passes need can be held for well over 5 s by other tests.
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test
    func modeChangeDuringPressDoesNotAffectThatPress() async {
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([second])
        let mode = DictationModeBox(.progressive)
        let passes = SampleCountRecorder()
        let inserted = InsertedTextRecorder()
        let service = makeService(capture: capture, mode: mode) { text in
            inserted.record(text)
            return .typedOut
        }
        service.progressivePassHookForTesting = { samples in
            passes.record(samples.count)
            return [WordTiming(word: "progressive", startTime: 0.1, endTime: 0.5)]
        }
        service.transcribeHookForTesting = { _ in "release-time" }

        await service.start(deviceID: nil)
        mode.mode = .releaseTime
        await service.stop()

        #expect(inserted.texts == ["progressive"])
        #expect(!passes.counts.isEmpty)
    }

    @Test
    func passesRunOnEachSecondOfNewAudio() async {
        let capture = MockDictationCapture()
        let passes = SampleCountRecorder()
        let service = makeService(capture: capture) { _ in .typedOut }
        service.progressivePassHookForTesting = { samples in
            passes.record(samples.count)
            return []
        }

        await service.start(deviceID: nil)
        await capture.yield(second)
        #expect(await waitUntil { passes.counts.count == 1 })
        await capture.yield([Float](repeating: 0.05, count: 8_000))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(passes.counts == [16_000])
        await capture.yield([Float](repeating: 0.05, count: 8_000))
        #expect(await waitUntil { passes.counts.count == 2 })
        await service.stop()

        // Two passes during the hold on the whole press (nothing committed). The second
        // covers all captured audio, so release reuses it instead of running another.
        #expect(passes.counts == [16_000, 32_000])
    }

    @Test
    func committedWordsAreTypedDuringTheHoldAndTheTailAtRelease() async {
        let capture = MockDictationCapture()
        let inserted = InsertedTextRecorder()
        let service = makeService(capture: capture) { text in
            inserted.record(text)
            return .typedOut
        }
        // "my" ends 1.5 s before the end of the 2 s the second pass hears: just enough right
        // context to commit during the hold.
        let script = PassScript([
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5)],
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5), word("name", 1.1, 1.5)],
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5), word("name", 1.1, 1.5), word("is", 1.6, 1.9)],
        ])
        service.progressivePassHookForTesting = { _ in script.next() }

        await service.start(deviceID: nil)
        await capture.yield(second)
        await capture.yield(second)
        #expect(await waitUntil { inserted.texts.count == 1 })
        #expect(inserted.texts == ["Hello my"])
        // Speech after the last pass: release runs a final pass.
        await capture.yield([Float](repeating: 0.05, count: 8_000))
        await service.stop()

        #expect(inserted.texts == ["Hello my", " name is"])
        #expect(script.calls == 3)
        #expect(service.lastOutcome == .typedOut)
        #expect(service.state == .idle)
    }

    @Test
    func silenceAfterTheLastPassReusesItAtRelease() async {
        let capture = MockDictationCapture()
        let inserted = InsertedTextRecorder()
        let service = makeService(capture: capture) { text in
            inserted.record(text)
            return .typedOut
        }
        let script = PassScript([
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5)],
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5), word("name", 1.1, 1.5)],
        ])
        service.progressivePassHookForTesting = { _ in script.next() }

        await service.start(deviceID: nil)
        await capture.yield(second)
        await capture.yield(second)
        #expect(await waitUntil { inserted.texts.count == 1 })
        await capture.yield([Float](repeating: 0, count: 8_000))
        await service.stop()

        #expect(inserted.texts == ["Hello my", " name"])
        #expect(script.calls == 2)
        #expect(service.lastOutcome == .typedOut)
    }

    @Test
    func shortPressInsertsTheWholeTranscriptOnceAtRelease() async {
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([[Float](repeating: 0.05, count: 8_000)])
        let inserted = InsertedTextRecorder()
        let service = makeService(capture: capture) { text in
            inserted.record(text)
            return .insertedDirectly
        }
        service.progressivePassHookForTesting = { _ in
            [WordTiming(word: "Quick", startTime: 0.05, endTime: 0.2), WordTiming(word: "note.", startTime: 0.25, endTime: 0.45)]
        }

        await service.start(deviceID: nil)
        await service.stop()

        #expect(inserted.texts == ["Quick note."])
        #expect(service.lastOutcome == .inserted)
    }

    @Test
    func withoutAccessibilityThePressRunsReleaseTime() async {
        let capture = MockDictationCapture()
        await capture.setSamplesOnStop([second, second])
        let inserted = InsertedTextRecorder()
        let passes = SampleCountRecorder()
        let service = makeService(capture: capture, canTypeDuringHold: false) { text in
            inserted.record(text)
            return .copiedToClipboard
        }
        service.progressivePassHookForTesting = { samples in
            passes.record(samples.count)
            return nil
        }
        service.transcribeHookForTesting = { _ in "whole press" }

        await service.start(deviceID: nil)
        await service.stop()

        #expect(passes.counts.isEmpty)
        #expect(inserted.texts == ["whole press"])
        #expect(service.lastOutcome == .copiedToClipboard)
    }

    @Test
    func failedInsertionDuringTheHoldStopsThePress() async {
        let capture = MockDictationCapture()
        let inserted = InsertedTextRecorder()
        let service = makeService(capture: capture) { text in
            inserted.record(text)
            return .failed
        }
        let script = PassScript([
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5)],
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5), word("name", 1.1, 1.5)],
            [word("Hello", 0.05, 0.2), word("my", 0.3, 0.5), word("name", 1.1, 1.5), word("is", 1.6, 1.9)],
        ])
        service.progressivePassHookForTesting = { _ in script.next() }

        await service.start(deviceID: nil)
        await capture.yield(second)
        await capture.yield(second)
        #expect(await waitUntil { inserted.texts.count == 1 })
        await capture.yield(second)
        await service.stop()

        #expect(inserted.texts == ["Hello my"])
        #expect(script.calls == 2)
        #expect(service.lastOutcome == .failed(.insertionFailed))
        #expect(service.state == .idle)
    }

    @Test
    func conversionFailureEndsThePressWithoutInserting() async {
        let inserted = InsertedTextRecorder()
        let service = DictationService(
            captureSession: FailingConversionCapture(),
            insertText: { text in
                inserted.record(text)
                return .typedOut
            },
            mode: { .progressive },
            canTypeDuringHold: { true }
        )
        service.progressivePassHookForTesting = { _ in [WordTiming(word: "no", startTime: 0, endTime: 0.1)] }

        await service.start(deviceID: nil)
        await service.stop()

        #expect(service.lastOutcome == .failed(.captureFailed))
        #expect(service.state == .idle)
        #expect(inserted.texts.isEmpty)
    }
}

@MainActor
private final class DictationModeBox {
    var mode: DictationMode
    init(_ mode: DictationMode) { self.mode = mode }
}

/// Returns scripted pass results in order; the last one repeats.
private final class PassScript: @unchecked Sendable {
    private let lock = NSLock()
    private let passes: [[WordTiming]]
    private var index = 0

    init(_ passes: [[WordTiming]]) {
        self.passes = passes
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return index
    }

    func next() -> [WordTiming] {
        lock.lock()
        defer { lock.unlock() }
        let pass = passes[min(index, passes.count - 1)]
        index += 1
        return pass
    }
}

/// Dictation audio is collected off the main actor, so a busy main thread cannot hold it back.
@Suite
struct DictationAudioCollectionTests {
    private func stream(_ chunks: [[Float]]) -> AsyncThrowingStream<[Float], Error> {
        AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        }
    }

    @Test
    func collectAllKeepsEveryChunkInOrder() async throws {
        let all = try await DictationService.collectAll(stream([[1, 2], [3], [4, 5, 6]]))

        #expect(all == [1, 2, 3, 4, 5, 6])
    }

    /// The main thread is held for two seconds. Collection that needed it would finish only after.
    @Test
    func collectAllFinishesWhileTheMainThreadIsBlocked() async throws {
        let mainHeld = DispatchSemaphore(value: 0)
        let releaseMain = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            mainHeld.signal()
            _ = releaseMain.wait(timeout: .now() + 2)
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                mainHeld.wait()
                continuation.resume()
            }
        }
        let started = ContinuousClock.now

        let all = try await DictationService.collectAll(stream([[1], [2]]))
        let elapsed = ContinuousClock.now - started
        releaseMain.signal()

        #expect(all == [1, 2])
        #expect(elapsed < .seconds(1))
    }

    @Test
    func forwardInBatchesReadsWhileTheMainThreadIsBlocked() async throws {
        let mainHeld = DispatchSemaphore(value: 0)
        let releaseMain = DispatchSemaphore(value: 0)
        let read = Locked(0)
        let source = AsyncThrowingStream<[Float], Error> { continuation in
            for value in 1...4 { continuation.yield([Float(value)]) }
            continuation.finish()
        }
        let counted = CountingStream(source, read: read).stream
        DispatchQueue.main.async {
            mainHeld.signal()
            _ = releaseMain.wait(timeout: .now() + 2)
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                mainHeld.wait()
                continuation.resume()
            }
        }

        // Batches of 10 are never reached: everything is read before the single delivery.
        let forwarding = Task { try await DictationService.forwardInBatches(counted, batchSize: 10) { _ in } }
        let deadline = ContinuousClock.now + .seconds(1)
        while read.value < 4, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let readWhileBlocked = read.value
        releaseMain.signal()
        try await forwarding.value

        #expect(readWhileBlocked == 4)
    }

    @Test
    func forwardInBatchesDeliversInOrderInBatchesThenTheRemainder() async throws {
        let delivered = Locked<[[Float]]>([])

        try await DictationService.forwardInBatches(stream([[1, 2], [3], [4, 5], [6]]), batchSize: 3) { batch in
            delivered.mutate { $0.append(batch) }
        }

        #expect(delivered.value == [[1, 2, 3], [4, 5, 6]])
    }

    @Test
    func forwardInBatchesDeliversAShortTail() async throws {
        let delivered = Locked<[[Float]]>([])

        try await DictationService.forwardInBatches(stream([[1, 2, 3], [4]]), batchSize: 3) { batch in
            delivered.mutate { $0.append(batch) }
        }

        #expect(delivered.value == [[1, 2, 3], [4]])
    }

    @Test
    func levelCoalescerSendsThePeakOncePerInterval() {
        let now = Locked(ContinuousClock.now)
        let coalescer = LevelCoalescer(interval: .milliseconds(66), clock: { now.value })

        #expect(coalescer.offer(0.2) == 0.2)
        now.mutate { $0 = $0.advanced(by: .milliseconds(20)) }
        #expect(coalescer.offer(0.9) == nil)
        now.mutate { $0 = $0.advanced(by: .milliseconds(20)) }
        #expect(coalescer.offer(0.1) == nil)
        now.mutate { $0 = $0.advanced(by: .milliseconds(30)) }
        #expect(coalescer.offer(0.3) == 0.9)
        now.mutate { $0 = $0.advanced(by: .milliseconds(70)) }
        #expect(coalescer.offer(0.4) == 0.4)
    }
}

/// Counts the chunks read from a stream.
private struct CountingStream: Sendable {
    let stream: AsyncThrowingStream<[Float], Error>

    init(_ source: AsyncThrowingStream<[Float], Error>, read: Locked<Int>) {
        let iterator = IteratorBox(source.makeAsyncIterator())
        stream = AsyncThrowingStream(unfolding: {
            let chunk = try await iterator.next()
            if chunk != nil { read.mutate { $0 += 1 } }
            return chunk
        })
    }
}

/// Lets the unfolding closure advance the source; only ever read by one consumer.
private final class IteratorBox: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<[Float], Error>.AsyncIterator
    init(_ iterator: AsyncThrowingStream<[Float], Error>.AsyncIterator) { self.iterator = iterator }
    func next() async throws -> [Float]? { try await iterator.next() }
}

/// A value read and written from any thread.
private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
