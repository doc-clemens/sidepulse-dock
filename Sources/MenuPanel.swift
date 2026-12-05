// SidePulse Dock – Panel unter dem Menueleisten-Symbol: Ein/Aus, Taschenlampe, Dock-Reflexion,
// Farbring (Farbton rundum, nach innen weiss; mit Taschenlampe Weisston kalt oben / warm unten)
// und Helligkeit. Flach gezeichnet. Wird zusammen mit MenuBar.swift und main.swift gebaut.
import AppKit

// MARK: - Zustand fuers Panel

struct LichtPanelState {
    var mode: MenuBarController.Mode
    var hue: Double
    var sat: Double
    /// Weisston der Taschenlampe: -1 warm (unten) ... 0 weiss ... 1 kalt (oben)
    var torchY: Double
    var level: Double
    var overlay: Bool
    var mirror = false
    var isOn: Bool { mode != .off }
}

// MARK: - Popover

/// faengt alle Klicks ab (Panel ohne SidePulse)
final class LichtBlockerView: NSView {
    override var isFlipped: Bool { true }   // gleiche Koordinaten wie das Panel
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

final class MenuPanel: NSObject, NSPopoverDelegate {
    private unowned let controller: MenuBarController
    private let popover = NSPopover()
    private let content = LichtPanelView()
    private var liveTimer: Timer?

