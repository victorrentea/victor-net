import CryptoKit
import Foundation

/// One recorded call the phone has not handed over yet, from its sealed `/calls` listing
/// (`CallRecorder` in `victor-phone-addons`, wire protocol in its docs/call-recording.md).
struct PendingCall: Equatable {
    let id: String
    let size: Int64
    /// 64 hex digits, this call's own key for the frames of `/calls/file`.
    let key: String
    /// As the phone sent it, written verbatim next to the audio as `<id>.json`.
    let meta: Data
}

/// What a call's `<id>.json` says, read leniently: the phone may add fields, and `sim` came as a
/// label (`"Vic"`) though a slot number would be just as plausible.
struct CallMeta: Equatable {
    var id: String
    var number: String?
    var name: String?
    /// `in` / `out`.
    var direction: String?
    var sim: String?
    var startedAt: Date
    var durationSec: Int?

    static func parse(_ data: Data) -> CallMeta? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = o["id"] as? String,
              let ms = (o["startedAt"] as? NSNumber)?.doubleValue else { return nil }
        func text(_ key: String) -> String? {
            switch o[key] {
            case let s as String: return s.isEmpty ? nil : s
            case let n as NSNumber: return n.stringValue
            default: return nil
            }
        }
        return CallMeta(id: id, number: text("number"), name: text("name"), direction: text("direction"),
                        sim: text("sim"), startedAt: Date(timeIntervalSince1970: ms / 1000),
                        durationSec: (o["durationSec"] as? NSNumber)?.intValue)
    }

    var who: String { name ?? number ?? "Unknown number" }
}

/// No sockets, no files: what `CallInbox` believes and where it puts things, for the tests.
enum CallInboxPolicy {
    /// `{"calls":[{"id","size","key","meta":{…}}]}`, already unsealed. A call with an unusable id,
    /// size or key is left out (and so left on the phone), never guessed at.
    static func parseListing(_ plain: Data) -> [PendingCall] {
        guard let o = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              let calls = o["calls"] as? [[String: Any]] else { return [] }
        return calls.compactMap { c in
            guard let id = c["id"] as? String, isSafeId(id),
                  let size = (c["size"] as? NSNumber)?.int64Value, size > 0,
                  let key = c["key"] as? String, ClipCrypto.key(hex: key) != nil,
                  let meta = c["meta"] as? [String: Any],
                  let metaData = try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .prettyPrinted])
            else { return nil }
            return PendingCall(id: id, size: size, key: key, meta: metaData)
        }
    }

    /// The id becomes a file name here: letters, digits, `_`, `-`, `.`, never a path, never
    /// hidden. The phone's look like `2026-12-14_2124_in_0700123456_Vic`.
    static func isSafeId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 120 && !id.hasPrefix(".") && !id.contains("..")
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "_-.".unicodeScalars.contains($0) }
    }

    /// `<root>/2026-12/`: one folder a month, by when the call started, in this Mac's time zone.
    static func folder(root: URL, startedAt: Date, timeZone: TimeZone = .current) -> URL {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month], from: startedAt)
        return root.appendingPathComponent(String(format: "%04d-%02d", c.year ?? 1970, c.month ?? 1), isDirectory: true)
    }

    /// The files of one call, all named after its id.
    struct Files {
        let audio, meta, transcript, segments, error: URL
        init(folder: URL, id: String) {
            audio = folder.appendingPathComponent("\(id).m4a")
            meta = folder.appendingPathComponent("\(id).json")
            transcript = folder.appendingPathComponent("\(id).txt")
            segments = folder.appendingPathComponent("\(id).segments.json")
            error = folder.appendingPathComponent("\(id).error")
        }
        init(audio: URL) {
            self.init(folder: audio.deletingLastPathComponent(), id: audio.deletingPathExtension().lastPathComponent)
        }
    }

    enum Route: Equatable {
        /// `adb forward` to the phone on the cable: `127.0.0.1:<forwarded port>`.
        case usb(serial: String)
        /// The phone's own address: the hotspot's gateway, or its home Wi-Fi address.
        case lan(String)

        var name: String {
            switch self {
            case .usb: return "usb"
            case .lan: return "lan"
            }
        }
    }

    /// The cable first: it is there when the phone is, it does not care which network the Mac
    /// is on, and it is the fastest. Never Railway: a call does not leave the two devices.
    static func route(usbSerial: String?, lan: String?) -> Route? {
        if let usbSerial { return .usb(serial: usbSerial) }
        if let lan { return .lan(lan) }
        return nil
    }

    /// `adb devices -l` → the serials in state `device` (not `unauthorized`, not `offline`).
    static func adbDevices(_ output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 2, cols[1] == "device" else { return nil }
            return String(cols[0])
        }
    }

    /// The pending calls also show in the phone's `/status` as `"calls": <count>` (or a list):
    /// read every 5 s on the hotspot, so a call is pulled seconds after it ends.
    static func statusAnnouncesCalls(_ data: Data) -> Bool {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        switch o["calls"] {
        case let n as NSNumber: return n.intValue > 0
        case let a as [Any]: return !a.isEmpty
        default: return false
        }
    }
}

