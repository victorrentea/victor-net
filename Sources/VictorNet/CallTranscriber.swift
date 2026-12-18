import AppKit
import Foundation

/// One call on disk, as the menu shows it.
struct CallEntry: Equatable {
    enum State: Equatable { case transcribing, queued, failed(String), done }

    let meta: CallMeta
    let audio: URL
    let state: State

    var files: CallInboxPolicy.Files { CallInboxPolicy.Files(audio: audio) }
}

/// How long a call's audio outlives its transcript. Pure, so a test pins it.
enum CallRetention {
    static var audioKeepDays: Int { Int(Config.values["CALLS_AUDIO_KEEP_DAYS"] ?? "") ?? 30 }

    /// Only with a transcript, and only once it is older than [audioKeepDays].
    static func deleteAudio(transcriptWritten: Date?, now: Date, keepDays: Int = audioKeepDays) -> Bool {
        guard let transcriptWritten else { return false }
        return now.timeIntervalSince(transcriptWritten) > TimeInterval(keepDays) * 86_400
    }
}

/// The menu's words for a call. No AppKit, so a test can pin them.
enum CallMenuPolicy {
    static let shown = 15

    /// `↙ Ion Popescu ⏳` on the left, `3h ago · 3:12` aligned right (Victor, 2026-12-19: how long
    /// ago, then how long, in a column); the exact day and hour stay in the tooltip (`day`).
    static func columns(_ e: CallEntry, now: Date = Date()) -> (left: String, right: String) {
        let arrow = e.meta.direction == "out" ? "↗" : e.meta.direction == "in" ? "↙" : "•"
        let mark: String
        switch e.state {
        case .transcribing, .queued: mark = " ⏳"
        case .failed: mark = " ⚠️"
        case .done: mark = ""
        }
        var right = [ago(e.meta.startedAt, now: now)]
        if let d = e.meta.durationSec { right.append(duration(d)) }
        return ("\(arrow) \(e.meta.who)\(mark)", right.joined(separator: " · "))
    }

    /// The two columns with a tab between: the menu puts a right-aligned tab stop there.
    static func title(_ e: CallEntry, now: Date = Date()) -> String {
        let c = columns(e, now: now)
        return "\(c.left)\t\(c.right)"
    }

    /// `now`, `12m ago`, `3h ago`, `2d ago`, `3w ago`, `4mo ago`.
    static func ago(_ date: Date, now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        switch s {
        case ..<60: return "now"
        case ..<3600: return "\(s / 60)m ago"
        case ..<86_400: return "\(s / 3600)h ago"
        case ..<(7 * 86_400): return "\(s / 86_400)d ago"
        case ..<(30 * 86_400): return "\(s / (7 * 86_400))w ago"
        default: return "\(s / (30 * 86_400))mo ago"
        }
    }

    /// `14:02` today, `Yesterday 14:02`, `Mon 14:02` this week, `3 Dec 14:02` before.
    static func day(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "HH:mm"
        let time = f.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return "Yesterday \(time)" }
        if now.timeIntervalSince(date) < 6 * 86_400 { f.dateFormat = "EEE HH:mm"; return f.string(from: date) }
        f.dateFormat = "d MMM HH:mm"
        return f.string(from: date)
    }

    static func duration(_ seconds: Int) -> String {
        seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// The overlay when a transcript is ready, exactly `Call with <who> - <n> words` (Victor,
    /// 2026-12-14): the contact's name, else the number.
    static func readyLine(_ meta: CallMeta, words: Int) -> (label: String, what: String) {
        ("Call with \(meta.who)", "- \(words) \(words == 1 ? "word" : "words")")
    }

    /// The words said in the call: those of every turn in `<id>.segments.json`.
    static func wordCount(segmentsJSON data: Data) -> Int {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let segments = o["segments"] as? [[String: Any]] else { return 0 }
        return segments.reduce(0) { n, s in
            n + ((s["text"] as? String) ?? "").split(whereSeparator: { $0.isWhitespace }).filter { $0.contains { $0.isLetter || $0.isNumber } }.count
        }
    }
}

/// 📝 Each call fetched by `CallInbox` is transcribed here, by `tools/calls/call_transcribe.py`
/// (mlx-whisper + who spoke), niced, **one at a time**, in the background. Docs: docs/calls.md.
///
/// The files are the state: `<id>.txt` = done; `<id>.error` = failed, with the reason, shown ⚠️
/// in the menu and retried from there; neither = waiting. So a restart picks up where it was,
/// and nothing is kept in memory that the folder does not also say. Main thread.
final class CallTranscriber {
    let root: URL
    private var queue: [URL] = []
    private var current: (audio: URL, process: Process, started: Date)?
    private var stderrTail = ""
    private var lastDone: (Date, String, Bool)?

