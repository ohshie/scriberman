import Foundation
import SwiftData

/// A recording's transcript passes and AI transformations, kept out of the session's own row.
///
/// The session list fetches and sorts every session on each change to the store. With these blobs
/// in the session row, SQLite carried them through that sort and spilled it to disk; in their own
/// row they are read only when a session's content is.
@Model
final class RecordingSessionContent {
    var transcriptData: Data?
    var retranscriptData: Data?
    var aiTransformationsData: Data?
    var originalTranscriptData: Data?
    var originalRetranscriptData: Data?
    var session: RecordingSession?

    init(
        transcriptData: Data? = nil,
        retranscriptData: Data? = nil,
        aiTransformationsData: Data? = nil,
        originalTranscriptData: Data? = nil,
        originalRetranscriptData: Data? = nil
    ) {
        self.transcriptData = transcriptData
        self.retranscriptData = retranscriptData
        self.aiTransformationsData = aiTransformationsData
        self.originalTranscriptData = originalTranscriptData
        self.originalRetranscriptData = originalRetranscriptData
    }
}

/// An import's transcript passes and AI transformations, kept out of the session's own row for the
/// reason `RecordingSessionContent` gives.
@Model
final class ImportedSessionContent {
    var transcriptData: Data?
    var retranscriptData: Data?
    var aiTransformationsData: Data?
    var session: ImportedSession?

    init(
        transcriptData: Data? = nil,
        retranscriptData: Data? = nil,
        aiTransformationsData: Data? = nil
    ) {
        self.transcriptData = transcriptData
        self.retranscriptData = retranscriptData
        self.aiTransformationsData = aiTransformationsData
    }
}
