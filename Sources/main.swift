// SidePulse Dock: companion app for the SidePulse Pro LED bar (macOS 14.2+).
//
// Arbeitet MIT der offiziellen SidePulse-App: Lauflicht und Fertig-Blinken kommen
// aus dem Animationsprofil "SidePulse Dock", das `sidepulse-dock install-profile`
// in die SidePulse-Einstellungen eintraegt. Dieses Programm ergaenzt:
//   1. Pegelanzeige (Dunkelorange -> Gelb -> Weiss -> helles Gruen), solange Claude das Mikrofon nutzt
//      (Claude Code /voice oder die Claude-App).
//   2. Nach dem Fertig-Blinken: gruenes Atmen, bis du es gesehen hast
//      (Terminal/Editor im Vordergrund + eine Eingabe von dir) oder Claude
//      wieder arbeitet.
// Es spricht ueber den lokalen Socket mit dem SidePulse-Daemon ("write_led" mit
// Haltezeit), danach stellt der Daemon den normalen Status selbst wieder her.
//
//   3. Equalizer, solange Apple Music spielt (Core-Audio-Tap, Musik bleibt hoerbar):
//      Mitte Violett im Takt pulsierend, nach aussen immer heller bis Lavendel.
//   4. Anfrage-Blinken fuer ChatGPT/Codex (Marineblau, 2x weiss); Claude kommt aus dem Profil.
//   5. Akkustand im Leerlauf, ganz dunkel: gruen (je LED 12,5 %), 11-20 % gelb/orange, <= 10 % rot pulsierend;
//      beim Laden pulsiert die oberste LED kraeftig. Netzteil an/ab oder Deckel zu: ~1 s Akkustand ueber allem anderen.
//   6. Am Netzteil SidePulse-Wachhalten auf "always", auf Akku "agents" (aus mit --no-auto-awake).
//   7. Siri (hoechste Prioritaet): Zuhoeren im Takt der Stimme, Verarbeiten als Wellen, Antworten als weissliche Impulse.
//   sidepulse-dock run [--match claude,node] [--any] [--no-ack] [--no-eq] [--no-battery] [--no-auto-awake] [--no-siri] [--verbose]
//   sidepulse-dock install-profile <ordner-mit-profil>
//   sidepulse-dock demo all|meter|breathe|seen|rest|chatgpt|both|attention|eq
//   8. Keynote-Timer (hoechste Prioritaet, Keynote.swift): Countdown der Moderatoransicht als Balken, gruen -> gelb -> rot pulsierend.
//   sidepulse-dock status
//   sidepulse-dock keynote status|watch|on|off|yellow 20%|1m
import AppKit
import AVFoundation
import CoreMedia
import CoreAudio
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import IOKit
import ImageIO
import JavaScriptCore
import IOKit.ps
import IOKit.pwr_mgt
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
setvbuf(stderr, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

func log(_ s: String) { FileHandle.standardError.write("sidepulse-dock: \(s)\n".data(using: .utf8)!) }

let home = FileManager.default.homeDirectoryForCurrentUser.path
let env = ProcessInfo.processInfo.environment

// MARK: - Programme ----------------------------------------------------------

let meterLow: (Double, Double, Double) = (150, 38, 0)    // dunkles Orange
let meterHigh: (Double, Double, Double) = (255, 205, 0)  // Gelb
let meterBg: (Double, Double, Double) = (10, 3, 0)

// Glimmern: einzelne LEDs in Blaugruen, Dunkelgruen, Oliv, Hellgruen, sehr dunkel (animations/claude-glimmer.LED)
let breatheProgram = "#03100F 1.5s cosine\n5:#0C2E58 1.6s pulse;1:#2E3A0C 2.2s pulse 500ms;6:#0C3418 1.4s pulse 900ms\n2:#2A5A22 2.0s pulse 200ms;7:#0C2E58 1.6s pulse;4:#2E3A0C 2.4s pulse 700ms\n0:#0C3418 2.2s pulse;3:#102A60 1.8s pulse 400ms;6:#2A5A22 1.6s pulse 900ms\n4:#0C3418 1.4s pulse 300ms;1:#0A3050 2.6s pulse;7:#2E3A0C 1.8s pulse 800ms\n3:#2A5A22 2.4s pulse;5:#2E3A0C 1.6s pulse 600ms;0:#0C2C5A 2.0s pulse 900ms;2:#0C3418 1.4s pulse 1200ms\nrepeat"
// Ruhelicht (Claude arbeitet bei zugeklapptem Laptop): nur LED 0 ganz dunkelrot, alle 2 s ganz leicht Richtung Orange
let restProgram = "0:#120200 600ms cosine;1:#000000 600ms cosine;2:#000000 600ms cosine;3:#000000 600ms cosine;4:#000000 600ms cosine;5:#000000 600ms cosine;6:#000000 600ms cosine;7:#000000 600ms cosine\n0:#2E0C00 1.4s pulse\nrepeat"
// gelesen: alles aus
let seenProgram = "off 1s cosine"
// Claude geschlossen: alles aus
let closedProgram = "off 1s cosine"

func lerp(_ a: (Double, Double, Double), _ b: (Double, Double, Double), _ t: Double) -> String {
    let r = Int((a.0 + (b.0 - a.0) * t).rounded()), g = Int((a.1 + (b.1 - a.1) * t).rounded())
    let bl = Int((a.2 + (b.2 - a.2) * t).rounded())
    return String(format: "#%02X%02X%02X", r, g, bl)
}

// Farbstufen pro LED: dunkelrot -> orange -> gelb -> weiss (ab LED 5) -> ganz oben sehr helles Gruen
// (LED-Werte, linear: Rot wirkt dort ~2,5x staerker, daher Rot im Gruen deutlich zurueckgenommen)
let meterStops: [(Double, Double, Double)] = [
    (150, 20, 0), (230, 70, 0), (255, 145, 20), (255, 205, 70),
    (255, 240, 170), (255, 255, 255), (150, 255, 170), (55, 255, 80),
]

// MARK: - Farbwelten: Claude (orange/gruen) und ChatGPT/Codex (Dunkelblau bis Hellblau)

struct Theme {
    let name: String
    let scanner: String?   // nil: kommt aus dem SidePulse-Profil
    let done: String?      // nil: kommt aus dem SidePulse-Profil
    let glimmer: String
    let rest: String
    let meter: [(Double, Double, Double)]
    let meterBg: (Double, Double, Double)
    // fuer die geteilte Anzeige (je 4 LEDs), dort wird Bild fuer Bild gerechnet
    var head: (Double, Double, Double) = (255, 160, 64)
    var bg: (Double, Double, Double) = (34, 2, 0)
    var accent: (Double, Double, Double) = (255, 122, 26)
    var attention: (Double, Double, Double) = (242, 140, 25)
    var palette: [(Double, Double, Double)] = []
    var glimBase: (Double, Double, Double) = (3, 16, 15)
    var restBase: (Double, Double, Double) = (18, 2, 0)
    var restPeak: (Double, Double, Double) = (46, 12, 0)
    /// Anfrage: Grundfarbe fuer das Doppelblinken ins Weiss; Programm nil = kommt aus dem Profil
    var attnBase: (Double, Double, Double) = (42, 8, 0)
    var attentionProg: String? = nil
}

/// Anfrage-Blinken: dunkler Grund, zweimal kurz weiss, ~1,2 s Pause, wiederholen (animations/claude-attention.LED)
func attentionProgram(_ base: String) -> String {
    "\(base) 300ms cosine\n#FFFFFF 90ms ease-out\n\(base) 160ms\n#FFFFFF 90ms ease-out\n\(base) 200ms\n\(base) 1.2s\nrepeat"
}

let claudeTheme = Theme(name: "Claude", scanner: nil, done: nil, glimmer: breatheProgram, rest: restProgram,
                        meter: meterStops, meterBg: meterBg,
                        palette: [(12, 46, 88), (46, 58, 12), (12, 52, 24), (42, 90, 34), (16, 42, 96), (10, 48, 80)])
let codexTheme = Theme(
    name: "ChatGPT",
    scanner: "#4AA8FF #000A38 #000A38 #000A38 #000A38 #000A38 #000A38 #000A38\n0:#000A38 420ms ease-out;1:#4AA8FF 280ms pulse;2:#4AA8FF 560ms pulse;3:#4AA8FF 840ms pulse;4:#4AA8FF 840ms pulse 140ms;5:#4AA8FF 560ms pulse 420ms;6:#4AA8FF 280ms pulse 700ms;7:#4AA8FF 420ms ease-in 560ms\n7:#000A38 420ms ease-out;6:#4AA8FF 280ms pulse;5:#4AA8FF 560ms pulse;4:#4AA8FF 840ms pulse;3:#4AA8FF 840ms pulse 140ms;2:#4AA8FF 560ms pulse 420ms;1:#4AA8FF 280ms pulse 700ms;0:#4AA8FF 420ms ease-in 560ms\nrepeat",
    done: "#FFFFFF 120ms ease-out\n#2E7BFF 160ms\n#FFFFFF 160ms\n#2E7BFF 160ms\n#FFFFFF 160ms\n#000C48 600ms cosine",
    glimmer: "#000828 1.5s cosine\n5:#08307A 1.6s pulse;1:#10408C 2.2s pulse 500ms;6:#0A2466 1.4s pulse 900ms\n2:#000C4A 2.0s pulse 200ms;7:#08307A 1.6s pulse;4:#10408C 2.4s pulse 700ms\n0:#0A2466 2.2s pulse;3:#10408C 1.8s pulse 400ms;6:#000C4A 1.6s pulse 900ms\n4:#08307A 1.4s pulse 300ms;1:#0A2466 2.6s pulse;7:#000C4A 1.8s pulse 800ms\n3:#10408C 2.4s pulse;5:#08307A 1.6s pulse 600ms;0:#0A2466 2.0s pulse 900ms;2:#000C4A 1.4s pulse 1200ms\nrepeat",
    rest: "0:#000628 600ms cosine;1:#000000 600ms cosine;2:#000000 600ms cosine;3:#000000 600ms cosine;4:#000000 600ms cosine;5:#000000 600ms cosine;6:#000000 600ms cosine;7:#000000 600ms cosine\n0:#001058 1.4s pulse\nrepeat",
    meter: [(0, 10, 70), (0, 22, 112), (5, 40, 170), (20, 70, 220), (40, 110, 255), (80, 150, 255), (140, 195, 255), (220, 240, 255)],
    meterBg: (0, 3, 22),
    head: (74, 168, 255), bg: (0, 10, 56), accent: (46, 123, 255), attention: (46, 123, 255),
    palette: [(0, 12, 74), (8, 48, 122), (10, 36, 102), (16, 64, 140), (4, 20, 70)],
    glimBase: (0, 8, 40), restBase: (0, 6, 40), restPeak: (0, 16, 88),
    attnBase: (0, 10, 56), attentionProg: attentionProgram("#000A38"))

/// Codex/ChatGPT bekommen die blaue Farbwelt, alles andere die Claude-Farben.
func theme(for who: String) -> Theme {
    let w = who.lowercased()
    return (w.contains("codex") || w.contains("chatgpt") || w.contains("openai")) ? codexTheme : claudeTheme
}

func meterProgram(_ level: Double, theme: Theme = claudeTheme, leds: Int = 8) -> String {
    let lit = max(0, min(1, level)) * Double(leds)
    return (0..<leds).map { i -> String in
        let full = theme.meter[min(i, theme.meter.count - 1)]
        let frac = max(0, min(1, lit - Double(i)))
        return "\(i):\(lerp(theme.meterBg, full, frac)) 60ms linear"
    }.joined(separator: "; ")
}

// MARK: - Geteilte Anzeige: jede Haelfte (4 LEDs) rechnet ihren Zustand selbst

typealias RGB = (Double, Double, Double)
func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
    let k = max(0, min(1, t)); return (a.0 + (b.0 - a.0) * k, a.1 + (b.1 - a.1) * k, a.2 + (b.2 - a.2) * k)
}
func hex(_ c: RGB) -> String { String(format: "#%02X%02X%02X", Int(c.0.rounded()), Int(c.1.rounded()), Int(c.2.rounded())) }
func hash2(_ a: Int, _ b: Int) -> Int { var h = UInt32(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663); h ^= h >> 13; h = h &* 0x5bd1e995; h ^= h >> 15; return Int(h % 10007) }

/// Farben fuer eine Haelfte. state: working|rest|flash|glimmer|attention|off, t = Sekunden seit Zustandsbeginn
func halfColors(_ th: Theme, state: String, t: Double, now: Double, n: Int = 4) -> [RGB] {
    switch state {
    case "working":
        let step = 0.34, period = 2 * Double(n - 1) * step
        let ph = now.truncatingRemainder(dividingBy: period) / step
        let x = ph <= Double(n - 1) ? ph : 2 * Double(n - 1) - ph
        return (0..<n).map { i in mix(th.bg, th.head, pow(max(0, 1 - abs(Double(i) - x) / 1.4), 1.6)) }
    case "rest":
        let b = 0.5 - 0.5 * cos(now / 2 * 2 * .pi)
        return (0..<n).map { i in i == 0 ? mix(th.restBase, th.restPeak, b) : (0.0, 0.0, 0.0) }
    case "flash":
        let white: RGB = (255, 255, 255)
        let c: RGB
        if t < 0.76 { c = Int(t / 0.16) % 2 == 0 || t < 0.12 ? white : th.accent }
        else { c = mix(white, th.glimBase, (t - 0.76) / 0.6) }
        return Array(repeating: c, count: n)
    case "glimmer":
        return (0..<n).map { i in
            let per = 1.4 + Double(hash2(i, 7) % 13) / 10
            let tt = now + Double(hash2(i, 3) % 100) / 37
            let k = Int(tt / per), f = tt / per - Double(k)
            let h = hash2(i &* 31 &+ th.name.count, k)
            guard h % 3 != 0, !th.palette.isEmpty else { return th.glimBase }
            return mix(th.glimBase, th.palette[h % th.palette.count], sin(f * .pi))
        }
    case "restDone":
        return (0..<n).map { i in i == 0 ? lidDoneGreen : (0.0, 0.0, 0.0) }
    case "attention":
        // wie claude-attention.LED: Grund, weiss, Grund, weiss, Pause (2,04 s); Blitze 120 ms, damit kein Bild sie verpasst
        let p = now.truncatingRemainder(dividingBy: 2.04)
        let white = (p >= 0.30 && p < 0.42) || (p >= 0.60 && p < 0.72)
        return Array(repeating: white ? (255, 255, 255) : th.attnBase, count: n)
    default:
        return Array(repeating: (0.0, 0.0, 0.0), count: n)
    }
}

/// zugeklappt fertig: eine ruhige gruene LED aussen (Claude links, ChatGPT rechts)
let lidDoneGreen: RGB = (4, 46, 10)
func lidDoneProgram(_ th: Theme) -> String {
    let led = th.name == codexTheme.name ? 7 : 0
    return (0..<8).map { "\($0):\($0 == led ? hex(lidDoneGreen) : "#000000") 600ms cosine" }.joined(separator: ";")
}

func splitProgram(_ left: [RGB], _ right: [RGB]) -> String {
    (left + right).enumerated().map { "\($0.offset):\(hex($0.element)) 90ms linear" }.joined(separator: ";")
}

// MARK: - SidePulse-Daemon ---------------------------------------------------

func stateDirs() -> [String] {
    var dirs: [String] = []
    if let x = env["XDG_STATE_HOME"], !x.isEmpty { dirs.append((x as NSString).expandingTildeInPath + "/sidepulse/agent-monitor") }
    dirs.append(home + "/.local/state/sidepulse/agent-monitor")
    return dirs
}

func socketPaths() -> [String] {
    stateDirs().map { dir in
        let path = dir + "/program-status.sock"
        if path.utf8.count > 96 {
            let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            return "/tmp/sidepulse-status-\(getuid())/\(digest.prefix(16)).sock"
        }
        return path
    }
}

enum DaemonError: Error { case unavailable(String) }

func daemonRequest(_ body: [String: Any], timeout: Double = 1.0) throws -> [String: Any] {
    var report = body
    report["v"] = 1
    let payload = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    var lastErr = "kein Socket"
    for path in socketPaths() where FileManager.default.fileExists(atPath: path) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { continue }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.prefix(raw.count - 1).enumerated() { raw[i] = b }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if ok != 0 { lastErr = "connect \(path): \(String(cString: strerror(errno)))"; continue }
        _ = payload.withUnsafeBytes { send(fd, $0.baseAddress, payload.count, 0) }
        shutdown(fd, SHUT_WR)
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            lastErr = "ungueltige Antwort"; continue
        }
        if let err = obj["error"] as? String, obj["ok"] as? Bool == false { throw DaemonError.unavailable(err) }
        return obj
    }
    throw DaemonError.unavailable(lastErr)
}

func settingsPath() -> String {
    if let x = env["XDG_CONFIG_HOME"], !x.isEmpty { return (x as NSString).expandingTildeInPath + "/sidepulse/agent-monitor/settings.json" }
    return home + "/.config/sidepulse/agent-monitor/settings.json"
}

func brightness(for deviceID: String) -> Int {
    guard let data = FileManager.default.contents(atPath: settingsPath()),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let devices = obj["devices"] as? [[String: Any]] else { return 255 }
    for d in devices where (d["id"] as? String) == deviceID {
        if let b = d["brightness"] as? Double { return max(0, min(255, Int(b.rounded()))) }
        if let b = d["brightness"] as? Int { return max(0, min(255, b)) }
    }
    return 255
}

func withBrightness(_ program: String, _ value: Int) -> String {
    value >= 255 ? program : "brightness \(value)\n" + program
}

final class Device {
    var targets: [(id: String, target: String)] = []
    var mode = "unknown"
    var doneKey: String?
    var provider = ""
    /// je Farbwelt ("Claude"/"ChatGPT"): staerkster Modus und Schluessel der letzten Fertigmeldung
    var groups: [String: (mode: String, key: String)] = [:]
    /// je Farbwelt: Schluessel der juengsten fertigen Sitzung (auch wenn andere Sitzungen noch arbeiten)
    var rowDone: [String: String] = [:]
    var daemonOK = false
    var writeErrors = 0, lastWriteErrorLog = Date.distantPast
    /// ein Schreibbefehl ging schief oder der Daemon ist neu verbunden: gehaltene Programme muessen neu geschrieben werden
    private var lostWrite = false
    func takeLostWrite() -> Bool { writeLock.lock(); defer { writeLock.unlock() }; let l = lostWrite; lostWrite = false; return l }
    private func markLostWrite() { writeLock.lock(); lostWrite = true; writeLock.unlock() }
    /// wartet, bis alle Schreibbefehle beim Daemon sind (z. B. vor dem Ruhezustand)
    func flushWrites(timeout: Double) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            writeLock.lock(); let busy = writeBusy; writeLock.unlock()
            if !busy { return }
            usleep(10_000)
        }
    }

    @discardableResult
    func refresh() -> Bool {
        do {
            let r = try daemonRequest(["type": "get_state"])
            let snap = r["snapshot"] as? [String: Any] ?? [:]
            let agg = snap["aggregate"] as? [String: Any] ?? snap
            mode = agg["mode"] as? String ?? "unknown"
            // App/Sitzung beendet (SessionEnd) meldet der Dienst als "completed": das ist kein Fertig
            if mode == "completed", ((agg["representative"] as? [String: Any])?["event_name"] as? String) == "SessionEnd" { mode = "idle_ready" }
            let rep = agg["representative"] as? [String: Any] ?? [:]
            provider = (rep["provider"] as? String) ?? ""
            let prio = ["blocked_error": 7, "waiting_for_input": 6, "tool_running": 5, "long_task_progress": 4,
                        "working": 3, "completed": 2, "idle_ready": 1]
            var g: [String: (mode: String, key: String, rank: Int, upd: String)] = [:]
            var rd: [String: (key: String, upd: String)] = [:]
            for row in snap["statuses"] as? [[String: Any]] ?? [] {
                if row["stale"] as? Bool == true { continue }
                let name = theme(for: (row["provider"] as? String) ?? "").name
                var m = (row["mode"] as? String) ?? "unknown"
                if m == "completed" && (row["event_name"] as? String) == "SessionEnd" { m = "idle_ready" }
                let r = prio[m] ?? 0
                let upd = (row["updated_at"] as? String) ?? ""
                let key = "\(row["session_id"] ?? "")|\(upd)"
                if m == "completed" && upd > (rd[name]?.upd ?? "") { rd[name] = (key, upd) }
                if let cur = g[name], cur.rank > r || (cur.rank == r && cur.upd >= upd) { continue }
                g[name] = (m, key, r, upd)
            }
            groups = g.mapValues { ($0.mode, $0.key) }
            rowDone = rd.mapValues { $0.key }
            doneKey = mode == "completed" ? "\(rep["session_id"] ?? "")|\(rep["updated_at"] ?? "")" : nil
            targets = (r["devices"] as? [[String: Any]] ?? []).compactMap { d in
                guard let t = d["target"] as? String else { return nil }
                return ((d["device_id"] as? String) ?? (d["root"] as? String) ?? "", t)
            }
            if !daemonOK { log("SidePulse-Daemon verbunden, \(targets.count) Geraet(e)"); markLostWrite() }
            daemonOK = true
        } catch {
            if daemonOK { log("SidePulse-Daemon nicht erreichbar: \(error)") }
            daemonOK = false
            targets = []
            mode = "unknown"
        }
        return daemonOK
    }

    private let writeQueue = DispatchQueue(label: "sidepulse-dock.write")
    private let writeLock = NSLock()
    private var pendingWrite: (String, Double, [(id: String, target: String)])?
    private var writeBusy = false

    func write(_ program: String, hold: Double) {
        if !isService && hold > 0 { demoHoldUntil = max(demoHoldUntil, Date().addingTimeInterval(min(hold, 30))) }
        // so, wie es auf der SidePulse ankommt (mit Helligkeitszeile), fuer die Reflexion
        let deviceText = targets.first.map { withBrightness(program, brightness(for: $0.id)) } ?? program
        if isService {
            LedMirror.shared.wrote(deviceText)
        } else {
            DistributedNotificationCenter.default().postNotificationName(mirrorNote, object: nil,
                userInfo: ["p": deviceText], deliverImmediately: true)
        }
        // im Dienst im Hintergrund senden (ein haengender Daemon blockiert sonst die Bildschirm-Reflexion);
        // staut es sich, zaehlt nur der neueste Befehl
        if isService && !targets.isEmpty {
            writeLock.lock()
            pendingWrite = (program, hold, targets)
            let start = !writeBusy; writeBusy = true
            writeLock.unlock()
            if start {
                writeQueue.async { [self] in
                    while true {
                        writeLock.lock()
                        guard let w = pendingWrite else { writeBusy = false; writeLock.unlock(); return }
                        pendingWrite = nil
                        writeLock.unlock()
                        send(w.0, hold: w.1, targets: w.2)
                    }
                }
            }
            return
        }
        send(program, hold: hold, targets: targets)
    }

    private func send(_ program: String, hold: Double, targets: [(id: String, target: String)]) {
        if targets.isEmpty {
            // Ohne Daemon: direkt auf die Karte schreiben
            let vols = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
            for v in vols where v.hasPrefix("SidePulse") {
                try? (program + "\n").write(toFile: "/Volumes/\(v)/LEDS.LED", atomically: false, encoding: .utf8)
            }
            return
        }
        for t in targets {
            do {
                _ = try daemonRequest(["type": "write_led", "program": withBrightness(program, brightness(for: t.id)),
                                       "target": t.target, "hold_seconds": hold], timeout: 2)
            } catch {
                // Fehler hoechstens alle 30 s ins Log (sonst flutet z. B. ein haengendes Geraet das Log)
                markLostWrite()
                writeErrors += 1
                if Date().timeIntervalSince(lastWriteErrorLog) > 30 {
                    log("write_led fehlgeschlagen (\(writeErrors)x): \(error)"); lastWriteErrorLog = Date(); writeErrors = 0
                }
            }
        }
    }
}

// MARK: - Wer nimmt gerade auf? -----------------------------------------------

func processName(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? (String(cString: buf) as NSString).lastPathComponent : ""
}

func parentPID(_ pid: pid_t) -> pid_t {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : 0
}

func audioU32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var v: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr ? v : nil
}

func audioPID(_ obj: AudioObjectID) -> pid_t? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var v: pid_t = 0
    var size = UInt32(MemoryLayout<pid_t>.size)
    return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr ? v : nil
}

func audioBundleID(_ obj: AudioObjectID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var ref: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &ref) == noErr, let r = ref else { return "" }
    return r.takeRetainedValue() as String
}

/// Audio-Prozesse mit Zwischenspeicher: Liste, Bundle-ID und PID aendern sich selten (Core Audio meldet neue/beendete
/// Prozesse per Listener, zur Sicherheit alle 2 s neu). Nur die billigen An/Aus-Flags werden weiter direkt gelesen.
final class AudioProcs {
    struct P { let id: AudioObjectID; let bundle: String; let pid: pid_t? }
    static let shared = AudioProcs()
    private var list: [P] = []
    private var dirty = true, lastRefresh = 0.0

