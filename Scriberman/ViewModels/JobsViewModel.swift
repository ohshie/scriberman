import AppKit
import Foundation
import Observation
import OSLog
import SwiftData
import UniformTypeIdentifiers

@MainActor
@Observable
final class JobsViewModel {
    private let spliceReservations: SpliceReservations
    enum SessionListItem: Identifiable, Hashable {
        case pending(PendingSession)
        case recording(RecordingSession)
        case imported(ImportedSession)

        /// The kind of session and its UUID. List and Table gather identifiers often, so they are
        /// built without string formatting (WWDC23 "Demystify SwiftUI performance").
        enum ID: Hashable {
            case pending(UUID)
            case recording(UUID)
            case imported(UUID)

            /// "recording:<UUID>" and the like: the session IDs the extension API sends and accepts.
            var stringValue: String {
                switch self {
                case .pending(let uuid): "pending:\(uuid.uuidString)"
                case .recording(let uuid): "recording:\(uuid.uuidString)"
                case .imported(let uuid): "imported:\(uuid.uuidString)"
                }
            }
        }

        var id: ID {
            switch self {
            case .pending(let session):
                return .pending(session.id)
            case .recording(let session):
                return .recording(session.id)
            case .imported(let session):
                return .imported(session.id)
            }
        }

        var createdAt: Date {
            switch self {
            case .pending(let session):
                return session.createdAt
            case .recording(let session):
                return session.createdAt
            case .imported(let session):
                return session.createdAt
            }
        }

        static func == (lhs: SessionListItem, rhs: SessionListItem) -> Bool {
            lhs.id == rhs.id
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
        }
    }

    /// What a search query matched a session on.
    ///
    /// A distinction the results have to keep: only a transcript match has a line to quote, so only
    /// a transcript match carries a snippet.
    enum SessionSearchMatchKind: Hashable {
        case title
        case transcript
    }

    enum SessionDateGroup: CaseIterable, Identifiable, Hashable {
        case today
        case yesterday
        case thisWeek
        case earlier

        var id: String {
            title
        }

        var title: String {
            switch self {
            case .today:
                return "Today"
            case .yesterday:
                return "Yesterday"
            case .thisWeek:
                return "This Week"
            case .earlier:
                return "Earlier"
            }
        }
    }

    struct SessionDateSection: Identifiable, Hashable {
        let group: SessionDateGroup
        let items: [SessionListItem]

        var id: SessionDateGroup { group }
        var title: String { group.title }
    }

    private var activeImports = 0
    private var activeRetranscriptions = 0
    var isImporting: Bool { activeImports > 0 }
    var isRetranscribing: Bool { activeRetranscriptions > 0 }

    private let workspaceService: WorkspaceServiceProtocol
    private let transcriptionService: TranscriptionServiceProtocol
    private let retranscriptionService: RetranscriptionService
    private let audioImportService: AudioImportService
    private let transcriptExportService: TranscriptExportService
    private let markdownRenderer: MarkdownRenderer
    private let savePanelPresenter: @MainActor (_ suggestedName: String) async -> URL?
    private let saveContext: @MainActor (ModelContext) throws -> Void
    /// The sessions' background jobs: a delete cancels a transcription or reprocess and waits for it.
    private let sessionJobs: SessionJobs
    private let logger = Logger(subsystem: "Scriberman", category: "JobsViewModel")

    // Injected post-init by AppState (same pattern as NewSessionViewModel);
    // offline passes fall back to defaults when unset.
    var settingsViewModel: SettingsViewModel?

    private var currentPipelineSettings: LiveTranscriptionPipelineSettings {
        settingsViewModel?.pipelineSettings ?? .defaults
    }

