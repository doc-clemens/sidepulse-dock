// SidePulse Dock – Menueleiste: kleiner Glas-Ring mit den 8 LEDs und ein Menue
// (Licht an/aus, Dock-Reflexion, Taschenlampe mit Weisston, Helligkeit und Farbkreis,
// SidePulse-Menueleiste ein-/ausblenden).
// Wird zusammen mit main.swift (als main.swift) gebaut, siehe install.sh.
import AppKit

/// true, solange das Menue das Licht selbst steuert (aus oder Taschenlampe): die Automatik pausiert
var manualOverride = false
/// App von Hand gestartet, aber keine SidePulse eingesteckt: nur Menueleiste, Panel ausgegraut
var noSidePulse = false
/// Mirror Mode: keine eigenen Farben/Animationen auf die SidePulse schreiben, nur spiegeln, was sie zeigt
/// (native SidePulse-Animationen oder fremde Programmierung) in Dock-Reflexion, Symbol und Panel
var mirrorMode = false
/// Music Light Show (Farbverlaeufe je Track, Akzente, Build-up, Strobo im Drop); aus = klassischer Equalizer
/// in Lila/Magenta/Rosa/Weiss (Rechtsklick-Menue)
var lightShowOn = true
/// was die Leiste in der Automatik gerade zeigt: links (oder ganze Leiste) und rechts (leer = ganze Leiste);
/// setzt die Hauptschleife in main.swift ~3x/s
var ledStatus: (left: String, right: String) = ("", "") {
    didSet {
        guard ledStatus != oldValue, !(ledStatus.left.isEmpty && ledStatus.right.isEmpty) else { return }
        if let f = statusHistory.first, f.left == ledStatus.left, f.right == ledStatus.right { return }
        statusHistory.insert((Date(), ledStatus.left, ledStatus.right), at: 0)
        if statusHistory.count > statusHistoryMax { statusHistory.removeLast(statusHistory.count - statusHistoryMax) }
        saveStatusHistory()
    }
}
let statusHistoryMax = 1000
private let statusHistoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.config/sidepulse-dock/history.json")
/// Verlauf der Statuszeilen, neueste zuerst (max. 1000), bleibt ueber Neustarts erhalten. right ist leer, wenn die Leiste nicht geteilt war.
var statusHistory: [(date: Date, left: String, right: String)] = {
    guard let d = try? Data(contentsOf: statusHistoryURL),
          let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
    return a.prefix(statusHistoryMax).compactMap { e in
        guard let t = e["t"] as? Double, let l = e["l"] as? String else { return nil }
        return (Date(timeIntervalSince1970: t), l, e["r"] as? String ?? "")
    }
}()
private func saveStatusHistory() {
    let a = statusHistory.map { ["t": $0.date.timeIntervalSince1970, "l": $0.left, "r": $0.right] as [String: Any] }
    guard let d = try? JSONSerialization.data(withJSONObject: a) else { return }
    try? FileManager.default.createDirectory(at: statusHistoryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? d.write(to: statusHistoryURL, options: .atomic)
}

// MARK: - Farben

/// LED-Werte sind linear, der Bildschirm hat sRGB-Gamma
func srgbEncode(_ v: Double) -> Double { v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055 }
func srgbDecode(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

/// Farbtemperatur (Kelvin) -> sRGB 0...1 (Naeherung nach Tanner Helland)
func kelvinRGB(_ k: Double) -> (Double, Double, Double) {
    let t = k / 100
    let r = t <= 66 ? 255 : 329.698727446 * pow(t - 60, -0.1332047592)
    let g = t <= 66 ? 99.4708025861 * log(t) - 161.1195681661 : 288.1221695283 * pow(t - 60, -0.0755148492)
    let b = t >= 66 ? 255 : (t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307)
    return (max(0, min(255, r)) / 255, max(0, min(255, g)) / 255, max(0, min(255, b)) / 255)
}

/// LED-Farbe -> Bildschirmfarbe (Farbton sRGB, Helligkeit fuers Auge gestaucht)
func displayColor(_ c: RGB) -> (r: Double, g: Double, b: Double, level: Double) {
    let mx = max(c.0, c.1, c.2)
    guard mx >= 1.5 else { return (0, 0, 0, 0) }
    let w = ledToScreen(c.0, c.1, c.2), wm = max(w.0, w.1, w.2, 0.0001)
    return (srgbEncode(w.0 / wm), srgbEncode(w.1 / wm), srgbEncode(w.2 / wm), pow(mx / 255, 0.55))
}

/// Kalibriertes LED-Weiss (aus menu.json, alle 2 s nachgelesen), fuer ledToScreen
var ledWhiteCache = MenuSettings.load().ledWhite, ledWhiteRead = 0.0
/// LED-Werte (linear) -> so, wie es am Geraet aussieht (linear, fuer den Bildschirm):
/// Blau leuchtet auf den LEDs schwaecher als Rot/Gruen. Das kalibrierte LED-Weiss soll am Bildschirm Weiss sein.
/// Die Korrektur greift nur bei weisslichen Farben voll (Anteil = kleinster/groesster Kanal),
/// satte Farben (Lila, Magenta ...) bleiben wie abgestimmt.
func ledToScreen(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
    let now = Date().timeIntervalSince1970
    if now - ledWhiteRead > 2 { ledWhiteRead = now; ledWhiteCache = MenuSettings.load().ledWhite }
    let mx = max(r, g, b), mn = min(r, g, b)
    guard mx > 0 else { return (0, 0, 0) }
    let wgt = pow(mn / mx, 0.4)
    let wb = ledWhiteCache
    let gr = pow(1 / max(0.05, wb.0), wgt), gg = pow(1 / max(0.05, wb.1), wgt), gb = pow(1 / max(0.05, wb.2), wgt)
    return (r * gr, g * gg, b * gb)
}

struct MenuSettings {
    /// Taschenlampe: warmweiss bis kaltweiss (ueber 6500 K wird es blaeulich, damit es auf der SidePulse wirklich kalt wirkt)
    static let kelvinRange = 1800.0...16000.0
    var kelvin = 6500.0, level = 1.0
    /// Position im Weisston-Ring: Winkel 0..1 (0 = oben = kalt, 0,5 = unten = warm, geschlossen und symmetrisch),
    /// Staerke 0..1 (innen 0 = neutrales Weiss, aussen 1 = ganz warm bzw. ganz kalt)
    var torchAngle = 0.0, torchStrength = 0.0
    /// Weisston wie in Apple Home: nur die Hoehe zaehlt, -1 unten = warm (Amber) ... 0 neutral ... +1 oben = kalt (blaeulich)
    var torchY = 0.0
    var mirror = false
    var lightShow = true
    /// Bildschirmfarben (sRGB) der drei Ankerpunkte, so wie Apple Home seinen Weisston-Kreis faerbt
    static let toneScreenWarm = (1.0, 0.66, 0.30), toneScreenCold = (0.68, 0.82, 1.0)
    /// LED-Werte (linear) der Ankerpunkte: kalt muss auf den LEDs deutlich blau sein, sonst wirkt es nur weiss
    static let toneLEDWarm = (1.0, 0.42, 0.08), toneLEDCold = (0.10, 0.19, 1.0)
    static func mix3(_ a: (Double, Double, Double), _ b: (Double, Double, Double), _ t: Double) -> (Double, Double, Double) {
        (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, a.2 + (b.2 - a.2) * t)
    }
    /// Bildschirmfarbe fuer die Hoehe y (-1...1)
    static func toneScreen(y: Double) -> (Double, Double, Double) {
        let t = abs(max(-1, min(1, y)))
        return mix3((1, 1, 1), y < 0 ? toneScreenWarm : toneScreenCold, t)
    }
    /// LED-Farbe (linear 0...1, hellster Kanal 1) fuer die Hoehe y; die Mitte ist das kalibrierte LED-Weiss
    func toneLED(y: Double) -> (Double, Double, Double) {
        let t = abs(max(-1, min(1, y))), wb = MenuSettings.load().ledWhite
        let c = MenuSettings.mix3(wb, y < 0 ? MenuSettings.toneLEDWarm : MenuSettings.toneLEDCold, t)
        let m = max(c.0, c.1, c.2, 0.0001)
        return (c.0 / m, c.1 / m, c.2 / m)
    }
    /// LED-Weissabgleich (linear, je Kanal): damit neutrales Weiss auf der SidePulse wirklich weiss ist.
    /// Rot und Gruen wirken auf den LEDs staerker als Blau; in menu.json als "led_white": [r, g, b] anpassbar
    var ledWhite = (0.36, 0.52, 1.0)   // am Geraet: #5981FF wirkt noch weiss, Blau ist dort schwach

    /// Farbtemperatur zu einer Ring-Position (in Mired gemischt, das entspricht dem Auge besser als Kelvin)
    static func toneKelvin(angle: Double, strength: Double) -> Double {
        let p = (1 + cos(2 * .pi * angle)) / 2                     // 1 oben (kalt) ... 0 unten (warm)
        let mWarm = 1e6 / kelvinRange.lowerBound, mCold = 1e6 / kelvinRange.upperBound, mNeutral = 1e6 / 6500
        // obere Haelfte kalt, untere warm, an den Seiten neutral: beide Haelften gleich gross
        let mEnd = p >= 0.5 ? mNeutral + (mCold - mNeutral) * (p - 0.5) * 2 : mNeutral + (mWarm - mNeutral) * (0.5 - p) * 2
        return 1e6 / (mNeutral + (mEnd - mNeutral) * max(0, min(1, strength)))
    }
    var hue: Double? = nil, sat = 1.0   // nil: Weiss mit Farbtemperatur
    static var path: String { home + "/.config/sidepulse-dock/menu.json" }
    static func load() -> MenuSettings {
        var s = MenuSettings()
        guard let d = FileManager.default.contents(atPath: path),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return s }
        if let v = o["kelvin"] as? Double { s.kelvin = max(kelvinRange.lowerBound, min(kelvinRange.upperBound, v)) }
        if let v = o["level"] as? Double { s.level = max(0.05, min(1, v)) }
        if let v = o["hue"] as? Double { s.hue = v }
        if let v = o["sat"] as? Double { s.sat = max(0, min(1, v)) }
        if let v = o["torch_angle"] as? Double { s.torchAngle = v }
        if let v = o["torch_strength"] as? Double { s.torchStrength = max(0, min(1, v)) }
        if let v = o["torch_y"] as? Double { s.torchY = max(-1, min(1, v)) }
        if let v = o["mirror"] as? Bool { s.mirror = v }
        if let v = o["light_show"] as? Bool { s.lightShow = v }
        if let v = o["led_white"] as? [Double], v.count == 3 { s.ledWhite = (v[0], v[1], v[2]) }
        return s
    }
    func save() {
        var o: [String: Any] = ["kelvin": kelvin, "level": level, "sat": sat, "torch_angle": torchAngle, "torch_strength": torchStrength, "torch_y": torchY, "mirror": mirror, "light_show": lightShow,
                                "led_white": [ledWhite.0, ledWhite.1, ledWhite.2]]
        if let h = hue { o["hue"] = h }
        try? FileManager.default.createDirectory(atPath: (MenuSettings.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: URL(fileURLWithPath: MenuSettings.path), options: .atomic)
        }
    }
    /// Bildschirmfarbe (sRGB 0...1) der Taschenlampe, ohne Helligkeit
    var screenColor: (Double, Double, Double) {
        if let h = hue {
            let c = NSColor(calibratedHue: CGFloat(h), saturation: CGFloat(sat), brightness: 1, alpha: 1).usingColorSpace(.sRGB)!
            return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        }
        return kelvinRGB(kelvin)
    }
    /// LED-Programm: Bildschirmfarbe nach linear (LED), dann Helligkeit
    func torchProgram(fade: String) -> String {
        if hue == nil {   // Weisston: direkt in LED-Werten (kalibriert), nicht ueber Kelvin
            let c = toneLED(y: torchY), k = 255 * level
            return "\(hex((c.0 * k, c.1 * k, c.2 * k))) \(fade)"
        }
        let s = screenColor
        // LED-Weissabgleich (frisch aus menu.json, damit er sich ohne Neustart feinjustieren laesst)
        let wb = MenuSettings.load().ledWhite
        let lin = (srgbDecode(s.0) * wb.0, srgbDecode(s.1) * wb.1, srgbDecode(s.2) * wb.2)
        let mx = max(lin.0, lin.1, lin.2, 0.0001), k = 255 * level / mx
        return "\(hex((lin.0 * k, lin.1 * k, lin.2 * k))) \(fade)"
    }
}

// MARK: - Menueleisten-Symbol

final class RingIcon {
    private var glow = [Double](repeating: 0, count: 8)   // geglaettete Anzeige je LED
    private var shown: [(Double, Double, Double)] = Array(repeating: (0, 0, 0), count: 8)
    private var levels = [Double](repeating: 0, count: 8)
    private var last = 0.0

    /// true, wenn sich etwas bewegt (dann weiter mit ~24 Bildern/s zeichnen)
    func update(_ leds: [RGB], t: Double) -> Bool {
        let dt = min(0.2, max(0.001, t - last)); last = t
        let k = 1 - exp(-dt / 0.08)   // weiche Uebergaenge (~80 ms)
        var moving = false
        for i in 0..<min(8, leds.count) {
            let d = displayColor(leds[i])
            let target = (d.r, d.g, d.b), lv = d.level
            if abs(lv - levels[i]) > 0.003 { moving = true }
            levels[i] += (lv - levels[i]) * k
            if lv > 0.01 {   // Farbton nur nachfuehren, solange die LED leuchtet (sonst verblasst sie in ihrer Farbe)
                shown[i] = (shown[i].0 + (target.0 - shown[i].0) * k, shown[i].1 + (target.1 - shown[i].1) * k,
                            shown[i].2 + (target.2 - shown[i].2) * k)
            }
        }
        return moving || (levels.max() ?? 0) > 0.02
    }
    var lit: Bool { (levels.max() ?? 0) > 0.02 }

    /// scale > 1: dasselbe Symbol vergroessert (Vorschaufenster), Ring dann mit hoeherer Aufloesung
    /// fertig gerastertes Bild (einmal pro Bild rechnen statt bei jedem Neuzeichnen der Ansicht)
    /// HDR: wie weit helle LEDs ueber normales Weiss hinaus leuchten duerfen (1 = kein HDR)
    /// Nur so viel, wie der Bildschirm gerade wirklich hergibt (sonst kippen satte Farben beim Abschneiden ins Weiss/Gelb);
    /// wird laufend aus maximumExtendedDynamicRangeColorComponentValue nachgefuehrt
    static var hdrGain = 1.0

    /// fertig gerastertes Bild (einmal pro Bild rechnen statt bei jedem Neuzeichnen der Ansicht),
    /// in erweitertem, linearem Farbraum mit Fliesskomma: Werte ueber 1 leuchten auf HDR-Displays heller als Weiss
    func image(t: Double, dimmed: Bool, scale: Double = 1) -> NSImage {
        let v = vectorImage(t: t, dimmed: dimmed, scale: scale)
        let px = Int(22 * scale * 2)   // Retina
        guard let cs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 16, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                    | CGBitmapInfo.byteOrder16Little.rawValue) else { return v }
        ctx.scaleBy(x: 2, y: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        v.draw(in: NSRect(origin: .zero, size: v.size))
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return v }
        return NSImage(cgImage: cg, size: v.size)
    }
    func vectorImage(t: Double, dimmed: Bool, scale: Double = 1) -> NSImage {
        let size = NSSize(width: 22 * scale, height: 22 * scale)   // 2,8 pt Rand fuer den Schein
        let lv = levels, cs = shown
        return NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))   // Schatten skalieren nicht mit, daher Unschaerfe * scale
            let c = CGPoint(x: 11, y: 11)
            let rBez = 8.2, rLens = 7.3, space = CGColorSpace(name: CGColorSpace.sRGB)!
            func col(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> CGColor {
                CGColor(colorSpace: space, components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])!
            }
            func grad(_ stops: [(Double, Double)], white: Double = 1) -> CGGradient {   // (Position, Deckkraft)
                let sp = white > 1 ? CGColorSpace(name: CGColorSpace.extendedSRGB)! : space   // > 1: HDR-Weiss
                return CGGradient(colorsSpace: sp, colors: stops.map { CGColor(colorSpace: sp, components: [CGFloat(white), CGFloat(white), CGFloat(white), CGFloat($0.1)])! } as CFArray,
                           locations: stops.map { CGFloat($0.0) })!
            }
            // knalliger: Saettigung deutlich anheben, hellster Kanal auf 1
            func punch(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
                let g = (c.0 + c.1 + c.2) / 3, k = 1.45
                var r = max(0, c.0 + (c.0 - g) * (k - 1)), gg = max(0, c.1 + (c.1 - g) * (k - 1)), b = max(0, c.2 + (c.2 - g) * (k - 1))
                let m = max(r, gg, b, 0.0001); r /= m; gg /= m; b /= m
                return (r, gg, b)
            }
            // Gesamtfarbe fuer Mitte und Schein
            var sum = (0.0, 0.0, 0.0), wsum = 0.0
            for i in 0..<8 { sum.0 += cs[i].0 * lv[i]; sum.1 += cs[i].1 * lv[i]; sum.2 += cs[i].2 * lv[i]; wsum += lv[i] }
            let avg = wsum > 0.001 ? punch((sum.0 / wsum, sum.1 / wsum, sum.2 / wsum)) : (0.5, 0.5, 0.5)
            // Farbe am Winkel: zwischen den LED-Mitten weich verlaufen (LED 0 oben, im Uhrzeigersinn)
            func sample(_ angle: Double) -> (Double, Double, Double, Double) {
                var f = (Double.pi / 2 - angle) / (Double.pi / 4)
                f = f.truncatingRemainder(dividingBy: 8); if f < 0 { f += 8 }
                let i0 = Int(f) % 8, i1 = (i0 + 1) % 8
                var u = f - Double(Int(f)); u = u * u * (3 - 2 * u)
                let a = cs[i0], b = cs[i1], la = lv[i0], lb = lv[i1]
                let l = la + (lb - la) * u
                // Farbton nach Helligkeit gewichtet mischen, damit eine dunkle LED die helle nicht vergraut
                let wa = la * (1 - u), wb = lb * u, w = max(0.0001, wa + wb)
                var p = punch(((a.0 * wa + b.0 * wb) / w, (a.1 * wa + b.1 * wb) / w, (a.2 * wa + b.2 * wb) / w))
                // beide Nachbarn aus: kein eigener Farbton (sonst schwarz), weich zur Gesamtfarbe der Linse
                let own = min(1, (wa + wb) / 0.08)
                p = (avg.0 + (p.0 - avg.0) * own, avg.1 + (p.1 - avg.1) * own, avg.2 + (p.2 - avg.2) * own)
                return (p.0, p.1, p.2, l)
            }
            let peak = lv.max() ?? 0, mean = wsum / 8
            let centerLevel = 0.6 * peak + 0.4 * mean, total = min(1, wsum / 3.0)
            let fade = dimmed ? 0.55 : 1.0
            let lensRect = CGRect(x: c.x - rLens, y: c.y - rLens, width: 2 * rLens, height: 2 * rLens)
            let lens = CGPath(ellipseIn: lensRect, transform: nil)

            // 1. Fassung: dunkles, gebuerstetes Metall mit Fase (oben Licht, unten Schatten)
            ctx.saveGState()
            ctx.addEllipse(in: CGRect(x: c.x - rBez, y: c.y - rBez, width: 2 * rBez, height: 2 * rBez)); ctx.clip()
            let metal = CGGradient(colorsSpace: space, colors: [col(0.62, 0.62, 0.64, 1), col(0.38, 0.38, 0.40, 1), col(0.26, 0.26, 0.28, 1), col(0.40, 0.40, 0.42, 1)] as CFArray,
                                   locations: [0, 0.45, 0.8, 1])!
            ctx.drawLinearGradient(metal, start: CGPoint(x: c.x, y: c.y + CGFloat(rBez)), end: CGPoint(x: c.x, y: c.y - CGFloat(rBez)), options: [])
            ctx.restoreGState()
            // innere Fase: umgekehrt, damit die Linse eingesetzt wirkt
            ctx.saveGState()
            let rFase = rLens + 0.35
            ctx.addEllipse(in: CGRect(x: c.x - rFase, y: c.y - rFase, width: 2 * rFase, height: 2 * rFase)); ctx.clip()
            let fase = CGGradient(colorsSpace: space, colors: [col(0.16, 0.16, 0.17, 1), col(0.48, 0.48, 0.50, 1)] as CFArray, locations: [0, 1])!
            ctx.drawLinearGradient(fase, start: CGPoint(x: c.x, y: c.y + CGFloat(rFase)), end: CGPoint(x: c.x, y: c.y - CGFloat(rFase)), options: [])
            ctx.restoreGState()

            // 2. Linse: dunkles Glas als Grund
            ctx.saveGState()
            ctx.addPath(lens); ctx.setFillColor(col(0.035, 0.035, 0.04, 1)); ctx.fillPath()
            ctx.restoreGState()

            // 3. Licht: fuellt die ganze Linse; aussen die einzelnen LEDs, nach innen zur Gesamtfarbe verlaufend
            if peak > 0.01 {
                ctx.saveGState()
                // Schein bleibt im Rand des Bildes (11 - rBez = 2,8 pt), dunkle Lampe = kleiner, schwacher Schein
                let glowR = 0.5 + 1.7 * peak
                ctx.setShadow(offset: .zero, blur: CGFloat(glowR * scale), color: col(avg.0, avg.1, avg.2, (0.25 + 0.65 * peak) * fade))
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                let px = max(4, min(16, Int(4 * scale))), d = Int((2 * rLens + 3).rounded(.up)) * px,   // genug Rand, sonst gerade Kanten links/rechts
                half = Double(d) / 2
                var buf = [Float16](repeating: 0, count: d * d * 4)
                let gain = RingIcon.hdrGain
                for y in 0..<d { for x in 0..<d {
                    let dx = (Double(x) + 0.5 - half) / Double(px), dy = (half - Double(y) - 0.5) / Double(px)
                    let r = sqrt(dx * dx + dy * dy)
                    let cov = max(0, min(1, rLens - r + 0.5))
                    guard cov > 0 else { continue }
                    var w = min(1, r / (rLens * 0.92)); w = w * w * (3 - 2 * w)   // 0 Mitte, 1 Rand
                    // Winkel weich verwischen, nach innen staerker: keine geraden Kanten zwischen hellen und dunklen LEDs
                    let ang = atan2(dy, dx), spread = 0.2 + 0.45 * (1 - w)
                    var m = (0.0, 0.0, 0.0, 0.0), mw = 0.0
                    for (k, kw) in [(-2.0, 1.0), (-1.0, 2.0), (0.0, 3.0), (1.0, 2.0), (2.0, 1.0)] {
                        let q = sample(ang + k * spread), qw = kw * (0.15 + q.3)
                        m.0 += q.0 * qw; m.1 += q.1 * qw; m.2 += q.2 * qw; m.3 += q.3 * kw; mw += qw
                    }
                    m.0 /= mw; m.1 /= mw; m.2 /= mw; m.3 /= 9
                    var cr = avg.0 + (m.0 - avg.0) * w, cg = avg.1 + (m.1 - avg.1) * w, cb = avg.2 + (m.2 - avg.2) * w
                    // einzelne dunkle LEDs zwischen leuchtenden: kein schwarzer Fleck, die Linse bleibt durchgehend hell
                    let lvl = max(centerLevel + (m.3 - centerLevel) * w, 0.8 * centerLevel)
                    guard lvl > 0.004 else { continue }
                    // Linse wirkt gewoelbt: zur Mitte minimal heller, ganz am Rand etwas dunkler
                    let dome = 1.06 - 0.2 * pow(r / rLens, 3)
                    // Farbe bleibt satt: dunkel = tiefer im selben Farbton (nicht durchsichtig/grau), hell = HDR ueber Weiss
                    let value = (0.42 + 0.58 * min(1, lvl)) * dome
                    let wl = max(0, lvl * dome - 0.92) * 2.5   // nur ganz oben ein weisser Kern
                    cr += (1 - cr) * wl; cg += (1 - cg) * wl; cb += (1 - cb) * wl
                    var h = max(0, min(1, (lvl - 0.55) / 0.45)); h = h * h * (3 - 2 * h)
                    let boost = 1 + (gain - 1) * h
                    let a = fade * cov * min(1, lvl / 0.03)
                    let i = (y * d + x) * 4
                    buf[i] = Float16(srgbDecode(min(1, cr * value)) * boost * a)
                    buf[i + 1] = Float16(srgbDecode(min(1, cg * value)) * boost * a)
                    buf[i + 2] = Float16(srgbDecode(min(1, cb * value)) * boost * a)
                    buf[i + 3] = Float16(a)
                } }
                let img = buf.withUnsafeMutableBytes { raw in
                    CGContext(data: raw.baseAddress, width: d, height: d, bitsPerComponent: 16, bytesPerRow: d * 8,
                              space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                | CGBitmapInfo.byteOrder16Little.rawValue)?.makeImage()
                }
                let side = CGFloat(d) / CGFloat(px)
                if let li = img { ctx.interpolationQuality = .high; ctx.draw(li, in: CGRect(x: c.x - side / 2, y: c.y - side / 2, width: side, height: side)) }
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            }

            ctx.saveGState()
            ctx.addPath(lens); ctx.clip()
            // 5. Glanz: weiche Spiegelung oben links, ganz feine Aufhellung der oberen Haelfte, Gegenlicht unten
            ctx.drawLinearGradient(grad([(0, 0.12), (0.55, 0.03), (1, 0)]), start: CGPoint(x: c.x, y: c.y + CGFloat(rLens)),
                                   end: CGPoint(x: c.x, y: c.y - 1), options: [])
            ctx.saveGState()
            ctx.translateBy(x: c.x - 2.6, y: c.y + 3.5); ctx.rotate(by: 0.5); ctx.scaleBy(x: 1, y: 0.58)
            // Glanzpunkt minimal ueber Weiss: haelt HDR fuer das Symbol angefordert, abgeschnitten sieht er einfach weiss aus
            ctx.drawRadialGradient(grad([(0, 0.72), (0.3, 0.42), (0.65, 0.12), (1, 0)], white: 1.25), startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: 3.4, options: [])
            ctx.restoreGState()
            let bp = CGPoint(x: c.x + 1.2, y: c.y - rLens + 1.0)
            ctx.drawRadialGradient(grad([(0, 0.04 + 0.12 * min(1, peak * 2)), (1, 0)]), startCenter: bp, startRadius: 0, endCenter: bp, endRadius: 3.0, options: [])
            ctx.restoreGState()
            // 6. Kante: hauchduenne Lichtkante an der Linse
            ctx.setLineWidth(0.35)
            ctx.setStrokeColor(col(1, 1, 1, 0.10))
            ctx.addEllipse(in: lensRect.insetBy(dx: 0.15, dy: 0.15)); ctx.strokePath()
            return true
        }
    }
}

