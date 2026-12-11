import AppKit

// Pasar a Claude lo de otra terminal. El caso: el build o el deploy corre en
// una pestaña y Claude, en otra, no lo ve. Antes era seleccionar, copiar y
// pegar a mano (y rezar para que no se partiera). Ahora: botón derecho en la
// terminal de Claude → "Pasar a Claude lo de otra terminal" → eliges cuál.
//
// Con el ayudante local, lo que llega es un resumen que conserva literales
// los errores, rutas, IDs y códigos de salida (menos tokens para Claude, y
// sin barras de progreso). Sin ayudante, las últimas líneas tal cual. En los
// dos casos se tapan antes los secretos evidentes, porque el prompt de Claude
// ya no es local. Se pega como pegado (bracketed paste): llega entero, no se
// envía solo, y lo revisas antes de darle a Enter.

enum ShareHelper {
    /// Texto de la pantalla + scrollback de una sesión, sin colas vacías.
    static func text(of s: TerminalSession, lines: Int = 250) -> String {
        let term = s.view.getTerminal()
        let raw = String(data: term.getBufferAsData(kind: .active), encoding: .utf8) ?? ""
        // Las celdas que la TUI salta con movimientos de cursor salen como NUL
        // o U+0100 ("Ā"): son espacios.
        var rows = raw.components(separatedBy: "\n").map {
            $0.replacingOccurrences(of: "[\\u0000\\u00A0\\u0100]", with: " ", options: .regularExpression)
              .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        while rows.last?.isEmpty == true { rows.removeLast() }
        return rows.suffix(lines).joined(separator: "\n")
    }

    /// Últimas líneas con contenido, para cuando no hay ayudante.
    static func tail(_ text: String, lines: Int = 60) -> String {
        text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(lines).joined(separator: "\n")
    }

    static func summarize(_ text: String, completion: @escaping (String?) -> Void) {
        let system = """
        You compress terminal output so another coding assistant can act on it. \
        Keep VERBATIM: error messages, failing commands, file paths, hostnames, IDs, versions, \
        exit codes and the final result. Drop progress bars, spinners, repeated lines and banners. \
        Plain text, at most 20 lines, no preamble, no markdown headings. \
        Write any connecting words in the same language as the output.
        """
        let input = LocalLLM.redact(String(text.suffix(7000)))
        LocalLLM.shared.ask(system: system, user: input, maxTokens: 600, timeout: 40) { out in
            guard let out, out.count > 20 else { completion(nil); return }
            completion(out)
        }
    }
}

extension ShareHelper {
    /// Lo que escupió un comando en su panel: lo que va tras la línea donde se
    /// tecleó, sin el prompt final.
    static func output(of s: TerminalSession, marker: String) -> String {
        let text = text(of: s, lines: 1500)
        var rows = text.components(separatedBy: "\n")
        let key = "\u{27E6}ghost" + marker + "\u{27E7}"
        if let i = rows.lastIndex(where: { $0.contains(key) }) { rows = Array(rows[(i + 1)...]) }
        if rows.count > 1 { rows.removeLast() }   // el prompt que vuelve al acabar
        return rows.joined(separator: "\n")
    }

    static func summarizeOutput(_ out: String, command: String, exit: Int,
                                completion: @escaping (String?) -> Void) {
        let system = """
        You summarise the output of a shell command for a coding assistant that asked \
        the user to run it. Keep VERBATIM: errors and warnings, the final result line(s), \
        counts and totals (e.g. "Plan: 2 to add, 0 to change, 1 to destroy"), resource \
        names, paths, IDs and versions. Drop progress, spinners, repeated and routine lines. \
        Keep the output's own wording and tense ("will be destroyed" is NOT "destroyed"). \
        Never invent or advise. At most 20 lines, plain text, no preamble.
        """
        let user = "Command: \(command)\nExit code: \(exit)\n\nOUTPUT:\n"
            + LocalLLM.redact(String(out.suffix(12000)))
        LocalLLM.shared.ask(system: system, user: user, maxTokens: 600, timeout: 60) { r in
            guard let r, r.count > 10 else { completion(nil); return }
            completion(r)
        }
    }
}

/// NSMenuItem con cierre, para menús construidos al vuelo.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}
