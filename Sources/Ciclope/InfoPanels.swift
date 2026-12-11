import AppKit

// Paneles de texto con enlaces clicables (ghost://accion/arg): bloques de
// comando, cambios de Claude y búsqueda global. Texto atribuido en vez de
// tablas: se pinta y se pliega en dos líneas de código.

class InfoPanel: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    let textView = NSTextView()
    let header = NSStackView()

    init(title: String, size: NSSize = NSSize(width: 720, height: 520)) {
        let w = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow],
                        backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.hidesOnDeactivate = false
        w.backgroundColor = Theme.bg
        super.init(window: w)
        w.delegate = self

        let content = NSView(frame: NSRect(origin: .zero, size: size))
        w.contentView = content

        header.orientation = .horizontal
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        header.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(header)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = Theme.bg
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.delegate = self
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        scroll.documentView = textView
        content.addSubview(scroll)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func present() {
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Texto

    var mono: NSFont { NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) }
    var monoBold: NSFont { NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold) }

    func line(_ s: String, color: NSColor = Theme.fg, bold: Bool = false, link: String? = nil) -> NSAttributedString {
        var a: [NSAttributedString.Key: Any] = [.font: bold ? monoBold : mono, .foregroundColor: color]
        if let link, let u = URL(string: link) { a[.link] = u }
        return NSAttributedString(string: s, attributes: a)
    }

    static func link(_ action: String, _ arg: String = "") -> String {
        "ghost://\(action)/" + (arg.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }

    func setText(_ s: NSAttributedString, keepScroll: Bool = true) {
        let visible = textView.visibleRect.origin
        textView.textStorage?.setAttributedString(s)
        if keepScroll { textView.scroll(visible) }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)),
              url.scheme == "ghost", let action = url.host else { return false }
        let arg = url.path.dropFirst().removingPercentEncoding ?? String(url.path.dropFirst())
        handle(action: action, arg: arg)
        return true
    }

    /// Lo que hace cada enlace ghost://accion/arg. Para las subclases.
    func handle(action: String, arg: String) {}

    func button(_ title: String, _ action: @escaping () -> Void) -> NSButton {
        let b = PanelButton(title: title, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        return b
    }

    func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        l.textColor = Theme.dimFg
        l.lineBreakMode = .byTruncatingMiddle
        return l
    }
}

final class PanelButton: NSButton {
    private var run: () -> Void = {}
    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        run = action
        target = self
        self.action = #selector(fire)
    }
    @objc private func fire() { run() }
}

/// Controlador de la ventana de una sesión (para abrir paneles en ella).
func controller(of s: TerminalSession) -> TerminalWindowController? {
    (NSApp.delegate as? AppDelegate)?.controllers.first { wc in wc.allSessions.contains { $0 === s } }
}

// MARK: - Bloques de comando

final class BlocksWindow: InfoPanel {
    private static var open: [String: BlocksWindow] = [:]
    private weak var session: TerminalSession?
    private var expanded = Set<Int>()   // índice desde el final (estable al llegar bloques)
    private var onlyFailed = false
    private var observer: Timer?

    static func show(for s: TerminalSession) {
        let w = open[s.id] ?? BlocksWindow(session: s)
        open[s.id] = w
        w.render()
        w.present()
    }

    private init(session s: TerminalSession) {
        session = s
        super.init(title: T("Bloques · ", "Blocks · ") + s.displayName)
        header.addArrangedSubview(button(T("Desplegar todo", "Expand all")) { [weak self] in
            guard let self, let s = self.session else { return }
            self.expanded = Set(0..<s.blocks.count); self.render()
        })
        header.addArrangedSubview(button(T("Plegar todo", "Collapse all")) { [weak self] in
            self?.expanded = []; self?.render()
        })
        header.addArrangedSubview(button(T("Solo fallos", "Failures only")) { [weak self] in
            guard let self else { return }
            self.onlyFailed.toggle(); self.render()
        })
        header.addArrangedSubview(NSView())
        // se refresca solo mientras está abierta (comandos nuevos, el que corre)
        observer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.window?.isVisible == true else { return }
            self.render()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        observer?.invalidate()
        if let id = session?.id { Self.open[id] = nil }
    }

    private var lastSignature = ""

