import Foundation
import OSLog

struct LiveAudioChunk: Sendable {
    let samples: [Float]
    let source: AudioSource
    let sampleRate: Double
    /// Capture time without pauses. Positions the chunk in the recording.
    let hostTime: HostNanoseconds?
    /// Capture time as the hardware reported it. Comparable with the current host time.
    let rawHostTime: HostNanoseconds?
    /// Set on a marker, which carries no audio: the source has sent all its audio from before
    /// pause number `pauseNumber`. Pauses are numbered from 1.
    let pauseNumber: Int?

    /// `rawHostTime` defaults to `hostTime`, which is right for audio with no pause before it.
    init(
        samples: [Float],
        source: AudioSource,
        sampleRate: Double,
        hostTime: HostNanoseconds?,
        rawHostTime: HostNanoseconds? = nil
    ) {
        self.samples = samples
        self.source = source
        self.sampleRate = sampleRate
        self.hostTime = hostTime
        self.rawHostTime = rawHostTime ?? hostTime
        self.pauseNumber = nil
    }

    private init(pauseNumber: Int, source: AudioSource) {
        self.samples = []
        self.source = source
        self.sampleRate = 0
        self.hostTime = nil
        self.rawHostTime = nil
        self.pauseNumber = pauseNumber
    }

    static func pauseMarker(_ number: Int, source: AudioSource) -> LiveAudioChunk {
        LiveAudioChunk(pauseNumber: number, source: source)
    }
}

/// The streams and their only consumers belong to one recording attempt.
@MainActor
final class LiveRecordingSession {
    nonisolated let generation = UUID()
    nonisolated let clock = LiveCaptureClock()
    nonisolated let audio = AsyncStream<LiveAudioChunk>.makeStream(bufferingPolicy: .unbounded)
    nonisolated let results = AsyncStream<TranscriptSegment>.makeStream(bufferingPolicy: .unbounded)
    var audioConsumer: Task<Void, Never>?
    var resultConsumer: Task<Void, Never>?
    private var drainTask: Task<LiveSessionResult, Never>?

    /// Nonisolated so the Recording service makes it without a hop to the main actor.
    nonisolated init() {}

    /// User stop and capture-start failure can request teardown concurrently.
    /// Both wait for the same drain and flush.
    func drainTranscription(using service: any LiveTranscribing) async -> LiveSessionResult {
        if let drainTask { return await drainTask.value }
        let task = Task {
            await self.drainAudio()
            let result = await service.stop()
            self.results.continuation.finish()
            await self.drainResults()
            return result
        }
        drainTask = task
        return await task.value
    }

    func finish() {
        audio.continuation.finish()
        results.continuation.finish()
    }

    func drainAudio() async {
        await audioConsumer?.value
        audioConsumer = nil
    }

    func drainResults() async {
        await resultConsumer?.value
        resultConsumer = nil
    }

    deinit {
        audio.continuation.finish()
        results.continuation.finish()
    }
}

struct LiveAudioQueueMonitor {
    static let warningThresholdSeconds: Double = 10
    private var delayedSources: Set<AudioSource> = []
    private let report: (AudioSource, Bool, Double) -> Void

    init(report: @escaping (AudioSource, Bool, Double) -> Void = { source, delayed, seconds in
        let logger = Logger(subsystem: "Scriberman", category: "LiveAudioQueue")
        if delayed {
            logger.warning("Queued audio for \(source.rawValue, privacy: .public) exceeds 10 seconds: \(seconds, privacy: .public)s")
        } else {
            logger.info("Queued audio for \(source.rawValue, privacy: .public) recovered: \(seconds, privacy: .public)s")
        }
    }) {
        self.report = report
    }

    mutating func finish() {
        for source in delayedSources { report(source, false, 0) }
        delayedSources.removeAll()
    }

    mutating func observe(_ chunk: LiveAudioChunk, now: HostNanoseconds = HostNanoseconds(machTicks: mach_absolute_time())) {
        guard let hostTime = chunk.rawHostTime else { return }
        let seconds = max(0, now.seconds(since: hostTime))
        if seconds > Self.warningThresholdSeconds {
            if delayedSources.insert(chunk.source).inserted { report(chunk.source, true, seconds) }
        } else if delayedSources.remove(chunk.source) != nil {
            report(chunk.source, false, seconds)
        }
    }
}

/// Capture callbacks record the shared reference before yielding their audio.
/// The same first-buffer times are used by RecordingService's saved mixdown.
final class LiveCaptureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var first: HostNanoseconds?

    var anchor: HostNanoseconds? {
        lock.lock()
        defer { lock.unlock() }
        return first
    }

    func observe(_ hostTime: HostNanoseconds) {
        lock.lock()
        defer { lock.unlock() }
        first = first.map { min($0, hostTime) } ?? hostTime
    }
}
