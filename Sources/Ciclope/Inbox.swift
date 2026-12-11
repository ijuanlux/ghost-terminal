import AppKit

// La bandeja: Ghost de chivato.
//
// Ghost no sabe nada de Slack, Linear ni del correo, y no guarda credenciales.
// Lee un fichero JSON (por defecto ~/.ghost-inbox/inbox.json) con una lista de
// avisos que rellenan comandos tuyos, y cuando aparece uno nuevo te lo dice
// ("eh, te están mencionando...") con el bocadillo y con el aviso flotante.
// ⌘⇧I abre la ventana: lista, detalle, abrir en el navegador, "¿de qué va?" y
// un campo para preguntarle lo que quieras sobre lo que hay.
//
// Formato de cada aviso (lo que no venga se queda vacío):
//
//     {"id": "slack:C123/1712345.6789", "source": "slack", "kind": "mention",
//      "from": "Ana", "title": "#canal", "text": "...", "url": "https://...",
//      "at": "2026-12-11T12:30:00Z", "why": "te pregunta por X"}
//
// Configuración (defaults com.juan.ghost):
//   ghost.inboxFile     ruta del JSON
//   ghost.inboxSources  lista de "segundos|comando": Ghost los lanza cada N s
//                       (con GHOST_INBOX_FILE en el entorno) mientras está abierto
//   ghost.inboxAsk      comando para preguntar: recibe la pregunta en
//                       GHOST_QUESTION y el aviso o la bandeja en JSON por stdin,
//                       y lo que escriba por stdout es la respuesta

struct InboxItem: Codable, Equatable {
    var id: String
    var source: String?
    var kind: String?
    var from: String?
    var title: String?
    var text: String?
    var url: String?
    var at: String?
    var why: String?

    var date: Date? {
        guard let at else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: at) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: at)
    }

    var sourceLabel: String {
        switch source?.lowercased() {
        case "slack": return "Slack"
        case "linear": return "Linear"
        case "gmail", "mail", "email": return T("correo", "email")
        default: return source ?? "?"
        }
    }

    var symbol: String {
        switch source?.lowercased() {
        case "slack": return "number"
        case "linear": return "checklist"
        case "gmail", "mail", "email": return "envelope"
        default: return "bell"
        }
    }
}

final class Inbox {
    static let shared = Inbox()
    static let changed = Notification.Name("GhostInboxChanged")

    /// Avisos visibles (sin los que has dado por vistos), el más nuevo primero.
    private(set) var items: [InboxItem] = []
    /// Cuántos no has abierto todavía.
    var unread: Int { items.filter { !opened.contains($0.id) }.count }

    /// Avisos nuevos (llamado en el hilo principal).
    var onNew: (([InboxItem]) -> Void)?

    private var watchTimer: Timer?
    private var sourceTimers: [Timer] = []
    private var running: Set<String> = []
    private var lastMtime: Date?

    private let defaults = UserDefaults.standard
    private var seen: Set<String> {
        get { Set(defaults.stringArray(forKey: "ghost.inboxSeen") ?? []) }
        set { defaults.set(Array(newValue.suffix(2000)), forKey: "ghost.inboxSeen") }
    }
    private var opened: Set<String> {
        get { Set(defaults.stringArray(forKey: "ghost.inboxOpened") ?? []) }
        set { defaults.set(Array(newValue.suffix(2000)), forKey: "ghost.inboxOpened") }
    }
    private var dismissed: Set<String> {
        get { Set(defaults.stringArray(forKey: "ghost.inboxDismissed") ?? []) }
        set { defaults.set(Array(newValue.suffix(4000)), forKey: "ghost.inboxDismissed") }
    }

    var file: URL {
        let p = defaults.string(forKey: "ghost.inboxFile") ?? "~/.ghost-inbox/inbox.json"
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
    }

