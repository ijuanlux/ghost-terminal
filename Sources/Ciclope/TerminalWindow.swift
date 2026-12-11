import AppKit
import SwiftTerm

// Subclase para capturar el output crudo del shell (contexto para el cerebro)
// y aceptar ficheros arrastrados (escribe la ruta escapada, como Terminal.app).
final class CiclopeTerminalView: LocalProcessTerminalView {
    var onOutput: ((ArraySlice<UInt8>) -> Void)?
    weak var session: TerminalSession?
    /// Se dispara una vez cuando la vista ya tiene su ancho real (>420px): el
    /// replay del scrollback necesita el tamaño definitivo para no partir líneas.
    var onReady: (() -> Void)?

    private let ghostScroller = GhostScrollBar()
    /// LED de actividad en la esquina superior derecha: ámbar parpadeando
    /// mientras el comando de dentro trabaja, verde cuando terminó o te espera,
    /// azul cuando está quieto pero le corre un proceso por debajo.
    let activityDot = ActivityDot(size: 9)
    /// Añade al menú contextual lo que sabe la ventana (otras terminales...).
    var extraMenu: ((NSMenu) -> Void)?
    /// Etiquetas ✓/✗ de los bloques de comando junto a cada prompt.
    let blockGutter = BlockGutterView()
    /// Marco rojo del semáforo de producción.
    let prodFrame = ProdFrameView()
    private var gutterPending = false

    override func layout() {
        super.layout()
        if onReady != nil, bounds.width > 420 {
            let cb = onReady
            onReady = nil
            cb?()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        setupGhostScroller()
        setupActivityDot()
        disableMouseHijack()
        setupOverlays()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
        setupGhostScroller()
        setupActivityDot()
        disableMouseHijack()
        setupOverlays()
    }

    private func setupOverlays() {
        blockGutter.term = self
        blockGutter.frame = bounds
        blockGutter.autoresizingMask = [.width, .height]
        addSubview(blockGutter)
        prodFrame.frame = bounds
        prodFrame.autoresizingMask = [.width, .height]
        addSubview(prodFrame)
        // los bloques que siguen corriendo cuentan su tiempo
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if self.window != nil, self.session?.blocks.last?.exit == nil { self.blockGutter.needsDisplay = true }
        }
    }

    override func scrolled(source terminal: Terminal, yDisp: Int) {
        super.scrolled(source: terminal, yDisp: yDisp)
        blockGutter.needsDisplay = true
    }

    private func setupActivityDot() {
        addSubview(activityDot)
        NSLayoutConstraint.activate([
            activityDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            activityDot.topAnchor.constraint(equalTo: topAnchor, constant: 8),
        ])
    }


    // Selección como en cualquier app: con allowMouseReporting encendido,
    // SwiftTerm reenvía los arrastres a la app de dentro (claude, htop...) y
    // además barre la selección en cada linefeed/feed de output: imposible
    // marcar texto. Apagado, el botón izquierdo siempre selecciona en local y
    // la selección sobrevive al streaming. La rueda se sigue reenviando a las
    // apps con ratón (handleScroll) y con ⌥ el click sí les llega (monitor
    // del controller lo enciende solo durante ese evento).
    private func disableMouseHijack() {
        allowMouseReporting = false
    }