    init(
        workspaceService: WorkspaceServiceProtocol,
        transcriptionService: TranscriptionServiceProtocol,
        retranscriptionService: RetranscriptionService,
        audioImportService: AudioImportService,
        transcriptExportService: TranscriptExportService = TranscriptExportService(),
        markdownRenderer: MarkdownRenderer = MarkdownRenderer(),
        savePanelPresenter: @escaping @MainActor (_ suggestedName: String) async -> URL? = JobsViewModel.defaultSavePanelPresenter(suggestedName:),
        saveContext: @escaping @MainActor (ModelContext) throws -> Void = { try $0.save() },
        sessionJobs: SessionJobs = SessionJobs(),
        spliceReservations: SpliceReservations? = nil
    ) {
        self.spliceReservations = spliceReservations ?? .shared
        self.workspaceService = workspaceService
        self.transcriptionService = transcriptionService
        self.retranscriptionService = retranscriptionService
        self.audioImportService = audioImportService
        self.transcriptExportService = transcriptExportService
        self.markdownRenderer = markdownRenderer
        self.savePanelPresenter = savePanelPresenter
        self.saveContext = saveContext
        self.sessionJobs = sessionJobs
    }

    func refresh() async {
        _ = await workspaceService.currentWorkspace()
    }

    func groupedSections(
        for items: [SessionListItem],
        referenceDate: Date = .now,
        calendar: Calendar = .current
    ) -> [SessionDateSection] {
        // One pass: each session's date is read from the store and placed in a group once.
        var buckets: [SessionDateGroup: [(item: SessionListItem, createdAt: Date)]] = [:]
        for item in items {
            if case .pending = item {
                continue
            }
            let createdAt = item.createdAt
            let group = sessionDateGroup(for: createdAt, referenceDate: referenceDate, calendar: calendar)
            buckets[group, default: []].append((item, createdAt))
        }
        return SessionDateGroup.allCases.compactMap { group in
            guard let entries = buckets[group], !entries.isEmpty else {
                return nil
            }
            return SessionDateSection(
                group: group,
                items: entries.sorted { $0.createdAt > $1.createdAt }.map(\.item)
            )
        }
    }

    /// The list's sections, grouped again only when the items, their dates or the day change. The
    /// list is rebuilt on every selection, and grouping reads every session from the store.
    func sections(for items: [SessionListItem]) -> [SessionDateSection] {
        let now = Date.now
        return sectionsCache.sections(for: items, referenceDate: now, calendar: .current) {
            groupedSections(for: $0, referenceDate: now)
        }
    }

    func shouldDiscardPendingSessionOnSelectionChange(
        pendingSession: PendingSession?,
        newSelection: SessionListItem?,
        isNewSessionIdle: Bool
    ) -> Bool {
        guard pendingSession != nil, let newSelection else {
            return false
        }

        if case .pending = newSelection {
            return false
        }

        return isNewSessionIdle
    }

    func sessionItems(
        recordingSessions: [RecordingSession],
        importedSessions: [ImportedSession],
        preserving selectedItem: SessionListItem?
    ) -> [SessionListItem] {
        var recordingItems = recordingSessions.map(SessionListItem.recording)
        let importedItems = importedSessions.map(SessionListItem.imported)

        // Keep selected recordings visible until SwiftData query refresh catches up.
        if let selectedItem,
           case .recording = selectedItem,
           !recordingItems.contains(where: { $0.id == selectedItem.id }) {
            recordingItems.append(selectedItem)
        }

        let combined = (recordingItems + importedItems).sorted { $0.createdAt > $1.createdAt }
        return SessionFiltering.filter(combined, query: activeSearchQuery, tagIDs: effectiveTagIDs(in: combined))
    }

    /// The selected tags that some recording in `items` carries.
    ///
    /// Only tags some recording actually carries can filter. A tag that lost its last recording
    /// has no chip any more, so leaving it in the selection would filter the list to nothing
    /// with no visible way to undo it. Ignoring it instead makes the selection self-healing.
    ///
    /// Computed over the list after the selection-preserving branch above, so filtering the
    /// selected item out wins over keeping it visible.
    private func effectiveTagIDs(in items: [SessionListItem]) -> Set<UUID> {
        guard !selectedTagIDs.isEmpty else { return [] }
        var present: Set<UUID> = []
        for item in items {
            if case .recording(let session) = item {
                for tag in session.tags { present.insert(tag.id) }
            }
        }
        return selectedTagIDs.intersection(present)
    }