    init(controller: MenuBarController) {
        self.controller = controller
        super.init()
        let vc = NSViewController()
        vc.view = content
        popover.contentViewController = vc
        popover.contentSize = content.frame.size
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        content.onPower = { [weak self] in
            guard let c = self?.controller else { return }
            c.setOn(!c.isOn)
        }
        content.onTorch = { [weak self] in
            guard let c = self?.controller else { return }
            c.setTorch(c.mode != .torch)
        }
        content.onMirror = { [weak self] in
            guard let c = self?.controller else { return }
            c.setMirror(!c.isMirror)
        }
        content.onDock = { [weak self] in
            guard let c = self?.controller else { return }
            c.setOverlay(!c.overlayOn)
        }
        content.onResize = { [weak self] in
            guard let self else { return }
            self.popover.contentSize = self.content.frame.size
        }
        content.onHue = { [weak self] in
            guard let c = self?.content else { return }
            c.setHue(open: !c.hueOpen, animated: true)
        }
        content.onPick = { [weak self] h, s in self?.controller.pickColor(hue: h, sat: s) }
        content.onTone = { [weak self] y in self?.controller.setTorchY(y) }
        content.onCenter = { [weak self] in
            guard let c = self?.controller, c.mode == .color else { return }
            c.backToAuto()
        }
        content.onLevel = { [weak self] v in self?.controller.setLevel(v) }

        controller.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    func toggle(from button: NSStatusBarButton) {
        if popover.isShown { popover.performClose(nil); return }
        refresh()
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func refresh() {
        let c = controller
        content.state = LichtPanelState(mode: c.mode, hue: c.colorHue, sat: c.colorSat,
                                        torchY: c.torchY,
                                        level: c.level, overlay: c.overlayOn, mirror: c.isMirror)
        content.disconnected = noSidePulse
    }

    /// Leiste und Status live nachziehen, solange das Panel offen ist (~20 Bilder/s)
    private func tick() { content.setLive(leds: LedMirror.shared.current, status: ledStatus) }

    func popoverWillShow(_ notification: Notification) {
        refresh(); tick()
        liveTimer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        liveTimer = t
    }
    func popoverDidClose(_ notification: Notification) {
        liveTimer?.invalidate(); liveTimer = nil
        content.setHistory(open: false, animated: false)
        content.setHue(open: false, animated: false)
    }
}

// MARK: - Inhalt

final class LichtPanelView: NSView {
    static let width: CGFloat = 232
    private static let pad: CGFloat = 16

    var onPower: (() -> Void)?
    var onTorch: (() -> Void)?
    var onMirror: (() -> Void)?
    var onDock: (() -> Void)?
    var onHue: (() -> Void)?
    var onPick: ((Double, Double) -> Void)?
    var onTone: ((Double) -> Void)?
    var onCenter: (() -> Void)?
    var onLevel: ((Double) -> Void)?

    var state = LichtPanelState(mode: .auto, hue: 0.07, sat: 1, torchY: 0, level: 0.6, overlay: false) {
        didSet { apply() }
    }

    private let power = LichtRoundButton(symbol: "power", size: 28)
    private let torch = LichtRoundButton(symbol: "flashlight.off.fill", size: 28)
    private let mirror = LichtRoundButton(symbol: "rectangle.split.2x1", size: 28)
    private let dock = LichtRoundButton(symbol: "dock.rectangle", size: 28)
    private let hueButton = LichtRoundButton(symbol: "lightbulb.2.fill", size: 28)
    private var hueView: HueView!
    private(set) var hueOpen = false
    private var normalHeight: CGFloat = 0
    /// das Panel waechst fuer die Hue-Ansicht (Popover-Groesse nachziehen)
    var onResize: (() -> Void)?
    let bar = LichtBarView(frame: NSRect(x: 0, y: 0, width: LichtPanelView.width, height: 40))   // Schein am unteren Rand (Hoehe: 1/3 Panel)
    private let statusHit = LichtClickArea()
    private let lower = LichtFlippedView()          // alles unter der Statuszeile (blendet fuer den Verlauf aus)
    private let history = NSScrollView()
    private let historyList = LichtFlippedView()
    private(set) var historyOpen = false
    private var historySig = (count: -1, first: Date.distantPast)
    private let statusLeft = NSTextField(labelWithString: ""), statusRight = NSTextField(labelWithString: "")
    private var ledStatusNow: (left: String, right: String) = ("", "")
    let ring = LichtRingView(frame: NSRect(x: 0, y: 0, width: 184, height: 184))
    private let slider = NSSlider(value: 0.6, minValue: 0.05, maxValue: 1, target: nil, action: nil)
    private let sunMin = NSImageView(), sunMax = NSImageView()

    override var isFlipped: Bool { true }

    init() {
        let p = Self.pad, w = Self.width
        super.init(frame: .zero)
        var y = p

        // Kopfzeile: Ein/Aus links, Taschenlampe und Dock rechts
        power.frame.origin = NSPoint(x: p, y: y)
        power.target = self; power.action = #selector(powerClicked)
        mirror.frame.origin = NSPoint(x: power.frame.maxX + 8, y: y)
        mirror.target = self; mirror.action = #selector(mirrorClicked)
        mirror.activeColor = .systemYellow; mirror.activeTint = .black
        hueButton.frame.origin = NSPoint(x: w - p - hueButton.frame.width, y: y)
        hueButton.target = self; hueButton.action = #selector(hueClicked)
        hueButton.toolTip = "Philips Hue"
        dock.frame.origin = NSPoint(x: hueButton.frame.minX - 8 - dock.frame.width, y: y)
        dock.target = self; dock.action = #selector(dockClicked)
        torch.frame.origin = NSPoint(x: dock.frame.minX - 8 - torch.frame.width, y: y)
        torch.target = self; torch.action = #selector(torchClicked)
        y += power.frame.height + 10
        let lowerTop = y

        // Farbring
        ring.frame.origin = NSPoint(x: (w - ring.frame.width) / 2, y: y)
        ring.onPick = { [weak self] h, s in self?.onPick?(h, s) }
        ring.onTone = { [weak self] y in self?.onTone?(y) }
        ring.onCenter = { [weak self] in self?.onCenter?() }
        y += ring.frame.height + 14

        // Helligkeit
        let sliderH: CGFloat = 22, icon: CGFloat = 18
        sunMin.image = NSImage(systemSymbolName: "sun.min", accessibilityDescription: "dimmer")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        sunMax.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "brighter")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        for s in [sunMin, sunMax] { s.imageScaling = .scaleNone }
        sunMin.frame = NSRect(x: p, y: y + (sliderH - icon) / 2, width: icon, height: icon)
        sunMax.frame = NSRect(x: w - p - icon, y: y + (sliderH - icon) / 2, width: icon, height: icon)
        slider.frame = NSRect(x: sunMin.frame.maxX + 6, y: y, width: sunMax.frame.minX - 6 - sunMin.frame.maxX - 6, height: sliderH)
        slider.isContinuous = true
        slider.target = self; slider.action = #selector(slid)
        slider.toolTip = "Brightness"
        y += sliderH + 12
        let lowerBottom = y

        // Status ganz unten, im Schein der LEDs
        for (l, a) in [(statusLeft, NSTextAlignment.left), (statusRight, .right)] {
            l.font = .systemFont(ofSize: 11, weight: .medium)
            l.textColor = .secondaryLabelColor
            l.alignment = a
            l.lineBreakMode = .byTruncatingTail
        }
        statusLeft.frame = NSRect(x: p, y: y, width: w - 2 * p, height: 15)
        statusRight.frame = NSRect(x: w / 2, y: y, width: w / 2 - p, height: 15)
        statusHit.frame = NSRect(x: p, y: y - 3, width: w - 2 * p, height: 21)
        statusHit.toolTip = "History"
        statusHit.onClick = { [weak self] in guard let self else { return }; self.setHistory(open: !self.historyOpen, animated: true) }
        y += 15 + 13

        frame = NSRect(x: 0, y: 0, width: w, height: y)
        wantsLayer = true
        bar.frame = NSRect(x: 0, y: y - (y * 0.5).rounded(), width: w, height: (y * 0.5).rounded())
        // Ring und Regler als eigene Ebene, damit sie sich fuer den Verlauf ausblenden lassen
        lower.frame = NSRect(x: 0, y: lowerTop, width: w, height: lowerBottom - lowerTop)
        for v in [ring, sunMin, slider, sunMax] as [NSView] { v.frame.origin.y -= lowerTop; lower.addSubview(v) }
        // Verlauf an derselben Stelle, waechst von unten (neuester Eintrag direkt ueber dem Status) nach oben
        history.frame = NSRect(x: p, y: lowerTop - 4, width: w - p - 2, height: lowerBottom - lowerTop)   // Scroller liegt im rechten Rand, Text bleibt frei
        history.drawsBackground = false
        history.hasVerticalScroller = true
        history.autohidesScrollers = true
        history.scrollerStyle = .overlay
        history.documentView = historyList
        history.alphaValue = 0
        history.isHidden = true
        // Hue-Ansicht: ersetzt alles unter der Kopfzeile
        normalHeight = y
        hueView = HueView(frame: NSRect(x: 0, y: lowerTop, width: w, height: HueView.height))
        hueView.alphaValue = 0; hueView.isHidden = true
        // Hue-Knopf blau, solange die Hue-Show an ist
        hueView.onHueChange = { [weak self] in
            let h = HueManager.shared
            self?.hueButton.active = h.settings.enabled && h.settings.paired
        }
        hueView.onHueChange?()
        for v in [bar, lower, history, hueView, power, mirror, torch, dock, hueButton, statusLeft, statusRight, statusHit] as [NSView] { addSubview(v) }
        apply()
    }

    /// Ohne SidePulse: alles ausgegraut, Hinweis darueber, keine Bedienung
    var disconnected = false {
        didSet {
            guard disconnected != oldValue else { return }
            for v in subviews where v !== blocker { v.alphaValue = disconnected ? 0.25 : (v === history ? (historyOpen ? 1 : 0) : 1) }
            if disconnected {
                blocker.frame = bounds; blocker.autoresizingMask = [.width, .height]
                let l = NSTextField(labelWithString: "No SidePulse connected")
                l.font = .systemFont(ofSize: 13, weight: .semibold); l.textColor = .labelColor; l.alignment = .center
                let rf = ring.convert(ring.bounds, to: self)   // mitten auf den Ring
                l.frame = NSRect(x: 0, y: rf.midY - 10, width: bounds.width, height: 20)
                ring.suppressCenter = true                   // "Auto"/"Off" darunter weg
                statusLeft.isHidden = true; statusRight.isHidden = true
                blocker.subviews.forEach { $0.removeFromSuperview() }; blocker.addSubview(l)
                addSubview(blocker)
            } else { blocker.removeFromSuperview() }
        }
    }
    private let blocker = LichtBlockerView()
    required init?(coder: NSCoder) { fatalError() }

    private func apply() {
        let s = state, on = s.isOn
        power.active = on
        power.toolTip = on ? "Turn off SidePulse Dock" : "Turn on SidePulse Dock"
        torch.active = s.mode == .torch
        torch.symbol = s.mode == .torch ? "flashlight.on.fill" : "flashlight.off.fill"
        torch.toolTip = s.mode == .torch ? "Turn off flashlight" : "Flashlight"
        dock.active = s.overlay
        dock.toolTip = s.overlay ? "Turn off Dock reflection" : "Dock reflection"
        mirror.active = s.mirror
        mirror.toolTip = s.mirror ? "Mirror Mode on: only mirrors what the SidePulse shows" : "Mirror Mode: only mirror the SidePulse, no own colors"
        for b in [torch, dock] { b.isEnabled = on }
        slider.isEnabled = on
        for i in [sunMin, sunMax] { i.contentTintColor = on ? .secondaryLabelColor : .quaternaryLabelColor }
        ring.state = s
        bar.dimmed = !on
        updateStatus()
        // waehrend der Nutzer zieht, den Regler nicht zuruecksetzen
        if window == nil || NSEvent.pressedMouseButtons == 0 { slider.doubleValue = s.level }
    }

    /// Live-Farben der 8 LEDs und Status (links/rechts) uebernehmen
    func setLive(leds: [RGB], status: (left: String, right: String)) {
        bar.update(leds, t: ProcessInfo.processInfo.systemUptime)
        if status != ledStatusNow { ledStatusNow = status; updateStatus() }
        if historyOpen { reloadHistory() }
    }

    // MARK: Verlauf

    /// Klick auf den Status: Verlauf ein-/ausblenden, der Rest darunter blendet weich aus bzw. wieder ein
    func setHistory(open: Bool, animated: Bool) {
        guard open != historyOpen || !animated else { return }
        historyOpen = open
        updateStatus()
        if open { reloadHistory(force: true) }
        let show: NSView = open ? history : lower, hide: NSView = open ? lower : history
        show.isHidden = false
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                show.animator().alphaValue = 1
                hide.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.historyOpen == open else { return }
                hide.isHidden = true
            })
        } else {
            show.alphaValue = 1; hide.alphaValue = 0; hide.isHidden = true
        }
    }

    private func reloadHistory(force: Bool = false) {
        let items = statusHistory
        let sig = (count: items.count, first: items.first?.date ?? .distantPast)
        guard force || sig.count != historySig.count || sig.first != historySig.first else { return }
        historySig = sig
        historyList.subviews.forEach { $0.removeFromSuperview() }
        let w = history.frame.width - Self.pad + 2, rowH: CGFloat = 19
        let fmt = DateFormatter(); fmt.dateFormat = "HH:mm"
        if items.isEmpty {
            let l = NSTextField(labelWithString: "No history yet")
            l.font = .systemFont(ofSize: 11); l.textColor = .tertiaryLabelColor
            l.frame = NSRect(x: 0, y: 0, width: w, height: 16); l.alignment = .center
            historyList.addSubview(l)
        }
        let docH = max(history.contentSize.height, 4 + CGFloat(max(1, items.count)) * rowH)
        if items.isEmpty { historyList.subviews.first?.frame.origin.y = docH - 18 }
        for (i, e) in items.enumerated() {
            let y = docH - 2 - CGFloat(i + 1) * rowH   // neuester unten
            let t = NSTextField(labelWithString: fmt.string(from: e.date))
            t.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); t.textColor = .tertiaryLabelColor
            t.frame = NSRect(x: 0, y: y + 1, width: 36, height: 15)
            historyList.addSubview(t)
            // wie die Statuszeile: ein Text, oder links/rechts nebeneinander
            let x0: CGFloat = 40, right = w - 4
            func label(_ text: String, _ align: NSTextAlignment) -> NSTextField {
                let l = NSTextField(labelWithString: text)
                l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor
                l.lineBreakMode = .byTruncatingTail; l.alignment = align
                historyList.addSubview(l); return l
            }
            let left = label(e.left, .left)
            if e.right.isEmpty {
                left.frame = NSRect(x: x0, y: y, width: right - x0, height: 16)
            } else {   // links/rechts wie die Statuszeile; Platz nach Bedarf teilen
                let rl = label(e.right, .right)
                let lw = ceil(left.attributedStringValue.size().width) + 4, rw = ceil(rl.attributedStringValue.size().width) + 4
                let avail = right - x0 - 8
                var rW = min(rw, avail / 2), lW = avail - rW
                if lw < lW { lW = lw; rW = min(rw, avail - lW) }
                left.frame = NSRect(x: x0, y: y, width: lW, height: 16)
                rl.frame = NSRect(x: right - rW, y: y, width: rW, height: 16)
            }
        }
        historyList.frame = NSRect(x: 0, y: 0, width: w, height: docH)
        // ganz nach unten (neuester Eintrag)
        history.contentView.scroll(to: NSPoint(x: 0, y: max(0, docH - history.contentSize.height)))
        history.reflectScrolledClipView(history.contentView)
    }

    private func updateStatus() {
        var l = ledStatusNow.left, r = ledStatusNow.right
        switch state.mode {
        case .torch: (l, r) = ("Flashlight", "")
        case .color: (l, r) = ("Color", "")
        case .off: (l, r) = ("Off", "")
        case .auto: break
        }
        let p = Self.pad, w = Self.width
        if r.isEmpty {   // ein Text, mittig
            statusLeft.alignment = .center
            statusLeft.frame = NSRect(x: p, y: statusLeft.frame.minY, width: w - 2 * p, height: 14)
        } else {          // je Haelfte: links buendig links, rechts buendig rechts
            statusLeft.alignment = .left
            statusLeft.frame = NSRect(x: p, y: statusLeft.frame.minY, width: w / 2 - p - 4, height: 14)
        }
        statusLeft.stringValue = l
        statusRight.stringValue = r
        statusRight.isHidden = r.isEmpty
        let c: NSColor = historyOpen ? .controlAccentColor
            : (state.mirror && state.mode == .auto) ? .systemYellow
            : (state.isOn ? .secondaryLabelColor : .tertiaryLabelColor)
        statusLeft.textColor = c; statusRight.textColor = c
    }

    @objc private func powerClicked() { onPower?() }
    @objc private func torchClicked() { onTorch?() }
    @objc private func mirrorClicked() { onMirror?() }
    @objc private func dockClicked() { onDock?() }
    @objc private func hueClicked() { onHue?() }

    /// Hue-Knopf: Panel leeren und die Hue-Ansicht zeigen, nochmal klicken: zurueck
    func setHue(open: Bool, animated: Bool) {
        guard open != hueOpen else { return }
        hueOpen = open
        hueButton.toolTip = open ? "Back" : "Philips Hue"
        if open { hueView.opened() } else { hueView.closed() }
        // Hoehe: Hue-Ansicht braucht mehr Platz als Ring und Regler; der Schein bleibt am unteren Rand
        let h = open ? max(normalHeight, hueView.frame.maxY + 10) : normalHeight
        if h != frame.height {
            frame.size.height = h
            bar.frame.origin.y = h - bar.frame.height
            onResize?()
        }
        let others: [NSView] = [historyOpen ? history : lower, statusLeft, statusRight, statusHit]
        let show: [NSView] = open ? [hueView] : others, hide: [NSView] = open ? others : [hueView]
        for v in show { v.isHidden = v === statusRight && statusRight.stringValue.isEmpty }
        let done = { [weak self] in
            guard let self, self.hueOpen == open else { return }
            for v in hide { v.isHidden = true }
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for v in show { v.animator().alphaValue = 1 }
                for v in hide { v.animator().alphaValue = 0 }
                bar.animator().alphaValue = open ? 0.35 : 1
            }, completionHandler: done)
        } else {
            for v in show { v.alphaValue = 1 }; for v in hide { v.alphaValue = 0 }
            bar.alphaValue = open ? 0.35 : 1; done()
        }
    }
    @objc private func slid() { onLevel?(slider.doubleValue) }
}

