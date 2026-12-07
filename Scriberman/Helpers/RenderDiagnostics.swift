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

/// Measures how long the main thread stays busy between waits for events.
///
/// The main run loop reports each wake and each return to waiting. Iterations separated by waits
/// shorter than `mergeGap` form one span, since a click is often handled over several iterations.
/// A span closes at the first wake after a longer wait, and is reported when its busy time reaches
/// `threshold`, with the events recorded during it. Pure, so it is testable without a run loop.
struct MainThreadBusyTracker {
    struct Span: Equatable {
        let busy: Double
        let wall: Double
        let counts: [String: Int]

        var line: String {
            let events = counts
                .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            return "busy \(String(format: "%.2f", busy)) s of \(String(format: "%.2f", wall)) s: \(events)"
        }
    }

    let mergeGap: Double
    let threshold: Double
    private var spanStart: Double?
    private var iterationStart: Double?
    private var lastSleep: Double?
    private var busy: Double = 0
    private var counts: [String: Int] = [:]

    init(mergeGap: Double = 0.05, threshold: Double = 0.25) {
        self.mergeGap = mergeGap
        self.threshold = threshold
    }

    /// The main thread woke at `now`. Returns the span this wake closes, when it was long enough.
    mutating func wake(at now: Double) -> Span? {
        var span: Span?
        if let start = spanStart, let slept = lastSleep, now - slept >= mergeGap {
            if busy >= threshold {
                span = Span(busy: busy, wall: slept - start, counts: counts)
            }
            spanStart = nil
            busy = 0
            counts = [:]
        }
        if spanStart == nil {
            spanStart = now
        }
        iterationStart = now
        return span
    }

    /// The main thread went back to waiting at `now`.
    mutating func sleep(at now: Double) {
        if let start = iterationStart {
            busy += now - start
        }
        iterationStart = nil
        lastSleep = now
    }

    mutating func record(_ event: String) {
        guard spanStart != nil else { return }
        counts[event, default: 0] += 1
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
    private static var busyTracker = MainThreadBusyTracker()
    private static var saveObserver: NSObjectProtocol?
    private static var runLoopObserver: CFRunLoopObserver?

    static func body(_ view: String) {
        record(RenderTally.bodyPrefix + view)
    }

    /// Logs `event` at once, so the log's timestamps mark the moments a slow action runs between,
    /// and counts it like `record(_:)`.
    static func milestone(_ event: String) {
        logger.notice("Milestone \(event, privacy: .public)")
        record(event)
    }

    static func record(_ event: String) {
        busyTracker.record(event)
        guard let summary = tally.record(event, at: ProcessInfo.processInfo.systemUptime) else {
            return
        }
        logger.notice(
            "Render storm in \(String(format: "%.1f", summary.seconds), privacy: .public) s, app active=\(NSApp.isActive, privacy: .public) window visible=\(mainWindowVisible, privacy: .public): \(summary.line, privacy: .public)"
        )
    }

    /// Counts every SwiftData save by the entities it touched, and watches the main run loop for
    /// spans of work long enough to notice.
    static func start() {
        startRunLoopObserver()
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

    private static func startRunLoopObserver() {
        guard runLoopObserver == nil else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = ProcessInfo.processInfo.systemUptime
            MainActor.assumeIsolated {
                if activity == .afterWaiting {
                    if let span = busyTracker.wake(at: now) {
                        logger.notice(
                            "Main thread \(span.line, privacy: .public), app active=\(NSApp.isActive, privacy: .public)"
                        )
                    }
                } else {
                    busyTracker.sleep(at: now)
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        runLoopObserver = observer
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
