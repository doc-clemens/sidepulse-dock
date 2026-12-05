// SidePulse Dock – Philips Hue: die Musik-Lightshow auch auf Hue-Lampen (Entertainment API).
//
// Ablauf: Bridge per Bonjour (_hue._tcp) finden, einmal koppeln (Knopf auf der Bridge), Lampen waehlen.
// Die App legt daraus einen eigenen Entertainment-Bereich "SidePulse Dock" an. Laeuft die Lightshow,
// startet sie den Stream (DTLS 1.2, PSK, UDP 2100) und schickt ~50 Bilder/s; danach stellt sie die Lampen
// wieder so her, wie sie vorher waren. Zugangsdaten und Auswahl: ~/.config/sidepulse-dock/hue.json (nur fuer dich lesbar).
import AppKit
import Foundation
import Network

// MARK: - Einstellungen

enum HueLampKind: String, Codable, CaseIterable {
    case light, strip, washer
    var label: String { switch self { case .light: "Light"; case .strip: "Gradient strip"; case .washer: "Wall washer" } }
    var symbol: String { switch self { case .light: "lightbulb.fill"; case .strip: "light.strip.2.fill"; case .washer: "light.beacon.max.fill" } }
}

struct HueLampPref: Codable { var on: Bool; var kind: HueLampKind }

struct HueSettings: Codable {
    var enabled = true
    var bridgeID = "", ip = "", username = "", clientKey = ""
    var configID = ""
    var lamps: [String: HueLampPref] = [:]   // Schluessel: Licht-ID (CLIP v2)
    var maxBrightness = 0.8
    var strobe = true
    var paired: Bool { !username.isEmpty && !clientKey.isEmpty && !ip.isEmpty }

    static var path: String { home + "/.config/sidepulse-dock/hue.json" }
    static func load() -> HueSettings {
        guard let d = FileManager.default.contents(atPath: path), let s = try? JSONDecoder().decode(HueSettings.self, from: d) else { return HueSettings() }
        return s
    }
    func save() {
        let dir = (HueSettings.path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let d = try? enc.encode(self) else { return }
        try? d.write(to: URL(fileURLWithPath: HueSettings.path), options: .atomic)
        chmod(HueSettings.path, 0o600)   // enthaelt den Bridge-Schluessel
    }
}

/// Eine Lampe, wie die Bridge sie meldet
struct HueLamp {
    var id: String              // Licht-Service
    var entertainmentID: String // Entertainment-Service (fuer den Stream)
    var name: String, room: String, archetype: String
    var gradient: Bool          // Bridge meldet Farbverlauf
    var segments: Int
    var segmentCenters: [Double] = [0.5]   // Mitte jedes Segments entlang der Lampe (0...1)
    /// Typ automatisch aus den Bridge-Daten: Wall Washer am Archetyp, sonst Gradient = Strip
    var guessKind: HueLampKind {
        let a = archetype.lowercased()
        if a.contains("wallwasher") || a.contains("wall_washer") { return .washer }
        return gradient || segments > 1 ? .strip : .light
    }
}

// MARK: - REST (CLIP v2) zur Bridge

/// Die Bridge hat ein eigenes Zertifikat: nur genau dieser Adresse vertrauen
final class HueTrust: NSObject, URLSessionDelegate {
    var host = ""
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           challenge.protectionSpace.host == host, let t = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: t))
        } else { completionHandler(.performDefaultHandling, nil) }
    }
}