// MARK: - LED-Leiste

final class LichtFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Unsichtbare Klickflaeche (Statuszeile): Hand-Zeiger, Klick ruft onClick
final class LichtClickArea: NSView {
    var onClick: (() -> Void)?
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Die LED-Farben als Spiegelung am unteren Panelrand: weicher Schein, waagrecht zwischen den 8 LEDs verlaufend (0 = links).
/// Gerastert in erweitertem linearem sRGB (Float16): helle LEDs leuchten auf HDR-Displays heller als UI-Weiss.
final class LichtBarView: NSView {
    private var leds: [RGB] = Array(repeating: (0, 0, 0), count: 8)
    var dimmed = false { didSet { if dimmed != oldValue { render() } } }
    private let imageView = PassThroughImageView()
    /// geglaettete Hoehe je LED (0...1) und eigene langsame Phase, damit die Hoehen nie alle gleich sind
    private var heights = [Double](repeating: 0, count: 8)
    private let phase: [Double] = (0..<8).map { Double($0) * 2.39 + 0.7 }
    private let speed: [Double] = (0..<8).map { 0.35 + 0.22 * Double(($0 * 5) % 8) / 8 }
    private var time = 0.0
    private var drawnEmpty = false
    // kleine Bitmap (4 pt je Pixel), weich hochskaliert
    private let cell: CGFloat = 4

