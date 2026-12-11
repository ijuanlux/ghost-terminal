import AppKit

// Cronómetro de ventana (⌃⌥M): apunta un hito con la hora del RELOJ, nunca
// estimada, en un fichero local por ticket (o por día si no hay ticket).
// Cada hito reescribe la tabla con la hora, lo que lleva la ventana y lo que
// duró el paso anterior, lista para pegar en un cierre o en tus mediciones.
// Todo se queda en la máquina: <Support>/hitos/.

enum Milestones {
    struct Entry { let at: Date; let text: String }

    static var dir: URL { Support.subdir("hitos") }
    private static let lastKey = "ghost.milestoneTicket"

    /// Ticket por defecto: el del nombre de la cara del cubo con el foco, o
    /// el último usado hoy.
    static func defaultTicket(for wc: TerminalWindowController?) -> String {
        if let wc, let slot = Cube.shared.slot(of: wc), let t = Cube.shared.ticket(of: slot) { return t }
        return UserDefaults.standard.string(forKey: lastKey) ?? ""
    }

    static func file(for ticket: String) -> URL {
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        let name = ticket.isEmpty ? day.string(from: Date()) : ticket.replacingOccurrences(of: "/", with: "-")
        return dir.appendingPathComponent("\(name).md")
    }

    /// Pide el hito y lo apunta. La hora se toma al pulsar el atajo, no al
    /// terminar de escribir: lo que cuenta es cuándo pasó.
    static func prompt(from wc: TerminalWindowController?) {
        let now = Date()
        let alert = NSAlert()
        alert.messageText = T("Hito", "Milestone") + " · " + clock(now, seconds: true)
        alert.informativeText = T("Se apunta con la hora del reloj de arriba.", "Logged with the clock time above.")
        let ticket = NSTextField(string: defaultTicket(for: wc))
        ticket.placeholderString = T("ticket (ABC-1234), vacío = por día", "ticket (ABC-1234), empty = per day")
        let text = NSTextField(string: "")
        text.placeholderString = T("qué ha pasado (servicios parados, BD actualizada…)", "what happened (services stopped, DB updated…)")
        let stack = NSStackView(views: [ticket, text])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 360, height: 52)
        for f in [ticket, text] { f.widthAnchor.constraint(equalToConstant: 360).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: T("Apuntar", "Log"))
        alert.addButton(withTitle: T("Cancelar", "Cancel"))
        alert.window.initialFirstResponder = text
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let what = text.stringValue.trimmingCharacters(in: .whitespaces)
        guard !what.isEmpty else { return }
        let key = ticket.stringValue.trimmingCharacters(in: .whitespaces)
        UserDefaults.standard.set(key, forKey: lastKey)
        let entries = add(Entry(at: now, text: what), ticket: key)
        if entries.count > 1 {
            let step = now.timeIntervalSince(entries[entries.count - 2].at)
            let total = now.timeIntervalSince(entries[0].at)
            wc?.ghostSays("\(clock(now)) · " + T("hito \(entries.count)", "milestone \(entries.count)")
                          + " (+\(duration(step)), " + T("total", "total") + " \(duration(total)))")
        } else {
            wc?.ghostSays("\(clock(now)) · " + T("arranca el cronómetro", "clock started"))
        }
    }

    // MARK: - Fichero

    @discardableResult
    static func add(_ e: Entry, ticket: String) -> [Entry] {
        let url = file(for: ticket)
        var list = read(url)
        list.append(e)
        write(list, ticket: ticket, to: url)
        return list
    }

    /// Las entradas van en un bloque de datos al final (epoch|texto) para no
    /// depender de releer la tabla bonita.
    static func read(_ url: URL) -> [Entry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { l -> Entry? in
            guard l.hasPrefix("<!-- hito "), l.hasSuffix(" -->") else { return nil }
            let body = l.dropFirst("<!-- hito ".count).dropLast(" -->".count)
            let parts = body.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let t = Double(parts[0]) else { return nil }
            return Entry(at: Date(timeIntervalSince1970: t), text: String(parts[1]))
        }
    }

    static func table(_ list: [Entry]) -> String {
        var out = T("| Hora | Desde el inicio | Paso anterior | Hito |\n|---|---|---|---|\n",
                    "| Time | Since start | Previous step | Milestone |\n|---|---|---|---|\n")
        for (i, e) in list.enumerated() {
            let since = i == 0 ? "0" : duration(e.at.timeIntervalSince(list[0].at))
            let step = i == 0 ? "" : duration(e.at.timeIntervalSince(list[i - 1].at))
            out += "| \(clock(e.at, seconds: true)) | \(since) | \(step) | \(e.text.replacingOccurrences(of: "|", with: "/")) |\n"
        }
        return out
    }

    private static func write(_ list: [Entry], ticket: String, to url: URL) {
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        var md = "# \(ticket.isEmpty ? T("Hitos", "Milestones") : ticket) · \(day.string(from: list.first?.at ?? Date()))\n\n"
        md += table(list)
        md += "\n"
        for e in list {
            md += "<!-- hito \(e.at.timeIntervalSince1970)|\(e.text.replacingOccurrences(of: "\n", with: " ")) -->\n"
        }
        try? md.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Copia al portapapeles la tabla del ticket de la cara con el foco (o del día).
    static func copyTable(from wc: TerminalWindowController?) {
        let url = file(for: defaultTicket(for: wc))
        let list = read(url)
        guard !list.isEmpty else {
            wc?.ghostSays(T("no hay hitos para \(url.deletingPathExtension().lastPathComponent)",
                            "no milestones for \(url.deletingPathExtension().lastPathComponent)"))
            return
        }
        CiclopeTerminalView.copyToPasteboard(table(list))
        wc?.ghostSays(T("tabla de \(list.count) hitos copiada", "table of \(list.count) milestones copied"))
    }

    static func openFolder() {
        NSWorkspace.shared.open(dir)
    }

    // MARK: - Formato

    static func clock(_ d: Date, seconds: Bool = false) -> String {
        let f = DateFormatter()
        f.dateFormat = seconds ? "HH:mm:ss" : "HH:mm"
        return f.string(from: d)
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" + (s % 60 >= 30 && s < 600 ? " \(s % 60) s" : "") }
        return "\(s / 3600) h \(s % 3600 / 60) min"
    }
}
