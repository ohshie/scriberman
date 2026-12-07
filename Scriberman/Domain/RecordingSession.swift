import Foundation
import SwiftData

@Model
final class RecordingSession {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    var duration: TimeInterval
    @Attribute(originalName: "audioURL") var micAudioURL: String
    var appAudioURL: String?
    var screenVideoURL: String?
    @Attribute var mixdownURL: String?
    var title: String
    var capturedAppName: String?
    var statusRawValue: String
    var errorMessage: String?
    var screenCaptureWarning: String?
    /// True when a recording was started with app audio but the app source produced no frames for
    /// its entire duration, so it was finalized as microphone-only. Stored as a flag rather than a
    /// message because the wording belongs to the view.
    var appAudioMissing: Bool?
    /// How many times capture was restarted mid-recording, or `nil` when it was never interrupted.
    ///
    /// A count rather than a flag: a recording interrupted once and one interrupted eleven times
    /// are materially different, and the count costs nothing to store. Stored as data, not a
    /// message — the wording belongs to the view, as with `appAudioMissing`.
    var captureInterruptionCount: Int?
    /// How many audio write failures the recording's capture recorded, or `nil` when there were
    /// none. The audio is intact; the failed intervals are silence of their real duration. Stored
    /// as data, not a message — the wording belongs to the view.
    var captureWriteFailureCount: Int?
    /// Sources that covered materially less of the recording than the recording ran, as source
    /// labels ("mic", "app"), or `nil` when every source covered it. The audio is real and
    /// correctly placed; the uncovered interval is silence. Stored as data, not a message.
    var partiallyCoveredSources: [String]?
    var mixdownAttemptCountValue: Int?
    /// Screen video finalization state, as a `ScreenMuxState` raw value: `pending` from stop
    /// until `screen.mov` is saved, `failed` after a failed attempt, `nil` when done or when the
    /// recording has no video. `screen-tmp.mov` is kept while it is set.
    var screenMuxState: String?
    /// Host time of the first video frame, saved at stop so recovery can retry the mux.
    var videoStartHostTimeNanos: Int64?
    /// Host time the mixdown audio is anchored to, saved at stop so recovery can retry the mux.
    var audioAnchorHostTimeNanos: Int64?
    /// Screen video mux attempts started by recovery.
    var screenMuxAttemptCountValue: Int?
    /// The audio-sync flag values the recording started with, saved when the session is created so
    /// recovery finalizes with them. `nil` on recordings made before the snapshot existed.
    var audioSyncTimelineMixdownEnabled: Bool?
    /// Retained for existing SwiftData stores; capture no longer reads this retired flag.
    var audioSyncUnifiedCaptureEnabled: Bool?
    var audioSyncCaptureHealthRecoveryEnabled: Bool?
    /// Content stored in the session's own row before `RecordingSessionContent` existed. Moved out
    /// at startup by `SessionContentMigration`; read through the accessors below until then.
    @Attribute(originalName: "transcriptData") var inlineTranscriptData: Data?
    @Attribute(originalName: "retranscriptData") var inlineRetranscriptData: Data?
    @Attribute(originalName: "aiTransformationsData") var inlineAiTransformationsData: Data?
    /// The transcript passes and AI transformations. Goes with the session.
    @Relationship(deleteRule: .cascade, inverse: \RecordingSessionContent.session)
    var content: RecordingSessionContent?
    /// Plain text this session can be searched by — the displayed transcript pass, kept current by
    /// the transcript setters. Optional and absent from the initialiser: existing sessions have it
    /// backfilled at startup rather than through a migration.
    var searchableText: String?
    /// Live transcript segments persisted during capture. They belong to this recording and go
    /// with it: the default rule, nullify, left them in the store with no owner.
    @Relationship(deleteRule: .cascade, inverse: \RecordingTranscriptSegment.session)
    var transcriptSegments: [RecordingTranscriptSegment] = []
    /// Tags carried by this recording — one to three, never zero.
    ///
    /// `RecordingTag.recordings` is the declared inverse. It is needed, not decorative: without it
    /// deleting a tag emptied this whole relationship instead of removing the one element.
    /// `TagService` still owns the bounds, which SwiftData cannot express either way.
    @Relationship var tags: [RecordingTag] = []
    var originalMixdownURL: String?
    var originalScreenVideoURL: String?
    @Attribute(originalName: "originalTranscriptData") var inlineOriginalTranscriptData: Data?
    @Attribute(originalName: "originalRetranscriptData") var inlineOriginalRetranscriptData: Data?
    var trimEnd: Double?
    var spliceGroupID: UUID?

