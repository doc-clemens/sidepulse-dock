// SidePulse Dock – Keynote-Timer: liest den Countdown der Moderatoransicht (oder des Probelaufs) ueber die
// Bedienungshilfen aus und zeigt die Restzeit als Balken ueber alle 8 LEDs: gruen, gelb, bei 0 rot pulsierend.
// Keynote hat dafuer keine Schnittstelle (kein AppleScript, keine Kurzbefehle); der Countdown steht aber als
// Text (HH:MM:SS) im Fenster, daneben die Uhrzeit. Die eingestellte Gesamtzeit ist der hoechste gesehene Wert.
// Nach Ablauf zaehlt Keynote wieder hoch (ohne Minus) und faerbt den Text rot.
import AppKit
import ApplicationServices
import Foundation

let keynoteBundles = ["com.apple.Keynote", "com.apple.iWork.Keynote"]
let keynoteTimerID = "KNMacPresenterDisplayTimerElementIdentifier"

// MARK: Einstellungen (~/.config/sidepulse-dock/keynote.json)

struct KeynoteSettings {
    var enabled = true
    /// Gelb ab: Anteil der Gesamtzeit (0.2 = 20 %) oder, wenn gesetzt, feste Sekunden vor Ende
    var yellowFraction = 0.2
    var yellowSeconds: Double? = nil
    static var path: String { home + "/.config/sidepulse-dock/keynote.json" }
    static func load() -> KeynoteSettings {
        var s = KeynoteSettings()
        if let d = FileManager.default.contents(atPath: path),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let v = o["enabled"] as? Bool { s.enabled = v }
            if let v = o["yellow"] as? String, let p = parseYellow(v) { s.yellowFraction = p.0 ?? s.yellowFraction; s.yellowSeconds = p.1 }
        }
        if let v = env["SIDEPULSE_DOCK_KEYNOTE_YELLOW"], let p = parseYellow(v) { s.yellowFraction = p.0 ?? s.yellowFraction; s.yellowSeconds = p.1 }
        return s
    }
    var yellowText: String {
        if let s = yellowSeconds { return s.truncatingRemainder(dividingBy: 60) == 0 ? "\(Int(s / 60))m" : "\(Int(s))s" }
        return "\(Int((yellowFraction * 100).rounded()))%"
    }
    func save() {
        let o: [String: Any] = ["enabled": enabled, "yellow": yellowText]
        try? FileManager.default.createDirectory(atPath: (KeynoteSettings.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: URL(fileURLWithPath: KeynoteSettings.path), options: .atomic)
        }
    }
    /// "20%" -> (0.2, nil); "1m" / "90s" / "1:30" -> (nil, Sekunden)
    static func parseYellow(_ raw: String) -> (Double?, Double?)? {
        let v = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if v.hasSuffix("%"), let p = Double(v.dropLast()), p > 0, p < 100 { return (p / 100, nil) }
        if v.hasSuffix("m"), let m = Double(v.dropLast()), m > 0 { return (nil, m * 60) }
        if v.hasSuffix("s"), let s = Double(v.dropLast()), s > 0 { return (nil, s) }
        if let t = parseClock(v), t > 0 { return (nil, Double(t)) }
        return nil
    }
}

/// "00:04:46" / "4:46" -> Sekunden
func parseClock(_ s: String) -> Int? {
    let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ":")
    guard parts.count == 2 || parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
    let n = parts.compactMap { Int($0) }
    guard n.count == parts.count, n.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
    return n.reduce(0) { $0 * 60 + $1 }
}
func clockText(_ secs: Int) -> String { String(format: "%02d:%02d:%02d", secs / 3600, secs / 60 % 60, secs % 60) }

// MARK: Auslesen

struct KeynoteReading {
    var seconds: Int
    var text: String
    /// Textfarbe von Keynote (RGB 0...1), falls lesbar
    var color: (Double, Double, Double)?
    var viaIdentifier: Bool
    var window: String
}

enum KeynoteTone: String { case green, yellow, red, neutral }
func keynoteTone(_ c: (Double, Double, Double)?) -> KeynoteTone? {
    guard let (r, g, b) = c else { return nil }
    if r > 0.5 && g < 0.35 && b < 0.35 { return .red }
    if r > 0.6 && g > 0.45 && b < 0.3 && g < r * 1.05 { return .yellow }
    if g > 0.45 && r < 0.5 && b < 0.5 { return .green }
    return .neutral
}