final class HueAPI {
    private let trust = HueTrust()
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        return URLSession(configuration: c, delegate: trust, delegateQueue: nil)
    }()
    var ip = "" { didSet { trust.host = ip } }
    var key = ""

    enum Failure: Error { case http(Int, String), noData, bridge(String) }

    /// JSON-Anfrage; Antwort auf dem Hauptthread
    func request(_ method: String, _ path: String, body: Any? = nil, clip: Bool = true,
                 done: @escaping (Result<Any, Error>) -> Void) {
        guard let url = URL(string: "https://\(ip)\(path)") else { done(.failure(Failure.noData)); return }
        var r = URLRequest(url: url)
        r.httpMethod = method
        if clip && !key.isEmpty { r.setValue(key, forHTTPHeaderField: "hue-application-key") }
        if let body { r.httpBody = try? JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        session.dataTask(with: r) { data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let result: Result<Any, Error>
            if let err { result = .failure(err) }
            else if let data, let j = try? JSONSerialization.jsonObject(with: data) {
                if code >= 400 {
                    let msg = ((j as? [String: Any])?["errors"] as? [[String: Any]])?.compactMap { $0["description"] as? String }.joined(separator: "; ") ?? ""
                    result = .failure(Failure.http(code, msg))
                } else { result = .success(j) }
            } else { result = .failure(code >= 400 ? Failure.http(code, "") : Failure.noData) }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    /// beim Beenden: Anfrage schicken und kurz auf die Antwort warten (nicht ueber den Hauptthread)
    func sendAndWait(_ method: String, _ path: String, body: Any?, timeout: Double) {
        guard let url = URL(string: "https://\(ip)\(path)") else { return }
        var r = URLRequest(url: url); r.httpMethod = method
        r.setValue(key, forHTTPHeaderField: "hue-application-key")
        if let body { r.httpBody = try? JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: r) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + timeout)
    }

    /// CLIP v2: "data"-Liste einer Ressource
    func list(_ type: String, done: @escaping ([[String: Any]]?) -> Void) {
        request("GET", "/clip/v2/resource/\(type)") { r in
            if case .success(let j) = r { done((j as? [String: Any])?["data"] as? [[String: Any]]) } else { done(nil) }
        }
    }
}

// MARK: - Bonjour: Bridge im Netz finden

final class HueDiscovery {
    private var browser: NWBrowser?
    private var resolvers: [NWConnection] = []
    private var found = false

    /// meldet (Bridge-ID, IP) der ersten gefundenen Bridge
    func start(timeout: Double = 8, done: @escaping ((id: String, ip: String)?) -> Void) {
        found = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_hue._tcp", domain: "local."), using: .tcp)
        browser = b
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.found else { return }
            for r in results {
                var id = ""
                if case .bonjour(let txt) = r.metadata { id = txt["bridgeid"] ?? "" }
                // Adresse aufloesen: kurz per TCP verbinden und die Gegenstelle ablesen
                let params = NWParameters.tcp   // IPv4 bevorzugen (link-lokales IPv6 taugt nicht fuer URLs)
                (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
                let c = NWConnection(to: r.endpoint, using: params)
                self.resolvers.append(c)
                c.stateUpdateHandler = { [weak self, weak c] st in
                    guard let self, let c else { return }
                    if case .ready = st, case .hostPort(let host, _)? = c.currentPath?.remoteEndpoint {
                        var ip = "\(host)"
                        if let pct = ip.firstIndex(of: "%") { ip = String(ip[..<pct]) }
                        c.cancel()
                        DispatchQueue.main.async {
                            guard !self.found else { return }
                            self.found = true; self.stop()
                            done((id.uppercased(), ip.contains(":") ? "[\(ip)]" : ip))
                        }
                    }
                }
                c.start(queue: .global())
            }
        }
        b.start(queue: .global())
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, !self.found else { return }
            self.found = true; self.stop(); done(nil)
        }
    }
    func stop() { browser?.cancel(); browser = nil; resolvers.forEach { $0.cancel() }; resolvers = [] }
}

// MARK: - Stream (DTLS)

final class HueStreamer {
    private var conn: NWConnection?
    private let q = DispatchQueue(label: "sidepulse-dock.hue-stream")
    private var timer: DispatchSourceTimer?
    private var seq: UInt8 = 0
    // je Kanal: Ziel und aktueller Wert (beides in Wurzel-Raum 0...1, wirkt fuers Auge gleichmaessig), Zeitkonstante
    private struct Chan { var id: UInt8; var target: RGB; var cur: RGB?; var tau: Double }
    private var chans: [Chan] = []            // unter q
    private var lastSend = CACurrentMediaTime()
    private var configID = ""
    private(set) var ready = false

