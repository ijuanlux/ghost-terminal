import AppKit

// Ghost pregunta por los comandos. Nace del mismo dolor que el cazador de
// comandos, pero sin tener que acordarse de ningún atajo: cuando Claude Code
// termina un turno y en lo último que ha pintado hay uno o varios `! comando`,
// el fantasma se pone con cara de pregunta y te los ofrece en su bocadillo,
// ya recompuestos en una línea, cada uno con su frase de contexto (la que
// Claude escribió justo encima) y sus propios botones:
//
//  Sí        → lo teclea con ! en el prompt de Claude (Claude ve la salida)
//  En panel  → lo lanza en un panel nuevo con TTY de verdad: para lo que pide
//              contraseña o login, que con ! falla o se traga una cadena vacía
//  Resumido  → como En panel, pero al acabar el ayudante resume la salida y a
//              Claude solo le llega el resumen (terraform plan, builds, logs...)
//  ✕         → fuera ese; ninguno se vuelve a ofrecer en esta sesión
//
// Las reglas sacan al instante si un comando pide teclado o es peligroso; si
// el ayudante local (LocalLLM) está, afina descripciones y avisos después.

struct RunOfferItem {
    let cmd: String
    /// Qué hace: la frase de Claude justo encima, o la del ayudante.
    var desc: String
    /// Va a pedir algo por teclado (contraseña, login, y/n): mejor en panel.
    var tty: Bool
    var risk: Risk

    enum Risk: String { case none, caution, danger }

    init(cmd: String, desc: String) {
        self.cmd = cmd
        self.desc = desc
        (tty, risk) = Self.guess(cmd)
    }

    /// Reglas baratas; el ayudante las puede corregir.
    static func guess(_ cmd: String) -> (tty: Bool, risk: Risk) {
        let c = " " + cmd.lowercased() + " "
        let ttyMarks = [" sudo ", " login", " passwd", " ssh ", " read ", " security add-generic-password",
                        " -w ", " gh auth ", " op signin", " az login", " gcloud auth", " vault login",
                        " mysql -p", " sqlcmd ", " docker login", " npm login", " -interactive"]
        let dangerMarks = [" rm -rf", " rm -fr", " terraform apply", " terraform destroy", " tofu apply",
                           " drop ", " truncate ", " kubectl delete", " helm uninstall", " --force",
                           " push -f", " push --force", " reset --hard", " mkfs", " dd if=", " shutdown",
                           " reboot", " format ", " --auto-approve", " delete-stack", " terminate-instances"]
        let cautionMarks = [" apply", " delete", " rm ", " mv ", " kill", " restart", " stop ",
                            " prod", " > /", " chmod ", " chown ", " git push"]
        let tty = ttyMarks.contains { c.contains($0) }
        if dangerMarks.contains(where: { c.contains($0) }) { return (tty, .danger) }
        if cautionMarks.contains(where: { c.contains($0) }) { return (tty, .caution) }
        return (tty, .none)
    }
}

final class RunOfferBar: NSView {
    enum Choice { case bang, summary, pane, dismiss }

    /// Sobre qué se coloca: el fantasma.
    weak var anchor: NSView?

    private let header = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private let list = NSStackView()
    private let column = NSStackView()
    private var columnWidth: NSLayoutConstraint!
    private var rows: [NSView] = []
    private var items: [RunOfferItem] = []
    private var ordered = false
    private var onChoice: ((Int, Choice) -> Void)?
    private var pendingCount = 0
    /// Ya se ha usado algún botón de esta tanda: el Claude que se pone a
    /// currar es el que tú lanzaste, no motivo para quitar la pregunta.
    private(set) var touched = false
    /// Se llama al cerrarse la pregunta (hecho todo, cerrada o sustituida).
    var onClose: ((_ ranSomething: Bool) -> Void)?
    private var ranSomething = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1.5
        isHidden = true

