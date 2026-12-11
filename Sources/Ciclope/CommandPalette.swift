import AppKit

// Cazador de comandos (⌘⇧K): lee lo que hay EN la pantalla del terminal, saca
// los comandos que se ven (los `! algo` y los bloques de Claude Code, los `$`,
// los cercados con ```) ya recompuestos en una línea, y te deja pegarlos o
// ejecutarlos sin tocar el ratón. Nace de un dolor concreto: mientras Claude
// Code escribe, la pantalla baja y seleccionar el comando a mano es imposible;
// y cuando lo pillas, viene partido en trozos y el shell lo ejecuta a cachos.

struct CommandCandidate {
    let cmd: String
    /// Venía marcado como `! comando` (lo que Claude Code te pide teclear).
    let bang: Bool
    /// De dónde salió, para pintarlo en la lista.
    let origin: String
}

enum CommandScan {

    /// Decoración de las TUIs al principio de línea (cajas, viñetas de Claude).
    private static let decoration = Set("│┃║╎┆┊⎿⏺●○◯◆◇├└┌┐─╭╮╰╯ \t")

    /// Saca los comandos visibles del texto de la pantalla. `cols` es el ancho
    /// del terminal: sirve para saber si una fila continuaba en la siguiente.
    static func candidates(in text: String, cols: Int) -> [CommandCandidate] {
        var found: [CommandCandidate] = []
        var inFence = false
        var pending: (cmd: String, bang: Bool, origin: String)?
        var prevRawLen = 0

        func flush() {
            if let p = pending, let clean = normalize(p.cmd) {
                found.append(CommandCandidate(cmd: clean, bang: p.bang, origin: p.origin))
            }
            pending = nil
        }

        for raw in text.components(separatedBy: "\n") {
            let rawLen = raw.count
            let body = strip(raw)

            // bloque cercado ```: dentro, cada línea es un comando
            if body.hasPrefix("```") {
                flush()
                inFence.toggle()
                prevRawLen = rawLen
                continue
            }

            // ¿continúa el comando anterior? Hay dos maneras: el terminal lo
            // envolvió al llegar al borde (fila llena, y entonces se pega SIN
            // espacio: el corte es a mitad de palabra) o el propio comando
            // seguía con barra invertida (ahí sí va espacio).
            if var p = pending, !body.isEmpty {
                let hardWrap = prevRawLen >= cols - 1 && !decoration.contains(raw.first ?? " ")
                if p.cmd.hasSuffix("\\") {
                    p.cmd = String(p.cmd.dropLast()).trimmingCharacters(in: .whitespaces) + " " + body
                    pending = p
                    prevRawLen = rawLen
                    continue
                }
                // Claude Code (Ink) envuelve en el último espacio que cabe: la
                // fila se queda a menos de una palabra del borde y la siguiente
                // sigue sangrada. Ahí el corte cayó en un espacio, y se devuelve.
                let softWrap = !hardWrap && prevRawLen >= cols - 16
                    && raw.first?.isWhitespace == true
                if softWrap {
                    p.cmd += " " + body
                    pending = p
                    prevRawLen = rawLen
                    continue
                }
                if hardWrap {
                    p.cmd += raw.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                    pending = p
                    prevRawLen = rawLen
                    continue
                }
                flush()
            }

            prevRawLen = rawLen
            guard !body.isEmpty else { continue }

            if inFence {
                pending = (body, false, "```")
                continue
            }
            if body.hasPrefix("! ") {
                pending = (String(body.dropFirst(2)), true, "!")
                continue
            }
            // ojo: "> " NO entra aquí. Es la caja de entrada de Claude Code y
            // lo que hay dentro es tu texto, no un comando.
            for prompt in ["$ ", "% ", "❯ ", "› "] where body.hasPrefix(prompt) {
                pending = (String(body.dropFirst(prompt.count)), false,
                           prompt.trimmingCharacters(in: .whitespaces))
                break
            }
            if pending != nil { continue }
            // Claude Code enseña lo que ejecuta como Bash(comando)
            if body.hasPrefix("Bash("), body.hasSuffix(")") {
                pending = (String(body.dropFirst(5).dropLast()), false, "Bash")
            }
        }
        flush()

        // más recientes primero, sin repetidos
        var seen = Set<String>()
        return found.reversed().filter { seen.insert($0.cmd).inserted }
    }