    func start(ip: String, username: String, clientKey: String, configID: String, done: @escaping (Bool) -> Void) {
        stop()
        self.configID = configID
        let tls = NWProtocolTLS.Options()
        let so = tls.securityProtocolOptions
        let key = hexBytes(clientKey), ident = Data(username.utf8)
        let kd = key.withUnsafeBytes { DispatchData(bytes: $0) }, idd = ident.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(so, kd as __DispatchData, idd as __DispatchData)
        if let cs = tls_ciphersuite_t(rawValue: 0x00A8) { sec_protocol_options_append_tls_ciphersuite(so, cs) }   // TLS_PSK_WITH_AES_128_GCM_SHA256
        sec_protocol_options_set_min_tls_protocol_version(so, .DTLSv12)
        sec_protocol_options_set_max_tls_protocol_version(so, .DTLSv12)
        let host = ip.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let c = NWConnection(host: NWEndpoint.Host(host), port: 2100, using: NWParameters(dtls: tls, udp: NWProtocolUDP.Options()))
        conn = c
        var reported = false
        func report(_ ok: Bool) { if !reported { reported = true; DispatchQueue.main.async { done(ok) } } }
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready:
                self?.ready = true; self?.startTimer(); report(true)
            case .failed(let e):
                log("Hue: Stream-Verbindung fehlgeschlagen: \(e)"); self?.ready = false; report(false)
            case .waiting(let e):
                log("Hue: Stream wartet: \(e)")
            case .cancelled: self?.ready = false
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 6) { if !reported { log("Hue: Stream-Verbindung: Zeitueberschreitung") }; report(false) }
    }

    /// neue Zielfarben je Kanal (0..255 linear) mit Zeitkonstante; tau 0 = sofort.
    /// Der Sendetakt (50/s) blendet weich dorthin, damit auch Ausklingen ohne Stufen laeuft.
    func set(_ f: [(UInt8, RGB, Double)]) {
        q.async {
            let old = Dictionary(self.chans.map { ($0.id, $0.cur) }, uniquingKeysWith: { a, _ in a })
            self.chans = f.map { id, c, tau in
                Chan(id: id, target: (sqrt(max(0, c.0) / 255), sqrt(max(0, c.1) / 255), sqrt(max(0, c.2) / 255)), cur: old[id] ?? nil, tau: tau)
            }
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / 50, leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.send() }
        t.resume(); timer = t
    }

    private func send() {
        guard let c = conn, ready, !chans.isEmpty else { return }
        let now = CACurrentMediaTime(), dt = min(0.1, now - lastSend); lastSend = now
        var frame: [(UInt8, RGB)] = []
        for i in chans.indices {
            let ch = chans[i], t = ch.target
            var cur = ch.cur ?? t
            // heller werden zuegig (Akzent, Strobo kommen an), dunkler werden langsam
            let up = t.0 + t.1 + t.2 > cur.0 + cur.1 + cur.2
            let tau = up ? min(ch.tau, 0.02) : ch.tau
            let k = tau <= 0 ? 1 : 1 - exp(-dt / tau)
            cur = (cur.0 + (t.0 - cur.0) * k, cur.1 + (t.1 - cur.1) * k, cur.2 + (t.2 - cur.2) * k)
            chans[i].cur = cur
            frame.append((ch.id, (cur.0 * cur.0 * 255, cur.1 * cur.1 * 255, cur.2 * cur.2 * 255)))
        }
        var p = Data("HueStream".utf8)
        p += [0x02, 0x00, seq, 0x00, 0x00, 0x00 /* RGB */, 0x00]
        p += Data(configID.utf8.prefix(36))
        for (ch, rgb) in frame.prefix(20) {
            p.append(ch)
            for v in [rgb.0, rgb.1, rgb.2] {
                let u = UInt16(max(0, min(65535, (v / 255 * 65535).rounded())))
                p.append(UInt8(u >> 8)); p.append(UInt8(u & 0xFF))
            }
        }
        seq &+= 1
        c.send(content: p, completion: .idempotent)
    }

    func stop() {
        q.sync {
            timer?.cancel(); timer = nil
            conn?.cancel(); conn = nil
            ready = false; chans = []
        }
    }

    private func hexBytes(_ s: String) -> Data {
        var d = Data(), i = s.startIndex
        while let j = s.index(i, offsetBy: 2, limitedBy: s.endIndex), i < s.endIndex {
            if let b = UInt8(s[i..<j], radix: 16) { d.append(b) }
            i = j
        }
        return d
    }
}

// MARK: - Steuerung

final class HueManager {
    static let shared = HueManager()

    enum Phase: Equatable {
        case idle            // nicht gekoppelt, noch nicht gesucht
        case searching
        case noBridge
        case waitingForButton(Int)   // Restsekunden
        case paired
        case failed(String)
    }

    private(set) var settings = HueSettings.load()
    private(set) var phase: Phase = .idle
    private(set) var lamps: [HueLamp] = []
    private(set) var loadingLamps = false
    private(set) var bridgeName = "Hue Bridge"
    private(set) var streaming = false
    private(set) var areaBusy = false        // Entertainment-Bereich wird gerade angelegt
    private(set) var areaCreatedAt = Date.distantPast
    private(set) var statusText = ""
    var onChange: (() -> Void)?

    private let api = HueAPI()
    private let discovery = HueDiscovery()
    private let streamer = HueStreamer()
    private var pairTimer: Timer?
    private var channels: [(id: UInt8, lamp: String, pos: Double)] = []   // pos: 0..1 entlang der Lampe
    private var starting = false, lastFrame = Date.distantPast, stopTimer: Timer?
    private var snapshot: [String: [String: Any]] = [:]
    private var startBlockedUntil = Date.distantPast   // nach Fehlern 30 s, nach Stopp kurz warten

    private init() {
        if settings.paired { api.ip = settings.ip; api.key = settings.username; phase = .paired }
    }

    private func changed() { onChange?() }
    private func save() { settings.save(); changed() }

    var selectedCount: Int { lamps.filter { settings.lamps[$0.id]?.on == true }.count }

    // MARK: Koppeln

    /// Bridge suchen und gleich koppeln (der Knopf muss innerhalb von 30 s gedrueckt werden)
    func beginPairing() {
        pairTimer?.invalidate()
        phase = .searching; changed()
        discovery.start { [weak self] r in
            guard let self else { return }
            guard let r else { self.phase = .noBridge; self.changed(); return }
            log("Hue: Bridge \(r.id) unter \(r.ip) gefunden")
            self.settings.bridgeID = r.id; self.settings.ip = r.ip
            self.api.ip = r.ip; self.api.key = ""
            self.pollPair(until: Date().addingTimeInterval(30))
        }
    }

