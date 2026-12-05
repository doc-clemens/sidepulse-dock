// SidePulse Dock – Hue-Ansicht im Panel: koppeln (mit Animation), Entertainment-Bereich anlegen (wird gezeigt),
// dann Lampen ankreuzen und Helligkeit. Ersetzt beim Oeffnen alles unter der Kopfzeile (MenuPanel.swift),
// Steuerung in Hue.swift. Der Typ jeder Lampe (normale Lampe, Gradient-Strip, Wall Washer) wird automatisch erkannt.
import AppKit

final class HueView: NSView {
    static let height: CGFloat = 340
    override var isFlipped: Bool { true }
    private let hue = HueManager.shared
    private let w: CGFloat, p: CGFloat = 16
    /// meldet jede Aenderung (das Panel faerbt damit den Hue-Knopf)
    var onHueChange: (() -> Void)?

    // Einrichtung
    private let art = HueBridgeArt(frame: NSRect(x: 0, y: 0, width: 140, height: 120))
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let action = NSButton(title: "", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)

    // gekoppelt
    private let errorIcon = NSImageView(), errorText = NSTextField(labelWithString: "")
    private let showLabel = NSTextField(labelWithString: "Music Light Show")
    private let showSwitch = NSSwitch()
    private let list = NSScrollView(), listBox = HueBox()
    private let rows = HueFlipped()
    private let sunMin = NSImageView(), sunMax = NSImageView()
    private let bright = NSSlider(value: 0.8, minValue: 0.1, maxValue: 1, target: nil, action: nil)
    private let bridgeLabel = NSTextField(labelWithString: "")
    private let unpair = NSButton()

    private var pairUI: [NSView] { [art, title, detail, action, cancel] }
    private var pairedUI: [NSView] { [errorIcon, errorText, showLabel, showSwitch, listBox, sunMin, bright, sunMax, bridgeLabel, unpair] }
    private var lampSig = ""
    private var errorShown = false

    /// Einrichtungsschritte nach dem Koppeln: kurz "Connected", dann (falls angelegt) der Entertainment-Bereich
    private enum Stage { case none, connected }
    private var stage = Stage.none, stageUntil = Date.distantPast
    private var wasPairing = false, pairedAt = Date.distantPast

    override init(frame: NSRect) {
        w = frame.width
        super.init(frame: frame)
        // --- Einrichtung (mittig)
        art.frame.origin = NSPoint(x: (w - art.frame.width) / 2, y: 30)
        title.font = .systemFont(ofSize: 15, weight: .semibold); title.alignment = .center
        title.frame = NSRect(x: p, y: art.frame.maxY + 16, width: w - 2 * p, height: 20)
        detail.font = .systemFont(ofSize: 12); detail.textColor = .secondaryLabelColor; detail.alignment = .center
        detail.frame = NSRect(x: p, y: title.frame.maxY + 6, width: w - 2 * p, height: 64)
        for b in [action, cancel] {
            b.bezelStyle = .rounded; b.controlSize = .large; b.font = .systemFont(ofSize: 13, weight: .medium)
            b.frame = NSRect(x: (w - 140) / 2, y: detail.frame.maxY + 10, width: 140, height: 32)
        }
        action.keyEquivalent = "\r"
        action.target = self; action.action = #selector(actionClicked)
        cancel.target = self; cancel.action = #selector(cancelClicked)

        // --- Fehler ganz oben (nur wenn noetig)
        errorIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Problem")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        errorIcon.contentTintColor = .systemOrange
        errorText.font = .systemFont(ofSize: 12, weight: .medium); errorText.textColor = .systemOrange
        errorText.lineBreakMode = .byTruncatingTail

        // --- Kopf
        showLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        showSwitch.target = self; showSwitch.action = #selector(showToggled)

        // --- Liste
        list.drawsBackground = false; list.hasVerticalScroller = true; list.autohidesScrollers = true; list.scrollerStyle = .overlay
        list.documentView = rows
        // Liste in einem abgesetzten Feld
        listBox.addSubview(list)

        // --- Helligkeit, Entkoppeln
        sunMin.image = NSImage(systemSymbolName: "sun.min", accessibilityDescription: "dimmer")?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        sunMax.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "brighter")?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        for s in [sunMin, sunMax] { s.imageScaling = .scaleNone; s.contentTintColor = .secondaryLabelColor }
        bright.isContinuous = true
        bright.target = self; bright.action = #selector(brightSlid)
        bright.toolTip = "Brightness of the Hue lights during the show"
        // Bridge-Zeile ueber der Liste: Name, rechts ein graues x zum Entkoppeln
        bridgeLabel.font = .systemFont(ofSize: 12, weight: .medium); bridgeLabel.textColor = .secondaryLabelColor
        bridgeLabel.lineBreakMode = .byTruncatingTail
        unpair.isBordered = false; unpair.title = ""
        unpair.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Unpair")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        unpair.contentTintColor = .secondaryLabelColor
        unpair.toolTip = "Unpair this Hue Bridge"
        unpair.target = self; unpair.action = #selector(unpairClicked)

