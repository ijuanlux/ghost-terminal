import AppKit
import SwiftTerm

// Lo nuevo de la vista del terminal: bloques de comando (etiquetas ✓/✗ con la
// duración junto al prompt, saltar entre comandos, copiar la salida de uno) y
// los enlaces inteligentes de ⌘clic (tickets, ARNs, PRs, rutas).

// MARK: - Geometría de celdas

extension CiclopeTerminalView {
    /// Tamaño de celda con la misma cuenta que SwiftTerm (computeFontDimensions).
    var cellSize: NSSize {
        let f = font as CTFont
        let h = ceil(CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f))
        let w = font.advancement(forGlyph: font.glyph(withName: "W")).width
        return NSSize(width: max(1, w), height: max(1, h))
    }

    /// Fila visible (0 = arriba) y columna bajo un punto de la vista.
    func grid(at p: NSPoint) -> (col: Int, row: Int) {
        let c = cellSize
        let t = getTerminal()
        let col = min(max(0, Int(p.x / c.width)), t.cols - 1)
        let row = min(max(0, Int((bounds.height - p.y) / c.height)), t.rows - 1)
        return (col, row)
    }

    func visibleLine(_ row: Int) -> String {
        getTerminal().getLine(row: row)?.translateToString(trimRight: true) ?? ""
    }
}

// MARK: - Bloques de comando

extension CiclopeTerminalView {
    func blocksChanged() { blockGutter.needsDisplay = true }

    /// ¿Sigue el prompt de ese bloque donde se apuntó? (Ctrl+L, clear o el
    /// scrollback lleno lo mueven.) Solo se puede comprobar si está a la vista.
    func blockIsAt(_ b: CommandBlock, visibleRow r: Int) -> Bool {
        guard !b.rowText.isEmpty else { return true }
        let prefix = b.rowText.trimmingCharacters(in: .whitespaces)
        return visibleLine(r).trimmingCharacters(in: .whitespaces).hasPrefix(prefix)
    }

    /// ⌘↑ / ⌘↓: salta al prompt del comando anterior / siguiente.
    func jumpBlock(_ dir: Int) {
        guard let s = session else { return }
        let t = getTerminal()
        guard !t.isCurrentBufferAlternate else { NSSound.beep(); return }
        let top = t.getTopVisibleRow()
        let rows = s.blocks.compactMap(\.row)
        // yDisp máximo (abajo del todo): scrollPosition = yDisp / máximo
        let pos = scrollPosition
        let maxTop = canScroll && pos > 0.001 ? Int((Double(top) / pos).rounded()) : top
        if dir < 0 {
            // anteriores al de arriba del todo; si el que aterriza no coincide
            // (el scrollback se ha desplazado) se prueba con el siguiente
            for row in rows.reversed() where row < top {
                scrollTo(row: max(0, row))
                if let b = s.blocks.last(where: { $0.row == row }), blockIsAt(b, visibleRow: 0) {
                    blocksChanged(); return
                }
            }
            scrollTo(row: max(0, top))
            NSSound.beep()
        } else {
            if let row = rows.first(where: { $0 > top }), row < maxTop {
                scrollTo(row: row)
            } else {
                scroll(toPosition: 1)
            }
            blocksChanged()
        }
    }

