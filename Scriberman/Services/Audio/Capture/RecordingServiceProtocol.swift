import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
import SwiftData
import Synchronization

protocol RecordingServiceProtocol: Sendable {
    func isRecording() async -> Bool
    func audioLevel() async -> Float
    func audioLevels() async -> (mic: Float, app: Float)
    /// When each source last produced sustained audio activity. Unlike `audioLevels()`,
    /// these stop advancing when a source stops delivering buffers, so they can be used to
    /// measure idleness. `nil` means the source has never been active (or is not tracked).
    func activityTimestamps() async -> (mic: Date?, app: Date?)
    /// Frames written per source since capture started. Unlike `audioLevels()` and
    /// `activityTimestamps()`, this counts buffers landed rather than sound detected, so a silent
    /// room still reports a healthy capture. `mic` is `nil` under the recorder fallback, which does
    /// not write through the shared file streamer; `app` is `nil` when app audio is not captured.
    func captureFrameCounts() async -> (mic: Int64?, app: Int64?, micWriteFailures: Int, appWriteFailures: Int)

    /// Everything the capture-health monitor needs in one call: the frame counts above plus a
    /// monotonic count of capture streams that stopped on their own during this recording.
    ///
    /// Unlike `consumePendingError()`, reading this does not spend anything — the monitor samples
    /// it every evaluation, while the pending error is consumed once when a failure is reported.
    func captureHealthSnapshot() async -> CaptureHealthMonitor.Snapshot
    /// Restarts audio capture with the same configuration and files, keeping the session. Returns
    /// whether capture started again.
    func restartAudioCapture() async -> Bool

    /// Restarts capture mid-recording, preserving every frame already captured.
    ///
    /// Distinct from `restartAudioCapture()`, which overwrites the audio files and is therefore
    /// only safe before anything has been written.
    func restartAudioCaptureInPlace() async -> Bool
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
    ) async throws -> UUID
    /// Stops the recording, paused or not, and returns its saved session. A stop during a stop
    /// joins it. Nil when nothing was recording or the session could not be saved.
    @discardableResult
    func stop() async -> UUID?
    func consumePendingError() async -> RecordingError?
    func retargetMic(desiredDeviceUID: String?) async
    /// Whether the current recording is capturing the screen. Screen capture that fails to start
    /// leaves the recording running without video, so a start asked for a display may not have one.
    func isScreenCaptureActive() async -> Bool
    /// Pauses the recording once the microphone has written audio. Joins a pause in flight, waits
    /// for a resume in flight, and does nothing unless a recording runs or is paused.
    func pause() async
    /// Ends the pause. Joins a resume in flight, cancels a pause still waiting for microphone
    /// audio, and does nothing unless the recording is paused. Throws when capture could not be
    /// restarted; the recording then stays paused.
    func resume() async throws
    /// The start check passed on app audio while the microphone had written nothing, so a pause
    /// need not wait for microphone audio.
    func noteStartCheckPassedOnAppAudioAlone() async
    /// True while a recording is paused. `isRecording()` stays true.
    func isPaused() async -> Bool
    /// The microphone the recording is capturing. Nil when no recording runs.
    func capturedMicrophone() async -> CapturedMicrophone?
    /// Snapshots of the live recording: the current one at once, then one every 50 ms while the
    /// phase is not idle, and one at once on every phase change. Each ending is sent after its
    /// session is saved and its finalization scheduled, before the idle snapshot.
    func events() async -> AsyncStream<RecordingEvent>
}

/// Where a live recording is in its life. A paused recording is `.paused`, not `.recording`.
enum RecordingPhase: Equatable, Sendable {
    case idle
    case starting
    case recording
    case paused
    case stopping
}

/// Each source's audio level, from 0 to 1. Both are zero while paused.
struct RecordingLevels: Equatable, Sendable {
    var mic: Float
    var app: Float

    static let silent = RecordingLevels(mic: 0, app: 0)
}

/// When each source last produced sustained audio. `app` is nil when app audio is not captured.
struct RecordingActivity: Equatable, Sendable {
    var mic: Date?
    var app: Date?
}

