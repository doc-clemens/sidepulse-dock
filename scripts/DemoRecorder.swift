// Renders the README animations: runs a demo scenario against a recording Device (nothing is sent to
// the SidePulse), replays the recorded LED programs with the firmware engine (sdled.wasm, if the
// SidePulse software is installed) or the built-in interpreter, and writes an animated GIF.
// Compiled only by scripts/render-demos.sh, never part of the app.
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

var recLog: [(t: Double, program: String)]? = nil
var demoHue = false   // panel-hue: sample lights, the Hue settings file is never written
var recStart = 0.0
func recHook(_ program: String) -> Bool {
    guard recLog != nil else { return false }
    recLog!.append((Date().timeIntervalSince1970 - recStart, program))
    return true
}

func repoAnimation(_ name: String) -> String {
    let dir = env["DEMO_ANIMATIONS"] ?? "animations"
    return ((try? String(contentsOfFile: dir + "/" + name, encoding: .utf8)) ?? "off").trimmingCharacters(in: .whitespacesAndNewlines)
}

func scenario(_ name: String, _ d: Device) -> Double {
    func show(_ p: String, _ secs: Double) { d.write(p, hold: secs); usleep(UInt32(secs * 1_000_000)) }
    func meter(_ th: Theme, _ secs: Double) {
        let n = Int(secs / 0.05)
        for i in 0...n {
            let x = Double(i) / Double(n)
            d.write(meterProgram(abs(sin(x * .pi * 4)) * (0.35 + 0.65 * x), theme: th), hold: 0.7)
            usleep(50_000)
        }
    }
    func split(_ l: String, _ r: String, _ secs: Double) {
        let start = Date()
        while Date().timeIntervalSince(start) < secs {
            let el = Date().timeIntervalSince(start), t = Date().timeIntervalSince1970
            let ls = l == "flash" && el > 1.4 ? "glimmer" : l, rs = r == "flash" && el > 1.4 ? "glimmer" : r
            d.write(splitProgram(halfColors(claudeTheme, state: ls, t: el, now: t),
                                 halfColors(codexTheme, state: rs, t: el, now: t)), hold: 0.6)
            usleep(90_000)
        }
    }
    let t0 = Date()
    switch name {
    case "working": show(repoAnimation("claude-scanner.LED"), 5.6)
    case "done": d.write(repoAnimation("claude-done.LED"), hold: 2); usleep(1_400_000); show(breatheProgram, 6)
    case "attention": show(attentionProgram("#2A0800"), 4.4)
    case "voice": meter(claudeTheme, 5)
    case "chatgpt": show(codexTheme.scanner!, 3.4); show(codexTheme.attentionProg!, 4.4)
    case "split": split("working", "working", 4); split("attention", "working", 4.4)
    case "eq": demoEQ(d, seconds: 9)
    case "lightshow": demoLightShow(d)
    case "siri": demoSiri(d)
    case "battery":
        for (p, ch) in [(100, false), (60, false), (20, false), (8, false), (50, true)] {
            show(batteryProgram(BatteryState(pct: p, charging: ch, onAC: ch)), 2.6)
        }
    case "keynote": demoKeynote(d, total: 12, overtime: 4)
    case "charger":   // plugging in the charger at 62 %, unplugging, lid closed at 35 %
        show(batteryProgram(BatteryState(pct: 62, charging: true, onAC: true), flash: true), 2.2); show("off 300ms", 0.8)
        show(batteryProgram(BatteryState(pct: 62, charging: false, onAC: false), flash: true), 2.2); show("off 300ms", 0.8)
        show(batteryProgram(BatteryState(pct: 35, charging: false, onAC: false), flash: true), 2.2); show("off 300ms", 0.8)
    default: print("unknown scenario \(name)"); exit(1)
    }
    return Date().timeIntervalSince(t0)
}