    /// Bloque al que pertenece una fila visible: el último cuyo prompt queda
    /// en esa fila o por encima.
    func block(atVisibleRow r: Int) -> CommandBlock? {
        session?.block(atRow: getTerminal().getTopVisibleRow() + r)
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func addBlockItems(to menu: NSMenu, event: NSEvent) {
        let r = grid(at: convert(event.locationInWindow, from: nil)).row
        if let b = block(atVisibleRow: r), b.exit != nil {
            menu.addItem(ClosureMenuItem(title: T("Copiar salida de «\(Ghost.shorten(b.cmd, 28))»",
                                                  "Copy output of “\(Ghost.shorten(b.cmd, 28))”")) {
                Self.copyToPasteboard(b.outputText)
            })
        }
        if let last = session?.lastFinishedBlock {
            menu.addItem(ClosureMenuItem(title: T("Copiar salida del último comando", "Copy last command output")) {
                Self.copyToPasteboard(last.outputText)
            })
        }
        menu.addItem(ClosureMenuItem(title: T("Bloques de comando…", "Command blocks…")) { [weak self] in
            if let s = self?.session { BlocksWindow.show(for: s) }
        })
        if let s = session, ClaudeTracker.shared.info(for: s) != nil {
            menu.addItem(ClosureMenuItem(title: T("Cambios de Claude…", "Claude's changes…")) { [weak self] in
                if let s = self?.session { ChangesWindow.show(for: s) }
            })
        }
        let rec = session.map { CastRecorder.isRecording($0) } ?? false
        menu.addItem(ClosureMenuItem(title: rec ? T("Parar grabación", "Stop recording")
                                                : T("Grabar esta terminal", "Record this terminal")) { [weak self] in
            if let s = self?.session { CastRecorder.toggle(s) }
        })
    }
}

/// Etiquetas de bloque a la derecha del prompt de cada comando: ✓ verde o ✗
/// rojo con la duración. Solo para los que fallaron o duraron 2 s o más: en
/// cada ls sería ruido. No intercepta el ratón.
final class BlockGutterView: NSView {
    weak var term: CiclopeTerminalView?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let term, let s = term.session else { return }
        let t = term.getTerminal()
        guard !t.isCurrentBufferAlternate else { return }
        let top = t.getTopVisibleRow()
        let cell = term.cellSize
        let font = NSFont.monospacedSystemFont(ofSize: max(9, term.font.pointSize - 3), weight: .semibold)
        for b in s.blocks {
            guard let row = b.row, row >= top, row < top + t.rows else { continue }
            let running = b.exit == nil
            let failed = (b.exit ?? 0) != 0
            guard failed || running && Date().timeIntervalSince(b.started) >= 2 || b.duration >= 2 else { continue }
            let vis = row - top
            guard term.blockIsAt(b, visibleRow: vis) else { continue }
            let dur = running ? Date().timeIntervalSince(b.started) : b.duration
            let text: String
            let color: NSColor
            if running { text = "… " + Self.format(dur); color = Theme.workingLED }
            else if failed { text = "✗ \(b.exit!) · " + Self.format(dur); color = Theme.errorLED }
            else { text = "✓ " + Self.format(dur); color = Theme.doneLED }
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let size = (text as NSString).size(withAttributes: attrs)
            let rect = NSRect(x: bounds.width - size.width - 34,
                              y: CGFloat(vis) * cell.height + (cell.height - size.height) / 2 - 0.5,
                              width: size.width + 10, height: size.height + 1)
            let bg = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            Theme.bg.withAlphaComponent(0.85).setFill(); bg.fill()
            color.withAlphaComponent(0.55).setStroke(); bg.lineWidth = 1; bg.stroke()
            (text as NSString).draw(at: NSPoint(x: rect.minX + 5, y: rect.minY + 0.5), withAttributes: attrs)
        }
    }

    static func format(_ t: TimeInterval) -> String {
        if t < 10 {
            let v = String(format: "%.1f s", t)
            return L.isEN ? v : v.replacingOccurrences(of: ".", with: ",")
        }
        if t < 60 { return "\(Int(t)) s" }
        if t < 3600 { return "\(Int(t) / 60) min \(Int(t) % 60) s" }
        return "\(Int(t) / 3600) h \(Int(t) % 3600 / 60) min"
    }
}

// MARK: - Enlaces inteligentes (⌘clic)