        for v in pairUI + pairedUI { addSubview(v) }
        hue.onChange = { [weak self] in self?.refresh() }
        layoutPaired(error: false)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Anordnung der gekoppelten Ansicht; mit Fehler rueckt alles eine Zeile nach unten
    private func layoutPaired(error: Bool) {
        var y: CGFloat = 4
        if error {
            errorIcon.frame = NSRect(x: p, y: y, width: 18, height: 18)
            errorText.frame = NSRect(x: p + 24, y: y + 1, width: w - 2 * p - 24, height: 16)
            y += 28
        }
        showLabel.frame = NSRect(x: p + 2, y: y + 3, width: 180, height: 19)
        showSwitch.controlSize = .regular; showSwitch.sizeToFit()
        showSwitch.frame.origin = NSPoint(x: w - p - showSwitch.frame.width, y: y)
        y += 38
        bridgeLabel.frame = NSRect(x: p + 2, y: y + 1, width: w - 2 * p - 30, height: 16)
        unpair.frame = NSRect(x: w - p - 22, y: y - 2, width: 22, height: 22)
        y += 26
        let sliderY = frame.height - 4 - 24
        sunMin.frame = NSRect(x: p, y: sliderY, width: 20, height: 20)
        sunMax.frame = NSRect(x: w - p - 20, y: sliderY, width: 20, height: 20)
        bright.frame = NSRect(x: sunMin.frame.maxX + 8, y: sliderY, width: sunMax.frame.minX - sunMin.frame.maxX - 16, height: 20)
        listBox.frame = NSRect(x: p, y: y, width: w - 2 * p, height: sliderY - 14 - y)
        list.frame = listBox.bounds.insetBy(dx: 0, dy: 1)
        lampSig = ""
    }

    /// beim Oeffnen: Lampen frisch laden
    func opened() {
        if hue.settings.paired { hue.loadLamps { [weak self] in self?.hue.prepareArea() } }
        refresh()
        art.running = true
    }
    func closed() { art.running = false }

    private func showSetup(_ mode: HueBridgeArt.Mode, _ t: String, _ d: String, button: String? = nil, cancelable: Bool = false) {
        art.mode = mode; title.stringValue = t; detail.stringValue = d
        action.isHidden = button == nil; if let button { action.title = button }
        cancel.isHidden = !cancelable
    }

    func refresh() {
        defer { onHueChange?() }
        let now = Date()
        if case .waitingForButton = hue.phase { wasPairing = true }
        // nach dem Koppeln: Einrichtungsschritte zeigen
        if hue.phase == .paired && wasPairing && stage == .none {
            wasPairing = false; stage = .connected; stageUntil = now.addingTimeInterval(1.4); pairedAt = now
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.45) { [weak self] in self?.refresh() }
        }
        if stage == .connected && now >= stageUntil { stage = .none }