    var sources: [(interval: TimeInterval, command: String)] {
        (defaults.stringArray(forKey: "ghost.inboxSources") ?? []).compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let s = TimeInterval(parts[0].trimmingCharacters(in: .whitespaces)) else { return nil }
            return (max(30, s), String(parts[1]).trimmingCharacters(in: .whitespaces))
        }
    }

    var askCommand: String? { defaults.string(forKey: "ghost.inboxAsk").flatMap { $0.isEmpty ? nil : $0 } }

    var isConfigured: Bool {
        !sources.isEmpty || FileManager.default.fileExists(atPath: file.path)
    }

    func isOpened(_ item: InboxItem) -> Bool { opened.contains(item.id) }

    // MARK: - Arranque

    func start() {
        stop()
        // primera lectura en silencio: lo que ya estaba no es noticia
        reload(announce: false)
        watchTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.reload(announce: true)
        }
        for (i, src) in sources.enumerated() {
            // escalonados para no arrancar todo a la vez
            DispatchQueue.main.asyncAfter(deadline: .now() + 5 + Double(i) * 20) { [weak self] in
                self?.runSource(src.command)
            }
            let t = Timer.scheduledTimer(withTimeInterval: src.interval, repeats: true) { [weak self] _ in
                self?.runSource(src.command)
            }
            sourceTimers.append(t)
        }
    }

    func stop() {
        watchTimer?.invalidate()
        watchTimer = nil
        sourceTimers.forEach { $0.invalidate() }
        sourceTimers = []
    }

    /// Lanza ya todas las fuentes (botón Actualizar).
    func refreshNow() { sources.forEach { runSource($0.command) } }

    private func runSource(_ command: String) {
        guard !running.contains(command) else { return }
        running.insert(command)
        let env = ["GHOST_INBOX_FILE": file.path]
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = Self.run(command, env: env, stdin: nil, timeout: 420)
            DispatchQueue.main.async {
                self?.running.remove(command)
                self?.reload(announce: true)
            }
        }
    }

    var isRefreshing: Bool { !running.isEmpty }

    // MARK: - Leer el fichero

    func reload(announce: Bool) {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        guard mtime != lastMtime || !announce else { return }
        lastMtime = mtime
        guard let data = try? Data(contentsOf: file),
              let all = try? JSONDecoder().decode([InboxItem].self, from: data) else { return }
        let gone = dismissed
        let fresh = all.filter { !gone.contains($0.id) }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        let known = seen
        let new = fresh.filter { !known.contains($0.id) }
        seen = known.union(fresh.map(\.id))
        items = fresh
        NotificationCenter.default.post(name: Self.changed, object: nil)
        if announce, !new.isEmpty { onNew?(new) }
    }

    func markOpened(_ item: InboxItem) {
        guard !opened.contains(item.id) else { return }
        opened = opened.union([item.id])
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func dismiss(_ item: InboxItem) {
        dismissed = dismissed.union([item.id])
        items.removeAll { $0.id == item.id }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    // MARK: - Preguntar

    /// Pregunta sobre un aviso (o sobre toda la bandeja si item es nil).
    func ask(_ question: String, about item: InboxItem?, done: @escaping (String) -> Void) {
        guard let cmd = askCommand else {
            done(T("No hay comando para preguntar (defaults write com.juan.ghost ghost.inboxAsk ...).",
                   "No ask command configured (defaults write com.juan.ghost ghost.inboxAsk ...)."))
            return
        }
        let payload: Data
        if let item { payload = (try? JSONEncoder().encode(item)) ?? Data() }
        else { payload = (try? JSONEncoder().encode(Array(items.prefix(40)))) ?? Data() }
        let env = ["GHOST_QUESTION": question, "GHOST_INBOX_FILE": file.path]
        DispatchQueue.global(qos: .userInitiated).async {
            let out = Self.run(cmd, env: env, stdin: payload, timeout: 300)
            DispatchQueue.main.async {
                let text = out?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                done(text.isEmpty ? T("(sin respuesta)", "(no answer)") : text)
            }
        }
    }

    // MARK: - Ejecutar comandos

    static func run(_ command: String, env: [String: String], stdin: Data?, timeout: TimeInterval) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-lc", command]
        var e = ProcessInfo.processInfo.environment
        env.forEach { e[$0.key] = $0.value }
        task.environment = e
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        let inPipe = Pipe()
        task.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
        do { try task.run() } catch { return nil }
        if let stdin {
            inPipe.fileHandleForWriting.write(stdin)
            try? inPipe.fileHandleForWriting.close()
        }
        // leer mientras corre: una salida grande llenaría la tubería y lo bloquearía
        var data = Data()
        let reader = DispatchQueue(label: "ghost.inbox.read")
        let readDone = DispatchSemaphore(value: 0)
        reader.async {
            data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
            readDone.signal()
        }
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { task.waitUntilExit(); exited.signal() }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            task.terminate()
            return nil
        }
        _ = readDone.wait(timeout: .now() + 5)
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - La ventana (⌘⇧I)

final class InboxWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    static let shared = InboxWindow()

    private var panel: NSPanel?
    private let table = NSTableView()
    private let detail = NSTextView()
    private let askField = NSTextField()
    private let status = NSTextField(labelWithString: "")
    private var openButton: NSButton!
    private var explainButton: NSButton!
    private var doneButton: NSButton!
    private var observer: Any?

    private var selected: InboxItem? {
        let r = table.selectedRow
        return Inbox.shared.items.indices.contains(r) ? Inbox.shared.items[r] : nil
    }

    var isVisible: Bool { panel?.isVisible == true }

    func toggle() { isVisible ? panel?.orderOut(nil) : show() }

    func show(select id: String? = nil) {
        if panel == nil { build() }
        table.reloadData()
        if let id, let i = Inbox.shared.items.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes([i], byExtendingSelection: false)
            table.scrollRowToVisible(i)
        } else if table.selectedRow < 0, !Inbox.shared.items.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
        }
        showDetail()
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        panel?.makeFirstResponder(askField)
    }

    private func build() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 820, height: 500),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow],
                        backing: .buffered, defer: false)
        p.title = T("Bandeja de Ghost", "Ghost inbox")
        p.isFloatingPanel = false
        p.hidesOnDeactivate = false
        p.appearance = NSAppearance(named: .darkAqua)
        p.minSize = NSSize(width: 560, height: 320)
        p.center()
        p.setFrameAutosaveName("GhostInbox")
        p.delegate = self
        let content = NSView()
        p.contentView = content

        // lista
        let col = NSTableColumn(identifier: .init("item"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 46
        table.dataSource = self
        table.delegate = self
        table.style = .sourceList
        table.target = self
        table.doubleAction = #selector(openSelected)
        let listScroll = NSScrollView()
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false

        // detalle
        detail.isEditable = false
        detail.isRichText = true
        detail.drawsBackground = false
        detail.textContainerInset = NSSize(width: 10, height: 10)
        detail.font = NSFont.systemFont(ofSize: 13)
        let detailScroll = NSScrollView()
        detailScroll.documentView = detail
        detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = false
        detail.autoresizingMask = [.width]
        detail.isVerticallyResizable = true

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(listScroll)
        split.addArrangedSubview(detailScroll)

        // botones
        openButton = NSButton(title: T("Abrir", "Open"), target: self, action: #selector(openSelected))
        explainButton = NSButton(title: T("¿De qué va?", "What's this about?"), target: self, action: #selector(explain))
        doneButton = NSButton(title: T("Hecho", "Done"), target: self, action: #selector(markDone))
        let refresh = NSButton(title: T("Actualizar", "Refresh"), target: self, action: #selector(refresh))
        for b in [openButton!, explainButton!, doneButton!, refresh] { b.bezelStyle = .rounded }
        status.textColor = .secondaryLabelColor
        status.font = NSFont.systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail

        askField.placeholderString = T("Pregúntale a Ghost (sobre el aviso elegido, o sobre todo si no hay ninguno)…",
                                       "Ask Ghost (about the selected item, or everything if none)…")
        askField.target = self
        askField.action = #selector(askTyped)
        askField.bezelStyle = .roundedBezel

        let buttons = NSStackView(views: [openButton, explainButton, doneButton, refresh, status])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for v in [split, buttons, askField] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: content.topAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 8),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            buttons.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
            askField.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 8),
            askField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            askField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            askField.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            listScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])
        split.setPosition(330, ofDividerAt: 0)

        observer = NotificationCenter.default.addObserver(forName: Inbox.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadKeepingSelection() }
        }
        panel = p
    }

    private var reloading = false

    private func reloadKeepingSelection() {
        // recargar reselecciona, y seleccionar marca como abierto, que vuelve
        // a avisar de cambios: sin esta guarda se mordía la cola sin fin
        guard panel != nil, !reloading else { return }
        reloading = true
        defer { reloading = false }
        let id = selected?.id
        table.reloadData()
        if let id, let i = Inbox.shared.items.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes([i], byExtendingSelection: false)
        }
        updateStatus()
    }

    private func updateStatus(_ extra: String? = nil) {
        let n = Inbox.shared.items.count
        var s = T("\(n) avisos · \(Inbox.shared.unread) sin abrir", "\(n) items · \(Inbox.shared.unread) unopened")
        if Inbox.shared.isRefreshing { s += T(" · mirando…", " · checking…") }
        if let extra { s = extra }
        status.stringValue = s
    }

    // MARK: tabla

    func numberOfRows(in tableView: NSTableView) -> Int { Inbox.shared.items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = Inbox.shared.items[row]
        let cell = NSTableCellView()
        let icon = NSImageView(image: NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = Inbox.shared.isOpened(item) ? .secondaryLabelColor : Theme.accent
        let top = NSTextField(labelWithString: [item.from, item.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
        top.font = NSFont.systemFont(ofSize: 12, weight: Inbox.shared.isOpened(item) ? .regular : .semibold)
        top.lineBreakMode = .byTruncatingTail
        let sub = NSTextField(labelWithString: "\(item.sourceLabel) · \(Self.ago(item.date)) · \(item.why ?? item.text ?? "")")
        sub.font = NSFont.systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        for v in [icon, top, sub] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            top.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            top.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            top.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
            sub.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            sub.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            sub.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 2),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showDetail() }

    private func showDetail(answer: String? = nil) {
        guard let item = selected else {
            detail.string = Inbox.shared.items.isEmpty
                ? T("Nada por aquí. Cuando te mencionen o llegue un correo que importe, aparecerá aquí.",
                    "Nothing here yet. Mentions and relevant email will show up here.")
                : ""
            updateStatus()
            return
        }
        Inbox.shared.markOpened(item)
        let s = NSMutableAttributedString()
        func add(_ text: String, _ font: NSFont, _ color: NSColor = .labelColor) {
            s.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        add("\(item.sourceLabel) · \(Self.ago(item.date))\n", .systemFont(ofSize: 11), .secondaryLabelColor)
        add([item.from, item.title].compactMap { $0 }.joined(separator: " · ") + "\n\n", .boldSystemFont(ofSize: 15))
        if let why = item.why, !why.isEmpty { add(why + "\n\n", .systemFont(ofSize: 13, weight: .medium), Theme.accent) }
        if let text = item.text, !text.isEmpty { add(text + "\n", .systemFont(ofSize: 13)) }
        if let url = item.url, let u = URL(string: url) {
            add("\n", .systemFont(ofSize: 12))
            s.append(NSAttributedString(string: url, attributes: [.link: u, .font: NSFont.systemFont(ofSize: 11)]))
            add("\n", .systemFont(ofSize: 12))
        }
        if let answer {
            add("\n— Ghost —\n", .boldSystemFont(ofSize: 12), Theme.accent)
            add(answer + "\n", .systemFont(ofSize: 13))
        }
        detail.textStorage?.setAttributedString(s)
        openButton.isEnabled = item.url != nil
        updateStatus()
    }

    static func ago(_ d: Date?) -> String {
        guard let d else { return "" }
        let m = Int(-d.timeIntervalSinceNow / 60)
        if m < 1 { return T("ahora", "now") }
        if m < 60 { return "\(m) min" }
        if m < 60 * 24 { return "\(m / 60) h" }
        return "\(m / 1440) d"
    }

    // MARK: acciones

    @objc private func openSelected() {
        guard let s = selected?.url, let u = URL(string: s) else { return }
        NSWorkspace.shared.open(u)
    }

    @objc private func markDone() {
        guard let item = selected else { return }
        let row = table.selectedRow
        Inbox.shared.dismiss(item)
        table.reloadData()
        let n = Inbox.shared.items.count
        if n > 0 { table.selectRowIndexes([min(row, n - 1)], byExtendingSelection: false) }
        showDetail()
    }

    @objc private func refresh() {
        Inbox.shared.refreshNow()
        updateStatus()
    }

    @objc private func explain() {
        guard let item = selected else { return }
        ask(T("¿De qué va esto y qué se espera de mí? Corto.", "What is this about and what is expected of me? Short."), item: item)
    }

    @objc private func askTyped() {
        let q = askField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        askField.stringValue = ""
        ask(q, item: selected)
    }

    private func ask(_ q: String, item: InboxItem?) {
        updateStatus(T("Ghost está mirando…", "Ghost is looking…"))
        explainButton.isEnabled = false
        let id = item?.id
        Inbox.shared.ask(q, about: item) { [weak self] answer in
            guard let self else { return }
            self.explainButton.isEnabled = true
            if id == nil, self.selected == nil {
                self.detail.string = "» \(q)\n\n\(answer)"
                self.updateStatus()
            } else if self.selected?.id == id {
                self.showDetail(answer: "» \(q)\n\n\(answer)")
            } else { self.updateStatus() }
        }
    }
}