    private init() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            self?.dirty = true
        }
    }
    func current() -> [P] {
        let t = Date().timeIntervalSince1970
        if dirty || t - lastRefresh >= 2.0 {
            dirty = false; lastRefresh = t
            let old = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            list = audioObjectIDs().map { id in old[id] ?? P(id: id, bundle: audioBundleID(id), pid: audioPID(id)) }
        }
        return list
    }
}

/// Laeuft irgendein Eingabegeraet (Mikrofon)? Eine Abfrage je Geraet statt eine je Prozess; nur dann lohnt die Prozesssuche.
var inputDevices: [AudioObjectID] = [], inputDevicesAt = 0.0
func anyInputRunning() -> Bool {
    let t = Date().timeIntervalSince1970
    if t - inputDevicesAt > 5 {
        inputDevicesAt = t
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var devs: [AudioObjectID] = []
        if AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 {
            devs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            if AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &devs) != noErr { devs = [] }
        }
        inputDevices = devs.filter { d in
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                               mElement: kAudioObjectPropertyElementMain)
            var sz: UInt32 = 0
            return AudioObjectGetPropertyDataSize(d, &a, 0, nil, &sz) == noErr && sz > 0
        }
        if inputDevices.isEmpty { return true }   // unbekannt: lieber suchen
    }
    return inputDevices.contains { audioU32($0, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 }
}

/// Prozesskette (Bundle < Name < Elternprozesse) je PID, aendert sich nicht
var chainCache: [pid_t: [String]] = [:]
func recordingMatch(names: [String], any: Bool) -> String? {
    guard anyInputRunning() else { return nil }
    let me = getpid()
    for p in AudioProcs.shared.current() {
        guard let pid = p.pid, pid != me, audioU32(p.id, kAudioProcessPropertyIsRunningInput) == 1 else { continue }
        let chain = chainCache[pid] ?? {
            var c = [p.bundle.lowercased()], q = pid
            for _ in 0..<7 where q > 1 { c.append(processName(q).lowercased()); q = parentPID(q) }
            if chainCache.count > 200 { chainCache.removeAll() }
            chainCache[pid] = c; return c
        }()
        let desc = chain.filter { !$0.isEmpty }.joined(separator: " < ")
        if any || chain.contains(where: { c in !c.isEmpty && names.contains(where: { c.contains($0) }) }) { return desc }
    }
    return nil
}

// MARK: - Pegel ----------------------------------------------------------------

final class Meter {
    let engine = AVAudioEngine()
    /// Start/Stopp laufen auf einer eigenen Queue: AVAudioEngine kann blockieren (z. B. waehrend macOS
    /// nach der Mikrofon-Erlaubnis fragt), der Haupt-Timer darf davon nie haengen.
    private let queue = DispatchQueue(label: "sidepulse-dock.meter")
    private let lock = NSLock()
    private var rmsDB: Float = -120
    private var wanted = false, active = false
    var db: Float { lock.lock(); defer { lock.unlock() }; return rmsDB }
    var running: Bool { lock.lock(); defer { lock.unlock() }; return wanted }

    func start() {
        lock.lock(); if wanted { lock.unlock(); return }; wanted = true; lock.unlock()
        queue.async { [self] in
            guard !active, running else { return }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else { log("kein Mikrofon-Eingang"); return }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
                guard let self, let ch = buf.floatChannelData else { return }
                let n = Int(buf.frameLength)
                guard n > 0 else { return }
                var sum: Float = 0
                for i in 0..<n { sum += ch[0][i] * ch[0][i] }
                let v = 20 * log10(max(sqrt(sum / Float(n)), 1e-7))
                self.lock.lock(); self.rmsDB = v; self.lock.unlock()
            }
            do { try engine.start(); active = true } catch {
                input.removeTap(onBus: 0)
                log("Mikrofon nicht startbar: \(error)")
            }
            if !running { stopNow() }   // inzwischen wieder abgeschaltet
        }
    }

    private func stopNow() {
        guard active else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        active = false
    }

    func stop() {
        lock.lock(); wanted = false; rmsDB = -120; lock.unlock()
        queue.async { [self] in if !running { stopNow() } }
    }
}

// MARK: - Equalizer: Apple Music abgreifen ---------------------------------------

/// 10 ms Audio: RMS je Band (0 Bass, 1 Gesamt, 2 150-400, 3 400-1000, 4 1000-2500, 5 2500-6000, 6 ueber 6000 Hz)
struct Hop { static let bands = 7; var v: [Double] }

/// Sammelt Pegel und Bassenergie aus dem Audio-Thread; der Timer holt sie alle ~70 ms ab.
final class AudioAnalyzer {
    private let lock = NSLock()
    private var sumSq = 0.0, bassSq = 0.0, peak = 0.0, count = 0
    private var lp1 = 0.0, lp2 = 0.0
    // 10-ms-Haeppchen fuer die Takterkennung (RMS je Frequenzband); nur der Audio-Thread fasst hopAcc/hopN/fl an
    private var hopAcc = [Double](repeating: 0, count: Hop.bands), hopN = 0, hops: [Hop] = []
    private var fl = [Double](repeating: 0, count: 5)   // einpolige Tiefpaesse 150, 400, 1000, 2500, 6000 Hz

    func feed(_ list: UnsafeMutableAudioBufferListPointer, sampleRate: Double) {
        guard list.count > 0, list[0].mNumberChannels > 0, let _ = list[0].mData else { return }
        let frames = Int(list[0].mDataByteSize) / 4 / Int(list[0].mNumberChannels)
        guard frames > 0 else { return }
        var totalCh = 0
        for b in list { totalCh += Int(b.mNumberChannels) }
        let a = 1 - exp(-2 * Double.pi * 150 / max(8000, sampleRate))   // Tiefpass ~150 Hz (2x einpolig)
        var s = 0.0, bs = 0.0, pk = 0.0, l1 = lp1, l2 = lp2
        let hopLen = max(1, Int(sampleRate / 100)); var newHops: [Hop] = []
        let fc = [150.0, 400, 1000, 2500, 6000].map { 1 - exp(-2 * Double.pi * $0 / max(8000, sampleRate)) }
        var f0 = fl[0], f1 = fl[1], f2 = fl[2], f3 = fl[3], f4 = fl[4]
        for f in 0..<frames {
            var v: Float = 0
            for b in list {
                guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let nc = Int(b.mNumberChannels)
                if (f + 1) * nc * 4 > Int(b.mDataByteSize) { continue }
                for c in 0..<nc { v += d[f * nc + c] }
            }
            let x = Double(v) / Double(totalCh)
            l1 += a * (x - l1); l2 += a * (l1 - l2)
            s += x * x; bs += l2 * l2; pk = max(pk, abs(x))
            f0 += fc[0] * (x - f0); f1 += fc[1] * (x - f1); f2 += fc[2] * (x - f2); f3 += fc[3] * (x - f3); f4 += fc[4] * (x - f4)
            // Baender: Bass, Gesamt, 150-400, 400-1000, 1000-2500, 2500-6000 (Clap/Snare), ueber 6000 (Becken)
            let m1 = f1 - f0, m2 = f2 - f1, m3 = f3 - f2, m4 = f4 - f3, hi = x - f4
            hopAcc[0] += l2 * l2; hopAcc[1] += x * x; hopAcc[2] += m1 * m1; hopAcc[3] += m2 * m2
            hopAcc[4] += m3 * m3; hopAcc[5] += m4 * m4; hopAcc[6] += hi * hi; hopN += 1
            if hopN >= hopLen {
                newHops.append(Hop(v: hopAcc.map { sqrt($0 / Double(hopN)) }))
                for i in 0..<Hop.bands { hopAcc[i] = 0 }; hopN = 0
            }
        }
        fl = [f0, f1, f2, f3, f4]
        lock.lock()
        lp1 = l1; lp2 = l2
        hops.append(contentsOf: newHops); if hops.count > 1000 { hops.removeFirst(hops.count - 1000) }
        sumSq += s; bassSq += bs; peak = max(peak, pk); count += frames
        lock.unlock()
    }

    /// (RMS, Bass-RMS, Spitze, Anzahl Samples) seit dem letzten Abholen
    func take() -> (rms: Double, bass: Double, peak: Double, n: Int, hops: [Hop]) {
        lock.lock(); let h = hops; defer { sumSq = 0; bassSq = 0; peak = 0; count = 0; hops = []; lock.unlock() }
        guard count > 0 else { return (0, 0, 0, 0, h) }
        return (sqrt(sumSq / Double(count)), sqrt(bassSq / Double(count)), peak, count, h)
    }
}

func audioObjectIDs() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

let musicBundle = "com.apple.Music", spotifyBundle = "com.spotify.client"
/// Player, dessen Ton der Equalizer abgreift: der zuletzt gestartete (Apple Music oder Spotify)
var activePlayer = musicBundle
func playerName(_ b: String) -> String { b == spotifyBundle ? "Spotify" : "Apple Music" }
/// Core-Audio-Prozessobjekte eines Players (App selbst und evtl. Helfer)
func playerAudioObjects(_ bundle: String) -> [AudioObjectID] {
    AudioProcs.shared.current().filter { $0.bundle.lowercased().hasPrefix(bundle.lowercased()) }.map { $0.id }
}
func musicAudioObjects() -> [AudioObjectID] { playerAudioObjects(activePlayer) }

func defaultOutputUID() -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var dev = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr else { return nil }
    addr.mSelector = kAudioDevicePropertyDeviceUID
    var ref: Unmanaged<CFString>?
    size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &ref) == noErr, let r = ref else { return nil }
    return r.takeRetainedValue() as String
}

/// Wiedergabe-Zustand von Apple Music und Spotify: Mitteilungen "com.apple.Music.playerInfo" bzw.
/// "com.spotify.client.PlaybackStateChanged" + Prozess/Audio-Ausgabe. Es zaehlt der Player, der zuletzt losgespielt hat.
final class MusicWatcher {
    private(set) var states: [String: String] = [:]   // Bundle -> Playing | Paused | Stopped
    var notifState: String? { states[activePlayer] }
    private(set) var trackKey: String?
    /// neuer Track (Kennung, Anzeigename, Genre, Laenge in s); Spotify liefert kein Genre ("")
    var onTrack: ((String, String, String, Double) -> Void)?
    init() {
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] n in
            let ui = n.userInfo ?? [:]
            let name = ui["Name"] as? String ?? "", artist = ui["Artist"] as? String ?? ""
            let pid = ui["PersistentID"].map { "\($0)" } ?? ""
            self?.handle(musicBundle, state: ui["Player State"] as? String, key: pid.isEmpty ? "\(artist)|\(name)" : pid,
                         name: name, artist: artist, genre: ui["Genre"] as? String ?? "",
                         len: ((ui["Total Time"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        }
        dn.addObserver(forName: Notification.Name("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { [weak self] n in
            let ui = n.userInfo ?? [:]
            let name = ui["Name"] as? String ?? "", artist = ui["Artist"] as? String ?? ""
            let tid = ui["Track ID"] as? String ?? ""
            self?.handle(spotifyBundle, state: ui["Player State"] as? String, key: tid.isEmpty ? "\(artist)|\(name)" : tid,
                         name: name, artist: artist, genre: "",
                         len: ((ui["Duration"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        }
    }
    private func handle(_ bundle: String, state st: String?, key: String, name: String, artist: String, genre: String, len: Double) {
        if let st, st != states[bundle] { log("\(playerName(bundle)): \(st)") }
        states[bundle] = st
        guard st == "Playing" else { return }
        if bundle != activePlayer { activePlayer = bundle; log("Equalizer folgt jetzt \(playerName(bundle))") }
        if key != "|", key != trackKey {
            trackKey = key
            onTrack?(key, artist.isEmpty ? name : "\(artist) - \(name)", genre, len)
        }
    }
    func running(_ b: String) -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: b).isEmpty }
    var appRunning: Bool { running(activePlayer) }
    func playing(objects: [AudioObjectID]) -> Bool {
        if !appRunning { states[activePlayer] = nil }
        if appRunning, let st = notifState { if st == "Playing" { return true } }
        else if appRunning, objects.contains(where: { audioU32($0, kAudioProcessPropertyIsRunningOutput) == 1 }) { return true }
        // der aktive Player spielt nicht: spielt der andere? (z. B. ohne Mitteilung, weil er schon vor dem Start lief)
        for b in [musicBundle, spotifyBundle] where b != activePlayer && running(b) {
            let other = states[b].map { $0 == "Playing" }
                ?? playerAudioObjects(b).contains { audioU32($0, kAudioProcessPropertyIsRunningOutput) == 1 }
            if other { activePlayer = b; log("Equalizer folgt jetzt \(playerName(b))"); return true }
        }
        return false
    }
}

/// Fallback, falls der Core-Audio-Tap nicht geht: Audio von Music per ScreenCaptureKit
final class SCKAudio: NSObject, SCStreamOutput, SCStreamDelegate {
    let analyzer: AudioAnalyzer
    var stream: SCStream?
    let queue = DispatchQueue(label: "sidepulse-dock.sck", qos: .userInteractive)
    init(analyzer: AudioAnalyzer) { self.analyzer = analyzer }

    func start() {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            guard let content, let display = content.displays.first else {
                log("ScreenCaptureKit: kein Zugriff (\(error?.localizedDescription ?? "?")); Bildschirm- & Systemaudioaufnahme erlauben"); return
            }
            guard let app = content.applications.first(where: { $0.bundleIdentifier == activePlayer }) else {
                log("ScreenCaptureKit: \(playerName(activePlayer)) nicht gefunden"); return
            }
            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true; cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = 48000; cfg.channelCount = 2
            cfg.width = 2; cfg.height = 2; cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let s = SCStream(filter: SCContentFilter(display: display, including: [app], exceptingWindows: []),
                             configuration: cfg, delegate: self)
            do { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.queue) } catch {
                log("ScreenCaptureKit: \(error)"); return
            }
            s.startCapture { err in log(err.map { "ScreenCaptureKit-Start fehlgeschlagen: \($0)" } ?? "Audio per ScreenCaptureKit") }
            self.stream = s
        }
    }
    func stop() { stream?.stopCapture(completionHandler: nil); stream = nil }
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        try? sb.withAudioBufferList { list, _ in analyzer.feed(list, sampleRate: 48000) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { log("ScreenCaptureKit gestoppt: \(error)"); self.stream = nil }
}

/// Hoert bei Apple Music mit (nur lesen: muteBehavior .unmuted, die Musik bleibt immer hoerbar).
final class MusicTap {
    let analyzer = AudioAnalyzer()
    var label = "Apple Music"
    var global = false   // true: alles Systemaudio (nur fuer die Berechtigungspruefung)
    private(set) var processes: [AudioObjectID] = []
    private var tapID = AudioObjectID(kAudioObjectUnknown), aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var sck: SCKAudio?
    private let queue = DispatchQueue(label: "sidepulse-dock.tap", qos: .userInteractive)
    var running: Bool { procID != nil || sck != nil }

    func start(processes objs: [AudioObjectID]) {
        stop()
        processes = objs
        if !global { label = playerName(activePlayer) }
        if startTap(objs) { log("Audio-Tap auf \(label) laeuft"); return }
        stopTap()
        log("Equalizer: Core-Audio-Tap geht nicht, versuche ScreenCaptureKit")
        let s = SCKAudio(analyzer: analyzer); sck = s; s.start()
    }

    private func startTap(_ objs: [AudioObjectID]) -> Bool {
        guard global || !objs.isEmpty else { return false }
        let desc = global ? CATapDescription(stereoGlobalTapButExcludeProcesses: []) : CATapDescription(stereoMixdownOfProcesses: objs)
        desc.uuid = UUID(); desc.muteBehavior = .unmuted; desc.isPrivate = true; desc.name = "SidePulse Dock EQ"
        var st = AudioHardwareCreateProcessTap(desc, &tapID)
        guard st == noErr else { log("AudioHardwareCreateProcessTap: \(st)"); return false }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        st = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        guard st == noErr, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else {
            log("Tap-Format unbrauchbar (\(st), flags \(asbd.mFormatFlags), \(asbd.mBitsPerChannel) bit)"); return false
        }
        var agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SidePulse Dock EQ",
            kAudioAggregateDeviceUIDKey: "sidepulse-dock-eq-" + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        if let out = defaultOutputUID() {
            agg[kAudioAggregateDeviceMainSubDeviceKey] = out
            agg[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: out]]
        }
        st = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID)
        guard st == noErr else { log("AudioHardwareCreateAggregateDevice: \(st)"); return false }
        let sr = asbd.mSampleRate, an = analyzer
        st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, queue) { _, inData, _, _, _ in
            an.feed(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData)), sampleRate: sr)
        }
        guard st == noErr, let p = procID else { log("AudioDeviceCreateIOProcID: \(st)"); procID = nil; return false }
        st = AudioDeviceStart(aggID, p)
        guard st == noErr else { log("AudioDeviceStart: \(st)"); return false }
        return true
    }

    private func stopTap() {
        if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p) }
        procID = nil
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
        aggID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    func stop() {
        stopTap()
        sck?.stop(); sck = nil
        processes = []
        _ = analyzer.take()
    }
}

// MARK: - Equalizer: Darstellung --------------------------------------------------

/// Symmetrisch von der Mitte nach aussen: Ring 0 = LED 3+4, 1 = 2+5, 2 = 1+6, 3 = 0+7.
/// Takterkennung aus 10-ms-Haeppchen: Tempo per Autokorrelation, Beat-Uhr per Kammfilter nachgefuehrt,
/// die "1" ist die Taktposition mit dem kraeftigsten Bass-Einsatz.
final class BeatTracker {
    let rate = 100.0
    var onset: [Double] = [], sb = 0.0, sbHist = [Double](repeating: 0, count: 3), sf = 0.0, sfPrev = 0.0
    var period = 0.0, conf = 0.0, confAvg = 0.0, cand = 0.0, candHits = 0
    var nextBeat: Date?, beatIdx = 0, bar = 0, stableBeats = 0, down = 0, lastBarBeat = -10
    var posStrength = [Double](repeating: 0, count: 4)
    // Downbeat ("1"): Clap/Snare liegt auf 2 und 4, Harmonie-/Klangwechsel und Becken auf der 1, Anker (Drop) setzt hart
    var clapS = [Double](repeating: 0, count: 4), novS = [Double](repeating: 0, count: 4), crashS = [Double](repeating: 0, count: 4)
    var clapOn: [Double] = [], hiOn: [Double] = [], bandLog: [[Double]] = [], hopTotal = 0
    var sc = 0.0, scHist = [Double](repeating: 0, count: 3), sh = 0.0, shHist = [Double](repeating: 0, count: 3)
    var beatHops: [Int] = []   // absolute Hop-Nummern der letzten Schlaege
    var backbeatSure = 0.0, downSure = 0.0
    var lastAnalysis = Date.distantPast
    var bpm: Double { period > 0 ? 60 * rate / period : 0 }
    var locked: Bool { period > 0 && confAvg > 0.08 && stableBeats >= 8 }
    func resetBars() { bar = 0 }
    func reset() { onset = []; period = 0; conf = 0; nextBeat = nil; stableBeats = 0; candHits = 0; posStrength = [0, 0, 0, 0]; bar = 0 }
    /// neuer Track: Taktwissen abschwaechen (AutoMix gleicht Tempo an, aber nicht unbedingt die Takt-Eins)
    func newTrack() { bar = 0; phraseBase = 1; barHops = []; for i in 0..<4 { clapS[i] *= 0.3; novS[i] *= 0.3; crashS[i] *= 0.3; phraseS[i] = 0 } }
    /// Anker: dieser Schlag ist sicher eine "1" (z. B. Bass kommt nach dem Break zurueck)
    func anchor(_ idx: Int) {
        down = ((idx % 4) + 4) % 4
        if lastBarBeat != idx { bar += 1; lastBarBeat = idx; barHops.append(beatHops.last ?? hopTotal); if barHops.count > 3 { barHops.removeFirst() } }
        phraseBase = bar; anchorBar = bar   // Einsatz nach Build-up/Break = Takt 1 der Phrase
    }
    // Phrasen (4/16 Takte): Takt 1 = Bass-Einsatz nach Break (Anker), sonst der Takt mit dem groessten Klangwechsel
    var barHops: [Int] = [], phraseS = [Double](repeating: 0, count: 4), phraseBase = 1, anchorBar = -100
    /// 0 = erster Takt einer 4er-Phrase; strong = erster Takt einer 16er-Phrase
    func phrase(_ b: Int) -> (pos: Int, strong: Bool) {
        let d = b - phraseBase
        return (((d % 4) + 4) % 4, ((d % 16) + 16) % 16 == 0)
    }
    private func meanBands(_ a: Int, _ b: Int) -> [Double]? {
        var m = [0.0, 0, 0, 0], n = 0.0
        for h in a..<max(a, b) { let i = h - (hopTotal - bandLog.count); if i >= 0 && i < bandLog.count { for k in 0..<4 { m[k] += bandLog[i][k] }; n += 1 } }
        return n > 0 ? m.map { $0 / n } : nil
    }
    private func newBar(_ hop: Int) {
        barHops.append(hop); if barHops.count > 3 { barHops.removeFirst() }
        guard barHops.count == 3, barHops[0] < barHops[1], barHops[1] < barHops[2], let before = meanBands(barHops[0], barHops[1]), let after = meanBands(barHops[1], barHops[2]) else { return }
        let nov = (0..<4).reduce(0.0) { $0 + abs(before[$1] - after[$1]) }
        let prevBar = bar - 1
        for i in 0..<4 { phraseS[i] *= 0.95 }
        phraseS[((prevBar % 4) + 4) % 4] += nov
        // Phrasenanfang verschieben, wenn ein anderer Takt-Platz klar mehr Klangwechsel hat (nicht kurz nach einem Anker)
        let cur = ((phraseBase % 4) + 4) % 4
        let top = phraseS.indices.max { phraseS[$0] < phraseS[$1] } ?? cur
        if top != cur && phraseS[top] > 1.4 * phraseS[cur] && bar - anchorBar > 32 {
            var nb = phraseBase + ((top - cur) % 4 + 4) % 4; if nb - phraseBase > 2 { nb -= 4 }
            phraseBase = nb
        }
    }
    private func at(_ arr: [Double], _ absHop: Int) -> Double? {
        let i = absHop - (hopTotal - arr.count); return i >= 0 && i < arr.count ? arr[i] : nil
    }
    private func peakNear(_ arr: [Double], _ absHop: Int) -> Double {
        var m = 0.0; for h in (absHop - 3)...(absHop + 4) { if let v = at(arr, h) { m = max(m, v) } }; return m
    }
    private func norm(_ a: [Double]) -> [Double] { let t = a.reduce(0, +); return t > 1e-9 ? a.map { $0 / t } : [0.25, 0.25, 0.25, 0.25] }
    /// Position (0..3, bezogen auf beatIdx % 4), die am ehesten die "1" ist, und wie sicher (Verhaeltnis zum Zweitbesten)
    private func downbeatGuess() -> (Int, Double) {
        let c = norm(clapS), nv = norm(novS), cr = norm(crashS)
        // Backbeat-Paar {p, p+2}: dort Clap/Snare
        let pairA = c[0] + c[2], pairB = c[1] + c[3]
        var score = [Double](repeating: 0, count: 4)
        for i in 0..<4 { score[i] = nv[i] + 0.6 * cr[i] }
        let backSure = max(pairA, pairB) / max(1e-9, min(pairA, pairB))
        if backSure > 1.3 {
            // die 1 ist der Schlag vor der 2: Clap auf Platz {0,2} -> 1 auf {3,1}, Clap auf {1,3} -> 1 auf {0,2}
            let ones = pairA > pairB ? [3, 1] : [0, 2]
            for i in 0..<4 where !ones.contains(i) { score[i] = -1 }
        }
        backbeatSure = backSure
        let order = score.indices.sorted { score[$0] > score[$1] }
        return (order[0], score[order[0]] / max(1e-9, score[order[1]]))
    }