    /// What the search field holds. Empty, or nothing but whitespace, means no search.
    ///
    /// Beside `selectedTagIDs` rather than in a layer of its own: the two narrow the same list and
    /// combine with AND, and keeping them together is what makes that composition visible.
    var searchQuery: String = ""

    /// The query with its surrounding whitespace removed, or `nil` when there is nothing to search
    /// for. Every search path goes through this, so "    " and "" behave identically.
    var activeSearchQuery: String? {
        SessionFiltering.activeQuery(searchQuery)
    }

    /// How an item matched a query, or `nil` when it did not. See `SessionFiltering.matches`.
    static func matches(query: String, item: SessionListItem) -> SessionSearchMatchKind? {
        SessionFiltering.matches(query: query, item: item)
    }

    /// Where the query matched inside each transcript result, keyed by list item id.
    ///
    /// Stage two of the search, and the expensive half: it decodes transcripts. Only sessions that
    /// survived narrowing are in here, and only after the query has settled.
    private(set) var searchMatches: [SessionListItem.ID: SessionSearchMatch] = [:]
    // Filled during body evaluation, so it must not be observed.
    @ObservationIgnored private var sectionsCache = SessionSectionsCache()

    /// How long the query must hold still before transcripts are decoded.
    ///
    /// Narrowing runs per keystroke — it reads a stored string. Locating does not: every keystroke
    /// would decode every surviving transcript again.
    static let searchMatchDebounce: Duration = .milliseconds(200)

    struct SearchTaskKey: Equatable {
        let query: String
        let revision: Int
    }

    /// Reads the same stored text as filtering, without decoding transcripts.
    ///
    /// Evaluated on every list body, so it stays cheap when idle: without a query there are no
    /// matches to refresh and no text is read. With one, the text is hashed as raw bytes, which
    /// skips the Unicode normalization `String` hashing does.
    func searchContentRevision(for items: [SessionListItem]) -> Int {
        guard activeSearchQuery != nil else {
            return 0
        }
        var hasher = Hasher()
        for item in items {
            hasher.combine(item.id)
            switch item {
            case .pending:
                break
            case .recording(let session):
                Self.combineBytes(of: session.searchableText, into: &hasher)
            case .imported(let session):
                Self.combineBytes(of: session.searchableText, into: &hasher)
            }
        }
        return hasher.finalize()
    }