    private func render() {
        guard let s = session else { return }
        let blocks = s.blocks
        let sig = "\(blocks.count)|\(blocks.last?.exit ?? -999)|\(blocks.last?.output.count ?? 0)|\(expanded)|\(onlyFailed)"
        guard sig != lastSignature else { return }
        lastSignature = sig
        let out = NSMutableAttributedString()
        let time = DateFormatter()
        time.dateFormat = "HH:mm:ss"
        if blocks.isEmpty {
            out.append(line(T("Todavía no hay comandos en esta terminal.", "No commands in this terminal yet."), color: Theme.dimFg))
        }
        for (i, b) in blocks.enumerated().reversed() {
            let key = blocks.count - 1 - i
            if onlyFailed, (b.exit ?? 0) == 0 { continue }
            let open = expanded.contains(key)
            let (mark, color): (String, NSColor) = b.exit == nil ? ("…", Theme.workingLED)
                : b.exit == 0 ? ("✓", Theme.doneLED) : ("✗ \(b.exit!)", Theme.errorLED)
            let dur = BlockGutterView.format(b.exit == nil ? Date().timeIntervalSince(b.started) : b.duration)
            out.append(line(open ? "▾ " : "▸ ", color: Theme.dimFg, link: Self.link("toggle", "\(key)")))
            out.append(line("\(mark) ", color: color, bold: true, link: Self.link("toggle", "\(key)")))
            out.append(line("\(time.string(from: b.started))  \(dur)  ", color: Theme.dimFg, link: Self.link("toggle", "\(key)")))
            out.append(line(b.cmd, bold: true, link: Self.link("toggle", "\(key)")))
            out.append(line("   " + T("copiar", "copy"), color: Theme.accent, link: Self.link("copy", "\(key)")))
            if b.row != nil {
                out.append(line("  " + T("ir", "go"), color: Theme.accent, link: Self.link("goto", "\(key)")))
            }
            out.append(line("\n"))
            if open {
                var text = b.outputText.trimmingCharacters(in: .newlines)
                if text.isEmpty { text = T("(sin salida)", "(no output)") }
                if b.truncated { text = T("[… recortado, solo el final …]\n", "[… truncated, tail only …]\n") + text }
                let body = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "    " + $0 }.joined(separator: "\n")
                out.append(line(body + "\n\n", color: Theme.fg.withAlphaComponent(0.85)))
            }
        }
        setText(out)
    }

    override func handle(action: String, arg: String) {
        guard let s = session, let key = Int(arg) else { return }
        let i = s.blocks.count - 1 - key
        guard s.blocks.indices.contains(i) else { return }
        switch action {
        case "toggle":
            if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
            render()
        case "copy":
            CiclopeTerminalView.copyToPasteboard(s.blocks[i].outputText)
        case "goto":
            guard let row = s.blocks[i].row else { return }
            controller(of: s)?.reveal(s)
            s.view.scrollTo(row: max(0, row))
            s.view.blocksChanged()
        default: break
        }
    }
}

// MARK: - Cambios de Claude

final class ChangesWindow: InfoPanel {
    private static var open: [String: ChangesWindow] = [:]
    private weak var session: TerminalSession?
    private var timer: Timer?
    private var rendering = false

    static func show(for s: TerminalSession) {
        let w = open[s.id] ?? ChangesWindow(session: s)
        open[s.id] = w
        w.refresh()
        w.present()
    }

    /// Al acabar un turno de Claude, refrescar la ventana de esa sesión si está abierta.
    static func turnEnded(_ s: TerminalSession) {
        open[s.id]?.refresh()
    }

    private init(session s: TerminalSession) {
        session = s
        super.init(title: T("Cambios de Claude · ", "Claude's changes · ") + s.displayName,
                   size: NSSize(width: 640, height: 420))
        header.addArrangedSubview(button(T("Refrescar", "Refresh")) { [weak self] in self?.refresh() })
        header.addArrangedSubview(button(T("Diff completo en un panel", "Full diff in a pane")) { [weak self] in
            self?.openDiff(nil)
        })
        header.addArrangedSubview(NSView())
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.window?.isVisible == true else { return }
            self.refresh()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        if let id = session?.id { Self.open[id] = nil }
    }

    private struct Row { let path: String; let repo: String?; let added: Int?; let removed: Int?; let state: String }