    /// A transcript was written. Main thread.
    var onDone: ((CallEntry) -> Void)?

    init(root: URL) {
        self.root = root
    }

    /// The calls waiting from before this run: on disk, no transcript, not failed.
    func start() {
        pruneAudio()
        for e in recent(limit: 200) where e.state == .queued { enqueue(e.audio) }
    }

    /// **Transcripts are kept forever, the audio is not** (Victor, 2026-12-14: *„recordurile audio -
    /// nu; doar transcripturile"*). A call's `.m4a` is deleted [CallRetention.audioKeepDays] after
    /// its transcript was written, and only once that transcript exists: a failed or waiting call
    /// keeps its audio. Meta, transcript and segments are never touched.
    func pruneAudio(now: Date = Date()) {
        let fm = FileManager.default
        let months = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.range(of: #"^\d{4}-\d{2}$"#, options: .regularExpression) != nil }
        var gone = 0
        for month in months {
            let folder = root.appendingPathComponent(month, isDirectory: true)
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".m4a") {
                let files = CallInboxPolicy.Files(audio: folder.appendingPathComponent(name))
                let written = (try? fm.attributesOfItem(atPath: files.transcript.path))?[.modificationDate] as? Date
                guard CallRetention.deleteAudio(transcriptWritten: written, now: now), current?.audio != files.audio else { continue }
                if (try? fm.removeItem(at: files.audio)) != nil { gone += 1 }
            }
        }
        if gone > 0 { netInfo("📞 deleted the audio of \(gone) call(s) transcribed over \(CallRetention.audioKeepDays) days ago; transcripts kept") }
    }

    func enqueue(_ audio: URL) {
        guard !queue.contains(audio), current?.audio != audio else { return }
        queue.append(audio)
        next()
    }

    /// ⚠️ → again: the reason goes, the call joins the queue.
    func retry(_ audio: URL) {
        try? FileManager.default.removeItem(at: CallInboxPolicy.Files(audio: audio).error)
        enqueue(audio)
    }

    var stateJSON: [String: Any] {
        ["root": root.path, "queue": queue.map(\.lastPathComponent),
         "current": orNull(current?.audio.lastPathComponent),
         "current_s": orNull(current.map { Int(Date().timeIntervalSince($0.started)) }),
         "last_done": orNull(lastDone?.1), "last_ok": orNull(lastDone?.2),
         "last_done_ago_s": orNull(lastDone.map { Int(Date().timeIntervalSince($0.0)) }),
         "python": Self.python, "script": orNull(Self.script?.path)]
    }

    // MARK: - The calls on disk

    /// Newest first, read from `<root>/YYYY-MM/<id>.json`.
    func recent(limit: Int = CallMenuPolicy.shown) -> [CallEntry] {
        let fm = FileManager.default
        let months = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.range(of: #"^\d{4}-\d{2}$"#, options: .regularExpression) != nil }
            .sorted(by: >)
        var out: [CallEntry] = []
        for month in months {
            let folder = root.appendingPathComponent(month, isDirectory: true)
            let metas = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix(".json") && !$0.hasSuffix(".segments.json") && !$0.hasPrefix(".") }
            let entries: [CallEntry] = metas.compactMap { name in
                guard let data = fm.contents(atPath: folder.appendingPathComponent(name).path),
                      let meta = CallMeta.parse(data) else { return nil }
                let id = String(name.dropLast(".json".count))
                let files = CallInboxPolicy.Files(folder: folder, id: id)
                // The audio goes 30 days after the transcript ([pruneAudio]); the call stays listed.
                guard fm.fileExists(atPath: files.audio.path) || fm.fileExists(atPath: files.transcript.path) else { return nil }
                return CallEntry(meta: meta, audio: files.audio, state: state(files))
            }
            out += entries.sorted { $0.meta.startedAt > $1.meta.startedAt }
            if out.count >= limit { break }
        }
        return Array(out.prefix(limit))
    }

    private func state(_ files: CallInboxPolicy.Files) -> CallEntry.State {
        let fm = FileManager.default
        if current?.audio == files.audio { return .transcribing }
        if fm.fileExists(atPath: files.transcript.path) { return .done }
        if let why = try? String(contentsOf: files.error, encoding: .utf8) { return .failed(why) }
        return .queued
    }

    // MARK: - Running it

    /// The interpreter that has `mlx_whisper`, `numpy`, `onnxruntime`: `CALLS_PYTHON`.
    static var python: String {
        Config.values["CALLS_PYTHON"].map { ($0 as NSString).expandingTildeInPath } ?? "/usr/bin/python3"
    }