    /// gibt fuer jeden Schlag seit dem letzten Aufruf (Position im Takt 0..3, Taktnummer) zurueck
    var lastHopAt = Date.distantPast
    func feed(_ hops: [Hop], now: Date) -> [(Int, Int, Int)] {
        // kein Audio (Pause, Tap neu): Beat-Uhr anhalten, sonst laufen Schlaege ohne Daten weiter
        if hops.isEmpty {
            if now.timeIntervalSince(lastHopAt) > 0.5 && nextBeat != nil { nextBeat = nil; beatHops = []; barHops = [] }
            return []
        }
        lastHopAt = now
        for h in hops {
            let lb = log(h.v[0] + 1e-4), lf = log(h.v[1] + 1e-4)
            sb = 0.5 * sb + 0.5 * lb; sf = 0.5 * sf + 0.5 * lf
            // Clap/Snare (1-6 kHz) und Becken (> 6 kHz): Einsaetze
            let lc = log(h.v[4] + h.v[5] + 1e-5), lh = log(h.v[6] + 1e-5)
            sc = 0.5 * sc + 0.5 * lc; sh = 0.5 * sh + 0.5 * lh
            let co = max(0, sc - scHist[0])
            clapOn.append(co); hiOn.append(max(0, sh - shHist[0]))
            // Tempo-Einsaetze: Bass (Kick) vor allem, Clap/Snare stuetzt den echten Schlag gegen synkopische Basslinien
            let o = 0.6 * max(0, sb - sbHist[0]) + 0.2 * max(0, sf - sfPrev) + 0.3 * co
            sbHist.removeFirst(); sbHist.append(sb); sfPrev = sf
            onset.append(o)
            scHist.removeFirst(); scHist.append(sc); shHist.removeFirst(); shHist.append(sh)
            // Klangfarbe fuer Harmonie-/Basslinienwechsel: Bass und Mitten (log)
            bandLog.append([h.v[0], h.v[2], h.v[3], h.v[4]].map { log($0 + 1e-5) })
            hopTotal += 1
        }
        if onset.count > 800 { onset.removeFirst(onset.count - 800) }
        if clapOn.count > 800 { clapOn.removeFirst(clapOn.count - 800); hiOn.removeFirst(hiOn.count - 800); bandLog.removeFirst(bandLog.count - 800) }
        if onset.count >= 400 && now.timeIntervalSince(lastAnalysis) >= 0.5 { lastAnalysis = now; analyze(now) }
        var out: [(Int, Int, Int)] = []
        guard period > 0 else { return out }
        while let nb = nextBeat, now >= nb {
            nextBeat = nb.addingTimeInterval(period / rate)
            beatIdx += 1
            let slot = beatIdx % 4
            let bh = max(hopTotal - 1 - Int((now.timeIntervalSince(nb) * rate).rounded()), (beatHops.last ?? -1) + 1)   // Hop dieses Schlags (monoton)
            beatHops.append(bh); if beatHops.count > 3 { beatHops.removeFirst() }
            for i in 0..<4 { clapS[i] *= 0.985; novS[i] *= 0.985; crashS[i] *= 0.985 }
            clapS[slot] += peakNear(clapOn, bh)
            crashS[slot] += pow(peakNear(hiOn, bh), 2)
            // Klangwechsel am vorigen Schlag: Mittel der Baender davor vs. danach
            if beatHops.count == 3, beatHops[0] < beatHops[1], beatHops[1] < beatHops[2] {
                let (h0, h1, h2) = (beatHops[0], beatHops[1], beatHops[2])
                var before = [0.0, 0, 0, 0], after = [0.0, 0, 0, 0], nb0 = 0.0, na = 0.0
                for h in h0..<h1 { let i = h - (hopTotal - bandLog.count); if i >= 0 && i < bandLog.count { for k in 0..<4 { before[k] += bandLog[i][k] }; nb0 += 1 } }
                for h in h1..<h2 { let i = h - (hopTotal - bandLog.count); if i >= 0 && i < bandLog.count { for k in 0..<4 { after[k] += bandLog[i][k] }; na += 1 } }
                if nb0 > 0 && na > 0 {
                    let nov = (0..<4).reduce(0.0) { $0 + abs(before[$1] / nb0 - after[$1] / na) }
                    novS[(beatIdx - 1) % 4] += nov
                }
            }
            // die "1" wechselt nur, wenn die Hinweise klar fuer eine andere Position sprechen
            let (guess, sure) = downbeatGuess()
            downSure = sure
            if guess != down && sure > 1.35 { down = guess }
            let pos = ((beatIdx - down) % 4 + 4) % 4
            if pos == 0 && beatIdx - lastBarBeat >= 3 { bar += 1; lastBarBeat = beatIdx; newBar(bh) }
            if confAvg > 0.08 { stableBeats += 1 } else { stableBeats = 0 }
            out.append((lastBarBeat == beatIdx ? 0 : max(1, pos), bar, beatIdx))   // 0 = neue "1"
        }
        return out
    }

    private func analyze(_ now: Date) {
        let n = onset.count
        let mean = onset.reduce(0, +) / Double(n)
        let x = onset.map { $0 - mean }
        let e0 = x.reduce(0) { $0 + $1 * $1 } / Double(n)
        guard e0 > 1e-9 else { conf = 0; return }
        let minL = Int(rate * 60 / 180), maxL = Int(rate * 60 / 75)
        func acf(_ l: Int) -> Double {
            guard l < n else { return 0 }
            var s = 0.0; for i in l..<n { s += x[i] * x[i - l] }; return s / Double(n - l)
        }
        var best = 0, bestScore = -Double.infinity, ac = [Int: Double]()
        for l in (minL - 1)...(maxL + 1) { ac[l] = acf(l) }
        for l in minL...maxL {
            let bpmL = 60 * rate / Double(l)
            // Vorliebe fuer ~122 BPM, damit 2/3- oder halbes Tempo (Synkopen) nicht gewinnt; Vielfache stuetzen den echten Schlag
            let w = exp(-0.5 * pow(log2(bpmL / 122) / 0.6, 2))
            let score = (ac[l]! + 0.5 * acf(2 * l) + 0.25 * acf(4 * l)) * w
            if score > bestScore { bestScore = score; best = l }
        }
        let a = ac[best - 1]!, b = ac[best]!, c = ac[best + 1]!
        let den = a - 2 * b + c
        let newP = Double(best) + (abs(den) > 1e-12 ? max(-0.5, min(0.5, 0.5 * (a - c) / den)) : 0)
        conf = b / e0; confAvg += (conf - confAvg) * 0.2
        if period == 0 { period = newP }
        else if abs(newP - period) / period < 0.05 { period += (newP - period) * 0.25; candHits = 0 }
        else if abs(newP - cand) / max(cand, 1) < 0.05 {
            // Tempowechsel nur, wenn das neue Tempo laenger klar ist; verwandte Tempi (2/3, 3/2, halb, doppelt)
            // entstehen oft im Breakdown ohne Kick und brauchen viel laenger
            candHits += 1
            let r = newP / period
            let related = [2.0 / 3, 1.5, 0.5, 2].contains { abs(r / $0 - 1) < 0.05 }
            // verwandte Tempi nur dann streng, wenn wir schon laenger sauber im Groove sind
            if candHits >= (related && stableBeats >= 32 ? 24 : 6) && conf > 0.2 { period = newP; candHits = 0; stableBeats = 0 }
        }
        else { cand = newP; candHits = 1 }
        // Phase: Kammfilter ueber die letzten ~4 s
        let P = period, span = min(n, 400)
        var bestPhi = 0, bestS = -1.0
        for phi in 0..<Int(P.rounded()) {
            var s = 0.0, k = 0.0
            while true {
                let idx = n - 1 - phi - Int((k * P).rounded())
                if idx < n - span || idx < 1 { break }
                s += max(onset[idx], onset[idx - 1], idx + 1 < n ? onset[idx + 1] : 0); k += 1
            }
            if s > bestS { bestS = s; bestPhi = phi }
        }
        let lastBeat = now.addingTimeInterval(-Double(bestPhi) / rate)
        let per = P / rate
        if let nb = nextBeat {
            var err = nb.timeIntervalSince(lastBeat).truncatingRemainder(dividingBy: per)
            if err > per / 2 { err -= per } else if err < -per / 2 { err += per }
            nextBeat = nb.addingTimeInterval(-0.3 * err)
        } else {
            var t = lastBeat; while t <= now { t = t.addingTimeInterval(per) }; nextBeat = t
        }
    }
}

/// Lightshow Stufe 3: Genre (aus Apple Music) bestimmt die Intensitaet; Build-up = Bass faellt laenger weg,
/// Drop = Bass kommt danach zurueck -> kurzer Strobo im Takt. Kein Strobo am Trackanfang/-ende (AutoMix-Uebergang).
final class ShowDirector {
    enum Intensity: String { case calm = "ruhig", accents = "Akzente", full = "volle Show" }
    var intensity = Intensity.accents
    var trackStart = Date.distantPast, trackLen = 0.0
    var bassRef = 0.0, bassSum = 0.0, bassN = 0, lowBeats = 0, lastDrop = Date.distantPast, strobeBeats = 0

    static func intensity(for genre: String) -> Intensity {
        let g = genre.lowercased()
        let full = ["house", "techno", "garage", "dance", "edm", "electronic", "electronica", "trance", "drum", "dubstep", "bass", "club", "disco", "hardstyle", "breakbeat", "jungle"]
        let calm = ["ambient", "classical", "klassik", "jazz", "soundtrack", "score", "new age", "singer", "acoustic", "folk", "piano", "sleep", "meditation", "lounge", "chill"]
        if calm.contains(where: { g.contains($0) }) { return .calm }
        if full.contains(where: { g.contains($0) }) { return .full }
        return g.isEmpty ? .full : .accents   // ohne Genre (Spotify): volle Show
    }
    func newTrack(genre: String, length: Double, now: Date) {
        intensity = ShowDirector.intensity(for: genre); trackStart = now; trackLen = length
        lowBeats = 0; strobeBeats = 0
    }
    /// jedes Bild: Bass mitteln (fuer den Wert je Schlag)
    func frame(bass: Double) { bassSum += bass; bassN += 1 }
    var strobeAllowed: Bool {
        let t = Date().timeIntervalSince(trackStart)
        return lightShowOn && intensity == .full && t > 20 && (trackLen <= 0 || t < trackLen - 15)
            && Date().timeIntervalSince(lastDrop) > 30
    }
    /// je Schlag: drop = Strobo starten; anchor = Bass kommt nach dem Break zurueck (sicher eine "1")
    func beat(pos: Int, locked: Bool, eq: Equalizer, now: Date) -> (drop: Bool, anchor: Bool) {
        let b = bassN > 0 ? bassSum / Double(bassN) : 0; bassSum = 0; bassN = 0
        if b > bassRef { bassRef += (b - bassRef) * 0.3 } else { bassRef += (b - bassRef) * 0.01 }
        var drop = false, anchor = false
        if b < 0.4 * bassRef {
            lowBeats += 1
            if lowBeats == 16 { log("Lightshow: Build-up/Breakdown (Bass weg)") }
        } else {
            if lowBeats >= 8 && b > 0.65 * bassRef && locked { anchor = true }
            if lowBeats >= 16 && b > 0.65 * bassRef && locked && strobeAllowed { drop = true; lastDrop = now }
            lowBeats = 0
        }
        // Spannungsaufbau: ab 4 Takten ohne Bass langsam heller (nur bei voller Show)
        let target = intensity == .full ? max(0, min(1, Double(lowBeats - 16) / 32)) * min(1, eq.level * 1.5 + 0.2) : 0
        eq.riser += (target - eq.riser) * 0.5
        return (drop, anchor)
    }
}

/// Lightshow-Palette: Verlauf von der Mitte (Grundfarbe) nach aussen bis fast Weiss
struct EQPalette {
    var name: String, core: RGB, rings: [RGB], peak: RGB, bg: RGB
    var accent: RGB = (255, 235, 245)   // kurz auf der 1 eingeblendet (Komplementaer oder Weiss)
    static func blend(_ a: EQPalette, _ b: EQPalette, _ t: Double) -> EQPalette {
        EQPalette(name: t < 0.5 ? a.name : b.name, core: mix(a.core, b.core, t),
                  rings: (0..<3).map { mix(a.rings[$0], b.rings[$0], t) }, peak: mix(a.peak, b.peak, t), bg: mix(a.bg, b.bg, t),
                  accent: mix(a.accent, b.accent, t))
    }
    // Werte so, wie die LEDs sie zeigen (linear, kein Bildschirm-Gamma)
    static let all: [EQPalette] = [
        EQPalette(name: "Violett", core: (70, 6, 255), rings: [(220, 6, 235), (255, 30, 120), (255, 110, 175)], peak: (255, 225, 245), bg: (6, 0, 14), accent: (255, 235, 250)),
        EQPalette(name: "Ozean", core: (0, 12, 255), rings: [(0, 90, 255), (0, 190, 230), (130, 230, 255)], peak: (220, 245, 255), bg: (0, 2, 14), accent: (255, 140, 20)),
        EQPalette(name: "Glut", core: (255, 0, 6), rings: [(255, 35, 0), (255, 100, 0), (255, 180, 70)], peak: (255, 235, 190), bg: (14, 1, 0), accent: (120, 20, 255)),
        EQPalette(name: "Aurora", core: (0, 200, 40), rings: [(0, 235, 110), (30, 220, 200), (170, 255, 235)], peak: (225, 255, 245), bg: (0, 12, 4), accent: (255, 20, 180)),
        EQPalette(name: "Mitternacht", core: (120, 0, 255), rings: [(40, 20, 255), (0, 120, 255), (140, 215, 255)], peak: (225, 240, 255), bg: (6, 0, 16), accent: (255, 170, 30)),
        EQPalette(name: "Fuchsia-Gold", core: (255, 0, 150), rings: [(255, 15, 60), (255, 80, 8), (255, 165, 55)], peak: (255, 230, 170), bg: (14, 0, 6), accent: (0, 220, 200)),
        EQPalette(name: "Lagune", core: (0, 170, 200), rings: [(0, 80, 255), (110, 30, 255), (210, 120, 255)], peak: (240, 225, 255), bg: (0, 8, 12), accent: (255, 60, 40)),
        EQPalette(name: "Zitrus", core: (40, 230, 0), rings: [(140, 240, 0), (255, 190, 0), (255, 230, 130)], peak: (255, 245, 210), bg: (4, 12, 0), accent: (140, 0, 255)),
        EQPalette(name: "Rubin", core: (255, 0, 20), rings: [(255, 0, 80), (255, 30, 150), (255, 140, 210)], peak: (255, 230, 245), bg: (14, 0, 3), accent: (255, 230, 235)),
    ]
}

final class Equalizer {
    // Mitte = Grundfarbe, pulsiert im Takt; nach aussen der Verlauf der Palette, laute Spitzen ganz aussen fast Weiss.
    // Bei jedem neuen Track wechselt die Palette weich (Lightshow Stufe 1).
    var palFrom = EQPalette.all[0], palTo = EQPalette.all[0], palIndex = 0, palStart = Date.distantPast
    let palFade = 5.0
    // Stufe 3: Spannungsaufbau (0..1) und Strobo im Drop
    var riser = 0.0, strobing = false, flashUntil = Date.distantPast
    func palette(at now: Date) -> EQPalette {
        if !lightShowOn { return EQPalette.all[0] }   // Light Show aus: klassischer Equalizer (Lila/Magenta/Rosa/Weiss)
        let t = max(0, min(1, now.timeIntervalSince(palStart) / palFade))
        return t >= 1 ? palTo : EQPalette.blend(palFrom, palTo, t * t * (3 - 2 * t))
    }
    /// neuer Track: Palette per Track-Kennung waehlen (gleicher Song = gleiche Palette), nie zweimal dieselbe hintereinander
    @discardableResult func nextPalette(key: String, now: Date) -> EQPalette {
        let n = EQPalette.all.count
        var h: UInt64 = 1469598103934665603
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        var i = Int(h % UInt64(n))
        if i == palIndex { i = (i + 1 + Int((h >> 20) % UInt64(n - 1))) % n }
        palFrom = palette(at: now); palTo = EQPalette.all[i]; palIndex = i; palStart = now
        return palTo
    }
    static let ringOf = [3, 2, 1, 0, 0, 1, 2, 3]
    var gainDB = 0.0                 // Empfindlichkeit: + = empfindlicher (env SIDEPULSE_DOCK_EQ_GAIN)
    var env = 0.0, ref = 0.02, avgEnv = 0.01, bassEnv = 0.0, bassRef = 0.01, bassAvg = 0.0, beat = 0.0, level = 0.0, bassLevel = 0.0
    var lastBeat = Date.distantPast, peakUntil = Date.distantPast, prevLevel = 0.0
    var accent = 0.0                 // Akzent auf der 1 (0..1): sofort an, klingt gedaempft ab
    // ruhigere Huellkurven fuer Puls und Pegel, damit es innerhalb eines Pulses nicht flackert.
    // Rauf schnell (Takt bleibt scharf), runter gleichmaessig; kleine Zacken nach oben werden ignoriert.
    var sPulse = 0.0, sLevel = 0.0, sBass = 0.0
    func hitAccent(_ strength: Double) { accent = max(accent, strength) }
    var beats = 0

    func reset() { avgEnv = 0.01; env = 0; level = 0; beat = 0; bassAvg = 0; bassEnv = 0; bassLevel = 0; prevLevel = 0 }

    /// rms/bass: lineare Effektivwerte (0..1), dt: Sekunden seit dem letzten Bild
    func update(rms: Double, bass: Double, dt: Double, now: Date) {
        let g = pow(10, gainDB / 20), x = rms * g, b = bass * g
        // Huellkurve: Attack ~30 ms, Release ~250 ms
        env += (x - env) * (x > env ? 1 - exp(-dt / 0.03) : 1 - exp(-dt / 0.25))
        // Bezug fuer leise Passagen: folgt lauten Stellen sofort, sinkt langsam (~30 s)
        ref = max(env, ref * exp(-dt / 30), 0.004)
        avgEnv += (env - avgEnv) * (1 - exp(-dt / 3))
        // Pegel relativ zum Mittel der letzten Sekunden: aussen nur bei lauten Stellen (+4 dB ueber Mittel)
        let rel = 20 * log10(max(env, 1e-6) / max(avgEnv, 1e-6))
        let quiet = max(0, min(1, (20 * log10(max(env, 1e-6) / ref) + 18) / 18))   // leise Passagen dunkler
        level = env < 0.0015 ? 0 : pow(max(0, min(1, (rel + 3) / 7)), 1.5) * quiet
        // Bass-Huellkurve fuer den Puls in der Mitte (schnell rauf, ~120 ms runter)
        bassEnv += (b - bassEnv) * (b > bassEnv ? 1 - exp(-dt / 0.02) : 1 - exp(-dt / 0.12))
        bassRef = max(bassEnv, bassRef * exp(-dt / 12), 0.002)
        bassLevel = max(0, min(1, (bassEnv / bassRef - 0.35) / 0.65))
        // Beat: Bassenergie deutlich ueber ihrem gleitenden Mittel
        if b > bassAvg * 1.25 && b > 0.003 && now.timeIntervalSince(lastBeat) > 0.25 {
            beat = 1; lastBeat = now; beats += 1
        }
        bassAvg += (b - bassAvg) * (1 - exp(-dt / 0.9))
        beat *= exp(-dt / 0.15)
        accent *= exp(-dt / 0.9)   // Akzent: sofort an, gedaempft (~1-2 s) ausklingen
        if level > 0.9 && level - prevLevel > 0.06 { peakUntil = now.addingTimeInterval(0.15) }
        prevLevel = level
        // Puls: auf dem Schlag sofort hoch, danach nur noch gleichmaessig abklingen (~0,1 s), ohne Zacken dazwischen.
        // Darunter ein ruhiger Bass-Sockel, damit gehaltene Basstoene sichtbar bleiben.
        sBass += (pow(bassLevel, 3) - sBass) * (1 - exp(-dt / 0.3))
        if lastBeat == now { sPulse = 1 }   // in diesem Bild kam ein Schlag
        else { sPulse *= exp(-dt / 0.11) }
        sPulse = max(sPulse, sBass * 0.7)
        // Pegel nach aussen: steigt nur bei deutlichem Anstieg, faellt gleichmaessig (~0,18 s)
        if level > sLevel + 0.06 { sLevel += (level - sLevel) * (1 - exp(-dt / 0.06)) }
        else if level < sLevel { sLevel += (level - sLevel) * (1 - exp(-dt / 0.18)) }
    }

    func colors(now: Date, fade: Double = 1) -> [RGB] {
        let ring = self.ring(now: now, fade: fade)
        return Equalizer.ringOf.map { ring[$0] }
    }

    /// vier Stufen von der Mitte nach aussen (fuer die geteilte Anzeige: eine Haelfte)
    func ring(now: Date, fade: Double = 1, smooth: Bool = true) -> [RGB] {
        // Mitte: immer an, Lila, im Takt heller (kein Weiss)
        let p = palette(at: now)
        let pulse = smooth ? sPulse : max(beat, pow(bassLevel, 3))
        let level = smooth ? sLevel : self.level
        var ring: [RGB] = [mix(p.bg, p.core, (0.35 + 0.65 * pulse) * fade)]
        // nach aussen: faehrt mit dem Pegel durch den Verlauf der Palette
        let lit = min(3, level * 3 * fade)
        for i in 0..<3 { ring.append(mix(p.bg, p.rings[i], max(0, min(1, lit - Double(i))))) }
        // laute Spitzen: der aeussere Ring blitzt kurz fast Weiss
        if now < peakUntil && lit > 2.5 { ring[3] = mix(ring[3], p.peak, fade) }
        // Akzent auf der 1: Akzentfarbe kurz einblenden, aussen staerker als in der Mitte
        if !lightShowOn { accent = 0; riser = 0; strobing = false }
        if accent > 0.01 { for i in 0..<4 { ring[i] = mix(ring[i], p.accent, accent * [0.3, 0.55, 0.8, 1][i] * fade) } }
        // Build-up: nach aussen heller und Richtung Weiss
        if riser > 0.01 { for i in 1..<4 { ring[i] = mix(ring[i], p.peak, riser * 0.45 * Double(i) / 3 * fade) } }
        // Drop: Strobo im Takt, ein kurzer weisser Blitz je Schlag ueber dem laufenden Equalizer
        if strobing && now < flashUntil { for i in 0..<4 { ring[i] = mix(ring[i], p.peak, fade) } }
        return ring
    }

    private var lastOut: [RGB] = []
    func program(now: Date, fade: Double = 1) -> String {
        // heller werden sofort (Takt scharf), dunkler werden glatt ueber etwas mehr als den Bildabstand (~70 ms)
        let c = colors(now: now, fade: fade)
        defer { lastOut = c }
        return c.enumerated().map { i, x in
            let up = i < lastOut.count && max(x.0, x.1, x.2) > max(lastOut[i].0, lastOut[i].1, lastOut[i].2) + 2
            return "\(i):\(hex(x)) \(up ? 20 : 80)ms linear"
        }.joined(separator: ";")
    }
}

// MARK: - Akkustand (nur im Leerlauf, ganz dunkel) -----------------------------------

struct BatteryState: Equatable { var pct: Int; var charging: Bool; var onAC: Bool }

/// Interner Akku per IOKit; nil bei Macs ohne Akku
func batteryState() -> BatteryState? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
              (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
        let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0, mx = max(1, d[kIOPSMaxCapacityKey] as? Int ?? 100)
        return BatteryState(pct: max(0, min(100, Int((Double(cur) * 100 / Double(mx)).rounded()))),
                            charging: d[kIOPSIsChargingKey] as? Bool ?? false,
                            onAC: (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue)
    }
    return nil
}

/// Wird vom IOKit-Callback gesetzt, wenn sich Akku/Netzteil aendert
var batteryChanged = true
var powerChangedGlobal = true
/// Aufrufe aus den IOKit-Callbacks (C-Funktionen ohne Kontext) in den Dienst
var powerSourceHandler: (() -> Void)?
var clamshellHandler: ((Bool) -> Void)?
var systemPowerHandler: ((UInt32, Int) -> Void)?
var systemPowerPort: io_connect_t = 0
let battFlashNote = Notification.Name("io.github.doc-clemens.sidepulse-dock.battery-flash")

/// Deckel auf/zu sofort melden (IOPMrootDomain, kIOPMMessageClamshellStateChange), nicht erst beim naechsten Abfragen
func watchClamshell() {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard svc != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { log("Deckel: keine Benachrichtigung moeglich"); return }
    defer { IOObjectRelease(svc) }
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
    var note: io_object_t = 0
    let kr = IOServiceAddInterestNotification(port, svc, kIOGeneralInterest, { _, _, msg, arg in
        if msg == 0xE003_4100 { clamshellHandler?(Int(bitPattern: arg) & 1 != 0) }   // kIOPMMessageClamshellStateChange, Bit 0 = zu
    }, nil, &note)
    if kr != KERN_SUCCESS { log("Deckel: Benachrichtigung fehlgeschlagen (\(kr))") }
}

/// Ruhezustand/Aufwachen melden; jede Schlaf-Anfrage muss mit IOAllowPowerChange beantwortet werden
func watchSystemPower() {
    var port: IONotificationPortRef?
    var note: io_object_t = 0
    systemPowerPort = IORegisterForSystemPower(nil, &port, { _, _, msg, arg in
        let a = Int(bitPattern: arg)
        if let h = systemPowerHandler { h(msg, a) }
        else if msg == 0xE000_0270 || msg == 0xE000_0280 { IOAllowPowerChange(systemPowerPort, a) }
    }, &note)
    guard systemPowerPort != 0, let p = port else { log("Ruhezustand: keine Benachrichtigung moeglich"); return }
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(p).takeUnretainedValue(), .commonModes)
}

