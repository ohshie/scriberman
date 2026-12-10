import AppKit
import AVFoundation
import Foundation
import SwiftUI
import Testing
@testable import Scriberman

@MainActor
@Suite
struct AudioPlayerViewModelTests {
    @MainActor
    private final class MockPlaybackController: TranscriptPlaybackControlling {
        var actions: [String] = []
        var soughtTime: Double?

        func seek(to seconds: Double) {
            soughtTime = seconds
            actions.append("seek")
        }

        func play() {
            actions.append("play")
        }
    }

    @Test
    func initialState() {
        let viewModel = AudioPlayerViewModel()

        #expect(viewModel.isReady == false)
        #expect(viewModel.isPlaying == false)
        #expect(viewModel.currentTime == 0)
        #expect(viewModel.duration == 0)
        #expect(viewModel.isScrubbing == false)
    }

    @Test
    func stopResetsPlaybackPosition() {
        let viewModel = AudioPlayerViewModel()

        viewModel.seek(to: 12)
        viewModel.play()
        viewModel.stop()

        #expect(viewModel.currentTime == 0)
        #expect(viewModel.isPlaying == false)
    }

    @Test
    func clearResetsAllState() {
        let viewModel = AudioPlayerViewModel()

        viewModel.isReady = true
        viewModel.isScrubbing = true
        viewModel.seek(to: 9)
        viewModel.play()

        viewModel.clear()

        #expect(viewModel.isReady == false)
        #expect(viewModel.isPlaying == false)
        #expect(viewModel.currentTime == 0)
        #expect(viewModel.duration == 0)
        #expect(viewModel.isScrubbing == false)
    }

    @Test
    func pauseStopsPlayback() {
        let viewModel = AudioPlayerViewModel()

        viewModel.isPlaying = true
        viewModel.pause()

        #expect(viewModel.isPlaying == false)
    }

    @Test
    func tappingBlockSeeksThenStartsPlayback() {
        let player = MockPlaybackController()
        let block = TranscriptBlock(
            speaker: TranscriptSpeaker(id: "S1", label: "Speaker 1", colorHex: "#111111"),
            audioSource: .mic,
            startTime: 12.34,
            endTime: 14,
            text: "Hello"
        )

        TranscriptDetailViewModel.seekAndPlay(block: block, player: player)

        #expect(player.soughtTime == Double(block.startTime))
        #expect(player.actions == ["seek", "play"])
    }

    // The player bar's onAppear sits on a Group, so it fires each time the bar's content is
    // inserted, which happens whenever isReady turns true. A load that resets isReady for the URL
    // already playing made that a reload loop.
    @Test
    func loadingTheLoadedURLAgainKeepsTheItem() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try Self.writeSilence(in: folder, name: "a.wav")
        let viewModel = AudioPlayerViewModel()

        viewModel.load(url: url)
        viewModel.isReady = true
        viewModel.duration = 1
        viewModel.load(url: url)

        #expect(viewModel.isReady == true)
        #expect(viewModel.duration == 1)
    }

    @Test
    func loadingAnotherURLResetsReadiness() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try Self.writeSilence(in: folder, name: "a.wav")
        let second = try Self.writeSilence(in: folder, name: "b.wav")
        let viewModel = AudioPlayerViewModel()

        viewModel.load(url: first)
        viewModel.isReady = true
        viewModel.load(url: second)

        #expect(viewModel.isReady == false)
    }

    @Test
    func reloadBuildsANewItemForTheLoadedURL() throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try Self.writeSilence(in: folder, name: "a.wav")
        let viewModel = AudioPlayerViewModel()

        viewModel.load(url: url)
        viewModel.isReady = true
        viewModel.reload()

        #expect(viewModel.isReady == false)
    }

    private static func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func writeSilence(in folder: URL, name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}

/// The transcript shows which passage is playing. The player's time moves every 50 ms, while the
/// playing passage changes every few seconds, so a view that shows the passage must not depend on
/// the time itself.
@MainActor
@Suite
struct ActivePassageFollowerTests {
    private final class BodyCount {
        var value = 0
    }

    private struct Host: View {
        let player: AudioPlayerViewModel
        let blocks: [TranscriptBlock]
        let bodies: BodyCount
        @State private var activeBlockID: UUID?

        var body: some View {
            let _ = bodies.value += 1
            Text(activeBlockID?.uuidString ?? "none")
                .frame(width: 300, height: 40)
                .background {
                    ActivePassageFollower(player: player, blocks: blocks, activeBlockID: $activeBlockID)
                }
        }
    }

    @Test
    func theViewShowingThePassageUpdatesOnlyWhenThePassageChanges() async throws {
        let speaker = TranscriptSpeaker(id: "S1", label: "Speaker 1", colorHex: "#111111")
        let first = TranscriptBlock(speaker: speaker, audioSource: .mic, startTime: 0, endTime: 5, text: "One")
        let second = TranscriptBlock(speaker: speaker, audioSource: .mic, startTime: 5, endTime: 10, text: "Two")
        let player = AudioPlayerViewModel()
        let bodies = BodyCount()
        let host = NSHostingView(rootView: Host(player: player, blocks: [first, second], bodies: bodies))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }

        player.currentTime = 0.1
        try await settle()
        let afterFirstPassage = bodies.value

        for step in 2...40 {
            player.currentTime = Double(step) * 0.1
            try await settle()
        }
        #expect(bodies.value == afterFirstPassage)

        player.currentTime = 6
        try await settle()
        #expect(bodies.value == afterFirstPassage + 1)
    }

    @Test
    func reportsThePassageAtThePlayersTime() async throws {
        let speaker = TranscriptSpeaker(id: "S1", label: "Speaker 1", colorHex: "#111111")
        let first = TranscriptBlock(speaker: speaker, audioSource: .mic, startTime: 0, endTime: 5, text: "One")
        let second = TranscriptBlock(speaker: speaker, audioSource: .mic, startTime: 5, endTime: 10, text: "Two")
        let player = AudioPlayerViewModel()
        var reported: [UUID?] = []
        let binding = Binding<UUID?>(get: { reported.last ?? nil }, set: { reported.append($0) })
        let host = NSHostingView(rootView: ActivePassageFollower(player: player, blocks: [first, second], activeBlockID: binding))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 10, height: 10)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        for time in [1.0, 2.0, 6.0, 12.0] {
            player.currentTime = time
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }

        #expect(reported == [first.id, second.id, nil])
    }
}