    private func setupGhostScroller() {
        // esconder el NSScroller legacy de SwiftTerm (gris, invisible en oscuro)
        DispatchQueue.main.async { [weak self] in
            self?.subviews.first { $0 is NSScroller }?.isHidden = true
        }
        ghostScroller.terminalView = self
        ghostScroller.translatesAutoresizingMaskIntoConstraints = false
        addSubview(ghostScroller)
        NSLayoutConstraint.activate([
            ghostScroller.trailingAnchor.constraint(equalTo: trailingAnchor),
            ghostScroller.topAnchor.constraint(equalTo: topAnchor),
            ghostScroller.bottomAnchor.constraint(equalTo: bottomAnchor),
            ghostScroller.widthAnchor.constraint(equalToConstant: 13),
        ])
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        onOutput?(slice)
        super.dataReceived(slice: slice)
        // las etiquetas siguen al texto, pero sin repintar en cada trozo
        if !gutterPending {
            gutterPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.gutterPending = false
                self?.blockGutter.needsDisplay = true
            }
        }
    }


    // MARK: - Scroll decente
    // El de SwiftTerm usa event.deltaY legacy: trunca los deltas fraccionales del
    // trackpad (a veces 0 → no se mueve) y con gestos rápidos salta páginas enteras.
    // Además ignora el mouse reporting y la pantalla alternativa.

    private var scrollAccumulator: CGFloat = 0
    /// Puntos de dedo acumulados para las apps que piden los eventos de ratón.
    private var mouseReportAccum: CGFloat = 0
    /// Puntos de dedo por click de rueda al reenviar a claude/htop, a velocidad
    /// 1; se divide por Prefs.scrollSpeed. Más alto = más lento.
    private static let mouseNotch: CGFloat = 22
    /// Cuánto cuenta la inercia (Magic Mouse / trackpad) en el scrollback: la
    /// fase de momentum es la que se va de las manos, así que pesa poco.
    private static let momentumDamp: CGFloat = 0.3

    /// Velocidad de scroll configurable en Ajustes (1 = nativa).
    private var scrollSpeed: CGFloat { CGFloat(max(0.15, min(3, Prefs.scrollSpeed))) }

    func handleScroll(with event: NSEvent) {
        let terminal = getTerminal()

        // 1) La app de dentro pide los eventos de ratón (htop, claude...): reenviar rueda
        // (equivale a mouseMode.sendButtonPress(), que es internal en SwiftTerm).
        // OJO: no mirar allowMouseReporting aquí: va apagado a propósito para
        // que los arrastres seleccionen en local, pero la rueda sí se reenvía.
        let reportsMouse: Bool
        switch terminal.mouseMode {
        case .off: reportsMouse = false
        default: reportsMouse = true
        }
        if reportsMouse {
            // OJO: aquí NO vale mandar un click de rueda por evento. El trackpad
            // escupe decenas de eventos diminutos por gesto y encima añade la
            // fase de inercia, así que un roce se convertía en un vuelo de
            // pantallas imposible de frenar. Se acumulan los puntos de dedo y se
            // manda un click cada mouseNotch, ignorando la inercia: al levantar
            // los dedos, para.
            if event.phase == .began { mouseReportAccum = 0 }
            if !event.momentumPhase.isEmpty { mouseReportAccum = 0; return }
            guard event.scrollingDeltaY != 0 else { return }

            var notches = 0
            if event.hasPreciseScrollingDeltas {
                if mouseReportAccum != 0,
                   (mouseReportAccum > 0) != (event.scrollingDeltaY > 0) {
                    mouseReportAccum = 0        // cambio de sentido: sin resaca
                }
                let notch = Self.mouseNotch / scrollSpeed
                mouseReportAccum += event.scrollingDeltaY
                notches = Int(mouseReportAccum / notch)
                mouseReportAccum -= CGFloat(notches) * notch
            } else {
                notches = Int(event.scrollingDeltaY.rounded())
            }
            guard notches != 0 else { return }

            let loc = convert(event.locationInWindow, from: nil)
            let cellW = max(1, frame.width / CGFloat(max(terminal.cols, 1)))
            let cellH = max(1, frame.height / CGFloat(max(terminal.rows, 1)))
            let col = max(0, min(terminal.cols - 1, Int(loc.x / cellW)))
            let row = max(0, min(terminal.rows - 1, Int((frame.height - loc.y) / cellH)))
            let button = notches > 0 ? 64 : 65   // rueda arriba / abajo
            for _ in 0..<min(abs(notches), 4) {
                terminal.sendEvent(buttonFlags: button, x: col, y: row)
            }
            return
        }

        // 2) Convertir el delta a líneas: preciso (trackpad) acumulando puntos,
        //    clásico (rueda de ratón) en pasos de 3 líneas
        let lineH = max(8, ceil(font.ascender - font.descender + font.leading))
        var lines = 0
        if event.hasPreciseScrollingDeltas {
            // puntos de dedo por línea: a menos velocidad, más recorrido por línea
            let perLine = lineH / scrollSpeed
            var delta = event.scrollingDeltaY
            if event.phase == .began { scrollAccumulator = 0 }
            // la inercia del Magic Mouse es lo que hacía imposible frenar
            if !event.momentumPhase.isEmpty { delta *= Self.momentumDamp }
            scrollAccumulator += delta
            lines = Int(scrollAccumulator / perLine)
            scrollAccumulator -= CGFloat(lines) * perLine
        } else {
            // rueda clásica con muescas: 3 líneas por click a velocidad 1
            let step = max(1, Int((3 * scrollSpeed).rounded()))
            lines = Int(event.scrollingDeltaY.rounded()) * step
        }
        guard lines != 0 else { return }

        // 3) Pantalla alternativa sin scrollback (vim, less): mandar flechas
        if terminal.isCurrentBufferAlternate {
            // en vim/less cada línea es una pulsación: la inercia aquí no pinta nada
            if !event.momentumPhase.isEmpty { scrollAccumulator = 0; return }
            let up = lines > 0
            let seq = terminal.applicationCursor
                ? (up ? "\u{1B}OA" : "\u{1B}OB")
                : (up ? "\u{1B}[A" : "\u{1B}[B")
            for _ in 0..<min(abs(lines), 6) { send(txt: seq) }
            return
        }

        // 4) Buffer normal: scrollback de toda la vida, suave
        if lines > 0 {
            scrollUp(lines: lines)
        } else {
            scrollDown(lines: -lines)
        }
    }

    // MARK: - Menú contextual (botón derecho)

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: L.t("menu.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "")
        let copyCmd = menu.addItem(withTitle: L.t("ctx.copyCmd"), action: #selector(ctxCopyCmd(_:)), keyEquivalent: "")
        copyCmd.target = self
        menu.addItem(withTitle: L.t("menu.paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "")
        let pasteCmd = menu.addItem(withTitle: L.t("menu.pasteJoined"), action: #selector(pasteJoined(_:)), keyEquivalent: "")
        pasteCmd.target = self
        menu.addItem(withTitle: L.t("menu.selectAll"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        let grab = menu.addItem(withTitle: L.t("menu.grabCommand"),
                                action: #selector(ctxGrabCommand(_:)), keyEquivalent: "")
        grab.target = self
        menu.addItem(.separator())
        addBlockItems(to: menu, event: event)
        extraMenu?(menu)
        menu.addItem(.separator())
        let clear = menu.addItem(withTitle: L.t("ctx.clear"), action: #selector(ctxClear(_:)), keyEquivalent: "")
        clear.target = self
        let finder = menu.addItem(withTitle: L.t("ctx.finder"), action: #selector(ctxFinder(_:)), keyEquivalent: "")
        finder.target = self
        return menu
    }

    // MARK: - Comandos partidos en varias líneas

    // Claude Code (y otras TUIs) pintan los comandos largos envueltos con
    // saltos de línea REALES e indentación: al copiarlos y pegarlos, el shell
    // ejecuta cada trozo por separado. Estos helpers los recomponen en una
    // sola línea.

    /// Une un texto multilínea en un comando de una línea: quita indentación,
    /// decoración de cajas de TUI (│ ⎿ ⏺ …) y el prompt inicial ($ / % / ❯),
    /// respeta las continuaciones con "\" y une los trozos con un espacio
    /// (Claude Code envuelve en los espacios, así que el espacio es el bueno).
    static func joinedCommand(_ text: String) -> String {
        var parts: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // decoración de caja de TUIs: nunca forma parte de un comando
            while let f = line.first, "│┃⎿⏺●○".contains(f) {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            // prompt copiado por accidente, solo en el primer trozo y solo con
            // espacio detrás ($HOME o %s de printf se quedan como están)
            if parts.isEmpty {
                for p in ["$ ", "% ", "❯ ", "> "] where line.hasPrefix(p) {
                    line = String(line.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            if line.hasSuffix("\\") {
                line = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty else { continue }
            parts.append(line)
        }
        return parts.joined(separator: " ")
    }

    /// Pega el portapapeles recompuesto como UNA línea, sin ejecutar nada
    /// (⌘⇧V y menú contextual): lo que Claude propone, listo en el prompt.
    @objc func pasteJoined(_ sender: Any?) {
        guard let raw = NSPasteboard.general.string(forType: .string) else { return }
        let cmd = Self.joinedCommand(raw)
        guard !cmd.isEmpty else { return }
        send(txt: cmd)
        window?.makeFirstResponder(self)
    }

    /// Copia la selección ya recompuesta en una línea, lista para pegar donde sea.
    @objc private func ctxCopyCmd(_ sender: Any?) {
        guard let sel = getSelection(), !sel.isEmpty else { return }
        let cmd = Self.joinedCommand(sel)
        guard !cmd.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(cmd, forType: .string)
    }

    @objc private func ctxGrabCommand(_ sender: Any?) {
        NSApp.sendAction(Selector(("grabCommand:")), to: NSApp.delegate, from: nil)
    }

    @objc private func ctxClear(_ sender: Any?) {
        send(txt: "\u{0C}")   // Ctrl+L: limpia sin ejecutar nada visible
    }

    @objc private func ctxFinder(_ sender: Any?) {
        let cwd = session?.currentDirectory ?? NSHomeDirectory()
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: cwd)
    }

    // MARK: - Drag & drop de ficheros

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
              !urls.isEmpty else { return false }

        // Todo fichero soltado escribe su ruta escapada en el PTY, estilo
        // Terminal.app: sirve igual para un comando del shell que para la app
        // de dentro (Claude Code lee la imagen desde la ruta).
        let paths = urls.map { Self.shellEscape($0.path) }.joined(separator: " ")
        send(txt: paths + " ")
        window?.makeFirstResponder(self)
        return true
    }

    /// Escapa una ruta al estilo Terminal.app: backslash delante de cada
    /// carácter especial, sin comillas.
    private static func shellEscape(_ path: String) -> String {
        let special: Set<Character> = [" ", "'", "\"", "\\", "(", ")", "[", "]", "{", "}",
                                       "$", "`", "!", "&", ";", "<", ">", "|", "*", "?",
                                       "~", "#", "%", "="]
        var out = ""
        for ch in path {
            if special.contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }
}

private final class ThinSplitView: NSSplitView {
    override var dividerColor: NSColor { Theme.divider }
    /// Zona de agarre GORDA con aspecto FINO: el divisor de 2px era casi
    /// imposible de pillar con el ratón (y peor con 3 o 4 paneles). Aquí el
    /// hit test usa 9px y drawDivider pinta solo la línea de 2px del centro.
    override var dividerThickness: CGFloat { 9 }

    // Con capa, AppKit por defecto NO repinta la vista al cambiar de tamaño:
    // estira el bitmap viejo. Los divisores dibujados en su sitio anterior se
    // quedaban como líneas fantasma (sobre todo tras cerrar un panel, girar el
    // cubo o redimensionar una cara escondida). Repintar siempre que cambie
    // la geometría.
    override init(frame: NSRect) {
        super.init(frame: frame)
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        layerContentsRedrawPolicy = .duringViewResize
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsDisplay = true
    }

    override func adjustSubviews() {
        super.adjustSubviews()
        needsDisplay = true
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        needsDisplay = true
    }

    override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        needsDisplay = true
    }

    override func setPosition(_ position: CGFloat, ofDividerAt dividerIndex: Int) {
        super.setPosition(position, ofDividerAt: dividerIndex)
        needsDisplay = true
    }

    override func drawDivider(in rect: NSRect) {
        Theme.bg.setFill()
        rect.fill()
        let line = isVertical
            ? NSRect(x: rect.midX - 1, y: rect.minY, width: 2, height: rect.height)
            : NSRect(x: rect.minX, y: rect.midY - 1, width: rect.width, height: 2)
        (hot ? Theme.accent.withAlphaComponent(0.8) : Theme.divider).setFill()
        line.fill()
    }

    /// Resaltado mientras se arrastra, para saber qué divisor se está moviendo.
    private var hot = false {
        didSet { if hot != oldValue { needsDisplay = true } }
    }

    override func mouseDown(with event: NSEvent) {
        // un mouseDown que llega hasta aquí es en un divisor: los terminales se
        // comen los suyos. Doble click = repartir el espacio a partes iguales.
        if event.clickCount == 2 { equalizeSubviews(); return }
        hot = true
        super.mouseDown(with: event)   // AppKit corre su bucle de arrastre aquí
        hot = false
    }

    /// Reparte el espacio disponible entre los paneles vivos a partes iguales.
    func equalizeSubviews() {
        let views = arrangedSubviews.filter { !isSubviewCollapsed($0) }
        guard views.count > 1 else { return }
        let total = (isVertical ? bounds.width : bounds.height)
            - dividerThickness * CGFloat(views.count - 1)
        guard total > 0 else { return }
        let each = total / CGFloat(views.count)
        var pos: CGFloat = 0
        for i in 0..<(views.count - 1) {
            pos += each
            setPosition(pos, ofDividerAt: i)
            pos += dividerThickness
        }
    }

    /// Fracciones (0-1) donde están los divisores, para persistir el layout.
    var dividerFractions: [Double] {
        let total = isVertical ? bounds.width : bounds.height
        guard total > 1, arrangedSubviews.count > 1 else { return [] }
        return arrangedSubviews.dropLast().map { v in
            Double((isVertical ? v.frame.maxX : v.frame.maxY) / total)
        }
    }

    func applyDividerFractions(_ fractions: [Double]) {
        let total = isVertical ? bounds.width : bounds.height
        guard total > 1, arrangedSubviews.count > 1 else { return }
        for (i, f) in fractions.enumerated() where i < arrangedSubviews.count - 1 {
            setPosition(CGFloat(f) * total, ofDividerAt: i)
        }
    }
}

// Ventana principal: terminal grande + columna izquierda y fila superior de
// paneles extra. ⌘T añade panel a la izquierda; los paneles se arrastran por su
// barra para moverse entre izquierda/arriba o desancharse a ventana propia.
final class TerminalWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate {

    private var rootSplit: ThinSplitView!    // [izquierda | centro]
    private var centerSplit: ThinSplitView!  // [arriba / principal]
    private var mainPair: ThinSplitView!     // [principal | división central]
    private var leftStack: ThinSplitView?    // paneles apilados
    private var topRow: ThinSplitView?       // paneles en fila
    private var mainContainer: NSView!
    /// Barra del terminal principal (título + ⤢ + ✕): solo se enseña cuando hay
    /// paneles, para que en modo 3-4 paneles TODOS tengan su aspa.
    private var mainGrip: GripBar!
    private var mainTopConstraint: NSLayoutConstraint?
    /// Contenedor a pantalla completa donde vive el panel maximizado (⌘⇧↩).
    private let zoomHost = NSView()
    private var zoomState: (view: NSView, parent: ThinSplitView, index: Int, fractions: [Double])?
    private var sidebar: TabSidebarView!

    private var tabs: [TerminalSession] = []
    private var activeIndex = 0
    private var archiveExpanded = false
    private var sidePanes: [TerminalPane] = []
    private var cyclops: CyclopsView!
    private var bubble: BubbleView!
    /// Ghost preguntando por los `! comandos` de Claude (su bocadillo grande).
    private var runOffer: RunOfferBar!
    /// Las dos cadenas del fantasma (0 = izquierda, 1 = derecha): cada una con
    /// su capa estirada y el enlace de contexto que representa.
    private var chainOverlays: [ChainOverlay] = []
    /// La info llegando a la terminal destino (chorro de bits + marco encendido).
    private var arrivalOverlay: ArrivalOverlay!
    private var links: [Int: GhostLink] = [:]
    /// Punta de la cadena mientras la arrastras (coordenadas del content view).
    private var chainCursor: (slot: Int, p: CGPoint)?
    /// Cadenas por las que está viajando contexto ahora mismo (el hook acaba
    /// de inyectarlo), con una ficha por cadena para que un viaje nuevo alargue
    /// el efecto en vez de cortarlo.
    private var carrying: [Int: UUID] = [:]
    private var lastArrival: [String: Date] = [:]
    private weak var offerSession: TerminalSession?
    private let ghost = Ghost()
    private var mouseMonitor: Any?
    private var scrollMonitor: Any?
    private var keyMonitor: Any?
    private var talkKeyMonitor: Any?
    private var talkTarget: TerminalSession?
    private var wantsListen = false
    private var listeningByKey = false
    private var optionMouseMonitor: Any?
    private var browserPanes: [BrowserPane] = []
    private let palette = CommandPaletteController()
    private var fontSize: CGFloat = Prefs.fontSize
    private let dropHint = DropHintView()
    /// Contenedor que se está arrastrando por su barra (atenuado).
    private weak var liftedView: NSView?
    private let faceBadge = FaceBadge(frame: NSRect(x: 0, y: 0, width: 120, height: 20))
    private var cubeObserver: Any?
    var onClose: ((TerminalWindowController) -> Void)?

    convenience init(greet: Bool, adopting session: TerminalSession? = nil) {
        let rect = NSRect(x: 0, y: 0, width: 980, height: 640)
        let window = GhostWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        self.init(window: window)

        window.title = "ghost"
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.bg
        window.minSize = NSSize(width: 480, height: 300)
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()

        let content = NSView(frame: rect)
        content.wantsLayer = true
        content.layer?.backgroundColor = Theme.bg.cgColor
        window.contentView = content

        setupSidebar(in: content)
        setupSplits(in: content)
        addTab(session: session ?? TerminalSession(fontSize: Prefs.fontSize, banner: greet && Prefs.showBanner))
        setupCyclops(in: content)
        setupDropHint(in: content)
        setupFaceBadge(in: content)
    }

    // MARK: - Chapa de la cara del cubo

    private func setupFaceBadge(in content: NSView) {
        faceBadge.autoresizingMask = [.minXMargin, .minYMargin]
        content.addSubview(faceBadge, positioned: .above, relativeTo: nil)
        faceBadge.onClick = { [weak self] v in self?.faceMenu(from: v) }
        cubeObserver = NotificationCenter.default.addObserver(forName: Cube.changed, object: nil,
                                                              queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshFaceBadge() }
        }
        refreshFaceBadge()
    }

    func refreshFaceBadge() {
        guard let content = window?.contentView else { return }
        var p: Cube.Plate
        if let i = Cube.shared.slot(of: self) {
            p = Cube.shared.plate(i)
        } else {
            // aún fuera del cubo (la primera ventana entra al primer giro)
            p = Cube.shared.plate(0)
            p.title = L.isEN ? "name this face" : "nombrar cara"
            p.ticket = nil
            p.tint = Theme.accent
        }
        let w = faceBadge.show(p)
        faceBadge.frame = NSRect(x: content.bounds.width - w - 14, y: content.bounds.height - 27,
                                 width: w, height: 20)
    }

    func flashFaceBadge() {
        refreshFaceBadge()
        faceBadge.flash()
    }

    private func faceMenu(from v: NSView) {
        let menu = NSMenu()
        let name = NSMenuItem(title: L.t("menu.cubeName"), action: #selector(renameFace(_:)), keyEquivalent: "")
        name.target = self
        menu.addItem(name)
        if let i = Cube.shared.slot(of: self), let t = Cube.shared.ticket(of: i) {
            let open = NSMenuItem(title: (L.isEN ? "Open " : "Abrir ") + t, action: #selector(openFaceTicket(_:)),
                                  keyEquivalent: "")
            open.target = self
            menu.addItem(open)
        }
        menu.addItem(.separator())
        let cube = NSMenuItem(title: L.t("menu.cubeOverview"), action: #selector(showCube(_:)), keyEquivalent: "")
        cube.target = self
        menu.addItem(cube)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: v)
    }

    @objc func renameFace(_ sender: Any?) { Cube.shared.promptRename(self) }
    @objc func openFaceTicket(_ sender: Any?) {
        guard let i = Cube.shared.slot(of: self) else { NSSound.beep(); return }
        Cube.shared.openTicket(of: i)
    }
    @objc private func showCube(_ sender: Any?) { Cube.shared.showOverview() }

    /// "⬡ Acme · " delante del aviso cuando hay varias caras o la tuya
    /// tiene nombre: el aviso dice en qué cara del cubo está la terminal.
    private var facePrefix: String {
        guard let i = Cube.shared.slot(of: self),
              Cube.shared.faceCount > 1 || Cube.shared.isNamed(self) else { return "" }
        return "⬡ " + Cube.shared.title(i) + " · "
    }

    // MARK: - Layout

    private func setupSidebar(in content: NSView) {
        sidebar = TabSidebarView(frame: NSRect(x: 8, y: 8, width: 150,
                                               height: content.bounds.height - 42))
        sidebar.autoresizingMask = [.height]
        sidebar.isHidden = true
        content.addSubview(sidebar)

        sidebar.onSelect = { [weak self] i in self?.selectTab(i) }
        sidebar.onCloseTab = { [weak self] i in self?.closeTab(i) }
        sidebar.onMove = { [weak self] from, to in self?.moveTab(from: from, to: to) }
        sidebar.onDragBegan = { [weak self] i in self?.beginTabDragGhost(i) }
        sidebar.onDragMoved = { [weak self] point in
            guard let self, let content = self.window?.contentView else { return }
            self.moveTabDragGhost(to: point)
            if self.pointOverSidebar(point) {
                self.dropHint.hide()
            } else {
                self.showDropHint(self.dropZone(for: point), in: content)
            }
        }
        // el hint se esconde caiga donde caiga: soltando dentro de la sidebar
        // (reordenar, archivar, el margen de 20px) no pasa por onDropBeyond y
        // el recuadro se quedaba pintado como un split fantasma
        sidebar.onDragFinished = { [weak self] in
            self?.dropHint.hide()
            self?.endTabDragGhost()
        }
        sidebar.onDropBeyond = { [weak self] i, point in
            self?.dropHint.hide()
            self?.tabDropped(i, at: point)
        }
        sidebar.onRename = { [weak self] i, name in
            guard let self, self.tabs.indices.contains(i) else { return }
            self.tabs[i].customName = name.isEmpty ? nil : name
            self.refreshSidebar()
        }
        sidebar.onColor = { [weak self] i, hex in
            guard let self, self.tabs.indices.contains(i) else { return }
            self.tabs[i].tabColor = hex
            self.refreshSidebar()
        }
        sidebar.onToggleArchive = { [weak self] in
            guard let self else { return }
            self.archiveExpanded.toggle()
            self.refreshSidebar()
        }
        sidebar.onArchiveTab = { [weak self] i in self?.archiveTab(i) }
        sidebar.onRestoreArchived = { [weak self] id in self?.restoreArchived(id) }
        sidebar.onDeleteArchived = { [weak self] id in self?.deleteArchived(id) }
    }

    private func setupSplits(in content: NSView) {
        rootSplit = ThinSplitView(frame: NSRect(x: 8, y: 8,
                                                width: content.bounds.width - 16,
                                                height: content.bounds.height - 42))
        rootSplit.autoresizingMask = [.width, .height]
        rootSplit.isVertical = true
        rootSplit.dividerStyle = .thin
        rootSplit.delegate = self

        centerSplit = ThinSplitView(frame: rootSplit.bounds)
        centerSplit.isVertical = false
        centerSplit.dividerStyle = .thin
        centerSplit.delegate = self

        mainPair = ThinSplitView(frame: rootSplit.bounds)
        mainPair.isVertical = true
        mainPair.dividerStyle = .thin
        mainPair.delegate = self

        mainContainer = NSView()
        setupMainGrip()
        mainPair.addArrangedSubview(mainContainer)
        centerSplit.addArrangedSubview(mainPair)
        rootSplit.addArrangedSubview(centerSplit)
        content.addSubview(rootSplit)

        zoomHost.wantsLayer = true
        zoomHost.layer?.backgroundColor = Theme.bg.cgColor
        zoomHost.frame = rootSplit.frame
        zoomHost.autoresizingMask = [.width, .height]
        zoomHost.isHidden = true
        content.addSubview(zoomHost, positioned: .above, relativeTo: rootSplit)
    }

    /// El terminal principal también lleva barra con título, ⤢ y ✕ en cuanto
    /// hay paneles: era el único hueco sin aspa, así que en modo 3-4 paneles no
    /// había manera de cerrarlo ni de moverlo con el ratón.
    private func setupMainGrip() {
        mainGrip = GripBar()
        mainGrip.translatesAutoresizingMaskIntoConstraints = false
        mainGrip.isHidden = true
        mainContainer.addSubview(mainGrip)
        NSLayoutConstraint.activate([
            mainGrip.topAnchor.constraint(equalTo: mainContainer.topAnchor),
            mainGrip.leadingAnchor.constraint(equalTo: mainContainer.leadingAnchor),
            mainGrip.trailingAnchor.constraint(equalTo: mainContainer.trailingAnchor),
            mainGrip.heightAnchor.constraint(equalToConstant: 26),
        ])
        mainGrip.onClose = { [weak self] in
            guard let self else { return }
            self.closeTab(self.activeIndex)
        }
        mainGrip.onZoom = { [weak self] in
            guard let self else { return }
            self.toggleZoom(self.mainContainer)
        }
        mainGrip.menuProvider = { [weak self] in self?.paneMenu(for: nil) }
        mainGrip.onDrag = { [weak self] phase, point in
            self?.handleGripDrag(pane: nil, phase: phase, screenPoint: point)
        }
    }

    /// Alto que le roba la barra al terminal principal (0 cuando está oculta).
    private var mainTopInset: CGFloat { mainGrip.isHidden ? 2 : 26 }

    // MARK: - Pestañas

    @discardableResult
    func addTab(session: TerminalSession? = nil) -> TerminalSession {
        let s = session ?? TerminalSession(fontSize: fontSize, banner: Prefs.showBanner)
        wire(s)
        tabs.append(s)
        selectTab(tabs.count - 1)
        return s
    }

    private func wire(_ s: TerminalSession) {
        wireMenu(s)
        s.onTitleChange = { [weak self, weak s] _ in
            guard let self, let s else { return }
            if self.tabs.indices.contains(self.activeIndex), self.tabs[self.activeIndex] === s {
                self.window?.title = s.displayName
            }
            self.refreshSidebar()
        }
        s.onActivity = { [weak self] in self?.refreshSidebar() }
        s.onEnvChanged = {
            ProdGuard.shared.evaluate((NSApp.delegate as? AppDelegate)?.allSessions ?? [])
        }
        s.onActivityChanged = { [weak self, weak s] old, new in
            guard let self, let s else { return }
            self.sessionChangedState(s, from: old, to: new)
        }
        s.onCommandFinished = { [weak self, weak s] cmd, exit in
            guard let self, let s else { return }
            // el guardián tiene preferencia: si vigilaba ESTE comando, su
            // veredicto ya cuenta lo que ha pasado y no hace falta otro aviso
            if self.ghost.watchdogVerdict(session: s, command: cmd, exit: exit) {
                if !NSApp.isActive {
                    GhostAlertCenter.shared.show(kind: exit == 0 ? .done : .failed,
                                                 title: L.t(exit == 0 ? "alert.watchOk" : "alert.watchFailed"),
                                                 body: Ghost.shorten(cmd, 60)) { [weak self, weak s] in
                        if let self, let s { self.reveal(s) }
                    }
                }
                return
            }
            self.alertIfAway(s, cmd: cmd, exit: exit)
        }
        s.onExited = { [weak self, weak s] _ in
            guard let self, let s, let i = self.tabs.firstIndex(where: { $0 === s }) else { return }
            self.closeTab(i, terminateProcess: false)
        }
    }

    // MARK: - Ghost mira lo que pasa

    private func sessionChangedState(_ s: TerminalSession, from old: ActivityState, to new: ActivityState) {
        if s === focusedSession() { ghost.mirror(new) }
        linkSourceSettled(s, from: old, to: new)

        // Claude acaba el turno dejándote un `! comando`: se ofrece con botones
        // te pones a hablar con Claude en vez de usar la barra: sobra. Si ya
        // pulsaste algo, el que curra es el comando que tú lanzaste: se queda
        if new == .working, s === offerSession, !runOffer.touched { runOffer.hide() }
        if new == .attention, s.isClaude {
            offerRun(in: s)
            ChangesWindow.turnEnded(s)
        }
        if new == .asking, old != .asking, s.isClaude {
            GhostVoice.claudeAsking(s, face: Cube.shared.slot(of: self).flatMap {
                Cube.shared.faceCount > 1 || Cube.shared.isNamed(self) ? Cube.shared.title($0) : nil } ?? "")
        }

        // Guardia sobre una sesión de Claude: lo que se vigila es el TURNO, no
        // el proceso (claude no termina nunca). En cuanto para, aviso y a otra
        // cosa: la guardia se levanta sola.
        if ghost.watched === s, s.runningCommand != nil,
           new == .asking || new == .attention, old == .working || old == .background {
            ghost.stopWatching()
            ghost.face(.party, for: 4)
            ghost.say(String(format: L.t("watch.ok"), s.displayName))
            if !isWatching(s) {
                GhostAlertCenter.shared.show(kind: new == .asking ? .asking : .done,
                                             title: L.t("alert.watchOk"),
                                             body: facePrefix + s.displayName + " · " + Ghost.shorten(s.runningLabel, 40)) { [weak self, weak s] in
                    if let self, let s { self.reveal(s) }
                }
            }
        }

        // Te está pidiendo permiso y tú no estás delante: eso sí merece salir
        // de la ventana, dure lo que dure el comando.
        // Claude parado esperándote es EL aviso que importa: sale aunque estés
        // en la app, siempre que no estés mirando esa terminal.
        if new == .asking, old != .asking, !isWatching(s) {
            GhostAlertCenter.shared.show(kind: .asking,
                                         title: s.isClaude ? L.t("alert.claudeAsking") : L.t("alert.asking"),
                                         body: facePrefix + s.displayName + " · " + Ghost.shorten(s.runningLabel, 40)) { [weak self, weak s] in
                if let self, let s { self.reveal(s) }
            }
        }
        // Una TUI larga (claude) que se queda quieta: ha terminado su turno.
        // Turno terminado de una TUI (claude sobre todo). Solo cuenta si el
        // programa sigue vivo: si acaba de morir, del aviso se encarga
        // onCommandFinished y si no saldrían dos por lo mismo.
        if new == .attention, old == .working, s.runningCommand != nil,
           !NSApp.isActive, s.workingRunLength >= Prefs.alertAfterSeconds {
            GhostAlertCenter.shared.show(kind: .done,
                                         title: s.isClaude ? L.t("alert.claudeDone") : L.t("alert.done"),
                                         body: facePrefix + s.displayName + " · " + Ghost.shorten(s.runningLabel, 40)) { [weak self, weak s] in
                if let self, let s { self.reveal(s) }
            }
        }
    }

    /// ¿Estás mirando ESA terminal ahora mismo? (app delante, ventana con el
    /// foco y esa sesión a la vista). Si no, un aviso está justificado.
    private func isWatching(_ s: TerminalSession) -> Bool {
        guard NSApp.isActive, window?.isKeyWindow == true else { return false }
        if let pane = sidePanes.first(where: { $0.session === s }) { return pane.session.view.window != nil }
        return tabs.indices.contains(activeIndex) && tabs[activeIndex] === s
    }

    /// Un comando de shell ha terminado mientras estabas en otra cosa.
    private func alertIfAway(_ s: TerminalSession, cmd: String, exit: Int) {
        guard !NSApp.isActive, s.lastRunDuration >= Prefs.alertAfterSeconds else { return }
        GhostAlertCenter.shared.show(kind: exit == 0 ? .done : .failed,
                                     title: L.t(exit == 0 ? "alert.done" : "alert.failed"),
                                     body: facePrefix + Ghost.shorten(cmd, 60)) { [weak self, weak s] in
            if let self, let s { self.reveal(s) }
        }
    }

    // MARK: - El cajón (click en Ghost)

    /// Le han soltado ficheros o texto encima: al cajón.
    private func stash(_ items: [StashItem]) {
        GhostStash.push(items)
        ghost.face(.party, for: 2)
        let n = items.count
        ghost.say(n == 1 ? Ghost.shorten(items[0].label, 40)
                         : String(format: L.t("stash.tookN"), n))
    }

    /// Click en Ghost: abre el cajón junto a él y lo que elijas se escribe en
    /// la terminal con el foco. Nada de portapapeles de por medio.
    private func openStash() {
        let items = GhostStash.items
        if !links.isEmpty {
            // con cadena puesta, el click es para soltarlas (el cajón sigue abajo)
            let menu = NSMenu()
            for slot in links.keys.sorted() {
                guard let l = links[slot] else { continue }
                let title = String(format: L.t("link.cut"), l.source.displayName)
                    + (links.count > 1 ? " · " + L.t(slot == 0 ? "link.left" : "link.right") : "")
                menu.addItem(ClosureMenuItem(title: title) { [weak self] in self?.cutLink(slot, say: true) })
            }
            if links.count > 1 {
                menu.addItem(ClosureMenuItem(title: L.t("link.cutAll")) { [weak self] in self?.cutAllLinks(say: true) })
            }
            menu.addItem(ClosureMenuItem(title: L.t("link.resync")) { [weak self] in
                self?.links.values.forEach { $0.sync() }
            })
            if !items.isEmpty {
                menu.addItem(.separator())
                for (i, item) in items.enumerated() {
                    let entry = menu.addItem(withTitle: item.label, action: #selector(stashPicked(_:)), keyEquivalent: "")
                    entry.target = self
                    entry.tag = i
                }
            }
            menu.popUp(positioning: nil, at: NSPoint(x: cyclops.frame.midX - 40, y: cyclops.frame.maxY),
                       in: window?.contentView)
            return
        }
        guard !items.isEmpty else {
            ghost.say(L.t("stash.empty"))
            return
        }
        let menu = NSMenu()
        menu.addItem(withTitle: L.t("stash.title"), action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        for (i, item) in items.enumerated() {
            let entry = menu.addItem(withTitle: item.label, action: #selector(stashPicked(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = i
        }
        menu.addItem(.separator())
        let clear = menu.addItem(withTitle: L.t("stash.clear"), action: #selector(stashCleared), keyEquivalent: "")
        clear.target = self

        let origin = NSPoint(x: cyclops.frame.midX - 40, y: cyclops.frame.maxY)
        menu.popUp(positioning: nil, at: origin, in: window?.contentView)
    }

    @objc private func stashPicked(_ sender: NSMenuItem) {
        let items = GhostStash.items
        guard items.indices.contains(sender.tag) else { return }
        let item = items[sender.tag]
        (focusedSession() ?? tabs.first)?.send(item.payload + " ")
        if let s = focusedSession() { window?.makeFirstResponder(s.view) }
        // lo usado sube arriba del todo
        GhostStash.push([item])
    }

    @objc private func stashCleared() {
        GhostStash.clear()
        ghost.say(L.t("stash.cleared"))
    }

    // MARK: - El guardián (soltar a Ghost sobre un panel)

    /// Soltar a Ghost encima de una terminal: se queda de guardia sobre lo que
    /// esté corriendo ahí. Si el comando se cae, te lo cuenta. Soltarlo en un
    /// hueco vacío (o sobre la misma que ya vigilaba) levanta la guardia.
    private func ghostDropped(at screenPoint: NSPoint) {
        guard let window, window.frame.contains(screenPoint) else { return }
        let wp = window.convertPoint(fromScreen: screenPoint)

        var candidates: [TerminalSession] = sidePanes.map { $0.session }
        if tabs.indices.contains(activeIndex) { candidates.append(tabs[activeIndex]) }

        guard let target = candidates.first(where: { s in
            guard s.view.window === window else { return false }
            return s.view.convert(s.view.bounds, to: nil).contains(wp)
        }) else { return }

        if ghost.watched === target {
            ghost.stopWatching()
            ghost.say(L.t("watch.off"))
            return
        }
        guard let cmd = target.runningCommand, !cmd.isEmpty else {
            ghost.face(.sleepy, for: 3)
            ghost.say(L.t("watch.nothing"))
            return
        }
        ghost.watch(target, command: cmd)
        ghost.say(target.isClaude
                  ? String(format: L.t("watch.claudeOn"), target.displayName)
                  : String(format: L.t("watch.on"), Ghost.shorten(cmd)))
    }

    /// Sesión con el foco ahora mismo (la usan los hooks de prueba).
    func currentSession() -> TerminalSession? { focusedSession() }

    /// Le hace decir algo al fantasma de esta ventana.
    func ghostSays(_ text: String) { ghost.say(text) }
    func ghostFace(_ f: CyclopsView.Face, for seconds: TimeInterval) { ghost.face(f, for: seconds) }

    // MARK: - Hablarle al fantasma

    /// Empiezas a hablarle (mantenido sobre él o ⌃⌥Espacio).
    func startListening() {
        guard !wantsListen, !GhostEars.shared.listening else { return }
        wantsListen = true
        talkTarget = focusedSession()
        GhostEars.shared.authorize { [weak self] ok, why in
            guard let self else { return }
            guard ok else {
                self.wantsListen = false
                self.ghost.face(.error, for: 4)
                self.ghost.say(why ?? "", holdFor: 8)
                return
            }
            // la primera vez el permiso tarda: si ya soltaste, nada
            guard self.wantsListen else { return }
            let ears = GhostEars.shared
            ears.onLevel = { [weak self] l in self?.cyclops.listenLevel = l }
            ears.onPartial = { [weak self] t in
                guard let self, self.ghost.listening else { return }
                self.ghost.say(t.isEmpty ? "…" : t, holdFor: 30)
            }
            if let why = ears.start() {
                self.wantsListen = false
                self.ghost.face(.error, for: 4)
                self.ghost.say(why, holdFor: 6)
                return
            }
            self.ghost.listening = true
            self.ghost.say(T("te escucho…", "listening…"), holdFor: 30)
        }
    }

    /// Sueltas: entrega lo que ha entendido.
    func stopListening() {
        wantsListen = false
        guard GhostEars.shared.listening else { return }
        GhostEars.shared.stop { [weak self] text in self?.heard(text) }
    }

    private func heard(_ text: String) {
        ghost.listening = false
        cyclops.listenLevel = 0
        guard !text.isEmpty else {
            cyclops.play(.shake, for: 1.1)
            ghost.say(T("no te he oído", "I didn't catch that"), holdFor: 3)
            return
        }
        if let act = GhostHeard.act(for: text) {
            reactTo(act)
            return
        }
        guard let s = talkTarget ?? focusedSession() else {
            cyclops.play(.shake, for: 1.1)
            ghost.say(T("¿a qué terminal se lo escribo?", "which terminal should I type it in?"), holdFor: 4)
            return
        }
        var (body, send) = GhostHeard.splitSend(text)
        if !s.isClaude { body = GhostHeard.forShell(body) }
        // en producción el Enter lo das tú, siempre
        if send, let why = ProdGuard.shared.reason(for: s) {
            send = false
            ghost.say(T("escrito, pero en prod el Enter lo das tú (\(why))",
                        "typed, but in prod you press Enter (\(why))"), holdFor: 6)
        } else {
            ghost.say("«\(Ghost.shorten(body, 60))»" + (send ? " ⏎" : ""), holdFor: 4)
        }
        guard !body.isEmpty || send else { return }
        s.send(body + (send ? "\r" : ""))
        cyclops.play(.nod, for: 1.2)
        window?.makeFirstResponder(s.view)
    }

    /// Hook de prueba (CICLOPE_TEST_TALK): finge que le hablas, sin micro,
    /// y vuelca la ventana escuchando y reaccionando.
    func debugTalk(_ text: String, snapPrefix: String) {
        func snap(_ tag: String) {
            guard let v = window?.contentView?.superview,
                  let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            let out = "\(snapPrefix)-\(tag).png"
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            print("TALK snap \(out)"); fflush(stdout)
        }
        talkTarget = focusedSession()
        ghost.listening = true
        ghost.say(T("te escucho…", "listening…"), holdFor: 30)
        var n = 0
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            n += 1
            self.cyclops.listenLevel = 0.45 + 0.55 * abs(sin(CGFloat(n) * 0.35))
            if n == 15 { self.ghost.say(String(text.prefix(text.count / 2)) + "…", holdFor: 30) }
            if n == 30 { snap("listen") }
            if n == 32 {
                t.invalidate()
                self.heard(text)
                print("TALK heard \(text) act=\(String(describing: GhostHeard.act(for: text))) send=\(GhostHeard.splitSend(text))"); fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { snap("react") }
            }
        }
    }

    private func reactTo(_ act: GhostHeard.Act) {
        let name = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        switch act {
        case .hello:
            cyclops.play(.hop, for: 1.2)
            ghost.face(.party, for: 3)
            ghost.say(T("¡buu! hola, \(name)", "boo! hi, \(name)"), holdFor: 4)
        case .hop:
            cyclops.play(.hop, for: 1.4)
        case .flip:
            cyclops.play(.flip, for: 1.4)
        case .sleep:
            ghost.face(.sleepy, for: 6)
            ghost.say("zzz…", holdFor: 4)
        case .party:
            ghost.face(.party, for: 4)
            cyclops.play(.hop, for: 1.6)
        case .think:
            ghost.face(.thinking, for: 3)
        case .spook:
            cyclops.spook()
            ghost.face(.error, for: 2)
            ghost.say(T("¡BUUUU!", "BOOOO!"), holdFor: 3)
        case .yes:
            cyclops.play(.nod, for: 1.2)
        case .no:
            cyclops.play(.shake, for: 1.1)
        case .thanks:
            cyclops.play(.nod, for: 1.2)
            ghost.say(T("de nada 👻", "you're welcome 👻"), holdFor: 3)
        }
    }

    /// Todas las sesiones vivas de esta ventana (pestañas + paneles).
    var allSessions: [TerminalSession] {
        tabs + sidePanes.map { $0.session }
    }

    /// Trae al frente la terminal de la que hablaba un aviso.
    func reveal(_ s: TerminalSession) {
        // si vive en una cara escondida del cubo, primero se gira hasta ella
        if window?.isVisible != true, Cube.shared.slot(of: self) != nil {
            Cube.shared.bringToFront(self) { [weak self] in self?.revealNow(s) }
            return
        }
        revealNow(s)
    }

    private func revealNow(_ s: TerminalSession) {
        window?.makeKeyAndOrderFront(nil)
        if let i = tabs.firstIndex(where: { $0 === s }) {
            selectTab(i)
            window?.makeFirstResponder(s.view)
        } else if let pane = sidePanes.first(where: { $0.session === s }) {
            pane.focus()
        }
        s.userTyped()   // el aviso ya está visto
    }

    func selectTab(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        activeIndex = i
        // ojo: no barrer mainGrip, que vive en mainContainer y no es de la pestaña
        mainContainer.subviews.forEach { if $0 !== mainGrip { $0.removeFromSuperview() } }
        let tv = tabs[i].view
        tv.removeFromSuperview()
        tv.translatesAutoresizingMaskIntoConstraints = false
        mainContainer.addSubview(tv)
        let top = tv.topAnchor.constraint(equalTo: mainContainer.topAnchor, constant: mainTopInset)
        mainTopConstraint = top
        NSLayoutConstraint.activate([
            top,
            tv.leadingAnchor.constraint(equalTo: mainContainer.leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: mainContainer.trailingAnchor),
            tv.bottomAnchor.constraint(equalTo: mainContainer.bottomAnchor),
        ])
        window?.title = tabs[i].displayName
        window?.makeFirstResponder(tv)
        refreshSidebar()
        tabs[i].resumeIfPending()
        ghost.mirror(tabs[i].activity)
    }

    func closeTab(_ i: Int, terminateProcess: Bool = true) {
        guard tabs.indices.contains(i) else { return }
        let s = tabs[i]
        s.onExited = nil
        if terminateProcess { s.terminate() }
        tabs.remove(at: i)
        if tabs.isEmpty {
            // quedan paneles vivos: el primero se promociona a terminal
            // principal en vez de cerrar la ventana entera con ellos dentro
            if let pane = sidePanes.first {
                sidePanes.removeAll { $0 === pane }
                detachFromSplit(pane)
                let ps = pane.session
                ps.view.removeFromSuperview()
                addTab(session: ps)
                return
            }
            window?.close()
            return
        }
        // clamp a 0: cerrar la pestaña 0 estando activa daba -1 y selectTab(-1)
        // fallaba en silencio → sidebar desincronizada y cierres rotos después
        selectTab(max(0, min(activeIndex >= i ? activeIndex - 1 : activeIndex, tabs.count - 1)))
    }

    // MARK: - Archivo de terminales

    /// Congela la pestaña: snapshot al archivo (con su .log de scrollback) y
    /// se cierra el shell. Desaparece del día a día pero se puede restaurar.
    /// Visualmente, una foto de la pestaña vuela encogiéndose hasta la barra
    /// de archivo, que destella al recibirla.
    func archiveTab(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        let flight = tabFlightSnapshot(i)        // antes de cerrar: luego no está en pantalla
        SessionArchive.add(tabs[i].snapshot())   // antes de matar el shell
        closeTab(i)
        guard window != nil else { return }
        refreshSidebar()
        if let (img, from) = flight, let content = window?.contentView,
           let barWin = sidebar.archiveBarWindowFrame {
            fly(image: img, from: from, to: content.convert(barWin, from: nil)) { [weak self] in
                self?.sidebar.flashArchiveBar()
            }
        }
    }

    func archiveActiveTab() { archiveTab(activeIndex) }

    /// Revive una sesión archivada como pestaña nueva, con su scrollback,
    /// cwd, historial y memoria de Ghost. Sale del archivo. La celda archivada
    /// vuela creciendo hasta el contenedor principal mientras se desvanece.
    func restoreArchived(_ id: String) {
        let flight = sidebar.archivedCellSnapshot(id: id)
            ?? sidebar.archiveBarWindowFrame.map { (Self.flightCard(size: $0.size), $0) }
        guard let entry = SessionArchive.remove(id: id),
              let info = TerminalSession.restoreInfo(from: entry) else {
            refreshSidebar()   // otra ventana se la llevó antes: refrescar y ya
            return
        }
        addTab(session: TerminalSession(fontSize: fontSize, restore: info))
        if let (img, fromWin) = flight, let content = window?.contentView {
            fly(image: img, from: content.convert(fromWin, from: nil),
                to: content.convert(mainContainer.bounds, from: mainContainer))
        }
    }

    /// Foto de la pestaña i para el vuelo de archivado: el terminal entero si
    /// es la activa (la que se ve), o su celda de la sidebar si está de fondo.
    private func tabFlightSnapshot(_ i: Int) -> (NSImage, NSRect)? {
        guard let content = window?.contentView else { return nil }
        if i == activeIndex, mainContainer.window != nil,
           mainContainer.bounds.width > 0, mainContainer.bounds.height > 0,
           let rep = mainContainer.bitmapImageRepForCachingDisplay(in: mainContainer.bounds) {
            mainContainer.cacheDisplay(in: mainContainer.bounds, to: rep)
            let img = NSImage(size: mainContainer.bounds.size)
            img.addRepresentation(rep)
            return (img, content.convert(mainContainer.bounds, from: mainContainer))
        }
        if let (img, winRect) = sidebar.tabCellSnapshot(i) {
            return (img, content.convert(winRect, from: nil))
        }
        return nil
    }

    /// Tarjeta genérica para volar cuando no hay nada que fotografiar
    /// (restaurar con el archivo plegado, p. ej.).
    private static func flightCard(size: NSSize) -> NSImage {
        let img = NSImage(size: size)
        img.lockFocus()
        Theme.chromeBg.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 4, yRadius: 4).fill()
        img.unlockFocus()
        return img
    }

    /// Lanza una foto flotante de `from` a `to`, escalándose y desvaneciéndose:
    /// la sensación física de guardar/sacar una terminal del archivo.
    private func fly(image: NSImage, from: NSRect, to: NSRect, completion: (() -> Void)? = nil) {
        guard let content = window?.contentView else { completion?(); return }
        let ghost = NSImageView(frame: from)
        ghost.image = image
        ghost.imageScaling = .scaleAxesIndependently
        ghost.wantsLayer = true
        ghost.layer?.cornerRadius = 5
        ghost.layer?.masksToBounds = true
        ghost.layer?.borderWidth = 1
        ghost.layer?.borderColor = Theme.accent.withAlphaComponent(0.6).cgColor
        ghost.alphaValue = 0.95
        content.addSubview(ghost, positioned: .above, relativeTo: nil)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            ghost.animator().frame = to
            ghost.animator().alphaValue = 0.08
        }, completionHandler: {
            ghost.removeFromSuperview()
            completion?()
        })
    }

    // MARK: - Fantasma de arrastre

    // Foto de la celda que sigue al cursor mientras se arrastra una pestaña.
    // Es una NSWindow borderless propia (no una subvista): así sigue viéndose
    // al salir de la ventana madre, que era donde el arrastre "desaparecía".
    // En zona de desanclar (fuera de la ventana o en tierra de nadie) muta a
    // una previsualización de ventana estilo Terminal.app: soltar = ventana.
    private var tabDragGhostWindow: NSWindow?
    private var tabDragGhostImageView: NSImageView?
    private var tabDragCellImage: NSImage?
    private var tabDragWindowImage: NSImage?
    private var tabDragCellSize = NSSize.zero
    private var tabDragGrabOffset = NSPoint.zero
    private var tabDragGhostIsWindow = false
    private static let tabDragWindowPreviewSize = NSSize(width: 264, height: 176)

    private func beginTabDragGhost(_ i: Int) {
        closeTabDragGhost()
        guard let window, let (img, winRect) = sidebar.tabCellSnapshot(i) else { return }
        tabDragCellImage = img
        // preview de ventana: el terminal vivo si arrastras la pestaña activa,
        // una tarjeta lisa si va de fondo (estirar su celda quedaba fatal)
        if i == activeIndex, let (wimg, _) = tabFlightSnapshot(i) {
            tabDragWindowImage = wimg
        } else {
            tabDragWindowImage = Self.flightCard(size: Self.tabDragWindowPreviewSize)
        }
        // despegue: un pelín más grande que la celda, como levantada de la lista
        let frame = window.convertToScreen(winRect).insetBy(dx: -3, dy: -2)
        tabDragCellSize = frame.size
        tabDragGhostIsWindow = false

        let ghost = NSWindow(contentRect: frame, styleMask: .borderless,
                             backing: .buffered, defer: false)
        ghost.isOpaque = false
        ghost.backgroundColor = .clear
        ghost.hasShadow = true
        ghost.level = .floating
        ghost.ignoresMouseEvents = true
        ghost.isReleasedWhenClosed = false
        ghost.alphaValue = 0.92
        let iv = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        iv.autoresizingMask = [.width, .height]
        iv.imageScaling = .scaleAxesIndependently
        iv.image = img
        iv.wantsLayer = true
        iv.layer?.cornerRadius = 5
        iv.layer?.masksToBounds = true
        iv.layer?.backgroundColor = Theme.chromeBg.cgColor
        iv.layer?.borderWidth = 1
        iv.layer?.borderColor = Theme.accent.withAlphaComponent(0.8).cgColor
        ghost.contentView = iv
        // despegue: aparece en un suspiro, como levantada de la lista
        ghost.alphaValue = 0
        ghost.orderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ghost.animator().alphaValue = 0.94
        }
        DragFX.tick()
        tabDragGhostWindow = ghost
        watchDragLeftovers()
        tabDragGhostImageView = iv

        let mouse = NSEvent.mouseLocation
        tabDragGrabOffset = NSPoint(x: mouse.x - frame.origin.x,
                                    y: mouse.y - frame.origin.y)
    }

    private func moveTabDragGhost(to screenPoint: NSPoint) {
        guard let ghost = tabDragGhostWindow else { return }
        let zone = dropZone(for: screenPoint)
        let wantsWindow = (zone == .out || zone == .none)
        if wantsWindow != tabDragGhostIsWindow {
            tabDragGhostIsWindow = wantsWindow
            tabDragGhostImageView?.image = wantsWindow ? tabDragWindowImage : tabDragCellImage
        }
        let size = wantsWindow ? Self.tabDragWindowPreviewSize : tabDragCellSize
        // preview de ventana: colgada del cursor por el centro de su "barra de
        // título"; celda: se mantiene el punto por el que se agarró
        let origin = wantsWindow
            ? NSPoint(x: screenPoint.x - size.width / 2, y: screenPoint.y - size.height + 14)
            : NSPoint(x: screenPoint.x - tabDragGrabOffset.x, y: screenPoint.y - tabDragGrabOffset.y)
        ghost.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func endTabDragGhost() {
        guard let ghost = tabDragGhostWindow else { return }
        tabDragGhostWindow = nil
        tabDragGhostImageView = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ghost.animator().alphaValue = 0
        }, completionHandler: { ghost.orderOut(nil) })
    }

    private func closeTabDragGhost() {
        tabDragGhostWindow?.orderOut(nil)
        tabDragGhostWindow = nil
        tabDragGhostImageView = nil
    }

    // MARK: - Vigilante de restos de arrastre
    //
    // El recuadro de "aquí caerá" (dropHint), el fantasma de la pestaña y la
    // pista de la cadena solo se esconden en el mouseUp del arrastre. Si ese
    // mouseUp no llega (la celda se reconstruye a medio arrastre, cambias de
    // app o de Space con el botón pulsado, giras el cubo, se desconecta una
    // pantalla) el recuadro azul se quedaba en mitad de la ventana como un
    // split que no existe. Mientras haya algo de eso a la vista, un timer
    // mira si de verdad hay un botón pulsado y, si no, lo recoge todo.
    private var dragWatch: Timer?
    private var dragWatchMisses = 0

    private var hasDragLeftovers: Bool {
        dropHint.isShown || tabDragGhostWindow != nil
            || chainOverlays.contains { $0.dropHint != nil }
    }

    private func watchDragLeftovers() {
        guard dragWatch == nil else { return }
        dragWatchMisses = 0
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkDragLeftovers() }
        }
        RunLoop.main.add(t, forMode: .common)
        dragWatch = t
    }

    private func checkDragLeftovers() {
        guard hasDragLeftovers else {
            dragWatch?.invalidate(); dragWatch = nil
            return
        }
        if NSEvent.pressedMouseButtons & 1 != 0 { dragWatchMisses = 0; return }
        // dos lecturas seguidas sin botón: el mouseUp normal llega antes
        dragWatchMisses += 1
        guard dragWatchMisses >= 2 else { return }
        clearDragLeftovers()
    }

    /// Para el hook de prueba: deja el recuadro como si se hubiera perdido el mouseUp.
    func debugStrandDropHint() -> () -> Bool {
        if let content = window?.contentView { showDropHint(.right, in: content) }
        return { [weak self] in !(self?.dropHint.isShown ?? false) }
    }

    /// Recoge cualquier resto visual de un arrastre (también al cambiar de
    /// pantalla o de cara del cubo).
    func clearDragLeftovers() {
        dropHint.hide()
        if let l = liftedView { DragFX.unlift(l); liftedView = nil }
        endTabDragGhost()
        for o in chainOverlays where o.dropHint != nil { o.dropHint = nil }
        dragWatch?.invalidate(); dragWatch = nil
    }

    /// Borra una entrada del archivo para siempre, incluido su scrollback.
    func deleteArchived(_ id: String) {
        guard SessionArchive.remove(id: id) != nil else { refreshSidebar(); return }
        try? FileManager.default.removeItem(
            at: TerminalSession.sessionsDir.appendingPathComponent("\(id).log"))
        refreshSidebar()
    }

    private static let archiveDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM HH:mm"
        return f
    }()

    private var archivedItems: [TabSidebarView.ArchivedItem] {
        SessionArchive.entries.map { entry in
            let id = entry["id"] as? String ?? ""
            let custom = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let cwd = (entry["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let name = custom ?? cwd.map { ($0 as NSString).lastPathComponent } ?? "terminal"
            let when = (entry["archivedAt"] as? Double)
                .map { Self.archiveDateFormatter.string(from: Date(timeIntervalSince1970: $0)) } ?? ""
            return .init(id: id, name: name, subtitle: when)
        }
    }

    func moveTab(from: Int, to: Int) {
        guard tabs.indices.contains(from), tabs.indices.contains(to) else { return }
        let current = tabs[activeIndex]
        let s = tabs.remove(at: from)
        tabs.insert(s, at: to)
        activeIndex = tabs.firstIndex { $0 === current } ?? 0
        refreshSidebar()
    }

    /// Saca la pestaña i de la lista sin matar su sesión.
    private func removeTabKeepingSession(_ i: Int) -> TerminalSession? {
        guard tabs.indices.contains(i), tabs.count > 1 else { return nil }
        let s = tabs[i]
        s.onExited = nil
        s.onTitleChange = nil
        s.onActivity = nil
        tabs.remove(at: i)
        if activeIndex >= tabs.count { activeIndex = tabs.count - 1 }
        selectTab(activeIndex)
        return s
    }

    func detachTab(_ i: Int, at screenPoint: NSPoint) {
        // única pestaña: no hay nada que separar, se muda la ventana entera
        // (como arrastrar la única pestaña de Terminal.app)
        if tabs.count == 1, tabs.indices.contains(i) {
            if let w = window {
                w.setFrameOrigin(NSPoint(x: screenPoint.x - w.frame.width / 2,
                                         y: screenPoint.y - w.frame.height + 30))
            }
            return
        }
        guard let s = removeTabKeepingSession(i) else { return }
        (NSApp.delegate as? AppDelegate)?.openWindow(greet: false, adopting: s, at: screenPoint)
    }

    /// Pestaña soltada fuera de la sidebar: división central, dock o ventana nueva.
    private func tabDropped(_ i: Int, at screenPoint: NSPoint) {
        switch dropZone(for: screenPoint) {
        case .out, .none:
            // fuera de la ventana O en tierra de nadie dentro de ella: ventana
            // propia. Sin el caso .none era imposible desanclar con la ventana
            // maximizada (no quedaba ningún "fuera" donde soltar).
            detachTab(i, at: screenPoint)
        case .right:
            guard let s = removeTabKeepingSession(i) else { return }
            addSidePane(.right, session: s)
        case .left:
            guard let s = removeTabKeepingSession(i) else { return }
            addSidePane(.left, session: s)
        case .top:
            guard let s = removeTabKeepingSession(i) else { return }
            addSidePane(.top, session: s)
        case .tab:
            return
        }
    }

    private func pointOverSidebar(_ screenPoint: NSPoint) -> Bool {
        guard let window, !sidebar.isHidden, window.frame.contains(screenPoint),
              let content = window.contentView else { return false }
        let local = content.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        return sidebar.frame.insetBy(dx: -20, dy: -20).contains(local)
    }

    func nextTab() { selectTab((activeIndex + 1) % max(tabs.count, 1)) }
    func prevTab() { selectTab((activeIndex - 1 + tabs.count) % max(tabs.count, 1)) }
    func selectTabNumber(_ n: Int) { selectTab(n - 1) }

    private func refreshSidebar() {
        sidebar.update(items: tabs.map { s in
                           let ci = ClaudeTracker.shared.info(for: s)
                           let sub = ci.map { c in
                               [c.contextLabel, c.name].filter { !$0.isEmpty }.joined(separator: " · ")
                           }.flatMap { $0.isEmpty ? nil : $0 } ?? s.subtitle
                           return .init(name: s.displayName, subtitle: sub, state: s.activity,
                                        color: s.tabColor.map(TabSidebarView.color(hex:)),
                                        context: ci.flatMap { $0.contextTokens > 0 ? $0.contextFraction : nil },
                                        prod: ProdGuard.shared.reason(for: s))
                       },
                       active: activeIndex,
                       archived: archivedItems, archiveExpanded: archiveExpanded)
        layoutChrome()
        refreshGhostContext()
    }

    /// Prueba: fija el contexto del fantasma y deja de seguir a Claude.
    private var testFill = false

    /// El fantasma se llena con el contexto del Claude de la terminal con el foco.
    private func refreshGhostContext() {
        guard !testFill else { return }
        let ci = focusedSession().flatMap { ClaudeTracker.shared.info(for: $0) }
        cyclops?.contextFill = ci.flatMap { $0.contextTokens > 0 ? CGFloat($0.contextFraction) : nil }
    }

    /// Hook de prueba CICLOPE_TEST_FILL: recorre los niveles (cada 2,5 s),
    /// vuelca el fantasma a <prefijo>-<n>.png y la ventana entera al final.
    /// Con `prod` delante, la terminal activa se marca como producción.
    func debugFill(_ spec: String, snapPrefix: String) {
        testFill = true
        var steps = spec.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        if steps.first == "prod" {
            steps.removeFirst()
            focusedSession()?.view.prodFrame.set("aws --profile acme-production")
        }
        func snapGhost(_ tag: String) {
            guard let rep = cyclops.bitmapImageRepForCachingDisplay(in: cyclops.bounds) else { return }
            cyclops.cacheDisplay(in: cyclops.bounds, to: rep)
            let out = "\(snapPrefix)-\(tag).png"
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            print("FILL \(tag) shown → \(out)"); fflush(stdout)
        }
        for (i, v) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 2.5) { [weak self] in
                self?.cyclops.contextFill = Double(v).map { CGFloat($0) }
            }
            // el compact se fotografía en pleno chorro de bits; el resto ya asentado
            let isDrop = i > 0 && (Double(v) ?? 0) + 0.15 < (Double(steps[i - 1]) ?? 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 2.5 + (isDrop ? 0.35 : 2.3)) {
                snapGhost("\(i)-\(v)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(steps.count) * 2.5) { [weak self] in
            guard let v = self?.window?.contentView?.superview,
                  let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(snapPrefix)-window.png"))
            print("FILL window"); fflush(stdout)
            NSApp.terminate(nil)
        }
    }

    private func layoutChrome() {
        guard let content = window?.contentView else { return }
        // con sesiones archivadas la sidebar se queda aunque haya una sola
        // pestaña: si no, el archivo sería inalcanzable. Con paneles también:
        // el terminal principal no tiene grip propio y sin sidebar se quedaba
        // sin ninguna ✕ con la que cerrarlo
        let showSidebar = tabs.count > 1 || SessionArchive.count > 0 || !sidePanes.isEmpty
        sidebar.isHidden = !showSidebar
        let x: CGFloat = showSidebar ? 164 : 8
        rootSplit.frame = NSRect(x: x, y: 8,
                                 width: content.bounds.width - x - 8,
                                 height: content.bounds.height - 42)
        zoomHost.frame = rootSplit.frame
        // la barra del terminal principal solo aparece cuando comparte sitio
        // con algo: sin paneles no hay nada que cerrar ni mover
        let wantsGrip = !sidePanes.isEmpty || !browserPanes.isEmpty
        if mainGrip.isHidden == wantsGrip {
            mainGrip.isHidden = !wantsGrip
            mainTopConstraint?.constant = mainTopInset
        }
        updateFocusChrome()
    }

    private func setupCyclops(in content: NSView) {
        let sprite = CyclopsView.spriteSize
        let off = CyclopsView.savedOffset
        cyclops = CyclopsView(frame: NSRect(x: content.bounds.width - sprite.width - off.dx,
                                            y: off.dy, width: sprite.width, height: sprite.height))
        cyclops.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(cyclops, positioned: .above, relativeTo: rootSplit)

        bubble = BubbleView(frame: NSRect(x: content.bounds.width - 262,
                                          y: off.dy + sprite.height + 8, width: 250, height: 40))
        bubble.autoresizingMask = [.minXMargin, .maxYMargin]
        bubble.anchor = cyclops
        content.addSubview(bubble, positioned: .above, relativeTo: cyclops)

        chainOverlays = (0..<2).map { slot in
            let o = ChainOverlay(frame: content.bounds)
            o.autoresizingMask = [.width, .height]
            content.addSubview(o, positioned: .below, relativeTo: cyclops)
            o.endpoints = { [weak self] in self?.chainEndpoints(slot) }
            return o
        }
        cyclops.onChainDrag = { [weak self] slot, phase, wp in self?.chainDragged(slot, phase, at: wp) }
        arrivalOverlay = ArrivalOverlay(frame: content.bounds)
        arrivalOverlay.autoresizingMask = [.width, .height]
        content.addSubview(arrivalOverlay, positioned: .below, relativeTo: cyclops)

        runOffer = RunOfferBar(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
        runOffer.autoresizingMask = [.minXMargin, .maxYMargin]
        runOffer.anchor = cyclops
        runOffer.onClose = { [weak self] ran in
            guard let self else { return }
            self.ghost.asking = false
            if ran { self.ghost.face(.party, for: 3) }
        }
        content.addSubview(runOffer, positioned: .above, relativeTo: bubble)

        ghost.view = cyclops
        ghost.bubble = bubble
        cyclops.onClick = { [weak self] in self?.openStash() }
        cyclops.onHoldBegan = { [weak self] in self?.startListening() }
        cyclops.onHoldEnded = { [weak self] in self?.stopListening() }
        cyclops.onStashed = { [weak self] items in self?.stash(items) }
        cyclops.onDropped = { [weak self] screenPoint in self?.ghostDropped(at: screenPoint) }
        cyclops.onMoved = { [weak self] in
            self?.bubble.follow()
            self?.runOffer.follow()
        }
        ghost.mirror(tabs.indices.contains(activeIndex) ? tabs[activeIndex].activity : .idle)

        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            self.cyclops.lookToward(windowPoint: event.locationInWindow)
            // Anti-jiggler: si la app de dentro (claude, htop...) tiene rastreo de
            // movimiento de ratón activo, los movimientos del puntero se convierten
            // en secuencias de escape que le ensucian el input. Los tragamos aquí:
            // clicks, arrastres y rueda siguen pasando, el movimiento a secas no.
            if let frameView = self.window?.contentView?.superview,
               var v = frameView.hitTest(event.locationInWindow) {
                while !(v is CiclopeTerminalView) {
                    guard let parent = v.superview else { return event }
                    v = parent
                }
                if let term = v as? CiclopeTerminalView,
                   case .anyEvent = term.getTerminal().mouseMode {
                    return nil
                }
            }
            return event
        }
        // ⌥+click: la única vía para mandar un click de verdad a la app de
        // dentro (htop...). allowMouseReporting va apagado para que arrastrar
        // seleccione en local; aquí se enciende solo durante ese despacho.
        optionMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]) { [weak self] event in
            guard let self, event.window === self.window,
                  event.modifierFlags.contains(.option),
                  let frameView = self.window?.contentView?.superview,
                  var v = frameView.hitTest(event.locationInWindow) else { return event }
            while !(v is CiclopeTerminalView) {
                guard let parent = v.superview else { return event }
                v = parent
            }
            if let term = v as? CiclopeTerminalView {
                term.allowMouseReporting = true
                DispatchQueue.main.async { term.allowMouseReporting = false }
            }
            return event
        }
        // el scrollWheel de SwiftTerm no es open: interceptamos la rueda aquí
        // y la mandamos a nuestra implementación decente (handleScroll)
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            guard let self, event.window === self.window,
                  let frameView = self.window?.contentView?.superview,
                  var v = frameView.hitTest(event.locationInWindow) else { return event }
            while !(v is CiclopeTerminalView) {
                guard let parent = v.superview else { return event }
                v = parent
            }
            (v as? CiclopeTerminalView)?.handleScroll(with: event)
            return nil
        }
        // teclear en un terminal apaga su LED verde de "terminado" (el keyDown
        // de SwiftTerm no es open, así que se escucha aquí)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // ⌃⌥Espacio mantenido = hablarle al fantasma
            if event.keyCode == 49,
               event.modifierFlags.intersection([.control, .option, .command, .shift]) == [.control, .option] {
                if !event.isARepeat {
                    self.listeningByKey = true
                    self.startListening()
                }
                return nil
            }
            (self.window?.firstResponder as? CiclopeTerminalView)?.session?.userTyped()
            return event
        }
        // soltar el Espacio (o el ⌃/⌥) = he terminado de hablar
        talkKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.listeningByKey else { return event }
            let released = event.type == .keyUp
                ? event.keyCode == 49
                : !event.modifierFlags.contains(.control) || !event.modifierFlags.contains(.option)
            if released {
                self.listeningByKey = false
                self.stopListening()
                if event.type == .keyUp { return nil }
            }
            return event
        }
        // ⌘clic: tickets, ARNs, PRs y rutas se abren (las URLs ya las abre SwiftTerm)
        linkMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self, event.window === self.window,
                  event.modifierFlags.contains(.command), event.clickCount == 1,
                  let frameView = self.window?.contentView?.superview,
                  var v = frameView.hitTest(event.locationInWindow) else { return event }
            while !(v is CiclopeTerminalView) {
                guard let parent = v.superview else { return event }
                v = parent
            }
            guard let term = v as? CiclopeTerminalView else { return event }
            return SmartLink.handle(event, in: term) ? nil : event
        }
        extrasObservers = [ClaudeTracker.changed, ProdGuard.changed].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.extrasChanged(note) }
            }
        }
        window?.acceptsMouseMovedEvents = true
    }

    private var linkMonitor: Any?
    private var extrasObservers: [Any] = []

    /// El contexto de Claude o el semáforo han cambiado: barra lateral, marcos
    /// rojos y, si la terminal con el foco acaba de entrar en prod, aviso.
    private func extrasChanged(_ note: Notification) {
        refreshSidebar()
        guard note.name == ProdGuard.changed else { return }
        let old = note.userInfo?["old"] as? [String: String] ?? [:]
        for s in allSessions {
            let r = ProdGuard.shared.reason(for: s)
            s.view.prodFrame.set(r)
            if let r, old[s.id] == nil, s === focusedSession() {
                ghost.face(.watching, for: 5)
                ghost.say(T("ojo, esto es producción · \(r)", "careful, this is production · \(r)"))
            }
        }
    }

    private func setupDropHint(in content: NSView) {
        content.addSubview(dropHint, positioned: .above, relativeTo: rootSplit)
    }

    // MARK: - Paneles

    enum Dock { case left, top, right }

    @discardableResult
    func addSidePane(_ dock: Dock = .left, session: TerminalSession? = nil) -> TerminalPane {
        let s = session ?? TerminalSession(fontSize: fontSize)
        let pane = TerminalPane(session: s)
        s.onExited = { [weak self, weak pane] _ in
            guard let pane else { return }
            self?.closePane(pane)
        }
        pane.onCloseRequested = { [weak self] p in
            p.session.terminate()
            self?.closePane(p)
        }
        pane.onDrag = { [weak self] p, phase, screenPoint in
            self?.handleGripDrag(pane: p, phase: phase, screenPoint: screenPoint)
        }
        pane.onZoomRequested = { [weak self] p in self?.toggleZoom(p) }
        wireMenu(s)
        if s.onActivityChanged == nil {
            s.onActivityChanged = { [weak self, weak s] old, new in
                guard let self, let s else { return }
                self.linkSourceSettled(s, from: old, to: new)
            }
        }
        pane.menuProvider = { [weak self] p in self?.paneMenu(for: p) }
        sidePanes.append(pane)
        attach(pane, to: dock)
        pane.focus()
        s.resumeIfPending()
        refreshSidebar()   // con paneles la sidebar se enseña aunque haya 1 pestaña
        return pane
    }

    private func attach(_ pane: TerminalPane, to dock: Dock) {
        switch dock {
        case .left:
            if leftStack == nil {
                let stack = ThinSplitView()
                stack.isVertical = false
                stack.dividerStyle = .thin
                stack.delegate = self
                leftStack = stack
                rootSplit.insertArrangedSubview(stack, at: 0)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.rootSplit.setPosition(min(360, self.rootSplit.bounds.width * 0.34), ofDividerAt: 0)
                }
            }
            leftStack!.addArrangedSubview(pane)
            leftStack!.adjustSubviews()
        case .top:
            if topRow == nil {
                let row = ThinSplitView()
                row.isVertical = true
                row.dividerStyle = .thin
                row.delegate = self
                topRow = row
                centerSplit.insertArrangedSubview(row, at: 0)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.centerSplit.setPosition(min(260, self.centerSplit.bounds.height * 0.35), ofDividerAt: 0)
                }
            }
            topRow!.addArrangedSubview(pane)
            topRow!.adjustSubviews()
        case .right:
            // división doble del área central: principal | panel
            mainPair.addArrangedSubview(pane)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.mainPair.arrangedSubviews.count == 2 {
                    self.mainPair.setPosition(self.mainPair.bounds.width / 2, ofDividerAt: 0)
                } else {
                    self.mainPair.adjustSubviews()
                }
            }
        }
    }

    private func detachFromSplit(_ pane: TerminalPane) {
        // si estaba maximizado, salir del zoom antes: si no, rootSplit se
        // quedaba oculta para siempre y la ventana en negro
        if zoomState?.view === pane { clearZoomChrome() }
        let parent = pane.superview as? ThinSplitView
        pane.removeFromSuperview()
        parent?.adjustSubviews()   // los que quedan rellenan el hueco
        normalizeLayout()
    }

    /// Deja la geometría en un estado sano: contenedores vacíos fuera y el
    /// terminal principal de vuelta a su hueco si un intercambio lo dejó
    /// colgado en un split que se ha quedado sin nadie.
    private func normalizeLayout() {
        if let stack = leftStack, stack.arrangedSubviews.isEmpty {
            stack.removeFromSuperview()
            leftStack = nil
            rootSplit.adjustSubviews()   // el centro se queda con todo el ancho
        }
        if let row = topRow, row.arrangedSubviews.isEmpty {
            row.removeFromSuperview()
            topRow = nil
            centerSplit.adjustSubviews()
        }
        if mainPair.arrangedSubviews.isEmpty, mainContainer.superview !== zoomHost {
            mainContainer.removeFromSuperview()
            mainPair.addArrangedSubview(mainContainer)
            mainPair.adjustSubviews()
        }
    }

    func closePane(_ pane: TerminalPane) {
        sidePanes.removeAll { $0 === pane }
        detachFromSplit(pane)
        // sin esto el firstResponder se queda en la vista muerta y lo que
        // teclees se pierde hasta que hagas click en algún sitio
        if let responder = window?.firstResponder as? NSView,
           responder.isDescendant(of: pane) || responder.window == nil {
            focusContainer(sidePanes.first ?? mainContainer)
        }
        refreshSidebar()   // sin paneles (y con 1 pestaña) la sidebar se esconde
        updateFocusChrome()
    }

    // MARK: - Navegador (⌘B)

    /// Abre el navegador en el split derecho (terminal | web); si ya hay uno,
    /// lo cierra. El mismo atajo abre y cierra.
    func toggleBrowser() {
        if let pane = browserPanes.first { closeBrowser(pane); return }
        let pane = BrowserPane(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pane.onCloseRequested = { [weak self] p in self?.closeBrowser(p) }
        browserPanes.append(pane)
        mainPair.addArrangedSubview(pane)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.mainPair.arrangedSubviews.count == 2 {
                self.mainPair.setPosition(self.mainPair.bounds.width / 2, ofDividerAt: 0)
            } else {
                self.mainPair.adjustSubviews()
            }
            pane.focusURLBar()
        }
        layoutChrome()
    }

    private func closeBrowser(_ pane: BrowserPane) {
        if zoomState?.view === pane { clearZoomChrome() }
        browserPanes.removeAll { $0 === pane }
        let parent = pane.superview as? ThinSplitView
        pane.removeFromSuperview()
        parent?.adjustSubviews()
        normalizeLayout()
        if tabs.indices.contains(activeIndex) {
            window?.makeFirstResponder(tabs[activeIndex].view)
        }
        layoutChrome()
    }

    /// ⌘W: cierra el panel enfocado, si no la pestaña activa, si no la ventana.
    func closeFocusedPaneOrWindow() {
        if let responder = window?.firstResponder as? NSView,
           let pane = sidePanes.first(where: { responder.isDescendant(of: $0) }) {
            pane.session.terminate()
            closePane(pane)
        } else if let responder = window?.firstResponder as? NSView,
                  let bp = browserPanes.first(where: { responder.isDescendant(of: $0) }) {
            closeBrowser(bp)
        } else if tabs.count > 1 || !sidePanes.isEmpty {
            // con paneles vivos, cerrar la última pestaña promociona uno de
            // ellos a principal; antes se cerraba la ventana entera con las
            // sesiones dentro
            closeTab(activeIndex)
        } else {
            window?.performClose(nil)
        }
    }

    // MARK: - Drag de paneles y pestañas

    private enum DropZone { case tab, left, top, right, out, none }

    private func dropZone(for screenPoint: NSPoint, forPane: Bool = false) -> DropZone {
        guard let window, let content = window.contentView else { return .none }
        if !window.frame.contains(screenPoint) { return .out }
        let local = content.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        // la franja de la sidebar: para un panel significa "volver a ser pestaña"
        if forPane && local.x < 175 { return .tab }
        if local.x < content.bounds.width * 0.30 { return .left }
        if local.y > content.bounds.height * 0.68 { return .top }
        if local.x > content.bounds.width * 0.48 { return .right }
        return .none
    }

    /// Arrastre de una barra de panel (o la del terminal principal).
    /// Soltar sobre la barra de OTRO panel los intercambia de sitio; soltar en
    /// cualquier otra parte sigue la lógica de zonas de siempre (dock, pestaña,
    /// ventana propia), que solo tiene sentido para los paneles.
    private func handleGripDrag(pane: TerminalPane?, phase: TerminalPane.DragPhase, screenPoint: NSPoint) {
        guard let content = window?.contentView else { return }
        let source: NSView = pane ?? mainContainer
        let swapTarget = gripContainer(at: screenPoint)
        switch phase {
        case .moved:
            if liftedView !== source {
                if let l = liftedView { DragFX.unlift(l) }
                DragFX.lift(source)
                liftedView = source
            }
            if let t = swapTarget, t !== source {
                dropHint.show(content.convert(t.bounds, from: t),
                              text: T("Intercambiar", "Swap"), symbol: "arrow.left.arrow.right")
                watchDragLeftovers()
            } else if pane != nil {
                showDropHint(dropZone(for: screenPoint, forPane: true), in: content)
            } else if !sidePanes.isEmpty, dropZone(for: screenPoint, forPane: true) == .tab {
                // el principal sobre la sidebar: se queda solo como pestaña
                showDropHint(.tab, in: content, text: T("A pestañas", "To tabs"))
            } else {
                dropHint.hide()
            }
        case .ended:
            if let l = liftedView { DragFX.unlift(l) }
            liftedView = nil
            dropHint.hide(commit: true)
            if let t = swapTarget, t !== source {
                swapContainers(source, t)
                focusContainer(source)
                DragFX.land(source)
                DragFX.land(t)
                return
            }
            if let pane {
                let zone = dropZone(for: screenPoint, forPane: true)
                let before = pane.superview
                applyDrop(pane, zone: zone, screenPoint: screenPoint)
                switch zone {
                case .tab: DragFX.land(mainContainer)
                case .left, .top, .right: if pane.superview !== before { DragFX.land(pane) }
                case .out, .none: break
                }
            } else if let first = sidePanes.first,
                      dropZone(for: screenPoint, forPane: true) == .tab {
                // El principal ya es una pestaña: soltarlo en la sidebar lo deja
                // en segundo plano y el primer panel ocupa su sitio (pasa a ser
                // pestaña nueva y activa). El resto de paneles se quedan.
                applyDrop(first, zone: .tab, screenPoint: screenPoint)
                DragFX.land(mainContainer)
            }
        }
    }

    /// Contenedor cuya BARRA está bajo el punto (objetivo de intercambio).
    private func gripContainer(at screenPoint: NSPoint) -> NSView? {
        guard let window, window.frame.contains(screenPoint),
              let content = window.contentView else { return nil }
        let local = content.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        for pane in sidePanes where pane.window != nil {
            if content.convert(pane.grip.bounds, from: pane.grip).contains(local) { return pane }
        }
        if !mainGrip.isHidden, mainGrip.window != nil,
           content.convert(mainGrip.bounds, from: mainGrip).contains(local) { return mainContainer }
        return nil
    }

    /// Intercambia dos contenedores de sitio (paneles entre sí o con el
    /// terminal principal), respetando el hueco que ocupaba cada uno.
    private func swapContainers(_ a: NSView, _ b: NSView) {
        guard a !== b,
              let pa = a.superview as? ThinSplitView, let ia = pa.arrangedSubviews.firstIndex(of: a),
              let pb = b.superview as? ThinSplitView, let ib = pb.arrangedSubviews.firstIndex(of: b)
        else { return }
        if pa === pb {
            let (lo, hi) = ia < ib ? (ia, ib) : (ib, ia)
            let loView = pa.arrangedSubviews[lo], hiView = pa.arrangedSubviews[hi]
            hiView.removeFromSuperview()
            loView.removeFromSuperview()
            pa.insertArrangedSubview(hiView, at: lo)
            pa.insertArrangedSubview(loView, at: hi)
            pa.adjustSubviews()
        } else {
            a.removeFromSuperview()
            b.removeFromSuperview()
            pa.insertArrangedSubview(b, at: min(ia, pa.arrangedSubviews.count))
            pb.insertArrangedSubview(a, at: min(ib, pb.arrangedSubviews.count))
            pa.adjustSubviews()
            pb.adjustSubviews()
        }
        normalizeLayout()
        updateFocusChrome()
    }

    // MARK: - Zoom, foco y tamaño de paneles

    /// Lista de contenedores en orden visual (izquierda, arriba, centro), para
    /// moverse entre ellos con el teclado.
    private func orderedContainers() -> [NSView] {
        var out: [NSView] = []
        out += leftStack?.arrangedSubviews ?? []
        out += topRow?.arrangedSubviews ?? []
        out += mainPair.arrangedSubviews
        if let zoomed = zoomState?.view, !out.contains(zoomed) { out.append(zoomed) }
        var seen = Set<ObjectIdentifier>()
        return out.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Contenedor donde está el foco de teclado ahora mismo.
    private func focusedContainer() -> NSView {
        guard let r = window?.firstResponder as? NSView else { return mainContainer }
        if let pane = sidePanes.first(where: { r.isDescendant(of: $0) }) { return pane }
        if let bp = browserPanes.first(where: { r.isDescendant(of: $0) }) { return bp }
        return mainContainer
    }

    private func focusContainer(_ v: NSView) {
        if let pane = v as? TerminalPane { pane.focus() }
        else if let bp = v as? BrowserPane { window?.makeFirstResponder(bp) }
        else if tabs.indices.contains(activeIndex) {
            window?.makeFirstResponder(tabs[activeIndex].view)
        }
        updateFocusChrome()
    }

    /// Enciende la barra del panel con el foco y apaga las demás.
    private func updateFocusChrome() {
        let focused = focusedContainer()
        ghost.mirror(focusedSession()?.activity ?? .idle)
        refreshGhostContext()
        sidePanes.forEach { $0.isActive = ($0 === focused) }
        mainGrip.isActive = (focused === mainContainer)
        mainGrip.title = tabs.indices.contains(activeIndex)
            ? tabs[activeIndex].displayName + " · " + L.t("pane.main")
            : L.t("pane.main")
    }

    /// ⌥⌘←/→: salta el foco al panel siguiente o anterior.
    func focusPane(offset: Int) {
        let list = orderedContainers()
        guard list.count > 1 else { return }
        let current = focusedContainer()
        let i = list.firstIndex(of: current) ?? 0
        focusContainer(list[(i + offset + list.count) % list.count])
    }

    /// ⌘⇧↩: el panel enfocado ocupa toda la ventana; otra vez y vuelve a su
    /// sitio EXACTO (mismo split, misma posición). Estilo tmux/iTerm.
    func toggleZoom(_ target: NSView? = nil) {
        if let z = zoomState {
            z.view.removeFromSuperview()
            z.view.autoresizingMask = []
            z.parent.insertArrangedSubview(z.view, at: min(z.index, z.parent.arrangedSubviews.count))
            z.parent.adjustSubviews()
            // adjustSubviews reparte a su manera: devolver el reparto que había
            z.parent.applyDividerFractions(z.fractions)
            clearZoomChrome()
            focusContainer(z.view)
            return
        }
        let view = target ?? focusedContainer()
        guard let parent = view.superview as? ThinSplitView,
              let index = parent.arrangedSubviews.firstIndex(of: view),
              orderedContainers().count > 1 else { return }
        zoomState = (view, parent, index, parent.dividerFractions)
        view.removeFromSuperview()
        rootSplit.isHidden = true
        zoomHost.isHidden = false
        view.frame = zoomHost.bounds
        view.autoresizingMask = [.width, .height]
        zoomHost.addSubview(view)
        (view as? TerminalPane)?.isZoomed = true
        if view === mainContainer { mainGrip.isZoomed = true }
        focusContainer(view)
    }

    /// Sale del estado de zoom sin tocar la jerarquía (para cuando el panel
    /// maximizado se cierra por su cuenta).
    private func clearZoomChrome() {
        (zoomState?.view as? TerminalPane)?.isZoomed = false
        zoomState = nil
        mainGrip.isZoomed = false
        zoomHost.isHidden = true
        rootSplit.isHidden = false
    }

    /// ⌥⌘=: reparte el espacio a partes iguales en todos los niveles.
    func equalizePanes() {
        [leftStack, topRow, mainPair, centerSplit, rootSplit].forEach { $0?.equalizeSubviews() }
    }

    /// ⌃⌘flechas: cambia el tamaño del panel enfocado moviendo el divisor que
    /// le toca (crece hacia donde apunta la flecha).
    func resizeFocusedPane(dx: CGFloat, dy: CGFloat) {
        let view = focusedContainer()
        if dx != 0 { nudge(view, delta: dx, horizontalAxis: true) }
        if dy != 0 { nudge(view, delta: dy, horizontalAxis: false) }
    }

    private func nudge(_ view: NSView, delta: CGFloat, horizontalAxis: Bool) {
        var v: NSView = view
        while let parent = v.superview {
            if let split = parent as? ThinSplitView, split.isVertical == horizontalAxis,
               split.arrangedSubviews.count > 1,
               let i = split.arrangedSubviews.firstIndex(of: v) {
                let last = split.arrangedSubviews.count - 1
                let f = v.frame
                if horizontalAxis {
                    if i < last { split.setPosition(f.maxX + delta, ofDividerAt: i) }
                    else { split.setPosition(f.minX - delta - split.dividerThickness, ofDividerAt: i - 1) }
                } else {
                    // los divisores horizontales se miden desde arriba
                    let h = split.bounds.height
                    if i < last { split.setPosition(h - f.minY + delta, ofDividerAt: i) }
                    else { split.setPosition(h - f.maxY - delta, ofDividerAt: i - 1) }
                }
                return
            }
            if parent === window?.contentView { return }
            v = parent
        }
    }

    // MARK: - Cazador de comandos (⌘⇧K)

    /// Sesión donde está el foco (la del panel enfocado o la pestaña activa).
    private func focusedSession() -> TerminalSession? {
        if let pane = focusedContainer() as? TerminalPane { return pane.session }
        return tabs.indices.contains(activeIndex) ? tabs[activeIndex] : nil
    }

    /// Abre la paleta con los comandos que se ven en pantalla, ya recompuestos
    /// en una línea. Nace del dolor de intentar seleccionar a mano un comando
    /// mientras la salida de Claude Code sigue bajando.
    func showCommandPalette() {
        guard let window, let session = focusedSession() else { return }
        let term = session.view.getTerminal()
        let text = String(data: term.getBufferAsData(kind: .active), encoding: .utf8) ?? ""
        let tail = text.components(separatedBy: "\n").suffix(600).joined(separator: "\n")
        var candidates = CommandScan.candidates(in: tail, cols: term.cols)
        // se completa con el historial de la sesión: comandos ya ejecutados que
        // quizá ya no estén a la vista
        var seen = Set(candidates.map { $0.cmd })
        for h in session.history.reversed() where seen.insert(h.cmd).inserted {
            candidates.append(CommandCandidate(cmd: h.cmd, bang: false, origin: L.t("palette.history")))
        }
        palette.show(over: window, candidates: Array(candidates.prefix(40))) { [weak self] c, action in
            self?.apply(command: c, action: action, to: session)
        }
    }

    private func apply(command c: CommandCandidate, action: CommandPaletteController.Action,
                       to session: TerminalSession) {
        switch action {
        case .copy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c.cmd, forType: .string)
        case .paste:
            session.send(c.cmd)          // sin salto: lo revisas y le das tú
        case .run:
            session.send(c.cmd + "\n")
        case .bang:
            session.send("! " + c.cmd)   // para el prompt de Claude Code
        }
        window?.makeFirstResponder(session.view)
    }

    // MARK: - Barra de ejecutar

    private func offerRun(in s: TerminalSession) {
        let found = s.view.bangCommands()
        let fresh = found.items.filter { !s.offeredCommands.contains($0.cmd) }
        // nada nuevo (p. ej. vuelve a parar tras lanzar uno de la lista): la
        // pregunta que haya se queda como está
        guard !fresh.isEmpty else { return }
        fresh.forEach { s.offeredCommands.insert($0.cmd) }
        let env = ProcessInfo.processInfo.environment
        let debug = env["CICLOPE_DEBUG"] != nil
        if debug {
            for it in fresh { print("OFFER [\(it.desc)] tty=\(it.tty) risk=\(it.risk) \(it.cmd)") }
            print("OFFER ordered=\(found.ordered)"); fflush(stdout)
        }
        offerSession = s
        ghost.hush()
        ghost.asking = true
        let place = s === focusedSession() ? nil : s.displayName
        runOffer.show(items: fresh, ordered: found.ordered, where: place) { [weak self, weak s] i, choice in
            guard let self, let s else { return }
            let cmd = fresh[i].cmd
            if debug { print("OFFER choice \(i) \(choice)"); fflush(stdout) }
            switch choice {
            case .bang:
                // por partes: el ! pone a Claude Code en modo bash y el Enter va
                // suelto, que pegado al texto lo tomaría por un pegado
                s.send("!")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak s] in s?.send(cmd) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak s] in s?.send("\r") }
            case .pane:
                self.runInPane(cmd, cwd: s.currentDirectory)
                return
            case .summary:
                self.runSummarized(cmd, for: s)
                return
            case .dismiss:
                break
            }
            self.window?.makeFirstResponder(s.view)
        }
        // el ayudante local afina en segundo plano; si no está, no pasa nada
        RunOfferHelper.refine(fresh, context: found.context) { [weak self, weak s] better in
            guard let self, let better, self.offerSession === s else { return }
            if debug {
                for it in better.0 { print("REFINED [\(it.desc)] tty=\(it.tty) risk=\(it.risk)") }
                print("REFINED ordered=\(better.1)"); fflush(stdout)
            }
            self.runOffer.refine(better.0, ordered: better.1 || found.ordered)
        }
        // hook de prueba: CICLOPE_TEST_OFFER="0:bang,1:pane" pulsa botones solo
        if let t = env["CICLOPE_TEST_OFFER"] {
            let delay = Double(env["CICLOPE_TEST_OFFER_DELAY"] ?? "") ?? 1.5
            for (n, step) in t.split(separator: ",").enumerated() {
                let p = step.split(separator: ":")
                guard p.count == 2, let i = Int(p[0]) else { continue }
                let c: RunOfferBar.Choice = p[1] == "pane" ? .pane : p[1] == "no" ? .dismiss : p[1] == "sum" ? .summary : .bang
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(n) * 2.5) { [weak self] in
                    self?.runOffer.press(i, c)
                }
            }
        }
    }

    // MARK: - La cadena: encadenar otra terminal a la actual

    /// Extremos de una cadena para su overlay: del costado del fantasma a la
    /// punta que arrastras o a la terminal encadenada.
    private func chainEndpoints(_ slot: Int) -> (CGPoint, CGPoint)? {
        guard let content = window?.contentView, !cyclops.isHidden else { return nil }
        let a = cyclops.chainHookPoint(slot)
        if let c = chainCursor, c.slot == slot { return (a, c.p) }
        guard let link = links[slot] else { return nil }
        // una de las dos se ha cerrado: la cadena se rompe sola
        let alive = allSessions
        guard alive.contains(where: { $0 === link.source }), alive.contains(where: { $0 === link.target }) else {
            DispatchQueue.main.async { [weak self] in self?.cutLink(slot, say: false) }
            return nil
        }
        guard let wp = anchorWindowPoint(for: link.source) else { return nil }
        return (a, content.convert(wp, from: nil))
    }

    /// Dónde se engancha la cadena en una sesión: su esquina de arriba si se
    /// ve en pantalla, o su celda de la barra lateral si está en otra pestaña.
    private func anchorWindowPoint(for s: TerminalSession) -> NSPoint? {
        if s.view.window === window, !s.view.isHiddenOrHasHiddenAncestor {
            let f = s.view.convert(s.view.bounds, to: nil)
            return NSPoint(x: f.minX + 36, y: f.maxY - 14)
        }
        if let i = tabs.firstIndex(where: { $0 === s }), let f = sidebar.cellWindowFrame(i) {
            return NSPoint(x: f.maxX - 10, y: f.midY)
        }
        return nil
    }

    /// Qué sesión hay bajo un punto de la ventana: una celda de la barra
    /// lateral (pestaña, aunque esté minimizada) o un terminal a la vista.
    private func session(atWindowPoint wp: NSPoint) -> TerminalSession? {
        if let i = sidebar.cellIndex(atWindowPoint: wp), tabs.indices.contains(i) { return tabs[i] }
        return allSessions.first { s in
            s.view.window === window && !s.view.isHiddenOrHasHiddenAncestor
                && s.view.convert(s.view.bounds, to: nil).contains(wp)
        }
    }

    private func chainDragged(_ slot: Int, _ phase: CyclopsView.ChainPhase, at wp: NSPoint) {
        guard let content = window?.contentView else { return }
        let overlay = chainOverlays[slot]
        switch phase {
        case .began:
            chainCursor = (slot, content.convert(wp, from: nil))
            overlay.attached = false
            overlay.activate(true)
        case .moved:
            chainCursor = (slot, content.convert(wp, from: nil))
            overlay.dropHint = dropHint(slot, at: wp)
            if overlay.dropHint != nil { watchDragLeftovers() }
        case .ended:
            chainCursor = nil
            overlay.dropHint = nil
            switch resolveDrop(slot, at: wp) {
            case .cut:
                if links[slot] != nil { cutLink(slot, say: true) } else { restChain(slot) }
            case .rest:
                restChain(slot)
            case .dup(let source):
                ghost.say(String(format: L.t("link.dup"), source.displayName))
                if links[slot] != nil { overlay.attached = true } else { restChain(slot) }
            case .link(let source, let target):
                makeLink(slot, target: target, source: source)
            case .miss:
                if links[slot] == nil {
                    restChain(slot)
                    ghost.say(L.t("link.miss"))
                } else {
                    overlay.attached = true   // se suelta al vacío: vuelve a la de antes
                }
            }
        }
    }

    /// Qué pasa si sueltas la cadena en ese punto. Lo usan la pista (antes de
    /// soltar) y el soltar de verdad, para que nunca digan cosas distintas.
    private enum DropOutcome {
        case link(source: TerminalSession, target: TerminalSession)
        case cut, rest, miss
        case dup(TerminalSession)
    }

    private func resolveDrop(_ slot: Int, at wp: NSPoint) -> DropOutcome {
        guard let content = window?.contentView else { return .miss }
        if cyclops.frame.contains(content.convert(wp, from: nil)) {
            return .cut   // devuelta al fantasma
        }
        guard let source = session(atWindowPoint: wp) else { return .miss }
        var target = focusedSession()
        if source === target {
            // soltada sobre la terminal en la que escribes: con una cadena
            // puesta es desencadenar; si no, engancha con la otra terminal a la
            // vista (con dos en pantalla no hay duda de cuál es)
            if links[slot] != nil { return .cut }
            let others = visibleSessions().filter { $0 !== source }
            guard others.count == 1 else { return .rest }
            target = others[0]
        }
        guard let target else { return .miss }
        if links.contains(where: { $0.key != slot && $0.value.source === source && $0.value.target === target }) {
            return .dup(source)
        }
        return .link(source: source, target: target)
    }

    /// Terminales que se ven ahora mismo en la ventana.
    private func visibleSessions() -> [TerminalSession] {
        allSessions.filter { $0.view.window === window && !$0.view.isHiddenOrHasHiddenAncestor }
    }

    /// Lo que haría soltar la cadena en ese punto, dicho ANTES de soltar.
    private func dropHint(_ slot: Int, at wp: NSPoint) -> ChainOverlay.DropHint? {
        guard let content = window?.contentView else { return nil }
        let rect = session(atWindowPoint: wp).map { s -> CGRect in
            if let i = sidebar.cellIndex(atWindowPoint: wp), let f = sidebar.cellWindowFrame(i) {
                return content.convert(f, from: nil)
            }
            return content.convert(s.view.convert(s.view.bounds, to: nil), from: nil)
        }
        switch resolveDrop(slot, at: wp) {
        case .link(let source, let target):
            return .init(rect: rect, text: String(format: L.t("link.hint"), source.displayName, target.displayName), ok: true)
        case .cut:
            return .init(rect: rect, text: L.t(links[slot] != nil ? "link.hintCut" : "link.hintBack"), ok: false)
        case .rest:
            return .init(rect: rect, text: L.t("link.hintSelf"), ok: false)
        case .dup(let source):
            return .init(rect: rect, text: String(format: L.t("link.dup"), source.displayName), ok: false)
        case .miss:
            return .init(rect: nil, text: L.t("link.hintNone"), ok: false)
        }
    }

    /// La cadena vuelve a colgar del fantasma sin enganchar nada.
    private func restChain(_ slot: Int) {
        chainOverlays[slot].activate(false)
        cyclops.pulledChains.remove(slot)
    }

    /// Para los hooks de prueba: el gesto entero, de la cadena del fantasma a
    /// la celda de la pestaña i en la barra lateral.
    func testChainGesture(toTab i: Int, slot: Int = 1, hold: Double = 0) {
        guard let content = window?.contentView, let f = sidebar.cellWindowFrame(i) else {
            print("CHAIN test: no cell \(i)"); fflush(stdout); return
        }
        let start = content.convert(cyclops.chainHookPoint(slot), to: nil)
        let end = NSPoint(x: f.midX, y: f.midY)
        cyclops.pulledChains.insert(slot)
        chainDragged(slot, .began, at: start)
        for k in 1...10 {
            let t = CGFloat(k) / 10
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(k)) { [weak self] in
                self?.chainDragged(slot, .moved, at: NSPoint(x: start.x + (end.x - start.x) * t,
                                                       y: start.y + (end.y - start.y) * t))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7 + hold) { [weak self] in
            print("CHAIN test: drop slot \(slot) on tab \(i)"); fflush(stdout)
            self?.chainDragged(slot, .ended, at: end)
        }
    }

    /// Para los hooks de prueba: qué diría la cadena al soltarla en una
    /// rejilla de puntos de la ventana (sesión debajo, pista).
    func testChainProbe(slot: Int = 0) {
        guard let content = window?.contentView else { return }
        let b = content.bounds
        print("PROBE cyclops=\(cyclops.frame) content=\(b) focused=\(focusedSession()?.displayName ?? "nil")")
        for s in allSessions {
            print("PROBE session \(s.displayName) inWin=\(s.view.window === window) hidden=\(s.view.isHiddenOrHasHiddenAncestor) frame=\(s.view.convert(s.view.bounds, to: nil))")
        }
        for fy in stride(from: 0.05, through: 0.95, by: 0.15) {
            for fx in stride(from: 0.1, through: 0.9, by: 0.2) {
                let wp = content.convert(NSPoint(x: b.width * fx, y: b.height * fy), to: nil)
                let src = session(atWindowPoint: wp)
                let h = dropHint(slot, at: wp)
                print("PROBE (\(Int(wp.x)),\(Int(wp.y))) src=\(src?.displayName ?? "-") hint=\(h?.text ?? "nil")")
            }
        }
        fflush(stdout)
    }

    /// Para los hooks de prueba: encadenar sin arrastrar.
    func testLink(target: TerminalSession, source: TerminalSession, slot: Int = 1) {
        makeLink(slot, target: target, source: source)
    }

    private func makeLink(_ slot: Int, target: TerminalSession, source: TerminalSession) {
        cutLink(slot, say: false)
        // A→B con B→A puesta es un espejo: cada Claude acaba leyendo su propio
        // trabajo resumido por el otro. Manda la última: la inversa se suelta.
        var loopNote = ""
        if let (other, _) = links.first(where: { $0.value.source === target && $0.value.target === source }) {
            cutLink(other, say: false)
            loopNote = " " + String(format: L.t("link.loop"), target.displayName)
        }
        let l = GhostLink(target: target, source: source, slot: slot)
        let overlay = chainOverlays[slot]
        // Resumir en segundo plano no se enseña: el origen cambia cuando quiere
        // y el fantasma parecía entrar en trance al azar. Los efectos salen
        // solo cuando el contexto viaja de verdad (onCarried).
        l.onSyncChanged = { on in
            if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil { print("LINK[\(slot)] syncing=\(on)"); fflush(stdout) }
        }
        l.onCarried = { [weak self] in self?.showCarry(slot) }
        links[slot] = l
        refreshLinkFX()
        cyclops.pulledChains.insert(slot)
        overlay.activate(true)
        overlay.attached = true
        overlay.possess()
        ghost.say(String(format: L.t(target.isClaude ? "link.on" : "link.onNoClaude"),
                         source.displayName, target.displayName) + loopNote, holdFor: loopNote.isEmpty ? 8 : 12)
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
            print("LINK[\(slot)] \(source.displayName) -> \(target.displayName) file=\(l.fileURL.path)"); fflush(stdout)
        }
        l.sync()
    }

    /// El Claude del destino acaba de recibir el resumen del origen: trance,
    /// pulsos por la cadena y chorro de bits hasta la terminal destino.
    private func showCarry(_ slot: Int) {
        guard let l = links[slot] else { return }
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
            print("CARRY[\(slot)] \(l.source.displayName) -> \(l.target.displayName)"); fflush(stdout)
        }
        let token = UUID()
        carrying[slot] = token
        chainOverlays[slot].flowing = true
        ghost.trance = true
        refreshLinkFX()
        // dos cadenas al mismo destino comparten fichero: un solo chorro
        if Date().timeIntervalSince(lastArrival[l.target.id] ?? .distantPast) > 1 {
            lastArrival[l.target.id] = Date()
            showArrival(at: l.target)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self, self.carrying[slot] == token else { return }
            self.endCarry(slot)
        }
    }

    private func endCarry(_ slot: Int) {
        carrying.removeValue(forKey: slot)
        chainOverlays[slot].flowing = false
        if carrying.isEmpty { ghost.trance = false }
        refreshLinkFX()
    }

    private func cutLink(_ slot: Int, say: Bool) {
        guard let l = links.removeValue(forKey: slot) else { return }
        l.cut()
        endCarry(slot)
        restChain(slot)
        refreshLinkFX()
        if say { ghost.say(String(format: L.t("link.off"), l.source.displayName)) }
    }

    /// Le cuenta al fantasma qué cadenas tiene puestas y cuáles traen info.
    private func refreshLinkFX() {
        cyclops.linkedSides = Set(links.keys)
        cyclops.flowingSides = Set(carrying.keys)
    }

    /// Ha llegado info nueva por una cadena: chorro de bits del fantasma a la
    /// terminal destino (o a su celda si no está a la vista) y marco encendido.
    private func showArrival(at target: TerminalSession) {
        guard let content = window?.contentView, !cyclops.isHidden else { return }
        let rect: NSRect
        if target.view.window === window, !target.view.isHiddenOrHasHiddenAncestor {
            rect = content.convert(target.view.convert(target.view.bounds, to: nil), from: nil)
        } else if let i = tabs.firstIndex(where: { $0 === target }), let f = sidebar.cellWindowFrame(i) {
            rect = content.convert(f, from: nil)
        } else { return }
        let from = CGPoint(x: cyclops.frame.midX, y: cyclops.frame.midY + 10)
        arrivalOverlay.deliver(from: from, to: rect)
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
            print("ARRIVAL -> \(target.displayName)"); fflush(stdout)
        }
    }

    private func cutAllLinks(say: Bool) {
        let n = links.count
        links.keys.sorted().forEach { cutLink($0, say: false) }
        if say, n > 0 { ghost.say(L.t("link.offAll")) }
    }

    /// El origen ha terminado algo: el resumen vivo se pone al día.
    private func linkSourceSettled(_ s: TerminalSession, from old: ActivityState, to new: ActivityState) {
        guard old == .working || old == .background, new != .working else { return }
        links.values.filter { $0.source === s }.forEach { $0.sync() }
    }

    // MARK: - Pasar contexto de otra terminal a Claude

    private func wireMenu(_ s: TerminalSession) {
        s.view.extraMenu = { [weak self, weak s] menu in
            guard let self, let s else { return }
            let item = menu.addItem(withTitle: L.t("ctx.share"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let others = self.allSessions.filter { $0 !== s }
            if others.isEmpty {
                sub.addItem(withTitle: L.t("ctx.shareNone"), action: nil, keyEquivalent: "")
            }
            for o in others {
                sub.addItem(ClosureMenuItem(title: o.displayName) { [weak self, weak s, weak o] in
                    guard let self, let s, let o else { return }
                    self.shareContext(from: o, to: s)
                })
            }
            item.submenu = sub
        }
    }

    func shareContext(from src: TerminalSession, to dst: TerminalSession) {
        let name = src.displayName
        let raw = ShareHelper.text(of: src)
        guard !raw.isEmpty else { return }
        ghost.face(.thinking, for: 45)
        ghost.say(String(format: L.t("share.working"), name), holdFor: 45)
        ShareHelper.summarize(raw) { [weak self, weak dst] summary in
            guard let self, let dst else { return }
            let how = summary == nil ? L.t("share.howRaw") : L.t("share.howLLM")
            let body = LocalLLM.redact(summary ?? ShareHelper.tail(raw))
            let text = String(format: L.t("share.header"), name, how) + "\n" + body + "\n"
            if dst.view.getTerminal().bracketedPasteMode {
                // pegado de verdad: llega entero y no se envía solo
                dst.send("\u{1B}[200~" + text + "\u{1B}[201~")
            } else {
                // un shell sin bracketed paste ejecutaría cada línea: al portapapeles
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            self.ghost.face(.party, for: 3)
            self.ghost.say(String(format: L.t(summary == nil ? "share.raw" : "share.done"), name))
            self.window?.makeFirstResponder(dst.view)
        }
    }

    /// Lanza el comando en un panel (TTY de verdad) y, al acabar, a Claude
    /// solo le llega el resumen de la salida. El panel se queda abierto con
    /// la salida entera por si quieres verla.
    private func runSummarized(_ cmd: String, for claude: TerminalSession) {
        let marker = String(UUID().uuidString.prefix(8))
        let pane = runInPane(cmd, cwd: claude.currentDirectory, marker: marker)
        let src = pane.session
        ghost.say(L.t("sum.started"), holdFor: 6)
        src.onCommandFinished = { [weak self, weak src, weak claude] finished, exit in
            guard let self, let src, finished.contains(marker) else { return }
            src.onCommandFinished = nil
            // el aviso de "terminado" puede adelantarse a las últimas líneas
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak src, weak claude] in
                guard let self, let src, let claude else { return }
                self.summarizeRun(cmd, exit: exit, out: ShareHelper.output(of: src, marker: marker), for: claude)
            }
        }
    }

    private func summarizeRun(_ cmd: String, exit: Int, out: String, for claude: TerminalSession) {
        ghost.trance = true
        ShareHelper.summarizeOutput(out, command: cmd, exit: exit) { [weak self, weak claude] summary in
            guard let self, let claude else { return }
            self.ghost.trance = false
            let body = LocalLLM.redact(summary ?? ShareHelper.tail(out, lines: 40))
            let how = summary == nil ? L.t("share.howRaw") : L.t("share.howLLM")
            let text = String(format: L.t("sum.header"), cmd, exit, how) + "\n" + body + "\n"
            if claude.view.getTerminal().bracketedPasteMode {
                claude.send("\u{1B}[200~" + text + "\u{1B}[201~")
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            // cuánto se ha ahorrado Claude (a ojo: ~4 caracteres por token)
            let before = max(1, out.count / 4), after = max(1, text.count / 4)
            if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
                print("SUM exit=\(exit) tokens \(before) -> \(after)"); fflush(stdout)
            }
            self.ghost.face(exit == 0 ? .party : .error, for: 4)
            self.ghost.say(String(format: L.t(summary == nil ? "sum.doneRaw" : "sum.done"), before, after), holdFor: 8)
            self.reveal(claude)
            self.window?.makeFirstResponder(claude.view)
        }
    }

    /// Lanza el comando en un panel nuevo con TTY de verdad (logins, contraseñas).
    @discardableResult
    private func runInPane(_ cmd: String, cwd: String?, marker: String? = nil) -> TerminalPane {
        let pane = addSidePane(.right)
        var line = cmd
        if let marker {
            // lo tecleado dice "ghost%s" y lo impreso "ghost<id>": así la marca
            // de la salida no se confunde con el eco del comando
            line = "printf '\\u27E6ghost%s\\u27E7\\n' \(marker) && " + cmd
        }
        if let cwd, !cwd.isEmpty {
            line = "cd '" + cwd.replacingOccurrences(of: "'", with: "'\\''") + "' && " + cmd
        }
        pane.session.sendWhenStarted(line + "\n")
        return pane
    }

    // MARK: - Menú de la barra de un panel

    private weak var menuPane: TerminalPane?

    /// Menú contextual de la barra: todo lo que se puede hacer con el ratón,
    /// también por si el arrastre no se te da bien. pane == nil = principal.
    private func paneMenu(for pane: TerminalPane?) -> NSMenu {
        menuPane = pane
        let m = NSMenu()
        func add(_ key: String, _ sel: Selector, enabled: Bool = true) {
            let item = m.addItem(withTitle: L.t(key), action: sel, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
        }
        add(zoomState == nil ? "pane.zoom" : "pane.unzoom", #selector(menuZoom))
        add("pane.equalize", #selector(menuEqualize))
        if pane != nil {
            m.addItem(.separator())
            add("pane.moveLeft", #selector(menuMoveLeft))
            add("pane.moveTop", #selector(menuMoveTop))
            add("pane.moveRight", #selector(menuMoveRight))
            add("pane.toTab", #selector(menuToTab))
            add("pane.toWindow", #selector(menuToWindow))
        }
        m.addItem(.separator())
        add("pane.close", #selector(menuClose))
        return m
    }

    @objc private func menuZoom() { toggleZoom(menuPane ?? mainContainer) }
    @objc private func menuEqualize() { equalizePanes() }
    @objc private func menuMoveLeft() { if let p = menuPane { applyDrop(p, zone: .left, screenPoint: .zero) } }
    @objc private func menuMoveTop() { if let p = menuPane { applyDrop(p, zone: .top, screenPoint: .zero) } }
    @objc private func menuMoveRight() { if let p = menuPane { applyDrop(p, zone: .right, screenPoint: .zero) } }
    @objc private func menuToTab() { if let p = menuPane { applyDrop(p, zone: .tab, screenPoint: .zero) } }
    @objc private func menuToWindow() {
        guard let p = menuPane else { return }
        applyDrop(p, zone: .out, screenPoint: NSEvent.mouseLocation)
    }
    @objc private func menuClose() {
        if let p = menuPane {
            p.session.terminate()
            closePane(p)
        } else {
            closeTab(activeIndex)
        }
    }



    private func showDropHint(_ zone: DropZone, in content: NSView, text: String? = nil) {
        watchDragLeftovers()
        let w = content.bounds.width, h = content.bounds.height
        switch zone {
        case .tab:
            dropHint.show(NSRect(x: 8, y: 8, width: 158, height: h - 42),
                          text: text ?? T("Pestaña", "Tab"), symbol: "sidebar.left")
        case .left:
            dropHint.show(NSRect(x: 8, y: 8, width: w * 0.30 - 8, height: h - 42),
                          text: text ?? T("Izquierda", "Left"), symbol: "rectangle.lefthalf.inset.filled")
        case .top:
            dropHint.show(NSRect(x: 8, y: h * 0.68, width: w - 16, height: h * 0.32 - 34),
                          text: text ?? T("Arriba", "Top"), symbol: "rectangle.tophalf.inset.filled")
        case .right:
            dropHint.show(NSRect(x: w * 0.48, y: 8, width: w * 0.52 - 8, height: h * 0.68 - 8),
                          text: text ?? T("Derecha", "Right"), symbol: "rectangle.righthalf.inset.filled")
        case .out, .none:
            dropHint.hide()
        }
    }

    private func applyDrop(_ pane: TerminalPane, zone: DropZone, screenPoint: NSPoint) {
        switch zone {
        case .none:
            return
        case .tab:
            // panel de vuelta a pestaña
            sidePanes.removeAll { $0 === pane }
            detachFromSplit(pane)
            let s = pane.session
            s.view.removeFromSuperview()
            addTab(session: s)
        case .left:
            guard pane.superview !== leftStack else { return }
            detachFromSplit(pane)
            attach(pane, to: .left)
        case .top:
            guard pane.superview !== topRow else { return }
            detachFromSplit(pane)
            attach(pane, to: .top)
        case .right:
            guard pane.superview !== mainPair else { return }
            detachFromSplit(pane)
            attach(pane, to: .right)
        case .out:
            // desanclar: el panel se convierte en ventana propia (misma sesión viva)
            sidePanes.removeAll { $0 === pane }
            detachFromSplit(pane)
            let session = pane.session
            (NSApp.delegate as? AppDelegate)?.openWindow(greet: false, adopting: session, at: screenPoint)
            refreshSidebar()
        }
    }

    // MARK: - Acciones

    func adjustFont(delta: CGFloat) {
        applyFontSize(fontSize + delta)
        Prefs.fontSize = fontSize
    }

    func applyFontSize(_ size: CGFloat) {
        fontSize = max(9, min(28, size))
        tabs.forEach { $0.setFontSize(fontSize) }
        sidePanes.forEach { $0.session.setFontSize(fontSize) }
    }

    func toggleCyclops() {
        cyclops.isHidden.toggle()
        if cyclops.isHidden {
            bubble.dismiss()
        }
    }

    // MARK: - Persistencia

    /// Estado serializable de la ventana completa (pestañas, paneles, marco).
    func stateSnapshot() -> [String: Any] {
        var dict: [String: Any] = [:]
        if let gw = window as? GhostWindow, gw.isSimpleFull {
            dict["frame"] = NSStringFromRect(gw.normalFrame)
            dict["fullscreen"] = true
        } else if let window { dict["frame"] = NSStringFromRect(window.frame) }
        dict["activeIndex"] = activeIndex
        dict["tabs"] = tabs.map { $0.snapshot() }
        dict["panes"] = sidePanes.map { pane -> [String: Any] in
            var d = pane.session.snapshot()
            if pane.superview === leftStack { d["dock"] = "left" }
            else if pane.superview === topRow { d["dock"] = "top" }
            else { d["dock"] = "right" }
            return d
        }
        dict["layout"] = layoutFractions()
        return dict
    }

    /// Posición de cada divisor en fracciones, para que los tamaños de los
    /// paneles sobrevivan al reinicio (antes volvían siempre al reparto por
    /// defecto y había que recolocarlo todo a mano).
    private func layoutFractions() -> [String: [Double]] {
        var out: [String: [Double]] = [:]
        for (key, split) in [("root", rootSplit), ("center", centerSplit), ("main", mainPair),
                             ("left", leftStack), ("top", topRow)] {
            if let split, !split.dividerFractions.isEmpty { out[key] = split.dividerFractions }
        }
        return out
    }

    /// Reaplica un layout guardado (se llama tras recrear pestañas y paneles).
    func applyLayout(_ fractions: [String: [Double]]) {
        let map: [String: ThinSplitView?] = ["root": rootSplit, "center": centerSplit,
                                            "main": mainPair, "left": leftStack, "top": topRow]
        for (key, f) in fractions {
            map[key]??.applyDividerFractions(f)
        }
    }

    /// Estado de la geometría en una línea, para los hooks de prueba (no hay
    /// forma de mirar la ventana desde un test, así que se imprime).
    var paneDebug: String {
        let panes = sidePanes.map { p -> String in
            let f = p.frame
            let dock = p.superview === leftStack ? "L" : p.superview === topRow ? "T" : "R"
            return "\(dock)\(Int(f.width))x\(Int(f.height))"
        }.joined(separator: ",")
        return "tabs=\(tabs.count) panes=\(sidePanes.count)[\(panes)]"
            + " main=\(Int(mainContainer.frame.width))x\(Int(mainContainer.frame.height))"
            + " zoom=\(zoomState != nil) rootHidden=\(rootSplit.isHidden)"
            + " grip=\(!mainGrip.isHidden) sidebar=\(!sidebar.isHidden)"
            + " candidates=\(paletteCandidateCount)"
    }

    /// Cuántos comandos vería la paleta ahora mismo (para los tests).
    var paletteCandidateCount: Int {
        guard let session = focusedSession() else { return -1 }
        let term = session.view.getTerminal()
        let text = String(data: term.getBufferAsData(kind: .active), encoding: .utf8) ?? ""
        return CommandScan.candidates(in: text, cols: term.cols).count
    }

    /// IDs de todas las sesiones vivas (para no borrar sus logs).
    var sessionIDs: [String] {
        tabs.map { $0.id } + sidePanes.map { $0.session.id }
    }

    /// Re-aplica el tema activo a toda la ventana en caliente.
    func applyTheme() {
        window?.backgroundColor = Theme.bg
        window?.contentView?.layer?.backgroundColor = Theme.bg.cgColor
        tabs.forEach { $0.applyTheme() }
        sidePanes.forEach { $0.applyTheme() }
        browserPanes.forEach { $0.applyTheme() }
        mainGrip.applyTheme()
        zoomHost.layer?.backgroundColor = Theme.bg.cgColor
        sidebar.applyTheme()
        refreshSidebar()
        bubble.applyTheme()
        runOffer.applyTheme()
        dropHint.applyTheme()
        [rootSplit, centerSplit, mainPair, leftStack, topRow].forEach { $0?.needsDisplay = true }
    }

    // MARK: - NSSplitViewDelegate

    /// Tamaño mínimo de un panel en el eje del split. Con 3 o 4 paneles el
    /// límite tiene que ser RELATIVO al divisor de al lado: el 110 absoluto de
    /// antes dejaba aplastar a cero los paneles del medio.
    private static let minPaneSize: CGFloat = 110

    private func boundary(_ splitView: NSSplitView, divider i: Int) -> CGFloat? {
        guard splitView.arrangedSubviews.indices.contains(i) else { return nil }
        let f = splitView.arrangedSubviews[i].frame
        return splitView.isVertical ? f.maxX : splitView.bounds.height - f.minY
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        let floorPos = dividerIndex > 0
            ? (boundary(splitView, divider: dividerIndex - 1) ?? 0) + splitView.dividerThickness
            : 0
        return max(proposedMinimumPosition, floorPos + Self.minPaneSize)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        let limit = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        let ceilPos = dividerIndex + 1 < splitView.arrangedSubviews.count - 1
            ? (boundary(splitView, divider: dividerIndex + 1) ?? limit) - splitView.dividerThickness
            : limit
        return min(proposedMaximumPosition, ceilPos - Self.minPaneSize)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        if let cubeObserver { NotificationCenter.default.removeObserver(cubeObserver) }
        cubeObserver = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let talkKeyMonitor { NSEvent.removeMonitor(talkKeyMonitor) }
        talkKeyMonitor = nil
        if wantsListen || GhostEars.shared.listening { stopListening() }
        if let optionMouseMonitor { NSEvent.removeMonitor(optionMouseMonitor) }
        optionMouseMonitor = nil
        if let linkMonitor { NSEvent.removeMonitor(linkMonitor) }
        linkMonitor = nil
        extrasObservers.forEach { NotificationCenter.default.removeObserver($0) }
        extrasObservers = []
        // matar los shells para no dejar zombies
        tabs.forEach { $0.terminate() }
        sidePanes.forEach { $0.session.terminate() }
        onClose?(self)
    }
}