    override init(frame: NSRect) {
        super.init(frame: frame)
        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleAxesIndependently
        imageView.preferredImageDynamicRange = .high
        addSubview(imageView)
        render()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { render() }
    override func viewDidMoveToWindow() { render() }

    /// je Takt (~20/s): Farben uebernehmen, Hoehen nachziehen, neu rastern (nur solange etwas leuchtet)
    func update(_ new: [RGB], t: Double, settle: Bool = false) {
        leds = new
        time = t
        for i in 0..<8 {
            let lv = !dimmed && i < leds.count ? displayColor(leds[i]).level : 0
            heights[i] = settle ? lv : heights[i] + (lv - heights[i]) * 0.18
        }
        let lit = heights.contains { $0 > 0.004 }
        if !lit && drawnEmpty { return }
        render()
    }

    /// wie weit Weiss ueber UI-Weiss hinaus darf (vom Menueleisten-Symbol nachgefuehrt, sonst vom eigenen Bildschirm)
    private var gain: Double {
        if RingIcon.hdrGain > 1.01 { return RingIcon.hdrGain }
        let room = Double(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        return max(1, min(2.6, room * 0.95))
    }

    private func render() {
        let bw = max(1, Int(bounds.width / cell)), bh = max(1, Int(bounds.height / cell))
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let g = gain, n = 8
        // Farbe je LED (sRGB-Farbton, linear fuer den Puffer); nahezu weiss wird wirklich weiss, hell: HDR
        var col = [(Double, Double, Double)](), lvs = [Double](), vary = [Double]()
        for i in 0..<n {
            let c = i < leds.count && !dimmed ? leds[i] : (0, 0, 0)
            let d = displayColor(c)
            var hue = (srgbDecode(d.r), srgbDecode(d.g), srgbDecode(d.b))
            let mx = max(c.0, c.1, c.2), mn = min(c.0, c.1, c.2)
            if mx > 1 {
                var wh = max(0, min(1, (mn / mx - 0.45) / 0.4)); wh = wh * wh * (3 - 2 * wh)
                hue = (hue.0 + (1 - hue.0) * wh, hue.1 + (1 - hue.1) * wh, hue.2 + (1 - hue.2) * wh)
            }
            var hh = max(0, min(1, (d.level - 0.55) / 0.45)); hh = hh * hh * (3 - 2 * hh)
            let boost = 1 + (g - 1) * hh
            col.append((hue.0 * boost, hue.1 * boost, hue.2 * boost))
            lvs.append(dimmed ? 0 : d.level)
            // langsames Wogen +-14 %, je LED eigene Phase und Geschwindigkeit
            vary.append(0.14 * sin(time * speed[i] * 2 * .pi / 3 + phase[i]))
        }
        let sigma = 0.85 / Double(n), amt = dark ? 0.42 : 0.34
        var buf = [Float16](repeating: 0, count: bw * bh * 4)
        var any = false
        for x in 0..<bw {
            let fx = (Double(x) + 0.5) / Double(bw)
            var r = 0.0, gg = 0.0, b = 0.0, h = 0.0, lv = 0.0, ws = 0.0
            for i in 0..<n {
                let d = (fx - (Double(i) + 0.5) / Double(n)) / sigma
                let w = exp(-d * d) * (0.05 + lvs[i])      // helle LEDs praegen die Farbe
                r += col[i].0 * w; gg += col[i].1 * w; b += col[i].2 * w
                h += (0.22 + 0.78 * heights[i]) * (1 + vary[i]) * w
                lv += lvs[i] * exp(-d * d); ws += w
            }
            guard ws > 0, lv > 0.004 else { continue }
            r /= ws; gg /= ws; b /= ws; h /= ws
            lv = min(1, lv / 1.0)
            let alpha = amt * pow(lv, 0.5)
            let hPx = max(0.5, h * Double(bh) * 0.5)   // Lappenhoehe in Bitmap-Pixeln; Ansicht = 1/3 Panel, Auslauf endet weit darunter
            for y in 0..<bh {
                let v = (Double(y) + 0.5) / hPx    // 0 = unterer Rand
                let top = 1 - (Double(y) + 0.5) / Double(bh)   // sanft auf 0 am oberen Ende der Flaeche
                let a = alpha * exp(-pow(v, 1.6) * 1.3) * top * top * (3 - 2 * top)  // sehr weicher Auslauf, oben bei ~0
                guard a > 0.002 else { break }
                any = true
                let k = ((bh - 1 - y) * bw + x) * 4
                buf[k] = Float16(r * a); buf[k + 1] = Float16(gg * a); buf[k + 2] = Float16(b * a); buf[k + 3] = Float16(a)
            }
        }
        drawnEmpty = !any
        let img = buf.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: bw, height: bh, bitsPerComponent: 16, bytesPerRow: bw * 8,
                      space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                        | CGBitmapInfo.byteOrder16Little.rawValue)?.makeImage()
        }
        if let img { imageView.image = NSImage(cgImage: img, size: bounds.size) }
    }
}

// MARK: - Runder Symbol-Knopf (flach)

final class LichtRoundButton: NSButton {
    var active = false { didSet { if active != oldValue { needsDisplay = true } } }
    var activeColor: NSColor = .controlAccentColor, activeTint: NSColor = .white
    var symbol: String { didSet { if symbol != oldValue { needsDisplay = true } } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(symbol: String, size: CGFloat) {
        self.symbol = symbol
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds)
        let pressed = isHighlighted, hot = hovering && isEnabled
        let fill: NSColor = active && isEnabled
            ? (pressed ? activeColor.blended(withFraction: 0.2, of: .black)! : activeColor)
            : NSColor.labelColor.withAlphaComponent(pressed ? 0.16 : hot ? 0.11 : 0.06)
        fill.setFill(); circle.fill()
        let tint: NSColor = !isEnabled ? .tertiaryLabelColor : active ? activeTint : .secondaryLabelColor
        let cfg = NSImage.SymbolConfiguration(pointSize: bounds.width * 0.46, weight: .medium).applying(.init(paletteColors: [tint]))
        guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
        let s = img.size
        img.draw(in: NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
    }
}

// MARK: - Farbring

/// Breiter, flacher Ring. Farbe: Farbton rundum, aussen voll gesaettigt, innen weiss.
/// Taschenlampe (wie Apple Home): senkrechter Verlauf, oben kalt, Mitte weiss, unten warm; nur die Hoehe zaehlt.
final class LichtRingView: NSView {
    var onPick: ((Double, Double) -> Void)?
    var onTone: ((Double) -> Void)?
    var onCenter: (() -> Void)?
    var state = LichtPanelState(mode: .auto, hue: 0.07, sat: 1, torchY: 0, level: 1, overlay: false) {
        didSet {
            let w: CGFloat = state.mode == .torch ? 1 : 0
            let d: CGFloat = state.isOn ? 0 : 1
            if w != whiteTarget || d != dimTarget { whiteTarget = w; dimTarget = d; animate() }
            updateCenterText()
            needsDisplay = true
        }
    }