/// 📞 Calls recorded on the phone come here, over the USB cable (`adb forward`) or the phone's
/// own network (its hotspot, the home Wi-Fi), never the internet. Docs: docs/calls.md.
///
/// Every 15 s: is the phone on the cable, is there a way at all; with one, `/calls` every 15 s
/// and at once when a way appears or `/status` says a call waits. Each call: frames from
/// `/calls/file`, decrypted with that call's key into `<root>/YYYY-MM/<id>.m4a`, its meta beside
/// it, and only then `/calls/done`. All the network and disk work runs on one serial queue, so
/// two polls never fetch the same call.
final class CallInbox {
    static let pollEvery: TimeInterval = 15
    static let forwardedPort: UInt16 = 55136

    let root: URL
    private let queue = DispatchQueue(label: "victor-net-calls", qos: .utility)
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 1800
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    private var timer: Timer?

    /// The phone's address on a network both are on (hotspot gateway, home Wi-Fi). Main thread.
    var lanAddress: () -> String? = { nil }
    /// A call is on disk, decrypted and acknowledged. Main thread.
    var onStored: ((URL) -> Void)?

    // Touched on `queue` only.
    private var busy = false
    private var lastRoute: CallInboxPolicy.Route?
    private var lastPoll: Date?
    private var lastError: String?
    private var lastStored: (Date, String)?
    private var storedCount = 0
    private var pending = 0
    /// adb serial → the phone's `ro.serialno`, asked once per device (the tablet is asked once too).
    private var serialNos: [String: String] = [:]
    private var forwarded: String?

    init(root: URL) {
        self.root = root
    }

    static var configuredRoot: URL {
        let raw = Config.values["CALLS_DIR"].map { ($0 as NSString).expandingTildeInPath }
        return raw.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Calls", isDirectory: true)
    }

    /// The phone's `ro.serialno`: `PHONE_SERIAL`, or the first line of the file `PHONE_SERIAL_FILE`
    /// names. Neither = no USB route (the LAN still works).
    static var wantedSerial: String? {
        if let s = Config.values["PHONE_SERIAL"], !s.isEmpty { return s }
        guard let f = Config.values["PHONE_SERIAL_FILE"],
              let text = try? String(contentsOfFile: (f as NSString).expandingTildeInPath, encoding: .utf8) else { return nil }
        let s = text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return s.isEmpty ? nil : s
    }

