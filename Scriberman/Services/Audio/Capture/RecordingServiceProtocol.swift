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

    /// Starts a recording of `request` and returns once the start check passed, with the phase
    /// `starting` meanwhile. A failed app capture falls back to the microphone alone, then a failed
    /// chosen microphone to the system default. Throws the last attempt's error when every attempt
    /// fails, and `RecordingStartCheckFailure` when nothing was written before and after one
    /// restart. A stop during the start cancels it: it throws `CancellationError`.
    func start(_ request: RecordingRequest) async throws -> RecordingStart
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
    /// True while a recording is paused. `isRecording()` stays true.
    func isPaused() async -> Bool
    /// The microphone the recording is capturing. Nil when no recording runs.
    func capturedMicrophone() async -> CapturedMicrophone?
    /// Snapshots of the live recording: the current one at once, then one every 50 ms while the
    /// phase is not idle, and one at once on every phase change. Each ending is sent after its
    /// session is saved and its finalization scheduled, before the idle snapshot.
    func events() async -> AsyncStream<RecordingEvent>
}

/// What a caller asks the Recording service to capture.
struct RecordingRequest: Sendable {
    /// An app to capture, resolved by the caller to its running process.
    struct App: Equatable, Sendable {
        var name: String
        var processID: pid_t
    }

    var workspace: Workspace
    /// Nil gives the session the default title.
    var title: String?
    /// Nil records from the system default microphone.
    var microphone: AudioInputDevice?
    /// The microphone the recording prefers, kept while it is absent so capture moves to it when
    /// it returns.
    var preferredMicrophoneUID: String?
    /// Nil records no app audio.
    var app: App?
    /// Nil records no screen.
    var displayID: CGDirectDisplayID?
}

/// A recording that started and passed its start check.
struct RecordingStart: Sendable {
    let sessionID: UUID
    /// When capture started, by the service's clock.
    let startedAt: Date
    /// False when the requested app could not be captured and the recording fell back to the
    /// microphone alone, or when no app was requested.
    let isAppCaptured: Bool
    /// False when no display was requested or screen capture did not start.
    let isScreenCaptured: Bool
    /// The microphone recorded. Nil when the system default is recorded.
    let microphone: AudioInputDevice?
    /// The live audio stream of this recording and its clock.
    let live: LiveRecordingSession
}

/// The start check found nothing written, before and after one capture restart. The session is
/// kept, marked failed, and its failure log written.
struct RecordingStartCheckFailure: Error, Equatable {
    let sessionID: UUID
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

/// Why the service stopped a recording itself.
enum RecordingFailure: Equatable, Sendable {
    /// Capture died and the capture-health restarts did not bring it back.
    case restartsExhausted
}

/// How a live recording finished.
struct RecordingEnding: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// A caller asked for the stop.
        case requested
        /// The service stopped the recording itself because capture could not be recovered.
        case failed(RecordingFailure)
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