    // Geometrie (Punkte)
    private let margin: CGFloat = 8
    private var outerR: CGFloat { min(bounds.width, bounds.height) / 2 - margin }
    private var innerR: CGFloat { 26 }
    private var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
    /// Staerke 0 (weiss) bei rInner, 1 (voll) ab rOuter
    private var rInner: CGFloat { innerR + 4 }
    private var rOuter: CGFloat { outerR - 6 }

    private var colorRing: CGImage?, toneRing: CGImage?
    private var white: CGFloat = 0, whiteTarget: CGFloat = 0
    private var dim: CGFloat = 0, dimTarget: CGFloat = 0
    private var anim: Timer?

    private var dragColor: (Double, Double)?
    private var dragTone: CGPoint?          // Knopf beim Ziehen (relativ zur Mitte)
    private var lastTonePoint: CGPoint?     // zuletzt geklickte Stelle, damit der Knopf dort bleibt
    private var dragging = false, toneDrag = false
    private var lastSent = 0.0
    private var pendingSend: DispatchWorkItem?
    private var hoverCenter = false { didSet { if hoverCenter != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Endzustand ohne Animation (fuer die Vorschau)
    func snap() { white = whiteTarget; dim = dimTarget; needsDisplay = true }

    private func animate() {
        guard window != nil else { snap(); return }
        if anim != nil { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.white += (self.whiteTarget - self.white) * 0.2
            self.dim += (self.dimTarget - self.dim) * 0.2
            if abs(self.white - self.whiteTarget) < 0.01 && abs(self.dim - self.dimTarget) < 0.01 {
                self.white = self.whiteTarget; self.dim = self.dimTarget
                t.invalidate(); self.anim = nil
            }
            self.needsDisplay = true
        }
        RunLoop.main.add(t, forMode: .common)
        anim = t
    }

    // MARK: Abbildungen

    /// mathematischer Winkel (rad, gegen den Uhrzeigersinn ab rechts) -> Farbton 0..1
    private static func hue(_ ang: Double) -> Double { var h = ang / (2 * .pi); if h < 0 { h += 1 }; return h }
    private func strength(forRadius r: CGFloat) -> Double { Double(max(0, min(1, (r - rInner) / (rOuter - rInner)))) }
    private func radius(forStrength s: Double) -> CGFloat { rInner + CGFloat(max(0, min(1, s))) * (rOuter - rInner) }

    // Weisston: Knopfstelle relativ zur Mitte, immer auf dem Ring
    private var knobBand: ClosedRange<CGFloat> { (innerR + 8)...(outerR - 8) }
    private func clampToRing(_ p: CGPoint) -> CGPoint {
        let d = max(0.001, (p.x * p.x + p.y * p.y).squareRoot())
        let r = min(knobBand.upperBound, max(knobBand.lowerBound, d))
        return CGPoint(x: p.x / d * r, y: p.y / d * r)
    }
    private func toneY(_ p: CGPoint) -> Double { Double(max(-1, min(1, p.y / outerR))) }
    private var currentToneY: Double { dragTone.map(toneY) ?? state.torchY }
    /// Knopf: an der zuletzt geklickten Stelle, sonst rechts am Ring auf der Hoehe torchY
    private var toneKnob: CGPoint {
        if let p = dragTone { return p }
        if let p = lastTonePoint, abs(toneY(p) - state.torchY) < 0.01 { return p }
        let yp = CGFloat(state.torchY) * outerR
        let mid = (knobBand.lowerBound + knobBand.upperBound) / 2
        let r = min(knobBand.upperBound, max(mid, abs(yp)))
        let y = max(-r, min(r, yp))
        return CGPoint(x: (r * r - y * y).squareRoot(), y: y)
    }

    // MARK: Ring rendern (2x, flach)

    private func renderRing(tone: Bool) -> CGImage? {
        let sc = 2.0
        let d = Int((Double(outerR) * 2 * sc).rounded())
        let c0 = Double(d) / 2
        let ro = Double(outerR) * sc, ri = Double(innerR) * sc
        let si = Double(rInner) * sc, so = Double(rOuter) * sc
        let n = 1024
        var hueLUT = [(Double, Double, Double)]()
        if !tone {
            for i in 0..<n {
                let col = NSColor(calibratedHue: CGFloat(i) / CGFloat(n), saturation: 1, brightness: 1, alpha: 1).usingColorSpace(.sRGB)!
                hueLUT.append((Double(col.redComponent), Double(col.greenComponent), Double(col.blueComponent)))
            }
        }
        // Weisston: Tabelle ueber die Hoehe -1...1
        let ny = 512
        let toneLUT = tone ? (0..<ny).map { MenuBarController.toneColor(y: Double($0) / Double(ny - 1) * 2 - 1) } : []
        var px = [UInt32](repeating: 0, count: d * d)
        for y in 0..<d { for x in 0..<d {
            let dx = Double(x) + 0.5 - c0, dy = c0 - Double(y) - 0.5
            let dist = (dx * dx + dy * dy).squareRoot()
            let cov = max(0, min(1, ro - dist + 0.5)) * max(0, min(1, dist - ri + 0.5))
            guard cov > 0 else { continue }
            let ang = atan2(dy, dx)
            let s = max(0, min(1, (dist - si) / (so - si)))
            let c: (Double, Double, Double)
            if tone {
                let yy = max(-1, min(1, dy / ro))
                c = toneLUT[min(ny - 1, Int((yy + 1) / 2 * Double(ny - 1) + 0.5))]
            } else {
                let f = hueLUT[min(n - 1, Int(Self.hue(ang) * Double(n)))]
                c = (1 - s * (1 - f.0), 1 - s * (1 - f.1), 1 - s * (1 - f.2))
            }
            let A = cov * 255
            px[y * d + x] = UInt32(max(0, min(1, c.0)) * A) | UInt32(max(0, min(1, c.1)) * A) << 8
                | UInt32(max(0, min(1, c.2)) * A) << 16 | UInt32(A) << 24
        } }
        return px.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: d, height: d, bitsPerComponent: 8, bytesPerRow: d * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }

    // MARK: Zeichnen

    private func hsb(_ h: Double, _ s: Double) -> NSColor { NSColor(calibratedHue: CGFloat(h), saturation: CGFloat(s), brightness: 1, alpha: 1) }
    private func toneColor(_ y: Double) -> NSColor {
        let c = MenuBarController.toneColor(y: y)
        return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if colorRing == nil { colorRing = renderRing(tone: false) }
        if toneRing == nil { toneRing = renderRing(tone: true) }
        let c = center, ro = outerR
        let ringRect = CGRect(x: c.x - ro, y: c.y - ro, width: ro * 2, height: ro * 2)

        ctx.saveGState()
        ctx.setAlpha(1 - 0.72 * dim)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        if white < 1, let img = colorRing { ctx.setAlpha(1 - white); ctx.draw(img, in: ringRect) }
        if white > 0, let img = toneRing { ctx.setAlpha(white); ctx.draw(img, in: ringRect) }
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        drawCenter(ctx)
        drawKnob(ctx)
    }

    /// Echtes Textfeld statt gezeichnetem Text, damit "Auto"/"Off" genauso aussieht wie der Status unten (gleiche Vibrancy)
    private var centerWanted = false
    private lazy var centerText: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.font = .systemFont(ofSize: 11, weight: .medium); l.alignment = .center; l.isHidden = true
        addSubview(l); return l
    }()
    private func showCenterText(_ s: String, color: NSColor, at c: CGPoint) {
        centerWanted = true
        if centerText.stringValue != s { centerText.stringValue = s }
        if centerText.textColor != color { centerText.textColor = color }
        let f = NSRect(x: c.x - 40, y: c.y - 8, width: 80, height: 16)
        if centerText.frame != f { centerText.frame = f }
    }
    override func layout() { super.layout(); updateCenterText() }
    var suppressCenter = false { didSet { updateCenterText() } }
    var locked = false
    func updateCenterText() {
        centerWanted = false
        if suppressCenter { if !centerText.isHidden { centerText.isHidden = true }; return }
        switch state.mode {
        case .auto: showCenterText(state.mirror ? "Mirror" : "Auto", color: .secondaryLabelColor, at: center)
        case .off: showCenterText("Off", color: .tertiaryLabelColor, at: center)
        default: break
        }
        if centerText.isHidden == centerWanted { centerText.isHidden = !centerWanted }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if locked { return nil }
        let v = super.hitTest(point); return v === centerText ? self : v
    }

    private func drawCenter(_ ctx: CGContext) {
        let c = center, r = innerR - 8
        let disc = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        switch state.mode {
        case .color:
            let (h, s) = dragColor ?? (state.hue, state.sat)
            ctx.setFillColor(hsb(h, s).cgColor); ctx.fillEllipse(in: disc)
            if hoverCenter {
                let img = NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
                        .applying(.init(paletteColors: [NSColor.black.withAlphaComponent(0.5)])))
                if let img { img.draw(in: NSRect(x: c.x - img.size.width / 2, y: c.y - img.size.height / 2, width: img.size.width, height: img.size.height)) }
            }
        case .torch:
            ctx.setFillColor(toneColor(currentToneY).cgColor); ctx.fillEllipse(in: disc)
        case .auto:
            break
        case .off:
            break
        }
    }

