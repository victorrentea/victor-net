import AppKit
import Darwin
import Foundation

// --- Logs: /tmp/victor-net.log however we were launched ---
// Under `open` (Login Items, Finder, start.sh) stdout goes to the unified log;
// redirect it so every launch writes the same file.
func redirectLogsIfNeeded() {
    var st = stat()
    let isRegular = fstat(fileno(stderr), &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    if isRegular { return }
    // This user only (security review, 13 Nov 2026: 0644 put two weeks of places in reach
    // of every account), and rolled over at 5 MB so history does not pile up for ever.
    let path = "/tmp/victor-net.log"
    var info = stat()
    if stat(path, &info) == 0, info.st_size > 5_000_000 {
        rename(path, path + ".1")
        chmod(path + ".1", 0o600)
    }
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    if fd < 0 { return }
    fchmod(fd, 0o600)   // a file created before this rule keeps its old mode otherwise
    setvbuf(stdout, nil, _IOLBF, 0)
    setvbuf(stderr, nil, _IONBF, 0)
    dup2(fd, fileno(stdout))
    dup2(fd, fileno(stderr))
    close(fd)
}
redirectLogsIfNeeded()

// --- One instance: a new launch replaces the old one ---
let pidFilePath = "/tmp/VictorNet.pid"
let myPid = getpid()

func pidIsVictorNet(_ pid: Int32) -> Bool {
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
    return String(cString: buf).contains("Victor Net")
}

if let old = (try? String(contentsOfFile: pidFilePath, encoding: .utf8))
        .flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
   old != myPid, pidIsVictorNet(old) {
    netInfo("Stopping previous instance (pid \(old))")
    kill(old, SIGTERM)
    for _ in 0..<20 where kill(old, 0) == 0 { usleep(100_000) }
    if kill(old, 0) == 0 { kill(old, SIGKILL) }
}
try? "\(myPid)".write(toFile: pidFilePath, atomically: true, encoding: .utf8)

// --- The app ---
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let net = NetworkState()
    private let traffic = TrafficMonitor()
    private let phone = PhoneLink()
    private let roaming = PhoneRoamingMonitor()
    private let phoneBattery = PhoneBatteryBook()
    private let phoneBatteryBar = PhoneBatteryBar()
    private let phoneLan = PhoneLan()
    private let phoneCloud = PhoneCloud()
    private lazy var mediaPause = PhoneMediaPause(phone: phone)
    private lazy var clipSync = ClipSync(phone: phone)
    private lazy var simLog = SimLog(traffic: traffic)
    private let hotspotQuality = HotspotQualityLog()
    private let hotspot = HotspotFallback()
    private lazy var preferredWifi = PreferredWifi(net: net, hotspot: hotspot)
    private var roamingData: RoamingDataWatch?
    private let gbNotice = RoamingGbNotice()
    private let callInbox = CallInbox(root: CallInbox.configuredRoot)
    private lazy var callTranscriber = CallTranscriber(root: callInbox.root)
    private var menu: StatusMenu?
    private lazy var linkStall = LinkStallWatch(toast: clipSync.toast)
    private var http: HttpServer?

    private var lastSignalAsk: Date?

    /// The SIMs' bars, fresh when the menu opens with the hotspot off (Victor, 2026-11-09: *"aș vrea să
    /// văd semnalul GSM repede"*): over the home Wi-Fi when the phone is there (milliseconds), else over
    /// Bluetooth (~4 s, the bars update in the open menu). At most once in 30 s. On the hotspot,
    /// `PhoneLink` already reads it every 5 s.
    /// On the main thread: the phone's newest word on airplane mode, then the icon.
    private func phoneAirplane(_ a: PhoneAirplane) {
        net.phoneAirplane = a
        menu?.refreshIcon()
    }

    private func askPhoneSignal() {
        guard Config.hasPhone, !net.onHotspot,
              Date().timeIntervalSince(lastSignalAsk ?? .distantPast) > 30 else { return }
        lastSignalAsk = Date()
        let bluetooth = { [weak self] in self?.roaming.pollNow(reason: "menu opened: the SIMs' signal") }
        if !phoneLan.askNow(onMiss: { bluetooth() }) { bluetooth() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        netInfo("Victor Net starting (built \(BuildInfo.time)); config \(Config.file.path)\(Config.hasPhone ? "" : " — no phone configured")")
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)

        net.refresh()
        let menu = StatusMenu(net: net, traffic: traffic, phone: phone, roaming: roaming, hotspot: hotspot)
        self.menu = menu

        traffic.currentNetwork = { [weak self] in self?.net.network }
        traffic.onChange = { [weak self] in
            self?.net.refresh()
            self?.menu?.tick()
            self?.linkStall.tick()
            if let self { self.hotspotQuality.tick(down: self.traffic.down.samples.last?.value, up: self.traffic.up.samples.last?.value) }
        }
        // ⚠️ Stalls that repeat on the link in use (docs/link-stalls.md).
        linkStall.network = { [weak self] in self?.net.network }
        linkStall.channel = { [weak self] in self?.net.channel }
        linkStall.openMenu = { [weak self] in self?.menu?.openFromToast() }
        linkStall.start()
        traffic.onStall = { [weak self] from, to in self?.linkStall.stall(from: from, to: to, source: .probe) }
        phone.onStall = { [weak self] from, to in self?.linkStall.stall(from: from, to: to, source: .phone) }
        menu.linkStall = { [weak self] in
            guard let self, let r = self.linkStall.row else { return nil }
            return (r.title, r.status, r.detail, self.linkStall.tooltip ?? "")
        }
        traffic.start()

        phone.onHotspot = { [weak self] in self?.net.onHotspot ?? false }
        phone.onSignal = { [weak self] s in
            self?.net.phoneSignal = s
            self?.menu?.refreshIcon()
        }
        phone.onReading = { [weak self] r in self?.roaming.accept(r) }
        phone.onVodafone = { [weak self] v in self?.menu?.vodafoneArrived(v) }
        phone.onStatus = { [weak self] data in
            self?.phoneBattery.accept(data, via: .hotspot)
            self?.clipSync.status(data)
            self?.callInbox.phoneStatus(data)
        }
        phone.viaBluetooth = { [weak self] path, budget, done in self?.roaming.request(path, budget: budget, done: done) }
        phone.start()
        mediaPause.start()

        // No pill on screen for a low allowance (Victor, 2026-10-20: "I don't
        // need that"): the ⚠ / ✕ beside the bars is the whole warning.
        roaming.onReading = { [weak self] r in
            self?.menu?.refreshIcon()
            // ✈️ another GB of a SIM's roaming allowance gone → a pill in Victor Mac.
            if let self, let r, !self.roaming.isSimulating { self.gbNotice.accept(r) }
        }
        roaming.onVodafone = { [weak self] v in self?.menu?.vodafoneArrived(v) }
        roaming.onStatus = { [weak self] data in
            // On the poll's queue: the signal goes to the menu on the main thread.
            let s = PhoneStatusPolicy.parse(data, now: Date()).0, a = PhoneStatusPolicy.airplane(data, now: Date())
            if s != nil || a != nil {
                RunLoop.main.perform(inModes: [.common]) {
                    if let a { self?.phoneAirplane(a) }
                    if let s { self?.menu?.offHotspotSignal = s }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            self?.phoneBattery.accept(data, via: .bluetooth)
            self?.clipSync.status(data)
            self?.callInbox.phoneStatus(data)
        }
        roaming.start()
        phone.homeAddress = { [weak self] in self?.phoneLan.homeAddress }
        phoneLan.onHotspot = { [weak self] in self?.net.onHotspot ?? false }
        phoneLan.ssid = { [weak self] in self?.net.ssid }
        phoneLan.onStatus = { [weak self] data in
            if let a = PhoneStatusPolicy.airplane(data, now: Date()) { self?.phoneAirplane(a) }
            if let s = PhoneStatusPolicy.parse(data, now: Date()).0 { self?.menu?.offHotspotSignal = s }
            self?.phoneBattery.accept(data, via: .wifi)
            self?.clipSync.status(data)
            self?.callInbox.phoneStatus(data)
        }
        phoneLan.start()
        phoneCloud.onHotspot = { [weak self] in self?.net.onHotspot ?? false }
        phoneCloud.onReading = { [weak self] b in self?.phoneBattery.accept(b) }
        phoneCloud.start()
        phoneBatteryBar.reading = { [weak self] in self?.phoneBattery.current }
        menu.phoneBattery = { [weak self] in self?.phoneBattery.current }
        menu.lowBattery = { [weak self] in self?.phoneBatteryBar.showing }
        simLog.onHotspot = { [weak self] in self?.net.onHotspot ?? false }
        traffic.currentSim = { [weak self] in self?.simLog.currentSim }
        menu.simHere = { [weak self] in self?.simLog.here ?? [:] }
        menu.simLabel = { [weak self] in self?.simLog.label($0) }
        simLog.signal = { [weak self] in self?.net.phoneSignal }
        simLog.location = { [weak self] in self?.hotspot.lastLocationFix() }
        simLog.roaming = { [weak self] in self?.roaming.reading?.roamingNow ?? true }
        traffic.onLatency = { [weak self] ms in self?.simLog.latency(ms) }
        // 📈 A line every 5 min on the hotspot (docs/victor-net.md).
        hotspotQuality.onHotspot = { [weak self] in self?.net.onHotspot ?? false }
        hotspotQuality.signal = { [weak self] in self?.net.phoneSignal }
        hotspotQuality.place = { [weak self] in self?.simLog.place ?? "?" }
        hotspotQuality.channel = { [weak self] in self?.net.channel?.short }
        hotspotQuality.stalls = { [weak self] in
            guard let d = self?.linkStall.detector, let key = d.network else { return [] }
            return d.stalls[key] ?? []
        }
        traffic.onProbe = { [weak self] ms, began in self?.hotspotQuality.probe(ms, began: began) }
        hotspotQuality.start()
        clipSync.onHotspot = { [weak self] in self?.net.onHotspot ?? false }
        clipSync.phoneInAirplane = { [weak self] in
            guard let self else { return false }
            if case .airplane = self.net.look { return true }
            return self.hotspot.progress.phoneInAirplane
        }
        clipSync.start()
        hotspot.onProgress = { [weak self] p in self?.menu?.hotspotProgressChanged(p) }
        hotspot.onPhoneAnswered = { [weak self] airplane in
            let word = PhoneAirplane(on: airplane, at: Date())
            RunLoop.main.perform(inModes: [.common]) { self?.phoneAirplane(word) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
            self?.roaming.pollIfOlder(than: 5 * 60, reason: "the phone answered the hotspot request")
        }
        hotspot.start()
        menu.onOpen = { [weak self] in
            self?.hotspot.menuOpened()
            self?.askPhoneSignal()
        }
        preferredWifi.start()

        // 📞 Calls recorded on the phone: fetched over the cable or the phone's network,
        // transcribed here, listed in the menu (docs/calls.md).
        if Config.hasPhone {
            callInbox.lanAddress = { [weak self] in
                guard let self else { return nil }
                return self.net.onHotspot ? PhoneLink.gateway() : self.phoneLan.homeAddress
            }
            callInbox.onStored = { [weak self] audio in self?.callTranscriber.enqueue(audio) }
            callTranscriber.onDone = { [weak self] e in self?.callReady(e) }
            callTranscriber.start()
            callInbox.start()
            menu.calls = { [weak self] in self?.callTranscriber.recent() ?? [] }
            menu.onCallRetry = { [weak self] e in self?.callTranscriber.retry(e.audio) }
            menu.openCallsFolder = { [weak self] in
                guard let root = self?.callInbox.root else { return }
                try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                NSWorkspace.shared.open(root)
            }
        }

        let watch = RoamingDataWatch(phone: roaming, net: net, location: { [weak self] in self?.hotspot.lastLocationFix() })
        watch.start()
        roamingData = watch
        menu.onRoamingSuspendToggled = { [weak watch] in watch?.refresh() }

        let server = HttpServer { [weak self] path, query in self?.route(path, query) ?? (503, "{}") }
        server.start()
        http = server
    }

    /// 📞 A transcript is ready: the clip toast's panel says `Call with <who> - <n> words`, 5 s
    /// (kept while hovered), Open / Dismiss (Victor, 2026-12-14: *"an overlay message on the Mac
    /// when a phone call's diarization is finished"*).
    private func callReady(_ e: CallEntry, words shown: Int? = nil) {
        let words = shown ?? FileManager.default.contents(atPath: e.files.segments.path).map(CallMenuPolicy.wordCount) ?? 0
        let (label, what) = CallMenuPolicy.readyLine(e.meta, words: words)
        let transcript = e.files.transcript
        clipSync.toast.present(label: label, what: what, buttons: [
            .init(title: "Open", primary: true) { NSWorkspace.shared.open(transcript) },
            .init(title: "Dismiss") {},
        ], stay: 5)
    }

    /// On the HTTP queue. Reads of main-thread state go through the main run
    /// loop in common modes, so a hook still answers while the menu is open.
    private func route(_ path: String, _ query: [String: String]) -> (Int, String) {
        switch path {
        case "/ping":
            return (200, HttpServer.json(["ok": true, "app": "victor-net", "built": BuildInfo.time]))
        case "/phone/battery":
            // Read by Victor Mac for the tablet's top bar (`PhoneBattery`).
            return (200, HttpServer.json(phoneBattery.json))
        case "/test/state":
            var o: [String: Any] = [:]
            onMain {
                o["network"] = self.net.stateJSON
                o["traffic"] = self.traffic.stateJSON
                o["phone"] = self.phone.stateJSON
                o["phone_lan"] = self.phoneLan.stateJSON
                o["phone_cloud"] = self.phoneCloud.stateJSON
                o["roaming"] = self.roaming.diagnosticsJSON
                o["preferred_wifi"] = self.preferredWifi.stateJSON
                o["hotspot"] = self.hotspot.stateJSON
                o["media_pause"] = self.mediaPause.stateJSON
                o["clip"] = self.clipSync.stateJSON
                o["calls"] = ["route": self.callInbox.stateJSON["route"] ?? NSNull(), "transcribing": orNull(self.callTranscriber.stateJSON["current"] as? String)]
                o["sim_log"] = self.simLog.stateJSON
                o["hotspot_quality"] = self.hotspotQuality.stateJSON
                o["phone_battery_bar"] = self.phoneBatteryBar.stateJSON
                o["sim_switch_hint"] = self.menu?.switchHintJSON ?? [:]
                o["menubar_tooltip"] = orNull(self.menu?.menuBarTooltip)
                o["link_stall"] = ["active": self.linkStall.detector.active, "row": orNull(self.linkStall.row?.title)]
            }
            return (200, HttpServer.json(o))
        case "/test/hotspot":
            return (200, hotspot.forceAttemptJSON())
        case "/test/hotspot/start":
            // The menu's "Start Hotspot", as a click would.
            hotspot.startNow()
            return (200, HttpServer.json(hotspot.stateJSON))
        case "/test/clip/toast":
            // The toast a clip from the phone shows, without touching the clipboard.
            let text = query["text"] ?? "https://victorrentea.ro/"
            var png: Data?
            onMain {
                self.clipSync.toast.show(text)
                if query["png"] != nil { png = self.clipSync.toast.png() }
            }
            // Never a caller's path: `png=~/.ssh/id_ed25519` overwrote any file this user owns
            // (security review, 13 Nov 2026). Always the same file in the temp folder.
            var out: String?
            if let png {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("victor-net-toast.png")
                if (try? png.write(to: url)) != nil { out = url.path }
            }
            return (200, HttpServer.json(["ok": true, "png_bytes": png?.count ?? 0, "png": orNull(out)]))
        case "/test/linkstall/state":
            var o: [String: Any] = [:]
            onMain { o = self.linkStall.stateJSON }
            return (200, HttpServer.json(o))
        case "/test/linkstall/simulate":
            // n stalls, `every` s apart, `dur` s long, the last ending now: the alarm as it would fire.
            let n = min(max(Int(query["n"] ?? "") ?? 4, 1), 20)
            let every = min(max(Double(query["every"] ?? "") ?? 210, 10), 900)
            let dur = min(max(Double(query["dur"] ?? "") ?? 14, 1), 300)
            var png: Data?
            var o: [String: Any] = [:]
            onMain {
                self.linkStall.simulate(n: n, every: every, dur: dur)
                if query["png"] != nil { png = self.clipSync.toast.png() }
                o = self.linkStall.stateJSON
            }
            var out: String?
            if let png {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("victor-net-linkstall-toast.png")
                if (try? png.write(to: url)) != nil { out = url.path }
            }
            o["png"] = orNull(out)
            return (200, HttpServer.json(o))
        case "/test/hotspot-quality/flush":
            // The window so far, written to the jsonl now; a new one starts.
            var o: [String: Any] = [:]
            onMain {
                let wrote = self.hotspotQuality.flush() != nil
                o = self.hotspotQuality.stateJSON
                o["wrote"] = wrote
            }
            return (200, HttpServer.json(o))
        case "/test/linkstall/reset":
            onMain { self.linkStall.reset() }
            return (200, HttpServer.json(["ok": true]))
        case let p where p.hasPrefix("/test/band/simulate/"):
            // The channel the Mac is on, as if: 2.4 (ch 11), 5 (ch 36), 6 (ch 37); `off` = the real one.
            let arg = String(p.dropFirst("/test/band/simulate/".count))
            let ch: WifiChannel? = arg == "2.4" ? WifiChannel(number: 11, bandRaw: 1, widthRaw: 1)
                : arg == "5" ? WifiChannel(number: 36, bandRaw: 2, widthRaw: 3)
                : arg == "6" ? WifiChannel(number: 37, bandRaw: 3, widthRaw: 4) : nil
            onMain { self.net.simulatedChannel = ch }
            return (200, HttpServer.json(["simulated": orNull(ch?.label)]))
        case "/test/calls/state":
            var o: [String: Any] = ["inbox": callInbox.stateJSON]
            onMain {
                o["transcriber"] = self.callTranscriber.stateJSON
                o["recent"] = self.callTranscriber.recent().map { e -> [String: Any] in
                    var state = "\(e.state)"
                    if case .failed = e.state { state = "failed" }
                    return ["id": e.audio.deletingPathExtension().lastPathComponent, "title": CallMenuPolicy.title(e), "state": state]
                }
            }
            return (200, HttpServer.json(o))
        case "/test/calls/poll":
            onMain { self.callInbox.tick(force: true) }
            return (200, HttpServer.json(["ok": true]))
        case "/test/calls/menu":
            var rows: [String] = []
            onMain { rows = self.menu?.callsMenuForTest() ?? [] }
            return (200, HttpServer.json(["rows": rows]))
        case "/test/calls/retry":
            var found = false
            onMain {
                if let e = self.callTranscriber.recent(limit: 200).first(where: { $0.audio.deletingPathExtension().lastPathComponent == query["id"] }) {
                    self.callTranscriber.retry(e.audio)
                    found = true
                }
            }
            return (found ? 200 : 404, HttpServer.json(["ok": found]))
        case "/test/calls/transcribe":
            // The pipeline on a local file, without the phone. Never next to the caller's path:
            // a copy goes to `<root>/test/`, and only that folder is written (as `/test/clip/toast`'s png).
            guard let path = query["path"].map({ ($0 as NSString).expandingTildeInPath }),
                  ["m4a", "wav", "mp3", "aac"].contains((path as NSString).pathExtension.lowercased()),
                  FileManager.default.isReadableFile(atPath: path) else {
                return (400, HttpServer.json(["error": "path= an existing .m4a/.wav/.mp3/.aac"]))
            }
            let folder = callInbox.root.appendingPathComponent("test", isDirectory: true)
            let id = "test-" + (((path as NSString).lastPathComponent as NSString).deletingPathExtension)
                .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            let files = CallInboxPolicy.Files(folder: folder, id: id)
            let audio = folder.appendingPathComponent("\(id).\((path as NSString).pathExtension.lowercased())")
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                for old in [audio, files.transcript, files.segments, files.error] where fm.fileExists(atPath: old.path) {
                    try fm.removeItem(at: old)
                }
                try fm.copyItem(at: URL(fileURLWithPath: path), to: audio)
                let meta: [String: Any] = ["id": id, "name": query["name"] ?? "Test call", "number": "+40000000000",
                                           "direction": "in", "sim": "test", "startedAt": Int64(Date().timeIntervalSince1970 * 1000)]
                try JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("\(id).json"))
            } catch {
                return (500, HttpServer.json(["error": error.localizedDescription]))
            }
            onMain { self.callTranscriber.enqueue(audio) }
            return (200, HttpServer.json(["ok": true, "audio": audio.path, "transcript": folder.appendingPathComponent("\(id).txt").path]))
        case "/test/calls/toast":
            // The 📞 "transcript ready" overlay without a call; `&png=1` draws it to a file.
            let secs = Int(query["dur"] ?? "") ?? 192
            let meta = CallMeta(id: "test", number: "+40722000000", name: query["name"] ?? "Ion Popescu", direction: "in",
                                sim: nil, startedAt: Date(), durationSec: secs)
            var png: Data?
            onMain {
                self.callReady(CallEntry(meta: meta, audio: FileManager.default.temporaryDirectory.appendingPathComponent("test.m4a"), state: .done),
                               words: Int(query["words"] ?? "") ?? 412)
                if query["png"] != nil { png = self.clipSync.toast.png() }
            }
            var out: String?
            if let png {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("victor-net-call-toast.png")
                if (try? png.write(to: url)) != nil { out = url.path }
            }
            return (200, HttpServer.json(["ok": true, "png": orNull(out)]))
        case "/test/files/ignore":
            let secs = min(max(Double(query["s"] ?? "") ?? 60, 0), 900)
            onMain { self.clipSync.inbox.ignore(onlyDirect: query["direct"] == "1", for: secs) }
            return (200, HttpServer.json(clipSync.inbox.stateJSON))
        case "/test/hotspot/row":
            var row: [String: Any] = [:]
            onMain { row = self.menu?.hotspotRowForTest() ?? [:] }
            return (200, HttpServer.json(row))
        case "/test/hotspot/stop":
            // The menu's "Stop Hotspot", as a click would.
            onMain { self.menu?.stopHotspot() }
            return (200, "{\"ok\":true}")
        case "/test/hotspot/offline":
            hotspot.simulateOffline(seconds: min(max(Double(query["s"] ?? "") ?? 80, 1), 300))
            return (200, "{\"ok\":true}")
        case "/test/roaming":
            roaming.pollNow()
            return (200, roaming.diagnosticsJSON)
        case let p where p.hasPrefix("/test/roaming/stale/"):
            guard let ch = UInt8(p.dropFirst("/test/roaming/stale/".count)) else { return (400, "channel number") }
            PhoneChannelOpener.useStaleChannelOnce(ch)
            roaming.pollNow()
            return (200, roaming.diagnosticsJSON)
        case let p where p.hasPrefix("/test/phone-battery/simulate/"):
            let pct = Int(p.dropFirst("/test/phone-battery/simulate/".count))
            onMain { self.phoneBatteryBar.simulate(pct); self.menu?.refreshIcon() }
            return (200, HttpServer.json(["simulated": orNull(pct)]))
        case let p where p.hasPrefix("/test/airplane/simulate/"):
            let on = p.hasSuffix("/on")
            onMain { self.phoneAirplane(PhoneAirplane(on: on, at: Date())) }
            return (200, HttpServer.json(["airplane": on]))
        case let p where p.hasPrefix("/test/sim-hint/simulate/"):
            let on = p.hasSuffix("/on")
            onMain { self.menu?.simulateSwitchHint = on; self.menu?.refreshIcon() }
            return (200, HttpServer.json(["simulated": on]))
        case let p where p.hasPrefix("/test/roaming/simulate/"):
            let arg = String(p.dropFirst("/test/roaming/simulate/".count))
            onMain { self.roaming.simulate(remainingPct: Int(arg) ?? -1) }
            return (200, roaming.diagnosticsJSON)
        case "/test/roaming/gb-notice":
            // The ✈️ pill each SIM would show now, sent to Victor Mac (marks untouched).
            var texts: [String] = []
            onMain {
                guard let r = self.roaming.reading else { return }
                texts = RoamingGbNoticePolicy.perSim(r).map { RoamingGbNoticePolicy.text($0, now: Date()) }
                if query["send"] != "0" { AddonsBanner.show(texts.joined(separator: "   ")) }
            }
            return (200, HttpServer.json(["texts": texts]))
        case "/test/vodafone/ask":
            // The menu's "Ask Vodafone for What Is Left", as a click would; read the
            // outcome in the log (`📶 *123# →`, then `📶 Vodafone says`).
            DispatchQueue.main.async { self.menu?.askVodafoneNow() }
            return (200, "{\"ok\":true}")
        case "/test/menu/render":
            var path = ""
            onMain { path = self.menu?.renderRowsForTest() ?? "" }
            return (200, HttpServer.json(["png": path]))
        case "/test/icon":
            // The current icon, 8× on a light and a dark bar, to look at.
            var path = ""
            onMain { path = self.menu?.renderIconForTest(look: query["look"]) ?? "" }
            return (200, HttpServer.json(["png": path]))
        case "/test/menu/rows":
            var rows: [String] = []
            onMain { rows = self.menu?.rowsForTest() ?? [] }
            return (200, HttpServer.json(["rows": rows]))
        case "/test/menu/open":
            let secs = min(max(Double(query["close"] ?? "") ?? 3, 0.5), 30)
            DispatchQueue.main.async { self.menu?.openForTest(closeAfter: secs) }
            return (200, "{\"ok\":true}")
        default:
            return (404, "{\"error\":\"not found\"}")
        }
    }

    private func onMain(_ work: @escaping () -> Void) {
        let done = DispatchSemaphore(value: 0)
        RunLoop.main.perform(inModes: [.common]) { work(); done.signal() }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        _ = done.wait(timeout: .now() + 2)
    }

    func applicationWillTerminate(_ notification: Notification) {
        traffic.book.save()
        if (try? String(contentsOfFile: pidFilePath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "\(myPid)" {
            try? FileManager.default.removeItem(atPath: pidFilePath)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
