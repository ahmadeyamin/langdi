// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LangdiCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = DictationController()
    private let updater = AppUpdater()
    private var statusItem: NSStatusItem!
    private var pillPanel: GlowPillPanel!
    private var settingsController: SettingsWindowController?
    private var isShuttingDown = false
    private var lastObservedPlacement: PillPlacement?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()

        pillPanel = GlowPillPanel(controller: controller)
        lastObservedPlacement = controller.settings.pillPlacement
        startStateObservation()

        Task {
            await controller.bootstrap()
            await controller.requestMicrophonePermissionIfNotDetermined()
            controller.refreshPermissions()
            updateStatusIcon()

            if !controller.settings.hasCompletedOnboarding {
                controller.settings.hasCompletedOnboarding = true
                openSettingsWindow(tab: .general)
            }

            updater.scheduleBackgroundCheckIfEnabled(controller.settings.automaticallyCheckForUpdates)
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.controller.refreshPermissions()
                self?.updateStatusIcon()
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.controller.phase == .listening || self.controller.phase == .finalizing {
                    self.controller.cancelDictation()
                }
            }
        }
        wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.controller.refreshPermissions()
                if self.controller.engineInfo != nil && !self.controller.isHotkeyTapActive {
                    self.controller.setupHotkeyMonitor()
                }
                self.updateStatusIcon()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettingsWindow(tab: .general)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        controller.shutdown()
    }

    // MARK: - Minimal Main Menu (enables ⌘W, ⌘M, ⌘Q, ⌘C/V/X/A/Z, ⌘F, ⌘, in accessory app)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Langdi")
        let aboutItem = NSMenuItem(title: "About Langdi", action: #selector(openAboutTab), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsMenuAction), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Langdi", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let findItem = NSMenuItem(title: "Search Models", action: #selector(focusModelsSearch), keyEquivalent: "f")
        findItem.target = self
        editMenu.addItem(findItem)
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Reactive State Observation

    private func startStateObservation() {
        guard !isShuttingDown else { return }
        withObservationTracking {
            _ = controller.phase
            _ = controller.isOverlayVisible
            _ = controller.settings.pillPlacement
            _ = updater.state
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.updateStatusIcon()
                self.pillPanel.updateVisibility()
                let placement = self.controller.settings.pillPlacement
                if self.lastObservedPlacement != placement {
                    self.lastObservedPlacement = placement
                    self.pillPanel.repositionIfVisible()
                }
                self.startStateObservation()
            }
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let (symbolName, baseDescription, tint): (String, String, NSColor?) = switch controller.phase {
        case .loading: ("hourglass", "Langdi loading", nil)
        case .listening: ("waveform.circle.fill", "Langdi listening", .systemRed)
        case .finalizing: ("ellipsis.circle", "Langdi refining", nil)
        case .downloading: ("arrow.down.circle", "Langdi downloading model", nil)
        case .error: ("exclamationmark.triangle", "Langdi error", .systemOrange)
        case .ready, .pasted, .copied: ("waveform", "Langdi ready", nil)
        }

        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        let baseImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: baseDescription)
        let configured = baseImage?.withSymbolConfiguration(config) ?? baseImage
        configured?.isTemplate = (tint == nil)
        button.image = configured
        button.contentTintColor = tint

        var tooltip = baseDescription
        if updater.isUpdateAvailable {
            tooltip += " · Update available"
        } else if !controller.isMicrophoneGranted || !controller.isAccessibilityGranted {
            tooltip += " · Finish setup in Settings"
        }
        button.toolTip = tooltip
    }

    // MARK: - NSMenuDelegate (minimal tray: Auto + downloaded languages only)

    func menuNeedsUpdate(_ menu: NSMenu) {
        controller.refreshPermissions()
        controller.refreshMemoryUsage()
        controller.refreshInstalledModelsState()
        menu.removeAllItems()

        let triggerVerb = controller.settings.triggerMode == .holdToTalk ? "Hold" : "Press"
        let statusTitle: String = switch controller.phase {
        case .loading: "Loading…"
        case .ready:
            String(
                format: "Ready · %@ %@ · %.0f MB",
                triggerVerb,
                controller.settings.hotkey.shortHint,
                controller.currentMemoryMB
            )
        case .listening: "Listening…"
        case .finalizing: "Refining…"
        case let .downloading(_, lang, p):
            "Downloading \(ModelCatalog.displayLabel(for: lang)) (\(Int((p * 100).rounded()))%)…"
        case .pasted: "Ready · Pasted"
        case .copied: "Copied (enable Accessibility to auto-paste)"
        case let .error(msg): "Error: \(truncated(msg, limit: 48))"
        }
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        if case let .available(release) = updater.state {
            let updateBanner = NSMenuItem(
                title: "Update Available (v\(release.version))…",
                action: #selector(openUpdatesTab),
                keyEquivalent: ""
            )
            updateBanner.target = self
            updateBanner.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)
            menu.addItem(updateBanner)
        } else if case let .readyToInstall(release, _, _) = updater.state {
            let installBanner = NSMenuItem(
                title: "Install Update v\(release.version)…",
                action: #selector(openUpdatesTab),
                keyEquivalent: ""
            )
            installBanner.target = self
            installBanner.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            menu.addItem(installBanner)
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Language"))

        let autoItem = NSMenuItem(title: "Auto", action: #selector(selectLanguageCode(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.representedObject = "auto"
        autoItem.state = controller.settings.selectedLanguage == "auto" ? .on : .off
        menu.addItem(autoItem)

        for code in controller.trayLanguages {
            let item = NSMenuItem(
                title: ModelCatalog.displayLabel(for: code),
                action: #selector(selectLanguageCode(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = code
            item.state = controller.settings.selectedLanguage.lowercased() == code.lowercased() ? .on : .off
            menu.addItem(item)
        }

        if controller.trayLanguages.isEmpty {
            let downloadLangs = NSMenuItem(
                title: "Download Languages…",
                action: #selector(openModelsTab),
                keyEquivalent: ""
            )
            downloadLangs.target = self
            menu.addItem(downloadLangs)
        }

        menu.addItem(.separator())

        let dictateItem = NSMenuItem(
            title: controller.phase == .listening ? "Stop Dictation" : "Start Dictation",
            action: #selector(toggleManualDictation),
            keyEquivalent: ""
        )
        dictateItem.subtitle = "\(triggerVerb) \(controller.settings.hotkey.shortHint)"
        dictateItem.target = self
        dictateItem.isEnabled = controller.engineInfo != nil
        menu.addItem(dictateItem)

        if let lastText = controller.lastDictationText, !lastText.isEmpty {
            let copyLast = NSMenuItem(
                title: "Copy Last Dictation",
                action: #selector(copyLastDictation),
                keyEquivalent: ""
            )
            copyLast.subtitle = truncated(lastText, limit: 42)
            copyLast.target = self
            menu.addItem(copyLast)
        }

        if !controller.history.isEmpty {
            let recentItem = NSMenuItem(title: "Recent Dictations", action: nil, keyEquivalent: "")
            let recentMenu = NSMenu(title: "Recent Dictations")
            for entry in controller.history.prefix(8) {
                let item = NSMenuItem(
                    title: truncated(entry.text, limit: 48),
                    action: #selector(copyHistoryEntry(_:)),
                    keyEquivalent: ""
                )
                item.subtitle = ModelCatalog.displayLabel(for: entry.language)
                item.representedObject = entry.text
                item.target = self
                recentMenu.addItem(item)
            }
            recentMenu.addItem(.separator())
            let openHist = NSMenuItem(title: "Open History…", action: #selector(openHistoryTab), keyEquivalent: "")
            openHist.target = self
            recentMenu.addItem(openHist)
            let clearHist = NSMenuItem(title: "Clear History", action: #selector(clearHistoryAction), keyEquivalent: "")
            clearHist.target = self
            recentMenu.addItem(clearHist)
            recentItem.submenu = recentMenu
            menu.addItem(recentItem)
        }

        if !controller.isMicrophoneGranted || !controller.isAccessibilityGranted {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Setup"))
            if !controller.isMicrophoneGranted {
                let micItem = NSMenuItem(title: "Grant Microphone…", action: #selector(grantMicrophone), keyEquivalent: "")
                micItem.target = self
                menu.addItem(micItem)
            }
            if !controller.isAccessibilityGranted {
                let axItem = NSMenuItem(title: "Grant Accessibility…", action: #selector(grantAccessibility), keyEquivalent: "")
                axItem.target = self
                menu.addItem(axItem)
            }
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsMenuAction), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let checkUpdatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdatesAction), keyEquivalent: "")
        checkUpdatesItem.target = self
        menu.addItem(checkUpdatesItem)

        let aboutItem = NSMenuItem(
            title: "About Langdi (v\(updater.currentVersion))",
            action: #selector(openAboutTab),
            keyEquivalent: ""
        )
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Langdi", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func selectLanguageCode(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        controller.setSelectedLanguage(code)
    }

    @objc private func grantAccessibility() { controller.requestAccessibilityPermission() }
    @objc private func grantMicrophone() { Task { await controller.requestMicrophonePermission() } }

    @objc private func toggleManualDictation() {
        if controller.phase == .listening {
            controller.stopAndTranscribe()
        } else {
            controller.startDictation()
        }
    }

    @objc private func copyLastDictation() {
        guard let text = controller.lastDictationText, !text.isEmpty else { return }
        copyToPasteboard(text)
    }

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, !text.isEmpty else { return }
        copyToPasteboard(text)
    }

    @objc private func clearHistoryAction() {
        controller.clearHistory()
    }

    @objc private func openSettingsMenuAction() {
        openSettingsWindow(tab: .general)
    }

    @objc private func openModelsTab() {
        openSettingsWindow(tab: .models)
    }

    @objc private func openHistoryTab() {
        openSettingsWindow(tab: .history)
    }

    @objc private func openAboutTab() {
        openSettingsWindow(tab: .about)
    }

    @objc private func openUpdatesTab() {
        openSettingsWindow(tab: .about)
    }

    @objc private func checkForUpdatesAction() {
        openSettingsWindow(tab: .about)
        Task {
            await updater.checkForUpdates(userInitiated: true)
        }
    }

    @objc private func focusModelsSearch() {
        openSettingsWindow(tab: .models)
        settingsController?.focusSearchField()
    }

    private func openSettingsWindow(tab: SettingsWindowController.Tab = .general) {
        if let wc = settingsController {
            wc.selectTab(tab)
            wc.showWindow(nil)
            wc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let wc = SettingsWindowController(controller: controller, updater: updater, initialTab: tab) { [weak self] in
            self?.settingsController = nil
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                MemoryUtilities.reclaimFreedMemory()
                self?.controller.refreshMemoryUsage()
            }
        }
        settingsController = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private func truncated(_ text: String, limit: Int) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }
}
