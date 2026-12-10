import Foundation

/// Something about how a recording was captured that a listener should know. None of them is a
/// failure: the recording succeeded and its audio is usable, so none of them borrows the `.error`
/// treatment. The list row shows them under the row and fades them out over the day after the
/// recording ends; the session view keeps them as a reminder at any age.
///
/// The order of the cases is the order they are shown in.
enum SessionCaveat: CaseIterable, Equatable {
    case screenRecordingFailed
    /// Capture dropped mid-recording and came back, so the audio contains an interval of silence.
    case captureInterrupted
    /// A source that stopped partway or a write that failed. Both mean the same thing to a
    /// listener, an interval of the recording is silence, so they share one line.
    case segmentsMayBeMissing
    /// Video was captured but screen.mov could not be produced. screen-tmp.mov is kept and
    /// recovery retries it, so this clears once a retry succeeds.
    case screenVideoFinalizationFailed

    var text: String {
        switch self {
        case .screenRecordingFailed: "Screen recording failed"
        case .captureInterrupted: "Capture was interrupted and resumed"
        case .segmentsMayBeMissing: "Recorded, but some segments may be missing"
        case .screenVideoFinalizationFailed: "Errors in screen recording occurred"
        }
    }

    /// How long after the recording ends its caveats take to fade out of the list.
    static let rowFadeDuration: TimeInterval = 24 * 60 * 60

    /// The opacity of a row's caveats at `now`: 1 at the end of the recording, falling linearly to
    /// 0 a day later, and `nil` from then on, when the row does not show them at all. Full while
    /// the recording is still running.
    static func rowOpacity(recordingEnd: Date, now: Date, isRecording: Bool) -> Double? {
        if isRecording {
            return 1
        }
        let elapsed = now.timeIntervalSince(recordingEnd)
        if elapsed >= rowFadeDuration {
            return nil
        }
        return min(1, 1 - elapsed / rowFadeDuration)
    }

    /// The session view's tooltip and accessibility label: the caveats one per line, or `nil` when
    /// there are none.
    static func reminderText(for caveats: [SessionCaveat]) -> String? {
        caveats.isEmpty ? nil : caveats.map(\.text).joined(separator: "\n")
    }

    /// The session view's popover: one line per caveat, in order. The screen caveat shows the full
    /// message the session saved, or its row text when that message is empty; every other caveat
    /// shows its row text.
    static func popoverLines(for caveats: [SessionCaveat], screenCaptureWarning: String?) -> [String] {
        caveats.map { caveat in
            if caveat == .screenRecordingFailed,
               let warning = screenCaptureWarning,
               !warning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return warning
            }
            return caveat.text
        }
    }
}

extension RecordingSession {
    /// This recording's caveats, in the order they are shown. The conditions are independent, so a
    /// recording that hit several shows all of them.
    var caveats: [SessionCaveat] {
        var caveats: [SessionCaveat] = []
        if screenCaptureWarning != nil {
            caveats.append(.screenRecordingFailed)
        }
        if wasCaptureInterrupted {
            caveats.append(.captureInterrupted)
        }
        if hasIncompleteCapturedAudio {
            caveats.append(.segmentsMayBeMissing)
        }
        if didScreenVideoFinalizationFail {
            caveats.append(.screenVideoFinalizationFailed)
        }
        return caveats
    }

    /// The lines of the session view's caveat popover.
    var caveatPopoverLines: [String] {
        SessionCaveat.popoverLines(for: caveats, screenCaptureWarning: screenCaptureWarning)
    }

    /// When the recording ended: the point its caveats start fading from.
    var recordingEnd: Date {
        createdAt.addingTimeInterval(duration)
    }
}