    static var adbPath: String? {
        let candidates = [Config.values["ADB"].map { ($0 as NSString).expandingTildeInPath },
                          "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                          (("~/Library/Android/sdk/platform-tools/adb") as NSString).expandingTildeInPath]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start() {
        guard ClipCrypto.key(hex: Config.clipKey) != nil else {
            return netInfo("📞 calls off: no CLIP_KEY to sign the requests with")
        }
        let t = Timer(timeInterval: Self.pollEvery, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    /// Main thread: read the LAN address here, then do the rest on the queue.
    func tick(force: Bool = false) {
        let lan = lanAddress()
        queue.async { [weak self] in self?.poll(lan: lan, force: force) }
    }

    /// `/status` said calls are waiting. Any thread: the Bluetooth poll answers on its own queue.
    func phoneStatus(_ data: Data) {
        guard CallInboxPolicy.statusAnnouncesCalls(data) else { return }
        RunLoop.main.perform(inModes: [.common]) { [weak self] in self?.tick(force: true) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    var stateJSON: [String: Any] {
        queue.sync {
            ["root": root.path, "route": orNull(lastRoute?.name),
             "last_poll_ago_s": orNull(lastPoll.map { Int(Date().timeIntervalSince($0)) }),
             "last_error": orNull(lastError), "pending_on_phone": pending, "stored_this_run": storedCount,
             "last_stored": orNull(lastStored?.1),
             "last_stored_ago_s": orNull(lastStored.map { Int(Date().timeIntervalSince($0.0)) }),
             "usb_serial_wanted": Self.wantedSerial != nil, "adb": orNull(Self.adbPath)]
        }
    }

    // MARK: - On the queue

    private func poll(lan: String?, force: Bool) {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let route = CallInboxPolicy.route(usbSerial: usbSerial(), lan: lan)
        let appeared = route != nil && route != lastRoute
        if route != lastRoute { netInfo("📞 calls route: \(route?.name ?? "none")") }
        lastRoute = route
        guard let route else { return }
        if !force, !appeared, let last = lastPoll, Date().timeIntervalSince(last) < Self.pollEvery - 1 { return }
        lastPoll = Date()
        guard let base = base(for: route) else { return }
        guard let calls = listing(base) else { return }
        pending = calls.count
        for call in calls.sorted(by: { $0.id < $1.id }) {
            fetch(call, from: base)
        }
    }

    private func base(for route: CallInboxPolicy.Route) -> String? {
        switch route {
        case .lan(let ip):
            return "http://\(ip):\(Config.phoneStatusPort)"
        case .usb(let serial):
            if forwarded != serial {
                guard run(["-s", serial, "forward", "tcp:\(Self.forwardedPort)", "tcp:\(Config.phoneStatusPort)"]) != nil else {
                    fail("adb forward failed")
                    return nil
                }
                forwarded = serial
            }
            return "http://127.0.0.1:\(Self.forwardedPort)"
        }
    }

    /// The adb serial of the configured phone, if it is on the cable and authorised.
    private func usbSerial() -> String? {
        guard let wanted = Self.wantedSerial, Self.adbPath != nil,
              let out = run(["devices", "-l"]) else { return nil }
        let serials = CallInboxPolicy.adbDevices(out)
        if serials.isEmpty { forwarded = nil }
        for s in serials {
            if s == wanted { return s }
            if serialNos[s] == nil {
                serialNos[s] = run(["-s", s, "shell", "getprop", "ro.serialno"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            if serialNos[s] == wanted { return s }
        }
        return nil
    }

    private func listing(_ base: String) -> [PendingCall]? {
        guard let key = PhoneAuth.key else { return nil }
        guard let (data, status) = get(base + PhoneAuth.sign("/calls", key: key), timeout: 10) else { return nil }
        guard status == 200 else {
            fail(status == 404 ? "the phone app has no /calls (older than 14 Dec 2026)" : "/calls answered \(status)")
            return nil
        }
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sealed = o["sealed"] as? String,
              let plain = ClipCrypto.openData(sealed, key: key) else {
            fail("/calls did not open: another CLIP_KEY?")
            return nil
        }
        if lastError != nil { netInfo("📞 calls: the phone answers again") }
        lastError = nil
        return CallInboxPolicy.parseListing(plain)
    }

    private func fetch(_ call: PendingCall, from base: String) {
        guard let key = ClipCrypto.key(hex: call.key), let signing = PhoneAuth.key,
              let meta = CallMeta.parse(call.meta) else { return }
        let fm = FileManager.default
        let folder = CallInboxPolicy.folder(root: root, startedAt: meta.startedAt)
        let files = CallInboxPolicy.Files(folder: folder, id: call.id)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // Already here (the ack was lost last time): only the ack is missing.
            let have = (try? fm.attributesOfItem(atPath: files.audio.path)[.size] as? NSNumber)?.int64Value
            if have != call.size {
                let started = Date()
                guard let temp = download(base + PhoneAuth.sign("/calls/file?id=\(call.id)", key: signing)) else { return }
                defer { try? fm.removeItem(at: temp) }
                let part = folder.appendingPathComponent(".\(call.id).m4a.part")
                defer { try? fm.removeItem(at: part) }
                try FileFrames.decrypt(temp, to: part, key: key, expectedSize: call.size)
                try call.meta.write(to: files.meta, options: .atomic)
                if fm.fileExists(atPath: files.audio.path) { try fm.removeItem(at: files.audio) }
                try fm.moveItem(at: part, to: files.audio)
                netInfo("📞 call fetched: \(call.size) bytes in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            }
            guard let (data, status) = get(base + PhoneAuth.sign("/calls/done?id=\(call.id)", key: signing), timeout: 10),
                  status == 200, (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["ok"] as? Bool == true else {
                // Stored, not acknowledged: the next poll offers it again, and the size check
                // above skips straight to the ack.
                return fail("/calls/done not acknowledged; again at the next poll")
            }
            storedCount += 1
            lastStored = (Date(), call.id)
            let audio = files.audio
            RunLoop.main.perform(inModes: [.common]) { [weak self] in self?.onStored?(audio) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        } catch {
            fail("call not stored: \((error as NSError).domain) \((error as NSError).code)")
        }
    }

    private func fail(_ why: String) {
        if why != lastError { netInfo("📞 \(why)") }
        lastError = why
    }

    // MARK: - Blocking helpers (the queue is ours)

    private func get(_ url: String, timeout: TimeInterval) -> (Data, Int)? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u)
        request.timeoutInterval = timeout
        let done = DispatchSemaphore(value: 0)
        var result: (Data, Int)?
        var failure: String?
        session.dataTask(with: request) { data, response, error in
            if let status = (response as? HTTPURLResponse)?.statusCode { result = (data ?? Data(), status) }
            failure = error.map { "\(($0 as NSError).code)" }
            done.signal()
        }.resume()
        done.wait()
        if result == nil { fail("the phone did not answer (\(failure ?? "?"))") }
        return result
    }

    private func download(_ url: String) -> URL? {
        guard let u = URL(string: url) else { return nil }
        let done = DispatchSemaphore(value: 0)
        var kept: URL?
        var why: String?
        session.downloadTask(with: u) { temp, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            if let temp, status == 200 {
                // The temp file is gone once this returns: keep it.
                let mine = FileManager.default.temporaryDirectory.appendingPathComponent("victor-net-call-\(UUID().uuidString)")
                if (try? FileManager.default.moveItem(at: temp, to: mine)) != nil { kept = mine }
            } else {
                why = error.map { "\(($0 as NSError).code)" } ?? "status \(status ?? 0)"
            }
            done.signal()
        }.resume()
        done.wait()
        if kept == nil { fail("call download failed (\(why ?? "?"))") }
        return kept
    }

    /// adb, at most 8 s. nil = it failed or hung.
    private func run(_ args: [String]) -> String? {
        guard let adb = Self.adbPath else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date() + 8
        while p.isRunning, Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate(); return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
    }
}