/// The state of a live recording as callers see it.
struct RecordingSnapshot: Equatable, Sendable {
    var phase: RecordingPhase
    /// Recorded time from the pause clock: the same value the saved duration is computed from.
    var elapsed: TimeInterval
    /// Nil unless the phase is `.recording` or `.paused`.
    var capturedMicrophone: CapturedMicrophone?
    var levels: RecordingLevels
    var activityTimestamps: RecordingActivity
    /// When capture started. Nil while idle or starting.
    var startedAt: Date?
    /// When the recording was last resumed. Nil until its first resume.
    var lastResumedAt: Date?

    static let idle = RecordingSnapshot(
        phase: .idle, elapsed: 0, capturedMicrophone: nil, levels: .silent,
        activityTimestamps: RecordingActivity(mic: nil, app: nil), startedAt: nil, lastResumedAt: nil
    )
}

/// Why a resume failed. The recording stays paused.
enum RecordingResumeError: Error, Equatable {
    /// Capture that died during the pause could not be restarted.
    case captureNotRestarted
}

/// How a live recording finished.
struct RecordingEnding: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// A caller asked for the stop.
        case requested
    }

    /// The saved Recording session. Nil when the recording could not be saved.
    var sessionID: UUID?
    var reason: Reason
}

/// What the Recording service publishes about a live recording.
enum RecordingEvent: Equatable, Sendable {
    case snapshot(RecordingSnapshot)
    case ending(RecordingEnding)
}

/// The events one subscriber has not read yet. A snapshot replaces a snapshot still waiting at the
/// end of the queue, so a subscriber that falls behind skips stale snapshots. Endings are never
/// replaced or dropped.
final class RecordingEventMailbox: Sendable {
    private struct State {
        var queue: [RecordingEvent] = []
        var reader: CheckedContinuation<RecordingEvent?, Never>?
        var isFinished = false
    }

    private let state = Mutex(State())

    func send(_ event: RecordingEvent) {
        let reader = state.withLock { state -> CheckedContinuation<RecordingEvent?, Never>? in
            guard !state.isFinished else { return nil }
            if let reader = state.reader {
                state.reader = nil
                return reader
            }
            if case .snapshot = event, case .snapshot = state.queue.last {
                state.queue[state.queue.count - 1] = event
            } else {
                state.queue.append(event)
            }
            return nil
        }
        reader?.resume(returning: event)
    }

    /// Ends the mailbox. A read waiting, and every later read, returns nil.
    func finish() {
        let reader = state.withLock { state -> CheckedContinuation<RecordingEvent?, Never>? in
            state.isFinished = true
            state.queue = []
            let reader = state.reader
            state.reader = nil
            return reader
        }
        reader?.resume(returning: nil)
    }

    /// The oldest unread event, waiting for one if needed. Nil once finished or cancelled.
    /// One reader at a time.
    func next() async -> RecordingEvent? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> RecordingEvent?? in
                    if !state.queue.isEmpty { return .some(state.queue.removeFirst()) }
                    if state.isFinished { return .some(nil) }
                    state.reader = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            finish()
        }
    }

    /// A stream that reads this mailbox. `onTermination` runs once, when the reading task is
    /// cancelled or the stream is released.
    func makeStream(onTermination: @escaping @Sendable () -> Void) -> AsyncStream<RecordingEvent> {
        let lifetime = Lifetime(mailbox: self, onTermination: onTermination)
        return AsyncStream(unfolding: { await lifetime.mailbox.next() }, onCancel: { lifetime.end() })
    }

    private final class Lifetime: Sendable {
        let mailbox: RecordingEventMailbox
        private let onTermination: Mutex<(@Sendable () -> Void)?>

        init(mailbox: RecordingEventMailbox, onTermination: @escaping @Sendable () -> Void) {
            self.mailbox = mailbox
            self.onTermination = Mutex(onTermination)
        }

        func end() {
            mailbox.finish()
            onTermination.withLock { body in
                let current = body
                body = nil
                return current
            }?()
        }

        deinit { end() }
    }
}