enum KeynoteReader {
    private static func attr(_ e: AXUIElement, _ n: String) -> AnyObject? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil
    }
    static func running() -> NSRunningApplication? {
        keynoteBundles.lazy.compactMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }.first
    }
    private static func textColor(_ e: AXUIElement, length: Int) -> (Double, Double, Double)? {
        var r = CFRange(location: 0, length: length)
        guard length > 0, let rv = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(e, "AXAttributedStringForRange" as CFString, rv, &out) == .success,
              let s = out as? NSAttributedString, s.length > 0 else { return nil }
        guard let c = s.attribute(NSAttributedString.Key("AXForegroundColor"), at: 0, effectiveRange: nil) else { return nil }
        let cg = c as! CGColor
        guard let rgb = cg.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
              let comps = rgb.components, comps.count >= 3 else { return nil }
        return (Double(comps[0]), Double(comps[1]), Double(comps[2]))
    }
    /// Sekunden seit Mitternacht (fuer den Vergleich mit der Uhr neben dem Countdown)
    private static func nowOfDay() -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
        return (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
    }
    /// Alle Zeit-Texte der Wiedergabefenster; Fenster der Bearbeitung (AXStandardWindow) nur mit `includeStandard`,
    /// dort ohne die Folien-Ansicht (Scrollbereiche), damit Zeiten auf Folien nicht mitzaehlen.
    static func candidates(includeStandard: Bool = false, log logLine: ((String) -> Void)? = nil) -> [KeynoteReading] {
        guard let app = running() else { return [] }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        let wins = (attr(ax, "AXWindows") as? [AXUIElement]) ?? []
        var out: [KeynoteReading] = []
        let clock = nowOfDay()
        for w in wins {
            let sub = (attr(w, "AXSubrole") as? String) ?? ""
            let title = (attr(w, "AXTitle") as? String) ?? ""
            let standard = sub == "AXStandardWindow"
            logLine?("Fenster '\(title)' (\(sub))")
            if standard && !includeStandard { continue }
            func walk(_ e: AXUIElement, _ depth: Int) {
                if depth > 12 { return }
                let role = (attr(e, "AXRole") as? String) ?? ""
                if standard && (role == "AXScrollArea" || role == "AXLayoutArea") { return }
                if role == "AXStaticText", let v = attr(e, "AXValue") as? String, let secs = parseClock(v) {
                    let id = (attr(e, "AXIdentifier") as? String) ?? ""
                    let isTimer = id == keynoteTimerID
                    // Uhrzeit neben dem Countdown (HH:MM:SS, +-1 min) ueberspringen
                    var isClock = false
                    if !isTimer {
                        let d = abs(secs - clock), d12 = abs(secs - clock % (12 * 3600))
                        isClock = min(d, 86400 - d) <= 60 || min(d12, 43200 - d12) <= 60
                    }
                    let col = textColor(e, length: (v as NSString).length)
                    logLine?("  '\(v)' id=\(id.isEmpty ? "-" : id) Farbe=\(col.map { String(format: "%.2f %.2f %.2f", $0.0, $0.1, $0.2) } ?? "?")\(isClock ? " (Uhrzeit)" : "")")
                    if !isClock { out.append(KeynoteReading(seconds: secs, text: v, color: col, viaIdentifier: isTimer, window: title)) }
                }
                for c in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { walk(c, depth + 1) }
            }
            walk(w, 0)
        }
        return out
    }
    /// Laeuft eine Praesentation oder ein Probelauf? (Wiedergabefenster haben keinen normalen Fenstertyp)
    static func presenting() -> Bool {
        guard let app = running() else { return false }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        return ((attr(ax, "AXWindows") as? [AXUIElement]) ?? []).contains { (attr($0, "AXSubrole") as? String) == "AXUnknown" }
    }
    /// bester Kandidat: Element mit Timer-Kennung, sonst der erste Zeit-Text, der nicht die Uhrzeit ist
    static func read(includeStandard: Bool = false) -> KeynoteReading? {
        let c = candidates(includeStandard: includeStandard)
        return c.first { $0.viaIdentifier } ?? c.first
    }
}

// MARK: Countdown verfolgen

/// Was die Leiste zeigen soll
struct KeynoteDisplay: Equatable {
    enum Phase: String { case green, yellow, over }
    var phase: Phase
    /// Restanteil 0...1 (bei over 0)
    var fraction: Double
    var remaining: Int
    var total: Int
}

