import AppKit

// La cadena: conectar la terminal donde preguntas (destino) con otra de la
// que quieres sacar contexto (origen), para preguntarle al Claude de aquí
// aprovechando lo que pasa allí, sin copiar ni pegar y sin que Claude se lea
// la otra conversación entera.
//
// Cómo viaja el contexto:
//  1. El ayudante local (LocalLLM) mantiene un RESUMEN VIVO del origen: al
//     enganchar y cada vez que el origen termina algo, se le pasa lo nuevo y
//     el resumen anterior y devuelve el resumen actualizado (≤25 líneas).
//  2. Ghost lo escribe en links/<id-del-destino>.md.
//  3. Un hook de Claude Code (UserPromptSubmit, ~/.claude/hooks/ghost-link.sh)
//     lo inyecta en la siguiente pregunta que hagas en el destino, SOLO si ha
//     cambiado desde la última vez. Las variables GHOST_SESSION_ID y
//     GHOST_LINK_DIR del shell le dicen qué fichero es el suyo.
// Sin ayudante, el "resumen" son las últimas líneas del origen, sin más.
//
// Además, en cada sync se vuelca el scrollback entero del origen, limpio, a
// links/<id-del-destino>.<slot>.full.txt, y el resumen lleva su ruta en una
// línea: Claude sólo paga tokens por él si lo lee (Read/grep). Con `#ctx`,
// `#ctx N` o `#ctx full` en la pregunta, el hook lo inyecta en línea.
//
// El fantasma tiene dos cadenas (slot 0 = izquierda, 1 = derecha): cada una es
// un GhostLink. Si las dos acaban en el mismo destino, su fichero lleva los
// dos resúmenes uno detrás de otro (el hook sigue leyendo un solo fichero).
final class GhostLink {
    let target: TerminalSession      // donde preguntas
    let source: TerminalSession      // de donde sale el contexto
    let slot: Int                    // qué cadena del fantasma es
    private(set) var digest = ""
    private var updatedAt = Date()
    private(set) var syncing = false
    private var lastText = ""
    private var pending = false
    private var timer: Timer?
    var onSyncChanged: ((Bool) -> Void)?
    /// El resumen ha cambiado y ya está en el fichero (aún no lo ha leído nadie).
    var onDelivered: (() -> Void)?
    /// El hook acaba de inyectar el resumen en la pregunta del destino: AHORA
    /// es cuando el contexto viaja de una terminal a otra.
    var onCarried: (() -> Void)?
    private var watch: Timer?
    private var lastSent: Date?

    static var dir: URL { Support.subdir("links") }
    var fileURL: URL { Self.dir.appendingPathComponent(target.id + ".md") }
    /// Volcado completo y limpio del origen, para leer bajo demanda.
    var fullURL: URL { Self.dir.appendingPathComponent("\(target.id).\(slot).full.txt") }
    private var fullLines = 0
    private var lastSummary = Date.distantPast
    private var throttled = false
    /// El hook escribe aquí el sha de lo que inyecta: su fecha = la última entrega.
    private var sentURL: URL { fileURL.appendingPathExtension("sent") }

    /// Cadenas vivas, para componer el fichero de un destino con todas las suyas.
    private static let live = NSHashTable<GhostLink>.weakObjects()

