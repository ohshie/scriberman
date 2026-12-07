import AppKit
import Foundation
import OSLog
import SwiftData

/// Counts SwiftUI body evaluations and the events that can cause them, in fixed windows.
///
/// A window whose busiest view evaluated its body at least `threshold` times is summarised; quieter
/// windows are dropped. Pure, so the windowing is testable without a clock or a logger.
struct RenderTally {
    struct Summary: Equatable {
        let seconds: Double
        let counts: [String: Int]

        /// Busiest first, then by name, so two summaries of the same counts read the same.
        var line: String {
            counts
                .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
        }
    }

    static let bodyPrefix = "body."

    let window: Double
    let threshold: Int
    private var windowStart: Double?
    private var counts: [String: Int] = [:]

    init(window: Double = 10, threshold: Int = 50) {
        self.window = window
        self.threshold = threshold
    }

    /// Records one event at `now` (seconds, any monotonic origin). Returns the previous window's
    /// summary when `now` closes a window that crossed the threshold.
    mutating func record(_ event: String, at now: Double) -> Summary? {
        var summary: Summary?
        if let start = windowStart, now - start >= window {
            let busiestBody = counts
                .filter { $0.key.hasPrefix(Self.bodyPrefix) }
                .map(\.value)
                .max() ?? 0
            if busiestBody >= threshold {
                summary = Summary(seconds: now - start, counts: counts)
            }
            counts = [:]
            windowStart = nil
        }
        if windowStart == nil {
            windowStart = now
        }
        counts[event, default: 0] += 1
        return summary
    }
}

/// Logs render storms: windows where a view re-evaluated its body far more often than an idle
/// window needs, with the saves and player events counted in the same window.
///
/// Read with `/usr/bin/log show --predicate 'subsystem == "Scriberman" AND category == "RenderDiagnostics"'`.
@MainActor
enum RenderDiagnostics {
    private static let logger = Logger(subsystem: "Scriberman", category: "RenderDiagnostics")
    private static var tally = RenderTally()
    private static var saveObserver: NSObjectProtocol?

    static func body(_ view: String) {
        record(RenderTally.bodyPrefix + view)
    }

    static func record(_ event: String) {
        guard let summary = tally.record(event, at: ProcessInfo.processInfo.systemUptime) else {
            return
        }
        logger.notice(
            "Render storm in \(String(format: "%.1f", summary.seconds), privacy: .public) s, app active=\(NSApp.isActive, privacy: .public) window visible=\(mainWindowVisible, privacy: .public): \(summary.line, privacy: .public)"
        )
    }

    /// Counts every SwiftData save by the entities it touched.
    static func start() {
        guard saveObserver == nil else { return }
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: nil,
            queue: .main
        ) { notification in
            let event = saveEvent(notification.userInfo)
            MainActor.assumeIsolated {
                record(event)
            }
        }
    }

    nonisolated static func saveEvent(_ userInfo: [AnyHashable: Any]?) -> String {
        var parts: [String] = []
        for key in [ModelContext.NotificationKey.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers] {
            guard let ids = userInfo?[key.rawValue] as? [PersistentIdentifier], !ids.isEmpty else {
                continue
            }
            let entities = Set(ids.map { $0.entityName }).sorted().joined(separator: "+")
            parts.append("\(key.rawValue.replacingOccurrences(of: "Identifiers", with: "")):\(entities)")
        }
        return parts.isEmpty ? "save.empty" : "save." + parts.joined(separator: ",")
    }

    private static var mainWindowVisible: Bool {
        NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.canBecomeMain }
    }
}
