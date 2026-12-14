import Foundation
import SystemConfiguration

/// The phone's signal, and a fresh roaming reading, every 5 s — **only while the
/// Mac is on the phone's hotspot**, and over that hotspot's own network:
/// `GET http://<default gateway>:55126/status`, answered by `StatusServer.kt`
/// in the phone app.
///
/// Why HTTP here and Bluetooth elsewhere: off the hotspot the phone has no IP
/// route to this Mac, so the 20-minute roaming poll stays on Bluetooth
/// (`PhoneRoamingMonitor`). On the hotspot the gateway *is* the phone, a
/// request costs a few milliseconds and no paging, and 5 s is what a signal
/// icon needs — a Bluetooth page every 5 s would cost ~4 s each.
/// "La 20oct26 h09:43, mai aveti: … 22.86GB din Trafic rmg optiune …" — what
/// Vodafone said, when its data was taken, and how much the phone had counted in
/// the cycle at that moment.
struct VodafoneBalance: Equatable {
    let remainingMb: Int64
    let at: Date
    let usedAtBytes: Int64?
    let received: Date
    let validUntil: Date?
}

enum VodafonePolicy {
    /// Two pots (My Vodafone, 2026-10-21): the **monthly** EU roaming allowance
    /// (`planMb`, "Date roaming SEE … din 13702.98") and the **bought option**,
    /// whose remainder is the SMS's "N GB din Trafic rmg optiune". At Vodafone's
    /// timestamp, left = option + what the monthly allowance still had then
    /// (by the phone's count). Then remaining = plan + adjust − used ⇒
    /// adjust = left − plan + used-then; what is used after that comes off.
    static func adjustMb(_ v: VodafoneBalance, planMb: Int64, usedNowBytes: Int64) -> Int64 {
        let usedThenMb = (v.usedAtBytes ?? usedNowBytes) / 1_000_000
        let monthlyLeftThen = max(0, planMb - usedThenMb)
        return v.remainingMb + monthlyLeftThen - planMb + usedThenMb
    }
}

struct PhoneSignal: Equatable {
    /// 0…4, Android's `SignalStrength.level` for the data SIM.
    let level: Int
    let dbm: Int?
    /// "5G", "LTE", "3G"… — nil without READ_PHONE_STATE on the phone.
    let network: String?
    let operatorName: String?
    /// What the phone's status bar shows over its bars ("5G" on NSA too, "4G+"): `TelephonyDisplayInfo`.
    var shown: String? = nil
    let readAt: Date
    /// The data SIM's name as the phone shows it ("yoxo", "Vic"); nil from an older phone app.
    var sim: String? = nil
    /// LTE RSRP / 5G SS-RSRP, dBm.
    var rsrp: Int? = nil
    /// LTE RSSNR / 5G SS-SINR, dB: what decides the speed, more than the bars do.
    var sinr: Int? = nil
    /// Every active SIM, the data one included: both stay registered for calls.
    var sims: [SimSignal] = []
}

/// One SIM's signal, as `/status` → `signal.sims` reports it.
struct SimSignal: Equatable {
    let name: String
    let isData: Bool
    /// 0…4, on the phone's own status-bar scale when RSRP is known.
    let level: Int
    /// The network it is on, as the phone reads it ("Vodafone RO", "orange"); empty without service.
    var operatorName: String = ""
    let network: String?
    let rsrp: Int?
    let sinr: Int?
    /// What the phone's status bar shows over its bars ("5G" on NSA too, "4G+"); nil from an older phone app.
    var shown: String? = nil

    static func parse(_ list: Any?) -> [SimSignal] {
        (list as? [[String: Any]] ?? []).map {
            SimSignal(name: $0["name"] as? String ?? "?", isData: $0["data"] as? Bool ?? false,
                      level: ($0["rsrp"] as? NSNumber).map { PhoneStatusPolicy.bars(dbm: $0.intValue) }
                          ?? max(0, min(4, ($0["level"] as? NSNumber)?.intValue ?? 0)),
                      operatorName: $0["operator"] as? String ?? "",
                      network: $0["network"] as? String, rsrp: ($0["rsrp"] as? NSNumber)?.intValue,
                      sinr: ($0["sinr"] as? NSNumber)?.intValue, shown: $0["shown"] as? String)
        }
    }
}