    /// Quita la decoración de caja/viñeta del principio de una línea.
    private static func strip(_ line: String) -> String {
        var s = Substring(line)
        while let c = s.first, decoration.contains(c) { s = s.dropFirst() }
        // y por la derecha: el borde de la caja de las TUIs se colaba dentro
        // del comando ("kubectl ... │")
        while let c = s.last, decoration.contains(c) { s = s.dropLast() }
        return String(s).trimmingCharacters(in: .whitespaces)
    }

    /// Recompone el comando en UNA línea y descarta lo que no lo parece.
    private static func normalize(_ raw: String) -> String? {
        let joined = CiclopeTerminalView.joinedCommand(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard joined.count >= 2, joined.count <= 600,
              joined.rangeOfCharacter(from: .letters) != nil,
              !joined.contains("\n"),
              // basura típica de las cajas de las TUIs
              !joined.hasPrefix("─"), !joined.hasPrefix("…") else { return nil }
        return joined
    }
}

// MARK: - Ventana

private final class PalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Fila de la lista: número, comando en monoespaciada y etiqueta de origen.
private final class PaletteRow: NSView {
    let index: Int
    let candidate: CommandCandidate
    var onPick: ((CommandCandidate, NSEvent) -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")

    var isSelected = false { didSet { restyle() } }

    init(index: Int, candidate: CommandCandidate) {
        self.index = index
        self.candidate = candidate
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5

        label.font = Theme.font(size: 12)
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = "\(index + 1)  \(candidate.cmd)"
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        badge.font = Theme.font(size: 10)
        badge.textColor = Theme.dimFg
        badge.alignment = .right
        badge.stringValue = candidate.origin
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -8),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(lessThanOrEqualToConstant: 70),
        ])
        restyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func restyle() {
        layer?.backgroundColor = isSelected
            ? Theme.accent.withAlphaComponent(0.22).cgColor
            : NSColor.clear.cgColor
        label.textColor = isSelected ? Theme.fg : Theme.fg.withAlphaComponent(0.82)
    }

    override func mouseDown(with event: NSEvent) { onPick?(candidate, event) }
}

/// La paleta: campo de filtro arriba, lista de comandos y pie con las teclas.
final class CommandPaletteController: NSObject, NSTextFieldDelegate, NSWindowDelegate {

    /// Qué hacer con el comando elegido: el controller de la ventana decide.
    enum Action { case paste, run, bang, copy }