    var isTrimmed: Bool { originalMixdownURL != nil }

    /// Whether the recording has stopped and its live transcript is still being saved: stopped,
    /// with live segments persisted and no transcript yet. Lasts about a second after Stop.
    var isSavingLiveTranscript: Bool {
        status == .recorded && displayedTranscript == nil && !transcriptSegments.isEmpty
    }

    /// Whether this recording's capture was interrupted and restarted at least once, so it
    /// contains an interval of silence where capture was dead.
    var wasCaptureInterrupted: Bool { (captureInterruptionCount ?? 0) > 0 }

    /// Whether the recording's capture recorded one or more failed writes.
    var hadCaptureWriteFailures: Bool { (captureWriteFailureCount ?? 0) > 0 }

    /// Whether any captured source stopped producing audio partway through the recording.
    var hasPartiallyCoveredSource: Bool { !(partiallyCoveredSources ?? []).isEmpty }

    /// Whether part of this recording's audio is missing — a source that stopped partway, or writes
    /// that failed. Both leave an interval of silence, so the row reports them as one condition.
    var hasIncompleteCapturedAudio: Bool { hasPartiallyCoveredSource || hadCaptureWriteFailures }

    var status: RecordingStatus {
        get { RecordingStatus(persistedValue: statusRawValue, errorMessage: errorMessage) }
        set {
            statusRawValue = newValue.persistedValue
            switch newValue {
            case .error(let message):
                errorMessage = message
            default:
                errorMessage = nil
            }
        }
    }

    var mixdownAttemptCount: Int {
        get { mixdownAttemptCountValue ?? 0 }
        set { mixdownAttemptCountValue = newValue }
    }

    /// The audio-sync flags this recording started with, or `nil` when none were saved.
    var audioSyncFlags: AudioSyncFlags? {
        get {
            guard let audioSyncTimelineMixdownEnabled,
                  let audioSyncCaptureHealthRecoveryEnabled
            else {
                return nil
            }
            return AudioSyncFlags(
                isTimelineMixdownEnabled: audioSyncTimelineMixdownEnabled,
                isCaptureHealthRecoveryEnabled: audioSyncCaptureHealthRecoveryEnabled
            )
        }
        set {
            audioSyncTimelineMixdownEnabled = newValue?.isTimelineMixdownEnabled
            audioSyncUnifiedCaptureEnabled = nil
            audioSyncCaptureHealthRecoveryEnabled = newValue?.isCaptureHealthRecoveryEnabled
        }
    }

    var screenMuxAttemptCount: Int {
        get { screenMuxAttemptCountValue ?? 0 }
        set { screenMuxAttemptCountValue = newValue }
    }

    /// Whether the screen video could not be produced and `screen-tmp.mov` is still waiting.
    var didScreenVideoFinalizationFail: Bool { screenMuxState == ScreenMuxState.failed.rawValue }

    var transcriptData: Data? {
        get {
            if let content { return content.transcriptData }
            return inlineTranscriptData
        }
        set { writableContent.transcriptData = newValue }
    }

    var retranscriptData: Data? {
        get {
            if let content { return content.retranscriptData }
            return inlineRetranscriptData
        }
        set { writableContent.retranscriptData = newValue }
    }

    var aiTransformationsData: Data? {
        get {
            if let content { return content.aiTransformationsData }
            return inlineAiTransformationsData
        }
        set { writableContent.aiTransformationsData = newValue }
    }

