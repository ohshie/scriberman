import SwiftUI

struct AudioPlayerBar: View {
    let viewModel: AudioPlayerViewModel
    let sessionHasAudio: Bool
    let mixdownURL: String?
    let onResumeScroll: (() -> Void)?

    @State private var previousMixdownURL: String?
    /// Whether the mixdown file exists, so the bar is about to have something to play. Checked when
    /// the URL changes, not on every body pass: the body runs on every playback tick.
    @State private var hasPlayableFile = false

    init(
        viewModel: AudioPlayerViewModel,
        sessionHasAudio: Bool,
        mixdownURL: String?,
        onResumeScroll: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.sessionHasAudio = sessionHasAudio
        self.mixdownURL = mixdownURL
        self.onResumeScroll = onResumeScroll
    }

    var body: some View {
        let _ = RenderDiagnostics.body("AudioPlayerBar")
        Group {
            // Nothing until there is something to play. The bar used to float a spinner and
            // "Getting recording ready…" over the recording, which is a progress report on a file
            // nobody asked for yet — the recording itself is what the window is showing.
            //
            // Once the file exists the bar stays while it loads, controls disabled. Removing it
            // for the load moved the detail's bottom edge on every switch between sessions.
            if Self.isShown(sessionHasAudio: sessionHasAudio, isReady: viewModel.isReady, hasPlayableFile: hasPlayableFile) {
                HStack(spacing: 12) {
                    readyContent
                }
                .disabled(!viewModel.isReady)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
        }
        .onAppear {
            RenderDiagnostics.record("playerBar.appear")
            previousMixdownURL = mixdownURL
            loadMixdownIfAvailable()
        }
        .onChange(of: mixdownURL) {
            previousMixdownURL = mixdownURL
            loadMixdownIfAvailable()
        }
    }

    /// Shown while there is audio to play, and while a file that exists is still loading.
    static func isShown(sessionHasAudio: Bool, isReady: Bool, hasPlayableFile: Bool) -> Bool {
        sessionHasAudio && (isReady || hasPlayableFile)
    }

    private var readyContent: some View {
        HStack(spacing: 12) {
            Button {
                if viewModel.isPlaying {
                    viewModel.pause()
                } else {
                    viewModel.play()
                }
            } label: {
                Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(viewModel.isPlaying ? "Pause" : "Play")

            Slider(
                value: Binding(
                    get: { viewModel.currentTime },
                    set: { viewModel.currentTime = $0 }
                ),
                in: 0...(viewModel.duration > 0 ? viewModel.duration : 1),
                onEditingChanged: { isEditing in
                    if isEditing {
                        viewModel.isScrubbing = true
                    } else {
                        viewModel.seek(to: viewModel.currentTime)
                        viewModel.isScrubbing = false
                    }
                }
            )
            .disabled(viewModel.duration <= 0)
            .accessibilityLabel("Playback position")
            .accessibilityValue(TimeFormatter.displayFormat(seconds: Float(viewModel.currentTime)))

            Text("\(TimeFormatter.displayFormat(seconds: Float(viewModel.currentTime))) / \(TimeFormatter.displayFormat(seconds: Float(viewModel.duration)))")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 86, alignment: .trailing)

            if let onResumeScroll {
                Button(action: onResumeScroll) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("Resume Transcript Auto-Scroll")
                .accessibilityLabel("Resume auto-scroll")
            }
        }
    }

    private func loadMixdownIfAvailable() {
        guard let mixdownURL, mixdownURL.isEmpty == false else {
            hasPlayableFile = false
            return
        }

        let url = URL(fileURLWithPath: mixdownURL)
        guard FileManager.default.fileExists(atPath: url.path) else {
            hasPlayableFile = false
            return
        }

        hasPlayableFile = true
        viewModel.load(url: url)
    }
}