    private let panel = PalettePanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 320),
                                    styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
    private let field = NSTextField()
    private let listStack = NSStackView()
    private let scroll = NSScrollView()
    private let hint = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "")

    private var all: [CommandCandidate] = []
    private var rows: [PaletteRow] = []
    private var selection = 0
    private var onChoose: ((CommandCandidate, Action) -> Void)?
    private weak var host: NSWindow?

    override init() {
        super.init()
        buildUI()
    }

    private func buildUI() {
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hidesOnDeactivate = true
        panel.delegate = self

        let card = NSView(frame: panel.contentView!.bounds)
        card.autoresizingMask = [.width, .height]
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.layer?.borderWidth = 1
        panel.contentView = card

        field.font = Theme.font(size: 14)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.placeholderString = L.t("palette.filter")
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(field)

        listStack.orientation = .vertical
        listStack.spacing = 2
        listStack.alignment = .leading
        listStack.translatesAutoresizingMaskIntoConstraints = false

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = listStack
        scroll.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(scroll)

        empty.font = Theme.font(size: 12)
        empty.alignment = .center
        empty.stringValue = L.t("palette.empty")
        empty.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(empty)

        hint.font = Theme.font(size: 10)
        hint.alignment = .center
        hint.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(hint)

        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            field.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            field.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -8),
            listStack.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            empty.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            hint.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            hint.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            hint.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
        ])
        applyTheme()
    }

    private func applyTheme() {
        guard let card = panel.contentView else { return }
        card.layer?.backgroundColor = Theme.chromeBg.blended(withFraction: 0.35, of: Theme.bg)?.cgColor
            ?? Theme.bg.cgColor
        card.layer?.borderColor = Theme.accent.withAlphaComponent(0.45).cgColor
        field.textColor = Theme.fg
        hint.textColor = Theme.dimFg
        hint.stringValue = L.t("palette.hint")
        empty.textColor = Theme.dimFg
    }

    /// Abre la paleta sobre la ventana dada con los comandos que se ven.
    func show(over window: NSWindow, candidates: [CommandCandidate],
              onChoose: @escaping (CommandCandidate, Action) -> Void) {
        self.host = window
        self.onChoose = onChoose
        all = candidates
        applyTheme()
        field.stringValue = ""
        rebuild()

        let f = window.frame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: f.midX - size.width / 2,
                                     y: f.midY - size.height / 2 + 60))
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func close() {
        host?.removeChildWindow(panel)
        panel.orderOut(nil)
        host?.makeKeyAndOrderFront(nil)
    }

    /// Click fuera: se cierra sin pelearse por el foco (a diferencia de esc,
    /// que sí devuelve el teclado al terminal).
    func windowDidResignKey(_ notification: Notification) {
        guard panel.isVisible else { return }
        host?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private var filtered: [CommandCandidate] {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        // filtro por subsecuencia, como cualquier paleta que se precie
        return all.filter { c in
            var it = c.cmd.lowercased().makeIterator()
            var next = it.next()
            for ch in q {
                while let n = next, n != ch { next = it.next() }
                guard next != nil else { return false }
                next = it.next()
            }
            return true
        }
    }

    private func rebuild() {
        rows.forEach { $0.removeFromSuperview() }
        rows = filtered.enumerated().map { i, c in
            let row = PaletteRow(index: i, candidate: c)
            row.onPick = { [weak self] cand, event in
                let action: Action = event.modifierFlags.contains(.command) ? .run
                    : event.modifierFlags.contains(.option) ? .bang : .paste
                self?.choose(cand, action)
            }
            return row
        }
        rows.forEach { row in
            listStack.addView(row, in: .top)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -4).isActive = true
        }
        selection = 0
        empty.isHidden = !rows.isEmpty
        highlight()
    }

    private func highlight() {
        for (i, row) in rows.enumerated() { row.isSelected = (i == selection) }
        if rows.indices.contains(selection) {
            rows[selection].scrollToVisible(rows[selection].bounds)
        }
    }

    private func choose(_ c: CommandCandidate, _ action: Action) {
        close()
        onChoose?(c, action)
    }

    // MARK: - Teclado

    func controlTextDidChange(_ obj: Notification) { rebuild() }

    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            selection = min(selection + 1, max(rows.count - 1, 0)); highlight(); return true
        case #selector(NSResponder.moveUp(_:)):
            selection = max(selection - 1, 0); highlight(); return true
        case #selector(NSResponder.cancelOperation(_:)):
            close(); return true
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertLineBreak(_:)):
            guard rows.indices.contains(selection) else { return true }
            let mods = NSApp.currentEvent?.modifierFlags ?? []
            let action: Action = mods.contains(.command) ? .run
                : mods.contains(.option) ? .bang : .paste
            choose(rows[selection].candidate, action)
            return true
        case #selector(NSResponder.insertTab(_:)):
            // tab completa el filtro con el comando seleccionado
            if rows.indices.contains(selection) {
                field.stringValue = rows[selection].candidate.cmd
                rebuild()
            }
            return true
        default:
            // ⌘C copia el seleccionado sin cerrar la mano del teclado
            if commandSelector == #selector(NSText.copy(_:)), rows.indices.contains(selection) {
                choose(rows[selection].candidate, .copy)
                return true
            }
            return false
        }
    }
}
