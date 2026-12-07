import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class AudioPlayerViewModel {
    private let player = AVPlayer()
    private var statusObservation: NSKeyValueObservation?
    private var periodicTimeObserver: Any?
    private var playbackEndedObserver: NSObjectProtocol?
    private var loadedURL: URL?
    private var pendingSeeks = 0

    var isReady = false
    var isPlaying = false
    var currentTime: Double = 0
    var duration: Double = 0
    var isScrubbing = false

    init() {
        addPeriodicTimeObserver()
    }

    deinit {
        MainActor.assumeIsolated {
            tearDownPlaybackEndedObserver()
            removePeriodicTimeObserver()
        }
    }

    /// Loads `url` unless it is already the loaded item, so a repeated call keeps the player as it
    /// is. The player bar's `onAppear` sits on a `Group` whose content shows only once the item is
    /// ready, and SwiftUI applies a `Group`'s modifiers to each member, so it fires again each time
    /// the item becomes ready. A load that rebuilt the item there made a reload loop. A failed item
    /// is loaded afresh.
    func load(url: URL) {
        if url == loadedURL, let item = player.currentItem, item.status != .failed {
            return
        }
        loadItem(url: url)
    }

    private func loadItem(url: URL) {
        RenderDiagnostics.record("player.load")
        tearDownPlaybackEndedObserver()
        loadedURL = url

        isReady = false
        isPlaying = false
        currentTime = 0
        duration = 0

        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)

        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else {
                return
            }

            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                switch item.status {
                case .readyToPlay:
                    let durationSeconds = item.duration.seconds
                    if durationSeconds.isFinite, durationSeconds > 0 {
                        duration = durationSeconds
                    } else {
                        duration = 0
                    }
                    isReady = true
                    RenderDiagnostics.milestone("player.ready")
                case .failed:
                    isReady = false
                    duration = 0
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        playbackEndedObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.stop()
        }
    }

    /// Loads the current URL again, so a file replaced on disk (by a trim or a restore) is played
    /// and its duration shown instead of the item built for the file it replaced.
    func reload() {
        RenderDiagnostics.record("player.reload")
        guard let loadedURL else { return }
        stop()
        loadItem(url: loadedURL)
    }

    func play() {
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func seek(to seconds: Double) { seek(to: seconds, exactly: false) }

    /// `exactly` starts at the given time instead of wherever AVPlayer finds it quick to land.
    func seek(to seconds: Double, exactly: Bool) {
        let clampedSeconds = max(0, min(seconds, duration > 0 ? duration : seconds))
        let time = CMTime(seconds: clampedSeconds, preferredTimescale: 600)
        let tolerance = exactly ? CMTime.zero : .positiveInfinity
        pendingSeeks += 1
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pendingSeeks -= 1 }
        }
        currentTime = clampedSeconds
    }

    func stop() {
        RenderDiagnostics.record("player.stop")
        pause()
        player.seek(to: .zero)
        currentTime = 0
        isPlaying = false
    }

    func clear() {
        RenderDiagnostics.record("player.clear")
        stop()
        statusObservation = nil
        tearDownPlaybackEndedObserver()
        player.replaceCurrentItem(with: nil)
        loadedURL = nil
        isReady = false
        isScrubbing = false
        duration = 0
        currentTime = 0
    }

    private func addPeriodicTimeObserver() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        periodicTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            // Until a seek lands, the observer still reports the time it left.
            guard let self, isScrubbing == false, pendingSeeks == 0 else {
                return
            }
            RenderDiagnostics.record(isPlaying ? "player.tick" : "player.tickWhilePaused")

            let seconds = time.seconds
            if seconds.isFinite {
                currentTime = max(0, seconds)
            }
        }
    }

    private func removePeriodicTimeObserver() {
        guard let periodicTimeObserver else {
            return
        }

        player.removeTimeObserver(periodicTimeObserver)
        self.periodicTimeObserver = nil
    }

    private func tearDownPlaybackEndedObserver() {
        guard let playbackEndedObserver else {
            return
        }

        NotificationCenter.default.removeObserver(playbackEndedObserver)
        self.playbackEndedObserver = nil
    }
}