enum SmartLink {
    private static func rx(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: o)
    }
    private static let web = rx("[a-z][a-z0-9+.-]*://[^\\s\"'<>]+", [.caseInsensitive])
    private static let arn = rx("arn:aws[a-z-]*:[A-Za-z0-9-]+:[a-z0-9-]*:[0-9]*:[^\\s\"'<>,;)\\]]+")
    private static let cve = rx("\\bCVE-\\d{4}-\\d{4,}\\b")
    private static let repoPR = rx("\\b([A-Za-z0-9][\\w.-]*/[\\w.-]+)#(\\d+)\\b")
    private static let barePR = rx("(?<![\\w/])#(\\d{1,6})\\b")
    private static let ticket = rx("\\b([A-Z][A-Z0-9]{1,9})-(\\d+)\\b")
    /// Prefijos con forma de ticket que no lo son.
    private static let notTickets: Set<String> = ["UTF", "ISO", "SHA", "AES", "RFC", "TLS", "SSL", "HTTP",
                                                  "CVE", "GMT", "UTC", "MD5", "X509", "SHA256", "PKCS"]

    /// Busca algo enlazable que cubra la columna `col` de `line`.
    static func url(in line: String, col: Int, cwd: String?) -> URL? {
        let ns = line as NSString
        let full = NSRange(location: 0, length: ns.length)
        // las URLs de verdad las abre SwiftTerm: que no las trocee un patrón nuestro
        if web.matches(in: line, range: full).contains(where: { NSLocationInRange(col, $0.range) }) { return nil }
        func hit(_ r: NSRegularExpression) -> NSTextCheckingResult? {
            r.matches(in: line, range: full).first { NSLocationInRange(col, $0.range) || $0.range.location + $0.range.length == col }
        }
        if let m = hit(arn) {
            let a = ns.substring(with: m.range)
            let enc = a.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? a
            return URL(string: "https://console.aws.amazon.com/go/view?arn=\(enc)")
        }
        if let m = hit(cve) {
            return URL(string: "https://nvd.nist.gov/vuln/detail/\(ns.substring(with: m.range))")
        }
        if let m = hit(repoPR) {
            return URL(string: "https://github.com/\(ns.substring(with: m.range(at: 1)))/pull/\(ns.substring(with: m.range(at: 2)))")
        }
        if let m = hit(barePR), let repo = githubRepo(cwd) {
            return URL(string: "https://github.com/\(repo)/pull/\(ns.substring(with: m.range(at: 1)))")
        }
        if let m = hit(ticket), !notTickets.contains(ns.substring(with: m.range(at: 1))),
           let tpl = UserDefaults.standard.string(forKey: "ghost.ticketURL"), tpl.contains("{key}") {
            return URL(string: tpl.replacingOccurrences(of: "{key}", with: ns.substring(with: m.range)))
        }
        if let path = existingPath(in: line, col: col, cwd: cwd) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// owner/repo del remoto origin de GitHub de esa carpeta.
    static func githubRepo(_ cwd: String?) -> String? {
        guard let cwd else { return nil }
        var dir = URL(fileURLWithPath: cwd)
        for _ in 0..<12 {
            let cfg = dir.appendingPathComponent(".git/config")
            if let text = try? String(contentsOf: cfg, encoding: .utf8) {
                let r = rx("github\\.com[:/]([\\w.-]+/[\\w.-]+?)(\\.git)?\\s*$", [.anchorsMatchLines])
                let ns = text as NSString
                guard let m = r.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
                return ns.substring(with: m.range(at: 1))
            }
            let up = dir.deletingLastPathComponent()
            if up.path == dir.path { break }
            dir = up
        }
        return nil
    }

    /// Una ruta que existe (relativa a la carpeta de la terminal o absoluta),
    /// con un `:línea` opcional detrás que se ignora.
    private static func existingPath(in line: String, col: Int, cwd: String?) -> String? {
        let chars = Array(line)
        guard col < chars.count, !chars[col].isWhitespace else { return nil }
        var a = col, b = col
        let stop: (Character) -> Bool = { $0.isWhitespace || "\"'`()[]{}<>,;|".contains($0) }
        while a > 0, !stop(chars[a - 1]) { a -= 1 }
        while b < chars.count - 1, !stop(chars[b + 1]) { b += 1 }
        var token = String(chars[a...b])
        if let r = token.range(of: ":[0-9]+(:[0-9]+)?:?$", options: .regularExpression) { token.removeSubrange(r) }
        token = token.trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
        guard token.count > 1 else { return nil }
        let expanded = (token as NSString).expandingTildeInPath
        let candidate = expanded.hasPrefix("/") ? expanded : ((cwd ?? NSHomeDirectory()) as NSString).appendingPathComponent(expanded)
        return FileManager.default.fileExists(atPath: candidate) ? candidate : nil
    }

    /// ⌘clic en una terminal: abre lo enlazable que haya debajo. true = era nuestro.
    static func handle(_ event: NSEvent, in term: CiclopeTerminalView) -> Bool {
        let p = term.convert(event.locationInWindow, from: nil)
        guard term.bounds.contains(p), p.x < term.bounds.width - 14 else { return false }
        let g = term.grid(at: p)
        let line = term.visibleLine(g.row)
        guard let url = url(in: line, col: g.col, cwd: term.session?.currentDirectory) else { return false }
        if url.isFileURL, event.modifierFlags.contains(.option) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
        return true
    }
}