/// Grünton auf unterster Helligkeit: x = 0 sattes Dunkelgrün, x = 1 helles Mintgrün (Kanalsumme ~24)
func batteryGreen(_ x: Double) -> RGB {
    let c = mix((0, 22, 2), (7, 13, 6), x)
    let k = 24 / max(1, c.0 + c.1 + c.2)
    return (c.0 * k, c.1 * k, c.2 * k)
}

/// 8 LEDs = 100 %, je LED 12,5 %, aufgerundet. Gruen > 20 %, Gelb->Orange 11-20 %, rot pulsierend <= 10 %.
/// Beim Laden pulsiert die oberste LED kraeftig (auch bei <= 10 %, dann statt des Warnpulses).
/// flash: kurze Einblendung bei Ereignissen (Netzteil an/ab, Deckel zu): schnell ein, schnellerer Ladepuls.
func batteryProgram(_ b: BatteryState, flash: Bool = false) -> String {
    let off: RGB = (0, 0, 0)
    var cols = [RGB](repeating: off, count: 8)
    var top = 0
    let fade = flash ? "120ms ease-out" : "600ms cosine"
    if b.pct <= 10 && !b.charging {
        cols[0] = (8, 0, 0)
        return (0..<8).map { "\($0):\(hex(cols[$0])) \(fade)" }.joined(separator: ";") + "\n0:#1C0000 \(flash ? "900ms" : "2s") pulse\nrepeat"
    } else if b.pct <= 10 {
        cols[0] = (20, 0, 0)
    } else if b.pct <= 20 {
        cols[0] = (20, 6, 0); cols[1] = (20, 16, 0); top = 1   // dunkleres Orange an LED 0, Gelb oben
    } else {
        let n = min(8, Int(ceil(Double(b.pct) / 12.5)))
        // Fester Grünton je LED: LED 0 sattes Dunkelgrün, jede weitere einen Schritt heller bis LED 7 Mint.
        // Mehr Akku = mehr LEDs; neu hinzukommende sind die helleren Töne. Helligkeit überall gleich.
        for i in 0..<n { cols[i] = batteryGreen(Double(i) / 7) }
        top = n - 1
    }
    var peak: RGB?
    if b.charging {   // beim Laden pulsiert die oberste LED: von deutlich dunkler bis fast volle Helligkeit ihrer Farbe
        let c = cols[top], k = 220 / max(1, c.0, c.1, c.2)
        peak = (c.0 * k, c.1 * k, c.2 * k)
        cols[top] = (c.0 * 0.4, c.1 * 0.4, c.2 * 0.4)
    }
    var prog = (0..<8).map { "\($0):\(hex(cols[$0])) \(fade)" }.joined(separator: ";")
    if let p = peak { prog += "\n\(top):\(hex(p)) \(flash ? "900ms" : "2.4s") pulse\nrepeat" }
    return prog
}

// MARK: - Am Netzteil automatisch wach (SidePulse-Regel "Sleep prevention") ---------------
// SidePulse Dock schaltet nur die SidePulse-Einstellung sleep_prevention_policy um ("always" am Strom,
// "agents" auf Akku). Den eigentlichen Schalter (pmset disablesleep) bedient weiter die SidePulse-App.

/// Aktuelle Regel aus settings.json ("never" | "agents" | "always")
func sleepPolicy() -> String? {
    guard let d = FileManager.default.contents(atPath: settingsPath()),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return o["sleep_prevention_policy"] as? String
}

/// settings.json atomar aendern (temporaere Datei + rename, gleiche Rechte). Der Daemon liest sie bei jedem Durchlauf neu.
@discardableResult
func setSleepPolicy(_ policy: String) -> Bool {
    let path = settingsPath()
    guard let d = FileManager.default.contents(atPath: path),
          var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { log("Wachhalten: settings.json nicht lesbar"); return false }
    if (o["sleep_prevention_policy"] as? String) == policy { return false }
    o["sleep_prevention_policy"] = policy
    guard let out = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) else { return false }
    let tmp = path + ".sidepulse-dock-tmp"
    let perms = (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) ?? 0o644
    guard FileManager.default.createFile(atPath: tmp, contents: out, attributes: [.posixPermissions: perms]),
          rename(tmp, path) == 0 else { unlink(tmp); log("Wachhalten: settings.json nicht schreibbar"); return false }
    return true
}

/// Hat SidePulse Dock "always" gesetzt? Dann beim Beenden zurueck auf "agents".
var autoAwakeSetAlways = false
func restoreSleepPolicy() {
    if autoAwakeSetAlways && sleepPolicy() == "always" { setSleepPolicy("agents"); log("Wachhalten: beim Beenden zurueck auf \"agents\"") }
    autoAwakeSetAlways = false
}

// MARK: - Siri: Zuhoeren, Verarbeiten, Antworten -------------------------------------

/// Siri-Leuchten wie die klassische Siri-Kugel: Farbbaender Magenta, Cyan, Gruen auf Blau, Violett als Mischton
final class SiriLight {
    // kraeftig und satt (kein ausgewaschenes Weiss)
    static let magenta: RGB = (255, 16, 150), violet: RGB = (125, 24, 255), blue: RGB = (16, 64, 255)
    static let cyan: RGB = (0, 196, 255), green: RGB = (24, 232, 96), white: RGB = (240, 236, 255)
    /// zyklischer Verlauf fuer die Drehung beim Verarbeiten
    static let cycle: [RGB] = [magenta, violet, blue, cyan, green, cyan, blue, violet]
    static let depth = 0.8       // satt, etwas heller als der Equalizer
    var level = 0.0, ref = 0.02
    private var lastState = "", lastColors = [RGB](repeating: (0, 0, 0), count: 8)
    private var blendFrom = [RGB](repeating: (0, 0, 0), count: 8), blendStart = -1.0

    static func pal(_ x: Double) -> RGB {
        let n = Double(cycle.count), p = (x.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * n
        let i = Int(p) % cycle.count
        return mix(cycle[i], cycle[(i + 1) % cycle.count], p - Double(i))
    }
    static func scale(_ c: RGB, _ k: Double) -> RGB { let f = max(0, min(1, k)); return (c.0 * f, c.1 * f, c.2 * f) }
    static func add(_ a: RGB, _ b: RGB, _ k: Double) -> RGB { (a.0 + b.0 * k, a.1 + b.1 * k, a.2 + b.2 * k) }
    static func clip(_ c: RGB) -> RGB { let m = max(c.0, c.1, c.2, 1); return m > 255 ? (c.0 * 255 / m, c.1 * 255 / m, c.2 * 255 / m) : c }
    /// Abstand von der Mitte: LED 3/4 = ~0.14, LED 0/7 = 1
    static func dist(_ i: Int) -> Double { abs(Double(i) - 3.5) / 3.5 }

    /// Pegel (lineares RMS) mit automatischer Verstaerkung -> 0..1
    /// attack/release in Sekunden: Zuhoeren 40/180 ms, Antworten 30/120 ms (wie die Siri-Kugel sehr direkt)
    func feed(rms: Double, dt: Double, attack: Double = 0.08, release: Double = 0.35) {
        ref = max(rms, ref * exp(-dt / 6), 0.003)
        let db = 20 * log10(max(rms, 1e-6) / ref)
        let target = rms < 0.001 ? 0 : max(0, min(1, (db + 24) / 24))
        level += (target - level) * (target > level ? 1 - exp(-dt / attack) : 1 - exp(-dt / release))
    }

    /// glattes Zufallsrauschen 0..1 (Wertrauschen mit weichen Uebergaengen)
    static func vnoise(_ seed: Int, _ x: Double) -> Double {
        let i = Int(floor(x)), f = x - floor(x), u = f * f * (3 - 2 * f)
        let a = Double(hash2(seed, i)) / 10006, b = Double(hash2(seed, i + 1)) / 10006
        return a + (b - a) * u
    }

    /// organisches Farbfeld wie die Siri-Kugel: Farbflecken treiben in zufaellige Richtungen (kein Lauflicht),
    /// speed = Tempo (1 = sehr langsam), gibt Farbe und Helligkeit 0..1 je LED
    static func field(_ i: Int, t: Double, speed: Double) -> (RGB, Double) {
        let x = Double(i), ts = t * speed
        // Versatz der Farbschicht wandert mal nach links, mal nach rechts (Richtung wechselt zufaellig)
        let offC = 3.0 * vnoise(11, ts / 9) + 1.5 * vnoise(12, ts / 4.3)
        let hue = 0.11 * x + offC + 0.35 * vnoise(20 + i, ts / 6)          // jede LED driftet zusaetzlich eigenstaendig
        // Helligkeitsflecken: eigene, unabhaengige Bewegung
        let offB = 8.0 * vnoise(31, ts / 7) - 4.0 * vnoise(32, ts / 11)
        let blob = vnoise(40, x * 0.45 + offB)
        let own = vnoise(50 + i, ts / 3.7)
        let b = 0.15 + 0.85 * pow(0.6 * blob + 0.4 * own, 1.6)
        return (pal(hue), max(0, min(1, b)))
    }

    /// Equalizer aus der Mitte: 0..1 je LED fuer den Pegel (weiche Kanten, auf/ab ueber den geglaetteten Pegel)
    static func eq(_ d: Double, _ level: Double, edge: Double = 0.28) -> Double {
        let x = max(0, min(1, (level * 1.25 - d) / edge + 0.5))
        return x * x * (3 - 2 * x)
    }

    /// state: listen | think | speak | fade; t = Zeit (s), st = Sekunden im Zustand
    func colors(_ state: String, t: Double, st: Double) -> [RGB] {
        if state != lastState {   // Uebergang: ~600 ms weich ueberblenden; Ende startet vom letzten Bild
            blendFrom = lastColors; blendStart = t; lastState = state
        }
        // ruhiges Atmen des ganzen Streifens (~7 s)
        let breathe = 0.5 + 0.5 * sin(2 * .pi * t / 7.0)
        var out: [RGB] = (0..<8).map { i -> RGB in
            let d = SiriLight.dist(i)
            switch state {
            case "listen":
                // Ruhe: sehr langsam, pulsierend, Farben treiben zufaellig; du sprichst: deutlicher Equalizer aus der Mitte,
                // blendet weich auf und ab, laute Stellen werden heller Richtung Weiss
                // Ruhe: kaum Bewegung (Farbfeld ~4x langsamer als zuvor), nur sanftes Atmen
                let (c, fb) = SiriLight.field(i, t: t, speed: 0.25)
                let idle = (0.08 + 0.22 * breathe) * (0.55 + 0.45 * fb)
                let e = SiriLight.eq(d, level, edge: 0.22)
                let b = max(idle, e * (0.6 + 0.4 * level))
                let wht = min(0.85, e * pow(level, 0.8) * (1 - 0.4 * d) * 0.95)
                return mix(SiriLight.scale(c, b * SiriLight.depth * 1.2), SiriLight.white, wht)
            case "think":
                // die Kugel wirbelt: dasselbe Farbfeld, aber viel schneller, dazu Pulse, die aus der Mitte nach aussen laufen
                let (c, fb) = SiriLight.field(i, t: t, speed: 9)
                let pulse = 0.5 + 0.5 * sin(2 * .pi * (t / 0.9 - d * 0.6))
                return SiriLight.scale(c, (0.25 + 0.45 * fb + 0.3 * pulse) * SiriLight.depth * 1.15)
            case "speak":
                // Siri spricht: Equalizer wie beim Zuhoeren, Farbfeld treibt etwas lebhafter, Ausschlaege Richtung Weiss
                let (c, fb) = SiriLight.field(i, t: t, speed: 2)
                let idle = 0.14 * (0.4 + 0.6 * fb)
                let e = SiriLight.eq(d, level, edge: 0.32)
                let b = max(idle, e * (0.6 + 0.4 * level))
                let wht = e * level * (1 - 0.5 * d) * 0.6
                return mix(SiriLight.scale(c, b * SiriLight.depth * 1.2), SiriLight.white, wht)
            default:   // fade: zieht sich in ~750 ms zur Mitte zusammen und verschwindet, wie die Kugel
                let k = 0.5 + 0.5 * cos(min(1, st / 0.75) * .pi)
                let src = blendFrom[i]
                let inside = max(0, min(1, (k * 1.1 - d) / 0.25))
                return SiriLight.scale(src, inside * k)
            }
        }
        if state != "fade" && blendStart >= 0 && t - blendStart < 0.6 {
            let f = 0.5 - 0.5 * cos((t - blendStart) / 0.6 * .pi)
            out = (0..<8).map { mix(blendFrom[$0], out[$0], f) }
        }
        lastColors = out.map { SiriLight.clip($0) }
        return lastColors
    }

    func program(_ state: String, t: Double, st: Double) -> String {
        colors(state, t: t, st: st).enumerated().map { "\($0.offset):\(hex($0.element)) 90ms linear" }.joined(separator: ";")
    }
}

/// Ersatz fuer Siris Stimme, wenn der Audio-Tap nichts liefert: unregelmaessiger Silbenpuls ~4-5 Hz mit Wortpausen
func siriSyntheticVoice(_ st: Double) -> Double {
    let f = 4.5 + 0.6 * sin(st * 0.7)
    let syl = max(0, sin(st * 2 * .pi * f + 0.8 * sin(st * 2.3)))
    let word = sin(st * 1.7) > -0.45 ? 1.0 : 0.05
    return 0.004 + 0.075 * syl * word * (0.6 + 0.4 * sin(st * 0.9 + 1))
}

/// Siri-Zustand aus Core Audio: corespeechd hoert zu (Mikrofon), sirittsd spricht (Ausgabe)
/// listen: corespeechd nimmt auf (Siri ODER macOS-Diktat); start: corespeechd spielt gleichzeitig ab (Siri-Startton,
/// gibt es beim Diktat nicht); speak: Siri spricht (sirittsd)
func siriAudio() -> (listen: Bool, start: Bool, speak: Bool, tts: [AudioObjectID]) {
    var listen = false, start = false, speak = false, tts: [AudioObjectID] = []
    for p in AudioProcs.shared.current() {
        if p.bundle == "com.apple.CoreSpeech" {
            if audioU32(p.id, kAudioProcessPropertyIsRunningInput) == 1 { listen = true }
            if audioU32(p.id, kAudioProcessPropertyIsRunningOutput) == 1 { start = true }
        }
        if p.bundle == "com.apple.sirittsd" { tts.append(p.id); if audioU32(p.id, kAudioProcessPropertyIsRunningOutput) == 1 { speak = true } }
    }
    return (listen, start, speak, tts)
}

/// Vordere App, wenn sie zu den beobachteten gehoert (fuer das macOS-Diktat, das ueber corespeechd laeuft)
func frontMatch(_ names: [String]) -> String? {
    guard let f = NSWorkspace.shared.frontmostApplication else { return nil }
    let ids = [(f.bundleIdentifier ?? "").lowercased(), (f.localizedName ?? "").lowercased()]
    return ids.contains(where: { id in !id.isEmpty && names.contains(where: { id.contains($0) }) }) ? (f.localizedName ?? f.bundleIdentifier ?? "?") : nil
}

// MARK: - Laptop zugeklappt? --------------------------------------------------

func lidClosed() -> Bool {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard svc != 0 else { return false }
    defer { IOObjectRelease(svc) }
    let v = IORegistryEntryCreateCFProperty(svc, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    return (v as? Bool) ?? false
}

// MARK: - Ist Claude offen? ----------------------------------------------------

/// Laeuft Claude Code, die Claude-App, Codex oder die ChatGPT-App?
func claudeRunning() -> Bool { !runningThemes().isEmpty }

/// welche Farbwelten laufen: "Claude" (Claude Code, Claude-App), "ChatGPT" (Codex, ChatGPT-App)
func runningThemes() -> Set<String> {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [claudeTheme.name, codexTheme.name] }
    var found = Set<String>()
    var pids = [pid_t](repeating: 0, count: Int(n) + 64)
    let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    for pid in pids.prefix(Int(max(0, got))) where pid > 0 {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
        let path = String(cString: buf).lowercased()
        // Claude Code (…/claude oder …/claude/versions/x.y.z) und die Claude-App
        if path.hasSuffix("/claude") || path.contains("/claude/versions/")
            || path.contains("/claude.app/contents/macos/") { found.insert(claudeTheme.name) }
        if path.hasSuffix("/codex") || path.contains("/codex.app/contents/macos/")
            || path.contains("/chatgpt.app/contents/macos/") { found.insert(codexTheme.name) }
        if found.count == 2 { break }
    }
    return found
}

// MARK: - Ack: hast du es gesehen? ---------------------------------------------

let terminalBundles: Set<String> = [
    "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
    "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty", "co.zeit.hyper", "org.tabby",
    "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf",
    "dev.zed.Zed", "com.anthropic.claudefordesktop", "com.raphaelamorim.rio", "com.openai.chat", "com.openai.codex",
]

func frontIsTerminal() -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication else { return false }
    if let b = app.bundleIdentifier, terminalBundles.contains(b) { return true }
    let n = (app.localizedName ?? "").lowercased()
    return ["terminal", "iterm", "ghostty", "warp", "wezterm", "kitty", "alacritty", "code", "cursor", "claude", "chatgpt", "codex"].contains { n.contains($0) }
}

/// "gelesen" nur, wenn vorne die App der jeweiligen Farbwelt ist: ChatGPT vorne liest nicht Claudes Fertigmeldung
/// (und umgekehrt); Terminals und Editoren zaehlen fuer beide
func frontIsFor(_ name: String) -> Bool {
    guard frontIsTerminal(), let app = NSWorkspace.shared.frontmostApplication else { return false }
    let id = ((app.bundleIdentifier ?? "") + " " + (app.localizedName ?? "")).lowercased()
    let openAI = ["chatgpt", "codex", "openai"].contains { id.contains($0) }
    let claude = id.contains("claude") || id.contains("anthropic")
    return name == codexTheme.name ? !claude : !openAI
}

func userIdleSeconds() -> Double {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
}

// MARK: - run ----------------------------------------------------------------