    func cancelPairing() {
        pairTimer?.invalidate(); pairTimer = nil
        discovery.stop()
        phase = settings.paired ? .paired : .idle; changed()
    }

    private func pollPair(until: Date) {
        let left = Int(until.timeIntervalSinceNow.rounded(.up))
        guard left > 0 else { phase = .failed("The button was not pressed in time."); changed(); return }
        if phase != .waitingForButton(left) { phase = .waitingForButton(left); changed() }
        let host = Host.current().localizedName ?? "Mac"
        let body: [String: Any] = ["devicetype": "sidepulse_dock#\(String(host.prefix(19)))", "generateclientkey": true]
        api.request("POST", "/api", body: body, clip: false) { [weak self] r in
            guard let self, case .waitingForButton = self.phase else { return }
            if case .success(let j) = r, let first = (j as? [[String: Any]])?.first {
                if let ok = first["success"] as? [String: Any], let u = ok["username"] as? String, let k = ok["clientkey"] as? String {
                    log("Hue: gekoppelt")
                    self.settings.username = u; self.settings.clientKey = k; self.settings.configID = ""
                    self.api.key = u
                    self.phase = .paired; self.save()
                    self.loadLamps { [weak self] in self?.prepareArea() }
                    return
                }
                if let e = first["error"] as? [String: Any], (e["type"] as? Int) != 101 {   // 101 = Knopf noch nicht gedrueckt
                    self.phase = .failed(e["description"] as? String ?? "Pairing failed."); self.changed(); return
                }
            }
            self.pairTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in self?.pollPair(until: until) }
        }
    }

    /// Kopplung vergessen (die Bridge behaelt den Eintrag, bis man ihn in der Hue App loescht)
    func forget() {
        stopStream(restore: true)
        // eigenen Entertainment-Bereich wieder entfernen (Bereiche aus der Hue App bleiben unberuehrt)
        if !settings.configID.isEmpty {
            api.request("DELETE", "/clip/v2/resource/entertainment_configuration/\(settings.configID)") { r in
                if case .success = r { log("Hue: eigener Entertainment-Bereich entfernt") }
            }
        }
        settings = HueSettings(); settings.save()
        lamps = []; channels = []
        api.key = ""; phase = .idle; changed()
    }

    // MARK: Lampen

    func loadLamps(then: (() -> Void)? = nil) {
        guard settings.paired else { then?(); return }
        loadingLamps = true; changed()
        api.request("GET", "/api/0/config", clip: false) { [weak self] r in   // Name der Bridge (aus der Hue App)
            if case .success(let j) = r, let n = (j as? [String: Any])?["name"] as? String, !n.isEmpty { self?.bridgeName = n; self?.changed() }
        }
        let g = DispatchGroup()
        var lights: [[String: Any]] = [], ents: [[String: Any]] = [], rooms: [[String: Any]] = [], failed = false
        for (t, set) in [("light", { lights = $0 }), ("entertainment", { ents = $0 }), ("room", { rooms = $0 })] as [(String, ([[String: Any]]) -> Void)] {
            g.enter()
            api.list(t) { d in if let d { set(d) } else { failed = true }; g.leave() }
        }
        g.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.loadingLamps = false
            if failed && lights.isEmpty {
                // IP geaendert? Bridge neu suchen, Zugang bleibt gueltig
                self.statusText = "Bridge not reachable"
                self.rediscover()
                self.changed(); then?(); return
            }
            self.statusText = ""
            var roomOfDevice: [String: String] = [:]
            for r in rooms {
                let name = (r["metadata"] as? [String: Any])?["name"] as? String ?? ""
                for c in r["children"] as? [[String: Any]] ?? [] { if let rid = c["rid"] as? String { roomOfDevice[rid] = name } }
            }
            var entOfLight: [String: (String, Int, [Double])] = [:]
            for e in ents where e["renderer"] as? Bool == true {
                guard let id = e["id"] as? String, let ref = (e["renderer_reference"] as? [String: Any])?["rid"] as? String else { continue }
                let list = ((e["segments"] as? [String: Any])?["segments"] as? [[String: Any]]) ?? []
                let total = Double(list.map { ($0["start"] as? Int ?? 0) + ($0["length"] as? Int ?? 1) }.max() ?? 1)
                let centers = list.map { (Double($0["start"] as? Int ?? 0) + Double($0["length"] as? Int ?? 1) / 2) / max(1, total) }
                entOfLight[ref] = (id, max(1, list.count), centers.isEmpty ? [0.5] : centers)
            }
            var out: [HueLamp] = []
            for l in lights {
                guard let id = l["id"] as? String, let (eid, segs, centers) = entOfLight[id] else { continue }   // nur streamfaehige Farblampen
                let md = l["metadata"] as? [String: Any] ?? [:]
                let owner = (l["owner"] as? [String: Any])?["rid"] as? String ?? ""
                out.append(HueLamp(id: id, entertainmentID: eid, name: md["name"] as? String ?? "Light",
                                   room: roomOfDevice[owner] ?? "", archetype: md["archetype"] as? String ?? "",
                                   gradient: l["gradient"] != nil, segments: segs, segmentCenters: centers))
            }
            out.sort { ($0.room, $0.name) < ($1.room, $1.name) }
            self.lamps = out
            // neue Lampen: vorschlagen (Gradient-Lampen und alle, falls noch nichts gewaehlt ist)
            let fresh = self.settings.lamps.isEmpty
            for l in out where self.settings.lamps[l.id] == nil {
                self.settings.lamps[l.id] = HueLampPref(on: fresh, kind: l.guessKind)
            }
            self.save()
            self.rebuildChannelPositions()
            then?()
        }
    }

    private func rediscover() {
        discovery.start { [weak self] r in
            guard let self, let r, r.ip != self.settings.ip else { return }
            if !self.settings.bridgeID.isEmpty && !r.id.isEmpty && r.id != self.settings.bridgeID { return }
            log("Hue: Bridge hat jetzt die Adresse \(r.ip)")
            self.settings.ip = r.ip; self.api.ip = r.ip; self.save(); self.loadLamps()
        }
    }

    func setLamp(_ id: String, on: Bool) {
        var p = settings.lamps[id] ?? HueLampPref(on: on, kind: .light); p.on = on
        settings.lamps[id] = p
        areaDirty = true; startBlockedUntil = .distantPast; statusText = ""; save()   // Bereich wird beim naechsten Start angepasst
        if streaming { stopStream(restore: true) }   // laeuft Musik, startet der Stream gleich mit der neuen Auswahl
        else {
            areaTimer?.invalidate()
            areaTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in self?.prepareArea() }
        }
    }
    func setKind(_ id: String, _ k: HueLampKind) {
        var p = settings.lamps[id] ?? HueLampPref(on: true, kind: k); p.kind = k
        settings.lamps[id] = p; save()
        rebuildChannelPositions()
    }
    func setEnabled(_ on: Bool) { settings.enabled = on; if !on { stopStream(restore: true) }; save() }
    func setMaxBrightness(_ v: Double) { settings.maxBrightness = max(0.1, min(1, v)); save() }
    func setStrobe(_ on: Bool) { settings.strobe = on; save() }

    /// Lampe kurz blinken lassen (zum Wiederfinden)
    func identify(_ id: String) {
        api.request("PUT", "/clip/v2/resource/light/\(id)", body: ["identify": ["action": "identify"]]) { _ in }
    }

    // MARK: Entertainment-Bereich

    private var areaDirty = true
    private var areaTimer: Timer?
    private var selectedLamps: [HueLamp] { lamps.filter { settings.lamps[$0.id]?.on == true } }
    /// Lampenarten der Auswahl (fuer den Simulator); ohne geladene Lampenliste aus den Einstellungen
    var activeKinds: Set<HueLampKind> {
        if !lamps.isEmpty { return Set(selectedLamps.map { kind($0.id) }) }
        return Set(settings.lamps.values.filter { $0.on }.map { $0.kind })
    }

    /// eigenen Bereich passend zur Auswahl anlegen bzw. erneuern; liefert die Kanal-Zuordnung
    /// Bereich gleich anlegen (Einrichtung, geaenderte Auswahl), nicht erst beim ersten Song
    func prepareArea() {
        guard settings.paired, !streaming, !starting, !areaBusy else { return }
        if selectedLamps.isEmpty { return }
        areaBusy = true; changed()
        ensureArea { [weak self] ok in
            guard let self else { return }
            self.areaBusy = false
            if ok { if self.statusText == "Could not set up the lights" { self.statusText = "" } }
            self.changed()
        }
    }

    private func ensureArea(done: @escaping (Bool) -> Void) {
        let sel = selectedLamps
        guard !sel.isEmpty else { statusText = "No lights selected"; changed(); done(false); return }
        api.list("entertainment_configuration") { [weak self] list in
            guard let self else { return }
            let mine = (list ?? []).first { ($0["id"] as? String) == self.settings.configID }
            let want = Set(sel.map { $0.entertainmentID })
            if let mine, !self.areaDirty || self.services(of: mine) == want {
                self.areaDirty = false
                self.readChannels(mine); done(!self.channels.isEmpty); return
            }
            let create = {
                // Lampen von links nach rechts verteilen; Gradient-Lampen mit Anfang und Ende
                let n = Double(max(1, sel.count - 1))
                let locs: [[String: Any]] = sel.enumerated().map { i, l in
                    let x = sel.count == 1 ? 0 : -0.8 + 1.6 * Double(i) / n   // Bridge erlaubt -1...1
                    var pos: [[String: Double]] = [["x": x, "y": 0.8, "z": 0]]
                    // Gradient-Lampen: Anfang und Ende (die Bridge erlaubt hoechstens 2 Positionen und
                    // legt daraus bis zu 3 Zonen an: links, Mitte, rechts)
                    if l.segments > 1 { pos = [["x": max(-1, x - 0.2), "y": 0.8, "z": -0.5], ["x": min(1, x + 0.2), "y": 0.8, "z": 0.5]] }
                    return ["service": ["rid": l.entertainmentID, "rtype": "entertainment"], "positions": pos]
                }
                let body: [String: Any] = ["type": "entertainment_configuration", "metadata": ["name": "SidePulse Dock"],
                                           "configuration_type": "music", "locations": ["service_locations": locs]]
                self.api.request("POST", "/clip/v2/resource/entertainment_configuration", body: body) { r in
                    switch r {
                    case .success(let j):
                        guard let id = (((j as? [String: Any])?["data"] as? [[String: Any]])?.first)?["rid"] as? String else { done(false); return }
                        log("Hue: Entertainment-Bereich angelegt (\(sel.count) Lampen)")
                        self.areaCreatedAt = Date()
                        self.settings.configID = id; self.areaDirty = false; self.settings.save()
                        self.api.request("GET", "/clip/v2/resource/entertainment_configuration/\(id)") { r2 in
                            if case .success(let j2) = r2, let c = ((j2 as? [String: Any])?["data"] as? [[String: Any]])?.first { self.readChannels(c) }
                            done(!self.channels.isEmpty)
                        }
                    case .failure(let e):
                        log("Hue: Bereich anlegen fehlgeschlagen: \(e)")
                        self.statusText = "Could not set up the lights"; self.changed(); done(false)
                    }
                }
            }
            // alten eigenen Bereich ersetzen (fremde Bereiche aus der Hue App bleiben unberuehrt)
            if let mine, let id = mine["id"] as? String {
                self.api.request("DELETE", "/clip/v2/resource/entertainment_configuration/\(id)") { _ in create() }
            } else { create() }
        }
    }

    private func services(of cfg: [String: Any]) -> Set<String> {
        let locs = (cfg["locations"] as? [String: Any])?["service_locations"] as? [[String: Any]] ?? []
        return Set(locs.compactMap { ($0["service"] as? [String: Any])?["rid"] as? String })
    }

    private var rawChannels: [(id: UInt8, ent: String, index: Int)] = []
    private func readChannels(_ cfg: [String: Any]) {
        rawChannels = []
        for ch in cfg["channels"] as? [[String: Any]] ?? [] {
            guard let cid = ch["channel_id"] as? Int, let m = (ch["members"] as? [[String: Any]])?.first,
                  let ent = (m["service"] as? [String: Any])?["rid"] as? String else { continue }
            rawChannels.append((UInt8(cid), ent, m["index"] as? Int ?? 0))
        }
        rebuildChannelPositions()
    }

    private func rebuildChannelPositions() {
        let byEnt = Dictionary(uniqueKeysWithValues: lamps.map { ($0.entertainmentID, $0) })
        // Position je Kanal: Reihenfolge der Zonen auf der Lampe, gleichmaessig 0...1 (3 Zonen: links, Mitte, rechts)
        let idxOf = Dictionary(grouping: rawChannels, by: { $0.ent }).mapValues { $0.map { $0.index }.sorted() }
        channels = rawChannels.compactMap { c in
            guard let lamp = byEnt[c.ent] else { return nil }
            let order = idxOf[c.ent] ?? [c.index]
            let rank = order.firstIndex(of: c.index) ?? 0
            return (c.id, lamp.id, order.count > 1 ? Double(rank) / Double(order.count - 1) : 0.5)
        }
    }

    // MARK: Stream starten/stoppen

    private func startStream() {
        guard !starting, !streaming, settings.paired, settings.enabled else { return }
        guard Date() >= startBlockedUntil else { return }
        starting = true
        let go = { [weak self] in
            guard let self else { return }
            self.ensureArea { ok in
                guard ok else { self.starting = false; self.startBlockedUntil = Date().addingTimeInterval(30); return }
                self.takeSnapshot {
                    self.api.request("PUT", "/clip/v2/resource/entertainment_configuration/\(self.settings.configID)", body: ["action": "start"]) { r in
                        if case .failure(let e) = r {
                            log("Hue: Stream-Start abgelehnt: \(e)")
                            self.statusText = "Lights busy (Hue Sync running?)"
                            self.starting = false; self.startBlockedUntil = Date().addingTimeInterval(30); self.changed(); return
                        }
                        self.streamer.start(ip: self.settings.ip, username: self.settings.username, clientKey: self.settings.clientKey,
                                            configID: self.settings.configID) { ok in
                            self.starting = false
                            if ok {
                                self.streaming = true; self.statusText = ""
                                log("Hue: Stream laeuft (\(self.channels.count) Kanaele)")
                                self.armStopTimer()
                            } else {
                                self.startBlockedUntil = Date().addingTimeInterval(30)
                                self.statusText = "No connection to the lights"
                                self.api.request("PUT", "/clip/v2/resource/entertainment_configuration/\(self.settings.configID)", body: ["action": "stop"]) { _ in }
                            }
                            self.changed()
                        }
                    }
                }
            }
        }
        if lamps.isEmpty {
            loadLamps { [weak self] in
                guard let self else { return }
                if self.lamps.isEmpty { self.starting = false; self.startBlockedUntil = Date().addingTimeInterval(30) } else { go() }
            }
        } else { go() }
    }

    private func armStopTimer() {
        stopTimer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            // keine Musikbilder mehr (Pause, Ende, Spracheingabe): nach 8 s aufhoeren und Lampen zuruecksetzen
            if Date().timeIntervalSince(self.lastFrame) > 8 { self.stopStream(restore: true) }
        }
        RunLoop.main.add(t, forMode: .common); stopTimer = t
    }

    func stopStream(restore: Bool) {
        stopTimer?.invalidate(); stopTimer = nil
        guard streaming else { return }
        streaming = false
        streamer.stop()
        startBlockedUntil = Date().addingTimeInterval(3)   // erst zuruecksetzen lassen, dann neu merken
        log("Hue: Stream beendet")
        api.request("PUT", "/clip/v2/resource/entertainment_configuration/\(settings.configID)", body: ["action": "stop"]) { [weak self] _ in
            if restore { self?.restoreSnapshot() }
        }
        changed()
    }

    /// App wird beendet: Stream stoppen und Lampen zuruecksetzen (wartet hoechstens ~2 s)
    func shutdown() {
        guard streaming else { return }
        streaming = false; stopTimer?.invalidate()
        streamer.stop()
        api.sendAndWait("PUT", "/clip/v2/resource/entertainment_configuration/\(settings.configID)", body: ["action": "stop"], timeout: 0.8)
        for (id, s) in snapshot.prefix(8) {
            let body: [String: Any] = (s["on"] as? [String: Any])?["on"] as? Bool == false ? ["on": ["on": false]] : s
            api.sendAndWait("PUT", "/clip/v2/resource/light/\(id)", body: body, timeout: 0.15)
        }
        snapshot = [:]
        log("Hue: beim Beenden gestoppt")
    }

    /// Zustand der Lampen merken, damit sie nach der Show wieder so leuchten wie vorher
    private func takeSnapshot(_ then: @escaping () -> Void) {
        let ids = Set(selectedLamps.map { $0.id })
        api.list("light") { [weak self] list in
            guard let self else { return }
            self.snapshot = [:]
            for l in list ?? [] {
                guard let id = l["id"] as? String, ids.contains(id) else { continue }
                var s: [String: Any] = [:]
                if let on = (l["on"] as? [String: Any])?["on"] as? Bool { s["on"] = ["on": on] }
                if let b = (l["dimming"] as? [String: Any])?["brightness"] as? Double { s["dimming"] = ["brightness": b] }
                if let ct = l["color_temperature"] as? [String: Any], ct["mirek_valid"] as? Bool == true, let m = ct["mirek"] as? Int {
                    s["color_temperature"] = ["mirek": m]
                } else if let xy = (l["color"] as? [String: Any])?["xy"] as? [String: Any] { s["color"] = ["xy": xy] }
                if let gp = (l["gradient"] as? [String: Any])?["points"] as? [[String: Any]], gp.count >= 2 { s["gradient"] = ["points": gp] }
                self.snapshot[id] = s
            }
            then()
        }
    }

    private func restoreSnapshot() {
        // nacheinander, mit Abstand (die Bridge mag hoechstens ~10 Befehle/s)
        let items = Array(snapshot); snapshot = [:]
        for (i, (id, s)) in items.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 + Double(i) * 0.15) { [weak self] in
                var body = s
                if (s["on"] as? [String: Any])?["on"] as? Bool == false { body = ["on": ["on": false]] }
                else { body["dynamics"] = ["duration": 800] }
                self?.api.request("PUT", "/clip/v2/resource/light/\(id)", body: body) { _ in }
            }
        }
    }

    // MARK: Bilder aus der Lightshow

    /// fuer das Simulationsfenster (HueSim.swift): letzte Stufen der Leiste und was je Lampenart gestreamt wird
    private(set) var liveRing: [RGB] = [], liveAt = Date.distantPast
    private(set) var preview: [HueLampKind: [RGB]] = [:]   // Hue-Farben je Zone (Anfang/unten zuerst)
    /// dasselbe mit den alten, unruhigeren Huellkurven (nur Vergleich im zweiten Simulator, geht nicht an die Lampen)
    private(set) var liveRingStable: [RGB] = [], previewStable: [HueLampKind: [RGB]] = [:]

    /// je Musikbild aus dem Hauptlauf (~14/s): Lampenfarben berechnen; startet den Stream bei Bedarf
    func musicFrame(eq: Equalizer, beats: BeatTracker, now: Date, fade: Double) {
        guard settings.enabled, settings.paired, lightShowOn else { return }
        lastFrame = now
        if !streaming { startStream(); return }
        let cap = settings.maxBrightness
        func scaled(_ c: RGB) -> RGB { (c.0 * cap, c.1 * cap, c.2 * cap) }
        // alle Lampen folgen der Leiste: dieselben vier Stufen von der Mitte (LED 4+5) nach aussen (LED 1/8),
        // mit Puls im Takt, Equalizer, Akzent, Build-up und Strobo, jede Zone mit eigener Helligkeit
        let strobeWas = eq.strobing
        if !settings.strobe { eq.strobing = false }
        let live = eq.ring(now: now, fade: fade)
        eq.strobing = strobeWas
        liveRing = live; liveAt = now
        let liveS = eq.ring(now: now, fade: fade, smooth: false)   // Vergleich: die alte, unruhigere Variante
        liveRingStable = liveS
        let ring = live.map(scaled)
        // normale Lampen: Farbe der Mitte ohne Puls im Takt; Farbwechsel, Akzent (auf der 1) und Strobo im Drop
        let p = eq.palette(at: now)
        var steady = mix(p.core, p.accent, min(1, eq.accent))
        if settings.strobe && eq.strobing && now < eq.flashUntil.addingTimeInterval(0.06) { steady = p.peak }
        steady = scaled((steady.0 * fade, steady.1 * fade, steady.2 * fade))
        var prev: [HueLampKind: [(Double, RGB)]] = [:]
        var seen: [HueLampKind: String] = [:]
        push { kind, pos, lampID in
            let target: RGB
            switch kind {
            case .light:  target = steady                                    // Grundfarbe, Akzent, Strobo
            case .washer: let z = min(2, Int(pos * 3)); target = z == 0 ? steady : ring[z]   // unten ruhig wie die Lampen, Mitte 3/6, oben 2/7
            case .strip:  target = abs(pos - 0.5) < 0.2 ? ring[0] : ring[3]  // Mitte 4+5, links und rechts 1/8
            }
            if seen[kind] == nil { seen[kind] = lampID }
            if seen[kind] == lampID { prev[kind, default: []].append((pos, HueManager.ledToHue(target))) }
            let calm = kind == .light || (kind == .washer && pos < 1.0 / 3)
            return (target, calm ? 0.25 : 0.07)   // ruhige Teile weich; sonst wie die Leiste (glatt zwischen den Bildern)
        }
        preview = prev.mapValues { $0.sorted { $0.0 < $1.0 }.map { $0.1 } }
        let rs = liveS.map(scaled)
        func h(_ c: RGB) -> RGB { HueManager.ledToHue(c) }
        previewStable = [.light: [h(steady)], .washer: [h(steady), h(rs[1]), h(rs[2])], .strip: [h(rs[3]), h(rs[0]), h(rs[3])]]
    }

    /// Farbe je Kanal nach Lampentyp und Position auf der Lampe (0 = Anfang/unten, 1 = Ende/oben)
    private func push(_ color: (HueLampKind, Double, String) -> (RGB, Double)) {
        var frame: [(UInt8, RGB, Double)] = []
        for ch in channels {
            let lamp = lamps.first { $0.id == ch.lamp }
            let gradient = lamp.map { $0.gradient || $0.segments > 1 } ?? false
            let (c, tau) = color(gradient ? kind(ch.lamp) : .light, ch.pos, ch.lamp)
            frame.append((ch.id, HueManager.ledToHue(c), tau))
        }
        streamer.set(frame)
    }

    /// LED-Werte (linear, so wie die SidePulse sie zeigt) -> Hue-RGB: derselbe Farbton, wie ihn auch der Dock-Schein
    /// zeigt (displayColor: linear -> sRGB, Blau-Korrektur mit dem kalibrierten LED-Weiss), Helligkeit vom hellsten Kanal
    static func ledToHue(_ c: RGB) -> RGB {
        let mx = max(c.0, c.1, c.2)
        guard mx > 0.5 else { return (0, 0, 0) }
        let d = displayColor(c)
        let k = 255 * pow(min(1, mx / 255), 0.8)
        return (d.r * k, d.g * k, d.b * k)
    }

    private func kind(_ id: String) -> HueLampKind { lamps.first { $0.id == id }?.guessKind ?? .light }
}
