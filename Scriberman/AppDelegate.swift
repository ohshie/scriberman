import AppKit
import OSLog
import SwiftData

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    static let mainWindowSceneID = "main"
    var openMainWindow: (() -> Void)?
    weak var appState: AppState?
    var modelContext: ModelContext?
    /// Floating "Stop this recording?" panel for idle recordings.
    private let idleSessionPrompt = IdleSessionPromptController()
    /// Floating "Recording failed." panel for a recording that never started writing audio.
    private let recordingStartFailurePrompt = RecordingStartFailureController()
    /// Floating meeting-suggestion panel for calendar events.
    private let calendarSuggestionPanel = CalendarSuggestionPanelController()

    private weak var mainWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var lifecycleObserverTokens: [NSObjectProtocol] = []
    private let logger = Logger(subsystem: "Scriberman", category: "MenuBarFlow")

    // Test seams for lifecycle behavior.
    var isRecordingForLifecycleHandler: (() -> Bool)?
    var stopRecordingForLifecycleHandler: (() async -> Void)?
    var wakeCleanupHandler: (() -> Void)?
    // In-flight pre-sleep stop; didWake awaits it so wake cleanup can never
    // race the stop (design D3).
    private(set) var lifecycleStopTask: Task<Void, Never>?
    var terminationReplyHandler: (Bool) -> Void = { shouldTerminate in
        NSApp.reply(toApplicationShouldTerminate: shouldTerminate)
    }
    /// Finalization work quit waits for. Defaults to the app's finalizer; tests inject a fake.
    var recordingFinalizer: (any RecordingFinalizing)?
    /// How long quit waits for finalization. Work still running after it is resumed by recovery
    /// on the next launch (design D5).
    static let finalizationQuitTimeout: Duration = .seconds(15)

    func applicationDidFinishLaunching(_ notification: Notification) {
        RenderDiagnostics.start()
        registerLifecycleObservers()
    }

    func applicationWillTerminate(_ notification: Notification) {
        for token in lifecycleObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        lifecycleObserverTokens.removeAll()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard modelContext != nil else {
            return .terminateNow
        }

        let isRecording = isRecordingForLifecycle()
        let finalizer = recordingFinalizer ?? appState?.backgroundServices.recordingFinalizer
        guard isRecording || finalizer?.hasJobs == true else {
            return .terminateNow
        }

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            if isRecording {
                await stopRecordingForLifecycle()
            }
            // Stopping schedules the recording's finalization, so wait after it.
            if let finalizer, !(await finalizer.waitForAll(timeout: Self.finalizationQuitTimeout)) {
                logger.notice("Quitting with finalization still running; recovery resumes it on next launch.")
            }
            terminationReplyHandler(true)
        }
        return .terminateLater
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        syncStatusItemVisibilityFromSettings()
        ensureMainWindowVisibleIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let appState else {
            return true
        }

        if appState.requiredOnboardingStep != nil {
            logger.info("windowShouldClose onboarding incomplete -> terminate")
            NSApp.terminate(nil)
            return false
        }

        switch appState.menuBarSettings.closeAction {
        case .quit:
            logger.info("windowShouldClose closeAction=quit -> allow close")
            return true
        case .tray:
            logger.info("windowShouldClose closeAction=tray -> hideToTray")
            hideToTray(window: sender)
            return false
        case .ask:
            logger.info("windowShouldClose closeAction=ask -> showFirstTimeTrayAlert")
            showFirstTimeTrayAlert(window: sender)
            return false
        }
    }

    func hideToTray(window: NSWindow? = nil) {
        appState?.menuBarSettings.isInTrayMode = true
        ensureStatusItemVisible()
        let windowToHide = window ?? resolveMainWindow()
        windowToHide?.orderOut(nil)
        let changed = NSApp.setActivationPolicy(.accessory)
        logger.info(
            "hideToTray activationPolicyChanged=\(changed) currentPolicy=\(String(describing: NSApp.activationPolicy), privacy: .public)"
        )
    }

    func showMainWindow() {
        let changed = NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
        NSApp.activate()
        // A hidden or minimized window still exists. Request the scene only
        // when no main window is registered.
        if mainWindow == nil {
            openMainWindow?()
        }
        guard let window = resolveMainWindow() else {
            return
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        logger.info(
            "showMainWindow activationPolicyChanged=\(changed) currentPolicy=\(String(describing: NSApp.activationPolicy), privacy: .public)"
        )
        syncStatusItemVisibilityFromSettings()
    }

    private func showFirstTimeTrayAlert(window: NSWindow) {
        guard let appState else {
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Keep Scriberman in Menu Bar?"
        alert.informativeText = "Closing Scriberman can keep it running in the menu bar, or you can quit the app."
        alert.addButton(withTitle: "Keep in Menu Bar")
        alert.addButton(withTitle: "Quit Scriberman")

        let rememberCheckbox = NSButton(checkboxWithTitle: "Remember my choice", target: nil, action: nil)
        rememberCheckbox.state = .off
        alert.accessoryView = rememberCheckbox

        let response = alert.runModal()
        let keepInMenuBar = response == .alertFirstButtonReturn
        let shouldRemember = rememberCheckbox.state == .on

        appState.menuBarSettings.hasShownFirstTimeTrayAlert = true

        if shouldRemember {
            appState.menuBarSettings.closeAction = keepInMenuBar ? .tray : .quit
        }

        if keepInMenuBar {
            appState.menuBarSettings.isInTrayMode = true
            hideToTray(window: window)
        } else {
            NSApp.terminate(nil)
        }
    }

    func registerMainWindow(_ window: NSWindow) {
        window.tabbingMode = .disallowed
        window.delegate = self
        mainWindow = window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else {
            return
        }
        mainWindow = nil
    }

    private func resolveMainWindow() -> NSWindow? {
        mainWindow
    }

    private func ensureMainWindowVisibleIfNeeded() {
        guard let appState else {
            return
        }

        guard appState.menuBarSettings.isInTrayMode == false else {
            return
        }

        guard let window = resolveMainWindow() else {
            return
        }

        if window.isVisible == false {
            showMainWindow()
        }
    }

    func refreshStatusItemIcon() {
        guard statusItem != nil else { return }
        ensureStatusItemVisible()
    }

    private func syncStatusItemVisibilityFromSettings() {
        guard let appState else {
            return
        }

        if appState.menuBarSettings.isInTrayMode {
            ensureStatusItemVisible()
        } else {
            removeStatusItem()
        }
    }

    private func ensureStatusItemVisible() {
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.isVisible = true
            statusItem = item
            logger.info("Created NSStatusItem fallback")
        }

        guard let statusItem else {
            return
        }

        if let button = statusItem.button {
            let isDictating = appState?.dictationService.state == .listening
            let symbolName = isDictating ? "mic.fill" : "circle.fill"
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Scriberman")
            if isDictating {
                image?.isTemplate = false
                button.contentTintColor = .systemRed
            } else {
                image?.isTemplate = true
                button.contentTintColor = nil
            }
            button.image = image
            button.imagePosition = .imageOnly
            button.appearsDisabled = false
        }

        if statusItem.menu == nil {
            statusItem.menu = makeStatusMenu()
        } else if let menu = statusItem.menu {
            rebuildStatusMenu(menu)
        }
    }

    private func removeStatusItem() {
        guard let statusItem else {
            return
        }

        NSStatusBar.system.removeStatusItem(statusItem)
        self.statusItem = nil
        logger.info("Removed NSStatusItem")
    }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        rebuildStatusMenu(menu)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildStatusMenu(menu)
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        guard let appState else {
            addOpenAndQuitItems(to: menu)
            return
        }

        let coordinator = appState.captureCoordinator
        switch coordinator.phase {
        case .idle, .starting:
            appState.audioDeviceService.refreshDevices()
            appState.appAudioService.refreshRunningApps()
            addIdleItems(to: menu)
        case .recording, .paused, .stopping:
            for item in Self.recordingMenuItems(
                duration: coordinator.elapsedTime,
                isPaused: coordinator.phase == .paused,
                canPauseOrResume: coordinator.phase.canPauseOrResume,
                target: self
            ) {
                menu.addItem(item)
            }
            menu.addItem(.separator())
            addOpenAndQuitItems(to: menu)
        }
    }

    private func addIdleItems(to menu: NSMenu) {
        let startItem = NSMenuItem(
            title: "Start Recording",
            action: #selector(startQuickRecordingFromStatusItem),
            keyEquivalent: ""
        )
        startItem.target = self
        menu.addItem(startItem)

        let recordWithItem = NSMenuItem(title: "Record with…", action: nil, keyEquivalent: "")
        recordWithItem.submenu = makeRecordWithSubmenu()
        menu.addItem(recordWithItem)

        menu.addItem(.separator())
        addOpenAndQuitItems(to: menu)
    }

    /// The time line, pause or resume, and Stop Recording, for a recording that runs or is paused.
    /// While paused the time line shows the frozen time.
    static func recordingMenuItems(
        duration: TimeInterval,
        isPaused: Bool,
        canPauseOrResume: Bool,
        target: AnyObject?
    ) -> [NSMenuItem] {
        let time = TimeFormatter.displayFormat(seconds: Float(duration))
        let durationItem = NSMenuItem(
            title: isPaused ? "Paused: \(time)" : "Recording: \(time)",
            action: nil,
            keyEquivalent: ""
        )
        durationItem.isEnabled = false

        let pauseItem = NSMenuItem(
            title: ControlsCommands.pauseResumeTitle(isPaused: isPaused),
            action: canPauseOrResume ? #selector(pauseOrResumeRecordingFromStatusItem) : nil,
            keyEquivalent: ""
        )
        pauseItem.target = target
        pauseItem.isEnabled = canPauseOrResume

        let stopItem = NSMenuItem(
            title: "Stop Recording",
            action: #selector(stopRecordingFromStatusItem),
            keyEquivalent: ""
        )
        stopItem.target = target

        return [durationItem, pauseItem, stopItem]
    }

    private func addOpenAndQuitItems(to menu: NSMenu) {
        let openItem = NSMenuItem(
            title: "Open Scriberman",
            action: #selector(openScribermanFromStatusItem),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Scriberman",
            action: #selector(quitScribermanFromStatusItem),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func makeRecordWithSubmenu() -> NSMenu {
        let submenu = NSMenu()

        let micHeader = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        micHeader.isEnabled = false
        submenu.addItem(micHeader)

        if let appState {
            for device in appState.audioDeviceService.availableDevices {
                let item = NSMenuItem(
                    title: device.name,
                    action: #selector(selectMicrophoneFromStatusItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = device.uid
                item.state = appState.menuBarSettings.lastUsedMicUID == device.uid ? .on : .off
                submenu.addItem(item)
            }

            submenu.addItem(.separator())

            let appHeader = NSMenuItem(title: "App Audio", action: nil, keyEquivalent: "")
            appHeader.isEnabled = false
            submenu.addItem(appHeader)

            let noAppAudioItem = NSMenuItem(
                title: "No App Audio",
                action: #selector(selectNoAppAudioFromStatusItem),
                keyEquivalent: ""
            )
            noAppAudioItem.target = self
            noAppAudioItem.state = appState.menuBarSettings.lastUsedAppBundleID == nil ? .on : .off
            submenu.addItem(noAppAudioItem)

            for app in appState.appAudioService.runningApps {
                let item = NSMenuItem(
                    title: app.name,
                    action: #selector(selectAppAudioFromStatusItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = app.bundleID
                item.state = appState.menuBarSettings.lastUsedAppBundleID == app.bundleID ? .on : .off
                submenu.addItem(item)
            }
        }

        return submenu
    }

    private func startQuickRecording() {
        guard let appState, let modelContext else {
            logger.error("startQuickRecording missing appState or modelContext")
            return
        }

        Task {
            if case .success(let started) = await appState.captureCoordinator.quickStart(origin: .menuBar, context: modelContext) {
                appState.requestSession(.recording(started.session.id))
            }
        }
    }

    @objc
    private func startQuickRecordingFromStatusItem() {
        startQuickRecording()
    }

    @objc
    private func pauseOrResumeRecordingFromStatusItem() {
        guard let appState else {
            logger.error("pauseOrResumeRecordingFromStatusItem missing appState")
            return
        }

        Task {
            _ = await appState.captureCoordinator.pauseOrResume()
        }
    }

    @objc
    private func stopRecordingFromStatusItem() {
        guard let appState, let modelContext else {
            logger.error("stopRecordingFromStatusItem missing appState or modelContext")
            return
        }

        Task {
            if let session = await appState.captureCoordinator.stop(context: modelContext) {
                appState.requestSession(.recording(session.id))
            }
        }
    }

    @objc
    private func selectMicrophoneFromStatusItem(_ sender: NSMenuItem) {
        guard let appState else {
            return
        }

        appState.menuBarSettings.lastUsedMicUID = sender.representedObject as? String
    }

    @objc
    private func selectNoAppAudioFromStatusItem() {
        guard let appState else {
            return
        }

        appState.menuBarSettings.lastUsedAppBundleID = nil
    }

    @objc
    private func selectAppAudioFromStatusItem(_ sender: NSMenuItem) {
        guard let appState else {
            return
        }

        appState.menuBarSettings.lastUsedAppBundleID = sender.representedObject as? String
    }

    @objc
    private func openScribermanFromStatusItem() {
        DispatchQueue.main.async { [weak self] in
            self?.showMainWindow()
        }
    }

    @objc
    private func quitScribermanFromStatusItem() {
        NSApp.terminate(nil)
    }

    private func registerLifecycleObservers() {
        let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter

        let willSleepToken = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else {
                return
            }

            self.handleWillSleep()
        }

        let didWakeToken = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else {
                return
            }

            self.handleDidWake()
        }

        lifecycleObserverTokens = [willSleepToken, didWakeToken]
    }

    func handleWillSleep() {
        guard modelContext != nil, isRecordingForLifecycle() else {
            return
        }

        lifecycleStopTask = Task { @MainActor [weak self] in
            await self?.stopRecordingForLifecycle()
        }
    }

    func handleDidWake() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            // Settle the pre-sleep stop before examining state (design D3).
            await self.lifecycleStopTask?.value
            self.lifecycleStopTask = nil
            self.performWakeCleanup()
        }
    }

    private func performWakeCleanup() {
        wakeCleanupHandler?()
    }

    private func isRecordingForLifecycle() -> Bool {
        if let isRecordingForLifecycleHandler {
            return isRecordingForLifecycleHandler()
        }

        guard let appState else {
            return false
        }

        return appState.captureCoordinator.hasRecording
    }

    /// Connects the idle prompt's presentation and actions to the floating panel. Called
    /// once `appState` and `modelContext` are available.
    /// Keeps the controller's capture state and the suggestion panel in step with app state.
    /// Runs independently of any window, so the panel works with the main window closed.
    func wireCalendarSuggestions() {
        guard let appState else { return }
        let (isCaptureActive, suggestions) = withObservationTracking {
            (appState.isCaptureActive, appState.calendarSuggestions.visibleSuggestions)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.wireCalendarSuggestions()
            }
        }
        appState.calendarSuggestions.setCaptureActive(isCaptureActive)

        guard !suggestions.isEmpty else {
            calendarSuggestionPanel.hide()
            return
        }
        calendarSuggestionPanel.show(
            suggestions,
            onPrepare: { [weak self] id in
                Task { @MainActor [weak self] in
                    await self?.prepareCalendarSession(id)
                }
            },
            onDismiss: { [weak appState] id in
                appState?.calendarSuggestions.dismiss(id)
            }
        )
    }

    private func prepareCalendarSession(_ id: CalendarOccurrenceID) async {
        guard let appState else { return }
        var result = await appState.prepareCalendarSession(id)
        if case let .needsTitleReplacement(draftID, title) = result {
            NSApp.activate()
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Replace Session Title?"
            alert.informativeText = "Session will be named “\(title)”."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Keep Current")
            guard await runReplaceTitleAlert(alert) == .alertFirstButtonReturn else { return }
            result = await appState.confirmCalendarTitleReplacement(id, draftID: draftID)
        }
        guard result == .prepared else { return }
        appState.newSessionViewModel.refreshAudioDevicesOnPanelExpanded()
        appState.requestSession(.pending)
        showMainWindow()
    }

    /// Attaches the alert to the main window while it is on screen; with the window closed or in
    /// the menu bar, runs it on its own.
    private func runReplaceTitleAlert(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let window = resolveMainWindow(), window.isVisible, !window.isMiniaturized else {
            return alert.runModal()
        }
        return await alert.beginSheetModal(for: window)
    }

    func wireIdleSessionPrompt() {
        guard let appState else { return }
        let viewModel = appState.newSessionViewModel

        viewModel.onIdlePromptPresentationChanged = { [weak self] isVisible in
            guard let self else { return }
            guard isVisible else {
                idleSessionPrompt.hide()
                return
            }
            idleSessionPrompt.show(
                onStop: { [weak self] in
                    Task { @MainActor [weak self] in
                        await self?.appState?.newSessionViewModel.stopFromIdlePrompt()
                    }
                },
                onSnooze: { [weak self] duration in
                    Task { @MainActor [weak self] in
                        self?.appState?.newSessionViewModel.snoozeIdlePrompt(for: duration)
                    }
                }
            )
        }

        viewModel.onIdlePromptStopRequested = { [weak self] in
            guard let self, let modelContext else { return }
            _ = await self.appState?.captureCoordinator.stop(context: modelContext)
        }

        viewModel.onRecordingStartFailurePresentationChanged = { [weak self] isVisible in
            guard let self else { return }
            guard isVisible else {
                recordingStartFailurePrompt.hide()
                return
            }
            recordingStartFailurePrompt.show(
                onOpen: { [weak self] in
                    if let sessionID = self?.appState?.newSessionViewModel.failedStartSessionID {
                        self?.appState?.requestSession(.recording(sessionID))
                    }
                    self?.showMainWindow()
                    Task { @MainActor [weak self] in
                        self?.appState?.newSessionViewModel.dismissRecordingStartFailure()
                    }
                },
                onDismiss: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.appState?.newSessionViewModel.dismissRecordingStartFailure()
                    }
                }
            )
        }
    }

    private func stopRecordingForLifecycle() async {
        if let stopRecordingForLifecycleHandler {
            await stopRecordingForLifecycleHandler()
            return
        }

        guard let appState, let modelContext else {
            return
        }

        _ = await appState.captureCoordinator.stop(context: modelContext)
    }
}
