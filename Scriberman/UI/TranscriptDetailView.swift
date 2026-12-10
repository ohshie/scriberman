import AppKit
import SwiftData
import SwiftUI

@MainActor
protocol TranscriptPlaybackControlling: AnyObject {
    func seek(to seconds: Double)
    func play()
}

extension AudioPlayerViewModel: TranscriptPlaybackControlling {}

/// A finished or imported session: the editable title and facts line, the AI result, then the whole
/// transcript with playback, find and speaker edits in place.
struct TranscriptDetailView: View {
    let session: any TranscribableSession
    let audioPlayerViewModel: AudioPlayerViewModel
    @Binding var autoScrollEnabled: Bool
    /// The transcript the caller passed in, kept to notice when the session's displayed
    /// transcript changes while the view is open (a retranscription or a restore).
    private let inputTranscript: Transcript?
    /// A search to apply on opening, or `nil` to open with an empty find bar and no match selected.
    let searchSeed: TranscriptSearchSeed?
    /// Bumped by the window's Find command to open the find bar.
    let findRequest: Int
    /// Shows the transcript as its Markdown text instead of passages.
    let isRawMarkdownShown: Bool
    let onCopy: () -> Void
    /// Restores a splice group; nil while restoration is unavailable.
    let onRestoreOriginal: (() async throws -> Void)?
    let onOpenTransformation: ((UUID) -> Void)?
    /// Called when a title commit fails to save; the session keeps its previous title.
    let onTitleNotSaved: () -> Void
    /// A Session menu command for this view to carry out; cleared once handled.
    @Binding var commandRequest: DetailCommandRequest?
    let spliceEditor: SpliceEditorViewModel?
    /// The window's session toolbar, which acts on this view's model while it is shown.
    let toolbarLink: SessionToolbarLink

    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @State private var showingRestoreConfirmation = false
    @State private var isRestoringOriginal = false
    @State private var restoreError: Error?
    @State private var editingTitle: String
    @State private var viewModel: TranscriptDetailViewModel
    @FocusState private var titleFocused: Bool
    @State private var isTitleHovering = false
    @State private var isShowingCaveats = false
    @State private var scrollTargetID: UUID?
    /// The passage at the player's time, kept by `ActivePassageFollower`.
    @State private var activeBlockID: UUID?
    /// The block whose speaker is being renamed inline.
    @State private var renamingBlockID: UUID?

    init(
        session: any TranscribableSession,
        aiProviderService: AIProviderService,
        audioPlayerViewModel: AudioPlayerViewModel,
        autoScrollEnabled: Binding<Bool>,
        transcript: Transcript?,
        store: SpeakerEmbeddingStore? = nil,
        aiTransformationRunner: AITransformationRunner,
        searchSeed: TranscriptSearchSeed? = nil,
        findRequest: Int = 0,
        isRawMarkdownShown: Bool = false,
        onCopy: @escaping () -> Void,
        onRestoreOriginal: (() async throws -> Void)? = nil,
        onOpenTransformation: ((UUID) -> Void)?,
        onTitleNotSaved: @escaping () -> Void,
        commandRequest: Binding<DetailCommandRequest?> = .constant(nil),
        spliceEditor: SpliceEditorViewModel? = nil,
        toolbarLink: SessionToolbarLink
    ) {
        self.session = session
        self.audioPlayerViewModel = audioPlayerViewModel
        _autoScrollEnabled = autoScrollEnabled
        self.inputTranscript = transcript
        self.searchSeed = searchSeed
        self.findRequest = findRequest
        self.isRawMarkdownShown = isRawMarkdownShown
        self.onCopy = onCopy
        self.onRestoreOriginal = onRestoreOriginal
        self.onOpenTransformation = onOpenTransformation
        self.onTitleNotSaved = onTitleNotSaved
        _commandRequest = commandRequest
        self.spliceEditor = spliceEditor
        self.toolbarLink = toolbarLink
        _editingTitle = State(initialValue: session.title)
        _viewModel = State(initialValue: TranscriptDetailViewModel(
            session: session,
            aiProviderService: aiProviderService,
            store: store,
            transcript: transcript,
            aiTransformationRunner: aiTransformationRunner
        ))
    }