    private static func combineBytes(of text: String?, into hasher: inout Hasher) {
        guard var text else {
            hasher.combine(-1)
            return
        }
        hasher.combine(text.utf8.count)
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    /// Recomputes `searchMatches` for the current query once it settles.
    ///
    /// Cancellable by design: called from a `.task(id:)` that restarts on query or content changes, so an
    /// in-flight debounce is discarded rather than decoding for a query the user has moved past.
    func updateSearchMatches(
        for items: [SessionListItem],
        debounce: Duration = JobsViewModel.searchMatchDebounce
    ) async {
        guard let query = activeSearchQuery else {
            searchMatches = [:]
            return
        }

        try? await Task.sleep(for: debounce)
        guard !Task.isCancelled else { return }

        searchMatches = Self.searchMatches(query: query, items: items)
    }

    /// Decodes the transcript of every item that matched on transcript text, and locates the query
    /// in it. Title-only matches are absent, which is what leaves their rows without a snippet.
    static func searchMatches(query: String, items: [SessionListItem]) -> [SessionListItem.ID: SessionSearchMatch] {
        var located: [SessionListItem.ID: SessionSearchMatch] = [:]
        for item in items where matches(query: query, item: item) == .transcript {
            guard let transcript = displayedTranscript(for: item),
                  let match = SessionSearchSnippetBuilder.match(query: query, in: transcript) else {
                continue
            }
            located[item.id] = match
        }
        return located
    }

    /// The pass a session displays, for the items the list is built from.
    ///
    /// The same `displayedTranscript` the study view opens with — the snippet has to come
    /// from the text the user will see there, or the match would not be found again.
    static func displayedTranscript(for item: SessionListItem) -> Transcript? {
        switch item {
        case .pending:
            return nil
        case .recording(let session):
            return session.displayedTranscript
        case .imported(let session):
            return session.displayedTranscript
        }
    }

    /// What the list says about its own size, given what it holds and what is being shown.
    ///
    /// A filtered list and a short library look identical once the last row has scrolled past, and
    /// the conclusion a user draws from a list shorter than they remember is that recordings are
    /// missing. Narrowed or not, the list states which it is.
    static func listCountText(shown: Int, total: Int) -> String {
        guard shown != total else {
            return "\(total) recording\(total == 1 ? "" : "s")"
        }
        return "\(shown) of \(total) match"
    }

    /// Tags whose chips are lit. Empty means unfiltered.
    ///
    /// Held here alongside the item construction it affects, rather than in a separate filtering
    /// layer, because the list is already composed in memory from `@Query` results — there is no
    /// fetch predicate to push this into.
    var selectedTagIDs: Set<UUID> = []

    func toggleTagFilter(_ tagID: UUID) {
        if selectedTagIDs.contains(tagID) {
            selectedTagIDs.remove(tagID)
        } else {
            selectedTagIDs.insert(tagID)
        }
    }

    func sessionDateGroup(
        for date: Date,
        referenceDate: Date = .now,
        calendar: Calendar = .current
    ) -> SessionDateGroup {
        if calendar.isDate(date, inSameDayAs: referenceDate) {
            return .today
        }

        if let yesterday = calendar.date(byAdding: .day, value: -1, to: referenceDate),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return .yesterday
        }

        if calendar.isDate(date, equalTo: referenceDate, toGranularity: .weekOfYear) {
            return .thisWeek
        }

        return .earlier
    }

    func relativeTimestampText(
        for date: Date,
        referenceDate: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        Self.relativeTimestampText(for: date, referenceDate: referenceDate, calendar: calendar, locale: locale)
    }

    static func relativeTimestampText(
        for date: Date,
        referenceDate: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: referenceDate) {
            let interval = max(0, Int(referenceDate.timeIntervalSince(date).rounded(.down)))

            if interval < 60 {
                return "Now"
            }

            if interval < 3_600 {
                return "\(max(1, interval / 60))m ago"
            }

            return "\(max(1, interval / 3_600))h ago"
        }