        let setup = hue.phase != .paired || stage != .none
        for v in pairUI { v.isHidden = !setup }
        for v in pairedUI { v.isHidden = setup }
        switch (hue.phase, stage) {
        case (.paired, .connected):
            showSetup(.success, "Connected", "Your Hue Bridge is paired with SidePulse Dock.")
        case (.idle, _):
            showSetup(.idle, "Philips Hue", "Let your Hue lights join the music light show. Connect your Hue Bridge to start.", button: "Connect")
        case (.searching, _):
            showSetup(.searching, "Looking for your bridge…", "Your Mac and the Hue Bridge need to be on the same network.", cancelable: true)
        case (.noBridge, _):
            showSetup(.idle, "No bridge found", "Check that the Hue Bridge is powered on and on the same network as this Mac.", button: "Try Again")
        case (.waitingForButton(let s), _):
            showSetup(.pressButton, "Press the bridge button", "The round button in the middle of your Hue Bridge. Waiting \(s) s…", cancelable: true)
        case (.failed(let m), _):
            showSetup(.idle, "Could not connect", m, button: "Try Again")
        case (.paired, .none):
            refreshPaired()
        }
    }

    private func refreshPaired() {
        let s = hue.settings
        showSwitch.state = s.enabled ? .on : .off
        if NSEvent.pressedMouseButtons == 0 { bright.doubleValue = s.maxBrightness }
        bright.isEnabled = s.enabled
        bridgeLabel.stringValue = hue.bridgeName
        // Fehler ganz oben
        let msg = s.enabled ? hue.statusText : ""
        let hasMsg = !msg.isEmpty
        if hasMsg != errorShown { errorShown = hasMsg; layoutPaired(error: hasMsg) }
        errorText.stringValue = msg; errorText.toolTip = msg
        errorIcon.isHidden = !hasMsg; errorText.isHidden = !hasMsg
        rebuildRows()
    }

    private func rebuildRows() {
        let s = hue.settings
        let sig = hue.lamps.map { "\($0.id)\(s.lamps[$0.id]?.on == true)" }.joined() + "\(s.enabled)\(hue.loadingLamps)\(list.frame.height)"
        guard sig != lampSig else { return }
        lampSig = sig
        rows.subviews.forEach { $0.removeFromSuperview() }
        let lw = list.frame.width, rowH: CGFloat = 42
        if hue.lamps.isEmpty {
            let l = NSTextField(labelWithString: hue.loadingLamps ? "Loading lights…" : "No color lights found")
            l.font = .systemFont(ofSize: 12); l.textColor = .tertiaryLabelColor; l.alignment = .center
            l.frame = NSRect(x: 0, y: 16, width: lw, height: 16); rows.addSubview(l)
        }
        for (i, lamp) in hue.lamps.enumerated() {
            let on = s.lamps[lamp.id]?.on == true
            let y = 4 + CGFloat(i) * rowH
            if i > 0 {
                let sep = NSBox(frame: NSRect(x: 38, y: y, width: lw - 50, height: 1)); sep.boxType = .separator
                rows.addSubview(sep)
            }
            let check = HueRowCheck(checkboxWithTitle: "", target: self, action: #selector(lampToggled(_:)))
            check.lampID = lamp.id; check.state = on ? .on : .off
            check.isEnabled = s.enabled
            check.frame = NSRect(x: 12, y: y + 11, width: 22, height: 20)
            rows.addSubview(check)
            let textW = lw - 40 - 12
            let name = NSTextField(labelWithString: lamp.name)
            name.font = .systemFont(ofSize: 13, weight: .medium); name.lineBreakMode = .byTruncatingTail
            name.textColor = on ? .labelColor : .secondaryLabelColor
            name.frame = NSRect(x: 40, y: y + 5, width: textW, height: 17)
            rows.addSubview(name)
            let room = NSTextField(labelWithString: lamp.room)
            room.font = .systemFont(ofSize: 11); room.textColor = .tertiaryLabelColor; room.lineBreakMode = .byTruncatingTail
            room.frame = NSRect(x: 40, y: y + 23, width: textW, height: 14)
            rows.addSubview(room)
            let hit = LichtClickArea()   // Name antippen: Lampe blinkt kurz
            hit.frame = NSRect(x: 40, y: y, width: textW, height: rowH)
            hit.toolTip = "Click to make this light blink"
            hit.onClick = { [weak self] in self?.hue.identify(lamp.id) }
            rows.addSubview(hit)
        }
        let h = max(list.contentSize.height, CGFloat(hue.lamps.count) * rowH + 8)
        rows.frame = NSRect(x: 0, y: 0, width: lw, height: h)
    }

    @objc private func actionClicked() { hue.beginPairing() }
    @objc private func cancelClicked() { hue.cancelPairing() }
    @objc private func showToggled() { hue.setEnabled(showSwitch.state == .on) }
    @objc private func brightSlid() { hue.setMaxBrightness(bright.doubleValue) }
    @objc private func lampToggled(_ c: HueRowCheck) { hue.setLamp(c.lampID, on: c.state == .on) }
    @objc private func unpairClicked() {
        let a = NSAlert()
        a.messageText = "Unpair the Hue Bridge?"
        a.informativeText = "SidePulse Dock forgets the bridge and removes its entertainment area “SidePulse Dock”. Your other areas stay as they are."
        a.addButton(withTitle: "Unpair"); a.addButton(withTitle: "Cancel")
        a.buttons.first?.hasDestructiveAction = true
        a.alertStyle = .warning
        if a.runModal() == .alertFirstButtonReturn { lampSig = ""; stage = .none; hue.forget() }
    }
}

final class HueFlipped: NSView { override var isFlipped: Bool { true } }

/// abgesetztes Feld mit runden Ecken (Hintergrund der Lampenliste)
final class HueBox: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
    }
}
final class HueRowCheck: NSButton { var lampID = "" }

// MARK: - Animierte Bridge

/// Hue Bridge von oben (abgerundetes Quadrat, runder Knopf in der Mitte).
/// idle: sanftes Leuchten · searching: kreisender Bogen · pressButton: Knopf pulsiert, Wellen · success: gruener Haken
final class HueBridgeArt: NSView {
    enum Mode { case idle, searching, pressButton, success }
    var mode: Mode = .idle { didSet { if mode != oldValue { modeStart = CACurrentMediaTime(); needsDisplay = true } } }
    var running = false { didSet { running ? startTimer() : stopTimer() } }
    private var timer: Timer?
    private var modeStart = CACurrentMediaTime()