// MARK: - Farbkreis fuer die Taschenlampe

final class ColorDiscView: NSView {
    var onPick: ((Double, Double) -> Void)?
    var selection: (hue: Double, sat: Double)? { didSet { needsDisplay = true } }
    private var cache: CGImage?

    override var isFlipped: Bool { false }
    private var disc: CGRect { let d = min(bounds.width, bounds.height) - 12; return CGRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d) }

    private func render(_ d: Int) -> CGImage? {
        var px = [UInt32](repeating: 0, count: d * d)
        let r = Double(d) / 2
        for y in 0..<d { for x in 0..<d {
            let dx = (Double(x) + 0.5 - r) / r, dy = (r - Double(y) - 0.5) / r
            let dist = sqrt(dx * dx + dy * dy)
            guard dist <= 1.0 else { continue }
            var h = atan2(dy, dx) / (2 * .pi); if h < 0 { h += 1 }
            let c = NSColor(calibratedHue: CGFloat(h), saturation: CGFloat(dist), brightness: 1, alpha: 1).usingColorSpace(.sRGB)!
            let a = min(1, (1 - dist) * Double(d) / 2 + 0.5)
            let A = UInt32(a * 255)
            px[y * d + x] = UInt32(Double(c.redComponent) * Double(A)) | UInt32(Double(c.greenComponent) * Double(A)) << 8
                | UInt32(Double(c.blueComponent) * Double(A)) << 16 | A << 24
        } }
        return px.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: d, height: d, bitsPerComponent: 8, bytesPerRow: d * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = disc
        if cache == nil { cache = render(Int(r.width * 2)) }
        if let img = cache { ctx.draw(img, in: r) }
        ctx.setStrokeColor(NSColor.separatorColor.cgColor); ctx.setLineWidth(1)
        ctx.strokeEllipse(in: r.insetBy(dx: 0.5, dy: 0.5))
        if let s = selection {
            let ang = s.hue * 2 * .pi, rr = Double(r.width) / 2 * s.sat
            let p = CGPoint(x: r.midX + CGFloat(cos(ang) * rr), y: r.midY + CGFloat(sin(ang) * rr))
            let k = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
            ctx.setShadow(offset: .zero, blur: 2, color: NSColor.black.withAlphaComponent(0.6).cgColor)
            ctx.setStrokeColor(NSColor.white.cgColor); ctx.setLineWidth(2); ctx.strokeEllipse(in: k)
        }
    }
    private func pick(_ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil), r = disc
        let dx = Double(p.x - r.midX) / Double(r.width / 2), dy = Double(p.y - r.midY) / Double(r.width / 2)
        var h = atan2(dy, dx) / (2 * .pi); if h < 0 { h += 1 }
        let s = min(1, sqrt(dx * dx + dy * dy))
        selection = (h, s); onPick?(h, s)
    }
    override func mouseDown(with e: NSEvent) { pick(e) }
    override func mouseDragged(with e: NSEvent) { pick(e) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Menuezeile mit Beschriftung und Schieberegler
func sliderRow(_ title: String, min lo: Double, max hi: Double, value: Double, left: String, right: String,
               target: AnyObject, action: Selector) -> (NSView, NSSlider) {
    let v = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 46))
    let label = NSTextField(labelWithString: title)
    label.font = .menuFont(ofSize: 13); label.frame = NSRect(x: 22, y: 26, width: 200, height: 17)
    let s = NSSlider(value: value, minValue: lo, maxValue: hi, target: target, action: action)
    s.isContinuous = true; s.controlSize = .small; s.frame = NSRect(x: 40, y: 4, width: 158, height: 20)
    let l = NSTextField(labelWithString: left), r = NSTextField(labelWithString: right)
    for x in [l, r] { x.font = .systemFont(ofSize: 10); x.textColor = .secondaryLabelColor }
    l.alignment = .right; l.frame = NSRect(x: 0, y: 7, width: 37, height: 14)
    r.frame = NSRect(x: 202, y: 7, width: 38, height: 14)
    for x in [label, s, l, r] { v.addSubview(x) }
    return (v, s)
}