        return TimeFormatter.displayMonthDay(date, locale: locale, calendar: calendar)
    }

    func transcribe(session: RecordingSession, context: ModelContext) {
        guard !spliceReservations.isReserved(session) else { return }
        guard case .recorded = session.status else {
            return
        }

        session.status = .transcribing
        session.errorMessage = nil
        try? context.save()

        let sessionID = session.id
        let modelContainer = context.container
        let pipelineSettings = currentPipelineSettings
        let generation = sessionJobs.generation(of: sessionID)

        let task = Task {
            do {
                let workspace = try await workspaceService.requireAuthorizedWorkspace()
                let transcript = try await transcriptionService.transcribe(
                    sessionID: sessionID,
                    modelContainer: modelContainer,
                    workspace: workspace,
                    pipelineSettings: pipelineSettings
                )
                guard sessionJobs.mayWrite(generation) else {
                    logger.notice("Transcript for session \(sessionID, privacy: .public) not saved: the session was deleted.")
                    return
                }
                session.transcript = transcript
                session.status = .done
                session.errorMessage = nil
                try? context.save()
            } catch {
                guard sessionJobs.mayWrite(generation) else {
                    logger.notice("Transcription for session \(sessionID, privacy: .public) stopped: the session was deleted.")
                    return
                }
                logger.error("Transcription failed for session \(session.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                session.status = .error(error.localizedDescription)
                session.errorMessage = error.localizedDescription
                try? context.save()
            }
        }
        sessionJobs.track(task, as: generation)
    }

    func retry(session: RecordingSession, context: ModelContext) {
        guard !spliceReservations.isReserved(session) else { return }
        session.status = .recorded
        session.errorMessage = nil
        try? context.save()
    }

    /// What a deletion did, for the view to report.
    enum DeletionResult: Equatable {
        case busy
        /// The record is gone, and its folder is held or removed.
        case deleted
        /// Saving the store failed. The record and its folder are both where they were.
        case saveFailed(String)
        /// The session folder could not be moved into holding, so nothing was deleted.
        case moveFailed
        /// The record is gone but its folder could not be removed.
        case filesLeft(URL)
    }

    /// Deletes `model` from the store, then removes `folder`.
    ///
    /// A failed save is rolled back, so the record stays and the folder is never touched.
    private func deleteRecord(
        _ model: some PersistentModel,
        folder: URL?,
        context: ModelContext
    ) async -> DeletionResult {
        context.delete(model)
        do {
            try saveContext(context)
        } catch {
            context.rollback()
            logger.error("Deleting a session failed to save: \(error.localizedDescription, privacy: .public)")
            return .saveFailed(error.localizedDescription)
        }
        guard let folder else { return .deleted }
        return await removeSessionFolder(folder) ? .deleted : .filesLeft(folder)
    }

    /// Removes a session's folder, if it is one this application is allowed to remove, and returns
    /// whether it is gone.
    ///
    /// A refusal is not a failure of the delete: the record is already gone. A session whose stored
    /// path is wrong should stop appearing in the list, not become permanent.
    private func removeSessionFolder(_ folder: URL) async -> Bool {
        guard let workspace = await workspaceService.currentWorkspace() else {
            logger.error("Refusing to remove a session folder with no workspace available.")
            return false
        }
        return Self.removeSessionFolder(folder, in: workspace)
    }

    /// Removes `folder` if it is a session folder of `workspace`, and returns whether it is gone.
    nonisolated static func removeSessionFolder(_ folder: URL, in workspace: Workspace) -> Bool {
        let logger = Logger(subsystem: "Scriberman", category: "JobsViewModel")
        guard isRemovableSessionFolder(folder, in: workspace) else {
            logger.error(
                "Refusing to remove a session folder outside the workspace: \(folder.path, privacy: .public)"
            )
            return false
        }
        do {
            try FileManager.default.removeItem(at: folder)
            return true
        } catch CocoaError.fileNoSuchFile {
            // Already gone. Nothing to report.
            return true
        } catch {
            logger.error(
                "Failed to remove session folder \(folder.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    /// Whether `folder` sits strictly inside one of the workspace areas sessions live in.
    ///
    /// This exists because the input is a path from the store and the operation is a recursive
    /// directory delete. A truncated or hand-edited path could resolve its parent to the workspace
    /// root, a home directory, or `/`. Paths are standardised and symlink-resolved first, so `..`
    /// segments and symlinks cannot step outside a prefix that merely matches textually.
    ///
    /// The area roots themselves are excluded: `recordings/` is never a session folder, and
    /// removing it would take every session with it.
    nonisolated static func isRemovableSessionFolder(_ folder: URL, in workspace: Workspace) -> Bool {
        let resolved = folder.standardizedFileURL.resolvingSymlinksInPath()
        return [workspace.recordingsURL, workspace.importsURL].contains { root in
            let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved != resolvedRoot else { return false }
            return resolved.path.hasPrefix(resolvedRoot.path + "/")
        }
    }

    /// Imports `urls`, and returns the files whose session could not be recorded.
    @discardableResult
    func importAudio(urls: [URL], context: ModelContext) async -> [URL] {
        activeImports += 1
        defer { activeImports -= 1 }
        var failedImportURLs: [URL] = []
        let audioURLs = urls.filter { Self.isAudioURL($0) }
        guard !audioURLs.isEmpty else {
            return []
        }

        do {
            let workspace = try await workspaceService.requireAuthorizedWorkspace()
            let modelContainer = context.container
            let pipelineSettings = currentPipelineSettings
            for audioURL in audioURLs {
                do {
                    try await audioImportService.importAudio(
                        from: audioURL,
                        workspace: workspace,
                        modelContainer: modelContainer,
                        pipelineSettings: pipelineSettings
                    )
                } catch {
                    logger.error("Import of \(audioURL.lastPathComponent, privacy: .public) could not be recorded: \(error.localizedDescription, privacy: .public)")
                    failedImportURLs.append(audioURL)
                }
            }
        } catch {
            logger.error("Import skipped because workspace is unavailable: \(error.localizedDescription, privacy: .public)")
        }
        return failedImportURLs
    }

    /// Imports one file and returns the new session's id once the session is saved. Conversion
    /// and transcription go on after it returns; `conversionEnded` is called once conversion has
    /// finished or failed, since conversion reads `url`.
    func importAudioFile(
        at url: URL,
        context: ModelContext,
        conversionEnded: @escaping @Sendable () -> Void
    ) async throws(SingleAudioImportError) -> UUID {
        guard Self.isAudioURL(url) else {
            throw .notAudio
        }
        let workspace: Workspace
        do {
            workspace = try await workspaceService.requireAuthorizedWorkspace()
        } catch {
            logger.error("Import skipped because workspace is unavailable: \(error.localizedDescription, privacy: .public)")
            throw .workspaceUnavailable
        }

        let modelContainer = context.container
        let pipelineSettings = currentPipelineSettings
        let service = audioImportService
        let logger = logger
        activeImports += 1
        let outcome: Result<UUID, SingleAudioImportError> = await withCheckedContinuation { continuation in
            let reply = SingleImportReply(continuation)
            // Not a child task: conversion and transcription carry on after this returns.
            Task {
                defer { self.activeImports -= 1 }
                do {
                    try await service.importAudio(
                        from: url,
                        workspace: workspace,
                        modelContainer: modelContainer,
                        pipelineSettings: pipelineSettings,
                        onRecorded: { reply.send(.success($0)) },
                        onConversionEnded: conversionEnded
                    )
                } catch {
                    logger.error("Import of \(url.lastPathComponent, privacy: .public) could not be recorded: \(error.localizedDescription, privacy: .public)")
                    reply.send(.failure(.notRecorded))
                }
            }
        }
        return try outcome.get()
    }

    func retryImported(session: ImportedSession, context: ModelContext) {
        guard session.mixdownURL != nil else {
            return
        }
        session.status = .transcribing
        session.errorMessage = nil
        try? context.save()

        let sessionID = session.id
        let modelContainer = context.container
        let pipelineSettings = currentPipelineSettings

        activeRetranscriptions += 1
        Task {
            defer { activeRetranscriptions -= 1 }
            do {
                let workspace = try await workspaceService.requireAuthorizedWorkspace()
                await retranscriptionService.retranscribe(
                    sessionID: sessionID,
                    modelContainer: modelContainer,
                    workspace: workspace,
                    pipelineSettings: pipelineSettings
                )
            } catch {
                session.status = .error(error.localizedDescription)
                session.errorMessage = error.localizedDescription
                try? context.save()
            }
        }
    }

    func reprocess(session: any TranscribableSession, context: ModelContext) {
        guard !spliceReservations.isReserved(session) else { return }
        guard session.mixdownURL != nil else {
            session.status = .error("No mixdown available for reprocessing")
            session.errorMessage = "No mixdown available for reprocessing"
            try? context.save()
            return
        }

        session.status = .retranscribing
        session.errorMessage = nil
        try? context.save()

        let sessionID = session.id
        let modelContainer = context.container
        let pipelineSettings = currentPipelineSettings
        let generation = sessionJobs.generation(of: sessionID)

        activeRetranscriptions += 1
        let task = Task {
            defer { activeRetranscriptions -= 1 }
            do {
                let workspace = try await workspaceService.requireAuthorizedWorkspace()
                await retranscriptionService.retranscribe(
                    sessionID: sessionID,
                    modelContainer: modelContainer,
                    workspace: workspace,
                    pipelineSettings: pipelineSettings
                )
            } catch {
                guard sessionJobs.mayWrite(generation) else { return }
                session.status = .error(error.localizedDescription)
                session.errorMessage = error.localizedDescription
                try? context.save()
            }
        }
        // Tracked from the start, so a delete before the retranscription begins cancels it too.
        sessionJobs.track(task, as: generation)
    }

    /// A session's transcript as text, for anything that takes it out of the app.
    ///
    /// One rendering, because two call sites each deciding what a transcript looks like as text is
    /// how copying and exporting came to disagree: the export grew a format and the copy went on
    /// assigning the transcript's plain words, and nothing connected them.
    ///
    /// Returns `nil` when there is no transcript to render, which the caller reports in its own
    /// terms — a thrown error for an export, nothing at all for a copy.
    func renderedTranscript(for session: any TranscribableSession) -> String? {
        guard let transcript = session.displayedTranscript else { return nil }
        return markdownRenderer.renderMarkdown(session: session, transcript: transcript)
    }

    /// What an export did.
    enum ExportOutcome: Equatable {
        case saved
        /// The save panel was closed without choosing a file.
        case cancelled
        /// Nothing was written; the message is the error's description.
        case failed(String)
        /// The session was deleted while the save panel was open. Nothing was written.
        case sessionDeleted
        /// `mayWrite` said no once the save panel closed. Nothing was written.
        case writeRefused
    }

    /// Asks where to save the session's transcript, then writes it there.
    ///
    /// After the save panel closes, the session must still exist and `mayWrite` must agree, or
    /// nothing is written.
    func exportTranscript(
        for session: any TranscribableSession,
        mayWrite: @MainActor () -> Bool = { true }
    ) async -> ExportOutcome {
        guard let markdown = renderedTranscript(for: session) else {
            return .failed(TranscriptExportError.transcriptUnavailable.localizedDescription)
        }

        let suggestedName = markdownRenderer.defaultFileName(for: session.title)
        let generation = sessionJobs.generation(of: session.id)
        let wasInStore = Self.isInStore(session)

        guard let destinationURL = await savePanelPresenter(suggestedName) else {
            return .cancelled
        }
        guard sessionJobs.mayWrite(generation), !wasInStore || Self.isInStore(session) else {
            return .sessionDeleted
        }
        guard mayWrite() else {
            return .writeRefused
        }

        do {
            try transcriptExportService.write(markdown, to: destinationURL)
            return .saved
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Whether the session is saved in a context and not deleted from it.
    private static func isInStore(_ session: any TranscribableSession) -> Bool {
        switch session {
        case let recording as RecordingSession:
            recording.modelContext != nil && !recording.isDeleted
        case let imported as ImportedSession:
            imported.modelContext != nil && !imported.isDeleted
        default:
            true
        }
    }

    /// Deletes an imported session and its folder.
    ///
    /// Unconditionally, where this previously removed the folder only when it happened to be empty
    /// afterwards. Two rules for two session types would be a distinction with nothing behind it,
    /// and the old one was not even conservative — an unexpected file quietly preserved a folder
    /// nobody would look in again.
    @discardableResult
    func deleteImported(session: ImportedSession, context: ModelContext) async -> DeletionResult {
        let folder = session.mixdownURL.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        return await deleteRecord(session, folder: folder, context: context)
    }

    private static func defaultSavePanelPresenter(suggestedName: String) async -> URL? {
        await presentMarkdownSavePanel(title: "Export Transcript", suggestedName: suggestedName)
    }

    private static func isAudioURL(_ url: URL) -> Bool {
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
           contentType.conforms(to: .audio) {
            return true
        }
        return isAudioFileName(url.lastPathComponent)
    }

    /// Whether a file of this name is taken for audio by its extension.
    nonisolated static func isAudioFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else {
            return false
        }
        return type.conforms(to: .audio)
    }
}

/// Passes the first outcome of a single-file import to the waiting caller; later ones are dropped.
private final class SingleImportReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<UUID, SingleAudioImportError>, Never>?

    init(_ continuation: CheckedContinuation<Result<UUID, SingleAudioImportError>, Never>) {
        self.continuation = continuation
    }

    func send(_ outcome: Result<UUID, SingleAudioImportError>) {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: outcome)
    }
}

/// Why a single-file import did not produce a session.
enum SingleAudioImportError: Error, Equatable, Sendable {
    /// The file is not an audio file.
    case notAudio
    /// No authorized workspace to import into.
    case workspaceUnavailable
    /// The new session could not be saved.
    case notRecorded
}

/// The last grouping of the session list, kept until the items, their dates or the day change.
struct SessionSectionsCache {
    private struct Key: Equatable {
        let ids: [JobsViewModel.SessionListItem.ID]
        let dates: [Date]
        let day: Date
    }

    private var key: Key?
    private var cached: [JobsViewModel.SessionDateSection] = []

    @MainActor
    mutating func sections(
        for items: [JobsViewModel.SessionListItem],
        referenceDate: Date,
        calendar: Calendar,
        compute: ([JobsViewModel.SessionListItem]) -> [JobsViewModel.SessionDateSection]
    ) -> [JobsViewModel.SessionDateSection] {
        let key = Key(
            ids: items.map(\.id),
            dates: items.map(\.createdAt),
            day: calendar.startOfDay(for: referenceDate)
        )
        if key == self.key {
            return cached
        }
        cached = compute(items)
        self.key = key
        return cached
    }
}

/// The session list's fetches. They skip the stored transcripts and transformations: the list
/// shows none of them, and sorting rows that carry them made SQLite spill its sort to disk on the
/// main thread. A skipped attribute is still read on access, at the cost of its own fetch
/// (`FetchDescriptor.propertiesToFetch`). Search reads `searchableText`, which is fetched.
enum SessionListFetch {
    static var recordings: FetchDescriptor<RecordingSession> {
        var descriptor = FetchDescriptor<RecordingSession>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.propertiesToFetch = [
            \.id, \.createdAt, \.duration, \.micAudioURL, \.appAudioURL, \.screenVideoURL, \.mixdownURL,
            \.title, \.capturedAppName, \.statusRawValue, \.errorMessage, \.screenCaptureWarning,
            \.appAudioMissing, \.captureInterruptionCount, \.captureWriteFailureCount,
            \.partiallyCoveredSources, \.mixdownAttemptCountValue, \.screenMuxState,
            \.videoStartHostTimeNanos, \.audioAnchorHostTimeNanos, \.screenMuxAttemptCountValue,
            \.audioSyncTimelineMixdownEnabled, \.audioSyncUnifiedCaptureEnabled,
            \.audioSyncCaptureHealthRecoveryEnabled, \.searchableText, \.originalMixdownURL,
            \.originalScreenVideoURL, \.trimEnd, \.spliceGroupID,
        ]
        return descriptor
    }

    static var imported: FetchDescriptor<ImportedSession> {
        var descriptor = FetchDescriptor<ImportedSession>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.propertiesToFetch = [
            \.id, \.createdAt, \.duration, \.mixdownURL, \.title, \.originalFileName, \.originalFormat,
            \.statusRawValue, \.errorMessage, \.searchableText,
        ]
        return descriptor
    }
}