/// Music light show, scripted at 128 BPM: groove with accents, build-up, drop with strobe, next track fades in
func demoLightShow(_ d: Device) {
    let eq = Equalizer(), beat = 60.0 / 128, total = 16.5
    eq.palFrom = EQPalette.all[1]; eq.palTo = EQPalette.all[1]; eq.palIndex = 1   // ocean
    let start = Date(); var last = start, lastBeat = -1
    while true {
        usleep(70_000)
        let now = Date(), el = now.timeIntervalSince(start), dt = now.timeIntervalSince(last); last = now
        if el > total { break }
        let bi = Int(el / beat), bp = el / beat - Double(bi)
        let build = el >= 3.75 && el < 7.5, drop = el >= 7.5 && el < 11.25
        let kick = build ? 0 : exp(-bp * 9), roll = build ? (el - 3.75) / 3.75 : 0
        var rms = 0.05 + 0.12 * kick + (bi % 2 == 1 ? 0.05 * exp(-bp * 12) : 0) + 0.015 * Double.random(in: 0...1)
        if build { rms = 0.03 + 0.11 * roll * (0.55 + 0.45 * abs(sin(el * .pi / beat * (1 + roll * 3)))) }
        eq.update(rms: rms, bass: 0.11 * kick, dt: dt, now: now)
        eq.riser = build ? roll : max(0, eq.riser - dt * 3)
        if bi != lastBeat {
            lastBeat = bi
            if drop { eq.strobing = true; eq.flashUntil = now.addingTimeInterval(0.06) }
            else if eq.strobing { eq.strobing = false; eq.hitAccent(1.0) }
            else if bi % 8 == 0 && !build { eq.hitAccent(0.8) }
        }
        if el >= 11.25 && eq.palIndex == 1 {   // next track: fade to fuchsia-gold
            eq.palFrom = eq.palette(at: now); eq.palTo = EQPalette.all[5]; eq.palIndex = 5; eq.palStart = now
        }
        d.write(eq.program(now: now, fade: min(1, (total - el) / 0.8)), hold: 0.5)
    }
}

func drawBar(_ cols: [RGB], width W: Int, height H: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let w = Double(W), h = Double(H)
    ctx.setFillColor(CGColor(srgbRed: 0.055, green: 0.055, blue: 0.065, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let ledW = w * 0.082, ledH = h * 0.2, gap = w * 0.024
    let total = 8 * ledW + 7 * gap, x0 = (w - total) / 2, cy = h * 0.5
    let disp = cols.map { displayColor($0) }
    // glow on the background
    ctx.setBlendMode(.plusLighter)
    for (i, c) in disp.enumerated() where c.level > 0 {
        let cx = x0 + Double(i) * (ledW + gap) + ledW / 2
        let g = CGGradient(colorsSpace: cs, colors: [CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 0.55 * c.level),
                                                     CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 0)] as CFArray, locations: [0, 1])!
        ctx.saveGState(); ctx.translateBy(x: cx, y: cy); ctx.scaleBy(x: 1, y: 0.55)
        ctx.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: ledW * 1.5, options: [])
        ctx.restoreGState()
    }
    ctx.setBlendMode(.normal)
    // housing
    let housing = CGRect(x: x0 - gap * 1.4, y: cy - ledH * 1.25, width: total + gap * 2.8, height: ledH * 2.5)
    let hp = CGPath(roundedRect: housing, cornerWidth: ledH * 1.25, cornerHeight: ledH * 1.25, transform: nil)
    ctx.addPath(hp); ctx.setFillColor(CGColor(srgbRed: 0.02, green: 0.02, blue: 0.025, alpha: 0.85)); ctx.fillPath()
    ctx.addPath(hp); ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)); ctx.setLineWidth(1.5); ctx.strokePath()
    // LEDs
    for (i, c) in disp.enumerated() {
        let r = CGRect(x: x0 + Double(i) * (ledW + gap), y: cy - ledH / 2, width: ledW, height: ledH)
        let p = CGPath(roundedRect: r, cornerWidth: ledH / 2, cornerHeight: ledH / 2, transform: nil)
        let off = (0.10, 0.10, 0.11), k = c.level
        ctx.addPath(p)
        ctx.setFillColor(CGColor(srgbRed: off.0 + (c.r - off.0) * k, green: off.1 + (c.g - off.1) * k, blue: off.2 + (c.b - off.2) * k, alpha: 1))
        ctx.fillPath()
        if k > 0.55 {   // hot white core on bright LEDs
            let core = r.insetBy(dx: ledW * 0.18, dy: ledH * 0.28)
            ctx.addPath(CGPath(roundedRect: core, cornerWidth: core.height / 2, cornerHeight: core.height / 2, transform: nil))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: (k - 0.55) * 0.9)); ctx.fillPath()
        }
    }
    return ctx.makeImage()!
}