    private var transcriptScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                aiTransformationSection
                transcriptBody
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(28)
        }
        .scrollPosition(id: $scrollTargetID)
        .contentShape(Rectangle())
        .onTapGesture {
            if titleFocused {
                titleFocused = false
            }
        }
        .background {
            ActivePassageFollower(player: audioPlayerViewModel, blocks: blocks, activeBlockID: $activeBlockID)
        }
        .onChange(of: activeBlockID) {
            guard autoScrollEnabled else {
                return
            }
            scrollTargetID = activeBlockID
        }
        // Keyed on the seed, so opening the same match again re-applies it: selecting a result
        // whose session is already open changes no binding the view could otherwise notice.
        .task(id: searchSeed) {
            applySearchSeed()
        }
        // A retranscription or restore changes the session's displayed transcript while the view
        // is open. The view's own speaker rename writes the same value back, so this is a no-op then.
    }

    private var observedTranscript: some View {
        transcriptScroll
        .onChange(of: inputTranscript) {
            viewModel.refreshTranscript(fallback: inputTranscript)
        }
        .onChange(of: session.duration) {
            if (session as? RecordingSession)?.spliceGroupID != nil {
                undoManager?.removeAllActions(withTarget: viewModel)
            }
        }
        .onChange(of: searchState.query) {
            viewModel.updateSearch()
        }
        .onChange(of: searchState.currentMatch?.blockID) {
            scrollTargetID = searchState.currentMatch?.blockID
        }
        .onChange(of: isSearchVisible) {
            if isSearchVisible {
                autoScrollEnabled = false
            }
        }
        .onChange(of: findRequest) {
            presentSearch()
        }
        .onScrollPhaseChange { _, newPhase in
            if newPhase == .interacting {
                autoScrollEnabled = false
            }
        }
    }

    var body: some View {
        let _ = RenderDiagnostics.body("TranscriptDetailView")
        observedTranscript
        .safeAreaBar(edge: .bottom) {
            if isSearchVisible {
                TranscriptFindBar(searchState: searchState) {
                    dismissSearch()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .center)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Hard style while the find bar is shown: the automatic edge effect lit the bar up under the
        // pointer. Without it the edge keeps the automatic style the player bar uses.
        .scrollEdgeEffectStyle(isSearchVisible ? .hard : nil, for: .bottom)
        // A permanent frosted band under the toolbar, as in Photos. With the automatic style the
        // band appeared only under the pointer, so scrolled text showed through the toolbar.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .restoreOriginalConfirmation(isPresented: $showingRestoreConfirmation) {
            restoreOriginal()
        }
        .alert("Couldn't Restore", isPresented: Binding(
            get: { restoreError != nil }, set: { if !$0 { restoreError = nil } }
        )) {
            Button("OK", role: .cancel) { restoreError = nil }
        } message: {
            Text(restoreError.map(SpliceCopy.errorMessage) ?? "")
        }
        .task {
            viewModel.loadPrompts()
            viewModel.refreshSelectedTransformation()
        }
        .onAppear {
            toolbarLink.detail = viewModel
        }
        .onDisappear {
            // The next session's view can appear before this one goes.
            if toolbarLink.detail === viewModel {
                toolbarLink.detail = nil
            }
        }
        .onChange(of: commandRequest, initial: true) { _, request in
            guard let request else { return }
            commandRequest = nil
            handle(request)
        }
        .onChange(of: spliceEditor != nil) {
            renamingBlockID = nil
            toolbarLink.isSpeakerListShown = false
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Title", text: $editingTitle)
                .textFieldStyle(.plain)
                .font(.largeTitle.weight(.semibold))
                .disabled(isRestoringOriginal)
                .focused($titleFocused)
                .onSubmit {
                    commitTitle()
                    titleFocused = false
                }
                .onChange(of: titleFocused) { _, focused in
                    if focused == false {
                        commitTitle()
                    }
                }
                .editableTitleHover(isHovering: $isTitleHovering)
                // Undo and redo change the title outside the field.
                .onChange(of: session.title) { _, title in
                    if titleFocused == false {
                        editingTitle = title
                    }
                }

            HStack(spacing: 6) {
                Text(headerFactsLine)
                    .foregroundStyle(.secondary)
                // A reminder of the row's capture caveats, which fade from the list after a day.
                // Shown at any age; clicking it lists them in full.
                if let caveatReminder {
                    Button {
                        isShowingCaveats = true
                    } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .help(caveatReminder)
                    .accessibilityLabel(caveatReminder)
                    .popover(isPresented: $isShowingCaveats, arrowEdge: .bottom) {
                        caveatPopover
                    }
                }
            }
            .font(.headline)

        }
    }

    /// The capture caveats of a recording, one per line, or `nil` for an imported session or a
    /// recording without any.
    private var caveatReminder: String? {
        guard let recording = session as? RecordingSession else { return nil }
        return SessionCaveat.reminderText(for: recording.caveats)
    }

    private var caveatPopover: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(((session as? RecordingSession)?.caveatPopoverLines ?? []).enumerated()), id: \.offset) { _, line in
                Label(line, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: 360, alignment: .leading)
        .padding()
    }

    private var headerFactsLine: String {
        var facts = [formattedDate, viewModel.durationText, viewModel.sourcesText]
        if viewModel.wordCount > 0 {
            facts.append("\(viewModel.wordCount) words")
        }
        return facts.joined(separator: " · ")
    }

    @ViewBuilder
    private var transcriptBody: some View {
        if let spliceEditor, let transcript = viewModel.shownTranscript {
            SpliceTranscriptView(editor: spliceEditor, transcript: transcript, player: audioPlayerViewModel)
        } else if isRawMarkdownShown {
            Text(viewModel.rawMarkdown)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else if blocks.isEmpty {
            Text("No transcript available.")
                .foregroundStyle(.secondary)
        } else {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(blocks) { block in
                    TranscriptBlockView(
                        block: block,
                        isActive: activeBlockID == block.id,
                        searchRanges: searchState.ranges(in: block),
                        activeSearchRange: searchState.activeRange(in: block),
                        onTap: {
                            if renamingBlockID != block.id {
                                renamingBlockID = nil
                            }
                            TranscriptDetailViewModel.seekAndPlay(block: block, player: audioPlayerViewModel)
                        },
                        speakerEditing: isRestoringOriginal ? nil : speakerEditing(for: block),
                        showsAudioSource: viewModel.shownTranscript?.isSinglePassOfMixedAudio != true
                    )
                    .zIndex(renamingBlockID == block.id ? 1 : 0)
                }
            }
        }
    }

    private var blocks: [TranscriptBlock] {
        viewModel.blocks
    }

    private var searchState: TranscriptSearchState {
        viewModel.searchState
    }

    private var isSearchVisible: Bool {
        viewModel.isSearchVisible
    }

    private func speakerEditing(for block: TranscriptBlock) -> TranscriptBlockView.SpeakerEditing {
        TranscriptBlockView.SpeakerEditing(
            isRenaming: renamingBlockID == block.id,
            profiles: viewModel.profiles,
            otherSpeakers: viewModel.shownTranscript.map {
                TranscriptGrouper.displaySpeakers(of: $0).filter { $0.id != block.speaker.id }
            } ?? [],
            onBeginRename: {
                renamingBlockID = block.id
                viewModel.loadProfiles()
            },
            onEndRename: {
                if renamingBlockID == block.id {
                    renamingBlockID = nil
                }
            },
            onRename: { name in
                guard !isRestoringOriginal else { return }
                viewModel.renameSpeaker(id: block.speaker.id, to: name, undoManager: undoManager)
            },
            onAssign: { speakerID in
                guard !isRestoringOriginal else { return }
                viewModel.assign(block, to: speakerID, undoManager: undoManager)
            }
        )
    }

    private var aiTransformationSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let transformationErrorMessage = viewModel.transformationErrorMessage {
                Text(transformationErrorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if viewModel.isRunningTransformation {
                SkeletonView()
                    .frame(height: 180)
            } else if let latestTransformation {
                AITransformationPreviewCard(
                    transformation: latestTransformation,
                    onTap: {
                        guard viewModel.availableTransformations.isEmpty == false else { return }
                        onOpenTransformation?(latestTransformation.id)
                    },
                    onCopy: {
                        copyToPasteboard(latestTransformation.resultText)
                    }
                )
            }
        }
    }

    private var latestTransformation: AITransformation? {
        viewModel.availableTransformations.last
    }

    private var formattedDate: String {
        TimeFormatter.displayDateTime(session.createdAt)
    }

    private func handle(_ request: DetailCommandRequest) {
        switch request {
        case .restoreOriginal:
            if onRestoreOriginal != nil, !isRestoringOriginal {
                showingRestoreConfirmation = true
            }
        case .transform(let promptID):
            viewModel.loadPrompts()
            viewModel.selectedPromptID = promptID
            Task {
                await viewModel.runTransformation()
            }
        }
    }

    /// Opens the find bar on the seeded query with the seeded match selected, and scrolls to it.
    ///
    /// Auto-scroll is turned off for the same reason presenting the find bar does: playback
    /// position must not drag the view away from the match the user came here to read.
    private func applySearchSeed() {
        guard viewModel.applySearchSeed(searchSeed) else { return }

        autoScrollEnabled = false
        scrollTargetID = searchState.currentMatch?.blockID
    }

    private func presentSearch() {
        withAnimation {
            viewModel.presentSearch()
        }
    }

    private func dismissSearch() {
        viewModel.clearSearch()
        withAnimation {
            viewModel.isSearchVisible = false
        }
    }

    private func restoreOriginal() {
        guard let onRestoreOriginal else { return }
        toolbarLink.isSpeakerListShown = false
        renamingBlockID = nil
        isRestoringOriginal = true
        restoreError = nil
        Task {
            do {
                try await onRestoreOriginal()
                undoManager?.removeAllActions(withTarget: viewModel)
            } catch {
                restoreError = error
            }
            isRestoringOriginal = false
        }
    }

    private func commitTitle() {
        guard !isRestoringOriginal else {
            editingTitle = session.title
            return
        }
        if case .saveFailed = viewModel.commitTitle(editingTitle, context: modelContext, undoManager: undoManager) {
            editingTitle = session.title
            onTitleNotSaved()
        }
    }
}