// MARK: - Menue

final class MenuBarController: NSObject {
    static let shared = MenuBarController()
    /// auto: Automatik (Claude-Zustaende usw.), off: alles aus, torch: weisses Licht, color: Licht in der Farbe vom Farbring
    enum Mode { case auto, off, torch, color }
    private(set) var mode = Mode.auto
    /// wird nach jeder Aenderung aufgerufen (Panel aktualisieren)
    var onChange: (() -> Void)?
    private(set) var item: NSStatusItem!
    private let hdrView = PassThroughImageView()
    private let icon = RingIcon()
    private var settings = MenuSettings.load()
    private var panel: MenuPanel!
    private var lastFrame = 0.0, lastHold = 0.0, staticDrawn = false, lastHeadroom = 0.0
    private let dev = Device()
    private let queue = DispatchQueue(label: "sidepulse-dock.menu")
    private let lock = NSLock()
    private var pending: (String, Double)?, busy = false

    // MARK: Zustand fuers Panel
    var isOn: Bool { mode != .off }
    /// zuletzt gewaehlte Farbe vom Farbring (bleibt gespeichert, auch wenn gerade Automatik oder Taschenlampe laeuft)
    var colorHue: Double { settings.hue ?? 0.07 }
    var colorSat: Double { settings.sat }
    /// Helligkeit 0.05...1: fuer Taschenlampe/Farblicht direkt, in der Automatik die SidePulse-Helligkeit
    var level: Double { mode == .auto || mode == .off ? sidePulseBrightness() : settings.level }
    var overlayOn: Bool { OverlaySettings.load().enabled }
    var sidePulseBarOn: Bool { sidePulseBarLoaded() }