    var originalTranscriptData: Data? {
        get {
            if let content { return content.originalTranscriptData }
            return inlineOriginalTranscriptData
        }
        set { writableContent.originalTranscriptData = newValue }
    }

    var originalRetranscriptData: Data? {
        get {
            if let content { return content.originalRetranscriptData }
            return inlineOriginalRetranscriptData
        }
        set { writableContent.originalRetranscriptData = newValue }
    }

    /// Whether this session's content still sits in its own row, as stored before
    /// `RecordingSessionContent` existed.
    var hasInlineContent: Bool {
        content == nil && (inlineTranscriptData != nil || inlineRetranscriptData != nil || inlineAiTransformationsData != nil || inlineOriginalTranscriptData != nil || inlineOriginalRetranscriptData != nil)
    }

    /// Moves content still stored in this session's row into its `RecordingSessionContent`. Idempotent.
    func moveInlineContent() {
        _ = writableContent
    }

    /// The content row, created on first write with whatever this session's own row still held.
    private var writableContent: RecordingSessionContent {
        if let content { return content }
        let created = RecordingSessionContent(
            transcriptData: inlineTranscriptData,
            retranscriptData: inlineRetranscriptData,
            aiTransformationsData: inlineAiTransformationsData,
            originalTranscriptData: inlineOriginalTranscriptData,
            originalRetranscriptData: inlineOriginalRetranscriptData
        )
        inlineTranscriptData = nil
        inlineRetranscriptData = nil
        inlineAiTransformationsData = nil
        inlineOriginalTranscriptData = nil
        inlineOriginalRetranscriptData = nil
        modelContext?.insert(created)
        content = created
        return created
    }

    var transcript: Transcript? {
        get {
            guard let transcriptData else { return nil }
            return TranscriptDecodeCache.transcript(from: transcriptData)
        }
        set {
            if let newValue {
                transcriptData = try? JSONEncoder().encode(newValue)
            } else {
                transcriptData = nil
            }
            refreshSearchableText()
        }
    }

    var retranscript: Transcript? {
        get {
            guard let retranscriptData else { return nil }
            return TranscriptDecodeCache.transcript(from: retranscriptData)
        }
        set {
            if let newValue {
                retranscriptData = try? JSONEncoder().encode(newValue)
            } else {
                retranscriptData = nil
            }
            refreshSearchableText()
        }
    }

    init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        duration: TimeInterval,
        micAudioURL: String,
        appAudioURL: String? = nil,
        screenVideoURL: String? = nil,
        mixdownURL: String? = nil,
        title: String,
        capturedAppName: String? = nil,
        status: RecordingStatus = .recorded,
        errorMessage: String? = nil,
        mixdownAttemptCount: Int = 0,
        transcriptData: Data? = nil,
        retranscriptData: Data? = nil,
        aiTransformationsData: Data? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.duration = duration
        self.micAudioURL = micAudioURL
        self.appAudioURL = appAudioURL
        self.screenVideoURL = screenVideoURL
        self.mixdownURL = mixdownURL
        self.title = title
        self.capturedAppName = capturedAppName
        self.statusRawValue = status.persistedValue
        self.errorMessage = errorMessage
        self.mixdownAttemptCountValue = mixdownAttemptCount
        if transcriptData != nil || retranscriptData != nil || aiTransformationsData != nil {
            self.content = RecordingSessionContent(
                transcriptData: transcriptData,
                retranscriptData: retranscriptData,
                aiTransformationsData: aiTransformationsData
            )
        }
        if case .error = status {
            self.status = status
        }
        refreshSearchableText()
    }
}

extension RecordingSession: TranscribableSession {}

enum ScreenMuxState: String, Sendable {
    case pending
    case failed
}

extension RecordingSession {
    static func fetch(id: UUID, in context: ModelContext) throws -> RecordingSession? {
        let targetID = id
        var descriptor = FetchDescriptor<RecordingSession>(predicate: #Predicate { $0.id == targetID })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}