/// 📶 The phone's SIMs under the hotspot's row, so a new place can be judged before switching by hand.
enum SimSignalPolicy {
    /// Shown by operator, not by the name given to the SIM (Victor, 2026-11-08: "Vic → Vodafone,
    /// yoxo → Orange"): the operator's whole name as the phone reads it, first letter capitalised
    /// ("NL KPN", "Vodafone RO") — no guessing which word is a country code (Victor, 2026-11-11).
    /// No service = the SIM's own name.
    static func label(_ s: SimSignal) -> String {
        let name = s.operatorName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return s.name }
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// Which SIM it is, ahead of the network it is on (Victor, 2026-11-18: "vdf:" / "yoxo:"), as
    /// abroad both show foreign networks: by its home network (MCC+MNC from the roaming reading),
    /// else the name the phone gives it, lowercased.
    static func tag(sim: String, key: String?) -> String {
        switch key {
        case "22601": return "vdf"
        case "22610": return "yoxo"
        default: return sim.lowercased()
        }
    }

    /// `label` behind the SIM's tag; a SIM without service (its label is its own name) = the tag alone.
    static func tagged(_ label: String, sim: String, key: String?) -> String {
        let t = tag(sim: sim, key: key)
        return label == sim || label.lowercased() == t ? t : "\(t): \(label)"
    }

    /// The network type as the phone's status bar shows it over the bars: its own word when it sends
    /// one (`shown`, from `TelephonyDisplayInfo`: "5G" on NSA, "4G+"), else from the raw type, where
    /// Samsung says "4G" for LTE. Unknown or empty = nothing drawn.
    static func generation(_ network: String?, shown: String? = nil) -> String? {
        if let s = shown?.trimmingCharacters(in: .whitespaces), !s.isEmpty, s.count <= 3 { return s }
        guard let n = network?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return nil }
        if n == "LTE" { return "4G" }
        return n.count <= 3 ? n : nil
    }

    /// The data SIM first, then the others by name.
    static func ordered(_ sims: [SimSignal]) -> [SimSignal] {
        sims.sorted { a, b in a.isData != b.isData ? a.isData : a.name < b.name }
    }

}

/// ⇄ over the bars, blinking (Victor, 2026-11-11): on the hotspot, a SIM that is not carrying data
/// has at least `margin` bars more than the one that is — worth switching the data SIM by hand
/// (the app cannot, see docs/victor-net.md).
enum SimSwitchHint {
    static let margin = 2

    /// The SIM to try instead, or nil. Both levels from `signal.sims`, so they are on the same scale.
    static func better(_ sims: [SimSignal]) -> SimSignal? {
        guard let data = sims.first(where: \.isData),
              let best = sims.filter({ !$0.isData }).max(by: { $0.level < $1.level }),
              best.level - data.level >= margin else { return nil }
        return best
    }

    static func tooltip(_ better: SimSignal, over sims: [SimSignal]) -> String {
        let data = sims.first(where: \.isData)
        return "\(SimSignalPolicy.label(better)) has \(better.level)/4, "
            + "data is on \(data.map(SimSignalPolicy.label) ?? "?") with \(data?.level ?? 0)/4 — try switching the data SIM"
    }
}

enum PhoneStatusPolicy {
    /// `{"signal":{"level":3,"dbm":-97,"network":"LTE","operator":"Vodafone RO"},"roaming":{…}}`
    static func parse(_ data: Data, now: Date) -> (PhoneSignal?, RoamingWarningPolicy.Reading?) {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil) }
        var signal: PhoneSignal?
        if let s = o["signal"] as? [String: Any], let level = (s["level"] as? NSNumber)?.intValue {
            let dbm = (s["dbm"] as? NSNumber)?.intValue
            signal = PhoneSignal(level: dbm.map(bars(dbm:)) ?? max(0, min(4, level)), dbm: dbm,
                                 network: s["network"] as? String, operatorName: s["operator"] as? String,
                                 shown: s["shown"] as? String, readAt: now, sim: s["sim"] as? String,
                                 rsrp: (s["rsrp"] as? NSNumber)?.intValue, sinr: (s["sinr"] as? NSNumber)?.intValue,
                                 sims: SimSignal.parse(s["sims"]))
        }
        var reading: RoamingWarningPolicy.Reading?
        if let r = o["roaming"] as? [String: Any],
           let json = try? JSONSerialization.data(withJSONObject: r),
           let line = String(data: json, encoding: .utf8) {
            reading = RoamingWarningPolicy.parse(line)
        }
        return (signal, reading)
    }

    /// `{"airplane":true,…}`: nil from a phone app older than 17 Nov 2026, which does not say.
    static func airplane(_ data: Data, now: Date) -> PhoneAirplane? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let on = o["airplane"] as? Bool else { return nil }
        return PhoneAirplane(on: on, at: now)
    }

    /// Vodafone's last balance SMS, as the phone caught it (`VodafoneSms.kt`).
    static func vodafone(_ data: Data) -> VodafoneBalance? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let v = o["vodafone"] as? [String: Any],
              let mb = (v["remainingMb"] as? NSNumber)?.int64Value,
              let at = (v["at"] as? NSNumber)?.doubleValue,
              let received = (v["received"] as? NSNumber)?.doubleValue else { return nil }
        let used = (v["usedAt"] as? NSNumber)?.int64Value ?? -1
        return VodafoneBalance(remainingMb: mb, at: Date(timeIntervalSince1970: at / 1000),
                               usedAtBytes: used >= 0 ? used : nil,
                               received: Date(timeIntervalSince1970: received / 1000),
                               validUntil: (v["validUntil"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) })
    }

    /// Bars from dBm on the scale the phone's own status bar uses, not Android's:
    /// at −102 dBm the S24 showed 2/4 while `SignalStrength.level` said 3
    /// (AOSP's LTE thresholds are −98/−108/−118; Samsung's are stricter).
    static func bars(dbm: Int) -> Int {
        switch dbm {
        case (-90)...: return 4
        case (-100)...: return 3
        case (-110)...: return 2
        case (-120)...: return 1
        default: return 0
        }
    }

    /// A signal older than this is not drawn: three missed polls.
    static let staleAfter: TimeInterval = 16
}