func runLoop(args: [String]) -> Never {
    var names = ["claude", "codex", "chatgpt"], any = false, noAck = false, verbose = false, noEQ = false, noBattery = false, noAutoAwake = false, noSiri = false, noOverlay = false, overlayAll = false, always = false, handoff = false
    var a = args[...]
    while let x = a.popFirst() {
        switch x {
        case "--match": if let v = a.popFirst() { names = v.lowercased().split(separator: ",").map(String.init) }
        case "--any": any = true
        case "--no-ack": noAck = true
        case "--verbose": verbose = true
        case "--no-eq": noEQ = true
        case "--no-battery": noBattery = true
        case "--no-auto-awake": noAutoAwake = true
        case "--no-siri": noSiri = true
        case "--no-overlay": noOverlay = true
        case "--always": always = true   // auch ohne eingesteckte SidePulse laufen
        case "--handoff": handoff = true   // von Hand ohne SidePulse gestartet: beim Einstecken an den launchd-Dienst uebergeben
        case "--overlay-all-screens": overlayAll = true
        default: log("unbekannte Option \(x)")
        }
    }
    let flashSeconds = 1.4, holdLong = 3600.0, meterHold = 0.7
    isService = true
    // Nur solange die SidePulse steckt: launchd startet SidePulse Dock bei jedem Einbinden eines Laufwerks (StartOnMount);
    // ist es nicht die SidePulse, sofort sauber beenden
    func sidePulseMounted() -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []).contains { $0.hasPrefix("SidePulse") }
    }
    if !always && !sidePulseMounted() { log("keine SidePulse eingebunden, beende"); exit(0) }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let overlay = GlowOverlay()
    overlay.disabledByFlag = noOverlay; overlay.forceAllScreens = overlayAll
    overlay.start()
    MenuBarController.shared.start()   // Menueleiste (companion/MenuBar.swift)
    let dev = Device(), meter = Meter()
    dev.refresh()
    // Keynote-Timer (Keynote.swift): liest ~1x/s im Hintergrund
    let keynote = KeynoteWatcher(); keynote.start()
    var keynoteActive = false, keynoteProg = "", keynoteWrite = Date.distantPast
    AVCaptureDevice.requestAccess(for: .audio) { ok in if !ok { log("keine Mikrofon-Berechtigung (Systemeinstellungen > Datenschutz > Mikrofon)") } }

    var coreListening = false, coreSince: Date?, coreWasOff = false, coreFresh = false, dictating = false, dictQuietSince: Date?, dictCooldown = Date.distantPast
    var micActive = false, smoothed = 0.0, lastMeterProg = "", lastMeterWrite = Date.distantPast
    var lastMicCheck = Date.distantPast, nextPoll = Date.distantPast
    var doneKey: String?, doneSince = Date(), phase = "none", holding = false   // phase: flash|breathe|seen
    var needsReassert = false
    var openThemes: Set<String> = [claudeTheme.name, codexTheme.name]
    var claudeOpen = true, nextOpenCheck = Date.distantPast, closedHolding = false, closedWrite = Date.distantPast
    var lidHolding = false, lidProg = ""
    var micTheme = claudeTheme, doneTheme = claudeTheme
    var workHolding = false, workWrite = Date.distantPast, workProgram = ""
    var attnHolding = false, attnWrite = Date.distantPast
    // Akkustand im Leerlauf
    var battHolding = false, battProg = "", battWrite = Date.distantPast, battRead = Date.distantPast
    var batt = batteryState()
    var powerChanged = true, powerCheck = Date.distantPast, lastOnAC: Bool?, neverLogged = false
    if !noBattery || !noAutoAwake, let src = IOPSNotificationCreateRunLoopSource({ _ in batteryChanged = true; powerChangedGlobal = true; powerSourceHandler?() }, nil)?.takeRetainedValue() {
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    }
    // Siri (hoechste Prioritaet)
    let siri = SiriLight(), siriTap = MusicTap(); siriTap.label = "Siri-Stimme"
    var siriState = "off", siriSince = Date(), siriLastSeen = Date.distantPast, siriCheck = Date.distantPast
    var siriWrite = Date.distantPast, siriSpoke = false, siriQuietSince: Date?, siriMeterOn = false, siriHeard = false
    var siriCooldown = Date.distantPast, siriVoicePeak = 0.0, siriAnswered = false   // nach dem Ende kurz keine neue Sitzung (corespeechd laeuft nach)
    // Equalizer (Apple Music)
    let music = MusicWatcher(), tap = MusicTap(), eq = Equalizer()
    eq.gainDB = Double(env["SIDEPULSE_DOCK_EQ_GAIN"] ?? "") ?? 0
    let beats = BeatTracker(), show = ShowDirector()
    music.onTrack = { key, name, genre, len in
        beats.newTrack()
        show.newTrack(genre: genre, length: len, now: Date())
        eq.strobing = false; eq.riser = 0
        let p = eq.nextPalette(key: key, now: Date())
        log("Lightshow: neuer Track \(name) (\(genre.isEmpty ? "ohne Genre" : genre), \(show.intensity.rawValue)) -> Palette \(p.name)")
    }
    var musicPlaying = false, musicIdleSince = Date.distantPast, agentBusy = false
    var eqShowing = false, eqFadeStart: Date?, lastEQWrite = Date.distantPast, lastMusicCheck = Date.distantPast
    var eqLogAt = Date.distantPast, silentSince: Date?, silenceWarned = false, noDataSince: Date?, lastTapRestart = Date.distantPast, lvSum = 0.0, lvN = 0, lvMax = 0.0, lvMin = 1.0, beats0 = 0
    // geteilte Anzeige
    var splitActive = false, lastSplitWrite = Date.distantPast, lastSplitProg = "", lidIsClosed = false
    // Fertig-/Gesehen-Status ueberlebt Neustarts (sonst blinkt ein laengst gesehenes "Fertig" nach jedem Neustart wieder)
    let seenPath = NSString(string: "~/.config/sidepulse-dock/seen.json").expandingTildeInPath
    let seenSaved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: seenPath)))) as? [String: [String: String]] ?? [:]
    func saveSeen(_ done: [String: String], _ seen: [String: String]) {
        try? FileManager.default.createDirectory(atPath: (seenPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: ["done": done, "seen": seen]) { try? d.write(to: URL(fileURLWithPath: seenPath)) }
    }
    var lastDoneKey: [String: String] = seenSaved["done"] ?? [:] { didSet { if lastDoneKey != oldValue { saveSeen(lastDoneKey, seenKeys) } } }
    var doneAt: [String: Date] = [:]
    var seenKeys: [String: String] = seenSaved["seen"] ?? [:] { didSet { if seenKeys != oldValue { saveSeen(lastDoneKey, seenKeys) } } }
    func splitState(_ name: String, _ now: Date) -> String {
        guard let g = dev.groups[name] else { return "off" }
        switch g.mode {
        case "working", "tool_running", "long_task_progress": return lidIsClosed ? "rest" : "working"
        case "waiting_for_input", "blocked_error": return "attention"
        case "completed":
            if seenKeys[name] == g.key || !openThemes.contains(name) { return "off" }   // App zu: kein Fertig mehr
            if lidIsClosed { return "restDone" }   // zugeklappt: nur die aeussere LED, gruen bis gelesen
            return now.timeIntervalSince(doneAt[name] ?? .distantPast) < flashSeconds ? "flash" : "glimmer"
        default: return "off"
        }
    }
    // Prioritaeten: Fertig-Blinken kommt immer durch (auch ueber Siri/Spracheingabe, alle 8 LEDs);
    // sonst teilen sich zwei Programme (Claude, ChatGPT, Musik) die Leiste: das aktive und das zuletzt aktive
    let musicSrc = "Musik"
    var flashStart = Date.distantPast, flashTheme = claudeTheme, lastFlashPoll = Date.distantPast
    var lastRowDone: [String: String] = [:], rowDoneInit = false, rowFlash = false
    var lidWasClosed = false
    var lastTouch: [String: Date] = [:], prevSrcState: [String: String] = [:], prevMusicPlaying = false
    var splitPair: (String, String)? = nil
    func checkDone(_ now: Date) {
        for (name, g) in dev.groups where g.mode == "completed" && lastDoneKey[name] != g.key {
            lastDoneKey[name] = g.key; doneAt[name] = now
            if !openThemes.contains(name) { continue }
            flashStart = now; flashTheme = theme(for: name)
        }
        // eine Sitzung fertig, andere derselben Farbwelt arbeiten noch: kurz blinken, dann wieder Arbeitslicht
        if !rowDoneInit { lastRowDone = dev.rowDone; rowDoneInit = dev.daemonOK }   // Altes beim Start nicht blinken
        for (name, key) in dev.rowDone where lastRowDone[name] != key {
            lastRowDone[name] = key
            if dev.groups[name]?.mode != "completed" && !lidIsClosed && openThemes.contains(name) {
                flashStart = now; flashTheme = theme(for: name); rowFlash = true
                log("Fertig-Blinken (\(name)), andere Sitzungen arbeiten weiter")
            }
        }
    }
    /// Music Light Show mit Hue an: die Leiste zeigt bei Musik nur die Musik (keine Claude/ChatGPT-Hinweise, keine Teilung)
    var hueMusicOnly: Bool { let h = HueManager.shared.settings; return h.enabled && h.paired && lightShowOn }
    func agentVisible(_ now: Date) -> Bool { [claudeTheme.name, codexTheme.name].contains { splitState($0, now) != "off" } }
    /// Fertig-Blinken ueber Siri und Spracheingabe; true = dieses Bild gehoert dem Blinken
    func flashOver(_ now: Date) -> Bool {
        if now.timeIntervalSince(lastFlashPoll) >= 0.5 {
            lastFlashPoll = now; dev.refresh()
            let before = flashStart
            checkDone(now)
            if flashStart != before { log("Fertig-Blinken (\(flashTheme.name)) unterbricht \(siriState != "off" ? "Siri" : "Spracheingabe")") }
        }
        let t = now.timeIntervalSince(flashStart)
        guard t < flashSeconds + 0.3 else { return false }
        let c = halfColors(flashTheme, state: "flash", t: t, now: now.timeIntervalSince1970, n: 8)
        dev.write(c.enumerated().map { "\($0.offset):\(hex($0.element)) 60ms linear" }.joined(separator: ";"), hold: 0.5)
        lastMeterProg = ""
        return true
    }
    /// zuletzt aktiv: Zustandswechsel eines Agents, Musikstart oder App im Vordergrund
    func touchSources(_ now: Date) {
        for n in [claudeTheme.name, codexTheme.name] {
            let st = splitState(n, now)
            if st != "off" && st != prevSrcState[n] { lastTouch[n] = now }
            prevSrcState[n] = st
        }
        if musicPlaying && !prevMusicPlaying { lastTouch[musicSrc] = now }
        prevMusicPlaying = musicPlaying
        if frontMatch(["chatgpt", "codex", "openai"]) != nil { lastTouch[codexTheme.name] = now }
        else if frontMatch(["com.apple.music", "com.spotify.client"]) != nil { lastTouch[musicSrc] = now }
        else if frontMatch(["claude"]) != nil { lastTouch[claudeTheme.name] = now }
    }
    /// zwei Programme fuer die geteilte Anzeige; feste Seiten: Claude links, ChatGPT rechts, Musik auf der freien Seite
    func choosePair(_ now: Date) -> (String, String)? {
        var cands: [(name: String, active: Bool)] = []
        for n in [claudeTheme.name, codexTheme.name] { let st = splitState(n, now); if st != "off" { cands.append((n, st != "glimmer")) } }
        if !noEQ && musicPlaying && tap.running && !lidIsClosed { cands.append((musicSrc, true)) }
        guard cands.count >= 2 else { return nil }
        let top = cands.sorted { a, b in
            a.active != b.active ? a.active : (lastTouch[a.name] ?? .distantPast) > (lastTouch[b.name] ?? .distantPast)
        }.prefix(2).map { $0.name }
        if top.contains(claudeTheme.name) { return (claudeTheme.name, top.first { $0 != claudeTheme.name }!) }
        return (top.first { $0 != codexTheme.name }!, codexTheme.name)
    }
    func halfFor(_ src: String, _ now: Date, left: Bool) -> [RGB] {
        if src == musicSrc { let rg = eq.ring(now: now); return left ? Array(rg.reversed()) : rg }   // Mitte der Musik zur Leistenmitte
        let th = src == codexTheme.name ? codexTheme : claudeTheme
        let st = splitState(src, now)
        let c = halfColors(th, state: st, t: now.timeIntervalSince(doneAt[src] ?? now), now: now.timeIntervalSince1970)
        return !left && (st == "rest" || st == "restDone") ? Array(c.reversed()) : c   // Ruhelicht immer aussen
    }

    log("laeuft (Mikrofon: \(any ? "alle Apps" : names.joined(separator: ",")), Ack: \(noAck ? "aus" : "an"), Equalizer: \(noEQ ? "aus" : "an"), Bildschirm: \(noOverlay || !overlay.settings.enabled ? "aus" : "an"), Akku: \(noBattery ? "aus" : batt.map { "\($0.pct) %" } ?? "keiner"))")
    /// EQ beenden: Halte-Zustaende neu setzen lassen, Daemon uebernimmt
    func endEQ(_ why: String) {
        eqShowing = false; eqFadeStart = nil; eq.reset()
        log("Equalizer aus (\(why))")
        workHolding = false; lidHolding = false; closedHolding = false; attnHolding = false; battHolding = false
        lastSplitProg = ""; needsReassert = holding
        nextPoll = Date()
    }
    var overrideWas = false
    // Demo aus dem Terminal laeuft: Automatik pausiert (die Demo meldet sich jede Sekunde), danach alles neu setzen
    var demoUntil = Date.distantPast
    DistributedNotificationCenter.default().addObserver(forName: demoNote, object: nil, queue: .main) { n in
        let o = n.object as? String ?? ""
        if o.hasPrefix("end") {
            let rest = Double(o.dropFirst(4)) ?? 0
            demoUntil = rest > 0 ? Date().addingTimeInterval(min(rest, 30)) : .distantPast
            log(rest > 0 ? "Demo vorbei, Automatik laeuft in \(Int(rest.rounded())) s weiter" : "Demo vorbei, Automatik laeuft weiter")
        } else {
            if Date() >= demoUntil { log("Demo laeuft, Automatik pausiert") }
            demoUntil = Date().addingTimeInterval(3)
        }
    }
    // Akku-Flash: Netzteil an/ab oder Deckel zu -> ~1 s Akkustand, ueber allem anderen (Agenten, Musik, Siri, Fertig-Blinken)
    let battFlashSeconds = 1.2
    var battFlashUntil = Date.distantPast, battFlashing = false, lastBattFlash = Date.distantPast, lastLidFlash = Date.distantPast
    var flashOnAC = batt?.onAC
    func startBattFlash(_ why: String, charging: Bool? = nil, demo: Bool = false) {
        guard !noBattery, var b = batteryState() else { return }
        let now = Date()
        if !demo && (manualOverride || mirrorMode || now < demoUntil) { return }   // Menue/Demo hat die Leiste
        if now.timeIntervalSince(lastBattFlash) < 0.3 { return }   // nie schneller als die Leiste mitkommt
        if let c = charging { b.charging = c && b.pct < 100 }   // beim Anstecken meldet macOS "laedt" oft erst Sekunden spaeter
        lastBattFlash = now
        dev.write(batteryProgram(b, flash: true), hold: battFlashSeconds + 0.8)
        battFlashUntil = now.addingTimeInterval(battFlashSeconds); battFlashing = true
        log("Akku-Flash (\(why)): \(b.pct) %\(b.charging ? ", laedt" : "")")
    }
    /// alles Gehaltene neu schreiben (nach Schreibfehlern, Aufwachen, Daemon-Neustart)
    func reassertAll(_ why: String) {
        workHolding = false; lidHolding = false; closedHolding = false; attnHolding = false; battHolding = false
        lastSplitProg = ""; lastMeterProg = ""; needsReassert = holding; nextPoll = Date(); batteryChanged = true
        keynoteProg = ""
        if verbose { log("neu schreiben (\(why))") }
    }
    powerSourceHandler = {
        guard let b = batteryState(), b.onAC != flashOnAC else { return }
        let first = flashOnAC == nil
        flashOnAC = b.onAC
        if !first { startBattFlash(b.onAC ? "Netzteil an" : "Netzteil ab", charging: b.onAC) }
    }
    clamshellHandler = { closed in
        guard closed, Date().timeIntervalSince(lastLidFlash) > 3 else { return }
        lastLidFlash = Date(); startBattFlash("Deckel zu")
    }
    systemPowerHandler = { msg, arg in
        switch msg {
        case 0xE000_0270: IOAllowPowerChange(systemPowerPort, arg)   // darf schlafen?
        case 0xE000_0280:   // schlaeft gleich: bei zugeklapptem Deckel den Akku-Flash noch zeigen, dann erst freigeben
            if lidClosed() && !lidWasClosed && Date().timeIntervalSince(lastLidFlash) > 3 { lastLidFlash = Date(); startBattFlash("Deckel zu, vor dem Ruhezustand") }
            let wait = battFlashing ? battFlashUntil.timeIntervalSinceNow - 0.05 : 0
            dev.flushWrites(timeout: 1)
            if wait > 0.05 {
                DispatchQueue.main.asyncAfter(deadline: .now() + min(wait, 1.5)) { IOAllowPowerChange(systemPowerPort, arg) }
            } else { IOAllowPowerChange(systemPowerPort, arg) }
        case 0xE000_0300:   // aufgewacht: Leiste kann ihr Programm verloren haben -> jetzt und nach 3 s neu schreiben
            log("aufgewacht")
            reassertAll("aufgewacht")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { reassertAll("aufgewacht, 3 s") }
            if let b = batteryState(), b.onAC != flashOnAC { powerSourceHandler?() }
        default: break
        }
    }
    watchClamshell()
    watchSystemPower()
    DistributedNotificationCenter.default().addObserver(forName: battFlashNote, object: nil, queue: .main) { _ in startBattFlash("Demo", demo: true) }
    var lostCheck = Date.distantPast
    let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
        let now = Date()
        // Menue steuert das Licht (aus/Taschenlampe): Automatik pausiert, danach alles neu setzen
        // Mirror Mode: nichts Eigenes schreiben, die SidePulse zeigt ihre nativen Animationen (Reflexion spiegelt nur)
        if manualOverride || now < demoUntil || mirrorMode {
            if !overrideWas {
                overrideWas = true; if meter.running { meter.stop() }
                if mirrorMode && !manualOverride { dev.write("off 1ms", hold: 0); log("Mirror Mode: eigenes Licht freigegeben") }   // Daemon uebernimmt wieder
            }
            return
        }
        if overrideWas {
            overrideWas = false
            if eqShowing { endEQ("Menue") }
            keynoteProg = ""
            workHolding = false; lidHolding = false; closedHolding = false; attnHolding = false; battHolding = false
            lastSplitProg = ""; lastMeterProg = ""; needsReassert = holding; nextPoll = now
        }
        // Akku-Flash hat Vorrang vor allem; danach alles neu setzen
        if battFlashing {
            if now < battFlashUntil { return }
            battFlashing = false; dev.write("off 1ms", hold: 0)   // Daemon uebernimmt wieder
            reassertAll("Akku-Flash vorbei")
        }
        // Schreibbefehl verloren (Daemon antwortete nicht, z. B. kurz nach dem Aufwachen): hoechstens alle 2 s neu schreiben
        if now.timeIntervalSince(lostCheck) >= 2 {
            lostCheck = now
            if dev.takeLostWrite() { reassertAll("Schreibfehler") }
        }
        // Keynote-Timer: solange eine Praesentation mit Countdown laeuft, gehoert ihm die ganze Leiste
        // (ueber Siri, Agenten und Musik; nur der Akku-Flash kommt noch kurz davor)
        if let kd = keynote.display {
            if !keynoteActive {
                keynoteActive = true; keynoteProg = ""
                log("Keynote-Timer an (\(clockText(kd.remaining)) von \(clockText(kd.total)))")
                if eqShowing { endEQ("Keynote") }
                if meter.running { meter.stop() }
                micActive = false; smoothed = 0; siriState = "off"; siriMeterOn = false; siriTap.stop()
            }
            let prog = keynoteProgram(kd)
            // nur bei Aenderung schreiben (hoechstens 1x/s); Ueberziehung (Wiederholprogramm) nur alle 20 s auffrischen
            let refresh = kd.phase == .over ? 20.0 : 3.0
            if (prog != keynoteProg && now.timeIntervalSince(keynoteWrite) >= 0.9) || now.timeIntervalSince(keynoteWrite) >= refresh {
                if prog != keynoteProg && (kd.phase == .over) != (keynoteProg.hasSuffix("repeat")) { log("Keynote-Timer: \(kd.phase.rawValue)") }
                dev.write(prog, hold: kd.phase == .over ? 30 : 5)
                keynoteProg = prog; keynoteWrite = now
            }
            return
        } else if keynoteActive {
            keynoteActive = false; keynoteProg = ""
            log("Keynote-Timer aus (Praesentation beendet)")
            dev.write("off 1ms", hold: 0)   // Daemon uebernimmt wieder
            reassertAll("Keynote vorbei")
        }
        // Siri: Zuhoeren / Verarbeiten / Antworten
        if !noSiri {
            if now.timeIntervalSince(siriCheck) >= 0.15 {
                siriCheck = now
                let sa = siriAudio()
                var next = siriState
                if sa.speak {
                    next = "speak"
                    siriAnswered = true
                    if !siriTap.running && !sa.tts.isEmpty { siriTap.start(processes: sa.tts); siriHeard = false }
                } else if sa.listen {
                    coreListening = true
                    // Diktat nur, wenn corespeechd frisch anfaengt, waehrend Claude/ChatGPT vorne ist
                    // (hoert es schon seit dem Start zu, ist das das Lauschen auf "Hey Siri")
                    if coreSince == nil { coreSince = now; coreFresh = coreWasOff && frontMatch(names) != nil }
                    // Neue Sitzung nur mit Siri-Startton (corespeechd spielt ab) und wenn niemand sonst spricht:
                    // Diktat in Claude & Co. laeuft auch ueber corespeechd, aber ohne Startton -> normaler Pegel.
                    // Hat das Diktat die Sitzung zu frueh beansprucht (Startton kam etwas spaeter), uebernimmt Siri.
                    if (siriState == "off" || siriState == "fade") && sa.start && (!micActive || dictating) && (dictating || !meter.running) && now > siriCooldown {
                        next = "listen"; siriSpoke = false; siriQuietSince = nil
                        if dictating { log("Spracheingabe beendet (Siri uebernimmt)"); dictating = false; micActive = false; smoothed = 0; lastMeterProg = ""; siriMeterOn = true }
                        // Pegel nur waehrend du sprichst: das eigene Mikrofon haelt sonst corespeechd offen
                        if !siriMeterOn || !meter.running { if dev.targets.isEmpty { dev.refresh() }; meter.start(); siriMeterOn = true }
                    } else if siriState == "speak" {
                        // nach der Antwort hoert Siri weiter zu (Rueckfrage): wieder ruhiges Warten, Pegel fuer deine Stimme
                        next = "listen"; siriSpoke = false; siriQuietSince = nil
                        if !siriMeterOn && !micActive { meter.start(); siriMeterOn = true }
                    }
                } else if siriState != "off" && siriState != "fade" && now.timeIntervalSince(siriLastSeen) > 0.4 {
                    next = "fade"
                }
                if !sa.listen { coreListening = false; coreSince = nil; coreWasOff = true; coreFresh = false }
                if sa.speak || (sa.listen && siriState != "off" && siriState != "fade") { siriLastSeen = now }
                // Sicherheitsgrenze: ohne Antwort nicht ewig in Zuhoeren/Verarbeiten haengen
                if (siriState == "listen" || siriState == "think") && now.timeIntervalSince(siriSince) > 20 && !sa.speak { next = "fade" }
                if !sa.speak && siriTap.running && siriState != "speak" { siriTap.stop() }
                if next != siriState {
                    if siriState == "off" { log("Siri aktiv") }
                    siriState = next; siriSince = now
                    log("Siri: \(next)")
                    if next == "speak" && !siriTap.running && !sa.tts.isEmpty { siriTap.start(processes: sa.tts); siriHeard = false }
                }
            }
            if siriState != "off" {
                if now.timeIntervalSince(siriWrite) >= 0.09 {
                    let dt = min(0.2, now.timeIntervalSince(siriWrite)); siriWrite = now
                    let st = now.timeIntervalSince(siriSince)
                    switch siriState {
                    case "listen", "think":
                        let rms = siriMeterOn ? Double(pow(10, meter.db / 20)) : 0
                        siri.feed(rms: rms, dt: dt)
                        if siriState == "listen" { siriVoicePeak = max(siriVoicePeak, siri.level) }
                        // Zuhoeren -> Verarbeiten, wenn nach dem Sprechen ~0,8 s Ruhe ist (und umgekehrt)
                        if siri.level > 0.35 { siriSpoke = true; siriQuietSince = nil; if siriState == "think" { siriState = "listen"; siriSince = now } }
                        else if siriSpoke && siriState == "listen" {
                            if siriQuietSince == nil { siriQuietSince = now }
                            if now.timeIntervalSince(siriQuietSince!) > 0.8 { siriState = "think"; siriSince = now; log("Siri: think") }
                        }
                        // Mikrofon wieder freigeben, sobald du fertig gesprochen hast (oder nach 6 s ohne Sprache)
                        if siriMeterOn && (siriState == "think" || (!siriSpoke && st > 6)) {
                            if !micActive { meter.stop() }; siriMeterOn = false
                        }
                    case "speak":
                        let a = siriTap.analyzer.take()
                        if a.peak > 0 { siriHeard = true }
                        // ohne Audio-Berechtigung: Silbenrhythmus nachbilden
                        let r = siriHeard ? a.rms : siriSyntheticVoice(st)
                        siri.feed(rms: r, dt: dt, attack: 0.08, release: 0.3)
                    default: break
                    }
                    if siriState == "fade" && st > 0.8 {
                        siriState = "off"; siri.level = 0; siriCooldown = now.addingTimeInterval(3)
                        if siriMeterOn && !micActive { meter.stop() }; siriMeterOn = false
                        siriTap.stop()
                        log(String(format: "Siri beendet (deine Stimme: Pegel bis %.2f; Siri-Stimme: %@)", siriVoicePeak, !siriAnswered ? "keine gesprochene Antwort" : siriHeard ? "echtes Audio" : "kein Audio, nachgebildet")); siriVoicePeak = 0; siriAnswered = false
                        dev.write("off 1ms", hold: 0)
                        workHolding = false; lidHolding = false; closedHolding = false; attnHolding = false; battHolding = false
                        lastSplitProg = ""; lastMeterProg = ""; needsReassert = holding; nextPoll = now
                        if eqShowing { eqShowing = false; eqFadeStart = nil }
                    } else if !flashOver(now) {
                        dev.write(siri.program(siriState, t: now.timeIntervalSince1970, st: st), hold: 0.5)
                    }
                }
                return
            }
        }
        // Spracheingabe erkennen
        if now.timeIntervalSince(lastMicCheck) >= 0.2 {
            lastMicCheck = now
            var match = recordingMatch(names: names, any: any)
            // macOS-Diktat (corespeechd ohne Siri-Startton) in Claude/ChatGPT: wie Spracheingabe dieser App zeigen
            if match == nil && coreListening && coreFresh && now.timeIntervalSince(coreSince ?? now) < 180 && (dictating || now.timeIntervalSince(coreSince ?? now) > 0.7) && (siriState == "off" || siriState == "fade") && now > dictCooldown,
               let f = frontMatch(names) {
                if !dictating || dictQuietSince == nil || now.timeIntervalSince(dictQuietSince!) < 4 { match = "Diktat in \(f)" }
                else { dictCooldown = now.addingTimeInterval(2.5) }   // still: Mikrofon frei geben, sonst haelt es corespeechd offen
            }
            dictating = match?.hasPrefix("Diktat") ?? false
            if !dictating { dictQuietSince = nil }
            // laufende Musik kommt ueber die Lautsprecher ins Mikrofon: dann zaehlt erst lautere Stimme
            else if smoothed > (musicPlaying ? 0.35 : 0.08) { dictQuietSince = nil } else if dictQuietSince == nil { dictQuietSince = now }
            if (match != nil) != micActive {
                micActive = match != nil
                if let m = match { micTheme = theme(for: m) }
                log("Spracheingabe \(micActive ? "aktiv: \(match!)" : "beendet")")
                if micActive { if dev.targets.isEmpty { dev.refresh() }; meter.start() }
                else { meter.stop(); smoothed = 0; lastMeterProg = ""; needsReassert = holding; battHolding = false; nextPoll = now }
            }
        }
        if micActive && flashOver(now) {
            if eqShowing { endEQ("Spracheingabe") }
            return
        }
        if micActive {
            var target = Double((meter.db - (-52)) / (-12 - (-52)))
            target = pow(min(1, max(0, target)), 0.6)
            smoothed += (target - smoothed) * (target > smoothed ? 0.6 : 0.18)
            let prog = meterProgram(smoothed, theme: micTheme)
            if prog != lastMeterProg || now.timeIntervalSince(lastMeterWrite) > meterHold / 2 {
                dev.write(prog, hold: meterHold)
                lastMeterProg = prog; lastMeterWrite = now
            }
            if eqShowing { endEQ("Spracheingabe") }
            return
        }
        // Apple Music: Wiedergabe pruefen, Tap starten/stoppen
        if !noEQ && now.timeIntervalSince(lastMusicCheck) >= 0.5 {
            lastMusicCheck = now
            let objs = musicAudioObjects()
            let playing = music.playing(objects: objs)
            if playing != musicPlaying { musicPlaying = playing; if !playing { musicIdleSince = now } }
            if playing && !objs.isEmpty && (!tap.running || Set(objs) != Set(tap.processes)) {
                if dev.targets.isEmpty { dev.refresh() }
                tap.start(processes: objs); silentSince = nil
            } else if !playing && tap.running && now.timeIntervalSince(musicIdleSince) > 10 {
                tap.stop(); log("Equalizer: Audio-Tap beendet")
            }
            let want = musicPlaying && (hueMusicOnly || !agentVisible(now)) && !lidIsClosed && tap.running
            if want && !eqShowing { eqShowing = true; eqFadeStart = nil; log("Equalizer an") }
            else if !want && eqShowing && eqFadeStart == nil {
                if musicPlaying || !tap.running || lidIsClosed {
                    let agents = agentVisible(now) && !hueMusicOnly
                    endEQ(agents ? "Claude/ChatGPT: geteilte Anzeige" : lidIsClosed ? "Deckel zu" : "kein Audio")
                    if agents || lidIsClosed { dev.write("off 1ms", hold: 0) }
                } else { eqFadeStart = now }   // Pause/Stopp: ~1 s weich ausblenden
            } else if want && eqFadeStart != nil { eqFadeStart = nil }
        }
        if (eqShowing || tap.running) && now.timeIntervalSince(lastEQWrite) >= 0.07 {
            let dt = min(0.2, now.timeIntervalSince(lastEQWrite))
            lastEQWrite = now
            let a = tap.analyzer.take()
            var fade = 1.0
            if let fs = eqFadeStart {
                fade = max(0, 1 - now.timeIntervalSince(fs) / 1.0)
                if fade <= 0 { endEQ("Musik pausiert"); dev.write("off 400ms cosine", hold: 0); return }
            }
            eq.update(rms: a.n > 0 ? a.rms : 0, bass: a.n > 0 ? a.bass : 0, dt: dt, now: now)
            // Lightshow Stufe 2: auf der 1 jedes 4. Takts kurz die Akzentfarbe, alle 16 Takte kraeftiger
            show.frame(bass: eq.bassEnv)
            if eq.strobing && now.timeIntervalSince(eq.flashUntil) > 2 { eq.strobing = false; show.strobeBeats = 0 }   // Takt verloren: Strobo beenden
            for (p0, _, idx) in beats.feed(a.hops, now: now) {
                var pos = p0
                let ev = show.beat(pos: pos, locked: beats.locked, eq: eq, now: now)
                if ev.anchor {
                    log("Lightshow: Bass-Einsatz nach Break -> Takt 1 der Phrase\(pos != 0 ? " (Takt-Eins korrigiert)" : "")")
                    beats.anchor(idx); pos = 0
                }
                let bar = beats.bar
                // Stufe 3: Drop -> 2 Takte Strobo (ein Blitz je Schlag), danach kraeftiger Akzent
                if ev.drop {
                    show.strobeBeats = 8; eq.strobing = true; eq.riser = 0
                    log(String(format: "Lightshow: Drop bei %.0f s -> Strobo", now.timeIntervalSince(show.trackStart)))
                }
                if show.strobeBeats > 0 {
                    show.strobeBeats -= 1; eq.flashUntil = now.addingTimeInterval(0.06)
                    if show.strobeBeats == 0 { eq.strobing = false; eq.hitAccent(1.0) }
                    continue
                }
                // Stufe 2: auf der 1 jedes 4. Takts kurz die Akzentfarbe, alle 16 Takte kraeftiger
                guard pos == 0 && beats.locked && eq.level > 0.05 && show.intensity != .calm else { continue }
                let ph = beats.phrase(bar)
                if ph.strong { eq.hitAccent(1.0) } else if ph.pos == 0 { eq.hitAccent(0.6) }
            }
            if eqShowing { dev.write(eq.program(now: now, fade: fade), hold: 0.5) }
            HueManager.shared.musicFrame(eq: eq, beats: beats, now: now, fade: fade)   // Hue-Lampen (Hue.swift)
            // Stille trotz Wiedergabe? Dann fehlt vermutlich die Berechtigung.
            if musicPlaying && a.peak == 0 { if silentSince == nil { silentSince = now } } else { silentSince = nil }
            if a.peak > 0 { lvSum += eq.level; lvN += 1; lvMax = max(lvMax, eq.level); lvMin = min(lvMin, eq.level) }
            if a.peak > 0 && now.timeIntervalSince(eqLogAt) > 20 {
                let secs = min(20, now.timeIntervalSince(eqLogAt)); eqLogAt = now
                log(String(format: "Equalizer: Audio kommt an, %.1f dBFS, Pegel Mittel %.2f (%.2f-%.2f), %.0f Beats/min, Takt %.1f BPM (sicher %.2f%@), Takt Nr. %d, Backbeat %.2f, Eins %.2f", 20 * log10(max(a.rms, 1e-7)), lvSum / Double(max(1, lvN)), lvMin, lvMax, Double(eq.beats - beats0) * 60 / secs, beats.bpm, beats.conf, beats.locked ? ", eingerastet" : "", beats.bar, beats.backbeatSure, beats.downSure))
                lvSum = 0; lvN = 0; lvMax = 0; lvMin = 1; beats0 = eq.beats
            }
            // Tap liefert gar keine Daten (IOProc steht)? Dann neu aufsetzen, hoechstens alle 10 s.
            if musicPlaying && a.n == 0 { if noDataSince == nil { noDataSince = now } } else { noDataSince = nil }
            if let nd = noDataSince, now.timeIntervalSince(nd) > 3, now.timeIntervalSince(lastTapRestart) > 10 {
                lastTapRestart = now; noDataSince = nil; silentSince = nil
                log("Equalizer: Tap liefert keine Daten, starte ihn neu")
                tap.start(processes: musicAudioObjects())
            }
            if let ss = silentSince, now.timeIntervalSince(ss) > 8, !silenceWarned {
                silenceWarned = true
                log("Equalizer: Musik laeuft, aber der Tap liefert Stille (\(a.n > 0 ? "Nullen" : "keine Daten")). Systemeinstellungen > Datenschutz & Sicherheit > Bildschirm- & Systemaudioaufnahme > Nur Systemaudio: \"SidePulse Dock\" erlauben")
            }
            if verbose && now.timeIntervalSince(eqLogAt) > 2 {
                eqLogAt = now
                log(String(format: "EQ rms %.4f (%.1f dBFS) bass %.4f level %.2f ref %.4f beats %d", a.rms, 20 * log10(max(a.rms, 1e-7)), a.bass, eq.level, eq.ref, eq.beats))
            }
        }
        // Fertig-Blinken einer Sitzung, waehrend andere weiterarbeiten: ganze Leiste, danach Arbeitslicht
        if rowFlash && !splitActive && !eqShowing {
            let ft = now.timeIntervalSince(flashStart)
            if ft < flashSeconds + 0.3 {
                if now.timeIntervalSince(lastSplitWrite) >= 0.09 {
                    let c = halfColors(flashTheme, state: "flash", t: ft, now: now.timeIntervalSince1970, n: 8)
                    dev.write(splitProgram(Array(c.prefix(4)), Array(c.suffix(4))), hold: 0.6); lastSplitWrite = now
                }
                return
            }
            rowFlash = false; dev.write("off 1ms", hold: 0)   // Daemon uebernimmt wieder
            workHolding = false; lidHolding = false; attnHolding = false
            lastSplitProg = ""; needsReassert = holding; nextPoll = now
        }
        if rowFlash && now.timeIntervalSince(flashStart) > flashSeconds + 0.3 { rowFlash = false }
        // Geteilte Anzeige: links Claude, rechts ChatGPT, Bild fuer Bild
        if splitActive && !eqShowing && now.timeIntervalSince(lastSplitWrite) >= 0.09, let pair = splitPair {
            // Fertig-Blinken nimmt die ganze Leiste ein, danach wieder geteilt (ungelesen glimmt in der Haelfte)
            let ft = now.timeIntervalSince(flashStart)
            let prog = ft < flashSeconds + 0.3
                ? splitProgram(Array(halfColors(flashTheme, state: "flash", t: ft, now: now.timeIntervalSince1970, n: 8).prefix(4)),
                               Array(halfColors(flashTheme, state: "flash", t: ft, now: now.timeIntervalSince1970, n: 8).suffix(4)))
                : splitProgram(halfFor(pair.0, now, left: true), halfFor(pair.1, now, left: false))
            if prog != lastSplitProg || now.timeIntervalSince(lastSplitWrite) > 0.3 {
                dev.write(prog, hold: 0.6); lastSplitProg = prog
            }
            lastSplitWrite = now
        }
        // Agent-Status
        guard now >= nextPoll else { return }
        nextPoll = now.addingTimeInterval(0.5)
        dev.refresh()
            // Am Netzteil: SidePulse auf "always" (Mac bleibt zugeklappt wach), auf Akku zurueck auf "agents"
        if powerChangedGlobal { powerChangedGlobal = false; powerChanged = true }
        if !noAutoAwake && (powerChanged || now.timeIntervalSince(powerCheck) > 30) {
            powerChanged = false; powerCheck = now
            if let b = batteryState(), lastOnAC != b.onAC || sleepPolicy() != (b.onAC ? "always" : "agents") {
                let cur = sleepPolicy()
                if cur == "never" {
                    if !neverLogged { log("Wachhalten: SidePulse steht auf \"never\", lasse es so"); neverLogged = true }
                } else {
                    neverLogged = false
                    let want = b.onAC ? "always" : "agents"
                    if setSleepPolicy(want) { log("Wachhalten: \(b.onAC ? "Netzteil" : "Akku") -> SidePulse \"\(want)\"") }
                    autoAwakeSetAlways = b.onAC
                }
                lastOnAC = b.onAC
            }
        }
        lidIsClosed = lidClosed()
        if lidIsClosed && !lidWasClosed && now.timeIntervalSince(lastLidFlash) > 3 {   // falls die Benachrichtigung fehlte
            lastLidFlash = now; startBattFlash("Deckel zu"); lidWasClosed = true; return
        }
        lidWasClosed = lidIsClosed
        checkDone(now)
        touchSources(now)
        // Vorrang vor dem Equalizer: Anfrage, Arbeiten, Fertig-Blinken
        let busyModes: Set<String> = ["working", "tool_running", "long_task_progress", "waiting_for_input", "blocked_error"]
        let newDone = dev.mode == "completed" && dev.doneKey != doneKey
        agentBusy = busyModes.contains(dev.mode) || dev.groups.values.contains { busyModes.contains($0.mode) }
            || newDone || doneAt.values.contains { now.timeIntervalSince($0) < flashSeconds + 0.3 }
        if eqShowing && ((agentVisible(now) && !hueMusicOnly) || lidIsClosed) && eqFadeStart == nil {
            endEQ(lidIsClosed ? "Deckel zu" : "Claude/ChatGPT: geteilte Anzeige"); dev.write("off 1ms", hold: 0)
        }
        if eqShowing { return }
        // Claude geschlossen? Dann alles aus.
        if now >= nextOpenCheck {
            nextOpenCheck = now.addingTimeInterval(2)
            let ot = runningThemes()
            for n in [claudeTheme.name, codexTheme.name] where ot.contains(n) != openThemes.contains(n) {
                log("\(n) \(ot.contains(n) ? "geoeffnet" : "geschlossen")")
            }
            openThemes = ot
            let open = !ot.isEmpty
            if open != claudeOpen { claudeOpen = open }
        }
        if !claudeOpen && splitActive {
            splitActive = false; splitPair = nil; lastSplitProg = ""; log("geteilte Anzeige beendet (App geschlossen)")
        }
        if !claudeOpen && dev.mode != "working" && dev.mode != "tool_running" {
            if !closedHolding || now.timeIntervalSince(closedWrite) > 1800 {
                dev.write(closedProgram, hold: holdLong); closedHolding = true; closedWrite = now; battHolding = false
            }
            return
        }
        if closedHolding {
            closedHolding = false
            dev.write(closedProgram, hold: 0)   // Daemon uebernimmt wieder
            needsReassert = holding
        }
        // "gesehen" je Farbwelt merken
        if !noAck && userIdleSeconds() < 1.5 && frontIsTerminal() {
            for (name, g) in dev.groups where g.mode == "completed" && seenKeys[name] != g.key && frontIsFor(name)
                && now.timeIntervalSince(doneAt[name] ?? now) > flashSeconds + 1 {
                seenKeys[name] = g.key
            }
        }
        // Leerlauf: Akkustand ganz dunkel (statt aus)
        let unseen = dev.groups.contains { $0.value.mode == "completed" && seenKeys[$0.key] != $0.value.key && openThemes.contains($0.key) }
            || (dev.mode == "completed" && phase != "seen" && openThemes.contains(theme(for: dev.provider).name))
        let musicNext = !noEQ && musicPlaying && tap.running && !lidIsClosed   // Musik uebernimmt gleich: kein Akku dazwischen
        if !noBattery && dev.daemonOK && !agentBusy && !unseen && !splitActive && !musicNext {   // auch bei zugeklapptem Laptop
            if batteryChanged || now.timeIntervalSince(battRead) > 30 {
                batteryChanged = false; battRead = now
                let nb = batteryState()
                if nb != batt, let b = nb { if verbose || (batt?.pct ?? -1) / 10 != b.pct / 10 || batt?.charging != b.charging { log("Akku \(b.pct) %\(b.charging ? ", laedt" : "")") } }
                batt = nb
            }
            if let b = batt {
                let prog = batteryProgram(b)
                if !battHolding || prog != battProg || now.timeIntervalSince(battWrite) > 1800 {
                    dev.write(prog, hold: holdLong); battHolding = true; battProg = prog; battWrite = now
                    if verbose { log("Akkuanzeige \(b.pct) %") }
                }
                holding = false; workHolding = false; attnHolding = false; lidHolding = false
                return
            }
        }
        if battHolding { battHolding = false; battProg = ""; dev.write("off 1ms", hold: 0) }   // Daemon uebernimmt wieder
        // Zwei Programme? Dann Leiste teilen (je 4 LEDs): das aktive und das zuletzt aktive gewinnen
        if let pair = choosePair(now) {
            if !splitActive || !(splitPair.map { $0 == pair } ?? false) { log("geteilte Anzeige: \(pair.0) links, \(pair.1) rechts") }
            splitActive = true; splitPair = pair
            holding = false; workHolding = false; lidHolding = false; attnHolding = false
            return
        }
        if splitActive {
            splitActive = false; splitPair = nil; lastSplitProg = ""
            log("geteilte Anzeige beendet")
            dev.write("off 300ms", hold: 0)   // Daemon uebernimmt wieder
            let thx = theme(for: dev.provider)
            if dev.mode == "completed" {
                doneKey = dev.doneKey; doneTheme = thx; holding = true; needsReassert = true
                phase = seenKeys[thx.name] == dev.doneKey ? "seen" : "breathe"
            }
        }
        // Claude arbeitet bei zugeklapptem Laptop: Ruhelicht statt Lauflicht
        let working = ["working", "tool_running", "long_task_progress"].contains(dev.mode)
        let th = theme(for: dev.provider)
        if working && lidIsClosed {
            if !lidHolding || lidProg != th.rest { dev.write(th.rest, hold: holdLong); lidHolding = true; lidProg = th.rest; workHolding = false; log("Deckel zu: Ruhelicht (\(th.name))") }
            return
        }
        let doneVisible = dev.mode == "completed" && openThemes.contains(th.name)   // App zu: Fertig verfaellt
        if lidIsClosed && doneVisible && seenKeys[th.name] != dev.doneKey {
            let p = lidDoneProgram(th)
            if !lidHolding || lidProg != p { dev.write(p, hold: holdLong); lidHolding = true; lidProg = p; workHolding = false; log("Deckel zu: fertig, gruen (\(th.name))") }
            return
        }
        if lidHolding { lidHolding = false; dev.write(lidProg.isEmpty ? th.rest : lidProg, hold: 0); lidProg = ""; needsReassert = holding }
        // Lauflicht in der Farbwelt des Agents (Claude kommt aus dem Profil)
        if working, let scan = th.scanner {
            if !workHolding || workProgram != scan || now.timeIntervalSince(workWrite) > 1800 {
                dev.write(scan, hold: holdLong); workHolding = true; workWrite = now; workProgram = scan
                if verbose { log("Lauflicht \(th.name)") }
            }
            doneKey = nil; phase = "none"; holding = false
            return
        }
        if workHolding {
            workHolding = false; workProgram = ""
            if !working || th.scanner == nil { dev.write("off 1ms", hold: 0) }   // Daemon uebernimmt wieder
        }
        // Anfrage (wartet auf dich) in der Farbwelt des Agents; Claude kommt aus dem Profil
        if dev.mode == "waiting_for_input", let attn = th.attentionProg {
            if !attnHolding || now.timeIntervalSince(attnWrite) > 1800 {
                dev.write(attn, hold: holdLong); attnHolding = true; attnWrite = now
                log("Anfrage: Doppelblinken (\(th.name))")
            }
            doneKey = nil; phase = "none"; holding = false
            return
        }
        if attnHolding { attnHolding = false; dev.write("off 1ms", hold: 0) }   // Daemon uebernimmt wieder
        if !doneVisible {
            if holding {
                dev.write(phase == "seen" ? seenProgram : doneTheme.glimmer, hold: 0)  // Halt freigeben
                holding = false
                if verbose { log("Halt freigegeben (\(dev.mode))") }
            }
            doneKey = nil; phase = "none"; needsReassert = false
            return
        }
        if dev.doneKey != doneKey {
            doneKey = dev.doneKey; doneSince = now; phase = "flash"; doneTheme = th
            if let flash = th.done { dev.write(flash, hold: holdLong); holding = true }
            if verbose { log("Fertig erkannt (\(th.name))") }
            return
        }
        if needsReassert {
            dev.write(phase == "seen" ? seenProgram : doneTheme.glimmer, hold: holdLong)
            needsReassert = false
            return
        }
        switch phase {
        case "flash" where now.timeIntervalSince(doneSince) >= flashSeconds:
            dev.write(doneTheme.glimmer, hold: holdLong); phase = "breathe"; holding = true
            if verbose { log("glimmt (\(doneTheme.name))") }
        case "breathe" where !noAck && now.timeIntervalSince(doneSince) > flashSeconds + 1
                && userIdleSeconds() < 1.5 && frontIsFor(doneTheme.name):
            dev.write(seenProgram, hold: holdLong); phase = "seen"; holding = true
            if let k = doneKey { seenKeys[doneTheme.name] = k }
            if verbose { log("gesehen") }
        default: break
        }
    }
    RunLoop.main.add(timer, forMode: .common)
    // Kurzer Status fuer das Menue-Panel (MenuBar.swift ledStatus): was die Leiste gerade zeigt, je Haelfte
    let statusTimer = Timer(timeInterval: 0.3, repeats: true) { _ in
        if mirrorMode { ledStatus = ("Mirror Mode", ""); return }
        let now = Date()
        func agentWord(_ n: String) -> String? {
            switch splitState(n, now) {
            case "working": return "\(n) working"
            case "rest": return "\(n) working"
            case "attention": return "\(n) waiting"
            case "flash", "glimmer", "restDone": return "\(n) done"
            default: return nil
            }
        }
        func label(_ src: String) -> String { src == musicSrc ? "Music" : (agentWord(src) ?? src) }
        var l = "", r = ""
        if keynoteActive, !keynote.statusText.isEmpty { l = keynote.statusText }
        else if now.timeIntervalSince(flashStart) < flashSeconds + 0.3 { l = "\(flashTheme.name) done" }
        else if siriState != "off" && siriState != "fade" { l = "Siri" }
        else if micActive || meter.running { l = "\(micTheme.name) dictation" }
        else if splitActive, let p = splitPair { l = label(p.0); r = label(p.1) }
        else if let a = agentWord(claudeTheme.name) ?? agentWord(codexTheme.name) { l = a }
        else if eqShowing { l = "Music" }
        else if lidIsClosed { l = "Resting" }
        else if !noBattery, let b = batt { l = "Battery \(b.pct)%" }
        ledStatus = (l, r)
    }
    RunLoop.main.add(statusTimer, forMode: .common)
    if !always {
        // SidePulse abgezogen/ausgeworfen: 3 s entprellen (Firmware-Neustart bindet kurz neu ein), dann sauber beenden
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { n in
            let path = (n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path ?? ""
            guard path.contains("SidePulse") || !sidePulseMounted() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard !sidePulseMounted() else { log("SidePulse kurz weg, wieder da"); return }
                log("SidePulse entfernt, beende")
                meter.stop(); tap.stop(); siriTap.stop(); HueManager.shared.shutdown()
                restoreSleepPolicy()
                exit(0)
            }
        }
    }
    if handoff {
        // SidePulse eingesteckt: launchd startet den Dienst (StartOnMount); diese Instanz raeumt auf und beendet sich
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { _ in
            guard sidePulseMounted() else { return }
            log("SidePulse eingesteckt, uebergebe an den Dienst")
            meter.stop(); tap.stop(); siriTap.stop(); HueManager.shared.shutdown()
            restoreSleepPolicy()
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["kickstart", "gui/\(getuid())/io.github.doc-clemens.sidepulse-dock"]
            try? p.run(); p.waitUntilExit()
            exit(0)
        }
    }
    // Beenden per Signal (launchd, Strg-C): auf dem Hauptthread aufraeumen (Hue-Lampen zuruecksetzen, Wachhalten)
    var quitSources: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { HueManager.shared.shutdown(); restoreSleepPolicy(); exit(0) }
        src.resume(); quitSources.append(src)
    }
    app.run()
    exit(0)
}