final class KeynoteTracker {
    private(set) var total = 0, last: Int? = nil, counting = false, overtime = false
    private(set) var tone: KeynoteTone? = nil
    func reset() { total = 0; last = nil; counting = false; overtime = false; tone = nil }
    /// neuer Wert aus Keynote; red = Keynote faerbt rot (abgelaufen)
    func feed(_ secs: Int, color: (Double, Double, Double)?) {
        tone = keynoteTone(color)
        if let l = last {
            if secs < l && !overtime { counting = true }
            // nach Ablauf zaehlt Keynote wieder hoch, ohne Minuszeichen
            if counting && !overtime && l <= 1 && secs > l { overtime = true }
            // Timer zurueckgesetzt (wieder hoeher, nicht rot): neuer Durchlauf
            if overtime && tone != .red && secs > l + 5 && color != nil { overtime = false; counting = false; total = 0 }
        }
        if tone == .red { overtime = true }
        if !overtime { total = max(total, secs) }
        last = secs
    }
    /// nil: (noch) kein Countdown erkannt (z. B. Timer zaehlt nur die Dauer hoch)
    func display(_ s: KeynoteSettings) -> KeynoteDisplay? {
        guard let v = last else { return nil }
        if overtime { return KeynoteDisplay(phase: .over, fraction: 0, remaining: 0, total: total) }
        guard counting, total > 0 else { return nil }
        let frac = max(0, min(1, Double(v) / Double(total)))
        var phase: KeynoteDisplay.Phase
        switch tone {
        case .green: phase = .green
        case .yellow: phase = .yellow
        default:
            let limit = s.yellowSeconds ?? s.yellowFraction * Double(total)
            phase = Double(v) <= limit ? .yellow : .green
        }
        if v == 0 { return KeynoteDisplay(phase: .over, fraction: 0, remaining: 0, total: total) }
        return KeynoteDisplay(phase: phase, fraction: frac, remaining: v, total: total)
    }
}

// MARK: LED-Programme (LED 0 unten, 7 oben; der Balken schrumpft von oben)

let keynoteGreen: RGB = (0, 150, 14), keynoteYellow: RGB = (190, 118, 0), keynoteRed: RGB = (235, 0, 0)

func keynoteProgram(_ d: KeynoteDisplay) -> String {
    if d.phase == .over {
        // alle 8 rot pulsierend, ~1 s
        return "\(hex(keynoteRed)) 450ms cosine\n\(hex(mix(keynoteRed, (0, 0, 0), 0.88))) 550ms cosine\nrepeat"
    }
    let c = d.phase == .yellow ? keynoteYellow : keynoteGreen
    let lit = d.fraction * 8
    let n = Int(ceil(lit - 1e-9))
    return (0..<8).map { i -> String in
        var k = 0.0
        if i < n - 1 { k = 1 }
        else if i == n - 1 {
            // oberste leuchtende LED blendet mit der Zeit aus (16 Stufen, damit hoechstens ~1 Schreibbefehl/s noetig ist)
            let f = max(0, min(1, lit - Double(i)))
            k = 0.12 + 0.88 * (f * 16).rounded() / 16
        }
        return "\(i):\(hex(mix((0, 0, 0), c, k))) 800ms linear"
    }.joined(separator: ";")
}

// MARK: Hintergrund-Beobachter (im Dienst): liest ~1x/s, ohne die Hauptschleife zu blockieren

final class KeynoteWatcher {
    private let q = DispatchQueue(label: "sidepulse-dock.keynote")
    private let lock = NSLock()
    private var _display: KeynoteDisplay?
    private var _text = ""
    private var timer: DispatchSourceTimer?
    private let tracker = KeynoteTracker()
    private var lastSeen = Date.distantPast, lastStandardScan = Date.distantPast, settingsRead = Date.distantPast
    private(set) var settings = KeynoteSettings.load()
    var display: KeynoteDisplay? { lock.lock(); defer { lock.unlock() }; return _display }
    var statusText: String { lock.lock(); defer { lock.unlock() }; return _text }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume(); timer = t
    }
    private func tick() {
        let now = Date()
        if now.timeIntervalSince(settingsRead) > 2 { settings = KeynoteSettings.load(); settingsRead = now }
        var reading: KeynoteReading? = nil
        let presenting = AXIsProcessTrusted() && KeynoteReader.presenting()
        if presenting != presentationRunning { DispatchQueue.main.async { presentationRunning = presenting } }
        if settings.enabled && AXIsProcessTrusted() && KeynoteReader.running() != nil {
            reading = KeynoteReader.read()
            // "In Fenster abspielen": die Moderatoransicht ist dann ein normales Fenster, seltener nachsehen
            if reading == nil && now.timeIntervalSince(lastStandardScan) > 3 {
                lastStandardScan = now
                reading = KeynoteReader.read(includeStandard: true)
            }
        }
        var d: KeynoteDisplay? = nil
        if let r = reading {
            if now.timeIntervalSince(lastSeen) > 4 { tracker.reset() }   // neue Praesentation
            lastSeen = now
            tracker.feed(r.seconds, color: r.color)
            d = tracker.display(settings)
        } else if now.timeIntervalSince(lastSeen) <= 4 {
            d = display   // kurz nicht lesbar (z. B. Folienwechsel): letzten Stand halten
        } else { tracker.reset() }
        let txt = d.map { $0.phase == .over ? "Keynote over time" : "Keynote \(clockText($0.remaining).replacingOccurrences(of: "^00:", with: "", options: .regularExpression))" } ?? ""
        lock.lock(); _display = d; _text = txt; lock.unlock()
    }
}

