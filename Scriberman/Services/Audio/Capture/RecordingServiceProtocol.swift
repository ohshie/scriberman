import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
import SwiftData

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
    func stopRecording() async -> UUID?
    func consumePendingError() async -> RecordingError?
    func retargetMic(desiredDeviceUID: String?) async
    /// Whether the current recording is capturing the screen. Screen capture that fails to start
    /// leaves the recording running without video, so a start asked for a display may not have one.
    func isScreenCaptureActive() async -> Bool
    /// Pauses the recording. True when it is paused, including when it already was.
    func pauseRecording() async -> Bool
    /// Ends the pause. True when the recording runs, including when it was not paused. False when
    /// capture could not be restarted; the recording then stays paused.
    func resumeRecording() async -> Bool
    /// True while a recording is paused. `isRecording()` stays true.
    func isPaused() async -> Bool
    /// The microphone the recording is capturing. Nil when no recording runs.
    func capturedMicrophone() async -> CapturedMicrophone?
    /// Snapshots of the live recording: the current one at once, then one every 50 ms while the
    /// phase is not idle, and one at once on every phase change.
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

/// What the Recording service publishes about a live recording.
enum RecordingEvent: Equatable, Sendable {
    case snapshot(RecordingSnapshot)
}