// MARK: - Bildschirm-Reflexion --------------------------------------------------

/// true im Dienst (run): Schreibbefehle gehen an die Nachbildung; Demos melden sie per Notification
var isService = false
/// Keynote-Praesentation/Probelauf laeuft (Keynote.swift): Bildschirm-Reflexion aus
var presentationRunning = false
let mirrorNote = Notification.Name("io.github.doc-clemens.sidepulse-dock.mirror")
let demoNote = Notification.Name("io.github.doc-clemens.sidepulse-dock.demo")
/// Demo: bis wann der zuletzt geschriebene Effekt noch stehen soll (der Dienst wartet so lange)
var demoHoldUntil = Date.distantPast
let overlayNote = Notification.Name("io.github.doc-clemens.sidepulse-dock.overlay")

/// Spielt ein LEDS.LED-Programm so ab wie die SidePulse, damit der Bildschirm dieselben Farben zeigt.
final class LedSim {
    struct Seg { var leds: [Int]; var color: RGB; var dur: Double; var ease: String; var delay: Double }
    enum Step { case set([RGB]); case segs([Seg], Double) }
    var steps: [Step] = []
    var loops = false, scale = 1.0, finished = false
    var idx = 0, stepStart: Double
    var from: [RGB], cur: [RGB]

    init(_ program: String, start: [RGB], now: Double) {
        from = start; cur = start; stepStart = now
        for raw in program.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line == "repeat" { loops = true; break }
            if line.hasPrefix("brightness ") { scale = (Double(line.dropFirst(11).trimmingCharacters(in: .whitespaces)) ?? 255) / 255; continue }
            let toks = line.split(separator: " ")
            if toks.count >= 2, toks.allSatisfy({ $0.hasPrefix("#") || $0 == "off" }) {
                var cs = toks.compactMap { LedSim.color(String($0)) }
                while cs.count < 8 { cs.append(cs.last ?? (0, 0, 0)) }
                steps.append(.set(Array(cs.prefix(8)))); continue
            }
            var segs: [Seg] = []
            for part in line.split(separator: ";") {
                var p = part.trimmingCharacters(in: .whitespaces)
                var leds = Array(0..<8)
                if let colon = p.firstIndex(of: ":"), let i = Int(p[..<colon]) { leds = [i]; p = String(p[p.index(after: colon)...]) }
                let w = p.split(separator: " ").map(String.init)
                guard let c = w.first.flatMap(LedSim.color) else { continue }
                let dur = w.count > 1 ? (LedSim.secs(w[1]) ?? 0) : 0
                var ease = "linear", delay = 0.0
                for x in w.dropFirst(2) { if let s = LedSim.secs(x) { delay = s } else { ease = x } }
                segs.append(Seg(leds: leds, color: c, dur: dur, ease: ease, delay: delay))
            }
            if !segs.isEmpty { steps.append(.segs(segs, segs.map { $0.dur + $0.delay }.max() ?? 0)) }
        }
        if steps.isEmpty { finished = true }
    }
    static func color(_ s: String) -> RGB? {
        if s == "off" { return (0, 0, 0) }
        guard s.hasPrefix("#"), s.count == 7, let v = Int(s.dropFirst(), radix: 16) else { return nil }
        return (Double(v >> 16 & 255), Double(v >> 8 & 255), Double(v & 255))
    }
    static func secs(_ s: String) -> Double? {
        if s.hasSuffix("ms"), let v = Double(s.dropLast(2)) { return v / 1000 }
        if s.hasSuffix("s"), let v = Double(s.dropLast()) { return v }
        return nil
    }
    static func ease(_ e: String, _ u: Double) -> Double {
        switch e {
        case "cosine": return 0.5 - 0.5 * cos(u * .pi)
        case "ease-in": return u * u
        case "ease-out": return 1 - (1 - u) * (1 - u)
        case "pulse": return sin(u * .pi)          // hin und zurueck
        default: return u
        }
    }
    private func values(_ step: Step, at el: Double) -> [RGB] {
        switch step {
        case .set(let cs): return cs
        case .segs(let segs, _):
            var out = from
            for s in segs {
                let u = s.dur <= 0 ? (el >= s.delay ? 1 : 0) : max(0, min(1, (el - s.delay) / s.dur))
                let k = LedSim.ease(s.ease, u)
                for i in s.leds where i >= 0 && i < 8 { out[i] = mix(from[i], s.color, k) }
            }
            return out
        }
    }
    func colors(_ now: Double) -> [RGB] {
        var n = 0
        while !finished {
            let step = steps[idx]
            var dur = 0.0
            if case .segs(_, let d) = step { dur = d }
            let el = now - stepStart
            if el < dur { cur = values(step, at: el); break }
            from = values(step, at: dur); cur = from
            stepStart += dur; idx += 1
            if idx >= steps.count { if loops { idx = 0 } else { finished = true } }
            n += 1
            if n > 64 { stepStart = now; break }   // nach Ruhezustand oder Programmen ohne Dauer nicht endlos aufholen
        }
        return cur.map { ($0.0 * scale, $0.1 * scale, $0.2 * scale) }
    }
}

