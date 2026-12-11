import AppKit

// Ghost: fantasmita pixel art de un solo ojo que flota sobre el terminal.
// La pupila sigue al ratón, parpadea, ondea al flotar, arrastra cadenas con
// física de verdad y suelta glitches. Arrastrable; el click, el soltarlo y el
// soltarle cosas encima los decide quien lo monta (ver Ghost.swift).
final class CyclopsView: NSView {

    enum Face {
        case normal
        case error    // pupila roja + ceño
        case sleepy   // ojo cerrado + z
        case thinking // pupila orbitando + ruedita
        case reading  // brazos con lupa mirando un documento + ruedita
        case party    // bote + brillo
        case asking   // te está preguntando algo: "!" sobre la cabeza y te mira
        case watching // de guardia sobre un comando: ojo entrecerrado
        case trance   // médium: la info de otra terminal le pasa por dentro
        case listening // le estás hablando: se inclina, ojo abierto y ondas
    }

    /// Volumen de tu voz 0...1 mientras escucha (mueve las ondas).
    var listenLevel: CGFloat = 0 {
        didSet { smoothLevel = max(listenLevel, smoothLevel * 0.85) }
    }
    private var smoothLevel: CGFloat = 0

    /// Mantenerlo pulsado = hablarle. Empieza al pasar el umbral sin arrastrar.
    var onHoldBegan: (() -> Void)?
    var onHoldEnded: (() -> Void)?
    private var holdTimer: Timer?
    private var holding = false

    /// Halo de color alrededor del cuerpo (estado de la terminal, de la máquina
    /// o del estate). nil = el resplandor azulado de siempre.
    var aura: NSColor? {
        didSet { applyAura() }
    }

    /// Nerviosismo 0...1: acelera el flotar y multiplica los glitches. Lo usa
    /// el pulso de sistema cuando la máquina va ahogada.
    var agitation: CGFloat = 0

    /// Contexto usado del Claude con el foco, 0...1; nil = no hay Claude. La
    /// sábana se llena (ContextFill.swift). Una caída fuerte = compact.
    var contextFill: CGFloat? {
        didSet {
            guard contextFill != oldValue else { return }
            let skirtY = 14 - 2 * Self.pixel
            _ = fillState.retarget(from: oldValue, to: contextFill,
                                   spillAt: (x: Self.xPad + 3 * Self.pixel ... Self.xPad + 20 * Self.pixel, y: skirtY))
        }
    }
    private var fillState = ContextFillState()

