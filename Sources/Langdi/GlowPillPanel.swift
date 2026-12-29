// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LangdiCore
import QuartzCore

/// Clean, lightweight AppKit + CoreAnimation floating dictation overlay.
/// Supports 1–3 auto-fitting lines with accurate multi-script (English/Bengali/CJK/RTL)
/// line-fragment measurement, locked multi-monitor placement, crisp light/dark wallpaper
/// contrast, Reduce Motion support, and zero CPU/GPU activity when hidden or static.
final class GlowPillPanel: NSPanel {
    private let controller: DictationController

    private var cardView: NSView?
    private var shadowLayer: CALayer?
    private var glowLayer: CALayer?
    private var effectView: NSVisualEffectView?
    private var tintLayer: CALayer?
    private var specularLayer: CAShapeLayer?
    private var borderLayer: CAGradientLayer?
    private var borderMaskLayer: CAShapeLayer?
    private var waveformContainer: NSView?
    private var waveformBars: [CALayer] = []
    private var spinner: NSProgressIndicator?
    private var statusIcon: NSImageView?
    private var textLabel: NSTextField?
    private var progressBar: NSProgressIndicator?
    private var badgeContainer: NSView?
    private var langBadge: NSTextField?

    private var isShown = false
    private var isObservingContent = false
    private var animationTimer: Timer?
    private var animPhase: Double = 0
    private var lockedScreen: NSScreen?
    private var sessionMaxTextWidth: CGFloat = 0
    private var lastAnnouncedPhase: DictationPhase?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    private static let maxTextWidth: CGFloat = 420
    private static let minTextWidth: CGFloat = 110
    private static let maxVisibleLines = 3
    private static let outerPad: CGFloat = 20
    private static let font = NSFont.systemFont(ofSize: 14.5, weight: .regular)
    private static let lineSpacing: CGFloat = 4.5