    init(target: TerminalSession, source: TerminalSession, slot: Int = 1) {
        self.target = target
        self.source = source
        self.slot = slot
        Self.live.add(self)
        // red de seguridad: por si el origen cambia sin pasar por un "terminado"
        timer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in self?.sync() }
        lastSent = sentDate()
        watch = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.checkCarried() }
    }

    deinit { timer?.invalidate(); watch?.invalidate() }

    private func sentDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: sentURL.path))?[.modificationDate] as? Date
    }

    /// ¿Ha vuelto a escribir el hook desde la última vez que miramos?
    private func checkCarried() {
        let d = sentDate()
        defer { lastSent = d }
        guard let d, d != lastSent else { return }
        onCarried?()
    }

    /// Suelta la cadena: su resumen sale del fichero; si era la única de ese
    /// destino, fuera el fichero y el hook deja de inyectar.
    func cut() {
        timer?.invalidate()
        timer = nil
        watch?.invalidate()
        watch = nil
        Self.live.remove(self)
        try? FileManager.default.removeItem(at: fullURL)
        write()
    }

    /// Relee el origen y, si hay algo nuevo, actualiza el resumen.
    func sync() {
        guard timer != nil else { return }
        if syncing { pending = true; return }
        // Como mucho un resumen cada 30 s: con el modelo grande, resumir en
        // cada "terminado" tendría la GPU a tope sin parar.
        let wait = 30 - Date().timeIntervalSince(lastSummary)
        if wait > 0 {
            if !throttled {
                throttled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    self?.throttled = false
                    self?.sync()
                }
            }
            return
        }
        let whole = ShareHelper.text(of: source, lines: Int.max)
        let text = whole.components(separatedBy: "\n").suffix(400).joined(separator: "\n")
        guard !text.isEmpty, text != lastText else { return }
        writeFull(whole)
        let fresh = Self.newPart(of: text, since: lastText)
        lastText = text
        setSyncing(true)
        lastSummary = Date()
        Self.summarize(previous: digest, fresh: fresh, sourceName: source.displayName) { [weak self] out in
            guard let self else { return }
            let old = self.digest
            self.digest = LocalLLM.redact(out ?? ShareHelper.tail(text, lines: 40))
            self.updatedAt = Date()
            self.write()
            self.setSyncing(false)
            if self.digest != old { self.onDelivered?() }
            if self.pending { self.pending = false; self.sync() }
        }
    }

    private func setSyncing(_ on: Bool) {
        syncing = on
        onSyncChanged?(on)
    }

    /// Scrollback entero sin ruido: redactado, sin líneas en blanco repetidas
    /// ni líneas idénticas seguidas (spinners, barras que se redibujan).
    private func writeFull(_ whole: String) {
        var out: [String] = []
        for line in LocalLLM.redact(whole).components(separatedBy: "\n") {
            let blank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if blank, out.last?.isEmpty ?? true { continue }
            if !blank, line == out.last { continue }
            out.append(blank ? "" : line)
        }
        fullLines = out.count
        try? (out.joined(separator: "\n") + "\n").write(to: fullURL, atomically: true, encoding: .utf8)
    }

    /// Reescribe el fichero del destino con los resúmenes de todas sus cadenas.
    private func write() {
        let mine = Self.live.allObjects
            .filter { $0.target === target && !$0.digest.isEmpty }
            .sorted { $0.slot < $1.slot }
        guard !mine.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: fileURL.appendingPathExtension("sent"))
            return
        }
        let body = mine.map { $0.section }.joined(separator: "\n\n")
        try? (body + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
    }

    private var section: String {
        let cwd = source.currentDirectory.map { " · " + $0 } ?? ""
        // Claude Code titula la pestaña con la primera pregunta: dos sesiones
        // pueden llamarse igual. El trozo de id las distingue.
        let who = source.displayName + " [" + source.id.prefix(4) + "]"
        let head = String(format: L.t("link.fileHeader"), who + cwd,
                          DateFormatter.localizedString(from: updatedAt, dateStyle: .none, timeStyle: .short))
        var s = head + "\n\n" + digest
        if fullLines > 0 {
            s += "\n\n" + String(format: L.t("link.fullPointer"), fullLines, fullURL.path)
        }
        return s
    }

    /// Lo que ha aparecido desde la última lectura (si no se encuentra el
    /// empalme, las últimas líneas: mejor de más que de menos).
    private static func newPart(of text: String, since old: String) -> String {
        guard !old.isEmpty else { return String(text.suffix(6000)) }
        let tailOld = String(old.suffix(400))
        if let r = text.range(of: tailOld, options: .backwards) {
            let rest = String(text[r.upperBound...])
            if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(rest.suffix(6000)) }
        }
        return String(text.suffix(4000))
    }

    /// Celdas saltadas por la TUI que llegan como NUL, U+0100 ("Ā") o NBSP: espacios.
    private static func despace(_ s: String) -> String {
        s.replacingOccurrences(of: "[\\u0000\\u00A0\\u0100]", with: " ", options: .regularExpression)
    }

    /// Más de un 2 % de "Ā": es texto de terminal crudo, no un resumen.
    private static func isGarbage(_ out: String) -> Bool {
        let n = out.unicodeScalars.count
        let bad = out.unicodeScalars.filter { $0.value == 0x100 }.count
        return n > 0 && bad * 50 > n
    }

    /// ¿Copia la respuesta un trozo de 200+ caracteres de la entrada? Se miran
    /// ventanas de 200 cada 100 caracteres de la respuesta.
    private static func echoes(_ out: String, _ fresh: String) -> Bool {
        let o = Array(despace(out)), src = despace(fresh)
        guard o.count >= 200 else { return false }
        var i = 0
        while i + 200 <= o.count {
            if src.contains(String(o[i..<i + 200])) { return true }
            i += 100
        }
        return false
    }

    private static func summarize(previous: String, fresh: String, sourceName: String,
                                  completion: @escaping (String?) -> Void) {
        let system = """
        You keep a LIVE BRIEFING about another terminal (usually another coding-assistant \
        conversation) so a second assistant can answer questions about it. Update the \
        previous briefing with the new output. Keep the SUBSTANCE: what is being worked on, \
        what was found, concluded, answered or decided (with its reasons and key points), \
        the current state, and what is still open. Copy VERBATIM any error, command, path, \
        hostname, ID or version that appears. Drop spinners, timings, progress bars, \
        repetition and whatever the new output makes obsolete. Never invent: no \
        suggestions, no next steps, no fields with nothing in them. Short bullets, at most \
        25 lines, no preamble. Write it in the SAME language as the terminal prose \
        (Spanish terminal, Spanish briefing).
        """
        var user = "Terminal: \(sourceName)\n\n"
        if !previous.isEmpty { user += "PREVIOUS BRIEFING:\n\(previous)\n\n" }
        user += "NEW OUTPUT:\n" + LocalLLM.redact(Self.despace(fresh))
        // ttl 300: a los 5 min sin cadenas activas, LM Studio suelta el modelo.
        LocalLLM.shared.ask(system: system, user: user, maxTokens: 700, timeout: 90,
                            model: Prefs.linkModel, ttl: 300) { out in
            // Un modelo pequeño a veces devuelve la entrada tal cual en vez de
            // resumirla: eso no es un resumen, mejor el tail.
            guard let out, out.count > 20,
                  !out.contains("NEW OUTPUT:"), !out.contains("PREVIOUS BRIEFING:"),
                  !Self.isGarbage(out), !Self.echoes(out, fresh) else {
                completion(nil); return
            }
            completion(out)
        }
    }
}