    private func drawKnob(_ ctx: CGContext) {
        let (h, s) = dragColor ?? (state.hue, state.sat)
        let ac = CGFloat(h * 2 * .pi), rc = radius(forStrength: s)
        let pc = CGPoint(x: center.x + cos(ac) * rc, y: center.y + sin(ac) * rc)
        let tp = toneKnob
        let pt = CGPoint(x: center.x + tp.x, y: center.y + tp.y)
        let p = CGPoint(x: pc.x + (pt.x - pc.x) * white, y: pc.y + (pt.y - pc.y) * white)
        let fill = hsb(h, s).usingColorSpace(.sRGB)!.blended(withFraction: white, of: toneColor(currentToneY))!
        let kr: CGFloat = 10
        let rect = CGRect(x: p.x - kr, y: p.y - kr, width: kr * 2, height: kr * 2)
        ctx.saveGState()
        ctx.setAlpha(1 - 0.72 * dim)
        ctx.setFillColor(NSColor.white.cgColor); ctx.fillEllipse(in: rect)
        ctx.setFillColor(fill.cgColor); ctx.fillEllipse(in: rect.insetBy(dx: 2.5, dy: 2.5))
        // haarfeiner Rand, damit der Knopf auch auf Weiss sichtbar bleibt
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.14).cgColor); ctx.setLineWidth(0.5)
        ctx.strokeEllipse(in: rect.insetBy(dx: 0.25, dy: 0.25))
        ctx.restoreGState()
    }

