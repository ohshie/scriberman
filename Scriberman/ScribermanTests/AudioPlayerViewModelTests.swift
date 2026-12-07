import AVFoundation
import Foundation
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
