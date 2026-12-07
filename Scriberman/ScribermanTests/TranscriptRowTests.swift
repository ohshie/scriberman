import Foundation
import Testing
@testable import Scriberman

/// The live transcript and the finished one are the same words in the same card, and a passage can
/// be copied from either.
struct TranscriptRowTests {
    private func source(_ relativePathFromTests: String) throws -> String {
        let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return try String(
            contentsOf: testsDirectory.appendingPathComponent(relativePathFromTests),
            encoding: .utf8
        )
    }

    private func liveViewSource() throws -> String {
        try source("../UI/ActiveRecordingDetailView.swift")
    }

    private func rowSource() throws -> String {
        try source("../UI/TranscriptRowView.swift")
    }

    // MARK: - One card, two views

    @Test(.tags(.sourceLint))
    func testBothViewsDrawTheSharedRow() throws {
        let block = try source("../UI/TranscriptBlockView.swift")
        let live = try liveViewSource()

        #expect(block.contains("TranscriptRowView("))
        #expect(live.contains("TranscriptRowView("))
        #expect(live.contains("copyText: segment.text"))
        // The live view's own hand-rolled row is gone.
        #expect(!live.contains("Text(segment.text)\n                                            .font(.callout)"))
    }

    /// Diarization runs after the recording, so a live segment names its source where a finished
    /// block names its speaker. It must not show an empty speaker or invent one.
    @Test(.tags(.sourceLint))
    func testALiveSegmentNamesItsSourceAndNoSpeaker() throws {
        let live = try liveViewSource()

        #expect(live.contains("segment.audioSource == .mic ? \"Mic\" : \"App\""))
        // No speaker anywhere in what it draws — the identity slot holds the source and nothing
        // constructs or reads a speaker here.
        #expect(!live.contains("TranscriptSpeaker"))
        #expect(!live.contains("speaker.label"))
        #expect(!live.contains("segment.speakerId"))
    }

    /// The finished block keeps everything the shared card does not own: seeking, renaming, search.
    @Test(.tags(.sourceLint))
    func testTheFinishedBlockKeepsItsOwnBehaviour() throws {
        let block = try source("../UI/TranscriptBlockView.swift")

        #expect(block.contains(".onTapGesture {\n            onTap?()"))
        #expect(block.contains("SpeakerNameField("))
        #expect(block.contains("highlightedText()"))
    }

    // MARK: - Reaching the text

    @Test(.tags(.sourceLint))
    func testLiveTextIsSelectable() throws {
        let live = try liveViewSource()

        #expect(live.contains(".textSelection(.enabled)"))
    }

    /// A segment arriving must not pull the text out from under someone reading it.
    @Test(.tags(.sourceLint))
    func testANewSegmentDoesNotScrollWhileThePointerIsInTheTranscript() throws {
        let live = try liveViewSource()

        #expect(live.contains("isPointerOverSegments = hovering"))
        #expect(live.contains("guard !isPointerOverSegments else { return }"))
    }

    /// One scrolling region in the window, not two. Segments sit in the view's own flow, so
    /// arriving text pushes the source cards down rather than filling a pane.
    @Test(.tags(.sourceLint))
    func testTheRecordingViewHasASingleScroll() throws {
        let live = try liveViewSource()

        #expect(live.components(separatedBy: "ScrollView {").count - 1 == 1)
        #expect(!live.contains(".frame(height: 120)"))
        #expect(!live.contains(".containerRelativeFrame(.vertical"))
    }

    /// Following the transcript scrolls to the foot of the view.
    @Test(.tags(.sourceLint))
    func testFollowingTheTranscriptScrollsToTheFoot() throws {
        let live = try liveViewSource()

        #expect(live.contains("proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)"))
        #expect(live.contains(".id(Self.bottomAnchor)"))
    }

    // MARK: - Copying the whole transcript

