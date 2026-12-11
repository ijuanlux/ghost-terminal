import AppKit
import SwiftTerm

// Barra de scroll propia: track fino a la derecha del terminal con tirador
// del color de acento. Dos modos:
//  - absoluta: shell normal con scrollback, el tirador refleja la posición
//  - palanca: apps a pantalla completa con ratón (claude, htop): el tirador
//    vive centrado y la VELOCIDAD depende de lo lejos que lo lleves del
//    centro; suéltalo y vuelve al centro (y para en seco)
final class GhostScrollBar: NSView {
    weak var terminalView: CiclopeTerminalView?

    // MARK: - Tacto (todo lo que afina la sensación está aquí)

    /// Alto mínimo del tirador; por encima de eso es proporcional al contenido.
    private static let minKnob: CGFloat = 34
    /// Píxeles que hay que mover antes de que un click cuente como arrastre.
    private static let dragThreshold: CGFloat = 2
    /// Factor de control fino con ⌥ o ⇧ pulsados (scrollbacks de 10k líneas).
    private static let fineFactor: CGFloat = 0.15
    /// Zona muerta de la palanca: dentro de estos px del centro NO scrollea.
    private static let joyDeadZone: CGFloat = 15
    /// Px desde el borde de la zona muerta hasta la velocidad máxima.
    private static let joyTravel: CGFloat = 110
    /// Clicks de rueda por segundo al salir de la zona muerta y a fondo.
    private static let joyMinRate: Double = 1.5
    private static let joyMaxRate: Double = 18

    private enum Mode { case absolute, joystick }
    private var mode: Mode = .absolute
    private var timer: Timer?
    private var dragging = false
    private var hovering = false

    // Arrastre absoluto: posición virtual (0…1) que se acumula con el ratón,
    // así el mismo código sirve para 1:1 y para control fino.
    private var dragPos: CGFloat = 0
    private var lastDragY: CGFloat?
    private var dragMoved: CGFloat = 0

