import Foundation

// Lo que Ghost sabe del Claude Code que corre en cada terminal, sacado de sus
// propios ficheros y sin tocar hooks ni configuración:
//
// - Claude Code deja `~/.claude/sessions/<pid>.json` por proceso vivo, con su
//   sessionId, cwd y nombre. El pid se encuentra entre los descendientes del
//   shell de la terminal.
// - El transcript está en `~/.claude/projects/<carpeta>/<sessionId>.jsonl`.
//   Del último mensaje del asistente sale el contexto usado (input + caché) y
//   el modelo; de los tool_use, los ficheros que ha tocado (Edit/Write...) y
//   los comandos que ha lanzado (Bash), que mira el semáforo de producción.
//
// Se lee de forma incremental (desplazamiento guardado) y solo para las
// terminales donde corre claude, cada pocos segundos.

struct ClaudeInfo {
    var pid: Int32 = 0
    var sessionId = ""
    var name = ""
    var cwd = ""
    var transcript: URL?
    var model = ""
    /// Tokens de contexto del último turno (input + caché leída + caché creada).
    var contextTokens = 0
    /// Ficheros que ha editado o escrito, en orden de primera vez.
    var touchedFiles: [String] = []
    /// Últimos comandos de Bash con su hora (para el semáforo de producción).
    var recentCommands: [(at: Date, cmd: String)] = []

    /// Ventana de contexto: la de los ajustes si se ha fijado; si no, 200k
    /// para Haiku y 1M para el resto.
    var contextWindow: Int {
        if Prefs.contextWindow > 0 { return Prefs.contextWindow }
        return model.lowercased().contains("haiku") ? 200_000 : 1_000_000
    }

    var contextFraction: Double {
        guard contextTokens > 0 else { return 0 }
        return min(1, Double(contextTokens) / Double(contextWindow))
    }

    /// "143k/1M · opus-5-5"
    var contextLabel: String {
        guard contextTokens > 0 else { return "" }
        let short = model.replacingOccurrences(of: "claude-", with: "")
        return "\(Self.k(contextTokens))/\(Self.k(contextWindow))" + (short.isEmpty ? "" : " · \(short)")
    }

    static func k(_ n: Int) -> String {
        if n >= 1_000_000 { return n % 1_000_000 == 0 ? "\(n / 1_000_000)M" : String(format: "%.1fM", Double(n) / 1e6) }
        if n >= 1000 { return "\(n / 1000)k" }
        return "\(n)"
    }
}

final class ClaudeTracker {
    static let shared = ClaudeTracker()
    static let changed = Notification.Name("GhostClaudeInfoChanged")

    private(set) var info: [String: ClaudeInfo] = [:]       // por id de sesión de Ghost
    private var offsets: [String: UInt64] = [:]             // por ruta de transcript
    private var partial: [String: Data] = [:]               // línea a medias al final
    private var timer: Timer?
    private let home = FileManager.default.homeDirectoryForCurrentUser

    /// Avisos de "pasaste del umbral" ya dados, para no repetirlos.
    private var warned: [String: Int] = [:]
    var onThreshold: ((TerminalSession, ClaudeInfo, Int) -> Void)?