/// Firmware-LED-Engine (sdled.wasm aus der SidePulse-Software) ueber JavaScriptCore; spielt LEDS.LED wie das Geraet
final class SdLedEngine {
    private let ctx: JSContext
    private let parseFn: JSValue, stepFn: JSValue
    static func wasmPath() -> String? {
        var paths: [String] = []
        if let r = Bundle.main.resourcePath { paths.append(r + "/sdled.wasm") }
        paths.append(home + "/.local/share/sidepulse/venv/lib/python3.13/site-packages/sidepulse/resources/sdled.wasm")
        if let venv = try? FileManager.default.contentsOfDirectory(atPath: home + "/.local/share/sidepulse/venv/lib") {
            for v in venv { paths.append(home + "/.local/share/sidepulse/venv/lib/\(v)/site-packages/sidepulse/resources/sdled.wasm") }
        }
        return paths.first { FileManager.default.fileExists(atPath: $0) }
    }
    init?() {
        guard let path = SdLedEngine.wasmPath(), let data = FileManager.default.contents(atPath: path),
              let c = JSContext() else { return nil }
        ctx = c
        ctx.setObject(data.base64EncodedString(), forKeyedSubscript: "wasmBase64" as NSString)
        ctx.evaluateScript("""
        (function (g) {
          "use strict";
          var bin = atobBytes(wasmBase64);
          function atobBytes(s) {
            var chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
            var lut = {}; for (var i = 0; i < 64; i++) lut[chars.charAt(i)] = i;
            var out = new Uint8Array(Math.floor(s.length * 3 / 4)), n = 0, buf = 0, bits = 0;
            for (var j = 0; j < s.length; j++) {
              var v = lut[s.charAt(j)]; if (v === undefined) continue;
              buf = (buf << 6) | v; bits += 6;
              if (bits >= 8) { bits -= 8; out[n++] = (buf >> bits) & 255; }
            }
            return out.subarray(0, n);
          }
          var inst = new WebAssembly.Instance(new WebAssembly.Module(bin), {});
          var ex = inst.exports, inPtr = ex.sdled_input_ptr(), outPtr = ex.sdled_output_ptr();
          ex.sdled_reset(8, 0);
          g.sdParse = function (text, now) {
            var input = new Uint8Array(ex.memory.buffer, inPtr, 512); input.fill(0);
            var bytes = unescape(encodeURIComponent(text)), len = bytes.length;
            for (var i = 0; i < Math.min(len, 512); i++) input[i] = bytes.charCodeAt(i);
            var p = ex.sdled_parse(8, len > 512 ? 513 : len, Math.floor(now));
            return (p & 1) === 1 ? 0 : ((p >>> 8) & 255);
          };
          g.sdStep = function (now) {
            ex.sdled_step(8, Math.floor(now));
            return Array.prototype.slice.call(new Uint8Array(ex.memory.buffer, outPtr, 24));
          };
        })(this);
        """)
        if let e = ctx.exception { log("LED-Engine (sdled.wasm) nicht ladbar: \(e)"); return nil }
        guard let p = ctx.objectForKeyedSubscript("sdParse"), let s = ctx.objectForKeyedSubscript("sdStep"),
              !p.isUndefined, !s.isUndefined else { return nil }
        parseFn = p; stepFn = s
    }
    /// 0 = ok, sonst Fehlercode der Firmware
    func parse(_ text: String, nowMs: Double) -> Int { Int(parseFn.call(withArguments: [text, nowMs])?.toInt32() ?? -1) }
    func step(nowMs: Double) -> [RGB] {
        let a = (stepFn.call(withArguments: [nowMs])?.toArray() as? [NSNumber]) ?? []
        guard a.count >= 24 else { return Array(repeating: (0, 0, 0), count: 8) }
        return (0..<8).map { (a[$0 * 3].doubleValue, a[$0 * 3 + 1].doubleValue, a[$0 * 3 + 2].doubleValue) }
    }
}

/// Die einzige Quelle fuer die Reflexion: was tatsaechlich auf der SidePulse steht (LEDS.LED),
/// abgespielt mit der Firmware-Engine. Eigene Schreibbefehle werden sofort uebernommen (ohne Zuruecklesen);
/// alles andere (Daemon, Profil-Animationen, andere Programme) kommt ueber die Datei.
final class LedMirror {
    static let shared = LedMirror()
    private let engine = SdLedEngine()
    private var fallback: LedSim?
    private var lastText = "", shown: [RGB] = Array(repeating: (0, 0, 0), count: 8)
    private var lastFileCheck = 0.0, fileSource: DispatchSourceFileSystemObject?, fileSourcePath = ""
    private var fileDirty = true, ownUntil = 0.0, lastFileLog = 0.0
    private(set) var engineName = ""

    private init() {
        engineName = engine != nil ? "Firmware-Engine (sdled.wasm)" : "eigener Interpreter (sdled.wasm fehlt)"
        log("Bildschirm-Reflexion: \(engineName), Quelle LEDS.LED")
    }
    static func normalize(_ t: String) -> String {
        t.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    /// SidePulse Dock (oder eine Demo) hat dieses Programm gerade an die SidePulse geschickt
    func wrote(_ program: String) {
        let t = Date().timeIntervalSince1970
        ownUntil = t + 0.6   // bis der Daemon die Datei geschrieben hat, gilt der eigene Befehl
        play(LedMirror.normalize(program), t)
    }
    private func play(_ text: String, _ t: Double) {
        guard text != lastText else { return }
        lastText = text
        if let e = engine {
            let err = e.parse(text, nowMs: t * 1000)
            if err != 0 { log("LEDS.LED von der Engine abgelehnt (Fehler \(err))") }
        } else {
            _ = fallback?.colors(t)
            fallback = LedSim(text, start: shown, now: t)
        }
    }
    /// LEDS.LED auf der SidePulse beobachten: Aenderungsmeldung (vnode) plus Nachlesen 4x/s (FAT-Zeitstempel sind zu grob)
    private func checkFile(_ t: Double) {
        guard fileDirty || t - lastFileCheck >= 0.25 else { return }
        lastFileCheck = t; fileDirty = false
        let vols = ((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []).filter { $0.hasPrefix("SidePulse") }.sorted()
        guard let v = vols.first else { return }
        let path = "/Volumes/\(v)/LEDS.LED"
        if path != fileSourcePath {
            fileSource?.cancel(); fileSource = nil; fileSourcePath = path
            let fd = open(path, O_EVTONLY)
            if fd >= 0 {
                let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: .main)
                src.setEventHandler { [weak self] in
                    self?.fileDirty = true
                    if let ev = self?.fileSource?.data, ev.contains(.delete) || ev.contains(.rename) { self?.fileSourcePath = "" }
                }
                src.setCancelHandler { close(fd) }
                src.resume(); fileSource = src
            }
        }
        guard let d = FileManager.default.contents(atPath: path), let text = String(data: d.prefix(600), encoding: .utf8) else { return }
        let n = LedMirror.normalize(text)
        if !n.isEmpty && t >= ownUntil && n != lastText {
            if t - lastFileLog > 10 { lastFileLog = t; log("Reflexion: Programm aus LEDS.LED uebernommen (\(n.split(separator: "\n").first ?? ""))") }
            play(n, t)
        }
    }
    /// fuer `overlay debug`: aktuelles Programm und Farben
    func dump() -> String {
        "Engine: \(engineName)\nProgramm:\n\(lastText)\nFarben: " + shown.map { hex($0) }.joined(separator: " ") + "\n"
    }
    /// zuletzt berechnete Farben (fuer das Menueleisten-Symbol, ohne die Engine erneut zu takten)
    var current: [RGB] { shown }
    func colors(_ t: Double) -> [RGB] {
        checkFile(t)
        if let e = engine { shown = e.step(nowMs: t * 1000) }
        else if let f = fallback { shown = f.colors(t) }
        return shown
    }
}

struct OverlaySettings: Codable {
    var enabled = true, reverse = false, allScreens = false
    var height = 52.0, strength = 0.4
    static var path: String { home + "/.config/sidepulse-dock/overlay.json" }
    static func load() -> OverlaySettings {
        guard let d = FileManager.default.contents(atPath: path),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return OverlaySettings() }
        var s = OverlaySettings()
        if let v = o["enabled"] as? Bool { s.enabled = v }
        if let v = o["reverse"] as? Bool { s.reverse = v }
        if let v = o["all_screens"] as? Bool { s.allScreens = v }
        if let v = o["height"] as? Double { s.height = max(16, min(200, v)) }
        if let v = o["strength"] as? Double { s.strength = max(0.05, min(0.8, v)) }
        return s
    }
    func save() {
        let o: [String: Any] = ["enabled": enabled, "reverse": reverse, "all_screens": allScreens, "height": height, "strength": strength]
        try? FileManager.default.createDirectory(atPath: (OverlaySettings.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: URL(fileURLWithPath: OverlaySettings.path), options: .atomic)
        }
    }
}

/// Wo ist das Dock? Mit Bedienungshilfen-Erlaubnis genau (AX-Liste der Dock-App), sonst aus den Dock-Einstellungen geschaetzt.
/// nil: Dock ausgeblendet oder links/rechts
final class DockTracker {
    private var prompted = false, loggedMode = ""
    func frame(on screen: NSScreen?) -> NSRect? {
        guard let s = screen else { return nil }
        let gap = s.visibleFrame.minY - s.frame.minY
        if let r = axFrame(), r.width > 20 {
            mode("genau (Bedienungshilfen)")
            // echte Lage des Docks: bei automatischem Ausblenden (und im Vollbild) faehrt es unter den Bildschirmrand,
            // dann ist hier nichts mehr sichtbar und die Reflexion geht mit aus bzw. faehrt mit hoch
            let primaryH = NSScreen.screens.first?.frame.height ?? s.frame.height
            let top = primaryH - r.minY                         // AX: oben links -> Cocoa: unten links
            let shown = top - s.frame.minY
            guard r.width > r.height, r.midX > s.frame.minX, r.midX < s.frame.maxX, shown > 6 else { return nil }
            // beginnt an der Unterkante des Docks und faehrt mit ihm hoch und runter
            return NSRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
        }
        guard gap > 8 else { return nil }                       // unten kein sichtbares Dock
        mode("geschaetzt (ohne Bedienungshilfen)")
        let w = min(s.frame.width, estimateWidth(tile: max(16, gap - 18)))
        return NSRect(x: s.frame.midX - w / 2, y: s.frame.minY, width: w, height: gap)
    }
    private func mode(_ m: String) { if m != loggedMode { loggedMode = m; log("Bildschirm-Reflexion: Dockbreite \(m)") } }
    private func axFrame() -> CGRect? {
        if !AXIsProcessTrusted() {
            if !prompted {
                prompted = true
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            }
            return nil
        }
        guard let d = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let app = AXUIElementCreateApplication(d.processIdentifier)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &children) == .success,
              let arr = children as? [AXUIElement] else { return nil }
        for el in arr {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            guard (role as? String) == "AXList" else { continue }
            var pos: CFTypeRef?, size: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pos)
            AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &size)
            var p = CGPoint.zero, sz = CGSize.zero
            if let pos, CFGetTypeID(pos) == AXValueGetTypeID() { AXValueGetValue(pos as! AXValue, .cgPoint, &p) }
            if let size, CFGetTypeID(size) == AXValueGetTypeID() { AXValueGetValue(size as! AXValue, .cgSize, &sz) }
            if sz.width > 0 { return CGRect(origin: p, size: sz) }
        }
        return nil
    }
    private func estimateWidth(tile: Double) -> Double {
        let d = UserDefaults(suiteName: "com.apple.dock")
        let apps = (d?.array(forKey: "persistent-apps") as? [[String: Any]]) ?? []
        let others = d?.array(forKey: "persistent-others")?.count ?? 0
        let ids = Set(apps.compactMap { ($0["tile-data"] as? [String: Any])?["bundle-identifier"] as? String })
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleIdentifier != "com.apple.finder" && !ids.contains($0.bundleIdentifier ?? "")
        }.count
        let showRecents = d?.object(forKey: "show-recents") as? Bool ?? true
        let recents = showRecents ? max(running, min(3, d?.array(forKey: "recent-apps")?.count ?? 0)) : running
        let n = 1 + apps.count + recents + others + 1             // Finder, Apps, Zuletzt/laufend, Ordner, Papierkorb
        let seps = 1 + (recents > 0 ? 1 : 0)
        return Double(n) * tile + Double(seps) * tile * 0.35 + tile * 0.3
    }
}

/// Randloses, durchklickbares Leuchtband am unteren Bildschirmrand (Core Animation, ~30 Bilder/s).
final class GlowOverlay {
    var settings = OverlaySettings.load()
    var forceAllScreens = false, disabledByFlag = false
    private var panels: [(panel: NSPanel, layer: CALayer, top: Double)] = []
    private var locked = false, asleep = false, visible = false
    private var darkSince: Double?
    private var lastKey = "", geometryKey = "", lastGeometryCheck = 0.0

    func start() {
        let dn = DistributedNotificationCenter.default()
        for (n, l) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false),
                       ("com.apple.screensaver.didstart", true), ("com.apple.screensaver.didstop", false)] {
            dn.addObserver(forName: Notification.Name(n), object: nil, queue: .main) { [weak self] _ in self?.locked = l; self?.rebuild() }
        }
        dn.addObserver(forName: overlayNote, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.settings = OverlaySettings.load(); log("Bildschirm-Reflexion: \(self.active ? "an" : "aus")"); self.rebuild()
        }
        dn.addObserver(forName: Notification.Name("io.github.doc-clemens.sidepulse-dock.huesim"), object: nil, queue: .main) { n in HueSimWindow.show(stable: (n.object as? String) == "stable") }
        dn.addObserver(forName: Notification.Name("io.github.doc-clemens.sidepulse-dock.dump"), object: nil, queue: .main) { _ in
            try? LedMirror.shared.dump().write(toFile: home + "/Library/Logs/sidepulse-dock-reflexion.txt", atomically: true, encoding: .utf8)
        }
        dn.addObserver(forName: mirrorNote, object: nil, queue: .main) { n in
            if let p = n.userInfo?["p"] as? String { LedMirror.shared.wrote(p) }
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.asleep = true; self?.rebuild() }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.asleep = false; self?.rebuild() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.rebuild() }
        for n in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.lastCoverCheck = 0; self?.lastDockCheck = 0 }
        }
        rebuild()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
    }
    var active: Bool { settings.enabled && !disabledByFlag && !locked && !asleep }

    /// Bildschirm mit dem Dock (unten sichtbar), sonst der Hauptbildschirm
    private func dockScreen() -> NSScreen? {
        NSScreen.screens.first { $0.visibleFrame.minY - $0.frame.minY > 8 } ?? NSScreen.screens.first
    }
    private func geometry() -> String {
        guard let s = dockScreen() else { return "" }
        return "\(s.frame)|\(s.visibleFrame.minY)"
    }
    private var target = NSRect.zero, current = NSRect.zero, lastDockCheck = 0.0
    private var covered = false, lastCoverCheck = 0.0, loggedCovered: String? = nil
    /// Deckt ein Fenster einer anderen App den ganzen Bildschirm ab (Keynote-Praesentation, Vollbild, Videos)?
    /// Dann ist das Dock nicht zu sehen, auch wenn es laut Bedienungshilfen noch an seinem Platz steht.
    private func screenCovered(_ screen: NSScreen?) -> Bool {
        guard let s = screen, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let primaryH = NSScreen.screens.first?.frame.height ?? s.frame.height
        // Bildschirm in Fenster-Koordinaten (oben links)
        let scr = CGRect(x: s.frame.minX, y: primaryH - s.frame.maxY, width: s.frame.width, height: s.frame.height)
        let me = ProcessInfo.processInfo.processIdentifier
        var who: String? = nil
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int ?? -1) >= 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let bd = w[kCGWindowBounds as String] as? [String: Any],
                  let b = CGRect(dictionaryRepresentation: bd as CFDictionary) else { continue }
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            if ["Dock", "Window Server", "WindowManager", "Wallpaper", "Control Center", "Notification Center", "SystemUIServer"].contains(owner) { continue }
            if b.minX <= scr.minX + 1 && b.minY <= scr.minY + 1 && b.maxX >= scr.maxX - 1 && b.maxY >= scr.maxY - 1 { who = owner; break }
        }
        if who != loggedCovered { loggedCovered = who; log(who.map { "Bildschirm-Reflexion aus: Vollbild (\($0))" } ?? "Bildschirm-Reflexion: Vollbild vorbei") }
        return who != nil
    }

    func rebuild() {
        for p in panels { p.panel.orderOut(nil) }
        panels = []; visible = false; lastKey = ""; current = .zero
        geometryKey = geometry()
        guard active, let s = dockScreen() else { return }
        // ganz unten, knapp unter dem Dock und nur so breit wie das Dock: der Schein leuchtet durch das Dock,
        // volle LED-Helligkeit reicht bis an seine Oberkante
        let p = NSPanel(contentRect: NSRect(x: s.frame.midX - 100, y: s.frame.minY, width: 200, height: 40),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]   // ohne .fullScreenAuxiliary: in Vollbild-Spaces (Dock ausgeblendet) keine Reflexion
        p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false; p.animationBehavior = .none
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40)); v.wantsLayer = true
        let l = CALayer()
        l.frame = v.bounds; l.contentsGravity = .resize
        l.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        l.magnificationFilter = .linear; l.minificationFilter = .linear
        v.layer?.addSublayer(l)
        p.contentView = v
        panels.append((p, l, 0.94))
        updateDock(force: true)
    }

    /// Dock-Rahmen nachfuehren (1x/s); Breite und Lage gleiten weich hinterher
    private func updateDock(force: Bool = false) {
        let t = Date().timeIntervalSince1970
        if force || t - lastDockCheck >= 0.15 {   // oft genug, um dem Ein-/Ausfahren des Docks zu folgen
            lastDockCheck = t
            if t - lastCoverCheck >= 0.5 || force { lastCoverCheck = t; covered = presentationRunning || screenCovered(dockScreen()) }
            // Praesentation oder Vollbild (Dock ausgeblendet): keine Reflexion, sonst leuchtet sie ueber die Folien
            target = covered ? .zero : (dock.frame(on: dockScreen()) ?? .zero)
            if current == .zero { current = target }
        }
        guard let p = panels.first else { return }
        if target == .zero { if visible || p.panel.isVisible { p.panel.orderOut(nil) }; visible = false; return }
        let k = 0.22
        let n = NSRect(x: current.minX + (target.minX - current.minX) * k, y: target.minY,
                       width: current.width + (target.width - current.width) * k, height: target.height)
        current = abs(n.minX - target.minX) < 0.5 && abs(n.width - target.width) < 0.5 ? target : n
        let r = NSRect(x: current.minX, y: current.minY, width: current.width, height: current.height + 5)
        if p.panel.frame != r {
            p.panel.setFrame(r, display: false)
            // mit der Eckrundung des Docks beschneiden, damit nichts ueber die runden Ecken hinausragt
            if let host = p.panel.contentView?.layer {
                let b = CGRect(x: 0, y: 0, width: r.width, height: current.height)
                let rad = min(b.height * 0.4, b.width / 2, 26)
                let m = (host.mask as? CAShapeLayer) ?? CAShapeLayer()
                CATransaction.begin(); CATransaction.setDisableActions(true)
                m.frame = CGRect(origin: .zero, size: r.size)
                m.path = CGPath(roundedRect: b, cornerWidth: rad, cornerHeight: rad, transform: nil)
                host.mask = m
                CATransaction.commit()
            }
        }
        panels[0].top = current.height / r.height
    }
    let dock = DockTracker()

    // kleines Bild (192 x 48), das Core Animation weich auf die Fensterflaeche hochskaliert
    private let bw = 96, bh = 24
    private var pixels = [UInt32](repeating: 0, count: 96 * 24)
    private let fadeLUT: [Double] = (0...256).map { pow(1 - Double($0) / 256, 1.25) }   // Ausblendung nach oben
    private var heights = [Double](repeating: 0, count: 8), lastTick = 0.0
    /// langsames Wogen der Lichtkante je LED (zwei Sinus mit eigener Periode 2,5-6 s und Phase), ca. +-15 %
    private var vary = [Double](repeating: 0, count: 8), lastVaryRender = 0.0
    private let varyParams: [(Double, Double, Double, Double)] = (0..<8).map { i in
        let h = Double(hash2(i, 11) % 1000) / 1000, g = Double(hash2(i, 29) % 1000) / 1000
        return (2.5 + 3.5 * h, 3.1 + 2.9 * g, h * 6.283, g * 6.283)
    }

    private func tick() {
        let t = Date().timeIntervalSince1970
        var leds = LedMirror.shared.colors(t)
        let dt = min(0.2, max(0, t - lastTick)); lastTick = t
        guard active else { return }
        if t - lastGeometryCheck > 2 { lastGeometryCheck = t; if geometry() != geometryKey { rebuild() } }
        let before = current
        updateDock()
        if target == .zero { return }
        let resized = current != before
        if settings.reverse { leds.reverse() }
        // Helligkeit je LED; die Hoehe folgt geglaettet (~100 ms), damit nichts zappelt
        // Dynamik nur fuers Dock gestaucht: dunkle LEDs deutlich sichtbarer, helle kaum staerker
        let bright = leds.map { c -> Double in let m = max(c.0, c.1, c.2); return m < 2 ? 0 : pow(m / 255, 0.45) }
        let k = 1 - exp(-dt / 0.1)
        var moving = false
        for i in 0..<8 {
            let d = bright[i] - heights[i]
            if abs(d) > 0.002 { moving = true }
            heights[i] += d * k
        }
        if (bright.max() ?? 0) < 0.008 && (heights.max() ?? 0) < 0.01 {
            if darkSince == nil { darkSince = t }
            if visible, t - (darkSince ?? t) > 1.0 { for p in panels { p.panel.orderOut(nil) }; visible = false }
            if !visible { return }
        } else { darkSince = nil }
        for i in 0..<8 {
            let p = varyParams[i]
            vary[i] = 0.09 * sin(2 * .pi * t / p.0 + p.2) + 0.06 * sin(2 * .pi * t / p.1 + p.3)
        }
        let key = leds.map { "\(Int($0.0)),\(Int($0.1)),\(Int($0.2))" }.joined(separator: ";")
        // ruhige LEDs: nur das Wogen, dafuer reichen 15 Bilder/s
        if key == lastKey && !moving && !resized && visible && t - lastVaryRender < 1.0 / 15 { return }
        lastVaryRender = t
        lastKey = key
        for p in panels { p.layer.contents = render(leds, top: p.top) }
        if !visible { for p in panels { p.panel.orderFrontRegardless() }; visible = true }
    }

    /// Test: ein Bild mit diesen LED-Farben als PNG (auf dunkelgrauem Grund) schreiben
    func preview(_ leds: [RGB], path: String, top: Double = 0.93) {
        heights = leds.map { c -> Double in let m = max(c.0, c.1, c.2); return m < 2 ? 0 : pow(m / 255, 0.45) }
        guard let img = render(leds, top: top),
              let ctx = CGContext(data: nil, width: 1512, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1512, height: 160))
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1512, height: 84))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.25)); ctx.fill(CGRect(x: 0, y: 78, width: 1512, height: 1))   // Dock-Oberkante
        if let out = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, out, nil); CGImageDestinationFinalize(dest)
        }
    }

    /// Bild rechnen: je Spalte Farbe und Hoehe aus den 8 LEDs (gaussisch interpoliert), aussen auf Minimum auslaufend
    private func render(_ leds: [RGB], top: Double) -> CGImage? {
        let sigma = 0.62 / 8, strength = settings.strength
        for x in 0..<bw {
            let fx = (Double(x) + 0.5) / Double(bw)
            var r = 0.0, g = 0.0, b = 0.0, hh = 0.0, wsum = 0.0, spot = 0.0, vv = 0.0
            for i in 0..<8 {
                let d = (fx - (Double(i) + 0.5) / 8) / sigma
                let w = exp(-d * d)
                r += leds[i].0 * w; g += leds[i].1 * w; b += leds[i].2 * w
                hh += heights[i] * w; vv += vary[i] * w; wsum += w; spot = max(spot, w)
            }
            r /= wsum; g /= wsum; b /= wsum; hh /= wsum; vv /= wsum
            let mx = max(r, g, b)
            // Randauslauf ueber die aeusseren 9 % (smoothstep)
            let e0 = min(1, min(fx, 1 - fx) / 0.09), edge = e0 * e0 * (3 - 2 * e0)
            let lum = mx / 255, white = min(r, g, b) / 255
            // an, aber sehr dunkel: mindestens ~13 % Deckkraft (Farbton bleibt, nur heller)
            var alpha = max(0.13 * min(1, mx / 12), min(0.85, strength * pow(lum, 0.45) * (1 + 0.3 * white))) * (0.25 + 0.75 * edge) * (0.78 + 0.22 * spot)
            // Hoehe: dunkel ein schmaler Saum (12 %), volle Helligkeit bis zur Dock-Oberkante
            // Hoehe nach Helligkeit, dazu das Wogen; oben weich gestaucht, damit es an der Dock-Oberkante bleibt
            var hb = (0.12 + 0.95 * hh * (0.15 + 0.85 * edge)) * (1 + vv)
            if hb > 0.88 { hb = 0.88 + (1 - exp(-(hb - 0.88) / 0.15)) * 0.15 }
            let hn = hb * top
            alpha *= 1 + 0.33 * vv   // Deckkraft schwingt minimal mit (+-5 %)
            if mx < 2 { alpha = 0 }
            // LED = Massstab: die LEDs setzen die Werte linear um, der Bildschirm mit sRGB-Gamma.
            // Den Farbton daher von linear nach sRGB umrechnen, sonst wirkt z. B. LED-Magenta am Bildschirm lila.
            func enc(_ v: Double) -> Double { v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055 }
            // Weisspunkt der LEDs (MenuBar.swift ledToScreen): was am Geraet weiss wirkt, ist auch im Dock weiss
            let ws = ledToScreen(r, g, b), wm = max(ws.0, ws.1, ws.2, 0.0001)
            var cr = mx > 0 ? enc(ws.0 / wm) : 0, cg = mx > 0 ? enc(ws.1 / wm) : 0, cb = mx > 0 ? enc(ws.2 / wm) : 0
            // Saettigung leicht anheben (+10 %), damit die Farben im Dock etwas mehr leuchten
            let gray = (cr + cg + cb) / 3
            cr = max(0, min(1, gray + (cr - gray) * 1.1)); cg = max(0, min(1, gray + (cg - gray) * 1.1)); cb = max(0, min(1, gray + (cb - gray) * 1.1))
            let inv = 1 / max(0.02, hn) / Double(bh)
            pixels.withUnsafeMutableBufferPointer { buf in
                for y in 0..<bh {
                    let u = (Double(y) + 0.5) * inv   // 0 = unten, 1 = Lichtkante
                    let a = u < 1 ? alpha * fadeLUT[Int(u * 256)] : 0
                    let A = UInt32(max(0, min(255, a * 255)))
                    buf[(bh - 1 - y) * bw + x] = UInt32(cr * Double(A)) | UInt32(cg * Double(A)) << 8 | UInt32(cb * Double(A)) << 16 | A << 24   // Zeile 0 ist oben
                }
            }
        }
        return pixels.withUnsafeMutableBytes { raw -> CGImage? in
            guard let ctx = CGContext(data: raw.baseAddress, width: bw, height: bh, bitsPerComponent: 8, bytesPerRow: bw * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            return ctx.makeImage()
        }
    }
}