    var face: Face = .normal { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?
    var onMoved: (() -> Void)?
    var onDropped: ((NSPoint) -> Void)?   // punto en pantalla al soltar tras arrastre
    /// Le han soltado cosas encima (rutas de fichero o texto suelto).
    var onStashed: (([StashItem]) -> Void)?
    /// En el panel de escritorio el arrastre mueve la ventana, no la vista.
    var dragMovesWindow = false

    /// Tirar de una cadena (⌥+arrastrar, o cogerla por un eslabón): qué cadena
    /// (0 = izquierda, 1 = derecha), fase y punto en coordenadas de la ventana.
    /// Sin esto, el arrastre mueve al bicho.
    enum ChainPhase { case began, moved, ended }
    var onChainDrag: ((Int, ChainPhase, NSPoint) -> Void)?
    /// Cadenas estiradas fuera (las pinta el overlay, no él).
    var pulledChains: Set<Int> = []
    /// Cadenas enganchadas a otra terminal y las que ahora traen información.
    /// Con las dos enganchadas se pone en modo tech: le fluye por dentro.
    var linkedSides: Set<Int> = []
    var flowingSides: Set<Int> = []
    private var dual: Bool { linkedSides.count == 2 }
    private var chainDragging: Int?

    private var dragStart: NSPoint?
    private var didDrag = false

    private static let pixel: CGFloat = 3
    private static let xPad: CGFloat = 22   // margen para cadenas y paseillo lateral
    private let scale: CGFloat = CyclopsView.pixel
    private var phase: CGFloat = 0
    private var blinkUntil = Date.distantPast
    private var nextBlink = Date().addingTimeInterval(3)
    private var glitchFrames = 0
    private var nextGlitch = Date().addingTimeInterval(8)
    private var followX: CGFloat = 0
    private var followY: CGFloat = 0
    private var timer: Timer?

    // gestos espontáneos de idle
    enum Gesture { case none, flip, hop, look, nod, shake }
    private var gesture: Gesture = .none
    private var gestureStart = Date.distantPast

    /// Hace un gesto a petición (respuesta a lo que le dices).
    func play(_ g: Gesture, for seconds: TimeInterval = 1.0) {
        gesture = g
        gestureStart = Date()
        gestureUntil = Date().addingTimeInterval(seconds)
        nextGesture = Date().addingTimeInterval(Double.random(in: 14...30))
    }
    private var gestureUntil = Date.distantPast
    private var nextGesture = Date().addingTimeInterval(12)

    // cadenas con física Verlet (coordenadas del superview, para que sientan
    // el movimiento del fantasma al arrastrarlo y el suelo de la ventana)
    private struct ChainNode { var p: CGPoint; var old: CGPoint }
    private var chains: [[ChainNode]] = []
    private let chainNodes = 11
    private var chainSpacing: CGFloat { scale * 1.8 }

    // trance a lo Abe's Oddysee: motas de energía que se enroscan hacia el
    // cuerpo, ondas de cántico que se abren y un arco eléctrico entre las manos
    private struct Mote { var a: CGFloat; var r: CGFloat; var life: CGFloat; var spin: CGFloat }
    private var motes: [Mote] = []
    private var rings: [CGFloat] = []       // 0 = recién nacida, 1 = disuelta
    private var arc: [CGPoint] = []
    private var arcAge = 0

    // bits 0/1 entrando por las cadenas hacia el cuerpo
    private struct InBit { var side: Int; var t: CGFloat; var bit: Int; var lift: CGFloat }
    private var inBits: [InBit] = []

    // Paleta fantasma
    private static let outline = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.12, alpha: 1)
    private static let body    = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.98, alpha: 1)
    private static let shade   = NSColor(srgbRed: 0.78, green: 0.80, blue: 0.88, alpha: 1)
    private static let eyeW    = NSColor.white
    private static let pupilC  = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.12, alpha: 1)
    private static let angryC  = NSColor(srgbRed: 0.85, green: 0.15, blue: 0.12, alpha: 1)
    private static let metal   = NSColor(srgbRed: 0.66, green: 0.69, blue: 0.76, alpha: 1)
    private static let metalD  = NSColor(srgbRed: 0.42, green: 0.44, blue: 0.52, alpha: 1)

    // 24 x 22 celdas. K contorno, W cuerpo, w sombra, E interior del ojo
    private static let grid: [String] = [
        ".........KKKKKK.........",
        ".......KKWWWWWWKK.......",
        "......KWWWWWWWWWWK......",
        ".....KWWWWWWWWWWWWK.....",
        "....KWWWWWWWWWWWWWWK....",
        "....KWWWKKEEEEKKWWWK....",
        "...KWWWKEEEEEEEEKWWWK...",
        "...KWWWKEEEEEEEEKWWWK...",
        "...KWWWKEEEEEEEEKWWWK...",
        "...KWWWWKKEEEEKKWWWWK...",
        "...KWWWWWWKKKKWWWWWWK...",
        "..KWWWWWWWWWWWWWWWWWWK..",
        "..KWWWWWWWWWWWWWWWWWWK..",
        "..KWwWWWWWWWWWWWWWWwWK..",
        "..KWwWWWWWWWWWWWWWWwWK..",
        "..KWwWWWWWWWWWWWWWWwWK..",
        "..KWwwWWWWWWWWWWWWwwWK..",
        "..KWwwWWWWWWWWWWWWwwWK..",
        "..KWwwWWWWWWWWWWWWwwWK..",
        "..KWwWWWWWWWWWWWWWWwWK..",
        "..KWWWWKWWWWKKWWWWKWWK..",
        "...KKKK.KKKK..KKKK.KK...",
    ]

    private static let eyeCols = 8...15
    private static let eyeRows = 5...9

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.shadowColor = NSColor(srgbRed: 0.75, green: 0.85, blue: 1.0, alpha: 1).cgColor
        layer?.shadowOpacity = 0.45
        layer?.shadowRadius = 9
        layer?.shadowOffset = .zero
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
        registerForDraggedTypes([.fileURL, .string])
    }

    private static let baseGlow = NSColor(srgbRed: 0.75, green: 0.85, blue: 1.0, alpha: 1)

    private func applyAura() {
        let c = aura ?? Self.baseGlow
        layer?.shadowColor = c.cgColor
        layer?.shadowOpacity = aura == nil ? 0.45 : 0.95
        layer?.shadowRadius = aura == nil ? 9 : 13
    }

    // MARK: - El cajón: soltarle ficheros o texto encima

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        stashItems(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let items = stashItems(sender)
        guard !items.isEmpty else { return false }
        onStashed?(items)
        return true
    }

    private func stashItems(_ sender: NSDraggingInfo) -> [StashItem] {
        let pb = sender.draggingPasteboard
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: opts) as? [URL], !urls.isEmpty {
            return urls.map { StashItem(kind: .path, text: $0.path) }
        }
        if let text = pb.string(forType: .string),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [StashItem(kind: .text, text: text)]
        }
        return []
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate() }

    static var spriteSize: NSSize {
        NSSize(width: CGFloat(grid[0].count) * pixel + xPad * 2,
               height: CGFloat(grid.count) * pixel + 44)
    }

    /// Render estático del sprite (para la intro y otros usos).
    static func spriteImage(pixel: CGFloat) -> NSImage {
        let cols = grid[0].count
        let rows = grid.count
        let size = NSSize(width: CGFloat(cols) * pixel, height: CGFloat(rows) * pixel)
        let img = NSImage(size: size)
        img.lockFocus()
        NSGraphicsContext.current?.cgContext.setShouldAntialias(false)
        for (r, line) in grid.enumerated() {
            for (c, ch) in line.enumerated() {
                let color: NSColor?
                switch ch {
                case "K": color = outline
                case "W": color = body
                case "w": color = shade
                case "E": color = eyeW
                default:  color = nil
                }
                guard let color else { continue }
                color.setFill()
                NSRect(x: CGFloat(c) * pixel, y: CGFloat(rows - 1 - r) * pixel,
                       width: pixel, height: pixel).fill()
            }
        }
        // pupila centrada
        pupilC.setFill()
        NSRect(x: (CGFloat(eyeCols.lowerBound + eyeCols.count / 2) - 1) * pixel,
               y: CGFloat(rows - 1 - eyeRows.upperBound + eyeRows.count / 2 - 1) * pixel,
               width: pixel * 2, height: pixel * 2).fill()
        img.unlockFocus()
        return img
    }

    /// Susto: ráfaga de glitches mientras cuenta la historia.
    func spook() {
        glitchFrames = 14
    }

    func lookToward(windowPoint: NSPoint) {
        guard let sp = superview?.convert(windowPoint, from: nil) else { return }
        let center = NSPoint(x: frame.midX, y: frame.midY)
        followX = max(-1, min(1, (sp.x - center.x) / 260))
        followY = max(-1, min(1, (sp.y - center.y) / 260))
    }

    /// ¿Hay alguien mirando? (ventana visible y no tapada del todo). La
    /// oclusión se toma con 2s de margen: al abrir una ventana AppKit tarda un
    /// pelín en decir que se ve, y sin ese margen la intro salía congelada.
    private var isOnScreen: Bool {
        guard !isHidden, let win = window, win.isVisible else { return false }
        if win.occlusionState.contains(.visible) {
            lastSeenAt = Date()
            return true
        }
        return Date().timeIntervalSince(lastSeenAt) < 2
    }
    private var lastSeenAt = Date()
    private var frameParity = false

    /// Movimiento actual del cuerpo (compartido entre dibujo y física).
    private var motion: (baseY: CGFloat, sway: CGFloat) {
        var bobAmp: CGFloat = (face == .party) ? 7 : 4
        if face == .asking { bobAmp = 8 }
        if face == .trance {
            // levita: más alto, lento, casi sin balanceo, como en una sesión de espiritismo
            return (20 + sin(phase * 0.6) * 3, sin(phase * 0.3) * 1.2)
        }
        if gesture == .hop { bobAmp = 9 }
        if face == .listening {
            // se acerca a escucharte: más quieto, un pelín más alto y ladeado
            // hacia ti, temblando con tu voz
            let lean = 5 + smoothLevel * 2
            return (16 + sin(phase * 0.8) * 1.5 + smoothLevel * 3, lean)
        }
        let t = CGFloat(Date().timeIntervalSince(gestureStart))
        if gesture == .nod {
            // dos cabezazos: sí, sí
            return (14 - abs(sin(t * 2 * .pi * 1.6)) * 7, sin(phase * 0.55) * 3.5)
        }
        if gesture == .shake {
            // no, no: vaivén lateral que se apaga
            return (14 + sin(phase) * 2, sin(t * 2 * .pi * 2.6) * 9 * max(0, 1 - t / 1.1))
        }
        let bob = (gesture == .hop ? sin(phase * 3.2) : sin(phase)) * bobAmp
        // pensando: paseillo lateral, y las cadenas hacen pendulo por la fisica
        // tanh endurece el seno: pausa breve en cada lado y arranque brusco
        // hacia el otro, para que las cadenas den el latigazo
        let sway = face == .thinking
            ? tanh(sin(phase * 0.9) * 3.2) * 16
            : sin(phase * 0.55) * 3.5
        return (14 + bob, sway)
    }

    private func tick() {
        // con la ventana tapada u oculta no hay a quién enseñarle nada: el
        // sprite se congela y deja de comerse CPU (30fps de pixel art no son
        // gratis, y el fantasma de escritorio está siempre en pantalla)
        guard isOnScreen else {
            // sin nadie mirando, el contexto salta al nivel sin animarlo
            fillState.settle(at: contextFill ?? 0)
            return
        }
        // Ahorro: quieto de cara y en una ventana que no tienes delante (o en
        // el panel de escritorio, que nunca es la ventana activa), pinta a la
        // mitad de fotogramas. Con algo que contar vuelve a 30fps.
        frameParity = !frameParity
        let lively = face != .normal || smoothLevel > 0.01 || gesture != .none || glitchFrames > 0 || agitation > 0 || !pulledChains.isEmpty || !linkedSides.isEmpty || hoverGrab != nil || fillState.busy || abs((contextFill ?? 0) - fillState.shown) > 0.001
        if !lively, window?.isKeyWindow != true, frameParity { return }
        phase += 0.05 + agitation * 0.06
        let now = Date()
        if now > nextBlink {
            blinkUntil = now.addingTimeInterval(0.14)
            nextBlink = now.addingTimeInterval(Double.random(in: 2.5...6))
        }
        if glitchFrames > 0 { glitchFrames -= 1 }
        else if now > nextGlitch {
            glitchFrames = 3
            // cuanto más ahogada la máquina, más a menudo glitchea
            let calm = Double(1 - min(1, max(0, agitation)))
            nextGlitch = now.addingTimeInterval(Double.random(in: 0.8...2.4) + calm * 7)
        }
        if now > gestureUntil { gesture = .none }
        if face != .listening { smoothLevel *= 0.8 } else { smoothLevel *= 0.94 }
        if face == .normal, gesture == .none, now > nextGesture {
            gesture = [.flip, .hop, .look].randomElement()!
            gestureUntil = now.addingTimeInterval(gesture == .look ? 1.8 : 1.0)
            nextGesture = now.addingTimeInterval(Double.random(in: 14...30))
        }
        stepChains()
        refreshHover()
        stepTrance()
        stepBits()
        fillState.step(target: contextFill ?? 0, phase: phase)
        needsDisplay = true
    }

    // MARK: - Física de cadenas

    /// Donde nace cada cadena (0 = costado izquierdo, 1 = derecho), en
    /// coordenadas del superview.
    func chainHookPoint(_ slot: Int) -> CGPoint { chainAnchors()[slot] }

    /// ¿El punto (coordenadas de la ventana) cae sobre un eslabón colgante? La
    /// más cercana de las dos, con margen generoso: la cadena se mueve y un
    /// radio de 9px hacía fallar el agarre una y otra vez. Los dos primeros
    /// eslabones quedan fuera, pegados al cuerpo, para que ahí se arrastre al bicho.
    private func chainHit(_ windowPoint: NSPoint) -> (slot: Int, node: CGPoint)? {
        guard let sp = superview?.convert(windowPoint, from: nil) else { return nil }
        var best: (slot: Int, node: CGPoint, d: CGFloat)?
        for c in chains.indices where !pulledChains.contains(c) {
            for n in chains[c].dropFirst(2) where bounds.contains(convert(n.p, from: superview)) {
                let d = hypot(n.p.x - sp.x, n.p.y - sp.y)
                if d < Self.chainGrabRadius, d < (best?.d ?? .infinity) { best = (c, n.p, d) }
            }
        }
        return best.map { ($0.slot, $0.node) }
    }
    private static let chainGrabRadius: CGFloat = 15

    /// Qué cadena cogería un click en ese punto ahora mismo: la que está bajo
    /// el cursor o, con ⌥, la del costado por el que lo coges. Lo mismo que
    /// usa mouseDown, para que el punto de aviso nunca mienta.
    private func grabCandidate(_ windowPoint: NSPoint, option: Bool) -> (slot: Int, node: CGPoint)? {
        guard onChainDrag != nil, !dragMovesWindow else { return nil }
        if let hit = chainHit(windowPoint) { return hit }
        guard option else { return nil }
        let local = convert(windowPoint, from: nil)
        let slot = local.x < bounds.midX ? 0 : 1
        guard !pulledChains.contains(slot), chains.indices.contains(slot) else { return nil }
        return (slot, chainHookPoint(slot))
    }

    /// Aviso antes de coger: cadena bajo el cursor (y dónde), o nil.
    private var hoverGrab: (slot: Int, node: CGPoint)?
    private var mouseInside = false
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        hoverArea = a
    }
    override func mouseEntered(with event: NSEvent) { mouseInside = true; refreshHover() }
    override func mouseMoved(with event: NSEvent) { mouseInside = true; refreshHover() }
    override func mouseExited(with event: NSEvent) {
        mouseInside = false
        hoverGrab = nil
    }

    /// Recalcula el aviso (también cada tick: la cadena se mueve sola y ⌥ se
    /// puede pulsar sin mover el ratón).
    private func refreshHover() {
        guard mouseInside, chainDragging == nil, let win = window else {
            hoverGrab = nil
            return
        }
        let wp = win.mouseLocationOutsideOfEventStream
        hoverGrab = grabCandidate(wp, option: NSEvent.modifierFlags.contains(.option))
    }

    private func chainAnchors() -> [CGPoint] {
        let m = motion
        let rows = CGFloat(Self.grid.count)
        let ay = (rows - 14) * scale + m.baseY
        return [
            CGPoint(x: frame.minX + Self.xPad + 1.0 * scale + m.sway, y: frame.minY + ay),
            CGPoint(x: frame.minX + Self.xPad + 23.0 * scale + m.sway, y: frame.minY + ay),
        ]
    }

    private func stepChains() {
        guard superview != nil else { return }
        let anchors = chainAnchors()
        if chains.count != anchors.count {
            chains = anchors.map { a in
                (0..<chainNodes).map { i in
                    let p = CGPoint(x: a.x, y: a.y - CGFloat(i) * chainSpacing)
                    return ChainNode(p: p, old: p)
                }
            }
        }
        let floorY: CGFloat = 6   // suelo: borde inferior de la ventana
        for c in chains.indices {
            chains[c][0].p = anchors[c]
            chains[c][0].old = anchors[c]
            for i in 1..<chainNodes {
                var n = chains[c][i]
                let vx = (n.p.x - n.old.x) * 0.94
                let vy = (n.p.y - n.old.y) * 0.94
                n.old = n.p
                n.p.x += vx + sin(phase * 0.8 + CGFloat(i) * 0.5 + CGFloat(c) * 2) * 0.12
                n.p.y += vy - 2.1   // gravedad
                if n.p.y < floorY {
                    n.p.y = floorY
                    n.p.x -= vx * 0.55   // fricción con el suelo
                }
                chains[c][i] = n
            }
            // restricciones de distancia entre eslabones (3 pasadas)
            for _ in 0..<3 {
                chains[c][0].p = anchors[c]
                for i in 0..<(chainNodes - 1) {
                    let a = chains[c][i].p
                    let b = chains[c][i + 1].p
                    let dx = b.x - a.x
                    let dy = b.y - a.y
                    let dist = max(0.001, sqrt(dx * dx + dy * dy))
                    let diff = (dist - chainSpacing) / dist
                    if i == 0 {
                        chains[c][i + 1].p.x -= dx * diff
                        chains[c][i + 1].p.y -= dy * diff
                    } else {
                        chains[c][i].p.x += dx * diff * 0.5
                        chains[c][i].p.y += dy * diff * 0.5
                        chains[c][i + 1].p.x -= dx * diff * 0.5
                        chains[c][i + 1].p.y -= dy * diff * 0.5
                    }
                }
            }
        }
    }

    // MARK: - Arrastrable (y click = resumen)

    override func mouseDown(with event: NSEvent) {
        dragStart = convert(event.locationInWindow, from: nil)
        didDrag = false
        holding = false
        holdTimer?.invalidate()
        if onHoldBegan != nil, !event.modifierFlags.contains(.option) {
            // quieto un momento sobre él = le vas a hablar
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                guard let self, !self.didDrag, self.chainDragging == nil else { return }
                self.holding = true
                self.onHoldBegan?()
            }
        }
        chainDragging = nil
        chainDragging = grabCandidate(event.locationInWindow,
                                      option: event.modifierFlags.contains(.option))?.slot
        hoverGrab = nil
        if let c = chainDragging {
            pulledChains.insert(c)
            onChainDrag?(c, .began, event.locationInWindow)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if holding { return }   // le estás hablando: no se mueve
        if let dragStart, holdTimer?.isValid == true {
            let p = convert(event.locationInWindow, from: nil)
            if hypot(p.x - dragStart.x, p.y - dragStart.y) < 4 { return }   // temblor de dedo
            holdTimer?.invalidate()
        }
        if dragMovesWindow {
            didDrag = true
            guard let win = window else { return }
            var f = win.frame
            f.origin.x += event.deltaX
            f.origin.y -= event.deltaY
            win.setFrameOrigin(f.origin)
            return
        }
        if let c = chainDragging {
            didDrag = true
            onChainDrag?(c, .moved, event.locationInWindow)
            return
        }
        guard let dragStart, let sv = superview else { return }
        didDrag = true
        let p = sv.convert(event.locationInWindow, from: nil)
        var origin = NSPoint(x: p.x - dragStart.x, y: p.y - dragStart.y)
        origin.x = max(0, min(sv.bounds.width - frame.width, origin.x))
        origin.y = max(0, min(sv.bounds.height - frame.height - 30, origin.y))
        setFrameOrigin(origin)
        onMoved?()
    }

    override func mouseUp(with event: NSEvent) {
        holdTimer?.invalidate()
        holdTimer = nil
        if holding {
            holding = false
            dragStart = nil
            didDrag = false
            onHoldEnded?()
            return
        }
        if dragMovesWindow {
            if !didDrag { onClick?() }
            if let win = window {
                UserDefaults.standard.set(NSStringFromPoint(win.frame.origin), forKey: "ghost.deskOrigin")
            }
            dragStart = nil
            didDrag = false
            return
        }
        if let c = chainDragging {
            chainDragging = nil
            dragStart = nil
            didDrag = false
            onChainDrag?(c, .ended, event.locationInWindow)
            return
        }
        if didDrag, let sv = superview {
            UserDefaults.standard.set(sv.bounds.width - frame.maxX, forKey: "ciclope.dx")
            UserDefaults.standard.set(frame.minY, forKey: "ciclope.dy")
            onDropped?(NSEvent.mouseLocation)
        } else {
            onClick?()
        }
        dragStart = nil
        didDrag = false
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    static var savedOffset: (dx: CGFloat, dy: CGFloat) {
        let d = UserDefaults.standard
        let dx = d.object(forKey: "ciclope.dx") as? CGFloat ?? 24
        let dy = d.object(forKey: "ciclope.dy") as? CGFloat ?? 16
        return (max(0, dx), max(0, dy))
    }

    // MARK: - Dibujo

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setShouldAntialias(false)

        let rows = Self.grid.count
        let cols = Self.grid[0].count
        let m = motion
        let baseY = m.baseY
        let sway = m.sway
        let blinking = face == .sleepy || (face != .trance && Date() < blinkUntil)

        drawChains()
        drawGrabHint(ctx: ctx)
        if face == .trance { drawChantRings(ctx: ctx, rows: rows, baseY: baseY, sway: sway) }
        if dual { drawRGBSplit(ctx: ctx, rows: rows, baseY: baseY, sway: sway) }

        for (r, line) in Self.grid.enumerated() {
            var gx: CGFloat = 0
            if glitchFrames > 0 && r % 3 == Int(phase * 10) % 3 {
                gx = CGFloat(Int.random(in: -2...2))
            }
            var waveX: CGFloat = 0
            if r >= rows - 4 {
                waveX = (sin(phase * 2 + CGFloat(r)) * 1.5).rounded()
            }
            if face == .trance {
                // reverbera como el aire caliente: cada fila tiembla a su ritmo
                waveX += (sin(phase * 7 + CGFloat(r) * 0.9) * 1.6).rounded()
            }
            // modo tech: una scanline que baja por el cuerpo cada pocas filas
            let scanRow = dual && (r + Int(phase * 8)) % 5 == 0
            for (cIdx, ch) in line.enumerated() {
                var color: NSColor?
                switch ch {
                case "K": color = Self.outline
                case "W": color = bodyNow
                case "w": color = shadeNow
                case "E": color = blinking ? Self.body : Self.eyeW
                default:  color = nil
                }
                if scanRow, ch == "W" || ch == "w" {
                    color = color?.blended(withFraction: 0.45, of: Self.tranceC)
                }
                if fillState.shown > 0.005, ch == "W" || ch == "w" {
                    // contexto: líquido de abajo arriba con superficie ondulada
                    let fromBottom = CGFloat(rows - 1 - r) + 0.5
                    let surf = fillState.surface(col: cIdx, phase: phase)
                    if fromBottom < surf {
                        let meniscus = surf - fromBottom < 1
                        let liquid = ContextFillState.liquid(fillState.shown)
                        let tint = meniscus ? (liquid.blended(withFraction: 0.35, of: .white) ?? liquid) : liquid
                        color = color?.blended(withFraction: meniscus ? 0.75 : (ch == "w" ? 0.68 : 0.55), of: tint)
                    }
                }
                guard let color else { continue }
                color.setFill()
                let col = gesture == .flip ? (cols - 1 - cIdx) : cIdx
                let x = Self.xPad + CGFloat(col) * scale + gx + sway + waveX
                let y = CGFloat(rows - 1 - r) * scale + baseY
                ctx.fill(CGRect(x: x, y: y, width: scale, height: scale))
            }
        }

        drawEyeDetail(ctx: ctx, rows: rows, baseY: baseY, sway: sway, blinking: blinking)
        drawInBits(ctx: ctx, rows: rows, baseY: baseY, sway: sway)
        drawContextExtras(ctx: ctx, state: fillState, rows: rows, baseY: baseY,
                          sway: sway, scale: scale, xPad: Self.xPad)

        if face == .sleepy {
            drawZ(ctx: ctx, rows: rows, baseY: baseY)
        }
        if face == .asking {
            drawBang(ctx: ctx, rows: rows, baseY: baseY, sway: sway)
        }
        if face == .trance {
            drawTrance(ctx: ctx, rows: rows, baseY: baseY, sway: sway)
            drawChantArms(ctx: ctx, baseY: baseY, sway: sway)
        }
        if face == .thinking || face == .reading {
            drawSpinner(ctx: ctx, rows: rows, baseY: baseY, sway: sway)
        }
        if face == .listening {
            drawListening(ctx: ctx, rows: rows, baseY: baseY, sway: sway)
        }
        if face == .reading {
            drawReading(ctx: ctx, rows: rows, baseY: baseY, sway: sway)
        }
    }

    /// Brazos fantasma sujetando una lupa sobre un documento (modo inspección).
    private func drawReading(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        let s = scale
        let originX = Self.xPad + sway
        // documento: hoja blanca con renglones, abajo a la izquierda del cuerpo
        let docX = originX + 1.5 * s
        let docY = baseY - 5 * s
        Self.body.setFill()
        ctx.fill(CGRect(x: docX, y: docY, width: 8 * s, height: 10 * s))
        Self.outline.setFill()
        ctx.fill(CGRect(x: docX, y: docY, width: 8 * s, height: s * 0.5))          // borde inf
        ctx.fill(CGRect(x: docX, y: docY + 10 * s - s * 0.5, width: 8 * s, height: s * 0.5)) // sup
        Self.shade.setFill()
        for i in 0..<4 {   // renglones
            ctx.fill(CGRect(x: docX + s, y: docY + s * 2 + CGFloat(i) * 2 * s,
                            width: 6 * s, height: s * 0.6))
        }
        // brazo: línea de cuerpo desde el costado hasta la lupa
        let armWave = sin(phase * 2.5) * s   // la lupa se mueve escaneando
        let lensX = docX + 5 * s + armWave
        let lensY = docY + 6 * s
        Self.body.setFill()
        for i in 0..<4 {
            ctx.fill(CGRect(x: originX + 6 * s + CGFloat(i) * s,
                            y: baseY + 2 * s - CGFloat(i) * s,
                            width: s, height: s))
        }
        // lupa: aro + mango
        let r = 2.4 * s
        ctx.saveGState()
        ctx.setShouldAntialias(true)
        ctx.setLineWidth(s)
        Self.metal.setStroke()
        ctx.strokeEllipse(in: CGRect(x: lensX - r, y: lensY - r, width: r * 2, height: r * 2))
        // cristal
        NSColor(srgbRed: 0.6, green: 0.85, blue: 1.0, alpha: 0.3).setFill()
        ctx.fillEllipse(in: CGRect(x: lensX - r + s, y: lensY - r + s, width: r * 2 - 2 * s, height: r * 2 - 2 * s))
        // mango
        Self.metalD.setStroke()
        ctx.setLineWidth(s * 1.2)
        ctx.move(to: CGPoint(x: lensX + r * 0.7, y: lensY - r * 0.7))
        ctx.addLine(to: CGPoint(x: lensX + r * 1.6, y: lensY - r * 1.6))
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Cadenas: eslabones rotados siguiendo la curva, alternando eslabón plano
    /// (aro hueco) y eslabón de canto (barra fina), como una cadena de verdad.
    private func drawChains() {
        guard !chains.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.setShouldAntialias(true)   // los aros rotados lo agradecen
        for (ci, chain) in chains.enumerated() {
            if pulledChains.contains(ci) { continue }   // esa la pinta estirada el overlay
            for i in 0..<(chainNodes - 1) {
                let a = chain[i].p
                let b = chain[i + 1].p
                let mx = (a.x + b.x) / 2 - frame.minX
                let my = (a.y + b.y) / 2 - frame.minY
                let angle = atan2(b.y - a.y, b.x - a.x)
                ctx.saveGState()
                ctx.translateBy(x: mx, y: my)
                ctx.rotate(by: angle)
                if i % 2 == 0 {
                    // eslabón plano: aro hueco a lo largo del segmento
                    let len = chainSpacing * 1.55
                    let w = scale * 2.0
                    let rect = CGRect(x: -len / 2, y: -w / 2, width: len, height: w)
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: w / 2, cornerHeight: w / 2, transform: nil))
                    ctx.setLineWidth(scale * 0.85)
                    ctx.setStrokeColor(Self.metal.cgColor)
                    ctx.strokePath()
                } else {
                    // eslabón de canto: barra fina que une los aros
                    let len = chainSpacing * 1.1
                    let w = scale * 0.9
                    let rect = CGRect(x: -len / 2, y: -w / 2, width: len, height: w)
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: w / 2, cornerHeight: w / 2, transform: nil))
                    ctx.setFillColor(Self.metalD.cgColor)
                    ctx.fillPath()
                }
                ctx.restoreGState()
            }
        }
        ctx.restoreGState()
    }

    /// El aviso: la cadena que vas a coger se ilumina entera y un punto
    /// latiendo marca el eslabón por el que la agarras.
    private func drawGrabHint(ctx: CGContext) {
        guard let g = hoverGrab, chains.indices.contains(g.slot) else { return }
        ctx.saveGState()
        ctx.setShouldAntialias(true)
        let pts = chains[g.slot].map { CGPoint(x: $0.p.x - frame.minX, y: $0.p.y - frame.minY) }
        let path = CGMutablePath()
        path.addLines(between: pts)
        ctx.addPath(path)
        ctx.setLineWidth(7)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setStrokeColor(Self.tranceC.withAlphaComponent(0.28 + 0.1 * sin(phase * 6)).cgColor)
        ctx.strokePath()
        let p = CGPoint(x: g.node.x - frame.minX, y: g.node.y - frame.minY)
        let beat = 0.5 + 0.5 * sin(phase * 8)
        for (r, a) in [(9 + 3 * beat, 0.22), (5.5, 0.55), (3, 1.0)] as [(CGFloat, CGFloat)] {
            ctx.setFillColor((r <= 3 ? NSColor.white : Self.tranceC).withAlphaComponent(a).cgColor)
            ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
        }
        ctx.restoreGState()
    }

    private func drawEyeDetail(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat, blinking: Bool) {
        let eyeX = Self.xPad + CGFloat(Self.eyeCols.lowerBound) * scale + sway
        let eyeY = CGFloat(rows - 1 - Self.eyeRows.upperBound) * scale + baseY
        let eyeW = CGFloat(Self.eyeCols.count) * scale
        let eyeH = CGFloat(Self.eyeRows.count) * scale

        if blinking {
            Self.outline.setFill()
            ctx.fill(CGRect(x: eyeX + scale, y: eyeY + eyeH / 2 - scale / 2,
                            width: eyeW - scale * 2, height: scale))
            return
        }

        if face == .trance {
            // ojo en blanco que brilla: la pupila se va arriba del todo
            let glow = 0.55 + 0.45 * sin(phase * 3)
            Self.tranceC.withAlphaComponent(glow).setFill()
            ctx.fill(CGRect(x: eyeX + scale, y: eyeY, width: eyeW - scale * 2, height: eyeH))
            Self.eyeW.setFill()
            ctx.fill(CGRect(x: eyeX + eyeW / 2 - scale, y: eyeY + eyeH - scale * 1.6,
                            width: scale * 2, height: scale * 1.2))
            if dual { drawEyeBit(ctx: ctx, eyeX: eyeX, eyeY: eyeY, eyeW: eyeW, eyeH: eyeH) }
            return
        }
        if dual, !blinking {
            // con las dos cadenas el ojo es una pantalla: 0/1 pasando
            drawEyeBit(ctx: ctx, eyeX: eyeX, eyeY: eyeY, eyeW: eyeW, eyeH: eyeH)
            return
        }
        var px = followX
        var py = followY
        if face == .asking {
            // te busca a ti: la pupila se planta en el centro y vibra un pelín
            px = sin(phase * 4) * 0.15
            py = 0
        } else if face == .thinking {
            px = cos(phase * 2.2)
            py = sin(phase * 2.2)
        } else if face == .listening {
            // te mira a ti, fijo, y la pupila se dilata con tu voz
            px = -0.35
            py = 0.15
        } else if gesture == .look {
            px = sin(phase * 3.5) * 1.2
            py = 0.2
        } else if gesture == .flip {
            px = -px
        }
        let pupilColor = (face == .error) ? Self.angryC : Self.pupilC
        pupilColor.setFill()
        let cx = eyeX + eyeW / 2 - scale + (px * 1.5 * scale).rounded()
        let cy = eyeY + eyeH / 2 - scale + (py * scale).rounded()
        ctx.fill(CGRect(x: cx, y: cy, width: scale * 2, height: scale * 2))
        if face == .listening, smoothLevel > 0.25 {
            ctx.fill(CGRect(x: cx - scale * 0.5, y: cy - scale * 0.5, width: scale * 3, height: scale * 3))
        }
        if face == .listening {
            // brillo de "te estoy atendiendo"
            Self.eyeW.setFill()
            ctx.fill(CGRect(x: cx + scale * 1.2, y: cy + scale * 1.2,
                            width: scale * 0.8, height: scale * 0.8))
        }

        if face == .party {
            Self.eyeW.setFill()
            ctx.fill(CGRect(x: cx + scale * 1.2, y: cy + scale * 1.2,
                            width: scale * 0.8, height: scale * 0.8))
        }

        // De guardia: párpado a media asta, mirada fija. Se le nota que vigila.
        if face == .watching {
            Self.body.setFill()
            ctx.fill(CGRect(x: eyeX, y: eyeY + eyeH * 0.58, width: eyeW, height: eyeH * 0.42))
            Self.outline.setFill()
            ctx.fill(CGRect(x: eyeX, y: eyeY + eyeH * 0.58, width: eyeW, height: scale * 0.6))
        }

        if face == .error {
            Self.outline.setFill()
            let n = Self.eyeCols.count
            for i in 0..<n {
                let drop = CGFloat(min(i, n - 1 - i))
                ctx.fill(CGRect(x: eyeX + CGFloat(i) * scale,
                                y: eyeY + eyeH - scale - drop * scale * 0.4,
                                width: scale, height: scale))
            }
        }
    }

    static let tranceC = NSColor(srgbRed: 0.45, green: 0.95, blue: 1.0, alpha: 1)

    /// Color del cuerpo según el momento: normal, trance, y con las dos
    /// cadenas, recorriendo el arcoíris por encima (más fuerte si fluye).
    private var bodyNow: NSColor {
        let base = face == .trance ? tranceBody : Self.body
        guard dual else { return base }
        return base.blended(withFraction: flowingSides.isEmpty ? 0.22 : 0.4, of: hueNow) ?? base
    }
    private var shadeNow: NSColor {
        let base = face == .trance ? tranceShade : Self.shade
        guard dual else { return base }
        return base.blended(withFraction: flowingSides.isEmpty ? 0.3 : 0.5, of: hueNow) ?? base
    }
    private var hueNow: NSColor {
        let speed: CGFloat = flowingSides.isEmpty ? 0.025 : 0.08
        let h = (phase * speed).truncatingRemainder(dividingBy: 1)
        return NSColor(hue: h, saturation: 0.75, brightness: 1, alpha: 1)
    }

    /// Ojo-pantalla: un 0 o un 1 grande que cambia a toda pastilla.
    private func drawEyeBit(ctx: CGContext, eyeX: CGFloat, eyeY: CGFloat, eyeW: CGFloat, eyeH: CGFloat) {
        let px = scale * 0.8
        let bit = Int(phase * 14) % 3 == 0 ? 1 : Int(phase * 23) % 2
        (face == .trance ? Self.outline.withAlphaComponent(0.6) : hueNow.blended(withFraction: 0.5, of: Self.outline) ?? Self.outline).setFill()
        PixelBits.draw(bit, at: CGPoint(x: eyeX + eyeW / 2 - px * 1.5, y: eyeY + eyeH / 2 - px * 2.5), px: px, in: ctx)
    }

    /// Siluetas desplazadas en magenta y cian a golpes: glitch de señal.
    private func drawRGBSplit(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        let hot = !flowingSides.isEmpty
        guard Int(phase * 20) % (hot ? 4 : 11) < 2 else { return }
        let off = scale * (hot ? 1.3 : 0.8)
        for (dx, color) in [(-off, NSColor.magenta), (off, NSColor.cyan)] {
            color.withAlphaComponent(hot ? 0.4 : 0.25).setFill()
            for (r, line) in Self.grid.enumerated() {
                for (c, ch) in line.enumerated() where ch != "." {
                    ctx.fill(CGRect(x: Self.xPad + CGFloat(c) * scale + sway + dx,
                                    y: CGFloat(rows - 1 - r) * scale + baseY, width: scale, height: scale))
                }
            }
        }
    }

    /// Bits entrando: por las cadenas que traen info, a chorro; con las dos
    /// enganchadas, un goteo constante aunque no pase nada.
    private func stepBits() {
        for side in 0..<2 where linkedSides.contains(side) {
            let rate = flowingSides.contains(side) ? 2 : (dual ? 12 : 0)
            if rate > 0, Int.random(in: 0..<rate) == 0 {
                inBits.append(InBit(side: side, t: 0, bit: Int.random(in: 0...1), lift: .random(in: -8...14)))
            }
        }
        for i in inBits.indices { inBits[i].t += 0.045 }
        inBits.removeAll { $0.t >= 1 || !linkedSides.contains($0.side) }
    }

    private func drawInBits(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        guard !inBits.isEmpty else { return }
        let anchors = chainAnchors().map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) }
        let c = tranceCenter(rows: rows, baseY: baseY, sway: sway)
        for b in inBits {
            let a = anchors[b.side]
            // entra desde fuera del costado (por donde llega la cadena) al centro
            let start = CGPoint(x: a.x + (b.side == 0 ? -14 : 14), y: a.y - 6)
            let t = b.t
            let x = start.x + (c.x - start.x) * t
            let y = start.y + (c.y - start.y) * t + sin(t * .pi) * b.lift
            let alpha = t < 0.8 ? 1 : (1 - t) * 5
            (dual ? hueNow : NSColor.white).withAlphaComponent(alpha * 0.5).setFill()
            PixelBits.draw(b.bit, at: CGPoint(x: x - 1, y: y - 1), px: 1.5, in: ctx)
            Self.tranceC.blended(withFraction: 0.5, of: .white)!.withAlphaComponent(alpha).setFill()
            PixelBits.draw(b.bit, at: CGPoint(x: x, y: y), px: 1.5, in: ctx)
        }
    }

    // cuerpo teñido del color del más allá, latiendo
    private var tranceBody: NSColor {
        Self.body.blended(withFraction: 0.22 + 0.14 * sin(phase * 4), of: Self.tranceC) ?? Self.body
    }
    private var tranceShade: NSColor {
        Self.shade.blended(withFraction: 0.35 + 0.15 * sin(phase * 4), of: Self.tranceC) ?? Self.shade
    }

    /// Centro del cuerpo y manos alzadas (coordenadas de la vista).
    private func tranceCenter(rows: Int, baseY: CGFloat, sway: CGFloat) -> CGPoint {
        CGPoint(x: Self.xPad + 12 * scale + sway, y: CGFloat(rows) * scale * 0.5 + baseY)
    }
    private func chantHands(baseY: CGFloat, sway: CGFloat) -> (CGPoint, CGPoint) {
        let y = baseY + 16.5 * scale
        return (CGPoint(x: Self.xPad - 1.5 * scale + sway, y: y),
                CGPoint(x: Self.xPad + 25.5 * scale + sway, y: y))
    }

    /// Avanza las partículas del trance; fuera de trance se vacía todo.
    private func stepTrance() {
        guard face == .trance else {
            if !motes.isEmpty || !rings.isEmpty || !arc.isEmpty { motes = []; rings = []; arc = [] }
            return
        }
        // motas: nacen lejos y se enroscan hacia dentro hasta fundirse
        if motes.count < 22, Int.random(in: 0..<2) == 0 {
            motes.append(Mote(a: .random(in: 0...(2 * .pi)), r: .random(in: 15...19),
                              life: 1, spin: .random(in: 0.07...0.13) * (Bool.random() ? 1 : -1)))
        }
        for i in motes.indices {
            motes[i].a += motes[i].spin * (1.6 - motes[i].life)
            motes[i].r *= 0.955
            motes[i].life -= 0.022
        }
        motes.removeAll { $0.life <= 0 || $0.r < 3 }
        // ondas del cántico, una cada poco
        if rings.isEmpty || (rings.last ?? 0) > 0.42 { rings.append(0) }
        rings = rings.map { $0 + 0.018 }.filter { $0 < 1 }
        // arco eléctrico: se rehace cada pocos frames, como el zumbido de Abe
        arcAge += 1
        if arc.isEmpty || arcAge > 2 {
            arcAge = 0
            let m = motion
            let (l, r) = chantHands(baseY: m.baseY, sway: m.sway)
            let peak = CGFloat(Self.grid.count) * scale + m.baseY + 12
            let n = 14
            arc = (0...n).map { i in
                let t = CGFloat(i) / CGFloat(n)
                let x = l.x + (r.x - l.x) * t
                let y = l.y + (peak - l.y) * (1 - pow(2 * t - 1, 2))
                let j: CGFloat = (i == 0 || i == n) ? 0 : 5
                return CGPoint(x: x + .random(in: -j...j) * 0.5, y: y + .random(in: -j...j))
            }
        }
    }

    /// Ondas de cántico: óvalos pixel que se abren desde el cuerpo y se apagan.
    private func drawChantRings(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        let c = tranceCenter(rows: rows, baseY: baseY, sway: sway)
        for t in rings {
            let rx = (10 + t * 12) * scale, ry = (8 + t * 9) * scale
            let alpha = (1 - t) * 0.55
            Self.tranceC.withAlphaComponent(alpha).setFill()
            let steps = 44
            for k in 0..<steps where (k + Int(phase * 20)) % 3 != 0 {   // discontinua: vibra
                let a = CGFloat(k) / CGFloat(steps) * 2 * .pi
                let x = (c.x + cos(a) * rx).rounded(), y = (c.y + sin(a) * ry).rounded()
                ctx.fill(CGRect(x: x, y: y, width: scale * 0.7, height: scale * 0.7))
            }
        }
    }

    /// Trance: motas que se enroscan hacia el cuerpo con estela, destellos
    /// que parpadean en órbita y el ojo en blanco (ver drawEyeDetail).
    private func drawTrance(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        let c = tranceCenter(rows: rows, baseY: baseY, sway: sway)
        for m in motes {
            let alpha = min(1, m.life * 1.6)
            // estela: tres pasos atrás en el giro
            for k in (0..<3).reversed() {
                let a = m.a - m.spin * CGFloat(k) * 2.2
                let r = m.r / pow(0.955, CGFloat(k) * 2) * scale
                let x = (c.x + cos(a) * r * 0.75).rounded(), y = (c.y + sin(a) * r * 0.62).rounded()
                let sz = k == 0 ? scale : scale * 0.66
                (k == 0 ? NSColor.white : Self.tranceC)
                    .withAlphaComponent(alpha * (k == 0 ? 1 : 0.5 / CGFloat(k))).setFill()
                ctx.fill(CGRect(x: x, y: y, width: sz, height: sz))
            }
        }
        for i in 0..<7 {
            let a = phase * 0.9 + CGFloat(i) * (.pi * 2 / 7)
            let r = (13 + 3 * sin(phase * 2 + CGFloat(i))) * scale
            let x = (c.x + cos(a) * r * 0.62).rounded()
            let y = (c.y + sin(a) * r * 0.5).rounded()
            let tw = max(0, sin(phase * 5 + CGFloat(i) * 1.7))
            guard tw > 0.25 else { continue }
            Self.tranceC.withAlphaComponent(tw).setFill()
            // estrellita de 4 puntas en pixel
            ctx.fill(CGRect(x: x, y: y - scale, width: scale, height: scale * 3))
            ctx.fill(CGRect(x: x - scale, y: y, width: scale * 3, height: scale))
        }
    }

    /// Brazos alzados en pleno cántico, manos que brillan y el arco eléctrico
    /// que chisporrotea de una a otra por encima de la cabeza.
    private func drawChantArms(ctx: CGContext, baseY: CGFloat, sway: CGFloat) {
        let s = scale
        let steps: [(CGFloat, CGFloat)] = [(1, 11), (0, 12), (-0.5, 13), (-0.5, 14), (-1, 15)]
        for (dx, dy) in steps {
            for x in [Self.xPad + dx * s + sway, Self.xPad + (23 - dx) * s + sway] {
                let rect = CGRect(x: x, y: baseY + dy * s, width: s, height: s)
                Self.outline.setFill()
                ctx.fill(rect.insetBy(dx: -s * 0.4, dy: -s * 0.4))
                tranceBody.setFill()
                ctx.fill(rect)
            }
        }
        let (l, r) = chantHands(baseY: baseY, sway: sway)
        let pulse = 0.6 + 0.4 * sin(phase * 9)
        for h in [l, r] {
            for (rad, a) in [(3.2, 0.2), (2.0, 0.5), (1.0, 1.0)] as [(CGFloat, CGFloat)] {
                (a == 1 ? NSColor.white : Self.tranceC).withAlphaComponent(a * pulse).setFill()
                ctx.fill(CGRect(x: (h.x - rad * s / 2).rounded(), y: (h.y - rad * s / 2).rounded(),
                                width: rad * s, height: rad * s))
            }
        }
        // el arco parpadea: algún frame se apaga, como la electricidad de verdad
        guard arc.count > 1, Int(phase * 20) % 5 != 0 else { return }
        for (color, w, alpha) in [(Self.tranceC, s * 1.4, 0.45), (NSColor.white, s * 0.7, 1.0)] as [(NSColor, CGFloat, CGFloat)] {
            color.withAlphaComponent(alpha).setFill()
            for i in 0..<(arc.count - 1) {
                let a = arc[i], b = arc[i + 1]
                let n = max(1, Int(hypot(b.x - a.x, b.y - a.y) / (s * 0.6)))
                for k in 0...n {
                    let t = CGFloat(k) / CGFloat(n)
                    let x = (a.x + (b.x - a.x) * t - w / 2).rounded()
                    let y = (a.y + (b.y - a.y) * t - w / 2).rounded()
                    ctx.fill(CGRect(x: x, y: y, width: w, height: w))
                }
            }
        }
    }

    /// Escuchando: ondas pixel ")))" a los dos lados de la cabeza que crecen
    /// con tu voz, y una manita fantasma haciendo de trompetilla en la oreja.
    private func drawListening(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        let s = scale
        let headY = CGFloat(rows) * s * 0.62 + baseY
        let lv = min(1, smoothLevel)
        let left = Self.xPad + 2 * s + sway
        let right = Self.xPad + 22 * s + sway
        // tres arcos por lado; los de fuera solo aparecen con voz fuerte
        for k in 0..<3 {
            let on = lv > CGFloat(k) * 0.28 + 0.06
            let pulse = 0.35 + 0.65 * abs(sin(phase * 3 - CGFloat(k) * 0.8))
            let a = on ? (0.45 + 0.55 * lv) * pulse : 0.12
            (aura ?? Self.tranceC).withAlphaComponent(a).setFill()
            let r = CGFloat(k) * 1.6 + 1.4
            let h = Int(2 + k * 2)
            for j in -h...h {
                let dy = CGFloat(j) * s * 0.6
                let bend = (CGFloat(j * j) / CGFloat(h * h)) * s * 0.9
                ctx.fill(CGRect(x: (left - r * s + bend).rounded(), y: (headY + dy).rounded(),
                                width: s * 0.7, height: s * 0.7))
                ctx.fill(CGRect(x: (right + r * s - bend).rounded(), y: (headY + dy).rounded(),
                                width: s * 0.7, height: s * 0.7))
            }
        }
        // manita en la oreja (lado izquierdo, hacia donde se inclina)
        let hx = Self.xPad + 1 * s + sway
        let hy = headY - 2 * s
        Self.outline.setFill()
        ctx.fill(CGRect(x: hx - s * 0.5, y: hy - s * 0.5, width: s * 3, height: s * 3))
        Self.body.setFill()
        ctx.fill(CGRect(x: hx, y: hy, width: s * 2, height: s * 2))
    }

    /// Ruedita de carga pixel art (8 puntos con estela) sobre la cabeza.
    private func drawSpinner(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        let cx = Self.xPad + 12 * scale + sway
        let cy = CGFloat(rows) * scale + baseY + 9
        let radius = 2.6 * scale
        let head = Int(phase * 9) % 8
        for i in 0..<8 {
            let angle = CGFloat(i) * .pi / 4
            let dist = (head - i + 8) % 8
            let alpha = max(0.12, 1.0 - CGFloat(dist) * 0.13)
            NSColor.white.withAlphaComponent(alpha).setFill()
            let x = cx + cos(angle) * radius - scale / 2
            let y = cy + sin(angle) * radius - scale / 2
            ctx.fill(CGRect(x: x.rounded(), y: y.rounded(), width: scale, height: scale))
        }
    }

    /// Signo de admiración sobre la cabeza: te está pidiendo algo (el permiso
    /// de claude, típicamente). Bota con su propio ritmo para que cante.
    private func drawBang(ctx: CGContext, rows: Int, baseY: CGFloat, sway: CGFloat) {
        let bangGrid = ["x", "x", "x", "x", ".", "x"]
        let px = scale * 1.1
        let bounce = abs(sin(phase * 2.4)) * 5
        let ox = Self.xPad + 11.4 * scale + sway
        let oy = CGFloat(rows) * scale + baseY + 6 + bounce
        for (r, line) in bangGrid.enumerated() {
            for (c, ch) in line.enumerated() where ch == "x" {
                let rect = CGRect(x: ox + CGFloat(c) * px,
                                  y: oy + CGFloat(bangGrid.count - 1 - r) * px,
                                  width: px, height: px)
                Self.outline.withAlphaComponent(0.85).setFill()
                ctx.fill(rect.insetBy(dx: -1, dy: -1))
                (aura ?? NSColor.white).setFill()
                ctx.fill(rect)
            }
        }
    }

    private func drawZ(ctx: CGContext, rows: Int, baseY: CGFloat) {
        let zGrid = ["xxx", "..x", ".x.", "x..", "xxx"]
        NSColor.white.withAlphaComponent(0.85).setFill()
        let px = scale * 0.7
        let wob = sin(phase * 1.5) * 2
        for (zi, zScale) in [(0, 1.0), (1, 0.7)] {
            let ox = Self.xPad + CGFloat(18 + zi * 4) * scale + wob
            let oy = CGFloat(rows) * scale + baseY - CGFloat(zi) * 6 + CGFloat(zi) * 10
            for (r, line) in zGrid.enumerated() {
                for (c, ch) in line.enumerated() where ch == "x" {
                    ctx.fill(CGRect(x: ox + CGFloat(c) * px * zScale,
                                    y: oy + CGFloat(zGrid.count - 1 - r) * px * zScale,
                                    width: px * zScale, height: px * zScale))
                }
            }
        }
    }
}