    // Palanca: la posición del tirador fija la velocidad, un timer manda los
    // clicks de rueda a ritmo constante (antes iban por delta de mano: cualquier
    // temblor disparaba 5 eventos de golpe y era imposible frenar).
    private var joyOffset: CGFloat = 0
    private var joyTimer: Timer?
    private var joyAccum: Double = 0
    private var joyLastTick: TimeInterval = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.sync()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate(); joyTimer?.invalidate() }

    // MARK: - Hover (tirador finito en reposo, gordo al acercar el ratón)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeInKeyWindow],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    // MARK: - Estado

    private func sync() {
        guard let tv = terminalView else { return }
        let t = tv.getTerminal()
        var visible = false
        if tv.canScroll {
            mode = .absolute
            visible = true
        } else if t.isCurrentBufferAlternate {
            let mouseOn: Bool
            switch t.mouseMode {
            case .off: mouseOn = false
            default: mouseOn = true
            }
            if mouseOn {
                mode = .joystick
                visible = true
            }
        }
        if !visible && dragging { endDrag() }
        if isHidden == visible { isHidden = !visible }
        if visible && !dragging { needsDisplay = true }
    }

    private var track: NSRect { bounds.insetBy(dx: 2, dy: 4) }

    /// Alto del tirador: en modo absoluto proporcional a lo que se ve del total
    /// (así se nota de un vistazo si el scrollback es enorme).
    private var knobHeight: CGFloat {
        switch mode {
        case .joystick:
            return max(Self.minKnob, track.height * 0.10)
        case .absolute:
            let ratio = CGFloat(terminalView?.scrollThumbsize ?? 0.12)
            return max(Self.minKnob, min(track.height, track.height * ratio))
        }
    }

    private func knobRect() -> NSRect {
        let travel = max(0, track.height - knobHeight)
        switch mode {
        case .absolute:
            let p = dragging ? max(0, min(1, dragPos))
                             : CGFloat(max(0, min(1, terminalView?.scrollPosition ?? 0)))
            let y = track.maxY - p * travel - knobHeight
            return NSRect(x: track.minX, y: y, width: track.width, height: knobHeight)
        case .joystick:
            let center = track.midY - knobHeight / 2
            let y = max(track.minY, min(track.maxY - knobHeight, center + joyOffset))
            return NSRect(x: track.minX, y: y, width: track.width, height: knobHeight)
        }
    }

    // MARK: - Pintado

    override func draw(_ dirtyRect: NSRect) {
        Theme.chromeBg.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 3, yRadius: 3).fill()

        let active = dragging || hovering
        let knob = knobRect()
        // en reposo, tirador estrecho estilo macOS; al acercarse o arrastrar, ancho
        let shown = active ? knob : knob.insetBy(dx: 2, dy: 0)
        Theme.accent.withAlphaComponent(dragging ? 1.0 : (hovering ? 0.9 : 0.65)).setFill()
        NSBezierPath(roundedRect: shown, xRadius: shown.width / 2, yRadius: shown.width / 2).fill()

        if mode == .joystick {
            // guías de la palanca: centro (zona muerta) y muescas de dirección
            Theme.accent.withAlphaComponent(0.28).setFill()
            let mid = track.midY
            NSBezierPath(rect: NSRect(x: track.minX + 2, y: mid - 0.5,
                                      width: track.width - 4, height: 1)).fill()
            ctxDot(x: knob.midX, y: knob.maxY + 7)
            ctxDot(x: knob.midX, y: knob.minY - 7)
        }
    }

    private func ctxDot(x: CGFloat, y: CGFloat) {
        NSBezierPath(ovalIn: NSRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)).fill()
    }

    // MARK: - Interacción

    private func fine(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.option) || event.modifierFlags.contains(.shift)
    }

    /// Arrastre absoluto incremental: el tirador sigue al ratón 1:1 (o al 20%
    /// con ⌥/⇧, que en un scrollback de 10k líneas es la diferencia entre
    /// posicionarse y pasarte de largo).
    private func dragAbsolute(to point: NSPoint, fine isFine: Bool) {
        guard let tv = terminalView, let last = lastDragY else { return }
        let travel = max(1, track.height - knobHeight)
        let dy = last - point.y                      // hacia abajo = avanzar
        lastDragY = point.y
        dragMoved += abs(dy)
        guard dragMoved >= Self.dragThreshold else { return }
        let factor = isFine ? Self.fineFactor : 1
        dragPos = max(0, min(1, dragPos + dy / travel * factor))
        tv.scroll(toPosition: Double(dragPos))
        needsDisplay = true
    }

    /// Click en el track (fuera del tirador): una página, sin teletransportes.
    private func pageStep(towards point: NSPoint) {
        guard let tv = terminalView else { return }
        let rows = max(2, tv.getTerminal().rows - 1)
        if point.y > knobRect().midY { tv.scrollUp(lines: rows) } else { tv.scrollDown(lines: rows) }
        dragPos = CGFloat(max(0, min(1, tv.scrollPosition)))
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragging = true
        dragMoved = 0
        lastDragY = p.y
        switch mode {
        case .absolute:
            dragPos = CGFloat(max(0, min(1, terminalView?.scrollPosition ?? 0)))
            // agarrar el tirador no mueve nada; el track pagina
            if !knobRect().insetBy(dx: -4, dy: -4).contains(p) { pageStep(towards: p) }
        case .joystick:
            joyOffset = 0          // la palanca arranca SIEMPRE en el centro
            joyAccum = 0
            startJoyTimer()
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch mode {
        case .absolute:
            dragAbsolute(to: p, fine: fine(event))
        case .joystick:
            let raw = p.y - track.midY
            joyOffset = max(-track.height / 2, min(track.height / 2, raw))
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) { endDrag() }

    private func endDrag() {
        dragging = false
        lastDragY = nil
        dragMoved = 0
        joyOffset = 0
        joyAccum = 0
        joyTimer?.invalidate()
        joyTimer = nil
        needsDisplay = true
    }

    // MARK: - Palanca por velocidad

    private func startJoyTimer() {
        joyTimer?.invalidate()
        joyLastTick = Date.timeIntervalSinceReferenceDate
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.joyTick() }
        RunLoop.main.add(t, forMode: .common)
        joyTimer = t
    }

    /// Clicks de rueda por segundo según lo lejos que esté del centro.
    /// Zona muerta en el centro: dejar el tirador quieto ahí = parado.
    private var joyRate: Double {
        let d = abs(joyOffset) - Self.joyDeadZone
        guard d > 0 else { return 0 }
        let f = Double(min(1, d / Self.joyTravel))
        let base = Self.joyMinRate + (Self.joyMaxRate - Self.joyMinRate) * f * f
        return base * max(0.15, min(3, Prefs.scrollSpeed))   // Ajustes → velocidad de scroll
    }

    private func joyTick() {
        guard dragging, mode == .joystick, let tv = terminalView else { return }
        let now = Date.timeIntervalSinceReferenceDate
        let dt = min(0.1, max(0, now - joyLastTick))
        joyLastTick = now
        let rate = joyRate
        guard rate > 0 else { joyAccum = 0; return }
        joyAccum += rate * dt
        let notches = Int(joyAccum)
        guard notches > 0 else { return }
        joyAccum -= Double(notches)
        let t = tv.getTerminal()
        let button = joyOffset > 0 ? 64 : 65     // arriba / abajo
        for _ in 0..<min(notches, 3) {
            t.sendEvent(buttonFlags: button, x: t.cols / 2, y: t.rows / 2)
        }
    }
}