    private static let calmGlowColors: [CGColor] = [
        NSColor(red: 0.25, green: 0.80, blue: 1.00, alpha: 1).cgColor,
        NSColor(red: 0.50, green: 0.52, blue: 1.00, alpha: 1).cgColor,
        NSColor(red: 0.82, green: 0.42, blue: 0.96, alpha: 1).cgColor
    ]

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(controller: DictationController) {
        self.controller = controller
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 88),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isMovable = false
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        hidesOnDeactivate = false
        animationBehavior = .none
        tabbingMode = .disallowed
        isExcludedFromWindowsMenu = true
        alphaValue = 0

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isShown else { return }
                self.lockedScreen = self.resolveTargetScreen()
                self.renderAndLayout()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func updateVisibility() {
        let shouldShow = controller.isOverlayVisible
        if shouldShow {
            let wasHidden = !isShown
            if wasHidden {
                lockedScreen = resolveTargetScreen()
                sessionMaxTextWidth = 0
                ensureViewsBuilt()
                renderAndLayout()
                isShown = true
                orderFrontRegardless()
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                if reduceMotion {
                    alphaValue = 1
                } else {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.14
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        animator().alphaValue = 1
                    }
                }
            }
            updateAnimationTimerForPhase()
            if !isObservingContent {
                isObservingContent = true
                observeLiveContent()
            }
        } else if isShown {
            isShown = false
            isObservingContent = false
            lockedScreen = nil
            sessionMaxTextWidth = 0
            lastAnnouncedPhase = nil
            stopAnimationTimer()
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if reduceMotion {
                alphaValue = 0
                orderOut(nil)
                tearDownViews()
            } else {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, !self.isShown else { return }
                        self.orderOut(nil)
                        self.tearDownViews()
                    }
                })
            }
        }
    }

    func repositionIfVisible() {
        guard isShown else { return }
        renderAndLayout()
    }

    private func observeLiveContent() {
        guard isObservingContent, isShown else { return }
        withObservationTracking {
            _ = controller.committedText
            _ = controller.unstableText
            _ = controller.detectedLanguage
            _ = controller.phase
            _ = controller.settings.showLivePreviewText
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isShown else { return }
                self.renderAndLayout()
                self.updateAnimationTimerForPhase()
                self.observeLiveContent()
            }
        }
    }

    private func ensureViewsBuilt() {
        guard cardView == nil else { return }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 88))
        root.wantsLayer = true
        root.layer?.backgroundColor = .clear

        let card = NSView(frame: NSRect(x: Self.outerPad, y: Self.outerPad, width: 240, height: 48))
        card.wantsLayer = true
        card.layer?.masksToBounds = false

        // Crisp dark elevation shadow so the pill separates cleanly on bright white light-mode pages.
        let shadow = CALayer()
        shadow.backgroundColor = NSColor.clear.cgColor
        shadow.shadowColor = NSColor.black.cgColor
        shadow.shadowOpacity = 0.42
        shadow.shadowRadius = 14
        shadow.shadowOffset = CGSize(width: 0, height: -4)
        card.layer?.addSublayer(shadow)

        // Calm colored ambient glow layer (uses explicit shadowPath — zero offscreen rasterization).
        let glow = CALayer()
        glow.backgroundColor = NSColor.clear.cgColor
        glow.shadowColor = NSColor(red: 0.42, green: 0.56, blue: 1.0, alpha: 1).cgColor
        glow.shadowRadius = 11
        glow.shadowOpacity = 0.36
        glow.shadowOffset = .zero
        card.layer?.addSublayer(glow)

        // Translucent dark HUD glass backing for native macOS feel on both light & dark wallpapers.
        let blur = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 240, height: 48))
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.masksToBounds = true
        card.addSubview(blur)

        let tint = CALayer()
        tint.backgroundColor = NSColor(red: 0.06, green: 0.06, blue: 0.10, alpha: 0.80).cgColor
        tint.cornerRadius = 18
        blur.layer?.addSublayer(tint)

        // Subtle inner specular highlight rim so the pill stays crisp on pitch-black dark IDEs.
        let specular = CAShapeLayer()
        specular.fillColor = nil
        specular.strokeColor = NSColor.white.withAlphaComponent(0.12).cgColor
        specular.lineWidth = 1.0
        card.layer?.addSublayer(specular)

        // Calm horizontal gradient border stroke (never rotates).
        let border = CAGradientLayer()
        border.type = .axial
        border.colors = Self.calmGlowColors
        border.startPoint = CGPoint(x: 0, y: 0.5)
        border.endPoint = CGPoint(x: 1, y: 0.5)
        let mask = CAShapeLayer()
        mask.fillColor = nil
        mask.strokeColor = NSColor.white.cgColor
        mask.lineWidth = 1.5
        border.mask = mask
        card.layer?.addSublayer(border)

        // Leading 5-bar waveform.
        let waveView = NSView(frame: NSRect(x: 14, y: 14, width: 22, height: 20))
        waveView.wantsLayer = true
        var bars: [CALayer] = []
        for i in 0..<5 {
            let bar = CALayer()
            bar.backgroundColor = NSColor(
                red: 0.36 + CGFloat(i) * 0.11,
                green: 0.84 - CGFloat(i) * 0.07,
                blue: 1.0,
                alpha: 1.0
            ).cgColor
            bar.cornerRadius = 1.4
            bar.frame = CGRect(x: CGFloat(i) * 4.7, y: 7, width: 2.8, height: 6)
            waveView.layer?.addSublayer(bar)
            bars.append(bar)
        }
        card.addSubview(waveView)

        let spin = NSProgressIndicator(frame: NSRect(x: 16, y: 16, width: 16, height: 16))
        spin.style = .spinning
        spin.controlSize = .small
        spin.isDisplayedWhenStopped = false
        spin.appearance = NSAppearance(named: .darkAqua)
        card.addSubview(spin)

        let icon = NSImageView(frame: NSRect(x: 15, y: 15, width: 18, height: 18))
        icon.imageScaling = .scaleProportionallyDown
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        icon.isHidden = true
        card.addSubview(icon)

        let label = NSTextField(wrappingLabelWithString: "Listening…")
        label.font = Self.font
        label.textColor = NSColor.white.withAlphaComponent(0.96)
        label.maximumNumberOfLines = Self.maxVisibleLines
        label.lineBreakMode = .byWordWrapping
        label.isSelectable = false
        label.allowsDefaultTighteningForTruncation = false
        card.addSubview(label)

        let bar = NSProgressIndicator(frame: NSRect(x: 46, y: 10, width: 180, height: 5))
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.isHidden = true
        card.addSubview(bar)

        // Centered pill container for language badge (prevents top-alignment / Bengali descender clipping).
        let badgeBox = NSView(frame: NSRect(x: 0, y: 0, width: 46, height: 21))
        badgeBox.wantsLayer = true
        badgeBox.layer?.cornerRadius = 10.5
        badgeBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        badgeBox.layer?.borderWidth = 0.75
        badgeBox.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor

        let badge = NSTextField(labelWithString: "AUTO")
        badge.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        badge.alignment = .center
        badge.lineBreakMode = .byClipping
        badgeBox.addSubview(badge)
        card.addSubview(badgeBox)

        root.addSubview(card)
        contentView = root

        cardView = card
        shadowLayer = shadow
        glowLayer = glow
        effectView = blur
        tintLayer = tint
        specularLayer = specular
        borderLayer = border
        borderMaskLayer = mask
        waveformContainer = waveView
        waveformBars = bars
        spinner = spin
        statusIcon = icon
        textLabel = label
        progressBar = bar
        badgeContainer = badgeBox
        langBadge = badge
    }

    private func tearDownViews() {
        stopAnimationTimer()
        contentView = nil
        cardView = nil
        shadowLayer = nil
        glowLayer = nil
        effectView = nil
        tintLayer = nil
        specularLayer = nil
        borderLayer = nil
        borderMaskLayer = nil
        waveformContainer = nil
        waveformBars.removeAll()
        spinner = nil
        statusIcon = nil
        textLabel = nil
        progressBar = nil
        badgeContainer = nil
        langBadge = nil
        MemoryUtilities.reclaimFreedMemory()
    }

    // MARK: - Multi-Script Text Measurement & Tail-Trimming

    private struct TextMetrics {
        let size: NSSize
        let lineCount: Int
        let cappedHeight: CGFloat
    }

    private func measureText(_ attr: NSAttributedString, maxWidth: CGFloat) -> TextMetrics {
        guard attr.length > 0 else {
            return TextMetrics(size: NSSize(width: 0, height: 20), lineCount: 0, cappedHeight: 20)
        }
        // Account for NSTextFieldCell's 2pt horizontal padding on each side (4pt total).
        let containerWidth = max(40, maxWidth - 4)
        let storage = NSTextStorage(attributedString: attr)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: containerWidth, height: 4000))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        var lineCount = 0
        var maxLineWidth: CGFloat = 0
        var cappedHeight: CGFloat = 0
        let glyphRange = layoutManager.glyphRange(for: container)
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { rect, usedRect, _, _, _ in
            lineCount += 1
            maxLineWidth = max(maxLineWidth, usedRect.width)
            if lineCount <= Self.maxVisibleLines {
                cappedHeight = rect.maxY
            }
        }
        let used = layoutManager.usedRect(for: container)
        let finalWidth = ceil(max(used.width, maxLineWidth))
        let totalHeight = ceil(used.height)
        let finalCapped = ceil(cappedHeight > 0 ? cappedHeight : totalHeight)
        return TextMetrics(
            size: NSSize(width: finalWidth, height: totalHeight),
            lineCount: lineCount,
            cappedHeight: finalCapped
        )
    }

    private func makeAttributed(committed: String, unstable: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Self.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping

        let attr = NSMutableAttributedString()
        if !committed.isEmpty {
            attr.append(NSAttributedString(
                string: committed,
                attributes: [
                    .font: Self.font,
                    .foregroundColor: NSColor.white.withAlphaComponent(0.96),
                    .paragraphStyle: paragraph
                ]
            ))
        }
        if !unstable.isEmpty {
            let prefix = committed.isEmpty ? "" : " "
            attr.append(NSAttributedString(
                string: prefix + unstable,
                attributes: [
                    .font: Self.font,
                    .foregroundColor: NSColor.white.withAlphaComponent(0.62),
                    .paragraphStyle: paragraph
                ]
            ))
        }
        return attr
    }

    private func singleLineAttributed(_ text: String, color: NSColor, size: CGFloat = 14.5) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Self.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium),
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
        )
    }

    /// Trims from the front until the attributed text fits inside `maxVisibleLines` real line
    /// fragments, guaranteeing the newest spoken words are ALWAYS visible for English, Bengali,
    /// RTL, and spaceless CJK/Thai/Khmer/Burmese scripts.
    private func fitTailToMaxLines(committed: String, unstable: String, maxWidth: CGFloat) -> NSAttributedString {
        let full = makeAttributed(committed: committed, unstable: unstable)
        guard full.length > 0 else { return full }

        if measureText(full, maxWidth: maxWidth).lineCount <= Self.maxVisibleLines {
            return full
        }

        // Tokenize preserving committed vs unstable styling.
        var words: [(text: String, isCommitted: Bool)] = []
        for w in committed.split(whereSeparator: { $0.isWhitespace }) {
            words.append((String(w), true))
        }
        for w in unstable.split(whereSeparator: { $0.isWhitespace }) {
            words.append((String(w), false))
        }
        guard !words.isEmpty else { return full }

        func buildCandidate(from index: Int) -> NSAttributedString {
            let slice = words[index...]
            let cPart = slice.filter(\.isCommitted).map(\.text).joined(separator: " ")
            let uPart = slice.filter { !$0.isCommitted }.map(\.text).joined(separator: " ")
            let prefixCommitted = cPart.isEmpty ? "…" : "… " + cPart
            return makeAttributed(committed: prefixCommitted, unstable: uPart)
        }

        // Check if even the last single token overflows (e.g. Japanese/Chinese/Thai or long URL).
        let lastOnly = buildCandidate(from: words.count - 1)
        if measureText(lastOnly, maxWidth: maxWidth).lineCount > Self.maxVisibleLines {
            return fitTailByCharacters(committed: committed, unstable: unstable, maxWidth: maxWidth)
        }

        var low = 0
        var high = words.count - 1
        var bestStart = words.count - 1

        while low <= high {
            let mid = (low + high) / 2
            let candidate = buildCandidate(from: mid)
            if measureText(candidate, maxWidth: maxWidth).lineCount <= Self.maxVisibleLines {
                bestStart = mid
                high = mid - 1
            } else {
                low = mid + 1
            }
        }

        return buildCandidate(from: bestStart)
    }

    private func fitTailByCharacters(committed: String, unstable: String, maxWidth: CGFloat) -> NSAttributedString {
        var chars: [(ch: Character, isCommitted: Bool)] = []
        for ch in committed { chars.append((ch, true)) }
        if !committed.isEmpty && !unstable.isEmpty { chars.append((" ", false)) }
        for ch in unstable { chars.append((ch, false)) }
        guard !chars.isEmpty else { return NSAttributedString() }

        func buildCharCandidate(from index: Int) -> NSAttributedString {
            let slice = chars[index...]
            let cPart = String(slice.filter(\.isCommitted).map(\.ch))
            let uPart = String(slice.filter { !$0.isCommitted }.map(\.ch))
            let prefixCommitted = cPart.isEmpty ? "…" : "…" + cPart
            return makeAttributed(committed: prefixCommitted, unstable: uPart)
        }

        var low = 0
        var high = chars.count - 1
        var bestStart = chars.count - 1

        while low <= high {
            let mid = (low + high) / 2
            let candidate = buildCharCandidate(from: mid)
            if measureText(candidate, maxWidth: maxWidth).lineCount <= Self.maxVisibleLines {
                bestStart = mid
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        return buildCharCandidate(from: bestStart)
    }

    private func renderAndLayout() {
        guard let card = cardView,
              let label = textLabel,
              let badgeBox = badgeContainer,
              let badge = langBadge,
              let wave = waveformContainer,
              let spin = spinner,
              let icon = statusIcon,
              let bar = progressBar,
              let shadow = shadowLayer,
              let glow = glowLayer,
              let blur = effectView,
              let tint = tintLayer,
              let specular = specularLayer,
              let border = borderLayer,
              let mask = borderMaskLayer else { return }

        let screen = lockedScreen ?? resolveTargetScreen()
        lockedScreen = screen
        let visible = screen.visibleFrame
        let full = screen.frame
        let effectiveMaxTextWidth = min(Self.maxTextWidth, max(160, visible.width - 140))

        wave.isHidden = true
        spin.isHidden = true
        spin.stopAnimation(nil)
        icon.isHidden = true
        bar.isHidden = true
        badgeBox.isHidden = false

        var badgeCode: String? = controller.detectedLanguage ?? controller.settings.selectedLanguage
        var displayAttr: NSAttributedString
        var borderColors = Self.calmGlowColors
        var glowColor = NSColor(red: 0.42, green: 0.56, blue: 1.0, alpha: 1).cgColor

        switch controller.phase {
        case .listening:
            wave.isHidden = false
            if controller.settings.showLivePreviewText && (!controller.committedText.isEmpty || !controller.unstableText.isEmpty) {
                displayAttr = fitTailToMaxLines(committed: controller.committedText, unstable: controller.unstableText, maxWidth: effectiveMaxTextWidth)
            } else {
                displayAttr = singleLineAttributed("Listening…", color: NSColor.white.withAlphaComponent(0.90))
            }

        case .finalizing:
            spin.isHidden = false
            spin.startAnimation(nil)
            if controller.settings.showLivePreviewText && (!controller.committedText.isEmpty || !controller.unstableText.isEmpty) {
                displayAttr = fitTailToMaxLines(committed: controller.committedText, unstable: controller.unstableText, maxWidth: effectiveMaxTextWidth)
            } else {
                displayAttr = singleLineAttributed("Refining…", color: NSColor.white.withAlphaComponent(0.90))
            }

        case let .downloading(_, language, progress):
            badgeCode = language
            icon.isHidden = false
            icon.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "Downloading")
            icon.contentTintColor = NSColor(red: 0.42, green: 0.84, blue: 1.0, alpha: 1)
            bar.isHidden = false
            bar.doubleValue = max(0.02, min(1.0, progress))
            displayAttr = singleLineAttributed(
                "Downloading \(ModelCatalog.displayLabel(for: language))… \(Int((progress * 100).rounded()))%",
                color: NSColor.white.withAlphaComponent(0.94),
                size: 13.0
            )

        case let .pasted(text, language):
            badgeCode = language
            icon.isHidden = false
            icon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Pasted")
            icon.contentTintColor = NSColor(red: 0.30, green: 0.92, blue: 0.66, alpha: 1)
            if controller.settings.showLivePreviewText {
                displayAttr = fitTailToMaxLines(committed: text, unstable: "", maxWidth: effectiveMaxTextWidth)
            } else {
                displayAttr = singleLineAttributed("Pasted", color: NSColor.white.withAlphaComponent(0.94), size: 13.5)
            }
            let green = NSColor(red: 0.24, green: 0.86, blue: 0.60, alpha: 1).cgColor
            borderColors = [green, green]
            glowColor = green

        case let .copied(_, language):
            badgeCode = language
            icon.isHidden = false
            icon.image = NSImage(systemSymbolName: "doc.on.clipboard.fill", accessibilityDescription: "Copied")
            icon.contentTintColor = NSColor(red: 0.42, green: 0.84, blue: 1.0, alpha: 1)
            displayAttr = singleLineAttributed(
                "Copied (⌘V to paste) · Enable Accessibility for auto-paste",
                color: NSColor.white.withAlphaComponent(0.94),
                size: 13.0
            )
            postVoiceOverAnnouncementIfNeeded(for: controller.phase, message: "Dictation copied to clipboard. Press Command V to paste.")

        case let .error(message):
            badgeBox.isHidden = true
            badgeCode = nil
            icon.isHidden = false
            icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Error")
            icon.contentTintColor = NSColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1)
            displayAttr = singleLineAttributed(
                message,
                color: NSColor(red: 1.0, green: 0.84, blue: 0.84, alpha: 1),
                size: 13.0
            )
            let red = NSColor(red: 1.0, green: 0.32, blue: 0.36, alpha: 1).cgColor
            borderColors = [red, red]
            glowColor = red
            postVoiceOverAnnouncementIfNeeded(for: controller.phase, message: "Langdi error: \(message)")

        default:
            displayAttr = singleLineAttributed("", color: .white)
        }

        label.attributedStringValue = displayAttr

        var badgeW: CGFloat = 0
        let badgeH: CGFloat = 21
        if let code = badgeCode {
            let tintColor: NSColor
            if code.lowercased() == "auto" {
                badge.stringValue = "AUTO"
                tintColor = NSColor.white.withAlphaComponent(0.80)
            } else {
                badge.stringValue = ModelCatalog.shortBadge(for: code)
                switch ModelCatalog.baseCode(for: code) {
                case "bn": tintColor = NSColor(red: 0.26, green: 0.88, blue: 0.66, alpha: 1)
                case "en": tintColor = NSColor(red: 0.45, green: 0.76, blue: 1.0, alpha: 1)
                default: tintColor = NSColor(red: 0.86, green: 0.60, blue: 1.0, alpha: 1)
                }
            }
            badge.textColor = tintColor
            badgeBox.layer?.borderColor = tintColor.withAlphaComponent(0.38).cgColor
            let fittedBadge = badge.sizeThatFits(NSSize(width: 96, height: 18))
            badgeW = max(44, ceil(fittedBadge.width) + 14)
            let labelH = min(badgeH - 2, ceil(fittedBadge.height))
            badge.frame = NSRect(
                x: 0,
                y: round((badgeH - labelH) / 2.0),
                width: badgeW,
                height: labelH
            )
        }

        // Measure accurately with NSLayoutManager (+6pt horizontal buffer for NSTextFieldCell padding).
        let metrics = measureText(displayAttr, maxWidth: effectiveMaxTextWidth)
        let minW: CGFloat = isDownloadingPhase ? 220 : Self.minTextWidth
        var textW = min(effectiveMaxTextWidth, max(minW, metrics.size.width + 6))

        // Gentle width hysteresis during active listening to prevent horizontal jitter on word tweaks.
        if controller.phase == .listening {
            sessionMaxTextWidth = max(sessionMaxTextWidth, textW)
            textW = max(textW, sessionMaxTextWidth)
        } else {
            sessionMaxTextWidth = 0
        }

        // Cap height strictly to <= maxVisibleLines so long errors never leave empty space.
        let textH = max(21, metrics.cappedHeight + 4)

        let badgeGap: CGFloat = badgeBox.isHidden ? 0 : 12
        let verticalPad: CGFloat = isDownloadingPhase ? 12 : 11
        let progressExtra: CGFloat = isDownloadingPhase ? 12 : 0
        let cardH = max(46, textH + verticalPad * 2 + progressExtra)
        let cardW = 14 + 22 + 11 + textW + badgeGap + badgeW + 14

        let totalW = cardW + Self.outerPad * 2
        let totalH = cardH + Self.outerPad * 2

        let idealX = round(visible.midX - totalW / 2.0)
        let minOriginX = visible.minX + 6
        let maxOriginX = max(minOriginX, visible.maxX - totalW - 6)
        let originX = min(max(minOriginX, idealX), maxOriginX)

        let originY: CGFloat
        switch controller.settings.pillPlacement {
        case .bottomCenter:
            originY = round(visible.minY + 10)
        case .topCenter:
            let menuBarInset = full.maxY - visible.maxY
            if screen.safeAreaInsets.top > 0 {
                originY = round(full.maxY - screen.safeAreaInsets.top - totalH + (Self.outerPad - 8))
            } else {
                originY = round(full.maxY - max(24, menuBarInset) - totalH + (Self.outerPad - 8))
            }
        }

        contentView?.frame = NSRect(x: 0, y: 0, width: totalW, height: totalH)
        card.frame = NSRect(x: Self.outerPad, y: Self.outerPad, width: cardW, height: cardH)

        let midY = cardH / 2.0
        waveformContainer?.frame = NSRect(x: 14, y: midY - 10, width: 22, height: 20)
        spinner?.frame = NSRect(x: 16, y: midY - 8, width: 16, height: 16)
        statusIcon?.frame = NSRect(x: 15, y: midY - 9, width: 18, height: 18)

        if isDownloadingPhase {
            label.frame = NSRect(x: 47, y: verticalPad + progressExtra, width: textW, height: textH)
            bar.frame = NSRect(x: 47, y: 10, width: textW, height: 5)
        } else {
            label.frame = NSRect(x: 47, y: round(midY - textH / 2.0), width: textW, height: textH)
        }
        badgeBox.frame = NSRect(x: cardW - 14 - badgeW, y: round(midY - badgeH / 2.0), width: badgeW, height: badgeH)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bounds = CGRect(x: 0, y: 0, width: cardW, height: cardH)
        let radius: CGFloat = min(23, cardH / 2.0)
        let pillPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)

        shadow.frame = bounds
        shadow.shadowPath = pillPath
        glow.frame = bounds
        glow.shadowPath = pillPath
        glow.shadowColor = glowColor

        blur.frame = bounds
        blur.layer?.cornerRadius = radius
        tint.frame = bounds
        tint.cornerRadius = radius

        specular.frame = bounds
        specular.path = CGPath(
            roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5),
            cornerWidth: max(0, radius - 1.5),
            cornerHeight: max(0, radius - 1.5),
            transform: nil
        )

        border.frame = bounds
        border.colors = borderColors
        mask.frame = bounds
        mask.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75),
            cornerWidth: max(0, radius - 0.75),
            cornerHeight: max(0, radius - 0.75),
            transform: nil
        )
        CATransaction.commit()

        let newFrame = NSRect(x: originX, y: originY, width: totalW, height: totalH)
        if frame != newFrame {
            setFrame(newFrame, display: true)
        }
    }

    private func postVoiceOverAnnouncementIfNeeded(for phase: DictationPhase, message: String) {
        guard lastAnnouncedPhase != phase else { return }
        lastAnnouncedPhase = phase
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    // MARK: - Animation Timer (Zero CPU in Hidden & Static States)

    private var needsActiveAnimation: Bool {
        switch controller.phase {
        case .listening:
            return true
        case .finalizing, .downloading:
            return !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        default:
            return false
        }
    }

    private func updateAnimationTimerForPhase() {
        guard isShown else {
            stopAnimationTimer()
            return
        }
        if needsActiveAnimation {
            startAnimationTimer()
        } else {
            stopAnimationTimer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glowLayer?.shadowOpacity = 0.36
            glowLayer?.shadowRadius = 11
            borderLayer?.opacity = 0.92
            CATransaction.commit()
        }
    }

    private func startAnimationTimer() {
        if animationTimer != nil { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let interval = reduceMotion ? (1.0 / 15.0) : (1.0 / 30.0)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickAnimation(dt: interval, reduceMotion: reduceMotion)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func stopAnimationTimer() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    private func tickAnimation(dt: Double, reduceMotion: Bool) {
        guard isShown, needsActiveAnimation else {
            stopAnimationTimer()
            return
        }
        animPhase += dt
        let level = controller.phase == .listening ? max(0.08, Double(controller.audioLevel)) : 0.14
        let pulse = 0.5 + 0.5 * sin(animPhase * 3.4)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if !reduceMotion {
            glowLayer?.shadowOpacity = Float(0.28 + level * 0.32 + pulse * 0.10)
            glowLayer?.shadowRadius = CGFloat(10 + level * 7)
            borderLayer?.opacity = Float(0.76 + pulse * 0.24)
        } else {
            glowLayer?.shadowOpacity = 0.34
            glowLayer?.shadowRadius = 10
            borderLayer?.opacity = 0.92
        }

        if controller.phase == .listening {
            for (index, bar) in waveformBars.enumerated() {
                let wave = reduceMotion ? 0.75 : (0.5 + 0.5 * sin(animPhase * 8.0 + Double(index) * 0.95))
                let h = CGFloat(5.0 + 14.0 * level * (0.45 + 0.55 * wave))
                bar.frame = CGRect(x: CGFloat(index) * 4.7, y: (20 - h) / 2.0, width: 2.8, height: h)
            }
        }

        CATransaction.commit()
    }

    private var isDownloadingPhase: Bool {
        if case .downloading = controller.phase { return true }
        return false
    }

    /// Resolves the screen where the user is currently typing (frontmost window's display),
    /// falling back to the cursor's display only when no normal frontmost window rect is found.
    private func resolveTargetScreen() -> NSScreen {
        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let primaryMaxY = NSScreen.screens.first?.frame.maxY,
           let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in windowList {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID == frontPID,
                      let layer = info[kCGWindowLayer as String] as? Int,
                      layer == 0,
                      let boundsRaw = info[kCGWindowBounds as String],
                      let cgRect = CGRect(dictionaryRepresentation: boundsRaw as! CFDictionary),
                      cgRect.width > 60, cgRect.height > 60 else { continue }
                let centerAppKit = NSPoint(x: cgRect.midX, y: primaryMaxY - cgRect.midY)
                if let matched = NSScreen.screens.first(where: { $0.frame.contains(centerAppKit) }) {
                    return matched
                }
            }
        }

        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }
}