        header.font = Theme.font(size: 12)
        header.isSelectable = false
        hint.font = .systemFont(ofSize: 10)
        hint.isHidden = true
        let closeAll = ClosureButton(title: "✕") { [weak self] in self?.dismissAll() }
        closeAll.isBordered = false
        closeAll.toolTip = L.t("offer.closeAll")
        closeAll.setContentHuggingPriority(.required, for: .horizontal)
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [header, closeAll])
        top.orientation = .horizontal
        top.alignment = .top

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8

        column.setViews([top, list, hint], in: .top)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        columnWidth = column.widthAnchor.constraint(equalToConstant: 560)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            columnWidth,
            top.widthAnchor.constraint(equalTo: column.widthAnchor),
            list.widthAnchor.constraint(equalTo: column.widthAnchor),
        ])
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    // lo que cae en el bocadillo no es para el terminal de debajo
    override func mouseDown(with event: NSEvent) {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func applyTheme() {
        // mismo traje que el bocadillo del fantasma
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.88).cgColor
        layer?.borderColor = Theme.askLED.cgColor
        header.textColor = Theme.fg
        hint.textColor = Theme.dimFg
    }

    // MARK: - Tanda

    /// `ordered`: Claude dijo que van en orden. `where` = nombre de la
    /// terminal si no es la que estás mirando.
    func show(items: [RunOfferItem], ordered: Bool, where place: String?,
              onChoice: @escaping (Int, Choice) -> Void) {
        if !isHidden { close() }   // una tanda nueva sustituye a la anterior
        self.onChoice = onChoice
        self.items = items
        self.ordered = ordered
        touched = false
        ranSomething = false
        pendingCount = items.count
        header.stringValue = Self.line(count: items.count, ordered: ordered, place: place)
        rebuildRows()
        hint.isHidden = true
        applyTheme()
        alphaValue = 0
        isHidden = false
        relayout()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; animator().alphaValue = 1 }
    }

    /// El ayudante ha afinado la tanda: se repinta sin perder lo ya pulsado.
    func refine(_ better: [RunOfferItem], ordered: Bool) {
        guard !isHidden, better.count == items.count else { return }
        let done = rows.map { $0.alphaValue < 1 }
        items = better
        if ordered != self.ordered, items.count > 1 {
            self.ordered = ordered
            header.stringValue = Self.line(count: items.count, ordered: ordered, place: nil)
        }
        rebuildRows()
        for (i, d) in done.enumerated() where d { markDone(i) }
        hint.stringValue = L.t("offer.refined")
        hint.isHidden = false
        relayout()
    }

    func hide() {
        guard !isHidden else { return }
        close()
    }

    private func close() {
        onChoice = nil
        isHidden = true
        onClose?(ranSomething)
    }

    /// Para los hooks de prueba: como si se pulsara el botón de esa fila.
    func press(_ index: Int, _ c: Choice) {
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
            print("OFFER press \(index) hidden=\(isHidden)"); fflush(stdout)
        }
        if !isHidden { choose(index, c) }
    }

    private func dismissAll() {
        let cb = onChoice
        let open = rows.indices.filter { rows[$0].alphaValue == 1 }
        close()
        open.forEach { cb?($0, .dismiss) }
    }

    private func choose(_ index: Int, _ c: Choice) {
        guard rows.indices.contains(index), rows[index].alphaValue == 1 else { return }
        touched = true
        if c != .dismiss { ranSomething = true }
        let cb = onChoice
        markDone(index)
        pendingCount -= 1
        if pendingCount <= 0 { close() }
        cb?(index, c)
    }

    /// La fila hecha se queda a la vista, apagada: así se ve por dónde vas.
    private func markDone(_ index: Int) {
        rows[index].alphaValue = 0.35
        let buttons = (rows[index] as? NSStackView)?.views.last as? NSStackView
        buttons?.views.forEach { ($0 as? NSButton)?.isEnabled = false }
    }

    // MARK: - Lo que dice el fantasma

    private static func line(count: Int, ordered: Bool, place: String?) -> String {
        var s: String
        if count == 1 { s = L.t("offer.ghost1") }
        else { s = String(format: L.t(ordered ? "offer.ghostOrdered" : "offer.ghostMany"), count) }
        if let place { s += " " + String(format: L.t("offer.in"), place) }
        return s
    }

    // MARK: - Filas

    private func rebuildRows() {
        rows.forEach { $0.removeFromSuperview() }
        rows = items.enumerated().map { makeRow($0.offset, $0.element) }
        for row in rows {
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    private func makeRow(_ i: Int, _ item: RunOfferItem) -> NSView {
        let total = items.count
        let badge = NSTextField(labelWithString: total > 1 ? "\(i + 1)" : "▶")
        badge.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        badge.textColor = item.risk == .danger ? Theme.errorLED : Theme.askLED
        badge.setContentHuggingPriority(.required, for: .horizontal)

        var tags: [String] = []
        if ordered, total > 1 {
            tags.append(i == 0 ? L.t("offer.first") : String(format: L.t("offer.after"), i))
        }
        if item.risk == .danger { tags.append(L.t("offer.danger")) }
        else if item.risk == .caution { tags.append(L.t("offer.caution")) }
        if item.tty { tags.append(L.t("offer.tty")) }
        if !item.desc.isEmpty { tags.append(item.desc) }
        let descText = tags.joined(separator: " · ")

        let desc = NSTextField(labelWithString: descText)
        desc.font = .systemFont(ofSize: 11)
        desc.textColor = item.risk == .danger ? Theme.errorLED : Theme.dimFg
        desc.lineBreakMode = .byTruncatingTail
        desc.isHidden = descText.isEmpty
        desc.toolTip = descText
        let cmd = NSTextField(labelWithString: item.cmd)
        cmd.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        cmd.textColor = Theme.fg
        cmd.lineBreakMode = .byTruncatingMiddle
        cmd.toolTip = item.cmd
        for f in [desc, cmd] {
            f.maximumNumberOfLines = 1
            f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [desc, cmd])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setHuggingPriority(.defaultLow, for: .horizontal)

        // lo que pide teclado va mejor en panel: ese es el botón gordo
        let yes = button(L.t("offer.run"), primary: !item.tty) { [weak self] in self?.choose(i, .bang) }
        let summary = button(L.t("offer.summary"), primary: false) { [weak self] in self?.choose(i, .summary) }
        let pane = button(L.t("offer.pane"), primary: item.tty) { [weak self] in self?.choose(i, .pane) }
        let no = button("✕", primary: false) { [weak self] in self?.choose(i, .dismiss) }
        yes.toolTip = L.t("offer.runTip")
        pane.toolTip = L.t("offer.paneTip")
        summary.toolTip = L.t("offer.summaryTip")
        no.toolTip = L.t("offer.noTip")
        let buttons = NSStackView(views: [yes, summary, pane, no])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.setHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [badge, text, buttons])
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY
        return row
    }

    private func button(_ title: String, primary: Bool, action: @escaping () -> Void) -> NSButton {
        let b = ClosureButton(title: title, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .regular
        b.font = .systemFont(ofSize: 12, weight: primary ? .semibold : .regular)
        if primary { b.bezelColor = Theme.askLED }   // sin keyEquivalent: el Enter es de la terminal
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }

    // MARK: - Tamaño y sitio (encima del fantasma, como su bocadillo)

    func relayout() {
        guard let sv = superview else { return }
        let w = max(360, min(640, sv.bounds.width - 40))
        columnWidth.constant = w - 24
        column.layoutSubtreeIfNeeded()
        let h = column.fittingSize.height + 20
        let size = NSSize(width: w, height: h)
        setFrameSize(size)
        follow()
    }

    /// Recoloca la pregunta junto al fantasma (cuando se mueve o la ventana cambia).
    func follow() {
        guard let sv = superview else { return }
        let size = frame.size
        var x = sv.bounds.width - size.width - 12
        var y: CGFloat = 12
        if let a = anchor, !a.isHidden {
            x = a.frame.maxX - size.width
            y = a.frame.maxY + 6
            if y + size.height > sv.bounds.height - 34 { y = max(8, a.frame.minY - size.height - 6) }
        }
        x = max(8, min(sv.bounds.width - size.width - 8, x))
        y = max(8, min(sv.bounds.height - size.height - 8, y))
        setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private final class ClosureButton: NSButton {
    private let handler: () -> Void
    init(title: String, action: @escaping () -> Void) {
        handler = action
        super.init(frame: .zero)
        self.title = title
        target = self
        self.action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

// MARK: - El ayudante afina la tanda

enum RunOfferHelper {
    /// Pide al modelo local descripción corta, si pide teclado, riesgo y si
    /// van en orden. Devuelve nil si no hay ayudante o contesta mal.
    static func refine(_ items: [RunOfferItem], context: String,
                       completion: @escaping (([RunOfferItem], Bool)?) -> Void) {
        let lang = L.isEN ? "English" : "Spanish (Spain)"
        let system = """
        You label shell commands that a coding assistant asked the user to run. \
        Reply ONLY with JSON: {"items":[{"i":0,"desc":"...","tty":false,"risk":"none"}],"ordered":false}
        - desc: what it does, max 8 words, in \(lang), no trailing period.
        - tty: true ONLY if the command will stop and ask the user to type something \
        (password, passphrase, interactive browser/device login, y/n confirmation). \
        Deleting files, network calls or long output are NOT tty.
        - risk: "danger" if it deletes data, applies infrastructure changes, force-pushes, \
        or touches production; "caution" if it changes state in a recoverable way; else "none".
        - ordered: true if the context says one must run before another.
        """
        var user = "Context (assistant text around the commands):\n"
        user += String(context.suffix(2500)) + "\n\nCommands:\n"
        for (i, it) in items.enumerated() { user += "\(i): \(it.cmd)\n" }

        LocalLLM.shared.ask(system: system, user: LocalLLM.redact(user)) { text in
            guard let text, let json = LocalLLM.jsonObject(in: text),
                  let arr = json["items"] as? [[String: Any]] else { completion(nil); return }
            var out = items
            for e in arr {
                guard let i = e["i"] as? Int, out.indices.contains(i) else { continue }
                // la del ayudante es POR comando; la frase de Claude a veces
                // habla de dos cosas a la vez ("Dos cosas. Primero...")
                if let d = e["desc"] as? String, !d.isEmpty { out[i].desc = String(d.prefix(80)) }
                if let t = e["tty"] as? Bool { out[i].tty = out[i].tty || t }
                if let r = (e["risk"] as? String).flatMap(RunOfferItem.Risk.init(rawValue:)) {
                    // el ayudante puede subir el riesgo, nunca bajarlo de lo que ven las reglas
                    let rank: [RunOfferItem.Risk: Int] = [.none: 0, .caution: 1, .danger: 2]
                    if rank[r]! > rank[out[i].risk]! { out[i].risk = r }
                }
            }
            completion((out, (json["ordered"] as? Bool) ?? false))
        }
    }
}

extension CiclopeTerminalView {
    /// Los `! comando` que se ven en las líneas finales de la pantalla, en el
    /// orden en que aparecen, ya recompuestos en una línea y cada uno con la
    /// frase que Claude puso encima. `ordered` = esa prosa habla de orden.
    func bangCommands(lines: Int = 80) -> (items: [RunOfferItem], ordered: Bool, context: String) {
        let term = getTerminal()
        let text = String(data: term.getBufferAsData(kind: .active), encoding: .utf8) ?? ""
        let rows = Array(text.components(separatedBy: "\n").suffix(lines))
        let bodies = rows.map { Self.offerStrip($0) }

        // un `! comando` seguido de su salida (⎿) es uno que YA se ejecutó
        // (Claude Code enseña así lo que tecleas en modo bash): no se ofrece
        var ran: [String] = []
        var bangRows: [Int] = []
        for (i, body) in bodies.enumerated() where body.hasPrefix("! ") {
            let next = rows[(i + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? ""
            if next.hasPrefix("⎿") { ran.append(String(body.dropFirst(2).prefix(24))) }
            else { bangRows.append(i) }
        }

        let cands = CommandScan.candidates(in: rows.joined(separator: "\n"), cols: term.cols)
            .filter { c in c.bang && !ran.contains { c.cmd.hasPrefix($0) } }
            .reversed()   // candidates() viene del más reciente al más viejo

        var items: [RunOfferItem] = []
        var ordered = false
        for c in cands {
            let key = String(c.cmd.prefix(20))
            let at = bangRows.first { String(bodies[$0].dropFirst(2)).hasPrefix(key) }
            let desc = at.map { Self.describe(above: $0, bodies: bodies) } ?? ""
            let low = desc.lowercased()
            if Self.orderMarks.contains(where: { low.contains($0) }) { ordered = true }
            items.append(RunOfferItem(cmd: c.cmd, desc: desc))
        }
        let context = bodies.filter { !$0.isEmpty }.suffix(40).joined(separator: "\n")
        return (Array(items.prefix(6)), ordered && items.count > 1, context)
    }

    /// Palabras con las que Claude avisa de que uno va antes que otro.
    private static let orderMarks = ["primero", "antes", "luego", "después", "despues",
                                     "a continuación", "paso ", "first", "then", "after",
                                     "before", "next", "step ", "1.", "2.", "1)", "2)"]

    /// La frase de prosa más cercana por encima del comando: lo que hace.
    private static func describe(above row: Int, bodies: [String]) -> String {
        var i = row - 1
        while i >= 0, row - i <= 6 {
            let b = bodies[i]
            i -= 1
            if b.isEmpty || b.hasPrefix("! ") || b.hasPrefix("⎿") { continue }
            var d = b
            if d.hasSuffix(":") { d = String(d.dropLast()) }
            return d.count > 110 ? String(d.prefix(109)) + "…" : d
        }
        return ""
    }

    private static func offerStrip(_ raw: String) -> String {
        var s = Substring(raw.trimmingCharacters(in: .whitespaces))
        while let c = s.first, "│┃⏺●○-*•".contains(c) {
            s = s.dropFirst().drop { $0 == " " }
        }
        return String(s)
    }
}
