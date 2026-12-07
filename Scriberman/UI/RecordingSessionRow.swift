import SwiftUI

struct RecordingSessionRow: View {
    let session: RecordingSession
    let onTranscribe: () -> Void
    let onRetry: () -> Void
    /// The line a search matched inside this session's transcript, when it was reached by search.
    /// Absent for a title match — there is no transcript hit to show — and for an unsearched list.
    var searchSnippet: SessionSearchSnippet? = nil
    @State private var isPulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(session.title)
                    .font(.headline)
                    .lineLimit(1)

                // The timestamp shares this line rather than taking one of its own. Its trailing
                // edge is the text column's, which ends where the accessory begins — and accessory
                // width varies with status, so timestamps are not aligned down the list. Accepted:
                // the rows sitting furthest from the edge are the ones carrying a button.
                HStack(spacing: 6) {
                    Text(sourceName)
                    Text("•")
                    Text(TimeFormatter.displayFormat(seconds: Float(session.duration)))
                    Spacer(minLength: 8)
                    Text(JobsViewModel.relativeTimestampText(for: session.createdAt))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                SessionTagLineView(tags: session.tags)

                if let searchSnippet {
                    SearchSnippetView(snippet: searchSnippet)
                }

                if session.screenCaptureWarning != nil {
                    Label("Screen recording failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                // A caveat, not a failure: capture dropped mid-recording and came back, so the
                // audio contains an interval of silence. Deliberately not the `.error` treatment —
                // the recording succeeded and its audio is usable. Independent of the screen
                // warning above, so a recording that hit both shows both.
                if session.wasCaptureInterrupted {
                    Label("Capture was interrupted and resumed", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                // One line for both conditions: a source that stopped partway and a write that
                // failed mean the same thing to a listener — an interval of the recording is
                // silence. Like the caveats above, not the `.error` treatment: the recording
                // succeeded and its audio is usable.
                if session.hasIncompleteCapturedAudio {
                    Label("Recorded, but some segments may be missing", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                // Video was captured but screen.mov could not be produced. screen-tmp.mov is kept
                // and recovery retries it, so this clears once a retry succeeds.
                if session.didScreenVideoFinalizationFail {
                    Label("Errors in screen recording occurred", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            // Fills, so the timestamp's trailing alignment has an edge to resolve against. This is
            // also what puts the accessory column against the row's right side without a Spacer.
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 8) {
                if !statusIndicatorBelongsInAccessory {
                    statusIndicator
                }
                accessory
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var sourceName: String {
        session.capturedAppName ?? "Microphone"
    }

    @ViewBuilder
    private var accessory: some View {
        switch session.status {
        case .recording:
            Circle()
                .fill(Color("StatusRecordingColor"))
                .frame(width: 8, height: 8)
                .opacity(isPulsing || reduceMotion ? 1.0 : 0.35)
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                    value: isPulsing
                )
                .onAppear {
                    isPulsing = true
                }

        case .recorded:
            // Right after Stop the live transcript is still being saved; offering Transcribe for
            // that second flashed a button that the saved transcript then took away.
            if session.isSavingLiveTranscript {
                workingIndicator
            } else {
                Button("Transcribe", action: onTranscribe)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

        case .converting, .transcribing, .retranscribing:
            workingIndicator

        case .done:
            statusIndicator

        case .error:
            HStack(spacing: 6) {
                statusIndicator
                Button("Retry", action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private var workingIndicator: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Text("Working")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusIndicatorBelongsInAccessory: Bool {
        switch session.status {
        case .done, .error:
            return true
        case .recording, .recorded, .converting, .transcribing, .retranscribing:
            return false
        }
    }

    private var statusIndicator: some View {
        StatusTagView(status: session.status)
    }

}
