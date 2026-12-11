import AppKit

// Un panel de terminal con barra de agarre: título, botón de cierre y drag
// para recolocarlo (izquierda, arriba o fuera de la ventana).
final class TerminalPane: NSView {

    enum DragPhase { case moved, ended }

    let session: TerminalSession
    var onDrag: ((TerminalPane, DragPhase, NSPoint) -> Void)?   // punto en pantalla
    var onCloseRequested: ((TerminalPane) -> Void)?
    /// Doble click en la barra (o botón ⤢): maximizar/restaurar el panel.
    var onZoomRequested: ((TerminalPane) -> Void)?
    /// Menú contextual de la barra, lo arma el controller (sabe de docks y zoom).
    var menuProvider: ((TerminalPane) -> NSMenu?)?

    let grip = GripBar()

    /// Panel con el foco de teclado: la barra se enciende para que con 3 o 4
    /// paneles se vea de un golpe dónde va a caer lo que teclees.
    var isActive: Bool = false {
        didSet { grip.isActive = isActive }
    }

    var isZoomed: Bool = false {
        didSet { grip.isZoomed = isZoomed }
    }

    init(session: TerminalSession) {
        self.session = session
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        wantsLayer = true
        layer?.backgroundColor = Theme.bg.cgColor

        grip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grip)
        session.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(session.view)

        NSLayoutConstraint.activate([
            grip.topAnchor.constraint(equalTo: topAnchor),
            grip.leadingAnchor.constraint(equalTo: leadingAnchor),
            grip.trailingAnchor.constraint(equalTo: trailingAnchor),
            grip.heightAnchor.constraint(equalToConstant: 26),
            session.view.topAnchor.constraint(equalTo: grip.bottomAnchor),
            session.view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            session.view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            session.view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])

        grip.title = session.title
        session.onTitleChange = { [weak self] t in self?.grip.title = t }
        grip.onDrag = { [weak self] phase, screenPoint in
            guard let self else { return }
            self.alphaValue = (phase == .moved) ? 0.55 : 1.0
            self.onDrag?(self, phase, screenPoint)
        }
        grip.onClose = { [weak self] in
            guard let self else { return }
            self.onCloseRequested?(self)
        }
        grip.onZoom = { [weak self] in
            guard let self else { return }
            self.onZoomRequested?(self)
        }
        grip.menuProvider = { [weak self] in
            guard let self else { return nil }
            return self.menuProvider?(self)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func focus() {
        window?.makeFirstResponder(session.view)
    }

    func applyTheme() {
        layer?.backgroundColor = Theme.bg.cgColor
        grip.applyTheme()
        session.applyTheme()
    }
}

// Barra superior fina: puntito verde + título + ⤢ + ✕, arrastrable.
final class GripBar: NSView {
    var title: String = "" { didSet { label.stringValue = title } }
    var onDrag: ((TerminalPane.DragPhase, NSPoint) -> Void)?
    var onClose: (() -> Void)?
    var onZoom: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    /// Umbral click-vs-arrastre: sin él, un temblor de 1px al pulsar la barra
    /// desanclaba el panel a una ventana nueva sin querer.
    private static let dragThreshold: CGFloat = 5

    var isActive: Bool = false { didSet { applyTheme() } }
    var isZoomed: Bool = false {
        didSet {
            zoomButton.title = isZoomed ? "⤡" : "⤢"
            zoomButton.toolTip = L.t(isZoomed ? "pane.unzoom" : "pane.zoom")
        }
    }

    private let label = NSTextField(labelWithString: "")
    private let closeButton = NSButton(title: "✕", target: nil, action: nil)
    private let zoomButton = NSButton(title: "⤢", target: nil, action: nil)
    private let dot = NSView()
    private var dragging = false
    private var downPoint: NSPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.chromeBg.cgColor

        dot.wantsLayer = true
        dot.layer?.backgroundColor = Theme.accent.cgColor
        dot.layer?.cornerRadius = 3
        dot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dot)

        label.font = Theme.font(size: 10)
        label.textColor = Theme.dimFg
        label.lineBreakMode = .byTruncatingHead
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        // botones: área tappable amplia (22x22) con resaltado al pasar el
        // ratón, para que no cueste acertar
        for (btn, action) in [(zoomButton, #selector(zoomTapped)), (closeButton, #selector(closeTapped))] {
            btn.isBordered = false
            btn.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            btn.contentTintColor = Theme.dimFg
            btn.target = self
            btn.action = action
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 5
            btn.translatesAutoresizingMaskIntoConstraints = false
            addSubview(btn)
        }
        zoomButton.toolTip = L.t("pane.zoom")
        closeButton.toolTip = L.t("pane.close")

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: zoomButton.leadingAnchor, constant: -6),
            zoomButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            zoomButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            zoomButton.widthAnchor.constraint(equalToConstant: 22),
            zoomButton.heightAnchor.constraint(equalToConstant: 22),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private var hoverAreas: [NSTrackingArea] = []
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hoverAreas.forEach(removeTrackingArea)
        hoverAreas = [closeButton, zoomButton].map { btn in
            let area = NSTrackingArea(rect: btn.frame,
                                      options: [.mouseEnteredAndExited, .activeAlways],
                                      owner: self, userInfo: ["btn": btn])
            addTrackingArea(area)
            return area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard let btn = (event.trackingArea?.userInfo?["btn"] as? NSButton) else { return }
        let tint: NSColor = btn === closeButton
            ? NSColor(srgbRed: 0.9, green: 0.25, blue: 0.25, alpha: 0.9)
            : Theme.accent.withAlphaComponent(0.75)
        btn.layer?.backgroundColor = tint.cgColor
        btn.contentTintColor = .white
    }

    override func mouseExited(with event: NSEvent) {
        guard let btn = (event.trackingArea?.userInfo?["btn"] as? NSButton) else { return }
        btn.layer?.backgroundColor = NSColor.clear.cgColor
        btn.contentTintColor = Theme.dimFg
    }

    func applyTheme() {
        // panel con el foco: barra más marcada y punto a todo color
        layer?.backgroundColor = isActive
            ? Theme.accent.withAlphaComponent(0.16).cgColor
            : Theme.chromeBg.cgColor
        dot.layer?.backgroundColor = isActive
            ? Theme.accent.cgColor
            : Theme.accent.withAlphaComponent(0.45).cgColor
        label.textColor = isActive ? Theme.fg : Theme.dimFg
        closeButton.contentTintColor = Theme.dimFg
        zoomButton.contentTintColor = Theme.dimFg
    }

    @objc private func closeTapped() { onClose?() }
    @objc private func zoomTapped() { onZoom?() }

    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }

    override func mouseDown(with event: NSEvent) {
        dragging = false
        downPoint = event.locationInWindow
        // doble click en la barra: maximiza/restaura, como el título de una ventana
        if event.clickCount == 2 { onZoom?() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = downPoint else { return }
        if !dragging {
            let dx = event.locationInWindow.x - down.x
            let dy = event.locationInWindow.y - down.y
            guard hypot(dx, dy) > Self.dragThreshold else { return }
            dragging = true
        }
        onDrag?(.moved, NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        if dragging { onDrag?(.ended, NSEvent.mouseLocation) }
        dragging = false
        downPoint = nil
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}