    func start() {
        mirrorMode = settings.mirror
        lightShowOn = settings.lightShow
        applyMirrorProfile(mirrorMode)
        item = NSStatusBar.system.statusItem(withLength: 26)
        item.autosaveName = "SidePulseDockRing"   // Position merken (mit cmd ziehen)
        if let b = item.button {
            b.imagePosition = .imageOnly
            b.toolTip = "SidePulse Dock"
            b.target = self; b.action = #selector(clicked(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        if let b = item.button {
            hdrView.frame = b.bounds; hdrView.autoresizingMask = [.width, .height]
            hdrView.imageScaling = .scaleNone; hdrView.preferredImageDynamicRange = .high
            b.addSubview(hdrView)
        }
        panel = MenuPanel(controller: self)
        redraw(force: true)
        let t = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in self?.redraw() }
        RunLoop.main.add(t, forMode: .common)
        // Halten erneuern: der Daemon gibt das Licht sonst nach einer Stunde zurueck an die Automatik
        let h = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, self.mode != .auto, Date().timeIntervalSince1970 - self.lastHold > 600 else { return }
            self.apply(fade: "1s cosine")
        }
        RunLoop.main.add(h, forMode: .common)
        DistributedNotificationCenter.default().addObserver(forName: iconWindowNote, object: nil, queue: .main) { [weak self] _ in self?.showPreview() }
        log("Menueleiste aktiv")
    }

    // Linksklick: Panel; Rechtsklick (oder ctrl): kleines Menue mit den selteneren Punkten
    @objc private func clicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true { showExtrasMenu() }
        else { panel.toggle(from: sender) }
    }
    @objc private func simulatorItem() { HueSimWindow.show() }
    private func showExtrasMenu() {
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector, on: Bool? = nil) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self
            if let on { i.state = on ? .on : .off }
            m.addItem(i)
        }
        add(demoTitle, #selector(demoItem))
        demoMenuItem = m.items.last
        add("Music Light Show", #selector(toggleLightShow), on: lightShowOn)
        add("Keynote Timer", #selector(toggleKeynote), on: KeynoteSettings.load().enabled)
        add("SidePulse Icon in Menu Bar", #selector(toggleSidePulseBar), on: sidePulseBarOn)
        add("Open Simulator", #selector(simulatorItem))
        m.addItem(.separator())
        add("Quit SidePulse Dock", #selector(quitItem))
        // Countdown laeuft auch bei offenem Menue weiter
        let tick = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let mi = self.demoMenuItem else { return }
            if mi.title != self.demoTitle { mi.title = self.demoTitle }
        }
        RunLoop.main.add(tick, forMode: .common)
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
        tick.invalidate(); demoMenuItem = nil
    }

    // MARK: Demo (Rundgang durch alle Anzeigen; der Dienst pausiert solange, siehe demoNote)
    private var demoProc: Process?, demoEnd = Date.distantPast
    private weak var demoMenuItem: NSMenuItem?
    private static let demoSeconds = 135.0   // Dauer von `demo all` (~117 s Stationen + Pausen)
    private var demoTitle: String {
        guard demoProc != nil else { return "Run Demo" }
        return "Running Demo (\(max(1, Int(demoEnd.timeIntervalSinceNow.rounded(.up)))))"
    }
    @objc private func demoItem() {
        if let p = demoProc { p.terminate(); return }   // nochmal klicken: Demo abbrechen
        guard let exe = Bundle.main.executablePath ?? CommandLine.arguments.first else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["demo", "all"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.demoProc = nil; log("Menue: Demo beendet") } }
        do { try p.run(); demoProc = p; demoEnd = Date().addingTimeInterval(Self.demoSeconds); log("Menue: Demo gestartet") }
        catch { log("Menue: Demo konnte nicht starten: \(error)") }
    }

    // Symbol: ~24 Bilder/s solange etwas leuchtet, sonst einmal dunkel zeichnen und ruhen
    private func redraw(force: Bool = false) {
        let t = Date().timeIntervalSince1970
        let moving = icon.update(LedMirror.shared.current, t: t)
        if !moving && !force {
            if staticDrawn && !preview.visible { return }
            staticDrawn = true
        } else { staticDrawn = false }
        if t - lastHeadroom > 1 {
            lastHeadroom = t
            let room = Double(item.button?.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
            let g = max(1, min(2.6, room * 0.95))
            if abs(g - RingIcon.hdrGain) > 0.05 { log("Symbol: HDR-Spielraum \(String(format: "%.2f", room))"); RingIcon.hdrGain = g }
        }
        lastFrame = t
        hdrView.image = icon.image(t: t, dimmed: mode == .off)
        preview.update(icon, t: t, dimmed: mode == .off)
    }
    private let preview = IconPreviewWindow()
    @objc func showPreview() { preview.show(); redraw(force: true) }

    // MARK: Aktionen (vom Panel)
    func setOn(_ on: Bool) { setMode(on ? .auto : .off) }
    /// Taschenlampe an: weiss; aus: zurueck zur Automatik
    func setTorch(_ on: Bool) { setMode(on ? .torch : .auto) }
    /// Farbe vom Farbring: Licht in dieser Farbe
    func pickColor(hue: Double, sat: Double) {
        settings.hue = hue; settings.sat = max(0, min(1, sat)); settings.save()
        if mode != .color { setMode(.color, fade: "250ms cosine") } else { apply(fade: "120ms linear"); changed() }
    }
    func backToAuto() { setMode(.auto) }
    /// Farbtemperatur der Taschenlampe (MenuSettings.kelvinRange); schaltet die Taschenlampe ein
    var torchKelvin: Double { settings.kelvin }
    /// Weisston-Ring: Position (Winkel 0..1 ab oben im Uhrzeigersinn, Staerke 0 innen .. 1 aussen)
    var torchAngle: Double { settings.torchAngle }
    var torchStrength: Double { settings.torchStrength }
    /// Bildschirmfarbe (sRGB 0..1) fuer eine Ring-Position, zum Zeichnen des Rings
    static func toneColor(angle: Double, strength: Double) -> (Double, Double, Double) {
        kelvinRGB(MenuSettings.toneKelvin(angle: angle, strength: strength))
    }
    /// Weisston wie in Apple Home: y -1 (unten, warm) ... +1 (oben, kalt); schaltet die Taschenlampe ein
    var torchY: Double { settings.torchY }
    static func toneColor(y: Double) -> (Double, Double, Double) { MenuSettings.toneScreen(y: y) }
    func setTorchY(_ y: Double) {
        settings.torchY = max(-1, min(1, y)); settings.save()
        if mode != .torch { setMode(.torch, fade: "250ms cosine") } else { apply(fade: "120ms linear"); changed() }
    }
    func setTorchTone(angle: Double, strength: Double) {
        settings.torchAngle = angle; settings.torchStrength = max(0, min(1, strength))
        settings.kelvin = MenuSettings.toneKelvin(angle: angle, strength: strength)
        settings.save()
        if mode != .torch { setMode(.torch, fade: "250ms cosine") } else { apply(fade: "120ms linear"); changed() }
    }
    func setTorchKelvin(_ k: Double) {
        settings.kelvin = max(MenuSettings.kelvinRange.lowerBound, min(MenuSettings.kelvinRange.upperBound, k)); settings.save()
        if mode != .torch { setMode(.torch, fade: "250ms cosine") } else { apply(fade: "120ms linear"); changed() }
    }
    func setLevel(_ v: Double) {
        let v = max(0.05, min(1, v))
        switch mode {
        case .torch, .color: settings.level = v; settings.save(); apply(fade: "120ms linear")
        case .auto, .off: setSidePulseBrightness(v)
        }
    }
    var isMirror: Bool { mirrorMode }
    /// Mirror Mode an/aus: betrifft nur die Automatik (spiegelt dann fremde/native Programmierung);
    /// Taschenlampe und Farbring ueberschreiben die LEDs weiterhin
    func setMirror(_ on: Bool) {
        settings.mirror = on; settings.save()
        mirrorMode = on
        applyMirrorProfile(on)
        log("Mirror Mode \(on ? "an" : "aus")")
        changed()
    }
    /// Mirror Mode ohne fremde Programmierung: Ist in SidePulse noch unser Profil aktiv, wird es abgewaehlt
    /// (SidePulse nimmt dann seine nativen Standard-Animationen). Beim Ausschalten kommt unser Profil zurueck,
    /// aber nur, wenn inzwischen niemand eine andere Auswahl getroffen hat.
    private func applyMirrorProfile(_ on: Bool) {
        let path = settingsPath()
        guard let d = FileManager.default.contents(atPath: path),
              var o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let ours = ((o["agent_animation_profiles"] as? [String: Any])?["profile:sidepulse-dock"] as? [String: Any])?["animations"] as? [String: String]
        else { return }
        let current = o["agent_animations"] as? [String: Any]
        let currentStyles = (current ?? [:]).compactMapValues { ($0 as? [String: Any])?["style"] as? String }
        if on {
            guard current != nil, currentStyles == ours else { return }   // fremde Auswahl: nicht anfassen
            o.removeValue(forKey: "agent_animations")
            log("Mirror Mode: SidePulse-Profil auf native Standard-Animationen")
        } else {
            guard current == nil || currentStyles.isEmpty else { return }
            var active: [String: Any] = [:]
            for (mode, id) in ours { active[mode] = ["style": id, "custom_program": ""] }
            o["agent_animations"] = active
            log("Mirror Mode aus: Profil \"SidePulse Dock\" wieder aktiv")
        }
        if let out = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
    func setOverlay(_ on: Bool) {
        var o = OverlaySettings.load(); o.enabled = on; o.save()
        DistributedNotificationCenter.default().postNotificationName(overlayNote, object: nil, userInfo: nil, deliverImmediately: true)
        changed()
    }
    @objc private func toggleOverlayItem() { setOverlay(!overlayOn) }
    @objc private func quitItem() { quit() }
    private func changed() { onChange?() }

    // MARK: Licht
    private func setMode(_ m: Mode, fade: String? = nil) {
        let was = mode
        mode = m
        manualOverride = m != .auto
        switch m {
        case .auto:
            if was != .auto { send("off 300ms", hold: 0) }   // Daemon und Automatik uebernehmen sofort wieder
            log("Menue: Automatik")
        case .off: apply(fade: fade ?? "600ms cosine"); log("Menue: Licht aus")
        case .torch: apply(fade: fade ?? "500ms cosine"); log("Menue: Taschenlampe")
        case .color: apply(fade: fade ?? "500ms cosine"); log("Menue: Farblicht")
        }
        redraw(force: true); changed()
    }
    private func apply(fade: String) {
        lastHold = Date().timeIntervalSince1970
        switch mode {
        case .auto: break
        case .off: send("off \(fade)", hold: 3600)
        case .torch: var s = settings; s.hue = nil; send(s.torchProgram(fade: fade), hold: 3600)
        case .color: send(settings.torchProgram(fade: fade), hold: 3600)
        }
    }
    /// direkt an den Daemon (volle Helligkeit, ohne die SidePulse-Helligkeitsregel), im Hintergrund; nur der neueste Befehl zaehlt
    private func send(_ program: String, hold: Double) {
        LedMirror.shared.wrote(program)
        lock.lock(); pending = (program, hold); let go = !busy; busy = true; lock.unlock()
        guard go else { return }
        queue.async { [weak self] in
            while let self {
                self.lock.lock()
                guard let (p, h) = self.pending else { self.busy = false; self.lock.unlock(); return }
                self.pending = nil; self.lock.unlock()
                if self.dev.targets.isEmpty { self.dev.refresh() }
                if self.dev.targets.isEmpty {
                    for v in ((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []) where v.hasPrefix("SidePulse") {
                        try? (p + "\n").write(toFile: "/Volumes/\(v)/LEDS.LED", atomically: false, encoding: .utf8)
                    }
                }
                for t in self.dev.targets {
                    do { _ = try daemonRequest(["type": "write_led", "program": p, "target": t.target, "hold_seconds": h], timeout: 2) }
                    catch { log("Menue: Schreiben fehlgeschlagen: \(error)"); self.dev.targets = [] }
                }
            }
        }
    }

    // MARK: SidePulse-Helligkeit (Einstellung "brightness" je Geraet, 0-255) fuer die Automatik
    private func sidePulseBrightness() -> Double {
        if dev.targets.isEmpty { dev.refresh() }
        guard let id = dev.targets.first?.id else { return 1 }
        return Double(brightness(for: id)) / 255
    }
    private var brightnessWrite: DispatchWorkItem?
    private func setSidePulseBrightness(_ v: Double) {
        brightnessWrite?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, let id = self.dev.targets.first?.id,
                  let d = FileManager.default.contents(atPath: settingsPath()),
                  var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  var devs = o["devices"] as? [[String: Any]] else { return }
            for i in devs.indices where (devs[i]["id"] as? String) == id { devs[i]["brightness"] = Int((v * 255).rounded()) }
            o["devices"] = devs
            if let out = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: URL(fileURLWithPath: settingsPath()), options: .atomic)
            }
        }
        brightnessWrite = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    // MARK: offizielle SidePulse-Menueleiste (nur Oberflaeche; der SidePulse-Dienst laeuft immer weiter)
    private let barLabel = "io.sidepulse.agentstatus"
    private var barPlist: String { home + "/Library/LaunchAgents/\(barLabel).plist" }
    @discardableResult
    private func launchctl(_ args: [String]) -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl"); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }
    private func sidePulseBarLoaded() -> Bool { launchctl(["print", "gui/\(getuid())/\(barLabel)"]) == 0 }
    @objc private func toggleLightShow() {
        lightShowOn.toggle()
        var st = MenuSettings.load(); st.lightShow = lightShowOn; st.save()
        log("Music Light Show \(lightShowOn ? "an" : "aus (klassischer Equalizer)")")
    }
    @objc private func toggleKeynote() {
        var k = KeynoteSettings.load(); k.enabled.toggle(); k.save()
        log("Keynote-Timer \(k.enabled ? "an" : "aus")")
    }
    @objc private func toggleSidePulseBar() {
        let domain = "gui/\(getuid())"
        if sidePulseBarLoaded() {
            launchctl(["bootout", "\(domain)/\(barLabel)"]); launchctl(["disable", "\(domain)/\(barLabel)"])
            log("SidePulse-Menueleiste ausgeblendet (Dienst laeuft weiter)")
        } else {
            launchctl(["enable", "\(domain)/\(barLabel)"]); launchctl(["bootstrap", domain, barPlist])
            log("SidePulse-Menueleiste eingeblendet")
        }
    }

    func quit() {
        demoProc?.terminate()
        if mode != .auto {
            manualOverride = false
            for t in dev.targets { _ = try? daemonRequest(["type": "write_led", "program": "off 300ms", "target": t.target, "hold_seconds": 0], timeout: 1) }
        }
        HueManager.shared.shutdown()
        restoreSleepPolicy()
        log("ueber das Menue beendet")
        exit(0)
    }
}

/// Test: Symbol in mehreren Zustaenden nebeneinander, 8x vergroessert, auf dunklem und hellem Grund
func menuIconPreview(path: String) {
    let states: [[RGB]] = [
        Array(repeating: (0, 0, 0), count: 8),
        [(255, 120, 10), (90, 25, 0), (20, 5, 0), (0, 0, 0), (0, 0, 0), (0, 0, 0), (20, 5, 0), (90, 25, 0)],
        Array(repeating: (3, 30, 8), count: 8),
        [(3, 40, 10), (3, 40, 10), (3, 40, 10), (0, 0, 0), (3, 40, 10), (3, 40, 10), (3, 40, 10), (3, 40, 10)],
        [(70, 6, 255), (200, 0, 160), (255, 40, 120), (255, 160, 200), (255, 255, 255), (255, 160, 200), (200, 0, 160), (70, 6, 255)],
        Array(repeating: (255, 200, 140), count: 8),
        [(255, 0, 0), (255, 120, 0), (255, 255, 0), (0, 255, 0), (0, 200, 255), (0, 0, 255), (120, 0, 255), (255, 0, 200)],
    ]
    let scale = 8.0, cell = 22.0 * scale
    let img = NSImage(size: NSSize(width: cell * Double(states.count), height: cell * 2))
    img.lockFocus()
    NSColor(white: 0.16, alpha: 1).setFill(); NSRect(x: 0, y: cell, width: cell * Double(states.count), height: cell).fill()
    NSColor(white: 0.92, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: cell * Double(states.count), height: cell).fill()
    for (i, s) in states.enumerated() {
        let ic = RingIcon()
        for k in 0..<40 { _ = ic.update(s, t: Double(k) * 0.05) }
        let im = ic.image(t: 1.3, dimmed: false)
        for row in 0..<2 { im.draw(in: NSRect(x: Double(i) * cell, y: Double(row) * cell, width: cell, height: cell)) }
    }
    img.unlockFocus()
    if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
    }
}


/// Bildansicht, die Klicks an den Menueleisten-Knopf durchreicht
final class PassThroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Vorschaufenster: das Symbol live und gross, auf dunklem und hellem Grund und in Originalgroesse

let iconWindowNote = Notification.Name("io.github.doc-clemens.sidepulse-dock.icon-window")

final class IconPreviewWindow: NSObject, NSWindowDelegate {
    private var win: NSPanel?
    private var bigDark: NSImageView!, bigLight: NSImageView!, small: [NSImageView] = []
    private var lastLight = 0.0, lastBig = 0.0
    var visible: Bool { win?.isVisible ?? false }

    func show() {
        if win == nil { build() }
        NSApp.activate(ignoringOtherApps: true)
        win?.makeKeyAndOrderFront(nil)
    }
    private func build() {
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 430),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        w.title = "SidePulse Dock – Live Icon"
        w.isFloatingPanel = true; w.level = .floating; w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false; w.delegate = self
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let v = NSView(frame: w.contentRect(forFrameRect: w.frame)); v.autoresizingMask = [.width, .height]
        func pane(_ x: CGFloat, _ gray: CGFloat) -> NSView {
            let p = NSView(frame: NSRect(x: x, y: 0, width: 360, height: 430)); p.wantsLayer = true
            p.layer?.backgroundColor = NSColor(white: gray, alpha: 1).cgColor
            p.autoresizingMask = [.height, .width, x == 0 ? .maxXMargin : .minXMargin]
            v.addSubview(p); return p
        }
        let dark = pane(0, 0.13), light = pane(360, 0.92)
        func big(_ p: NSView) -> NSImageView {
            let iv = NSImageView(frame: NSRect(x: 20, y: 90, width: 320, height: 320))
            iv.imageScaling = .scaleProportionallyUpOrDown; iv.autoresizingMask = [.width, .height]
            iv.preferredImageDynamicRange = .high
            p.addSubview(iv); return iv
        }
        bigDark = big(dark); bigLight = big(light)
        for p in [dark, light] {
            for (i, sc) in [1.0, 2.0, 4.0].enumerated() {   // Originalgroesse, 2x, 4x
                let sz = 22 * sc
                let iv = NSImageView(frame: NSRect(x: 30 + CGFloat(i) * 110, y: 45 - CGFloat(sz) / 2, width: CGFloat(sz), height: CGFloat(sz)))
                iv.imageScaling = .scaleNone; iv.autoresizingMask = [.maxYMargin]
                iv.preferredImageDynamicRange = .high
                p.addSubview(iv); small.append(iv)
            }
        }
        w.contentView = v
        w.center()
        win = w
    }
    func update(_ icon: RingIcon, t: Double, dimmed: Bool) {
        guard let w = win, w.isVisible, t - lastBig >= 1.0 / 20 else { return }
        lastBig = t
        let big = icon.image(t: t, dimmed: dimmed, scale: 16)
        bigDark.image = big; bigLight.image = big
        // kleine Varianten nur ~8x/s, das reicht fuers Auge und spart Rechenzeit
        if t - lastLight > 0.12 {
            lastLight = t
            let imgs = [1.0, 2.0, 4.0].map { icon.image(t: t, dimmed: dimmed, scale: $0) }
            for (i, iv) in small.enumerated() { iv.image = imgs[i % 3] }
        }
    }
}