// MARK: CLI: sidepulse-dock keynote status|watch|on|off|yellow <20%|1m>

func keynoteCLI(_ args: [String]) {
    var s = KeynoteSettings.load()
    switch args.first ?? "status" {
    case "on", "off":
        s.enabled = args.first == "on"; s.save(); print("Keynote timer \(s.enabled ? "on" : "off")")
    case "yellow":
        guard args.count > 1, let p = KeynoteSettings.parseYellow(args[1]) else { print("usage: sidepulse-dock keynote yellow 20% | 1m | 90s"); exit(2) }
        if let f = p.0 { s.yellowFraction = f; s.yellowSeconds = nil } else { s.yellowSeconds = p.1 }
        s.save(); print("Keynote timer: yellow from \(s.yellowText) \(s.yellowSeconds == nil ? "of the total time remaining" : "before the end")")
    case "status", "watch":
        let watch = args.first == "watch"
        print("Keynote timer: \(s.enabled ? "on" : "off"), yellow from \(s.yellowText)\(s.yellowSeconds == nil ? " remaining" : " before the end")")
        print("Accessibility trusted (this process): \(AXIsProcessTrusted())")
        guard let app = KeynoteReader.running() else { print("Keynote is not running"); return }
        print("Keynote: \(app.bundleIdentifier ?? "?") \(app.bundleURL?.lastPathComponent ?? "")")
        let tr = KeynoteTracker()
        let end = Date().addingTimeInterval(watch ? 3600 : 0)
        repeat {
            var lines: [String] = []
            let c = KeynoteReader.candidates(includeStandard: true) { lines.append($0) }
            let r = c.first { $0.viaIdentifier } ?? c.first
            if !watch { lines.forEach { print("  " + $0) } }
            if let r {
                tr.feed(r.seconds, color: r.color)
                let d = tr.display(s)
                let col = r.color.map { String(format: "%.2f %.2f %.2f", $0.0, $0.1, $0.2) } ?? "?"
                print("\(watch ? DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium) + " " : "")timer \(r.text) (\(r.seconds) s), colour \(col) -> \(keynoteTone(r.color)?.rawValue ?? "?"), total \(clockText(tr.total)), show: \(d.map { "\($0.phase.rawValue) \(Int(($0.fraction * 100).rounded()))%" } ?? "nothing yet (needs a countdown)")")
            } else { print("\(watch ? DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium) + " " : "")no countdown visible (start the slideshow with presenter display, or Rehearse Slideshow)") }
            if watch { Thread.sleep(forTimeInterval: 1) }
        } while watch && Date() < end
    default:
        print("usage: sidepulse-dock keynote status|watch|on|off|yellow <20%|1m|90s>")
    }
}

/// Demo: 40 s Countdown (gruen, ab 20 % gelb), dann 8 s Ueberziehung rot pulsierend
func demoKeynote(_ d: Device, total: Int = 40, overtime: Int = 8) {
    let tr = KeynoteTracker(), s = KeynoteSettings.load()
    print("  Keynote timer: \(total) s countdown, yellow from \(s.yellowText), then \(overtime) s over time"); fflush(stdout)
    var lastProg = ""
    for t in 0...(total + overtime) {
        let shown = t <= total ? total - t : t - total
        tr.feed(shown, color: t > total ? (0.75, 0.09, 0.09) : (1, 0.98, 0.91))
        if t == 0 { tr.feed(total, color: (1, 0.98, 0.91)) }
        let disp = tr.display(s) ?? KeynoteDisplay(phase: .green, fraction: 1, remaining: total, total: total)
        let prog = keynoteProgram(disp)
        if prog != lastProg { d.write(prog, hold: 3); lastProg = prog }
        if t % 5 == 0 || t == total || t == total + 1 { print("  \(t <= total ? "-" : "+")\(clockText(shown)) \(disp.phase.rawValue)"); fflush(stdout) }
        usleep(1_000_000)
    }
}