    func start(sessions: @escaping () -> [TerminalSession]) {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            self?.poll(sessions())
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.poll(sessions()) }
    }

    func info(for s: TerminalSession) -> ClaudeInfo? { info[s.id] }

    private func poll(_ sessions: [TerminalSession]) {
        var seen = Set<String>()
        var changed = false
        for s in sessions where s.isClaude {
            seen.insert(s.id)
            guard let shell = s.shellPid, shell > 0 else { continue }
            var ci = info[s.id] ?? ClaudeInfo()
            let before = (ci.sessionId, ci.contextTokens, ci.touchedFiles.count, ci.name, ci.model)
            guard let (pid, meta) = findClaude(under: shell) else { continue }
            let sid = meta["sessionId"] as? String ?? ""
            if sid != ci.sessionId {
                // /clear o --resume: sesión nueva de Claude en la misma terminal
                ci = ClaudeInfo()
                ci.sessionId = sid
                warned[s.id] = nil
            }
            ci.pid = pid
            ci.name = meta["name"] as? String ?? ""
            ci.cwd = meta["cwd"] as? String ?? ""
            if ci.transcript == nil { ci.transcript = transcriptURL(sid) }
            if let url = ci.transcript { read(url, into: &ci) }
            info[s.id] = ci
            if before != (ci.sessionId, ci.contextTokens, ci.touchedFiles.count, ci.name, ci.model) {
                changed = true
                checkThreshold(s, ci)
            }
        }
        for id in info.keys where !seen.contains(id) {
            info[id] = nil
            changed = true
        }
        if changed { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }

    private func checkThreshold(_ s: TerminalSession, _ ci: ClaudeInfo) {
        let pct = Int(ci.contextFraction * 100)
        // avisos al 70 % y al 85 %: antes del compact automático
        for level in [85, 70] where pct >= level {
            if (warned[s.id] ?? 0) < level {
                warned[s.id] = level
                onThreshold?(s, ci, level)
            }
            return
        }
    }

    /// Para el autotest: el Claude vivo con el sessions/<pid>.json más reciente.
    func debugLatest() -> (Int32, ClaudeInfo)? {
        let dir = home.appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let jsons = files.filter { $0.pathExtension == "json" }.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
            ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for f in jsons {
            guard let pid = Int32(f.deletingPathExtension().lastPathComponent), kill(pid, 0) == 0,
                  let d = try? Data(contentsOf: f),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let sid = j["sessionId"] as? String, let url = transcriptURL(sid) else { continue }
            var ci = ClaudeInfo()
            ci.sessionId = sid
            ci.name = j["name"] as? String ?? ""
            read(url, into: &ci)
            return (pid, ci)
        }
        return nil
    }

    // MARK: - Encontrar el proceso y su transcript

    private func findClaude(under shell: Int32) -> (Int32, [String: Any])? {
        let dir = home.appendingPathComponent(".claude/sessions")
        // el más cercano al shell primero: un claude dentro de otro claude
        // (subagentes, `claude -p` de una herramienta) no es el de la pestaña
        for pid in TerminalSession.descendantsBreadthFirst(of: shell) {
            let f = dir.appendingPathComponent("\(pid).json")
            guard let d = try? Data(contentsOf: f),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  j["sessionId"] is String else { continue }
            return (pid, j)
        }
        return nil
    }

    private func transcriptURL(_ sid: String) -> URL? {
        guard !sid.isEmpty else { return nil }
        let projects = home.appendingPathComponent(".claude/projects")
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)
        else { return nil }
        for d in dirs {
            let f = d.appendingPathComponent("\(sid).jsonl")
            if FileManager.default.fileExists(atPath: f.path) { return f }
        }
        return nil
    }

    // MARK: - Lectura incremental del transcript

    private static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    private func read(_ url: URL, into ci: inout ClaudeInfo) {
        let key = url.path
        guard let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        var start = offsets[key] ?? 0
        if size < start { start = 0; partial[key] = nil }          // reescrito
        // la primera vez, como mucho los últimos 4 MB: de un transcript de
        // horas lo que importa es el final (el contexto) y lo editado reciente
        if offsets[key] == nil, size > 4_000_000 { start = size - 4_000_000 }
        guard size > start else { return }
        try? fh.seek(toOffset: start)
        guard var data = try? fh.readToEnd() else { return }
        offsets[key] = start + UInt64(data.count)
        if let p = partial[key] { data = p + data }
        // la última línea puede estar a medio escribir
        if let nl = data.lastIndex(of: 0x0A) {
            partial[key] = data.count > nl + 1 ? Data(data[(nl + 1)...]) : nil
            data = Data(data[..<nl])
        } else {
            partial[key] = data
            return
        }
        for line in data.split(separator: 0x0A) {
            guard let j = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  j["type"] as? String == "assistant",
                  (j["isSidechain"] as? Bool) != true,
                  let m = j["message"] as? [String: Any] else { continue }
            if let model = m["model"] as? String, !model.hasPrefix("<") { ci.model = model }
            if let u = m["usage"] as? [String: Any] {
                let total = (u["input_tokens"] as? Int ?? 0)
                    + (u["cache_read_input_tokens"] as? Int ?? 0)
                    + (u["cache_creation_input_tokens"] as? Int ?? 0)
                if total > 0 { ci.contextTokens = total }
            }
            for c in m["content"] as? [[String: Any]] ?? [] where c["type"] as? String == "tool_use" {
                let name = c["name"] as? String ?? ""
                let input = c["input"] as? [String: Any] ?? [:]
                if Self.editTools.contains(name),
                   let path = (input["file_path"] ?? input["notebook_path"]) as? String,
                   !ci.touchedFiles.contains(path) {
                    ci.touchedFiles.append(path)
                }
                if name == "Bash", let cmd = input["command"] as? String {
                    let at = (j["timestamp"] as? String).flatMap(Self.iso.date(from:)) ?? Date()
                    ci.recentCommands.append((at, cmd))
                    if ci.recentCommands.count > 20 { ci.recentCommands.removeFirst() }
                }
            }
        }
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