    private func label(_ s: String, color: NSColor, at c: CGPoint) {
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: color]
        let t = NSAttributedString(string: s, attributes: a), sz = t.size()
        t.draw(at: NSPoint(x: c.x - sz.width / 2, y: c.y - sz.height / 2))
    }

    // MARK: Maus

    private func polar(_ e: NSEvent) -> (dist: CGFloat, ang: Double) {
        let p = convert(e.locationInWindow, from: nil)
        let dx = Double(p.x - center.x), dy = Double(p.y - center.y)
        return (CGFloat((dx * dx + dy * dy).squareRoot()), atan2(dy, dx))
    }

    override func mouseDown(with e: NSEvent) {
        guard state.isOn else { return }   // aus: Ring gesperrt
        let (d, _) = polar(e)
        if d < innerR - 2 {
            if state.mode == .color { onCenter?() }
            return
        }
        guard d <= outerR + 10 else { return }
        dragging = true
        toneDrag = state.mode == .torch
        drag(e)
    }
    override func mouseDragged(with e: NSEvent) { if dragging { drag(e) } }
    override func mouseUp(with e: NSEvent) {
        guard dragging else { return }
        dragging = false
        pendingSend?.cancel(); pendingSend = nil
        set(e); send()
        if let p = dragTone { lastTonePoint = p }
        dragColor = nil; dragTone = nil
        needsDisplay = true
    }

    private func set(_ e: NSEvent) {
        let (d, ang) = polar(e)
        if toneDrag { dragTone = clampToRing(CGPoint(x: cos(ang) * d, y: sin(ang) * d)) }
        else { dragColor = (Self.hue(ang), strength(forRadius: d)) }
    }
    private func send() {
        lastSent = ProcessInfo.processInfo.systemUptime
        if let p = dragTone { onTone?(toneY(p)) } else if let (h, s) = dragColor { onPick?(h, s) }
    }

    /// live waehlen, hoechstens ~30x pro Sekunde
    private func drag(_ e: NSEvent) {
        set(e)
        needsDisplay = true
        let now = ProcessInfo.processInfo.systemUptime, gap = 1.0 / 30
        pendingSend?.cancel(); pendingSend = nil
        if now - lastSent >= gap { send(); return }
        let w = DispatchWorkItem { [weak self] in self?.send() }
        pendingSend = w
        DispatchQueue.main.asyncAfter(deadline: .now() + gap - (now - lastSent), execute: w)
    }

    // Hover ueber der Mitte (Farbmodus): Zurueck-Pfeil und Hand-Zeiger
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) {
        hoverCenter = state.mode == .color && polar(e).dist < innerR - 2
        toolTip = hoverCenter ? "Back to automatic" : nil
        (hoverCenter ? NSCursor.pointingHand : NSCursor.arrow).set()
    }
    override func mouseExited(with e: NSEvent) { hoverCenter = false; NSCursor.arrow.set() }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

