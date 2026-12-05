// SidePulse Dock – Simulator: zeigt in Echtzeit die 8 LEDs der SidePulse (wie die Dock-Reflexion) und,
// wenn die Music Light Show mit Hue laeuft, was der Stream an Light Strip, Wall Washer und Lampen schickt.
// Oeffnen: Rechtsklick-Menue "Open Simulator" oder `sidepulse-dock hue-sim`.
import AppKit

final class HueSimView: NSView {
    private var timer: Timer?
    var stable = false   // Vergleichsfenster: alte Huellkurven
    override var isFlipped: Bool { true }
    override func viewDidMoveToWindow() {
        timer?.invalidate(); timer = nil
        guard window != nil else { return }
        fitWindow()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.fitWindow(); self?.needsDisplay = true }
        RunLoop.main.add(t, forMode: .common); timer = t
    }

    /// Welche Abschnitte gezeigt werden: Hue nur mit Music Light Show und gekoppelter Bridge, je nach vorhandenen Lampen
    private var kinds: Set<HueLampKind> {
        let h = HueManager.shared
        guard h.settings.enabled, h.settings.paired, lightShowOn else { return [] }
        return h.activeKinds
    }
    private static let labelH: CGFloat = 22, gap: CGFloat = 18, pad: CGFloat = 16
    private static let ledH: CGFloat = 30, stripH: CGFloat = 46, washH: CGFloat = 36, lightH: CGFloat = 46
    private func contentHeight(_ k: Set<HueLampKind>) -> CGFloat {
        var y = Self.pad + Self.labelH + Self.ledH
        if k.contains(.strip) { y += Self.gap + Self.labelH + Self.stripH }
        if k.contains(.washer) { y += Self.gap + Self.labelH + Self.washH * 3 + 12 }
        if k.contains(.light) { y += Self.gap + Self.labelH + Self.lightH }
        return y + Self.pad + 4
    }
    private var shownKinds: Set<HueLampKind>?
    private func fitWindow() {
        let k = kinds
        guard k != shownKinds, let w = window else { return }
        shownKinds = k
        var f = w.frame
        let newH = w.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 10, height: contentHeight(k))).height
        f.origin.y += f.height - newH; f.size.height = newH
        w.setFrame(f, display: true)
    }

    private func fill(_ r: NSRect, _ c: NSColor?) {
        (c ?? NSColor(white: 0.14, alpha: 1)).setFill(); NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10).fill()
    }
    /// Hue-RGB (0...255, wie gestreamt) als Bildschirmfarbe
    private func hueColor(_ c: RGB) -> NSColor { NSColor(srgbRed: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: 1) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.06, alpha: 1).setFill(); bounds.fill()
        let h = HueManager.shared, t = Date(), k = shownKinds ?? kinds
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]
        let live = h.streaming && t.timeIntervalSince(h.liveAt) < 1
        let x0: CGFloat = 20, w = bounds.width - 40
        var y = Self.pad
        func title(_ s: String) { (s as NSString).draw(at: NSPoint(x: x0, y: y), withAttributes: label); y += Self.labelH }
        // SidePulse: die 8 LEDs, wie die Dock-Reflexion sie zeigt
        title("SidePulse")
        let leds = stable ? (live ? Equalizer.ringOf.map { h.liveRingStable[$0] } : []) : LedMirror.shared.current
        let lw = w / 8
        for i in 0..<8 {
            var col: NSColor? = nil
            if i < leds.count { let d = displayColor(leds[i]); col = NSColor(srgbRed: d.r * d.level, green: d.g * d.level, blue: d.b * d.level, alpha: 1) }
            fill(NSRect(x: x0 + CGFloat(i) * lw + 2, y: y, width: lw - 4, height: Self.ledH), col)
        }
        y += Self.ledH
        let pv = stable ? h.previewStable : h.preview
        if k.contains(.strip) {   // 3 Zonen: links, Mitte, rechts
            y += Self.gap; title("Light Strip")
            let strip = live ? pv[.strip] ?? [] : []
            let tw = w / 3
            for i in 0..<3 { fill(NSRect(x: x0 + CGFloat(i) * tw + 3, y: y, width: tw - 6, height: Self.stripH), strip.count == 3 ? hueColor(strip[i]) : nil) }
            y += Self.stripH
        }
        if k.contains(.washer) {   // 3 Elemente uebereinander; preview: unten zuerst
            y += Self.gap; title("Wall Washer")
            let wash = live ? pv[.washer] ?? [] : []
            for i in 0..<3 { fill(NSRect(x: x0, y: y + CGFloat(i) * (Self.washH + 6), width: w, height: Self.washH), wash.count == 3 ? hueColor(wash[2 - i]) : nil) }
            y += Self.washH * 3 + 12
        }
        if k.contains(.light) {
            y += Self.gap; title("Lights")
            fill(NSRect(x: x0, y: y, width: w, height: Self.lightH), live ? pv[.light]?.first.map(hueColor) : nil)
            y += Self.lightH
        }
    }
}

final class HueSimWindow {
    static var shared: NSWindow?, stableWin: NSWindow?
    static func show(stable: Bool = false) {
        if let w = stable ? stableWin : shared { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 120), styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.title = stable ? "Simulator (alt)" : "Simulator"; w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: .darkAqua)
        let v = HueSimView(frame: w.contentLayoutRect); v.stable = stable; v.autoresizingMask = [.width, .height]
        w.contentView = v
        w.center(); w.level = .floating
        if stable, let o = shared { w.setFrameTopLeftPoint(NSPoint(x: o.frame.maxX + 12, y: o.frame.maxY)) }
        if stable { stableWin = w } else { shared = w }
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
}