/// Which of the session toolbar's items show. Sessions of one kind show the same items, so
/// switching between them leaves the window's toolbar as it is.
struct SessionToolbarVisibility: Equatable {
    /// What the detail column shows. `none` covers the new-session panel and a running recording,
    /// which have no transcript toolbar.
    enum Kind: Equatable {
        case none
        case recording(isSpliced: Bool)
        case imported
    }

    var showsSessionItems: Bool
    var showsRecordingItems: Bool
    var showsRestoreOriginal: Bool

    init(showsSessionItems: Bool, showsRecordingItems: Bool, showsRestoreOriginal: Bool) {
        self.showsSessionItems = showsSessionItems
        self.showsRecordingItems = showsRecordingItems
        self.showsRestoreOriginal = showsRestoreOriginal
    }

    init(kind: Kind) {
        switch kind {
        case .none:
            self.init(showsSessionItems: false, showsRecordingItems: false, showsRestoreOriginal: false)
        case .recording(let isSpliced):
            // Only recordings carry tags and splice into parts.
            self.init(showsSessionItems: true, showsRecordingItems: true, showsRestoreOriginal: isSpliced)
        case .imported:
            self.init(showsSessionItems: true, showsRecordingItems: false, showsRestoreOriginal: false)
        }
    }
}

/// Connects the window's session toolbar to the transcript the detail column shows. The detail view
/// is rebuilt for each session and sets `detail` while it is shown; the toolbar outlives it.
@MainActor
@Observable
final class SessionToolbarLink {
    /// The shown transcript's model, or nil while no transcript view is shown.
    var detail: TranscriptDetailViewModel?
    /// The Speakers popover, which the toolbar shows and the detail view closes.
    var isSpeakerListShown = false
}

/// Reports the passage at the player's time through `activeBlockID`, changing it only when the
/// passage changes. The player's time moves every 50 ms. Only this view's body reads it, so the
/// view that shows the transcript updates when the playing passage changes, not on every tick.
struct ActivePassageFollower: View {
    let player: AudioPlayerViewModel
    let blocks: [TranscriptBlock]
    @Binding var activeBlockID: UUID?

    var body: some View {
        let id = TranscriptDetailViewModel.activeBlock(for: blocks, currentTime: player.currentTime)?.id
        Color.clear
            .onChange(of: id, initial: true) { _, newID in
                if activeBlockID != newID {
                    activeBlockID = newID
                }
            }
    }
}
