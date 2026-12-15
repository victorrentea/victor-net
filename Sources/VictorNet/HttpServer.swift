import AppKit
import Foundation
import Network

/// Headless hooks on `127.0.0.1:55126`, so "what does it think the network is?"
/// is one `curl`. Handlers run on the server's queue; anything that touches the
/// UI hops to the main run loop.
///
///   GET /ping                          → {"ok":true,"app":"victor-net","built":…}
///   GET /phone/battery                 → {"pct":63,"charging":false,"age_s":120} ({"pct":-1} = unknown); read by Victor Mac
///   GET /test/state                    → network, icon (+ its tooltip), traffic, phone link
///   GET /test/clip/toast?text=…&png=1 → the toast a clip from the phone shows ("Open in Browser" for a link), drawn to a PNG in the temp folder
///
/// **Not for browsers** (security review, 13 Nov 2026): every hook is a GET with side effects
/// (start/stop the hotspot, dial *123#, a fake link toast), so a page could fire one with a
/// single navigation or `<img>`. A request carrying `Origin`, `Referer` or `Sec-Fetch-*` — which
/// curl and the sibling apps never send and browsers always do — or a `Host` other than this
/// address (DNS rebinding) gets 403 before any route runs.
///   GET /test/hotspot                  → open the phone's beacon channel now (see HotspotFallback)
///   GET /test/hotspot/start            → the menu's "Start Hotspot"; progress in /test/state → hotspot
///   GET /test/hotspot/offline?s=80     → the fallback believes there is no internet for s seconds, and evaluates
///   GET /test/roaming                  → ask the phone over Bluetooth now; answers the previous state
///   GET /test/roaming/stale/<n>        → the same, but open channel <n> first, as a stale SDP cache would
///   GET /test/roaming/simulate/<pct>   → pretend <pct>% is left (`off` clears)
///   GET /test/roaming/gb-notice[?send=0] → the ✈️ "another GB gone" pill of each SIM, sent to Victor Mac
///   GET /test/phone-battery/simulate/<pct> → the menu bar's low phone battery at <pct>% (`off` clears)
///   GET /test/airplane/simulate/on     → the phone said it is in airplane mode: ✈ instead of the bars off the hotspot (`off` clears)
///   GET /test/sim-hint/simulate/on     → the blinking ⇄ over the bars, as if the other SIM had 2+ bars more (`off` clears; on the hotspot only)
///   GET /test/vodafone/ask             → the menu's "Ask Vodafone" (*123#, over Bluetooth off the hotspot)
///   GET /test/icon?look=away3|away-low|hotspot-gauge|hotspot-red|airplane|filling0.4 → that menu bar look (or the current one) 8×, light and dark, to a PNG
///   GET /test/menu/render              → the hotspot button's states and the menu's rows drawn to a PNG
///   GET /test/menu/open?close=4        → open the menu as a click would, closing itself
///   GET /test/linkstall/state          → ⚠️ the stall detector: the stalls on the network in use, the episode, the last toast, its last log lines, the rule
///   GET /test/linkstall/simulate?n=4&every=210&dur=14&png=1 → n stalls as if they had happened, the alarm decided as live (toast drawn to a PNG)
///   GET /test/linkstall/reset          → forget the stalls, the episode and the toast's 30-min clock
///   GET /test/hotspot-quality/flush    → 📈 the current hotspot window written to ~/.victor-net/hotspot-quality.jsonl now (`/test/state` → `hotspot_quality`)
///   GET /test/band/simulate/2.4|5|6    → the Mac's Wi-Fi channel, as if (the band row, the 2.4 GHz warning on the hotspot); `off` = the real one
///   GET /test/calls/state              → 📞 the call inbox (route, last poll, errors), the transcriber (queue, current), the recent calls
///   GET /test/calls/poll               → ask the phone's /calls now
///   GET /test/calls/menu               → the 📞 Calls submenu's titles, built as if opened
///   GET /test/calls/retry?id=<id>      → a ⚠️ call transcribed again
///   GET /test/calls/transcribe?path=<m4a> → the pipeline on a local file: copied to <calls>/test/, transcribed there
///   GET /test/calls/toast?name=…&words=…&png=1 → the "Call with … - N words" overlay without a call
final class HttpServer {
    static let port: UInt16 = 55126

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "victor-net-http", qos: .utility)
    /// The route table lives with the app, which owns every piece it reads.
    private let route: (String, [String: String]) -> (Int, String)

    init(route: @escaping (String, [String: String]) -> (Int, String)) {
        self.route = route
    }

    func start() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        guard let listener = try? NWListener(using: params) else {
            netError("HTTP: failed to bind port \(Self.port)")
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: netInfo("HTTP test hooks on 127.0.0.1:\(Self.port)")
            case .failed(let err): netError("HTTP server failed: \(err)")
            default: break
            }
        }
        listener.start(queue: queue)
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self else { conn.cancel(); return }
            let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let (path, query) = Self.target(of: raw)
            // The whole head in this one read, or nothing runs: a 70 KB URL pushed the headers past
            // the read and the browser check failed open (re-review, 13 Nov 2026).
            let (status, body) = !Self.completeHead(raw)
                ? (400, "{\"error\":\"request head too long or incomplete\"}")
                : Self.fromBrowserOrForeignHost(raw)
                ? (403, "{\"error\":\"not for browsers\"}")
                : self.route(path, query)
            let reason = status == 200 ? "OK" : status == 403 ? "Forbidden" : status == 400 ? "Bad Request" : "Not Found"
            var out = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n".utf8)
            out.append(Data(body.utf8))
            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    /// The head ends within the first 16 KB: what the checks below read is all there is.
    static func completeHead(_ request: String) -> Bool {
        guard let end = request.range(of: "\r\n\r\n") else { return false }
        return request.utf8.distance(from: request.utf8.startIndex, to: end.lowerBound.samePosition(in: request.utf8) ?? request.utf8.endIndex) <= 16_384
    }

    /// True for a browser's request (it always sends one of these) or a foreign `Host`.
    static func fromBrowserOrForeignHost(_ request: String) -> Bool {
        let headers = request.components(separatedBy: "\r\n").dropFirst()
            .prefix { !$0.isEmpty }
            .compactMap { line -> (String, String)? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return (line[..<colon].lowercased().trimmingCharacters(in: .whitespaces),
                        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
        for (name, value) in headers {
            if name == "origin" || name == "referer" || name.hasPrefix("sec-fetch-") { return true }
            if name == "host", !["127.0.0.1:\(port)", "localhost:\(port)", "127.0.0.1", "localhost"].contains(value.lowercased()) {
                return true
            }
        }
        return false
    }

    /// `GET /a/b?x=1 HTTP/1.1` → (`/a/b`, ["x": "1"]).
    static func target(of request: String) -> (String, [String: String]) {
        let parts = request.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let comps = URLComponents(string: String(parts[1])) else { return ("", [:]) }
        var q: [String: String] = [:]
        comps.queryItems?.forEach { q[$0.name] = $0.value ?? "" }
        return (comps.path, q)
    }

    static func json(_ o: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

/// `nil` as JSON `null`, without making the compiler infer `?? NSNull()` per literal.
func orNull(_ v: Any?) -> Any { v ?? NSNull() }
