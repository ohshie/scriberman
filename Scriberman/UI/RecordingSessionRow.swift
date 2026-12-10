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
                    Text(JobsViewModel.listTimestampText(for: session.createdAt))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                SessionTagLineView(tags: session.tags)

                if let searchSnippet {
                    SearchSnippetView(snippet: searchSnippet)
                }

                caveatLabels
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

    /// The capture caveats, fading out over the day after the recording ends. Rows whose caveats
    /// have already gone get no timeline, so only recent rows re-evaluate, once a minute.
    @ViewBuilder
    private var caveatLabels: some View {
        let caveats = session.caveats
        if !caveats.isEmpty, caveatOpacity(at: .now) != nil {
            TimelineView(.everyMinute) { context in
                if let opacity = caveatOpacity(at: context.date) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(caveats, id: \.self) { caveat in
                            Label(caveat.text, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    .opacity(opacity)
                }
            }
        }
    }

    private func caveatOpacity(at now: Date) -> Double? {
        SessionCaveat.rowOpacity(
            recordingEnd: session.recordingEnd,
            now: now,
            isRecording: session.status == .recording
        )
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
