import AppKit
import Combine
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct AppShellView: View {
    @Environment(AppState.self) private var appState
    @Environment(AIProviderService.self) private var aiProviderService
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var playbackDock
    @State private var spliceEditor: SpliceEditorViewModel?
    @State private var spliceCutPointCache = SpliceCutPointCache()
    @State private var spliceError: Error?
    @State private var isRestoringOriginal = false
    @State private var restoreFailedMemberCount: Int?
    private var isApplyingSessionEdit: Bool { isRestoringOriginal || spliceEditor?.isApplying == true }
    @Query(SessionListFetch.recordings) private var recordingSessions: [RecordingSession]
    @Query(SessionListFetch.imported) private var importedSessions: [ImportedSession]
    @State private var selectedSession: JobsViewModel.SessionListItem?
    /// The detail column's navigation: the session, or a transformation pushed on it.
    @State private var detailNavigation = DetailNavigation()
    /// The transformation the pushed view shows; its history picker changes it.
    @State private var selectedTransformationID: UUID?
    @State private var studyActionErrorMessage: String?
    /// A store or disk failure from deleting, importing, stopping or renaming, waiting to be shown.
    @State private var storeFailureAlert: StoreFailureAlert?
    @State private var audioPlayerViewModel = AudioPlayerViewModel()
    @State private var transcriptAutoScrollEnabled = true
    /// The selected session's transcript shows as Markdown text.
    @State private var isRawMarkdownShown = false
    /// Bumped to ask the sidebar's search field for focus. The window owns the find shortcut, so
    /// there is one place that decides what ⌘F means at any moment.
    @State private var searchFocusRequest = 0
    /// Bumped to ask the detail view to open its find bar.
    @State private var transcriptFindRequest = 0
    @State private var textEditingObserver = TextEditingObserver()
    @FocusState private var isSessionListFocused: Bool
    /// The unfinished imported session the delete confirmation is asking about. A recording or a
    /// settled imported session is deleted without asking, because Undo brings it back.
    @State private var sessionPendingDeletion: JobsViewModel.SessionListItem?
    /// Keeps this window told when a session starts leaving the store, from any window.
    @State private var removalObservation: SessionDeletionCoordinator.RemovalObservation?
    /// A Session menu command waiting for the session's detail view to carry it out.
    @State private var detailCommandRequest: DetailCommandRequest?
    @State private var toolbarLink = SessionToolbarLink()
    @Environment(\.openSettings) private var openSettings
    /// This window's Pending deletions view: the held sessions and whether the view is open.
    @State private var pendingDeletions: PendingDeletionsViewModel

    init(sessionDeletion: SessionDeletionCoordinator) {
        _pendingDeletions = State(initialValue: PendingDeletionsViewModel(coordinator: sessionDeletion))
    }

    /// The recordings in the store, less any being deleted: a delete waits for the session's jobs
    /// to stop before its record goes, and the session leaves the list at once.
    private var listedRecordingSessions: [RecordingSession] {
        recordingSessions.filter { !appState.sessionDeletion.isRemoving($0.id) }
    }

    private var shellLayout: some View {
        NavigationSplitView {
            JobsView(
                viewModel: appState.jobsViewModel,
                items: appState.jobsViewModel.sessionItems(
                    recordingSessions: listedRecordingSessions,
                    importedSessions: importedSessions,
                    preserving: selectedSession
                ),
                pendingSession: appState.pendingSession,
                totalSessionCount: listedRecordingSessions.count + importedSessions.count,
                isNewSessionIdle: !appState.captureCoordinator.hasRecording,
                selection: $selectedSession,
                onDiscardPendingSession: { appState.discardPendingSession() },
                searchFocusRequest: searchFocusRequest,
                onSearchEscape: { isSessionListFocused = true },
                onOpenSearchResult: { item in openSearchResult(item) },
                onDeleteSelection: commandAvailability.isEnabled(.delete) ? { requestDeletion() } : nil,
                hasPendingDeletions: pendingDeletions.isEntryEnabled,
                onShowPendingDeletions: { showPendingDeletions() }
            )
            .disabled(isApplyingSessionEdit)
            .focused($isSessionListFocused)
            .navigationSplitViewColumnWidth(min: 380, ideal: 460)
        } detail: {
            if let selectedSession {
                NavigationStack(path: $detailNavigation.path) {
                    detailView(for: selectedSession)
                        .toolbar {
                            sessionToolbar(for: selectedSession)
                        }
                        .navigationDestination(for: DetailNavigation.Destination.self) { destination in
                            transformationView(for: destination)
                        }
                }
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    if let spliceEditor, case .recording(let session) = selectedSession,
                       let audioPath = session.mixdownURL {
                        SpliceEditorView(
                            editor: spliceEditor, player: audioPlayerViewModel,
                            transcript: session.displayedTranscript, audioURL: URL(fileURLWithPath: audioPath),
                            onCancel: closeSpliceEditor, onApply: applySplice
                        )
                        .matchedGeometryEffect(id: "playback", in: playbackDock)
                    } else {
                        AudioPlayerBar(
                            viewModel: audioPlayerViewModel,
                            sessionHasAudio: audioURL(for: selectedSession) != nil || selectedSessionHasMixdownNil(selectedSession),
                            mixdownURL: mixdownURLString(for: selectedSession),
                            onResumeScroll: transcriptAutoScrollEnabled ? nil : {
                                transcriptAutoScrollEnabled = true
                            }
                        )
                        .matchedGeometryEffect(id: "playback", in: playbackDock)
                    }
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: spliceEditor != nil)
                .navigationSplitViewColumnWidth(min: 560, ideal: 860)
            } else if pendingDeletions.isOpen {
                PendingDeletionsView(
                    viewModel: pendingDeletions,
                    onRevert: { row in revert(row) },
                    onRemoveNow: { row in removeNow(row) }
                )
                .navigationSplitViewColumnWidth(min: 560, ideal: 860)
            } else {
                ContentUnavailableView(
                    "Select a Session",
                    systemImage: "text.bubble",
                    description: Text("Choose a session from the list to see its transcript and details.")
                ).navigationSplitViewColumnWidth(min: 560, ideal: 860)
            }
        }
        .navigationSplitViewStyle(.prominentDetail)
        // Sets the window's title, which Mission Control, the Window menu and the window switcher
        // show. Removing the toolbar's title item below hides it from the toolbar only, so the editable
        // header title stays the one visible title.
        .navigationTitle(Self.windowTitle(for: selectedSession))
        .toolbar {
            jobsToolbar
        }
        .toolbar(removing: .title)
        .toolbar(removing: .search)
        .frame(minHeight: 580)
    }

    private var presentedShell: some View {
        shellLayout
        .alert("Study Action Failed", isPresented: Binding(
            get: { studyActionErrorMessage != nil },
            set: { isPresented in
                if isPresented == false {
                    studyActionErrorMessage = nil
                }
            }
        )) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(studyActionErrorMessage ?? "Unknown error.")
        }
        .alert(
            "Delete “\(sessionPendingDeletion.map(Self.title(of:)) ?? "")”?",
            isPresented: Binding(
                get: { sessionPendingDeletion != nil },
                set: { if !$0 { sessionPendingDeletion = nil } }
            ),
            presenting: sessionPendingDeletion
        ) { item in
            Button("Delete", role: .destructive) {
                delete(item)
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("This permanently deletes the session and its files.")
        }
        .alert(
            storeFailureAlert?.title ?? "",
            isPresented: Binding(
                get: { storeFailureAlert != nil },
                set: { if !$0 { dismissStoreFailureAlert() } }
            ),
            presenting: storeFailureAlert
        ) { _ in
            Button("OK", role: .cancel) { }
        } message: { alert in
            Text(alert.message)
        }
        .onChange(of: appState.newSessionViewModel.unsavedTranscriptSegmentCount) { _, count in
            if count > 0 {
                storeFailureAlert = .transcriptNotSaved(count)
            }
        }
        .alert("Couldn't Splice", isPresented: Binding(
            get: { spliceError != nil }, set: { if !$0 { spliceError = nil } }
        )) {
            Button("OK", role: .cancel) { spliceError = nil }
        } message: {
            Text(spliceError.map(SpliceCopy.errorMessage) ?? "")
        }
        .alert("Restored with Problems", isPresented: Binding(
            get: { restoreFailedMemberCount != nil }, set: { if !$0 { restoreFailedMemberCount = nil } }
        )) {
            Button("OK", role: .cancel) { restoreFailedMemberCount = nil }
        } message: {
            Text(SpliceCopy.restorePartialMessage(restoreFailedMemberCount ?? 0))
        }
        .background {
            if let spliceEditor {
                SpliceKeyboardHandler(
                    isEditingText: textEditingObserver.isEditingText, isApplying: spliceEditor.isApplying,
                    onCut: { spliceEditor.addCut(near: audioPlayerViewModel.currentTime) },
                    onCancel: closeSpliceEditor
                )
            }
        }
        .focusedSceneValue(\.mainWindow, commandContext)
        .background {
            WindowReader { window in
                textEditingObserver.observe(window)
            }
        }
    }

    var body: some View {
        let _ = RenderDiagnostics.body("AppShellView")
        presentedShell
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else {
                return
            }

            Task {
                await appState.refreshPermissionsOnActivation()
            }
            Task {
                await appState.calendarSuggestions.refresh()
            }
        }

        .onChange(of: selectedSession) { oldValue, newValue in
            // Selecting a session closes Pending deletions.
            if newValue != nil {
                pendingDeletions.close()
            }
            RenderDiagnostics.milestone("shell.selectionChanged")
            guard oldValue?.id != newValue?.id else {
                return
            }
            closeSpliceEditor()

            transcriptAutoScrollEnabled = true
            audioPlayerViewModel.stop()
            if let url = audioURL(for: newValue) {
                audioPlayerViewModel.load(url: url)
            } else {
                audioPlayerViewModel.clear()
            }

            selectedTransformationID = nil
            detailCommandRequest = nil
            toolbarLink.isSpeakerListShown = false
            isRawMarkdownShown = false
            detailNavigation.selectionChanged(to: newValue?.id.stringValue)
        }
        .onChange(of: appState.workspace) { closeSpliceEditor() }
        .onChange(of: detailNavigation.isSessionShown) { if !detailNavigation.isSessionShown { closeSpliceEditor() } }
        // A request from outside any window is shown by the key main window. Each of these is a
        // moment the request may have become showable: it arrived, this window became key, or the
        // session it names reached this window's query.
        .onAppear { showRequestedSession() }
        .onAppear { observeRemovals() }
        .task(id: PendingDeletionsRefreshKey(
            revision: appState.sessionDeletion.holdingChanges.revision,
            workspace: appState.workspace
        )) {
            await pendingDeletions.refresh()
        }
        .onChange(of: appState.sessionRequest) { showRequestedSession() }
        .onChange(of: controlActiveState) { showRequestedSession() }
        .onChange(of: recordingSessions.map(\.id)) { showRequestedSession() }
        .onChange(of: appState.pendingSession?.id) { showRequestedSession() }
    }

    private func showRequestedSession() {
        guard !isApplyingSessionEdit else { return }
        guard controlActiveState == .key else {
            return
        }

        let request = appState.consumeSessionRequest { request in
            sessionItem(for: request) != nil
        }
        if let request, let item = sessionItem(for: request) {
            selectedSession = item
        }
    }

    /// The selected session's title, or "Sessions" when nothing is selected or a new session is
    /// being set up. Reading the title here makes the window follow a rename.
    static func windowTitle(for item: JobsViewModel.SessionListItem?) -> String {
        let trimmed = (item.map(title(of:)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Sessions" : trimmed
    }

    private static func title(of item: JobsViewModel.SessionListItem) -> String {
        switch item {
        case .recording(let session):
            session.title
        case .imported(let session):
            session.title
        case .pending:
            ""
        }
    }

    private func sessionItem(for request: AppState.SessionRequest) -> JobsViewModel.SessionListItem? {
        Self.sessionItem(
            for: request,
            pendingSession: appState.pendingSession,
            recordingSessions: recordingSessions,
            importedSessions: importedSessions
        )
    }

    /// The list item a session request selects, or nil when that session is not in the list yet.
    static func sessionItem(
        for request: AppState.SessionRequest,
        pendingSession: PendingSession?,
        recordingSessions: [RecordingSession],
        importedSessions: [ImportedSession]
    ) -> JobsViewModel.SessionListItem? {
        switch request {
        case .pending:
            return pendingSession.map { .pending($0) }
        case .recording(let sessionID):
            return recordingSessions.first { $0.id == sessionID }.map { .recording($0) }
        case .imported(let sessionID):
            return importedSessions.first { $0.id == sessionID }.map { .imported($0) }
        }
    }

    @ViewBuilder
    private func detailView(for item: JobsViewModel.SessionListItem) -> some View {
        switch item {
        case .pending(let pendingItem):
            if let pendingSession = appState.pendingSession, pendingSession.id == pendingItem.id {
                NewSessionPanelView(
                    viewModel: appState.newSessionViewModel,
                    coordinator: appState.captureCoordinator,
                    pendingSession: Binding(
                        get: { appState.pendingSession ?? pendingSession },
                        set: { appState.pendingSession = $0 }
                    ),
                    onRecordingStarted: { session in
                        appState.discardPendingSession()
                        selectedSession = .recording(session)
                    },
                    onImportFile: {
                        presentImportPanel()
                    }
                )
            } else {
                ContentUnavailableView(
                    "No Pending Session",
                    systemImage: "plus.circle",
                    description: Text("Create a new session from the + button.")
                )
            }
        case .recording(let session):
            if session.status == .recording {
                ActiveRecordingDetailView(
                    session: session,
                    viewModel: appState.newSessionViewModel,
                    coordinator: appState.captureCoordinator,
                    modelContext: modelContext,
                    onTitleNotSaved: { storeFailureAlert = .titleNotSaved }
                )
                .id(session.id)
            } else {
                sessionDetailView(for: session, onRestoreOriginal: {
                    try await restoreOriginal(of: session)
                })
            }

        case .imported(let session):
            sessionDetailView(for: session, onRestoreOriginal: nil)
        }
    }

    /// The live transcript of a recording that stopped and is still saving its end, so the
    /// detail shows what was said at once and gains the last words when the save lands. Nil for
    /// every other session.
    static func endingTranscript(of session: any TranscribableSession) -> Transcript? {
        guard let recording = session as? RecordingSession,
              recording.isSavingLiveTranscript else { return nil }
        return NewSessionViewModel.liveTranscript(from: recording.transcriptSegments)
    }

    private func sessionDetailView(
        for session: any TranscribableSession,
        onRestoreOriginal: (() async throws -> Void)?
    ) -> some View {
        TranscriptDetailView(
            session: session,
            aiProviderService: aiProviderService,
            audioPlayerViewModel: audioPlayerViewModel,
            autoScrollEnabled: $transcriptAutoScrollEnabled,
            transcript: session.displayedTranscript ?? Self.endingTranscript(of: session),
            store: appState.backgroundServices.speakerEmbeddingStore,
            aiTransformationRunner: appState.aiTransformationRunner,
            searchSeed: detailNavigation.searchSeed,
            findRequest: transcriptFindRequest,
            isRawMarkdownShown: isRawMarkdownShown,
            onCopy: {
                copyTranscript(for: session)
            },
            onRestoreOriginal: commandAvailability.isEnabled(.restoreOriginal) ? onRestoreOriginal : nil,
            onOpenTransformation: { transformationID in
                guard !isApplyingSessionEdit else { return }
                selectedTransformationID = transformationID
                detailNavigation.openTransformation(transformationID)
            },
            onTitleNotSaved: { storeFailureAlert = .titleNotSaved },
            commandRequest: $detailCommandRequest,
            spliceEditor: spliceEditor,
            toolbarLink: toolbarLink
        )
        .id(session.id)
    }

    @ViewBuilder
    private func transformationView(for destination: DetailNavigation.Destination) -> some View {
        if let session = selectedTranscribableSession {
            switch destination {
            case .transformation:
                AITransformationDetailView(
                    session: session,
                    aiProviderService: aiProviderService,
                    aiTransformationRunner: appState.aiTransformationRunner,
                    selectedTransformationID: $selectedTransformationID
                )
                .toolbar {
                    AITransformationDetailView.toolbarActions(
                        onCopy: {
                            copyTransformation(for: session)
                        },
                        onExport: {
                            exportTransformation(for: session)
                        }
                    )
                }
            }
        }
    }

    @Environment(\.modelContext) private var modelContext

    /// Deletes the selected session, or asks the delete confirmation about the selected imported
    /// session when it is unfinished, because that delete is permanent.
    private func requestDeletion() {
        guard commandAvailability.isEnabled(.delete), let selectedSession else { return }
        switch selectedSession {
        case .recording:
            delete(selectedSession)
        case .imported(let session) where SessionDeletionCoordinator.canHold(session):
            delete(selectedSession)
        case .imported, .pending:
            sessionPendingDeletion = selectedSession
        }
    }

    /// Deletes a session: a recording or a settled imported session into holding, with undo; an
    /// unfinished imported session for good.
    private func delete(_ item: JobsViewModel.SessionListItem) {
        if selectedSession?.id == item.id {
            selectedSession = nil
        }
        Task {
            let result: JobsViewModel.DeletionResult
            switch item {
            case .recording(let session):
                result = await appState.sessionDeletion.delete(session, context: modelContext, undoManager: undoManager)
            case .imported(let session) where SessionDeletionCoordinator.canHold(session):
                result = await appState.sessionDeletion.delete(session, context: modelContext, undoManager: undoManager)
            case .imported(let session):
                result = await appState.sessionDeletion.deleteAfterConfirmation(
                    session,
                    context: modelContext,
                    undoManager: undoManager
                )
            case .pending:
                return
            }
            handleDeletion(result, of: item)
        }
    }

    /// Reports a deletion. A failed save or move leaves the session in place, so its row is selected
    /// again.
    private func handleDeletion(_ result: JobsViewModel.DeletionResult, of item: JobsViewModel.SessionListItem?) {
        switch result {
        case .deleted:
            break
        case .busy:
            selectedSession = item
            storeFailureAlert = .deletionFailed(SpliceCopy.errorMessage(SpliceError.busy))
        case .saveFailed(let reason):
            selectedSession = item
            storeFailureAlert = .deletionFailed(reason)
        case .moveFailed:
            selectedSession = item
            storeFailureAlert = .folderNotMoved
        case .filesLeft(let folder):
            storeFailureAlert = .filesLeft(folder.path)
        }
    }

    /// Drops the selection, and with it playback, when the selected session starts leaving the
    /// store — deleted or redone from this window or another.
    private func observeRemovals() {
        guard removalObservation == nil else { return }
        removalObservation = appState.sessionDeletion.observeRemovals { sessionID in
            let selectedID: UUID?
            switch selectedSession {
            case .recording(let session): selectedID = session.id
            case .imported(let session): selectedID = session.id
            case .pending, .none: selectedID = nil
            }
            guard selectedID == sessionID else { return }
            audioPlayerViewModel.stop()
            selectedSession = nil
        }
    }

    /// Opens Pending deletions in the detail area. The list has no selection while it is open.
    private func showPendingDeletions() {
        selectedSession = nil
        pendingDeletions.open()
    }

    /// Restores a held session and selects it, which closes Pending deletions.
    private func revert(_ row: PendingDeletionsViewModel.Row) {
        Task {
            guard let sessionID = await pendingDeletions.revert(row, context: modelContext) else { return }
            selectedSession = storedSessionItem(id: sessionID)
        }
    }

    /// Removes a held session for good, once the user has confirmed.
    private func removeNow(_ row: PendingDeletionsViewModel.Row) {
        Task {
            switch await pendingDeletions.removeNow(row, context: modelContext) {
            case .folderLeft(let folder): storeFailureAlert = .filesLeft(folder.path)
            case .busy: storeFailureAlert = .deletionFailed(SpliceCopy.errorMessage(SpliceError.busy))
            case .removed, .notHeld: break
            }
        }
    }

    private func storedSessionItem(id: UUID) -> JobsViewModel.SessionListItem? {
        if let session = try? RecordingSession.fetch(id: id, in: modelContext) {
            return .recording(session)
        }
        if let session = try? ImportedSession.fetch(id: id, in: modelContext) {
            return .imported(session)
        }
        return nil
    }

    private func dismissStoreFailureAlert() {
        if case .transcriptNotSaved = storeFailureAlert {
            appState.newSessionViewModel.unsavedTranscriptSegmentCount = 0
        }
        storeFailureAlert = nil
    }

    private func restoreOriginal(of session: RecordingSession) async throws {
        guard !isApplyingSessionEdit, !selectedGroupHasRunningTransformation else { throw SpliceError.busy }
        guard let workspace = appState.workspace, isSelectionInActiveWorkspace else { throw SpliceError.inactiveWorkspace }
        isRestoringOriginal = true
        defer {
            isRestoringOriginal = false
            showRequestedSession()
        }
        audioPlayerViewModel.stop()
        let result = try await SpliceService().restore(
            session: session, workspace: workspace, context: modelContext, coordinator: appState.sessionDeletion
        )
        if !result.failedSessionIDs.isEmpty { restoreFailedMemberCount = result.failedSessionIDs.count }
        audioPlayerViewModel.reload()
    }

    private func audioURL(for item: JobsViewModel.SessionListItem?) -> URL? {
        guard let item else {
            return nil
        }

        switch item {
        case .pending:
            return nil
        case .recording(let session):
            guard let mixdownURL = session.mixdownURL, mixdownURL.isEmpty == false else {
                return nil
            }
            return URL(fileURLWithPath: mixdownURL)
        case .imported(let session):
            guard let mixdownURL = session.mixdownURL, mixdownURL.isEmpty == false else {
                return nil
            }
            return URL(fileURLWithPath: mixdownURL)
        }
    }

    private func mixdownURLString(for item: JobsViewModel.SessionListItem?) -> String? {
        switch item {
        case .recording(let session):
            return session.mixdownURL
        case .imported(let session):
            return session.mixdownURL
        case .pending, .none:
            return nil
        }
    }

    private func selectedSessionHasMixdownNil(_ item: JobsViewModel.SessionListItem?) -> Bool {
        switch item {
        case .recording(let session):
            return session.mixdownURL == nil && session.status != .done
        case .imported(let session):
            return session.mixdownURL == nil && session.status != .done
        case .pending, .none:
            return false
        }
    }

    private func presentImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Audio"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.audio]

        Task {
            guard await runAttachedToWindow(panel) == .OK else {
                return
            }
            let failed = await appState.jobsViewModel.importAudio(urls: panel.urls, context: modelContext)
            appState.discardPendingSession()
            if !failed.isEmpty {
                storeFailureAlert = .importFailed(failed.map(\.lastPathComponent))
            }
        }
    }

    /// The New Session (+) button is redundant while the New Session panel or an
    /// in-progress recording is on screen, so it is hidden in those contexts.
    private var hideNewSessionButton: Bool {
        guard let selectedSession else { return false }
        switch selectedSession {
        case .pending:
            return true
        case .recording(let session):
            return session.status == .recording
        case .imported:
            return false
        }
    }

    @ToolbarContentBuilder
    private var jobsToolbar: some ToolbarContent {
        if !hideNewSessionButton {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    startNewSession()
                } label: {
                    Label("New Session", systemImage: "plus")
                }
                .help("New Session")
                .disabled(isApplyingSessionEdit)
            }
        }
    }

    /// The shown session's actions, grouped by what each acts on, apart from New Session. Reprocess
    /// and Restore Original are in the Session menu as well.
    ///
    /// Declared once for the window: the detail view is rebuilt for each session, and a toolbar
    /// declared there was torn down and rebuilt with it. Items that do not apply are left out, so
    /// the toolbar changes only between kinds of session. Hiding them with `hidden(_:)` instead made
    /// each later switch slower than the last.
    @ToolbarContentBuilder
    private func sessionToolbar(for item: JobsViewModel.SessionListItem) -> some ToolbarContent {
        let visibility = SessionToolbarVisibility(kind: sessionToolbarKind(for: item))
        let detail = toolbarLink.detail
        let hasTranscript = detail?.shownTranscript != nil
        let recording: RecordingSession? = if case .recording(let session) = item { session } else { nil }

        if visibility.showsSessionItems {
            ToolbarSpacer(.fixed, placement: .primaryAction)

            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if let session = selectedTranscribableSession { copyTranscript(for: session) }
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .help("Copy")
                .disabled(!hasTranscript)

                Button {
                    if let session = selectedTranscribableSession { exportTranscript(for: session) }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export")
                .disabled(!hasTranscript)

                Button {
                    transcriptFindRequest += 1
                } label: {
                    Label("Find", systemImage: "magnifyingglass")
                }
                .help("Find")
                .disabled(!hasTranscript)

                Button {
                    detail?.loadProfiles()
                    toolbarLink.isSpeakerListShown.toggle()
                } label: {
                    Label("Speakers", systemImage: "person.2")
                }
                .help("Speakers")
                .accessibilityLabel("Speakers")
                .disabled(!hasTranscript || spliceEditor != nil || isRestoringOriginal)
                .popover(isPresented: $toolbarLink.isSpeakerListShown, arrowEdge: .bottom) {
                    if let detail, let transcript = detail.shownTranscript {
                        SessionSpeakerListView(
                            transcript: transcript,
                            profiles: detail.profiles,
                            onRename: { id, name in detail.renameSpeaker(id: id, to: name, undoManager: undoManager) },
                            onMerge: { id, targetID in detail.mergeSpeaker(id, into: targetID, undoManager: undoManager) },
                            onReset: { id in detail.resetSpeaker(id, undoManager: undoManager) }
                        )
                    }
                }
            }

            ToolbarSpacer(.fixed, placement: .primaryAction)

            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if let detail {
                        if detail.prompts.isEmpty {
                            Button("Open AI Settings") {
                                appState.requestedSettingsTab = .ai
                                openSettings()
                            }
                        } else {
                            if detail.shouldWarnAboutTranscriptLength {
                                Section {
                                    Label("Long transcript — the model may hit context limits", systemImage: "exclamationmark.triangle")
                                }
                            }
                            ForEach(detail.prompts) { prompt in
                                Button(prompt.name) {
                                    detail.selectedPromptID = prompt.id
                                    Task {
                                        await detail.runTransformation()
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Label("Transform", systemImage: "sparkles")
                }
                .help("Transform")
                .disabled(
                    detail == nil || isRestoringOriginal || detail?.isAIEnabled == false
                        || detail?.isRunningTransformation == true || detail?.finalTranscriptText.isEmpty != false
                )
            }

            if visibility.showsRecordingItems {
                ToolbarSpacer(.fixed, placement: .primaryAction)

                if visibility.showsRestoreOriginal {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            requestFromDetail(.restoreOriginal)
                        } label: {
                            Label("Restore Original", systemImage: "arrow.uturn.backward")
                        }
                        .help("Restore Original")
                        .accessibilityLabel("Restore original")
                        .disabled(!commandAvailability.isEnabled(.restoreOriginal) || isRestoringOriginal)
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Toggle(isOn: Binding(get: { spliceEditor != nil }, set: { _ in toggleSpliceEditor() })) {
                        Label("Splice", systemImage: "scissors")
                    }
                    .toggleStyle(.button)
                    .help("Splice into parts")
                    .accessibilityLabel("Splice")
                    .disabled(!commandAvailability.isEnabled(.splice) || spliceEditor?.isApplying == true)
                }

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if let recording {
                            TagAssignmentMenuContent(session: recording)
                        }
                    } label: {
                        Label("Tags", systemImage: "tag")
                    }
                    .help("Tags")
                }
            }

            ToolbarSpacer(.fixed, placement: .primaryAction)

            ToolbarItem(placement: .primaryAction) {
                Button {
                    requestDeletion()
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .help("Delete")
                .disabled(!commandAvailability.isEnabled(.delete))
            }
        }
    }

    private func sessionToolbarKind(for item: JobsViewModel.SessionListItem) -> SessionToolbarVisibility.Kind {
        switch item {
        case .pending:
            return .none
        case .recording(let session):
            return session.status == .recording ? .none : .recording(isSpliced: session.spliceGroupID != nil)
        case .imported:
            return .imported
        }
    }

    private func startNewSession() {
        guard !isApplyingSessionEdit else { return }
        appState.selectPendingSession()
        appState.newSessionViewModel.refreshAudioDevicesOnPanelExpanded()
        if let pendingSession = appState.pendingSession {
            selectedSession = .pending(pendingSession)
        }
    }

    /// This window's selection and actions, published to the menu bar while the window is focused.
    private var commandContext: MainWindowCommandContext {
        MainWindowCommandContext(
            selection: selectedSession,
            availability: commandAvailability,
            isPlaying: audioPlayerViewModel.isPlaying,
            isRecordingPaused: appState.captureCoordinator.phase == .paused,
            isEditingText: textEditingObserver.isEditingText,
            isRawMarkdownShown: isRawMarkdownShown,
            actions: MainWindowActions(
                newSession: { startNewSession() },
                importFile: { presentImportPanel() },
                transcribe: {
                    guard case .recording(let session) = selectedSession else { return }
                    appState.jobsViewModel.transcribe(session: session, context: modelContext)
                },
                reprocess: {
                    guard let session = selectedTranscribableSession else { return }
                    appState.jobsViewModel.reprocess(session: session, context: modelContext)
                },
                copyTranscript: {
                    guard let session = selectedTranscribableSession else { return }
                    copyTranscript(for: session)
                },
                export: {
                    guard let session = selectedTranscribableSession else { return }
                    exportTranscript(for: session)
                },
                transform: { promptID in
                    requestFromDetail(.transform(promptID: promptID))
                },
                restoreOriginal: {
                    requestFromDetail(.restoreOriginal)
                },
                splice: toggleSpliceEditor,
                delete: { requestDeletion() },
                startRecording: { startRecording() },
                stopRecording: { stopRecording() },
                pauseResumeRecording: { pauseOrResumeRecording() },
                playPause: { togglePlayback() },
                find: { find() },
                toggleRawMarkdown: { isRawMarkdownShown.toggle() }
            ),
            modelContext: modelContext,
            spliceEditor: spliceEditor,
            isApplyingSessionEdit: isApplyingSessionEdit
        )
    }

    private var commandAvailability: SessionCommandAvailability {
        SessionCommandAvailability(
            selection: commandSelection,
            isRecordingRunning: appState.captureCoordinator.hasRecording,
            isTranscriptShown: isTranscriptShown,
            hasLoadedAudio: audioPlayerViewModel.isReady,
            // The session search field is always in the window, so Find always has a target.
            hasFindTarget: true,
            isSelectionInActiveWorkspace: isSelectionInActiveWorkspace,
            hasSpliceCutPoint: selectedRecordingHasCutPoints,
            isTrimmed: (selectedTranscribableSession as? RecordingSession)?.isTrimmed == true,
            hasPendingScreenMux: (selectedTranscribableSession as? RecordingSession)?.screenMuxState != nil,
            isSpliceEditorOpen: spliceEditor != nil || isRestoringOriginal,
            isApplyingSplice: isApplyingSessionEdit,
            hasSpliceGroup: (selectedTranscribableSession as? RecordingSession)?.spliceGroupID != nil,
            hasBusySpliceMember: selectedGroupHasBusyMember,
            isSessionReserved: selectedTranscribableSession.map { SpliceReservations.shared.isReserved($0) } ?? false,
            isTransformationRunning: selectedGroupHasRunningTransformation,
            canPauseOrResumeRecording: appState.captureCoordinator.phase.canPauseOrResume
        )
    }

    private var selectedRecordingHasCutPoints: Bool {
        guard let session = selectedTranscribableSession as? RecordingSession else { return false }
        return spliceCutPointCache.hasCutPoint(session)
    }

    /// An AI prompt runs on the selected session or on another part of its splice group.
    private var selectedGroupHasRunningTransformation: Bool {
        guard let session = selectedTranscribableSession else { return false }
        let runner = appState.aiTransformationRunner
        if runner.isRunning(session.id) { return true }
        guard let groupID = (session as? RecordingSession)?.spliceGroupID else { return false }
        return recordingSessions.contains { $0.spliceGroupID == groupID && runner.isRunning($0.id) }
    }

    private var selectedGroupHasBusyMember: Bool {
        guard let groupID = (selectedTranscribableSession as? RecordingSession)?.spliceGroupID else { return false }
        return recordingSessions.contains {
            $0.spliceGroupID == groupID && ($0.screenMuxState != nil || !SessionCommandAvailability.isSettled($0.status))
        }
    }

    private func toggleSpliceEditor() {
        if spliceEditor != nil { closeSpliceEditor(); return }
        guard commandAvailability.isEnabled(.splice), case .recording(let session) = selectedSession else { return }
        detailNavigation.returnToSession()
        isRawMarkdownShown = false
        transcriptAutoScrollEnabled = false
        spliceEditor = SpliceEditorViewModel(
            title: session.title, duration: session.duration, transcript: session.transcript, retranscript: session.retranscript,
            fingerprint: SplicePlan.fingerprint(transcriptData: session.transcriptData, retranscriptData: session.retranscriptData)
        )
    }

    private func closeSpliceEditor() {
        guard !isApplyingSessionEdit else { return }
        spliceEditor?.discardHistory()
        spliceEditor = nil
    }

    private func applySplice() {
        guard let editor = spliceEditor, editor.canApply,
              case .recording(let session) = selectedSession else { return }
        guard let workspace = appState.workspace, isSelectionInActiveWorkspace else {
            spliceError = SpliceError.inactiveWorkspace
            return
        }
        // A prompt can still start while the editor is open, through the extension API.
        guard !selectedGroupHasRunningTransformation else {
            spliceError = SpliceError.busy
            return
        }
        audioPlayerViewModel.stop()
        editor.isApplying = true
        Task { @MainActor in
            do {
                try await SpliceService().splice(session: session, plan: editor.plan, workspace: workspace, context: modelContext)
                editor.isApplying = false
                editor.discardHistory()
                spliceEditor = nil
                audioPlayerViewModel.reload()
            } catch {
                editor.isApplying = false
                spliceError = error
            }
            showRequestedSession()
        }
    }

    /// The selected session's folder is in the active workspace. A session with no folder yet has
    /// nothing outside it.
    private var isSelectionInActiveWorkspace: Bool {
        let folder: URL?
        switch selectedSession {
        case .recording(let session):
            folder = URL(fileURLWithPath: session.micAudioURL).deletingLastPathComponent()
        case .imported(let session):
            folder = session.mixdownURL.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        case .pending, .none:
            folder = nil
        }
        guard let folder else { return true }
        guard let workspace = appState.workspace else { return false }
        return JobsViewModel.isRemovableSessionFolder(folder, in: workspace)
    }

    /// Hands a command to the session's detail view, which shows its confirmation and result. From
    /// a transformation, the window goes back to the session first.
    private func requestFromDetail(_ request: DetailCommandRequest) {
        detailNavigation.returnToSession()
        detailCommandRequest = request
    }

    /// Records the way the new-session panel's Record button does: into the pending session, which
    /// is created first when there is none. When recording cannot start yet, the panel stays shown
    /// so its controls say why.
    private func startRecording() {
        guard !isApplyingSessionEdit else { return }
        startNewSession()
        let viewModel = appState.newSessionViewModel
        guard viewModel.canRecord, !appState.captureCoordinator.hasRecording,
              let pendingSession = appState.pendingSession else {
            return
        }

        Task {
            let result = await appState.captureCoordinator.start(
                viewModel.windowChoice(title: pendingSession.title),
                origin: .window,
                context: modelContext
            )
            if case .success(let started) = result {
                appState.discardPendingSession()
                selectedSession = .recording(started.session)
            }
        }
    }

    private func stopRecording() {
        Task {
            _ = await appState.captureCoordinator.stop(context: modelContext)
        }
    }

    private func pauseOrResumeRecording() {
        Task {
            _ = await appState.captureCoordinator.pauseOrResume()
        }
    }

    private func togglePlayback() {
        if audioPlayerViewModel.isPlaying {
            audioPlayerViewModel.pause()
        } else {
            audioPlayerViewModel.play()
        }
    }

    /// With a transcript open, Find searches it: that is the text you came to read. Otherwise the
    /// session list is the only thing there is to search.
    private func find() {
        switch FindDestination(isTranscriptViewShown: isTranscriptShown) {
        case .transcriptFindBar:
            transcriptFindRequest += 1
        case .sessionSearch:
            searchFocusRequest += 1
        }
    }

    private var commandSelection: SessionCommandAvailability.Selection {
        switch selectedSession {
        case .none:
            return .none
        case .pending:
            return .pending
        case .recording(let session):
            return .recording(session.status)
        case .imported(let session):
            return .imported(session.status)
        }
    }

    /// The detail shows a session's transcript: not a transformation and not a recording in
    /// progress.
    private var isTranscriptShown: Bool {
        guard detailNavigation.isSessionShown,
              let session = selectedTranscribableSession,
              session.status != .recording else {
            return false
        }
        return session.displayedTranscript != nil
    }

    private var selectedTranscribableSession: (any TranscribableSession)? {
        guard let selectedSession else {
            return nil
        }

        switch selectedSession {
        case .recording(let session):
            return session
        case .imported(let session):
            return session
        case .pending:
            return nil
        }
    }

    /// Opens a search result: the session's detail view, with the query applied and the matched
    /// block selected, so it scrolls there and highlights it.
    ///
    /// A title-only result has no match to seed, so it opens the session as any other selection
    /// would. Nothing here starts playback.
    private func openSearchResult(_ item: JobsViewModel.SessionListItem) {
        guard let query = appState.jobsViewModel.activeSearchQuery else { return }

        // The seed is set before the selection, so the selection's change handler already sees
        // which item it belongs to.
        let seed = appState.jobsViewModel.searchMatches[item.id].map {
            TranscriptSearchSeed(query: query, blockID: $0.blockID)
        }
        detailNavigation.openSearchResult(itemID: item.id.stringValue, seed: seed)
        selectedSession = item
    }

    /// Copies the transcript as the export writes it — the same rendering, speakers and times
    /// included.
    ///
    /// It used to copy `transcript.fullText`: the words with nothing around them. Two actions beside
    /// each other in one toolbar, apparently doing the same thing to the same transcript, quietly
    /// yielding different text — a difference nobody could see until after they had pasted. A
    /// conversation between several people is barely usable without knowing who said what.
    ///
    /// The copy control on an individual block stays unattributed: its subject is a quotation, where
    /// the speaker and the time are what the quoter would delete.
    private func copyTranscript(for session: any TranscribableSession) {
        guard let markdown = appState.jobsViewModel.renderedTranscript(for: session) else {
            return
        }

        copyToPasteboard(markdown)
    }

    private func exportTranscript(for session: any TranscribableSession) {
        Task { @MainActor in
            if case .failed(let message) = await appState.jobsViewModel.exportTranscript(for: session) {
                studyActionErrorMessage = message
            }
        }
    }

    private func availableTransformations(for session: any TranscribableSession) -> [AITransformation] {
        session.aiTransformations.sorted(by: { $0.createdAt < $1.createdAt })
    }

    private func selectedTransformation(for session: any TranscribableSession) -> AITransformation? {
        let transformations = availableTransformations(for: session)

        if let selectedTransformationID,
           let selected = transformations.first(where: { $0.id == selectedTransformationID }) {
            return selected
        }

        return transformations.last
    }

    private func copyTransformation(for session: any TranscribableSession) {
        guard let transformation = selectedTransformation(for: session) else {
            return
        }

        copyToPasteboard(transformation.resultText)
    }

    private func exportTransformation(for session: any TranscribableSession) {
        guard let transformation = selectedTransformation(for: session) else {
            return
        }

        let suggestedName = MarkdownRenderer().defaultTransformationFileName(
            sessionTitle: session.title,
            promptName: transformation.promptName
        )
        Task { @MainActor in
            guard let destinationURL = await presentMarkdownSavePanel(title: "Export Transformation", suggestedName: suggestedName) else {
                return
            }

            do {
                try transformation.resultText.write(to: destinationURL, atomically: true, encoding: .utf8)
            } catch {
                studyActionErrorMessage = error.localizedDescription
            }
        }
    }
}