func renderGIF(_ name: String, out: String) {
    let d = Device()
    recLog = []; recStart = Date().timeIntervalSince1970
    let dur = scenario(name, d)
    let events = recLog!; recLog = nil
    let fps = 20.0, frames = Int(dur * fps)
    let engine = SdLedEngine()
    var sim: LedSim? = nil, cols = [RGB](repeating: (0, 0, 0), count: 8), next = 0
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, UTType.gif.identifier as CFString, frames, nil)!
    CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    for f in 0..<frames {
        let t = Double(f) / fps
        while next < events.count && events[next].t <= t {
            let text = LedMirror.normalize(events[next].program)
            if let e = engine { _ = e.parse(text, nowMs: events[next].t * 1000) } else { sim = LedSim(text, start: cols, now: events[next].t) }
            next += 1
        }
        if let e = engine { cols = e.step(nowMs: t * 1000) } else if let s = sim { cols = s.colors(t) }
        let img = drawBar(cols, width: 640, height: 120)
        CGImageDestinationAddImage(dest, img, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps]] as CFDictionary)
    }
    CGImageDestinationFinalize(dest)
    print("\(out): \(frames) frames, \(events.count) LED programs, engine: \(engine != nil ? "sdled.wasm" : "built-in")")
}

/// Screenshot of the menu-bar panel, rendered offscreen (dark appearance) with a sample LED state
func renderPanel(out: String, variant: String) {
    var leds: [RGB] = [(255,160,64),(160,60,10),(60,20,0),(34,2,0),(0,10,56),(0,10,56),(74,168,255),(20,60,140)]
    var status = (left: "Claude working", right: "ChatGPT working")
    var state = LichtPanelState(mode: .auto, hue: 0.07, sat: 1, torchY: 0, level: 0.7, overlay: true)
    if variant == "torch" {
        leds = Array(repeating: (255, 190, 120), count: 8); status = (left: "Torch", right: "")
        state = LichtPanelState(mode: .torch, hue: 0.07, sat: 1, torchY: 0.35, level: 0.85, overlay: true)
    }
    if variant == "history" {   // sample history (the real one in ~/.config is not touched)
        let now = Date()
        let rows: [(Double, String, String)] = [(1, "Claude working", "ChatGPT working"), (4, "Claude done", "ChatGPT working"),
            (9, "Claude waiting", ""), (12, "Claude working", ""), (21, "Music", ""), (26, "Siri", ""), (34, "Claude dictation", ""),
            (35, "Claude working", ""), (48, "Claude done", ""), (62, "Battery 84%", ""), (75, "ChatGPT working", ""), (80, "ChatGPT done", "")]
        statusHistory = rows.map { (now.addingTimeInterval(-$0.0 * 60), $0.1, $0.2) }
    }
    if variant == "hue" {   // sample lights (the real bridge and ~/.config/sidepulse-dock/hue.json are not touched)
        demoHue = true
        let h = HueManager.shared
        var s = HueSettings(); s.ip = "demo"; s.username = "demo"; s.clientKey = "demo"; s.maxBrightness = 0.8
        h.lamps = [
            HueLamp(id: "1", entertainmentID: "e1", name: "Play gradient lightstrip", room: "Living room", archetype: "hue_lightstrip", gradient: true, segments: 7),
            HueLamp(id: "2", entertainmentID: "e2", name: "Wall washer", room: "Living room", archetype: "wall_washer", gradient: true, segments: 3),
            HueLamp(id: "3", entertainmentID: "e3", name: "Floor lamp", room: "Living room", archetype: "floor_shade", gradient: false, segments: 1),
            HueLamp(id: "4", entertainmentID: "e4", name: "Desk lamp", room: "Office", archetype: "table_shade", gradient: false, segments: 1),
            HueLamp(id: "5", entertainmentID: "e5", name: "Hallway", room: "Hallway", archetype: "ceiling_round", gradient: false, segments: 1)]
        for l in h.lamps { s.lamps[l.id] = HueLampPref(on: l.id != "5", kind: l.guessKind) }
        h.settings = s; h.phase = .paired; h.bridgeName = "Hue Bridge"
    }
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let v = LichtPanelView()
    if variant == "hue" { v.setHue(open: true, animated: false) }
    v.appearance = NSAppearance(named: .darkAqua)
    let win = NSWindow(contentRect: NSRect(origin: .zero, size: v.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
    win.appearance = NSAppearance(named: .darkAqua)
    let bg = NSView(frame: NSRect(origin: .zero, size: v.frame.size))
    bg.wantsLayer = true; bg.layer?.backgroundColor = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1).cgColor
    bg.addSubview(v); win.contentView = bg
    v.state = state
    if variant == "history" { v.setHistory(open: true, animated: false) }
    for _ in 0..<12 { v.setLive(leds: leds, status: status); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    let scale = 2.0, size = v.frame.size
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance { bg.cacheDisplay(in: bg.bounds, to: rep) }
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    print("\(out): \(Int(size.width))x\(Int(size.height)) pt")
}
