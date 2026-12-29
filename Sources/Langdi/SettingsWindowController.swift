// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LangdiCore
import ServiceManagement

/// Lightweight pure AppKit tabbed Settings window (zero SwiftUI / AttributeGraph RAM overhead).
/// Provides General, Models, History, and Updates & About panes with zero nested scroll views,
/// cell reuse, reactive `withObservationTracking` updates, and full VoiceOver accessibility.
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum Tab: Int, CaseIterable {
        case general = 0
        case models = 1
        case history = 2
        case about = 3
    }

    private let controller: DictationController
    private let updater: AppUpdater
    private let onClose: () -> Void

    private var isClosed = false
    private var periodicTimer: Timer?
    private var filteredPacks: [ModelPack] = []
    private var lastInstalledIDs: Set<String> = []
    private var lastActiveIDs: Set<String> = []
    private var lastDownloadKeys: Set<String> = []
    private var loadingPackIDs: Set<String> = []
    private var isTestDictationActive = false
    private var testDictationHistoryCountBefore = 0
    private var collapsibleConstraints: [ObjectIdentifier: [NSLayoutConstraint]] = [:]

    // Top chrome & tabs
    private var statusLabel: NSTextField!
    private var testButton: NSButton!
    private var tabControl: NSSegmentedControl!
    private var tabViews: [NSView] = []

    // Stack references for collapsible full-width views
    private var generalStack: NSStackView!
    private var memStack: NSStackView!
    private var modelsTopStack: NSStackView!
    private var updateStack: NSStackView!

    // General tab controls
    private var micIcon: NSImageView!
    private var micStatusLabel: NSTextField!
    private var micButton: NSButton!
    private var axIcon: NSImageView!
    private var axStatusLabel: NSTextField!
    private var axShowButton: NSButton!
    private var axButton: NSButton!
    private var imIcon: NSImageView!
    private var imStatusLabel: NSTextField!
    private var imDetailLabel: NSTextField!
    private var imButton: NSButton!

    private var testResultBox: NSBox!
    private var testResultLabel: NSTextField!
    private var testCopyButton: NSButton!
    private var lastTestResultText: String?

    private var langPopup: NSPopUpButton!
    private var hotkeyPopup: NSPopUpButton!
    private var triggerPopup: NSPopUpButton!
    private var hotkeyStatusLabel: NSTextField!
    private var autoDownloadCheck: NSButton!
    private var singleModelCheck: NSButton!
    private var idlePopup: NSPopUpButton!
    private var memoryLabel: NSTextField!
    private var freeNowButton: NSButton!
    private var contextCheck: NSButton!
    private var restoreClipCheck: NSButton!
    private var trailingSpaceCheck: NSButton!
    private var pillPopup: NSPopUpButton!
    private var livePreviewCheck: NSButton!
    private var loginCheck: NSButton!
    private var loginErrorLabel: NSTextField!

    // Models tab controls
    private var onboardingBanner: NSBox!
    private var onboardingLabel: NSTextField!
    private var modelsSummaryLabel: NSTextField!
    private var modelErrorLabel: NSTextField!
    private var searchField: NSSearchField!
    private var modelsTableView: NSTableView!
    private var modelsEmptyLabel: NSTextField!

    // History tab controls
    private var historySummaryLabel: NSTextField!
    private var clearHistoryButton: NSButton!
    private var historyTableView: NSTableView!
    private var historyEmptyLabel: NSTextField!
    private var lastHistoryIDs: [UUID] = []

    // Updates & About tab controls
    private var updateIconView: NSImageView!
    private var updateSpinner: NSProgressIndicator!
    private var updateStatusLabel: NSTextField!
    private var updateProgressBar: NSProgressIndicator!
    private var updatePrimaryButton: NSButton!
    private var updateSecondaryButton: NSButton!
    private var updateNotesScroll: NSScrollView!
    private var updateNotesTextView: NSTextView!
    private var autoUpdateCheck: NSButton!

    private static let idleOptions: [(String, Int)] = [
        ("30 seconds", 30),
        ("1 minute", 60),
        ("2 minutes", 120),
        ("5 minutes", 300),
        ("Never", 0)
    ]

    private static let modelCellID = NSUserInterfaceItemIdentifier("ModelPackCell")
    private static let historyCellID = NSUserInterfaceItemIdentifier("HistoryRowCell")

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    init(
        controller: DictationController,
        updater: AppUpdater,
        initialTab: Tab = .general,
        onClose: @escaping () -> Void
    ) {
        self.controller = controller
        self.updater = updater
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Langdi Settings"
        window.minSize = NSSize(width: 480, height: 480)
        window.maxSize = NSSize(width: 780, height: 960)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()

        super.init(window: window)
        window.delegate = self

        buildUI(in: window)
        selectTab(initialTab)
        reloadFilteredPacks()
        refreshAllUI()
        startObservingState()

        // Lightweight periodic timer ONLY for live memory readout and missing-permission polling.
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                self.controller.refreshMemoryUsage()
                if !self.controller.isMicrophoneGranted
                    || !self.controller.isAccessibilityGranted
                    || !self.controller.isInputMonitoringGranted {
                    self.controller.refreshPermissions()
                }
                self.refreshMemoryAndPermissionsUI()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        isClosed = true
        periodicTimer?.invalidate()
        periodicTimer = nil
        onClose()
    }

    func selectTab(_ tab: Tab) {
        tabControl?.selectedSegment = tab.rawValue
        for (idx, view) in tabViews.enumerated() {
            view.isHidden = (idx != tab.rawValue)
        }
        if tab == .models {
            modelsTableView?.sizeLastColumnToFit()
        } else if tab == .history {
            historyTableView?.sizeLastColumnToFit()
        }
    }

    func focusSearchField() {
        selectTab(.models)
        window?.makeFirstResponder(searchField)
    }

    // MARK: - Reactive State Observation

    private func startObservingState() {
        guard !isClosed else { return }
        withObservationTracking {
            _ = controller.phase
            _ = controller.installedPackIDs
            _ = controller.activePackIDs
            _ = controller.downloadProgress
            _ = controller.modelError
            _ = controller.hotkeyStatus
            _ = controller.history
            _ = controller.settings
            _ = controller.isMicrophoneGranted
            _ = controller.isAccessibilityGranted
            _ = controller.isInputMonitoringGranted
            _ = updater.state
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                self.handleObservedStateChange()
                self.startObservingState()
            }
        }
    }

    private func handleObservedStateChange() {
        // Capture inline test dictation result when started via Settings "Test Dictation" button.
        if isTestDictationActive,
           controller.phase != .listening,
           controller.phase != .finalizing,
           !isDownloadingPhase {
            isTestDictationActive = false
            if controller.history.count > testDictationHistoryCountBefore,
               let latest = controller.history.first {
                lastTestResultText = latest.text
            }
        }

        let installedChanged = controller.installedPackIDs != lastInstalledIDs
        let activeChanged = controller.activePackIDs != lastActiveIDs
        let currentDownloadKeys = Set(controller.downloadProgress.keys)
        let downloadKeysChanged = currentDownloadKeys != lastDownloadKeys

        if installedChanged {
            reloadFilteredPacks()
        } else if activeChanged || downloadKeysChanged {
            lastActiveIDs = controller.activePackIDs
            lastDownloadKeys = currentDownloadKeys
            updateVisibleModelCellsInPlace()
        } else if !currentDownloadKeys.isEmpty {
            updateVisibleModelCellsInPlace()
        }

        let historyIDs = controller.history.map(\.id)
        if historyIDs != lastHistoryIDs {
            lastHistoryIDs = historyIDs
            historyTableView?.reloadData()
        }

        refreshAllUI()
    }

    private var isDownloadingPhase: Bool {
        if case .downloading = controller.phase { return true }
        return false
    }

    // MARK: - Build UI

    private func buildUI(in window: NSWindow) {
        let root = NSView(frame: window.contentView!.bounds)
        root.translatesAutoresizingMaskIntoConstraints = true
        root.autoresizingMask = [.width, .height]
        window.contentView = root

        // Top Header Bar (icon + title/subtitle pinned flush left, Test Dictation pinned flush right)
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 10
        header.translatesAutoresizingMaskIntoConstraints = false

        let appIconView = NSImageView()
        appIconView.image = NSApp.applicationIconImage
        appIconView.imageScaling = .scaleProportionallyUpOrDown
        appIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            appIconView.widthAnchor.constraint(equalToConstant: 36),
            appIconView.heightAnchor.constraint(equalToConstant: 36)
        ])

        let titleCol = NSStackView()
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 1
        titleCol.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let title = NSTextField(labelWithString: "Langdi")
        title.font = .systemFont(ofSize: 16, weight: .semibold)

        statusLabel = NSTextField(labelWithString: "Ready")
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleCol.addArrangedSubview(title)
        titleCol.addArrangedSubview(statusLabel)

        testButton = NSButton(title: "Test Dictation", target: self, action: #selector(toggleTestDictation))
        testButton.bezelStyle = .rounded
        testButton.setAccessibilityLabel("Test dictation without pasting into another app")
        testButton.setContentHuggingPriority(.required, for: .horizontal)
        testButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        header.addView(appIconView, in: .leading)
        header.addView(titleCol, in: .leading)
        header.addView(testButton, in: .trailing)

        // Tab Bar
        tabControl = NSSegmentedControl(
            labels: ["General", "Models", "History", "Updates & About"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(tabChanged)
        )
        tabControl.segmentStyle = .automatic
        tabControl.setAccessibilityLabel("Settings sections")
        tabControl.translatesAutoresizingMaskIntoConstraints = false

        let topSeparator = NSBox()
        topSeparator.boxType = .separator
        topSeparator.translatesAutoresizingMaskIntoConstraints = false

        let tabContainer = NSView()
        tabContainer.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(header)
        root.addSubview(tabControl)
        root.addSubview(topSeparator)
        root.addSubview(tabContainer)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            tabControl.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            tabControl.centerXAnchor.constraint(equalTo: root.centerXAnchor),

            topSeparator.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 10),
            topSeparator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topSeparator.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            tabContainer.topAnchor.constraint(equalTo: topSeparator.bottomAnchor),
            tabContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        let generalView = buildGeneralTab()
        let modelsView = buildModelsTab()
        let historyView = buildHistoryTab()
        let aboutView = buildAboutTab()
        tabViews = [generalView, modelsView, historyView, aboutView]

        for view in tabViews {
            view.translatesAutoresizingMaskIntoConstraints = false
            tabContainer.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: tabContainer.topAnchor),
                view.leadingAnchor.constraint(equalTo: tabContainer.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: tabContainer.trailingAnchor),
                view.bottomAnchor.constraint(equalTo: tabContainer.bottomAnchor)
            ])
        }
    }

    // MARK: - Tab 0: General

    private func buildGeneralTab() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        generalStack = stack

        // Inline Test Dictation preview card (collapsible, hidden until user clicks Test Dictation)
        testResultBox = NSBox()
        testResultBox.boxType = .custom
        testResultBox.cornerRadius = 8
        testResultBox.borderWidth = 1
        testResultBox.borderColor = .separatorColor
        testResultBox.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.08)
        testResultBox.contentViewMargins = NSSize(width: 10, height: 8)
        testResultBox.translatesAutoresizingMaskIntoConstraints = false

        let testRow = NSStackView()
        testRow.orientation = .horizontal
        testRow.alignment = .centerY
        testRow.spacing = 8
        testRow.translatesAutoresizingMaskIntoConstraints = false

        testResultLabel = NSTextField(wrappingLabelWithString: "")
        testResultLabel.font = .systemFont(ofSize: 12)
        testResultLabel.maximumNumberOfLines = 3
        testResultLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        testResultLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        testCopyButton = NSButton(title: "Copy", target: self, action: #selector(copyTestResult))
        testCopyButton.controlSize = .small
        testCopyButton.bezelStyle = .rounded
        testCopyButton.setAccessibilityLabel("Copy test dictation result")
        testCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        testCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        testRow.addView(testResultLabel, in: .leading)
        testRow.addView(testCopyButton, in: .trailing)
        let testContent = testResultBox.contentView!
        testContent.addSubview(testRow)
        NSLayoutConstraint.activate([
            testRow.topAnchor.constraint(equalTo: testContent.topAnchor, constant: 2),
            testRow.leadingAnchor.constraint(equalTo: testContent.leadingAnchor, constant: 2),
            testRow.trailingAnchor.constraint(equalTo: testContent.trailingAnchor, constant: -2),
            testRow.bottomAnchor.constraint(equalTo: testContent.bottomAnchor, constant: -2)
        ])
        stack.addArrangedSubview(testResultBox)
        setCollapsible(testResultBox, visible: false, in: stack)

        // Permissions Box
        let permStack = makeBoxStack(title: "Permissions", in: stack)
        let micRow = makePermissionRow(
            title: "Microphone",
            detail: "Required to capture your voice locally.",
            buttonAccessibilityLabel: "Open Microphone Settings",
            action: #selector(requestMic)
        )
        micIcon = micRow.icon
        micStatusLabel = micRow.status
        micButton = micRow.button
        addFullWidth(micRow.view, to: permStack)

        let axRow = makePermissionRow(
            title: "Accessibility",
            detail: "Auto-paste dictated text at your cursor.",
            extraButtonTitle: "Show App",
            extraButtonTooltip: "Reveal Langdi.app in Finder if you need to drag it into Privacy & Security → Accessibility.",
            extraButtonAccessibilityLabel: "Reveal Langdi in Finder",
            extraAction: #selector(showApp),
            buttonAccessibilityLabel: "Open Accessibility Settings",
            action: #selector(requestAX)
        )
        axIcon = axRow.icon
        axStatusLabel = axRow.status
        axShowButton = axRow.extraButton
        axButton = axRow.button
        addFullWidth(axRow.view, to: permStack)

        let imRow = makePermissionRow(
            title: "Input Monitoring",
            detail: "Optional — not needed for ⌥␣.",
            buttonAccessibilityLabel: "Open Input Monitoring Settings",
            action: #selector(requestIM)
        )
        imIcon = imRow.icon
        imStatusLabel = imRow.status
        imDetailLabel = imRow.detail
        imButton = imRow.button
        addFullWidth(imRow.view, to: permStack)

        // Dictation & Shortcut Box
        let dictStack = makeBoxStack(title: "Dictation & Shortcut", in: stack)

        langPopup = NSPopUpButton()
        langPopup.target = self
        langPopup.action = #selector(changeLanguage)
        addLabeledRow("Language", control: langPopup, to: dictStack)

        hotkeyPopup = NSPopUpButton()
        for choice in HotkeyChoice.allCases {
            hotkeyPopup.addItem(withTitle: choice.displayName)
            hotkeyPopup.lastItem?.representedObject = choice.rawValue
        }
        hotkeyPopup.target = self
        hotkeyPopup.action = #selector(changeHotkey)
        addLabeledRow("Shortcut", control: hotkeyPopup, to: dictStack)

        triggerPopup = NSPopUpButton()
        for mode in TriggerMode.allCases {
            triggerPopup.addItem(withTitle: mode.displayName)
            triggerPopup.lastItem?.representedObject = mode.rawValue
        }
        triggerPopup.target = self
        triggerPopup.action = #selector(changeTrigger)
        addLabeledRow("Trigger Mode", control: triggerPopup, to: dictStack)

        hotkeyStatusLabel = NSTextField(labelWithString: "")
        hotkeyStatusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        hotkeyStatusLabel.lineBreakMode = .byTruncatingTail
        addLabeledRow("Shortcut Status", control: hotkeyStatusLabel, to: dictStack)

        autoDownloadCheck = makeCheckbox("Auto-download missing language packs when speaking", action: #selector(toggleAutoDownload))
        contextCheck = makeCheckbox("Use active window title for accuracy biasing", action: #selector(toggleContext))
        restoreClipCheck = makeCheckbox("Restore clipboard after pasting", action: #selector(toggleRestoreClip))
        trailingSpaceCheck = makeCheckbox("Add trailing space after pasted text", action: #selector(toggleTrailingSpace))
        for cb in [autoDownloadCheck!, contextCheck!, restoreClipCheck!, trailingSpaceCheck!] {
            dictStack.addArrangedSubview(cb)
        }

        // Memory, Overlay & Startup Box
        let memSectionStack = makeBoxStack(title: "Memory, Overlay & Startup", in: stack)
        memStack = memSectionStack

        idlePopup = NSPopUpButton()
        for (title, seconds) in Self.idleOptions {
            idlePopup.addItem(withTitle: title)
            idlePopup.lastItem?.tag = seconds
        }
        idlePopup.target = self
        idlePopup.action = #selector(changeIdleUnload)
        addLabeledRow("Unload idle model after", control: idlePopup, to: memSectionStack)

        let memRow = NSStackView()
        memRow.orientation = .horizontal
        memRow.alignment = .centerY
        memRow.spacing = 8
        memoryLabel = NSTextField(labelWithString: "Memory: -- MB · 0 loaded")
        memoryLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        memoryLabel.textColor = .secondaryLabelColor
        freeNowButton = NSButton(title: "Free Memory Now", target: self, action: #selector(freeMemory))
        freeNowButton.controlSize = .small
        freeNowButton.bezelStyle = .rounded
        memRow.addView(memoryLabel, in: .leading)
        memRow.addView(freeNowButton, in: .trailing)
        addFullWidth(memRow, to: memSectionStack)

        singleModelCheck = makeCheckbox("Keep only 1 language model in RAM", action: #selector(toggleSingleModel))
        memSectionStack.addArrangedSubview(singleModelCheck)

        pillPopup = NSPopUpButton()
        for p in PillPlacement.allCases {
            pillPopup.addItem(withTitle: p.displayName)
            pillPopup.lastItem?.representedObject = p.rawValue
        }
        pillPopup.target = self
        pillPopup.action = #selector(changePillPlacement)
        addLabeledRow("Glow Pill Position", control: pillPopup, to: memSectionStack)

        livePreviewCheck = makeCheckbox("Show live streaming words inside pill", action: #selector(toggleLivePreview))
        loginCheck = makeCheckbox("Launch Langdi at login", action: #selector(toggleLogin))
        memSectionStack.addArrangedSubview(livePreviewCheck)
        memSectionStack.addArrangedSubview(loginCheck)

        loginErrorLabel = NSTextField(wrappingLabelWithString: "")
        loginErrorLabel.font = .systemFont(ofSize: 11)
        loginErrorLabel.textColor = .systemOrange
        loginErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        memSectionStack.addArrangedSubview(loginErrorLabel)
        setCollapsible(loginErrorLabel, visible: false, in: memSectionStack)

        doc.addSubview(stack)
        scroll.documentView = doc

        NSLayoutConstraint.activate([
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor)
        ])

        return scroll
    }

    // MARK: - Tab 1: Models (Zero Nested ScrollViews!)

    private func buildModelsTab() -> NSView {
        let container = NSView()

        let topStack = NSStackView()
        topStack.orientation = .vertical
        topStack.alignment = .leading
        topStack.spacing = 8
        topStack.translatesAutoresizingMaskIntoConstraints = false
        modelsTopStack = topStack

        // 0-Model Onboarding Banner (collapsible)
        onboardingBanner = NSBox()
        onboardingBanner.boxType = .custom
        onboardingBanner.cornerRadius = 8
        onboardingBanner.borderWidth = 1
        onboardingBanner.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.35)
        onboardingBanner.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.08)
        onboardingBanner.contentViewMargins = NSSize(width: 10, height: 8)
        onboardingBanner.translatesAutoresizingMaskIntoConstraints = false
        onboardingLabel = NSTextField(wrappingLabelWithString: "")
        onboardingLabel.font = .systemFont(ofSize: 12)
        onboardingLabel.translatesAutoresizingMaskIntoConstraints = false
        let bannerContent = onboardingBanner.contentView!
        bannerContent.addSubview(onboardingLabel)
        NSLayoutConstraint.activate([
            onboardingLabel.topAnchor.constraint(equalTo: bannerContent.topAnchor, constant: 2),
            onboardingLabel.leadingAnchor.constraint(equalTo: bannerContent.leadingAnchor, constant: 2),
            onboardingLabel.trailingAnchor.constraint(equalTo: bannerContent.trailingAnchor, constant: -2),
            onboardingLabel.bottomAnchor.constraint(equalTo: bannerContent.bottomAnchor, constant: -2)
        ])
        topStack.addArrangedSubview(onboardingBanner)
        setCollapsible(onboardingBanner, visible: false, in: topStack)

        let summaryRow = NSStackView()
        summaryRow.orientation = .horizontal
        summaryRow.alignment = .centerY
        summaryRow.spacing = 8
        modelsSummaryLabel = NSTextField(labelWithString: "")
        modelsSummaryLabel.font = .systemFont(ofSize: 12)
        modelsSummaryLabel.textColor = .secondaryLabelColor
        let openFolderBtn = NSButton(title: "Open Models Folder", target: self, action: #selector(openModelsFolder))
        openFolderBtn.controlSize = .small
        openFolderBtn.bezelStyle = .rounded
        summaryRow.addView(modelsSummaryLabel, in: .leading)
        summaryRow.addView(openFolderBtn, in: .trailing)
        addFullWidth(summaryRow, to: topStack)

        modelErrorLabel = NSTextField(wrappingLabelWithString: "")
        modelErrorLabel.font = .systemFont(ofSize: 11.5)
        modelErrorLabel.textColor = .systemRed
        modelErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        topStack.addArrangedSubview(modelErrorLabel)
        setCollapsible(modelErrorLabel, visible: false, in: topStack)

        searchField = NSSearchField()
        searchField.placeholderString = "Search 75+ languages (e.g. Bengali, Hindi, Arabic, Japanese)…"
        searchField.setAccessibilityLabel("Search language models")
        searchField.delegate = self
        addFullWidth(searchField, to: topStack)

        let tableScroll = NSScrollView()
        tableScroll.hasVerticalScroller = true
        tableScroll.borderType = .bezelBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        modelsTableView = NSTableView()
        modelsTableView.headerView = nil
        modelsTableView.rowHeight = 50
        modelsTableView.intercellSpacing = NSSize(width: 0, height: 0)
        modelsTableView.selectionHighlightStyle = .none
        modelsTableView.usesAlternatingRowBackgroundColors = true
        modelsTableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let col = NSTableColumn(identifier: Self.modelCellID)
        col.resizingMask = .autoresizingMask
        col.minWidth = 240
        modelsTableView.addTableColumn(col)
        modelsTableView.dataSource = self
        modelsTableView.delegate = self
        modelsTableView.setAccessibilityLabel("Available language packs")
        tableScroll.documentView = modelsTableView

        modelsEmptyLabel = NSTextField(labelWithString: "No matching languages")
        modelsEmptyLabel.font = .systemFont(ofSize: 13)
        modelsEmptyLabel.textColor = .secondaryLabelColor
        modelsEmptyLabel.isHidden = true
        modelsEmptyLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(topStack)
        container.addSubview(tableScroll)
        container.addSubview(modelsEmptyLabel)

        NSLayoutConstraint.activate([
            topStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            topStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            topStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            tableScroll.topAnchor.constraint(equalTo: topStack.bottomAnchor, constant: 10),
            tableScroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            tableScroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            tableScroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),

            modelsEmptyLabel.centerXAnchor.constraint(equalTo: tableScroll.centerXAnchor),
            modelsEmptyLabel.centerYAnchor.constraint(equalTo: tableScroll.centerYAnchor)
        ])

        return container
    }

    // MARK: - Tab 2: History

    private func buildHistoryTab() -> NSView {
        let container = NSView()

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.translatesAutoresizingMaskIntoConstraints = false

        historySummaryLabel = NSTextField(labelWithString: "Recent Dictations")
        historySummaryLabel.font = .systemFont(ofSize: 12)
        historySummaryLabel.textColor = .secondaryLabelColor

        clearHistoryButton = NSButton(title: "Clear History", target: self, action: #selector(clearHistoryAction))
        clearHistoryButton.controlSize = .small
        clearHistoryButton.bezelStyle = .rounded

        topRow.addView(historySummaryLabel, in: .leading)
        topRow.addView(clearHistoryButton, in: .trailing)

        let tableScroll = NSScrollView()
        tableScroll.hasVerticalScroller = true
        tableScroll.borderType = .bezelBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        historyTableView = NSTableView()
        historyTableView.headerView = nil
        historyTableView.rowHeight = 58
        historyTableView.intercellSpacing = NSSize(width: 0, height: 0)
        historyTableView.selectionHighlightStyle = .none
        historyTableView.usesAlternatingRowBackgroundColors = true
        historyTableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let col = NSTableColumn(identifier: Self.historyCellID)
        col.resizingMask = .autoresizingMask
        col.minWidth = 240
        historyTableView.addTableColumn(col)
        historyTableView.dataSource = self
        historyTableView.delegate = self
        historyTableView.setAccessibilityLabel("Recent dictations")
        tableScroll.documentView = historyTableView

        historyEmptyLabel = NSTextField(wrappingLabelWithString: "No dictations yet.\nUse your shortcut anywhere on your Mac to transcribe.")
        historyEmptyLabel.alignment = .center
        historyEmptyLabel.font = .systemFont(ofSize: 13)
        historyEmptyLabel.textColor = .secondaryLabelColor
        historyEmptyLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(topRow)
        container.addSubview(tableScroll)
        container.addSubview(historyEmptyLabel)

        NSLayoutConstraint.activate([
            topRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            topRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            topRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            tableScroll.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 10),
            tableScroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            tableScroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            tableScroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),

            historyEmptyLabel.centerXAnchor.constraint(equalTo: tableScroll.centerXAnchor),
            historyEmptyLabel.centerYAnchor.constraint(equalTo: tableScroll.centerYAnchor),
            historyEmptyLabel.widthAnchor.constraint(lessThanOrEqualTo: tableScroll.widthAnchor, constant: -40)
        ])

        return container
    }

    // MARK: - Tab 3: Updates & About

    private func buildAboutTab() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Identity Row
        let idRow = NSStackView()
        idRow.orientation = .horizontal
        idRow.alignment = .centerY
        idRow.spacing = 12

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 48),
            icon.heightAnchor.constraint(equalToConstant: 48)
        ])

        let idCol = NSStackView()
        idCol.orientation = .vertical
        idCol.alignment = .leading
        idCol.spacing = 2
        let appName = NSTextField(labelWithString: "Langdi")
        appName.font = .systemFont(ofSize: 16, weight: .semibold)
        let versionLbl = NSTextField(labelWithString: "Version \(updater.currentVersion) · Local on-device speech-to-text")
        versionLbl.font = .systemFont(ofSize: 12)
        versionLbl.textColor = .secondaryLabelColor
        idCol.addArrangedSubview(appName)
        idCol.addArrangedSubview(versionLbl)
        idRow.addView(icon, in: .leading)
        idRow.addView(idCol, in: .leading)
        addFullWidth(idRow, to: stack)

        // Software Updates Box
        let updStack = makeBoxStack(title: "Software Updates", in: stack)
        updateStack = updStack

        // Plain NSView container so wrapping status text spans full width next to icon/spinner cleanly.
        let updateStatusRow = NSView()
        updateStatusRow.translatesAutoresizingMaskIntoConstraints = false

        updateIconView = NSImageView()
        updateIconView.imageScaling = .scaleProportionallyDown
        updateIconView.translatesAutoresizingMaskIntoConstraints = false

        updateSpinner = NSProgressIndicator()
        updateSpinner.style = .spinning
        updateSpinner.controlSize = .small
        updateSpinner.isDisplayedWhenStopped = false
        updateSpinner.isHidden = true
        updateSpinner.translatesAutoresizingMaskIntoConstraints = false

        updateStatusLabel = NSTextField(wrappingLabelWithString: "")
        updateStatusLabel.font = .systemFont(ofSize: 12.5)
        updateStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        updateStatusRow.addSubview(updateIconView)
        updateStatusRow.addSubview(updateSpinner)
        updateStatusRow.addSubview(updateStatusLabel)
        NSLayoutConstraint.activate([
            updateIconView.leadingAnchor.constraint(equalTo: updateStatusRow.leadingAnchor),
            updateIconView.centerYAnchor.constraint(equalTo: updateStatusRow.centerYAnchor),
            updateIconView.widthAnchor.constraint(equalToConstant: 16),
            updateIconView.heightAnchor.constraint(equalToConstant: 16),

            updateSpinner.leadingAnchor.constraint(equalTo: updateStatusRow.leadingAnchor),
            updateSpinner.centerYAnchor.constraint(equalTo: updateStatusRow.centerYAnchor),
            updateSpinner.widthAnchor.constraint(equalToConstant: 16),
            updateSpinner.heightAnchor.constraint(equalToConstant: 16),

            updateStatusLabel.leadingAnchor.constraint(equalTo: updateIconView.trailingAnchor, constant: 8),
            updateStatusLabel.trailingAnchor.constraint(equalTo: updateStatusRow.trailingAnchor),
            updateStatusLabel.topAnchor.constraint(equalTo: updateStatusRow.topAnchor),
            updateStatusLabel.bottomAnchor.constraint(equalTo: updateStatusRow.bottomAnchor),
            updateStatusRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 18)
        ])
        addFullWidth(updateStatusRow, to: updStack)

        updateProgressBar = NSProgressIndicator()
        updateProgressBar.style = .bar
        updateProgressBar.isIndeterminate = false
        updateProgressBar.minValue = 0
        updateProgressBar.maxValue = 1
        updateProgressBar.translatesAutoresizingMaskIntoConstraints = false
        updStack.addArrangedSubview(updateProgressBar)
        setCollapsible(updateProgressBar, visible: false, in: updStack)

        let updateBtnRow = NSStackView()
        updateBtnRow.orientation = .horizontal
        updateBtnRow.alignment = .centerY
        updateBtnRow.spacing = 8
        updatePrimaryButton = NSButton(title: "Check for Updates", target: self, action: #selector(updatePrimaryAction))
        updatePrimaryButton.bezelStyle = .rounded
        updateSecondaryButton = NSButton(title: "Release Page", target: self, action: #selector(updateSecondaryAction))
        updateSecondaryButton.bezelStyle = .rounded
        updateSecondaryButton.isHidden = true
        updateBtnRow.addView(updatePrimaryButton, in: .leading)
        updateBtnRow.addView(updateSecondaryButton, in: .leading)
        addFullWidth(updateBtnRow, to: updStack)

        updateNotesScroll = NSScrollView()
        updateNotesScroll.hasVerticalScroller = true
        updateNotesScroll.borderType = .bezelBorder
        updateNotesScroll.translatesAutoresizingMaskIntoConstraints = false
        updateNotesScroll.heightAnchor.constraint(equalToConstant: 110).isActive = true

        updateNotesTextView = NSTextView()
        updateNotesTextView.isEditable = false
        updateNotesTextView.isSelectable = true
        updateNotesTextView.font = .systemFont(ofSize: 11.5)
        updateNotesTextView.textContainerInset = NSSize(width: 6, height: 6)
        updateNotesTextView.autoresizingMask = [.width]
        updateNotesScroll.documentView = updateNotesTextView
        updStack.addArrangedSubview(updateNotesScroll)
        setCollapsible(updateNotesScroll, visible: false, in: updStack)

        autoUpdateCheck = makeCheckbox("Automatically check for updates", action: #selector(toggleAutoUpdate))
        updStack.addArrangedSubview(autoUpdateCheck)

        // Legal & Open Source Box
        let legalStack = makeBoxStack(title: "Open Source & Privacy", in: stack)
        let privacyNote = NSTextField(wrappingLabelWithString: "Audio is processed 100% locally on your Mac and never leaves your device.\nPowered by TinyASR (GPL-3.0-or-later with App Store exception).")
        privacyNote.font = .systemFont(ofSize: 11.5)
        privacyNote.textColor = .secondaryLabelColor
        addFullWidth(privacyNote, to: legalStack)

        let legalBtnRow = NSStackView()
        legalBtnRow.orientation = .horizontal
        legalBtnRow.alignment = .centerY
        legalBtnRow.spacing = 8
        let licenseBtn = NSButton(title: "License & Notices…", target: self, action: #selector(showLicenseNotices))
        licenseBtn.controlSize = .small
        licenseBtn.bezelStyle = .rounded
        let quitBtn = NSButton(title: "Quit Langdi", target: self, action: #selector(quitApp))
        quitBtn.controlSize = .small
        quitBtn.bezelStyle = .rounded
        legalBtnRow.addView(licenseBtn, in: .leading)
        legalBtnRow.addView(quitBtn, in: .trailing)
        addFullWidth(legalBtnRow, to: legalStack)

        doc.addSubview(stack)
        scroll.documentView = doc

        NSLayoutConstraint.activate([
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor)
        ])

        return scroll
    }

    // MARK: - Layout Helpers

    private func makeBoxStack(title: String, in parent: NSStackView) -> NSStackView {
        let box = NSBox()
        box.title = title
        box.boxType = .primary
        box.contentViewMargins = NSSize(width: 12, height: 10)
        box.translatesAutoresizingMaskIntoConstraints = false

        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 9
        inner.translatesAutoresizingMaskIntoConstraints = false

        let content = box.contentView!
        content.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: content.topAnchor, constant: 2),
            inner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 2),
            inner.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -2),
            inner.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -2)
        ])

        addFullWidth(box, to: parent)
        return inner
    }

    /// Adds a permanent (never-hidden) view spanning the exact inner width of a vertical NSStackView.
    private func addFullWidth(_ view: NSView, to stack: NSStackView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: stack.edgeInsets.left),
            view.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -stack.edgeInsets.right)
        ])
    }

    /// Safely toggles visibility of a full-width view inside a vertical NSStackView (`detachesHiddenViews = true`)
    /// by cleanly deactivating leading/trailing constraints before detaching and re-activating on reveal.
    private func setCollapsible(_ view: NSView, visible: Bool, in stack: NSStackView) {
        let key = ObjectIdentifier(view)
        if !visible {
            if let existing = collapsibleConstraints.removeValue(forKey: key) {
                NSLayoutConstraint.deactivate(existing)
            }
            view.isHidden = true
            return
        }
        view.isHidden = false
        if collapsibleConstraints[key] == nil, view.superview === stack {
            let leading = view.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: stack.edgeInsets.left)
            let trailing = view.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -stack.edgeInsets.right)
            NSLayoutConstraint.activate([leading, trailing])
            collapsibleConstraints[key] = [leading, trailing]
        }
    }

    private func addLabeledRow(_ labelText: String, control: NSView, to stack: NSStackView) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        let lbl = NSTextField(labelWithString: labelText)
        lbl.font = .systemFont(ofSize: 12.5)
        lbl.setContentHuggingPriority(.required, for: .horizontal)
        control.setAccessibilityTitleUIElement(lbl)
        if let ctrl = control as? NSControl {
            ctrl.setAccessibilityLabel(labelText)
        }
        row.addView(lbl, in: .leading)
        row.addView(control, in: .trailing)
        addFullWidth(row, to: stack)
    }

    private func makePermissionRow(
        title: String,
        detail: String,
        extraButtonTitle: String? = nil,
        extraButtonTooltip: String? = nil,
        extraButtonAccessibilityLabel: String? = nil,
        extraAction: Selector? = nil,
        buttonAccessibilityLabel: String,
        action: Selector
    ) -> (view: NSView, icon: NSImageView, detail: NSTextField, status: NSTextField, extraButton: NSButton?, button: NSButton) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8

        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16)
        ])

        let col = NSStackView()
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 1
        col.setContentHuggingPriority(.defaultLow, for: .horizontal)
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 12.5, weight: .medium)
        let d = NSTextField(wrappingLabelWithString: detail)
        d.font = .systemFont(ofSize: 10.5)
        d.textColor = .secondaryLabelColor
        d.maximumNumberOfLines = 2
        d.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        col.addArrangedSubview(t)
        col.addArrangedSubview(d)

        let status = NSTextField(labelWithString: "Granted")
        status.font = .systemFont(ofSize: 11.5, weight: .medium)
        status.textColor = .systemGreen
        status.alignment = .right
        status.setContentHuggingPriority(.required, for: .horizontal)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)

        var extraBtn: NSButton?
        if let extraButtonTitle, let extraAction {
            let b = NSButton(title: extraButtonTitle, target: self, action: extraAction)
            b.controlSize = .small
            b.bezelStyle = .rounded
            b.toolTip = extraButtonTooltip
            b.setAccessibilityLabel(extraButtonAccessibilityLabel ?? extraButtonTitle)
            b.setContentHuggingPriority(.required, for: .horizontal)
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
            extraBtn = b
        }

        let btn = NSButton(title: "Open Settings", target: self, action: action)
        btn.controlSize = .small
        btn.bezelStyle = .rounded
        btn.setAccessibilityLabel(buttonAccessibilityLabel)
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addView(icon, in: .leading)
        row.addView(col, in: .leading)
        row.addView(status, in: .trailing)
        if let extraBtn { row.addView(extraBtn, in: .trailing) }
        row.addView(btn, in: .trailing)
        return (row, icon, d, status, extraBtn, btn)
    }

    private func makeCheckbox(_ title: String, action: Selector) -> NSButton {
        let cb = NSButton(checkboxWithTitle: title, target: self, action: action)
        cb.font = .systemFont(ofSize: 12.5)
        return cb
    }

    // MARK: - Refresh UI

    private func reloadFilteredPacks() {
        lastInstalledIDs = controller.installedPackIDs
        lastActiveIDs = controller.activePackIDs
        lastDownloadKeys = Set(controller.downloadProgress.keys)

        let query = searchField?.stringValue ?? ""
        filteredPacks = ModelCatalog.packs
            .sorted { lhs, rhs in
                let li = controller.installedPackIDs.contains(lhs.id)
                let ri = controller.installedPackIDs.contains(rhs.id)
                if li != ri { return li }
                return lhs.priority > rhs.priority
            }
            .filter { $0.matches(query: query) }
        modelsTableView?.reloadData()
        modelsTableView?.sizeLastColumnToFit()
        modelsEmptyLabel?.isHidden = !filteredPacks.isEmpty
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            modelsEmptyLabel?.stringValue = "No languages match \"\(query)\""
        } else {
            modelsEmptyLabel?.stringValue = "No language packs available"
        }
    }

    private func updateVisibleModelCellsInPlace() {
        guard let table = modelsTableView else { return }
        let visibleRows = table.rows(in: table.visibleRect)
        guard visibleRows.location != NSNotFound, visibleRows.length > 0 else { return }
        let start = visibleRows.location
        let end = min(filteredPacks.count, start + visibleRows.length)
        for row in start..<end {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ModelPackCellView else {
                continue
            }
            let pack = filteredPacks[row]
            configureModelCell(cell, pack: pack)
        }
    }

    private func refreshAllUI() {
        let triggerVerb = controller.settings.triggerMode == .holdToTalk ? "Hold" : "Press"
        switch controller.phase {
        case .loading:
            statusLabel.stringValue = "Loading core detector…"
            statusLabel.textColor = .secondaryLabelColor
        case .ready:
            statusLabel.stringValue = "Ready · \(triggerVerb) \(controller.settings.hotkey.shortHint) to dictate"
            statusLabel.textColor = .secondaryLabelColor
        case .listening:
            statusLabel.stringValue = isTestDictationActive ? "Listening (Test Dictation)…" : "Listening…"
            statusLabel.textColor = .systemRed
        case .finalizing:
            statusLabel.stringValue = "Refining…"
            statusLabel.textColor = .secondaryLabelColor
        case let .downloading(_, lang, p):
            statusLabel.stringValue = "Downloading \(ModelCatalog.displayLabel(for: lang)) (\(Int((p * 100).rounded()))%)…"
            statusLabel.textColor = .secondaryLabelColor
        case .pasted:
            statusLabel.stringValue = "Pasted at cursor"
            statusLabel.textColor = .systemGreen
        case .copied:
            statusLabel.stringValue = isTestDictationActive ? "Test dictation complete" : "Copied to clipboard"
            statusLabel.textColor = .secondaryLabelColor
        case let .error(msg):
            statusLabel.stringValue = msg
            statusLabel.textColor = .systemRed
        }
        statusLabel.toolTip = statusLabel.stringValue

        testButton.title = controller.phase == .listening ? "Stop" : "Test Dictation"
        testButton.isEnabled = controller.engineInfo != nil && controller.phase != .finalizing && !isDownloadingPhase

        if let text = lastTestResultText, !text.isEmpty {
            testResultLabel.stringValue = "Test result: \"\(text)\""
            setCollapsible(testResultBox, visible: true, in: generalStack)
        } else {
            setCollapsible(testResultBox, visible: false, in: generalStack)
        }

        refreshMemoryAndPermissionsUI()

        // Language picker: Auto + downloaded languages only
        let currentCodes = controller.availableLanguagesForPicker
        let expectedItems = ["auto"] + currentCodes
        let existingItems = langPopup.itemArray.compactMap { $0.representedObject as? String }
        if existingItems != expectedItems {
            langPopup.removeAllItems()
            langPopup.addItem(withTitle: "Auto")
            langPopup.lastItem?.representedObject = "auto"
            for code in currentCodes {
                langPopup.addItem(withTitle: ModelCatalog.displayLabel(for: code))
                langPopup.lastItem?.representedObject = code
            }
        }
        if let idx = langPopup.itemArray.firstIndex(where: { ($0.representedObject as? String)?.lowercased() == controller.settings.selectedLanguage.lowercased() }) {
            langPopup.selectItem(at: idx)
        } else {
            langPopup.selectItem(at: 0)
        }

        if let idx = hotkeyPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == controller.settings.hotkey.rawValue }) {
            hotkeyPopup.selectItem(at: idx)
        }
        if let idx = triggerPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == controller.settings.triggerMode.rawValue }) {
            triggerPopup.selectItem(at: idx)
        }

        // Human-readable shortcut status (technical details in tooltip)
        if controller.hotkeyStatus.isListening {
            hotkeyStatusLabel.stringValue = "Active"
            hotkeyStatusLabel.textColor = .systemGreen
        } else if controller.hotkeyStatus == .needsPermission {
            hotkeyStatusLabel.stringValue = "Needs Permission"
            hotkeyStatusLabel.textColor = .systemOrange
        } else {
            hotkeyStatusLabel.stringValue = "Inactive"
            hotkeyStatusLabel.textColor = .secondaryLabelColor
        }
        hotkeyStatusLabel.toolTip = controller.hotkeyStatus.summary

        if let idx = idlePopup.itemArray.firstIndex(where: { $0.tag == controller.settings.idleUnloadSeconds }) {
            idlePopup.selectItem(at: idx)
        }

        autoDownloadCheck.state = controller.settings.autoDownloadMissingModels ? .on : .off
        singleModelCheck.state = controller.settings.keepOnlyOneModelInRAM ? .on : .off
        contextCheck.state = controller.settings.useContextBiasing ? .on : .off
        restoreClipCheck.state = controller.settings.restoreClipboard ? .on : .off
        trailingSpaceCheck.state = controller.settings.appendTrailingSpace ? .on : .off

        if let idx = pillPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == controller.settings.pillPlacement.rawValue }) {
            pillPopup.selectItem(at: idx)
        }
        livePreviewCheck.state = controller.settings.showLivePreviewText ? .on : .off
        loginCheck.state = SMAppService.mainApp.status == .enabled ? .on : .off

        // Models tab header
        let hasPacks = !controller.installedPackIDs.isEmpty
        if !hasPacks {
            onboardingLabel.stringValue = "No language packs downloaded yet. Download English or বাংলা below — or just \(triggerVerb.lowercased()) \(controller.settings.hotkey.shortHint) and speak to auto-download."
            setCollapsible(onboardingBanner, visible: true, in: modelsTopStack)
        } else {
            setCollapsible(onboardingBanner, visible: false, in: modelsTopStack)
        }
        let diskMB = Double(controller.installedDiskBytes) / (1024.0 * 1024.0)
        modelsSummaryLabel.stringValue = String(
            format: "%d downloaded · %d in RAM · %.1f MB on disk",
            controller.installedPackIDs.count,
            controller.activePackIDs.count,
            diskMB
        )
        if let err = controller.modelError, !err.isEmpty {
            modelErrorLabel.stringValue = err
            setCollapsible(modelErrorLabel, visible: true, in: modelsTopStack)
        } else {
            setCollapsible(modelErrorLabel, visible: false, in: modelsTopStack)
        }

        // History tab header
        let histCount = controller.history.count
        historySummaryLabel.stringValue = histCount == 0
            ? "Recent Dictations"
            : "\(histCount) recent dictation\(histCount == 1 ? "" : "s") (click Copy to reuse)"
        clearHistoryButton.isEnabled = histCount > 0
        historyEmptyLabel.isHidden = histCount > 0
        if histCount == 0 {
            historyEmptyLabel.stringValue = "No dictations yet.\n\(triggerVerb) \(controller.settings.hotkey.shortHint) anywhere on your Mac to transcribe."
        }

        refreshUpdatesUI()
    }

    private func refreshMemoryAndPermissionsUI() {
        memoryLabel.stringValue = String(
            format: "Memory: %.1f MB · %d loaded",
            controller.currentMemoryMB,
            controller.activePackIDs.count
        )
        freeNowButton.isEnabled = !controller.activePackIDs.isEmpty

        // Microphone
        configurePermissionBadge(
            icon: micIcon,
            statusLabel: micStatusLabel,
            granted: controller.isMicrophoneGranted,
            required: true
        )
        micButton.isHidden = controller.isMicrophoneGranted

        // Accessibility
        configurePermissionBadge(
            icon: axIcon,
            statusLabel: axStatusLabel,
            granted: controller.isAccessibilityGranted,
            required: true
        )
        axShowButton?.isHidden = controller.isAccessibilityGranted
        axButton.isHidden = controller.isAccessibilityGranted

        // Input Monitoring — only required for modifier-only shortcuts
        let needsIM: Bool = switch controller.settings.hotkey {
        case .rightOption, .rightCommand, .fnGlobe: true
        case .optionSpace, .f5Key: false
        }
        configurePermissionBadge(
            icon: imIcon,
            statusLabel: imStatusLabel,
            granted: controller.isInputMonitoringGranted,
            required: needsIM
        )
        imDetailLabel.stringValue = needsIM
            ? "Required for \(controller.settings.hotkey.displayName)."
            : "Optional — not needed for \(controller.settings.hotkey.shortHint)."
        imButton.isHidden = controller.isInputMonitoringGranted
    }

    private func configurePermissionBadge(icon: NSImageView, statusLabel: NSTextField, granted: Bool, required: Bool) {
        if granted {
            icon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Granted")
            icon.contentTintColor = .systemGreen
            statusLabel.stringValue = "Granted"
            statusLabel.textColor = .systemGreen
            statusLabel.isHidden = false
        } else if required {
            icon.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: "Needed")
            icon.contentTintColor = .systemOrange
            statusLabel.isHidden = true
        } else {
            // Optional & not granted: subtitle already says "Optional", keep right side clean with only [Open Settings].
            icon.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: "Optional")
            icon.contentTintColor = .secondaryLabelColor
            statusLabel.isHidden = true
        }
    }

    private func refreshUpdatesUI() {
        autoUpdateCheck.state = controller.settings.automaticallyCheckForUpdates ? .on : .off

        updateIconView.isHidden = false
        updateSpinner.isHidden = true
        updateSpinner.stopAnimation(nil)
        setCollapsible(updateProgressBar, visible: false, in: updateStack)
        updateSecondaryButton.isHidden = true
        setCollapsible(updateNotesScroll, visible: false, in: updateStack)
        updatePrimaryButton.isEnabled = true

        switch updater.state {
        case .idle:
            updateIconView.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Updates")
            updateIconView.contentTintColor = .secondaryLabelColor
            updateStatusLabel.stringValue = "You are running Langdi v\(updater.currentVersion)."
            updateStatusLabel.textColor = .labelColor
            updatePrimaryButton.title = "Check for Updates"

        case .unconfigured:
            updateIconView.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Info")
            updateIconView.contentTintColor = .secondaryLabelColor
            updateStatusLabel.stringValue = "In-app updates are not configured in this local build."
            updateStatusLabel.textColor = .secondaryLabelColor
            updatePrimaryButton.title = "Check for Updates"
            updatePrimaryButton.isEnabled = false

        case .checking:
            updateIconView.isHidden = true
            updateSpinner.isHidden = false
            updateSpinner.startAnimation(nil)
            updateStatusLabel.stringValue = "Checking GitHub Releases for updates…"
            updateStatusLabel.textColor = .secondaryLabelColor
            updatePrimaryButton.title = "Checking…"
            updatePrimaryButton.isEnabled = false

        case .upToDate:
            updateIconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Up to date")
            updateIconView.contentTintColor = .systemGreen
            updateStatusLabel.stringValue = "Langdi v\(updater.currentVersion) is up to date."
            updateStatusLabel.textColor = .labelColor
            updatePrimaryButton.title = "Check Again"

        case let .available(release):
            updateIconView.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "Update available")
            updateIconView.contentTintColor = .controlAccentColor
            let sizePart: String = if let bytes = release.assetSizeBytes, bytes > 0 {
                String(format: " (%.1f MB)", Double(bytes) / (1024.0 * 1024.0))
            } else {
                ""
            }
            updateStatusLabel.stringValue = "Langdi v\(release.version) is available\(sizePart)."
            updateStatusLabel.textColor = .labelColor
            updatePrimaryButton.title = "Download Update"
            updateSecondaryButton.title = "Release Page"
            updateSecondaryButton.isHidden = false
            showReleaseNotes(release.releaseNotes)

        case let .downloading(release, progress):
            updateIconView.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Downloading")
            updateIconView.contentTintColor = .controlAccentColor
            updateStatusLabel.stringValue = "Downloading v\(release.version)… \(Int((progress * 100).rounded()))%"
            updateStatusLabel.textColor = .labelColor
            setCollapsible(updateProgressBar, visible: true, in: updateStack)
            updateProgressBar.doubleValue = max(0.02, min(1.0, progress))
            updatePrimaryButton.title = "Cancel"

        case let .verifying(release):
            updateIconView.isHidden = true
            updateSpinner.isHidden = false
            updateSpinner.startAnimation(nil)
            updateStatusLabel.stringValue = "Verifying v\(release.version) checksum & code signature…"
            updateStatusLabel.textColor = .secondaryLabelColor
            updatePrimaryButton.title = "Verifying…"
            updatePrimaryButton.isEnabled = false

        case let .readyToInstall(release, _, canSelfReplace):
            updateIconView.image = NSImage(systemSymbolName: "checkmark.seal.fill", accessibilityDescription: "Verified")
            updateIconView.contentTintColor = .systemGreen
            updateStatusLabel.stringValue = canSelfReplace
                ? "Langdi v\(release.version) is verified and ready to install."
                : "Langdi v\(release.version) is verified. Open in Finder to move into Applications."
            updateStatusLabel.textColor = .labelColor
            updatePrimaryButton.title = canSelfReplace ? "Install & Relaunch" : "Reveal in Finder"
            updateSecondaryButton.title = "Release Page"
            updateSecondaryButton.isHidden = false
            showReleaseNotes(release.releaseNotes)

        case let .installing(release):
            updateIconView.isHidden = true
            updateSpinner.isHidden = false
            updateSpinner.startAnimation(nil)
            updateStatusLabel.stringValue = "Installing v\(release.version) and relaunching…"
            updateStatusLabel.textColor = .secondaryLabelColor
            updatePrimaryButton.title = "Installing…"
            updatePrimaryButton.isEnabled = false

        case let .failed(message, fallbackURL):
            updateIconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Update failed")
            updateIconView.contentTintColor = .systemRed
            updateStatusLabel.stringValue = message
            updateStatusLabel.textColor = .systemRed
            updatePrimaryButton.title = "Try Again"
            if fallbackURL != nil {
                updateSecondaryButton.title = "Open Release Page"
                updateSecondaryButton.isHidden = false
            }
        }
    }

    private func showReleaseNotes(_ notes: String) {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setCollapsible(updateNotesScroll, visible: false, in: updateStack)
            return
        }
        updateNotesTextView.string = trimmed
        setCollapsible(updateNotesScroll, visible: true, in: updateStack)
    }

    // MARK: - NSTableViewDataSource & Delegate (Reused NSTableCellViews)

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === modelsTableView {
            return filteredPacks.count
        }
        if tableView === historyTableView {
            return controller.history.count
        }
        return 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === modelsTableView {
            guard row < filteredPacks.count else { return nil }
            let pack = filteredPacks[row]
            let cell = (tableView.makeView(withIdentifier: Self.modelCellID, owner: self) as? ModelPackCellView)
                ?? ModelPackCellView(identifier: Self.modelCellID)
            configureModelCell(cell, pack: pack)
            return cell
        }

        if tableView === historyTableView {
            guard row < controller.history.count else { return nil }
            let item = controller.history[row]
            let cell = (tableView.makeView(withIdentifier: Self.historyCellID, owner: self) as? HistoryRowCellView)
                ?? HistoryRowCellView(identifier: Self.historyCellID)
            let timeStr = Self.timeFormatter.string(from: item.timestamp)
            let langName = ModelCatalog.displayLabel(for: item.language)
            let meta = String(format: "%@ · %@ · %.1fs (%d ms)", langName, timeStr, item.durationSeconds, item.processingMs)
            cell.configure(text: item.text, meta: meta) { [weak self] in
                self?.copyToPasteboard(item.text)
            }
            return cell
        }

        return nil
    }

    private func configureModelCell(_ cell: ModelPackCellView, pack: ModelPack) {
        let isInstalled = controller.installedPackIDs.contains(pack.id)
        let isLoaded = controller.activePackIDs.contains(pack.id)
        let progress = controller.downloadProgress[pack.id]
        let isBusy = loadingPackIDs.contains(pack.id)

        cell.configure(
            pack: pack,
            isInstalled: isInstalled,
            isLoaded: isLoaded,
            isBusy: isBusy,
            downloadProgress: progress,
            onDownload: { [weak self] in self?.startDownload(pack) },
            onCancel: { [weak self] in self?.cancelDownload(pack.id) },
            onToggleActive: { [weak self] in self?.togglePackActive(pack.id) },
            onDelete: { [weak self] in self?.confirmAndDeletePack(pack) }
        )
    }

    func controlTextDidChange(_ obj: Notification) {
        reloadFilteredPacks()
    }

    // MARK: - Actions

    @objc private func tabChanged() {
        if let tab = Tab(rawValue: tabControl.selectedSegment) {
            selectTab(tab)
        }
    }

    @objc private func toggleTestDictation() {
        if controller.phase == .listening {
            controller.stopAndTranscribe()
        } else {
            isTestDictationActive = true
            testDictationHistoryCountBefore = controller.history.count
            controller.startDictation(injectIntoActiveApp: false)
        }
    }

    @objc private func copyTestResult() {
        guard let text = lastTestResultText, !text.isEmpty else { return }
        copyToPasteboard(text)
        testCopyButton.title = "Copied ✓"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            self?.testCopyButton?.title = "Copy"
        }
    }

    @objc private func requestMic() { Task { await controller.requestMicrophonePermission(); refreshMemoryAndPermissionsUI() } }
    @objc private func requestAX() { controller.requestAccessibilityPermission() }
    @objc private func requestIM() { controller.requestInputMonitoringPermission() }
    @objc private func showApp() { controller.revealAppInFinder() }
    @objc private func openModelsFolder() { controller.revealModelsFolder() }
    @objc private func freeMemory() { controller.freeMemoryNow() }
    @objc private func clearHistoryAction() { controller.clearHistory() }
    @objc private func quitApp() { NSApplication.shared.terminate(nil) }

    @objc private func changeLanguage() {
        if let code = langPopup.selectedItem?.representedObject as? String {
            controller.setSelectedLanguage(code)
        }
    }

    @objc private func changeHotkey() {
        if let raw = hotkeyPopup.selectedItem?.representedObject as? String,
           let choice = HotkeyChoice(rawValue: raw) {
            controller.settings.hotkey = choice
        }
    }

    @objc private func changeTrigger() {
        if let raw = triggerPopup.selectedItem?.representedObject as? String,
           let mode = TriggerMode(rawValue: raw) {
            controller.settings.triggerMode = mode
        }
    }

    @objc private func changeIdleUnload() {
        if let tag = idlePopup.selectedItem?.tag {
            controller.settings.idleUnloadSeconds = tag
            controller.scheduleIdleUnload()
        }
    }

    @objc private func changePillPlacement() {
        if let raw = pillPopup.selectedItem?.representedObject as? String,
           let p = PillPlacement(rawValue: raw) {
            controller.settings.pillPlacement = p
        }
    }

    @objc private func toggleAutoDownload() { controller.settings.autoDownloadMissingModels = (autoDownloadCheck.state == .on) }
    @objc private func toggleSingleModel() { controller.settings.keepOnlyOneModelInRAM = (singleModelCheck.state == .on) }
    @objc private func toggleContext() { controller.settings.useContextBiasing = (contextCheck.state == .on) }
    @objc private func toggleRestoreClip() { controller.settings.restoreClipboard = (restoreClipCheck.state == .on) }
    @objc private func toggleTrailingSpace() { controller.settings.appendTrailingSpace = (trailingSpaceCheck.state == .on) }
    @objc private func toggleLivePreview() { controller.settings.showLivePreviewText = (livePreviewCheck.state == .on) }

    @objc private func toggleAutoUpdate() {
        let enabled = (autoUpdateCheck.state == .on)
        controller.settings.automaticallyCheckForUpdates = enabled
        updater.scheduleBackgroundCheckIfEnabled(enabled)
    }

    @objc private func toggleLogin() {
        setCollapsible(loginErrorLabel, visible: false, in: memStack)
        do {
            if loginCheck.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginErrorLabel.stringValue = "Could not update Launch at Login. Move Langdi.app to /Applications and try again."
            setCollapsible(loginErrorLabel, visible: true, in: memStack)
        }
        loginCheck.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func updatePrimaryAction() {
        switch updater.state {
        case .idle, .upToDate, .failed:
            Task { await updater.checkForUpdates(userInitiated: true) }
        case .available:
            Task { await updater.downloadUpdate() }
        case .downloading:
            updater.cancelDownload()
        case .readyToInstall:
            Task { await updater.installDownloadedUpdate() }
        case .unconfigured, .checking, .verifying, .installing:
            break
        }
    }

    @objc private func updateSecondaryAction() {
        updater.openReleasePage()
    }

    @objc private func showLicenseNotices() {
        let combinedText = loadLicenseAndNoticeText()
        let alert = NSAlert()
        alert.messageText = "License & Third-Party Notices"
        alert.informativeText = "Langdi is licensed under the GNU General Public License v3.0 or later."
        alert.addButton(withTitle: "Close")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let tv = NSTextView(frame: scroll.bounds)
        tv.isEditable = false
        tv.isSelectable = true
        tv.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.string = combinedText
        tv.autoresizingMask = [.width]
        scroll.documentView = tv
        alert.accessoryView = scroll

        if let win = window {
            alert.beginSheetModal(for: win)
        } else {
            alert.runModal()
        }
    }

    private func loadLicenseAndNoticeText() -> String {
        let fm = FileManager.default
        let roots: [URL] = [
            Bundle.main.resourceURL,
            URL(fileURLWithPath: fm.currentDirectoryPath)
        ].compactMap { $0 }

        var sections: [String] = []
        for file in ["NOTICE.md", "LICENSE-EXCEPTION.md", "LICENSE"] {
            for dir in roots {
                let url = dir.appendingPathComponent(file)
                if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                    sections.append("=== \(file) ===\n\n\(text)")
                    break
                }
            }
        }
        if sections.isEmpty {
            return "Langdi — GPL-3.0-or-later\nPowered by TinyASR (https://github.com/dkaraush/tinyasr)."
        }
        return sections.joined(separator: "\n\n")
    }

    private func startDownload(_ pack: ModelPack) {
        Task {
            _ = await controller.downloadAndActivatePack(pack)
            reloadFilteredPacks()
            refreshAllUI()
        }
    }

    private func cancelDownload(_ packID: String) {
        controller.cancelPackDownload(packID)
        updateVisibleModelCellsInPlace()
    }

    private func togglePackActive(_ packID: String) {
        guard !loadingPackIDs.contains(packID) else { return }
        let shouldLoad = !controller.activePackIDs.contains(packID)
        loadingPackIDs.insert(packID)
        updateVisibleModelCellsInPlace()
        Task {
            _ = await controller.setPackActive(packID, active: shouldLoad)
            loadingPackIDs.remove(packID)
            updateVisibleModelCellsInPlace()
            refreshAllUI()
        }
    }

    private func confirmAndDeletePack(_ pack: ModelPack) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete \(pack.displayName)?"
        alert.informativeText = "This removes the downloaded language pack (\(pack.formattedDownloadSize)) from your Mac. You can re-download it anytime."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true

        let performDelete: () -> Void = { [weak self] in
            guard let self else { return }
            Task {
                await self.controller.deletePack(pack.id)
                self.reloadFilteredPacks()
                self.refreshAllUI()
            }
        }

        if let win = window {
            alert.beginSheetModal(for: win) { response in
                if response == .alertFirstButtonReturn {
                    performDelete()
                }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            performDelete()
        }
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

// MARK: - Reused Model Pack Table Cell

private final class ModelPackCellView: NSTableCellView {
    private let nameLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let percentLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let stateLabel = NSTextField(labelWithString: "")
    private let busySpinner = NSProgressIndicator()
    private let toggleButton = NSButton(title: "Load", target: nil, action: nil)
    private let deleteButton = NSButton(title: "Delete", target: nil, action: nil)
    private let downloadButton = NSButton(title: "Download", target: nil, action: nil)

    private var onDownload: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var onToggleActive: (() -> Void)?
    private var onDelete: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        buildSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildSubviews() {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        let infoCol = NSStackView()
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 2
        infoCol.setContentHuggingPriority(.defaultLow, for: .horizontal)
        infoCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        nameLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subLabel.font = .systemFont(ofSize: 10.5)
        subLabel.textColor = .secondaryLabelColor
        subLabel.lineBreakMode = .byTruncatingTail
        subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        infoCol.addArrangedSubview(nameLabel)
        infoCol.addArrangedSubview(subLabel)

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.controlSize = .small
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.widthAnchor.constraint(equalToConstant: 72).isActive = true

        percentLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        percentLabel.textColor = .secondaryLabelColor
        percentLabel.setContentHuggingPriority(.required, for: .horizontal)

        cancelButton.controlSize = .small
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        stateLabel.font = .systemFont(ofSize: 11, weight: .medium)
        stateLabel.setContentHuggingPriority(.required, for: .horizontal)
        stateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        busySpinner.style = .spinning
        busySpinner.controlSize = .small
        busySpinner.isDisplayedWhenStopped = false

        toggleButton.controlSize = .small
        toggleButton.bezelStyle = .rounded
        toggleButton.target = self
        toggleButton.action = #selector(toggleTapped)
        toggleButton.setContentHuggingPriority(.required, for: .horizontal)
        toggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        deleteButton.controlSize = .small
        deleteButton.bezelStyle = .rounded
        deleteButton.target = self
        deleteButton.action = #selector(deleteTapped)
        deleteButton.setContentHuggingPriority(.required, for: .horizontal)
        deleteButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        downloadButton.controlSize = .small
        downloadButton.bezelStyle = .rounded
        downloadButton.target = self
        downloadButton.action = #selector(downloadTapped)
        downloadButton.setContentHuggingPriority(.required, for: .horizontal)
        downloadButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addView(infoCol, in: .leading)
        row.addView(progressBar, in: .trailing)
        row.addView(percentLabel, in: .trailing)
        row.addView(cancelButton, in: .trailing)
        row.addView(busySpinner, in: .trailing)
        row.addView(stateLabel, in: .trailing)
        row.addView(toggleButton, in: .trailing)
        row.addView(deleteButton, in: .trailing)
        row.addView(downloadButton, in: .trailing)

        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        ])
    }

    func configure(
        pack: ModelPack,
        isInstalled: Bool,
        isLoaded: Bool,
        isBusy: Bool,
        downloadProgress: Double?,
        onDownload: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onToggleActive: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.onDownload = onDownload
        self.onCancel = onCancel
        self.onToggleActive = onToggleActive
        self.onDelete = onDelete

        nameLabel.stringValue = pack.displayName
        subLabel.stringValue = "\(pack.languages.joined(separator: ", ")) · \(pack.formattedDownloadSize)"

        let isDownloading = (downloadProgress != nil)
        progressBar.isHidden = !isDownloading
        percentLabel.isHidden = !isDownloading
        cancelButton.isHidden = !isDownloading

        busySpinner.isHidden = !isBusy
        if isBusy { busySpinner.startAnimation(nil) } else { busySpinner.stopAnimation(nil) }

        stateLabel.isHidden = isDownloading || !isInstalled || isBusy
        toggleButton.isHidden = isDownloading || !isInstalled
        deleteButton.isHidden = isDownloading || !isInstalled
        downloadButton.isHidden = isDownloading || isInstalled

        if let p = downloadProgress {
            progressBar.doubleValue = max(0.02, min(1.0, p))
            percentLabel.stringValue = "\(Int((p * 100).rounded()))%"
            cancelButton.setAccessibilityLabel("Cancel download for \(pack.displayName)")
        } else if isInstalled {
            stateLabel.stringValue = isLoaded ? "In RAM" : "Installed"
            stateLabel.textColor = isLoaded ? .systemGreen : .secondaryLabelColor
            toggleButton.title = isLoaded ? "Unload" : "Load"
            toggleButton.isEnabled = !isBusy
            deleteButton.isEnabled = !isBusy
            toggleButton.setAccessibilityLabel("\(isLoaded ? "Unload" : "Load") \(pack.displayName)")
            deleteButton.setAccessibilityLabel("Delete \(pack.displayName)")
        } else {
            downloadButton.setAccessibilityLabel("Download \(pack.displayName)")
        }
    }

    @objc private func downloadTapped() { onDownload?() }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func toggleTapped() { onToggleActive?() }
    @objc private func deleteTapped() { onDelete?() }
}