/// What Pending deletions is read again for: any operation on a held session, and a workspace
/// change.
private struct PendingDeletionsRefreshKey: Equatable {
    let revision: Int
    let workspace: Workspace?
}

/// The failures where the store and the disk could disagree, as the user is told about them.
private enum StoreFailureAlert: Equatable {
    case deletionFailed(String)
    case folderNotMoved
    case filesLeft(String)
    case importFailed([String])
    case transcriptNotSaved(Int)
    case titleNotSaved

    var title: String {
        switch self {
        case .deletionFailed, .folderNotMoved: "Deletion Failed"
        case .filesLeft: "Files Left on Disk"
        case .importFailed: "Import Failed"
        case .transcriptNotSaved: "Transcript Not Fully Saved"
        case .titleNotSaved: "Title Not Saved"
        }
    }

    var message: String {
        switch self {
        case .deletionFailed(let reason):
            "Scriberman could not save the change, so nothing was deleted. \(reason)"
        case .folderNotMoved:
            "Scriberman could not move the session folder, so the session was not deleted."
        case .filesLeft(let path):
            "The session was deleted, but its folder could not be removed: \(path)"
        case .importFailed(let fileNames):
            "\(fileNames.joined(separator: ", ")) could not be added to your library. Try importing it again."
        case .transcriptNotSaved(let count):
            "\(count) transcript lines from this recording could not be saved. The audio is intact; you can reprocess it to rebuild the transcript."
        case .titleNotSaved:
            "The new title could not be saved, so the session keeps its previous title."
        }
    }
}

/// Reports the window this view is in, and again whenever it moves to another.
struct WindowReader: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReportingView {
        let view = ReportingView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: ReportingView, context: Context) {
        nsView.onWindowChange = onWindowChange
    }

    final class ReportingView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}