    override var isFlipped: Bool { false }
    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.needsDisplay = true }
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    private func stopTimer() { timer?.invalidate(); timer = nil }
    override func viewDidMoveToWindow() { if window == nil { stopTimer() } else if running { startTimer() } }

    override func draw(_ dirtyRect: NSRect) {
        let t = CACurrentMediaTime(), el = t - modeStart
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let side: CGFloat = 76
        let box = NSRect(x: c.x - side / 2, y: c.y - side / 2, width: side, height: side)
        // Hue-Farbschein hinter der Bridge (wandert langsam durch die Farben)
        if mode != .success {
            for i in 0..<3 {
                let a = t * 0.5 + Double(i) * 2.1
                let col = NSColor(calibratedHue: CGFloat((t * 0.04 + Double(i) * 0.33).truncatingRemainder(dividingBy: 1)), saturation: 0.75, brightness: 1, alpha: 0.22)
                let o = CGPoint(x: c.x + CGFloat(cos(a)) * 14, y: c.y + CGFloat(sin(a)) * 10)
                let g = NSGradient(colors: [col, col.withAlphaComponent(0)])
                g?.draw(fromCenter: o, radius: 0, toCenter: o, radius: 62, options: [])
            }
        }
        // Wellen beim Knopfdruck
        if mode == .pressButton {
            for i in 0..<3 {
                let ph = ((t * 0.7) + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                let r = 14 + CGFloat(ph) * 44
                let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
                NSColor.controlAccentColor.withAlphaComponent(CGFloat(0.55 * (1 - ph))).setStroke()
                ring.lineWidth = 1.5; ring.stroke()
            }
        }
        // Gehaeuse
        let body = NSBezierPath(roundedRect: box, xRadius: 18, yRadius: 18)
        NSColor.windowBackgroundColor.blended(withFraction: 0.08, of: .white)?.setFill(); body.fill()
        NSColor.labelColor.withAlphaComponent(0.18).setStroke(); body.lineWidth = 1; body.stroke()
        // drei LEDs oben
        for i in 0..<3 {
            let on = mode == .success || (mode == .searching && Int(t * 3) % 3 == i) || (mode != .searching && i == 0)
            let led = NSBezierPath(ovalIn: NSRect(x: box.minX + 18 + CGFloat(i) * 9, y: box.maxY - 14, width: 4, height: 4))
            (on ? (mode == .success ? NSColor.systemGreen : NSColor.systemBlue) : NSColor.labelColor.withAlphaComponent(0.15)).setFill(); led.fill()
        }
        // Knopf
        var br: CGFloat = 15
        if mode == .pressButton { br += CGFloat(sin(t * 5) + 1) * 1.4 }
        let button = NSBezierPath(ovalIn: NSRect(x: c.x - br, y: c.y - br, width: 2 * br, height: 2 * br))
        let fill: NSColor = mode == .pressButton ? .controlAccentColor : mode == .success ? .systemGreen : NSColor.labelColor.withAlphaComponent(0.1)
        fill.setFill(); button.fill()
        NSColor.labelColor.withAlphaComponent(0.2).setStroke(); button.lineWidth = 1; button.stroke()
        // Suche: kreisender Bogen
        if mode == .searching {
            let arc = NSBezierPath()
            let a0 = CGFloat(t * 300).truncatingRemainder(dividingBy: 360)
            arc.appendArc(withCenter: c, radius: side / 2 + 10, startAngle: a0, endAngle: a0 + 80)
            arc.lineWidth = 2.5; arc.lineCapStyle = .round
            NSColor.controlAccentColor.setStroke(); arc.stroke()
        }
        // Haken
        if mode == .success {
            let p = CGFloat(min(1, el / 0.35))
            let a = CGPoint(x: c.x - 7, y: c.y), b = CGPoint(x: c.x - 2, y: c.y - 5), e = CGPoint(x: c.x + 8, y: c.y + 6)
            let path = NSBezierPath(); path.move(to: a)
            let l1: CGFloat = 0.35
            if p < l1 { path.line(to: CGPoint(x: a.x + (b.x - a.x) * p / l1, y: a.y + (b.y - a.y) * p / l1)) }
            else { path.line(to: b); let q = (p - l1) / (1 - l1); path.line(to: CGPoint(x: b.x + (e.x - b.x) * q, y: b.y + (e.y - b.y) * q)) }
            path.lineWidth = 2.6; path.lineCapStyle = .round; path.lineJoinStyle = .round
            NSColor.white.setStroke(); path.stroke()
        }
    }
}