// MARK: - Reused History Table Cell

private final class HistoryRowCellView: NSTableCellView {
    private let textFieldLabel = NSTextField(wrappingLabelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private var onCopy: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        buildSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildSubviews() {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false

        let col = NSStackView()
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 2
        col.setContentHuggingPriority(.defaultLow, for: .horizontal)
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        textFieldLabel.font = .systemFont(ofSize: 12.5)
        textFieldLabel.maximumNumberOfLines = 2
        textFieldLabel.lineBreakMode = .byTruncatingTail
        textFieldLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaLabel.font = .systemFont(ofSize: 10.5)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail

        col.addArrangedSubview(textFieldLabel)
        col.addArrangedSubview(metaLabel)

        copyButton.controlSize = .small
        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyTapped)
        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        copyButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addView(col, in: .leading)
        row.addView(copyButton, in: .trailing)

        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        ])
    }

    func configure(text: String, meta: String, onCopy: @escaping () -> Void) {
        self.onCopy = onCopy
        textFieldLabel.stringValue = text
        textFieldLabel.toolTip = text
        metaLabel.stringValue = meta
        copyButton.title = "Copy"
        copyButton.setAccessibilityLabel("Copy dictation: \(String(text.prefix(40)))")
    }

    @objc private func copyTapped() {
        onCopy?()
        copyButton.title = "Copied ✓"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            self?.copyButton.title = "Copy"
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