    /// In the app bundle (`build-app.sh` copies it), else in this checkout (`swift run`).
    static var script: URL? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("calls/call_transcribe.py")
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tools/calls/call_transcribe.py").standardizedFileURL
        return [bundled, checkout].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var ffmpeg: String {
        [Config.values["FFMPEG"].map { ($0 as NSString).expandingTildeInPath }, "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "ffmpeg"
    }

    /// The script's arguments from `config.env`: the model, and Victor's voiceprint with the
    /// embedder it was enrolled with (both live outside this public repo).
    static func arguments(audio: URL) -> [String] {
        let files = CallInboxPolicy.Files(audio: audio)
        var args = ["--audio", audio.path, "--meta", files.meta.path, "--ffmpeg", ffmpeg]
        if let m = Config.values["CALLS_WHISPER_MODEL"], !m.isEmpty { args += ["--model", m] }
        if let m = Config.values["CALLS_SPEAKER_MODEL"], let v = Config.values["CALLS_VOICEPRINT"] {
            args += ["--speaker-model", (m as NSString).expandingTildeInPath, "--voiceprint", (v as NSString).expandingTildeInPath]
        }
        return args
    }

    /// Long enough for an hour's call on a busy GPU, never for ever.
    static func timeout(durationSec: Int?) -> TimeInterval {
        max(600, Double(durationSec ?? 600) * 2 + 300)
    }

    private func next() {
        guard current == nil, !queue.isEmpty else { return }
        let audio = queue.removeFirst()
        let files = CallInboxPolicy.Files(audio: audio)
        guard FileManager.default.fileExists(atPath: audio.path),
              !FileManager.default.fileExists(atPath: files.transcript.path) else { return next() }
        guard let script = Self.script else {
            return finished(audio, ok: false, why: "call_transcribe.py not found in the app or the checkout")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
        p.arguments = ["-n", "15", Self.python, script.path] + Self.arguments(audio: audio)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        p.currentDirectoryURL = script.deletingLastPathComponent()
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        stderrTail = ""
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = String(decoding: h.availableData, as: UTF8.self)
            guard !chunk.isEmpty else { return }
            RunLoop.main.perform(inModes: [.common]) {
                guard let self else { return }
                self.stderrTail = String((self.stderrTail + chunk).suffix(2000))
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        p.terminationHandler = { [weak self] proc in
            err.fileHandleForReading.readabilityHandler = nil
            let rest = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            RunLoop.main.perform(inModes: [.common]) {
                guard let self else { return }
                self.stderrTail = String((self.stderrTail + rest).suffix(2000))
                let ok = proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: files.transcript.path)
                self.finished(audio, ok: ok, why: ok ? nil : self.reason(status: proc.terminationStatus))
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        do {
            try p.run()
        } catch {
            return finished(audio, ok: false, why: "could not start \(Self.python): \(error.localizedDescription)")
        }
        current = (audio, p, Date())
        netInfo("📝 transcribing a call (pid \(p.processIdentifier))")
        let meta = FileManager.default.contents(atPath: files.meta.path).flatMap(CallMeta.parse)
        let limit = Self.timeout(durationSec: meta?.durationSec)
        let pid = p.processIdentifier
        let t = Timer(timeInterval: limit, repeats: false) { [weak self] _ in
            // Our own child, by its PID.
            guard let self, let c = self.current, c.process.processIdentifier == pid, c.process.isRunning else { return }
            self.stderrTail += "\ncall_transcribe: timed out after \(Int(limit))s"
            c.process.terminate()
        }
        RunLoop.main.add(t, forMode: .common)
    }

    /// The script's own last `call_transcribe:` line says why; else the exit status.
    private func reason(status: Int32) -> String {
        let lines = stderrTail.split(separator: "\n").map(String.init)
        return lines.last { $0.hasPrefix("call_transcribe:") }.map { String($0.dropFirst("call_transcribe: ".count)) }
            ?? lines.last ?? "exit status \(status)"
    }

    private func finished(_ audio: URL, ok: Bool, why: String?) {
        let files = CallInboxPolicy.Files(audio: audio)
        let took = current.map { Int(Date().timeIntervalSince($0.started)) } ?? 0
        current = nil
        lastDone = (Date(), audio.lastPathComponent, ok)
        if ok {
            netInfo("📝 call transcribed in \(took)s: \(stderrTail.split(separator: "\n").last.map(String.init) ?? "")")
            if let data = FileManager.default.contents(atPath: files.meta.path), let meta = CallMeta.parse(data) {
                onDone?(CallEntry(meta: meta, audio: audio, state: .done))
            }
            pruneAudio()
        } else {
            let text = (why ?? "failed") + "\n\n" + stderrTail
            try? text.write(to: files.error, atomically: true, encoding: .utf8)
            netError("📝 call transcription failed after \(took)s: \(why ?? "?")")
        }
        next()
    }
}