// MARK: - Vorschau (Test)

/// Rendert das Panel in mehreren Zustaenden als PNG (oben hell, unten dunkel)
func menuPanelPreview(path: String) {
    let orange: [RGB] = [(255, 110, 8), (120, 35, 0), (30, 8, 0), (6, 1, 0)]
    let purple: [RGB] = [(90, 10, 255), (150, 20, 230), (60, 5, 140), (110, 15, 255)]
    let lives: [([RGB], (left: String, right: String))] = [
        (Array(repeating: (255, 255, 255), count: 8), ("", "")),
        (orange + purple, ("Claude working", "Music")),
        (orange + purple, ("Claude working", "Music")),
        (Array(repeating: (0, 0, 0), count: 8), ("", "")),
    ]
    let now = Date()
    let samples: [(String, String, Double)] = [
        ("Claude working", "Music", 0), ("Claude done", "Music", 4), ("Claude working", "", 11), ("Battery 82%", "", 26),
        ("Siri", "", 41), ("Claude waiting", "ChatGPT working", 58), ("Music", "", 75), ("Claude working", "", 96),
        ("Resting", "", 130), ("Claude done", "", 170), ("ChatGPT working", "", 200)]
    statusHistory = samples.map { (date: now.addingTimeInterval(-$0.2 * 60), left: $0.0, right: $0.1) }
    let states: [LichtPanelState] = [
        .init(mode: .torch, hue: 0.62, sat: 0.85, torchY: 0.1, level: 1, overlay: false),
        .init(mode: .auto, hue: 0.07, sat: 1, torchY: 0, level: 0.55, overlay: true),
        .init(mode: .auto, hue: 0.07, sat: 1, torchY: 0, level: 0.55, overlay: true),
        .init(mode: .off, hue: 0.33, sat: 0.6, torchY: 0, level: 0.3, overlay: true),
    ]
    let gap: CGFloat = 20, scale: CGFloat = 2
    let probe = LichtPanelView()
    let w = probe.frame.width, h = probe.frame.height
    let total = NSSize(width: (w + gap) * CGFloat(states.count) + gap, height: (h + gap) * 2 + gap)
    let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(total.width * scale), pixelsHigh: Int(total.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    out.size = total
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
    NSColor(white: 0.5, alpha: 1).setFill(); NSRect(origin: .zero, size: total).fill()
    for (row, name) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
        let app = NSAppearance(named: name)!
        for (i, s) in states.enumerated() {
            let v = LichtPanelView()
            v.appearance = app
            v.state = s
            v.setLive(leds: lives[i].0, status: lives[i].1)
            v.bar.update(lives[i].0, t: 3 + Double(i), settle: true)
            v.ring.snap()
            if i == 2 { v.setHistory(open: true, animated: false) }
            let hi = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w * scale), pixelsHigh: Int(h * scale),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            hi.size = NSSize(width: w, height: h)
            v.cacheDisplay(in: v.bounds, to: hi)
            let frame = NSRect(x: gap + CGFloat(i) * (w + gap), y: total.height - CGFloat(row + 1) * (h + gap), width: w, height: h)
            app.performAsCurrentDrawingAppearance {   // Popover-Grund nachbilden
                let bg = NSBezierPath(roundedRect: frame, xRadius: 12, yRadius: 12)
                NSColor.windowBackgroundColor.setFill(); bg.fill()
                NSColor.separatorColor.setStroke(); bg.lineWidth = 0.5; bg.stroke()
            }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: frame, xRadius: 12, yRadius: 12).addClip()   // wie das Popover: runde Ecken
            hi.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