// MARK: - install-profile ------------------------------------------------------

func installProfile(dir: String) throws {
    let profURL = URL(fileURLWithPath: dir).appendingPathComponent("sidepulse-dock-profile.json")
    let profile = try JSONSerialization.jsonObject(with: Data(contentsOf: profURL)) as! [String: Any]
    let selections = profile["animations"] as! [String: String]
    let custom = profile["custom_animations"] as! [String: [String: String]]
    let path = settingsPath()
    let base = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: base + "/animations", withIntermediateDirectories: true)
    var settings: [String: Any] = [:]
    if let d = FileManager.default.contents(atPath: path) {
        settings = (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        try? d.write(to: URL(fileURLWithPath: path + ".vor-sidepulse-dock"))
    }
    var customSettings = settings["custom_agent_animations"] as? [String: Any] ?? [:]
    for (id, entry) in custom {
        let file = String(id.dropFirst("custom:".count)) + ".LED"
        try entry["program"]!.write(toFile: base + "/animations/" + file, atomically: true, encoding: .utf8)
        customSettings[id] = ["name": entry["name"]!, "file": file]
    }
    var profiles = settings["agent_animation_profiles"] as? [String: Any] ?? [:]
    profiles["profile:sidepulse-dock"] = ["name": profile["name"] as! String, "animations": selections]
    var active: [String: Any] = [:]
    for (mode, id) in selections { active[mode] = ["style": id, "custom_program": ""] }
    settings["custom_agent_animations"] = customSettings
    settings["agent_animation_profiles"] = profiles
    settings["agent_animations"] = active
    let out = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
    try out.write(to: URL(fileURLWithPath: path), options: .atomic)
    print("Profil \"SidePulse Dock\" eingetragen und aktiviert: \(path)")
}

// MARK: - Demos ------------------------------------------------------------------

/// Equalizer-Demo: echte Musik, falls Apple Music spielt und Audio ankommt, sonst synthetischer Beat (122 BPM)
@discardableResult
func demoEQ(_ d: Device, seconds: Double) -> Int {
    let eq = Equalizer(), tap = MusicTap()
    eq.gainDB = Double(env["SIDEPULSE_DOCK_EQ_GAIN"] ?? "") ?? 0
    let objs = musicAudioObjects()
    var real = !objs.isEmpty && objs.contains { audioU32($0, kAudioProcessPropertyIsRunningOutput) == 1 }
    if real { tap.start(processes: objs); print("  Equalizer mit Apple Music") } else { print("  Equalizer, synthetischer Beat (Apple Music spielt nicht)") }
    fflush(stdout)
    let start = Date(); var last = start, heard = false
    while Date().timeIntervalSince(start) < seconds {
        usleep(70_000)
        let now = Date(), el = now.timeIntervalSince(start), dt = now.timeIntervalSince(last); last = now
        var rms = 0.0, bass = 0.0
        if real {
            let r = tap.analyzer.take(); rms = r.rms; bass = r.bass; if r.peak > 0 { heard = true }
            if !heard && el > 1.5 {   // aus dem Terminal fehlt oft die Audio-Berechtigung: dann synthetisch
                real = false; tap.stop(); print("  (kein Audio von Music hier im Terminal, weiter mit synthetischem Beat)"); fflush(stdout)
            }
        }
        if !real {
            let bp = (el / (60.0 / 122)).truncatingRemainder(dividingBy: 1)
            let kick = exp(-bp * 9), swell = 0.55 + 0.45 * sin(el * 0.7)
            rms = 0.05 * swell + 0.12 * kick + 0.02 * Double.random(in: 0...1)
            bass = 0.11 * kick * (Int(el / (60.0 / 122)) % 8 == 7 ? 0.3 : 1)
        }
        eq.update(rms: rms, bass: bass, dt: dt, now: now)
        d.write(eq.program(now: now, fade: min(1, (seconds - el) / 1.0)), hold: 0.5)
    }
    tap.stop()
    return eq.beats
}

/// Programm aus den installierten SidePulse-Animationen (Claude-Lauflicht/-Fertig kommen sonst aus dem Profil)
func installedAnimation(_ name: String) -> String {
    let base = (settingsPath() as NSString).deletingLastPathComponent + "/animations/"
    let here = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
    for p in [base + name, (Bundle.main.resourcePath ?? here) + "/animations/" + name, here + "/" + name] {
        if let s = try? String(contentsOfFile: p, encoding: .utf8) { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    return "off"
}

/// Siri-Demo: Zuhoeren 5 s (synthetische Stimme), Verarbeiten 4 s, Antworten 5 s, Ausklang 2 s
func demoSiri(_ d: Device) {
    let sl = SiriLight(), t0 = Date()
    for (state, secs, label) in [("listen", 12.0, "Zuhoeren (erst Ruhe, dann Stimme)"), ("think", 4.0, "Verarbeiten"), ("speak", 5.0, "Antworten"), ("fade", 1.0, "Ausklang")] {
        print("  Siri: \(label)"); fflush(stdout)
        let start = Date(); var last = start
        while Date().timeIntervalSince(start) < secs {
            usleep(90_000)   // hoechstens ~11 Schreibbefehle/s
            let now = Date(), st = now.timeIntervalSince(start), dt = now.timeIntervalSince(last); last = now
            // Silben: 4-6 Hz Huellkurve mit Pausen zwischen Woertern
            let voice = state == "listen" ? (st > 6 && st < 11 ? siriSyntheticVoice(st * 0.8) : 0) : state == "speak" ? siriSyntheticVoice(st) : 0
            if state == "speak" { sl.feed(rms: voice, dt: dt, attack: 0.08, release: 0.3) } else { sl.feed(rms: voice, dt: dt) }
            d.write(sl.program(state, t: now.timeIntervalSince(t0), st: st), hold: 0.5)
        }
    }
}

/// Akku-Demo: je 3 s 100 %, 60 %, 30 %, 20 %, 8 %, laden 50 %
func demoBattery(_ d: Device) {
    for (p, ch) in [(100, false), (60, false), (30, false), (20, false), (8, false), (50, true)] {
        print("  Akku \(p) %\(ch ? ", laedt" : "")"); fflush(stdout)
        d.write(batteryProgram(BatteryState(pct: p, charging: ch, onAC: ch)), hold: 3.5); usleep(3_000_000)
    }
}

/// Alles nacheinander: jede Station per write_led mit Haltezeit, dazwischen ~1 s aus
func demoTour(_ d: Device) {
    var station = 0
    func say(_ text: String, _ secs: Double) {
        station += 1
        let line = "\(station). \(text) (\(Int(secs)) s)"
        print(line); fflush(stdout); log("Tour: " + line)
    }
    func pause() { d.write("off 300ms", hold: 1.2); usleep(1_000_000) }
    func show(_ prog: String, _ secs: Double) { d.write(prog, hold: secs + 0.5); usleep(UInt32(secs * 1_000_000)) }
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
    print("SidePulse-Tour: alles, was SidePulse Dock zeigen kann (~2 min)"); fflush(stdout); log("Tour beginnt")
    say("Claude: Sprach-Pegel (Dunkelorange ueber Weiss bis helles Gruen)", 6); meter(claudeTheme, 6); pause()
    say("Claude arbeitet: Lauflicht", 8); show(installedAnimation("claude-scanner.LED"), 8); pause()
    say("Claude fertig: Blinken, dann Glimmen", 8)
    d.write(installedAnimation("claude-done.LED"), hold: 2); usleep(1_400_000); show(breatheProgram, 6.6); pause()
    say("Claude fragt: Doppelblinken ins Weiss", 6); show(attentionProgram("#2A0800"), 6); pause()
    say("Ruhelicht (Claude arbeitet, Laptop zugeklappt)", 6); show(restProgram, 6); pause()
    say("ChatGPT: Sprach-Pegel (Blau)", 5); meter(codexTheme, 5); pause()
    say("ChatGPT arbeitet: Lauflicht", 6); show(codexTheme.scanner!, 6); pause()
    say("ChatGPT fertig: Blinken, dann Glimmen", 6)
    d.write(codexTheme.done!, hold: 2); usleep(1_400_000); show(codexTheme.glimmer, 4.6); pause()
    say("ChatGPT fragt: Doppelblinken auf Marineblau", 5); show(codexTheme.attentionProg!, 5); pause()
    say("Geteilt: beide arbeiten (Claude links, ChatGPT rechts)", 6); split("working", "working", 6)
    say("Geteilt: Claude fertig, ChatGPT arbeitet", 5); split("flash", "working", 5)
    say("Geteilt: Claude fragt, ChatGPT glimmt", 5); split("attention", "glimmer", 5); pause()
    say("Equalizer zu Apple Music", 10); demoEQ(d, seconds: 10)
    pause()
    say("Siri: Zuhoeren, Verarbeiten, Antworten, Ausklang", 16); demoSiri(d); pause()
    say("Akkustand im Leerlauf: 100, 60, 30, 20, 8 %, laden 50 %", 18); demoBattery(d)
    say("aus, danach uebernimmt der Dienst wieder", 1)
    d.write("off 400ms cosine", hold: 0)
    print("Tour fertig"); log("Tour fertig")
}

// MARK: - main -------------------------------------------------------------------

var argv = Array(CommandLine.arguments.dropFirst())
let cmd = argv.isEmpty ? "run" : argv.removeFirst()
/// Doppelklick im Programme-Ordner (ohne Argumente): der Dienst gehoert launchd. Steckt die SidePulse, dort starten;
/// sonst nur Menueleiste mit ausgegrautem Panel, bis sie eingesteckt wird
func manualLaunch() -> Never {
    let job = "gui/\(getuid())/io.github.doc-clemens.sidepulse-dock"
    func present() -> Bool { ((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []).contains { $0.hasPrefix("SidePulse") } }
    func kickstart() {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl"); p.arguments = ["kickstart", job]
        try? p.run(); p.waitUntilExit()
    }
    if present() { kickstart(); exit(0) }
    // ohne SidePulse: voller Dienst in diesem Prozess (Reflexion, Hue, Simulator), bis eine SidePulse eingesteckt wird
    log("von Hand gestartet, keine SidePulse: laufe ohne Geraet")
    runLoop(args: ["--match", "claude,codex,chatgpt", "--always", "--handoff"])
}

switch cmd {
case "run" where CommandLine.arguments.count == 1:
    manualLaunch()
case "run":
    runLoop(args: argv)
case "install-profile":
    do { try installProfile(dir: argv.first ?? ".") } catch { log("Fehler: \(error)"); exit(1) }
case "permcheck":   // Berechtigungen pruefen; per `open -W -a "SidePulse Dock" --args permcheck <datei>` als App starten
    let outPath = argv.first ?? "/dev/stdout"
    var lines: [String] = []
    let mic = AVCaptureDevice.authorizationStatus(for: .audio)
    lines.append("Mikrofon: " + (mic == .authorized ? "erlaubt" : mic == .denied ? "verweigert" : mic == .restricted ? "eingeschraenkt" : "noch nicht gefragt"))
    let tap = MusicTap(); tap.global = true; tap.label = "Systemaudio (Test)"
    tap.start(processes: [])
    usleep(300_000)
    let snd = NSSound(named: "Tink"); snd?.volume = 0.15; snd?.play()
    var peak = 0.0
    for _ in 0..<15 { usleep(100_000); peak = max(peak, tap.analyzer.take().peak) }
    tap.stop()
    lines.append("Systemaudio: " + (peak > 0 ? String(format: "erlaubt (Testton gehoert, Spitze %.3f)", peak) : "kein Signal (nicht erlaubt oder Ton stumm)"))
    try? (lines.joined(separator: "\n") + "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
    print(lines.joined(separator: "\n"))
case "overlay":
    var o = OverlaySettings.load()
    let sub = argv.first ?? "status", val = argv.count > 1 ? argv[1] : ""
    switch sub {
    case "on", "an": o.enabled = true
    case "off", "aus": o.enabled = false
    case "reverse", "umkehren": o.reverse = val.isEmpty ? !o.reverse : (val == "on" || val == "an")
    case "all-screens": o.allScreens = val.isEmpty ? !o.allScreens : (val == "on" || val == "an")
    case "height", "hoehe": if let v = Double(val) { o.height = max(16, min(200, v)) }
    case "strength", "staerke": if let v = Double(val) { o.strength = max(0.05, min(0.8, v)) }
    case "status": break
    case "debug":
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("io.github.doc-clemens.sidepulse-dock.dump"), object: nil, userInfo: nil, deliverImmediately: true)
        usleep(400_000)
        print((try? String(contentsOfFile: home + "/Library/Logs/sidepulse-dock-reflexion.txt", encoding: .utf8)) ?? "keine Antwort vom Dienst")
        exit(0)
    default: print("Aufruf: sidepulse-dock overlay on|off|reverse [on|off]|all-screens [on|off]|height <pt>|strength <0.05-0.8>"); exit(1)
    }
    if sub != "status" {
        o.save()
        DistributedNotificationCenter.default().postNotificationName(overlayNote, object: nil, userInfo: nil, deliverImmediately: true)
    }
    print("Bildschirm-Reflexion: \(o.enabled ? "an" : "aus"), Hoehe \(Int(o.height)) pt, Staerke \(o.strength), Richtung \(o.reverse ? "LED 7 links" : "LED 0 links"), \(o.allScreens ? "alle Bildschirme" : "Hauptbildschirm")")
case "hue-sim":   // Simulationsfenster fuer Strip und Washer in der laufenden App oeffnen
    DistributedNotificationCenter.default().postNotificationName(Notification.Name("io.github.doc-clemens.sidepulse-dock.huesim"), object: argv.first == "stable" ? "stable" : nil, userInfo: nil, deliverImmediately: true)
case "led-sim":   // Test: led-sim <datei.LED> [schritte]: Firmware-Engine gegen eigenen Interpreter
    let text = (try? String(contentsOfFile: argv.first ?? "", encoding: .utf8)) ?? "off 1ms"
    let steps = argv.count > 1 ? Int(argv[1]) ?? 20 : 20
    guard let eng = SdLedEngine() else { print("sdled.wasm nicht gefunden"); exit(1) }
    print("Parse:", eng.parse(LedMirror.normalize(text), nowMs: 0))
    let own = LedSim(LedMirror.normalize(text), start: Array(repeating: (0, 0, 0), count: 8), now: 0)
    var maxDiff = 0.0
    for i in 0..<steps {
        let t = Double(i) * 0.1
        let a = eng.step(nowMs: t * 1000), b = own.colors(t)
        let d = zip(a, b).map { max(abs($0.0 - $1.0), abs($0.1 - $1.1), abs($0.2 - $1.2)) }.max() ?? 0
        maxDiff = max(maxDiff, d)
        print(String(format: "%4.1f ", t) + a.map { String(format: "%02X%02X%02X", Int($0.0), Int($0.1), Int($0.2)) }.joined(separator: " ") + String(format: "  diff %3.0f", d))
    }
    print(String(format: "max. Abweichung eigener Interpreter: %.0f", maxDiff))
case "icon-window":   // Vorschaufenster mit dem Menueleisten-Symbol im laufenden Dienst oeffnen
    DistributedNotificationCenter.default().postNotificationName(iconWindowNote, object: nil, userInfo: nil, deliverImmediately: true)
    print("Vorschaufenster geoeffnet (falls SidePulse Dock laeuft)"); exit(0)
case "menu-preview":   // Test: menu-preview <png>: Menueleisten-Symbol in mehreren Zustaenden
    menuIconPreview(path: argv.first ?? "/tmp/menu-icon.png"); exit(0)
case "overlay-preview":   // Test: overlay-preview <png> <8 Hexfarben>
    let cs = argv.dropFirst().compactMap { LedSim.color($0.hasPrefix("#") ? $0 : "#" + $0) }
    GlowOverlay().preview(cs.count == 8 ? cs : Array(repeating: (255, 160, 64), count: 8), path: argv.first ?? "/tmp/overlay.png")
case "reset-awake":   // fuer uninstall.sh: SidePulse zurueck auf "When Agents Work"
    if sleepPolicy() == "always" { setSleepPolicy("agents"); print("SidePulse-Wachhalten zurueck auf \"agents\"") } else { print("SidePulse-Wachhalten: \(sleepPolicy() ?? "?") (unveraendert)") }
case "keynote":
    keynoteCLI(argv)
case "status":
    let d = Device()
    print(d.refresh() ? "Daemon ok, Modus \(d.mode), Geraete: \(d.targets.map { $0.target })" : "Daemon nicht erreichbar")
    print("Mikrofon:", recordingMatch(names: ["claude"], any: true) ?? "niemand nimmt auf")
case "demo" where argv.first == "battery-flash", "battery-flash":
    // laufenden Dienst den Akku-Flash zeigen lassen (wie beim Anstecken/Abziehen/Zuklappen)
    DistributedNotificationCenter.default().postNotificationName(battFlashNote, object: nil, userInfo: nil, deliverImmediately: true)
    print("Akku-Flash angefordert (falls SidePulse Dock laeuft)"); exit(0)
case "demo":
    // dem laufenden Dienst Bescheid geben, damit er nicht dazwischen schreibt (jede Sekunde, am Ende "end")
    let demoBeat = DispatchSource.makeTimerSource(queue: .global())
    demoBeat.schedule(deadline: .now(), repeating: 1)
    demoBeat.setEventHandler { DistributedNotificationCenter.default().postNotificationName(demoNote, object: "beat", userInfo: nil, deliverImmediately: true) }
    demoBeat.resume()
    atexit {
        // Effekte mit Haltezeit (z. B. demo breathe) noch stehen lassen, bevor der Dienst weitermacht
        let rest = demoHoldUntil.timeIntervalSinceNow
        DistributedNotificationCenter.default().postNotificationName(demoNote, object: rest > 0.5 ? "end:\(rest)" : "end", userInfo: nil, deliverImmediately: true)
    }
    for sig in [SIGINT, SIGTERM] { signal(sig) { _ in DistributedNotificationCenter.default().postNotificationName(demoNote, object: "end", userInfo: nil, deliverImmediately: true); exit(0) } }
    Thread.sleep(forTimeInterval: 0.3)   // Dienst kurz anhalten lassen, bevor die Demo schreibt
    let d = Device(); d.refresh()
    switch argv.first ?? "meter" {
    case "breathe": d.write(breatheProgram, hold: 8); print("8 s gruenes Atmen")
    case "seen": d.write(seenProgram, hold: 4); print("4 s gesehen-Zustand")
    case "rest": d.write(restProgram, hold: 8); print("8 s Ruhelicht")
    case "both":
        // Claude links, ChatGPT rechts, wie im echten Parallelbetrieb (~11 Bilder/s)
        let steps: [(String, String, Double, String)] = [
            ("working", "working", 10, "beide arbeiten"),
            ("flash", "working", 8, "Claude fertig (Blinken, Glimmen), ChatGPT arbeitet"),
            ("working", "flash", 8, "Claude arbeitet, ChatGPT fertig (Blinken, Glimmen)"),
            ("attention", "glimmer", 6, "Claude wartet auf Eingabe, ChatGPT glimmt"),
        ]
        for (l, r, dur, label) in steps {
            print(label); fflush(stdout)
            let start = Date()
            while Date().timeIntervalSince(start) < dur {
                let el = Date().timeIntervalSince(start), t = Date().timeIntervalSince1970
                let ls = l == "flash" && el > 1.4 ? "glimmer" : l
                let rs = r == "flash" && el > 1.4 ? "glimmer" : r
                d.write(splitProgram(halfColors(claudeTheme, state: ls, t: el, now: t),
                                     halfColors(codexTheme, state: rs, t: el, now: t)), hold: 0.6)
                usleep(90_000)
            }
        }
        d.write("off 300ms", hold: 0); print("fertig")
    case "eq":
        let n = demoEQ(d, seconds: 15)
        d.write("off 400ms cosine", hold: 0); print("fertig (\(n) Beats)")
    case "siri":
        demoSiri(d); d.write("off 300ms", hold: 0); print("fertig")
    case "keynote":
        demoKeynote(d, total: Int(argv.dropFirst().first ?? "") ?? 40); d.write("off 400ms cosine", hold: 0); print("done")
    case "battery", "akku":
        demoBattery(d); d.write("off 400ms cosine", hold: 0); print("fertig")
    case "all", "tour":
        demoTour(d)
    case "attention":
        d.write(attentionProgram("#2A0800"), hold: 6.2); print("6 s Anfrage Claude (Dunkelorange, 2x weiss)"); fflush(stdout); usleep(6_200_000)
        d.write(codexTheme.attentionProg!, hold: 6.2); print("6 s Anfrage ChatGPT (Marineblau, 2x weiss)"); fflush(stdout); usleep(6_200_000)
        print("6 s geteilt: Claude fragt, ChatGPT arbeitet"); fflush(stdout)
        let start = Date()
        while Date().timeIntervalSince(start) < 6 {
            let t = Date().timeIntervalSince1970
            d.write(splitProgram(halfColors(claudeTheme, state: "attention", t: 0, now: t),
                                 halfColors(codexTheme, state: "working", t: 0, now: t)), hold: 0.6)
            usleep(90_000)
        }
        d.write("off 300ms", hold: 0); print("fertig")
    case "chatgpt":
        let t = codexTheme
        d.write(t.scanner!, hold: 8); print("8 s Lauflicht (ChatGPT)"); sleep(8)
        d.write(t.done!, hold: 2); usleep(1_400_000)
        d.write(t.glimmer, hold: 8); print("Fertig-Blinken + 8 s Glimmen (ChatGPT)"); sleep(8)
        for i in 0...80 {
            let x = Double(i) / 80
            d.write(meterProgram(abs(sin(x * .pi * 3)) * (0.4 + 0.6 * x), theme: t), hold: 0.7)
            usleep(50_000)
        }
        d.write(t.rest, hold: 6); print("Pegel + 6 s Ruhelicht (ChatGPT)")
    default:
        for i in 0...80 {
            let x = Double(i) / 80
            d.write(meterProgram(abs(sin(x * .pi * 3)) * (0.4 + 0.6 * x)), hold: 0.7)
            usleep(50_000)
        }
        print("Pegel-Demo fertig")
    }
default:
    print("Aufruf: sidepulse-dock run|overlay on|off|install-profile <ordner>|status|demo [all|meter|breathe|seen|rest|chatgpt|both|attention|eq|battery|battery-flash|siri|keynote]|keynote status|watch|on|off|yellow 20%")
}