final class PhoneLink {
    private static let every: TimeInterval = 5

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 2
        c.timeoutIntervalForResource = 3
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    private var timer: Timer?
    private var inFlight = false
    private var lastError: String?
    /// When the first request of the current run of timeouts was sent (`LinkStall`).
    private var stallSentAt: Date?
    /// A run of timed-out requests ended with an answer: from the first one's send to now. Main thread.
    var onStall: ((Date, Date) -> Void)?

    /// The hotspot check, asked on every tick (from `NetworkState`).
    var onHotspot: () -> Bool = { false }
    /// Main thread.
    var onSignal: ((PhoneSignal?) -> Void)?
    var onReading: ((RoamingWarningPolicy.Reading) -> Void)?
    var onVodafone: ((VodafoneBalance) -> Void)?
    /// Every `/status` body, as it came (`PhoneBatteryBook`). Main thread.
    var onStatus: ((Data) -> Void)?
    /// Off the hotspot, `/config` and `/ussd` go over Bluetooth instead
    /// (`PhoneRoamingMonitor.request`): path, timeout, main-thread answer.
    var viaBluetooth: ((String, TimeInterval, @escaping (Data?, String?) -> Void) -> Void)?

    private(set) var signal: PhoneSignal?

    func start() {
        let t = Timer(timeInterval: Self.every, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    var stateJSON: [String: Any] {
        var o: [String: Any] = ["gateway": orNull(Self.gateway()), "last_error": orNull(lastError)]
        if let s = signal {
            o["signal"] = ["level": s.level, "dbm": orNull(s.dbm), "network": orNull(s.network),
                           "operator": orNull(s.operatorName),
                           "age_s": Int(Date().timeIntervalSince(s.readAt))]
        }
        return o
    }

    private func tick() {
        if let s = signal, Date().timeIntervalSince(s.readAt) > PhoneStatusPolicy.staleAfter {
            signal = nil
            onSignal?(nil)
        }
        guard onHotspot() else { stallSentAt = nil; return }
        guard !inFlight, let gw = Self.gateway(),
              let url = URL(string: "http://\(gw):\(Config.phoneStatusPort)\(PhoneAuth.statusPath)") else { return }
        inFlight = true
        let sent = Date()
        session.dataTask(with: url) { [weak self] data, _, error in
            RunLoop.main.perform(inModes: [.common]) {
                guard let self else { return }
                self.inFlight = false
                guard let data, error == nil else {
                    let why = error?.localizedDescription ?? "no answer"
                    if why != self.lastError { netInfo("📱 phone status: \(why)") }
                    self.lastError = why
                    // Only a timeout is a stall: "offline" or "could not connect" is the network or the app gone.
                    if (error as? URLError)?.code == .timedOut { self.stallSentAt = self.stallSentAt ?? sent }
                    else { self.stallSentAt = nil }
                    return
                }
                if self.lastError != nil { netInfo("📱 phone status answering again") }
                self.lastError = nil
                if let since = self.stallSentAt {
                    self.stallSentAt = nil
                    self.onStall?(since, Date())
                }
                let (signal, reading) = PhoneStatusPolicy.parse(data, now: Date())
                if let signal {
                    self.signal = signal
                    self.onSignal?(signal)
                }
                if let reading { self.onReading?(reading) }
                if let v = PhoneStatusPolicy.vodafone(data) { self.onVodafone?(v) }
                self.onStatus?(data)
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }.resume()
    }

    /// Settings go to the phone, which keeps them because it is the one that
    /// counts and refuses the hotspot (`/config` in `StatusServer.kt`); only on
    /// its hotspot. Main thread: the fresh reading, or why not.
    func configure(_ params: [String: String], done: @escaping (RoamingWarningPolicy.Reading?, String?) -> Void) {
        // Encoded: a value carrying "&guardOff=1" must stay one value (security review, 13 Nov 2026).
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let q = params.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
        get("/config?\(q)", timeout: 4) { [weak self] data, error in
            guard let data else { return done(nil, error) }
            let (_, reading) = PhoneStatusPolicy.parse(data, now: Date())
            if let reading { self?.onReading?(reading) }
            done(reading, reading == nil ? "the phone answered without a reading" : nil)
        }
    }

    /// `*123#` dialled by the phone on its data SIM; Vodafone's answer as text.
    func askVodafone(done: @escaping (String?, String?) -> Void) {
        get("/ussd", timeout: 25) { data, error in
            guard let data, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return done(nil, error ?? "unreadable answer")
            }
            done(o["answer"] as? String, o["error"] as? String)
        }
    }

    /// Pause (`hold`) or resume the phone's music — `PhoneMediaPause`. Main thread.
    func media(hold: Bool, ttl: Int, done: @escaping (Data?, String?) -> Void) {
        get(hold ? "/media?hold=1&ttl=\(ttl)" : "/media?hold=0", timeout: 2, done: done)
    }

    /// Walkie Talkie's radio squelch in the phone's headphones — `PhoneMediaPause`. Main thread.
    func chime(kind: String, done: @escaping (Data?, String?) -> Void) {
        get("/chime?k=\(kind)", timeout: 2, done: done)
    }

    /// Stops the phone's hotspot; on it, the answer may be lost with the link. Main thread.
    func stopHotspot(done: @escaping (Data?, String?) -> Void) {
        get("/hotspot/off", timeout: 3, done: done)
    }

    /// One sealed clip for the phone — `ClipSync`. Main thread.
    func clip(_ sealed: String, done: @escaping (Data?, String?) -> Void) {
        get("/clip?c=\(sealed)", timeout: 3, done: done)
    }

    private static let signingKey = ClipCrypto.key(hex: Config.clipKey)

    /// The phone's address on the home Wi-Fi, when known (`PhoneLan.homeAddress`). Main thread.
    var homeAddress: (() -> String?)?

    private func get(_ unsigned: String, timeout: TimeInterval, done: @escaping (Data?, String?) -> Void) {
        let path = PhoneAuth.sign(unsigned, key: Self.signingKey)
        guard onHotspot(), let gw = Self.gateway(),
              let url = URL(string: "http://\(gw):\(Config.phoneStatusPort)\(path)") else {
            let bluetooth: () -> Void = { [weak self] in
                guard let self, let viaBluetooth = self.viaBluetooth else {
                    return done(nil, "only while this Mac is on the phone's hotspot")
                }
                // Signed again: the Wi-Fi try may have spent the first signature.
                viaBluetooth(PhoneAuth.sign(unsigned, key: Self.signingKey), timeout + 20, done)
            }
            // **The home Wi-Fi first** (2026-11-27): where `PhoneLan` has found the phone, a
            // question is milliseconds there and seconds over a fresh Bluetooth channel.
            guard let lan = homeAddress?(),
                  let lanURL = URL(string: "http://\(lan):\(Config.phoneStatusPort)\(path)") else { return bluetooth() }
            var request = URLRequest(url: lanURL)
            request.timeoutInterval = timeout
            URLSession.shared.dataTask(with: request) { data, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode
                // Bluetooth only when the question cannot have reached the phone — a timeout may
                // be one that did (`/ussd` dialled twice, a clip or a squelch delivered twice:
                // the review of 2026-11-27). `/media` is the exception: a hold with a ttl, safe twice.
                let unreached = Self.neverReached(error) || unsigned.hasPrefix("/media")
                RunLoop.main.perform(inModes: [.common]) {
                    if error == nil, status == 200 { done(data, nil) }
                    else if error != nil, unreached { bluetooth() }
                    else { done(data, error?.localizedDescription ?? "the phone answered \(status ?? 0) over the Wi-Fi") }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }.resume()
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        URLSession.shared.dataTask(with: request) { data, _, error in
            RunLoop.main.perform(inModes: [.common]) { done(data, error?.localizedDescription) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }.resume()
    }

    /// A connect-level failure: the request never left this Mac or found no phone.
    static func neverReached(_ error: Error?) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.cannotConnectToHost, .cannotFindHost, .notConnectedToInternet, .dnsLookupFailed].contains(code)
    }

    /// The IPv4 default router — on the hotspot, the phone itself.
    static func gateway() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "VictorNet.PhoneLink" as CFString, nil, nil),
              let v = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return v["Router"] as? String
    }
}