    private func refresh() {
        guard !rendering, let s = session else { return }
        let files = ClaudeTracker.shared.info(for: s)?.touchedFiles ?? []
        rendering = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rows = files.map(Self.stat)
            DispatchQueue.main.async {
                self?.rendering = false
                self?.render(rows)
            }
        }
    }

    /// +/- de un fichero según git (o "nuevo", "sin git", "borrado").
    private static func stat(_ path: String) -> Row {
        let dir = (path as NSString).deletingLastPathComponent
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return Row(path: path, repo: nil, added: nil, removed: nil, state: "deleted") }
        guard let repo = git(["-C", dir, "rev-parse", "--show-toplevel"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !repo.isEmpty else { return Row(path: path, repo: nil, added: nil, removed: nil, state: "nogit") }
        if let tracked = git(["-C", repo, "ls-files", "--error-unmatch", path]), !tracked.isEmpty {
            let ns = git(["-C", repo, "diff", "--numstat", "HEAD", "--", path]) ?? ""
            let parts = ns.split(separator: "\t")
            if parts.count >= 2 { return Row(path: path, repo: repo, added: Int(parts[0]), removed: Int(parts[1]), state: "mod") }
            return Row(path: path, repo: repo, added: 0, removed: 0, state: "clean")
        }
        let lines = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n", omittingEmptySubsequences: false).count
        return Row(path: path, repo: repo, added: lines, removed: 0, state: "new")
    }

    private static func git(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    private func render(_ rows: [Row]) {
        let out = NSMutableAttributedString()
        if rows.isEmpty {
            out.append(line(T("Este Claude todavía no ha tocado ningún fichero.", "This Claude hasn't touched any file yet."),
                            color: Theme.dimFg))
        }
        for r in rows {
            let shown = (r.path as NSString).abbreviatingWithTildeInPath
            switch r.state {
            case "mod":
                out.append(line(String(format: "%+5d ", r.added ?? 0), color: Theme.doneLED, bold: true))
                out.append(line("-\(r.removed ?? 0)".padding(toLength: 6, withPad: " ", startingAt: 0), color: Theme.errorLED, bold: true))
            case "new":
                out.append(line(T(" nuevo     ", " new       "), color: Theme.doneLED, bold: true))
            case "clean":
                out.append(line(T(" sin cambio", " unchanged "), color: Theme.dimFg))
                out.append(line(" "))
            case "deleted":
                out.append(line(T(" borrado   ", " deleted   "), color: Theme.errorLED, bold: true))
            default:
                out.append(line(T(" sin git   ", " no git    "), color: Theme.dimFg))
            }
            out.append(line(" "))
            out.append(line(shown, link: Self.link("diff", r.path)))
            out.append(line("   " + T("abrir", "open"), color: Theme.accent, link: Self.link("open", r.path)))
            out.append(line("\n"))
        }
        out.append(line("\n" + T("Clic en un fichero: su diff en un panel de esta ventana.",
                                 "Click a file: its diff in a pane of this window."), color: Theme.dimFg))
        setText(out)
    }

    override func handle(action: String, arg: String) {
        switch action {
        case "diff": openDiff(arg)
        case "open": NSWorkspace.shared.open(URL(fileURLWithPath: arg))
        default: break
        }
    }

    /// Diff (de un fichero o de todo) en un panel a la derecha de la terminal
    /// de ese Claude, con less para poder moverse.
    private func openDiff(_ path: String?) {
        guard let s = session, let wc = controller(of: s) else { return }
        let base = path.map { ($0 as NSString).deletingLastPathComponent } ?? (ClaudeTracker.shared.info(for: s)?.cwd ?? s.currentDirectory ?? NSHomeDirectory())
        let q: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let cmd: String
        if let path {
            // si no está en git (nuevo), se enseña entero
            cmd = "cd \(q(base)) && { git ls-files --error-unmatch \(q(path)) >/dev/null 2>&1 && git diff --color=always HEAD -- \(q(path)) || cat \(q(path)); } | less -R"
        } else {
            cmd = "cd \(q(base)) && git diff --color=always HEAD | less -R"
        }
        wc.reveal(s)
        let pane = wc.addSidePane(.right)
        pane.session.sendWhenStarted(cmd + "\n")
    }
}
