import AppKit
import SwiftTerm

// ⌘⇧F: búsqueda en el scrollback de TODAS las terminales, vivas y
// archivadas (los .log de cada sesión, sin colores). Clic en un resultado =
// ir a esa terminal y resaltar la coincidencia; si estaba archivada, se
// restaura primero.

final class GlobalSearchWindow: InfoPanel, NSSearchFieldDelegate {
    static let shared = GlobalSearchWindow()

    private let field = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private var generation = 0
    private var hits: [Hit] = []

    private struct Source { let id: String; let name: String; let archived: Bool; let url: URL }
    private struct Hit { let source: Source; let line: String; let lineNo: Int }

    private init() {
        super.init(title: T("Buscar en todas las terminales", "Search all terminals"),
                   size: NSSize(width: 760, height: 520))
        field.placeholderString = T("texto o /regex/", "text or /regex/")
        field.delegate = self
        field.sendsSearchStringImmediately = false
        field.target = self
        field.action = #selector(search)
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 360).isActive = true
        header.addArrangedSubview(field)
        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = Theme.dimFg
        header.addArrangedSubview(status)
    }

    required init?(coder: NSCoder) { fatalError() }

    func open() {
        present()
        window?.makeFirstResponder(field)
        field.selectText(nil)
    }

    func debugQuery(_ q: String) { field.stringValue = q; search() }

    func controlTextDidChange(_ obj: Notification) {
        // en vivo a partir de 3 letras, con un respiro para no buscar a cada tecla
        let g = generation + 1
        generation = g
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.generation == g else { return }
            self.search()
        }
    }

    private var sources: [Source] {
        var out: [Source] = []
        let dir = TerminalSession.sessionsDir
        let live = (NSApp.delegate as? AppDelegate)?.allSessions ?? []
        for s in live {
            out.append(Source(id: s.id, name: s.displayName, archived: false,
                              url: dir.appendingPathComponent("\(s.id).log")))
        }
        for e in SessionArchive.entries {
            guard let id = e["id"] as? String else { continue }
            let name = (e["name"] as? String) ?? ((e["cwd"] as? String).map { ($0 as NSString).lastPathComponent } ?? id)
            out.append(Source(id: id, name: name, archived: true, url: dir.appendingPathComponent("\(id).log")))
        }
        return out
    }

    @objc private func search() {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces)
        generation += 1
        let g = generation
        guard q.count >= 3 || (q.count >= 1 && field.stringValue.hasSuffix(" ")) else {
            hits = []; status.stringValue = ""; setText(NSAttributedString()); return
        }
        var regex: NSRegularExpression?
        if q.count > 2, q.hasPrefix("/"), q.hasSuffix("/") {
            regex = try? NSRegularExpression(pattern: String(q.dropFirst().dropLast()), options: [.caseInsensitive])
        }
        let srcs = sources
        status.stringValue = T("buscando…", "searching…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found: [Hit] = []
            for src in srcs {
                guard let data = try? Data(contentsOf: src.url) else { continue }
                let text = TerminalSession.stripANSI(String(decoding: data, as: UTF8.self))
                var n = 0
                var perSource = 0
                for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
                    n += 1
                    let line = String(raw)
                    let ok: Bool
                    if let regex { ok = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil }
                    else { ok = line.localizedCaseInsensitiveContains(q) }
                    guard ok else { continue }
                    found.append(Hit(source: src, line: line.trimmingCharacters(in: .whitespaces), lineNo: n))
                    perSource += 1
                    if perSource >= 200 { break }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.generation == g else { return }
                self.hits = found
                self.render(query: q, regex: regex)
            }
        }
    }

    private func render(query: String, regex: NSRegularExpression?) {
        let out = NSMutableAttributedString()
        let bySource = Dictionary(grouping: hits.enumerated(), by: { $0.element.source.id })
        let order = hits.map(\.source.id).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        for id in order {
            guard let group = bySource[id], let src = group.first?.element.source else { continue }
            out.append(line("\(src.archived ? "❄ " : "● ")\(src.name)", color: src.archived ? Theme.busyLED : Theme.accent, bold: true))
            out.append(line("  \(group.count)\n", color: Theme.dimFg))
            // lo más reciente arriba: es lo que sueles buscar
            for (i, h) in group.reversed().prefix(40) {
                let text = NSMutableAttributedString(attributedString:
                    line("  " + Ghost.shorten(h.line, 110), color: Theme.fg, link: Self.link("go", "\(i)")))
                highlight(text, query: query, regex: regex)
                out.append(text)
                out.append(line("\n"))
            }
            if group.count > 40 { out.append(line(T("  … y \(group.count - 40) más\n", "  … and \(group.count - 40) more\n"), color: Theme.dimFg)) }
            out.append(line("\n"))
        }
        status.stringValue = hits.isEmpty ? T("nada", "nothing")
            : T("\(hits.count) en \(order.count) terminales", "\(hits.count) in \(order.count) terminals")
        setText(out, keepScroll: false)
    }

    private func highlight(_ s: NSMutableAttributedString, query: String, regex: NSRegularExpression?) {
        let str = s.string
        let full = NSRange(location: 0, length: (str as NSString).length)
        let ranges: [NSRange]
        if let regex { ranges = regex.matches(in: str, range: full).map(\.range) }
        else {
            var r: [NSRange] = []
            var search = full
            while true {
                let f = (str as NSString).range(of: query, options: .caseInsensitive, range: search)
                if f.location == NSNotFound { break }
                r.append(f)
                search = NSRange(location: f.location + f.length, length: full.length - f.location - f.length)
            }
            ranges = r
        }
        for r in ranges {
            s.addAttributes([.backgroundColor: Theme.workingLED.withAlphaComponent(0.35), .font: monoBold], range: r)
        }
    }

    override func handle(action: String, arg: String) {
        guard action == "go", let i = Int(arg), hits.indices.contains(i) else { return }
        let h = hits[i]
        let app = NSApp.delegate as? AppDelegate
        let needle = Ghost.shorten(h.line, 60).replacingOccurrences(of: "…", with: "")
        if let s = app?.allSessions.first(where: { $0.id == h.source.id }), let wc = controller(of: s) {
            wc.reveal(s)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                _ = s.view.findPrevious(needle, options: SearchOptions(caseSensitive: true))
            }
        } else if h.source.archived {
            let wc = (NSApp.keyWindow?.windowController as? TerminalWindowController)
                ?? (NSApp.mainWindow?.windowController as? TerminalWindowController)
                ?? app?.controllers.first
            wc?.restoreArchived(h.source.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if let s = app?.allSessions.first(where: { $0.id == h.source.id }) {
                    _ = s.view.findPrevious(needle, options: SearchOptions(caseSensitive: true))
                }
            }
        }
    }
}