    /// The toolbar's Copy and the block's copy answer different questions: "put this conversation
    /// somewhere else" and "let me quote this line".
    @Test(.tags(.sourceLint))
    func testTheToolbarCopiesTheRenderedTranscript() throws {
        let shell = try source("../UI/AppShellView.swift")

        #expect(shell.contains("appState.jobsViewModel.renderedTranscript(for: session)"))
        #expect(!shell.contains("setString(transcript.fullText, forType: .string)"))
    }

    @Test(.tags(.sourceLint))
    func testTheBlockControlStillCopiesThePassageAlone() throws {
        let row = try rowSource()

        #expect(row.contains("copyToPasteboard(copyText)"))
        #expect(!row.contains("renderMarkdown"))
    }

    // MARK: - Copying one passage

    @Test(.tags(.sourceLint))
    func testTheCopyControlIsOnlyShownUnderThePointer() throws {
        let row = try rowSource()

        #expect(row.contains("if isHovering {"))
        #expect(row.contains(".onHover { hovering in"))
    }

    @Test(.tags(.sourceLint))
    func testTheCopyControlCopiesTheTextAlone() throws {
        let row = try rowSource()

        #expect(row.contains("copyToPasteboard(copyText)"))
        // Not the speaker, not the time — the metadata a quotation would have to have deleted.
        #expect(!row.contains("setString(\"\\(timeText)"))
        #expect(row.contains(".help(\"Copy\")"))
        #expect(row.contains(".accessibilityLabel(\"Copy\")"))
    }

    /// A tap on a finished block seeks and plays; the copy control inside it must not.
    @Test(.tags(.sourceLint))
    func testCopyingDoesNotSeekOrPlay() throws {
        let row = try rowSource()

        #expect(row.contains("Button {\n                        copy()"))
        #expect(!row.contains("player"))
        #expect(!row.contains(".play()"))
    }

    /// A live segment carries the time it starts, as a finished block does. It carries no source
    /// icon: its identity pill already says where the audio came from.
    @Test(.tags(.sourceLint))
    func testALiveRowCarriesItsStartTimeAndNoDuplicateSourceIcon() throws {
        let row = try rowSource()
        let live = try liveViewSource()

        #expect(row.contains("var timeText: String?"))
        #expect(row.contains("var audioSource: AudioSource?"))
        #expect(row.contains("if let timeText {"))
        #expect(row.contains("if let audioSource {"))
        #expect(live.contains("timeText: TimeFormatter.displayFormat(seconds: segment.startTime)"))
        // No audioSource passed — the pill is the identity.
        #expect(!live.contains("audioSource: segment.audioSource"))
    }

    /// A switch between two sessions with audio loads the new file. The bar stays for that load,
    /// so the detail's bottom edge does not move.
    @Test
    func testThePlayerBarStaysWhileAFileThatExistsLoads() {
        #expect(AudioPlayerBar.isShown(sessionHasAudio: true, isReady: false, hasPlayableFile: true))
        #expect(AudioPlayerBar.isShown(sessionHasAudio: true, isReady: true, hasPlayableFile: true))
    }

    /// The bar used to float a spinner and "Getting recording ready…" over a recording still being
    /// made — a progress report on a file nobody had asked for, in the place the player would go.
    @Test(.tags(.sourceLint))
    func testThePlayerBarIsAbsentUntilThereIsSomethingToPlay() throws {
        let bar = try source("../UI/AudioPlayerBar.swift")

        #expect(bar.contains("if Self.isShown(sessionHasAudio: sessionHasAudio, isReady: viewModel.isReady, hasPlayableFile: hasPlayableFile) {"))
        #expect(!AudioPlayerBar.isShown(sessionHasAudio: true, isReady: false, hasPlayableFile: false))
        #expect(!AudioPlayerBar.isShown(sessionHasAudio: false, isReady: true, hasPlayableFile: true))
        // Assert on what it draws, not on words a comment can also contain.
        #expect(!bar.contains("Text(\"Getting recording ready…\")"))
        #expect(!bar.contains("ProgressView()"))
        #expect(!bar.contains("private var loadingContent"))
    }
}
