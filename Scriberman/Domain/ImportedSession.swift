import Foundation
import SwiftData

@Model
final class ImportedSession {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    var duration: TimeInterval
    @Attribute var mixdownURL: String?
    var title: String
    var originalFileName: String
    var originalFormat: String
    var statusRawValue: String
    var errorMessage: String?
    /// Content stored in the session's own row before `ImportedSessionContent` existed. Moved out
    /// at startup by `SessionContentMigration`; read through the accessors below until then.
    @Attribute(originalName: "transcriptData") var inlineTranscriptData: Data?
    @Attribute(originalName: "retranscriptData") var inlineRetranscriptData: Data?
    @Attribute(originalName: "aiTransformationsData") var inlineAiTransformationsData: Data?
    /// The transcript passes and AI transformations. Goes with the session.
    @Relationship(deleteRule: .cascade, inverse: \ImportedSessionContent.session)
    var content: ImportedSessionContent?
    /// Plain text this session can be searched by — the displayed transcript pass, kept current by
    /// the transcript setters. Optional and absent from the initialiser: existing sessions have it
    /// backfilled at startup rather than through a migration.
    var searchableText: String?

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

    /// Whether this session's content still sits in its own row, as stored before
    /// `ImportedSessionContent` existed.
    var hasInlineContent: Bool {
        content == nil && (inlineTranscriptData != nil || inlineRetranscriptData != nil || inlineAiTransformationsData != nil)
    }

    /// Moves content still stored in this session's row into its `ImportedSessionContent`. Idempotent.
    func moveInlineContent() {
        _ = writableContent
    }

    /// The content row, created on first write with whatever this session's own row still held.
    private var writableContent: ImportedSessionContent {
        if let content { return content }
        let created = ImportedSessionContent(
            transcriptData: inlineTranscriptData,
            retranscriptData: inlineRetranscriptData,
            aiTransformationsData: inlineAiTransformationsData
        )
        inlineTranscriptData = nil
        inlineRetranscriptData = nil
        inlineAiTransformationsData = nil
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
        mixdownURL: String? = nil,
        title: String,
        originalFileName: String,
        originalFormat: String,
        status: RecordingStatus = .converting,
        errorMessage: String? = nil,
        transcriptData: Data? = nil,
        retranscriptData: Data? = nil,
        aiTransformationsData: Data? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.duration = duration
        self.mixdownURL = mixdownURL
        self.title = title
        self.originalFileName = originalFileName
        self.originalFormat = originalFormat
        self.statusRawValue = status.persistedValue
        self.errorMessage = errorMessage
        if transcriptData != nil || retranscriptData != nil || aiTransformationsData != nil {
            self.content = ImportedSessionContent(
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

extension ImportedSession: TranscribableSession {}

extension ImportedSession {
    static func fetch(id: UUID, in context: ModelContext) throws -> ImportedSession? {
        let targetID = id
        var descriptor = FetchDescriptor<ImportedSession>(predicate: #Predicate { $0.id == targetID })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}
