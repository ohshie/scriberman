import Foundation
import OSLog
import SwiftData

/// Moves transcript passes and AI transformations stored in session rows before
/// `RecordingSessionContent` and `ImportedSessionContent` existed into those models.
///
/// Runs at startup ahead of the search text backfill. Idempotent: a session already moved, and a
/// session with nothing stored, are left alone, so after the first launch it only fetches.
enum SessionContentMigration {
    struct Result: Equatable {
        var recordingsMoved: Int
        var importsMoved: Int
    }

    private static let logger = Logger(subsystem: "Scriberman", category: "SessionContentMigration")

    @discardableResult
    static func moveInlineContent(in context: ModelContext) throws -> Result {
        let started = Date()
        var result = Result(recordingsMoved: 0, importsMoved: 0)
        for session in try context.fetch(FetchDescriptor<RecordingSession>()) where session.hasInlineContent {
            session.moveInlineContent()
            result.recordingsMoved += 1
        }
        for session in try context.fetch(FetchDescriptor<ImportedSession>()) where session.hasInlineContent {
            session.moveInlineContent()
            result.importsMoved += 1
        }
        guard result.recordingsMoved + result.importsMoved > 0 else { return result }
        try context.save()
        logger.notice(
            """
            Moved content of \(result.recordingsMoved, privacy: .public) recording(s) and \
            \(result.importsMoved, privacy: .public) import(s) in \
            \(Int(Date().timeIntervalSince(started) * 1000), privacy: .public) ms.
            """
        )
        return result
    }
}
