import AppKit

// Chapa de la cara del cubo, arriba a la derecha de la ventana (en la franja
// del título): punto con el color de la cara, su nombre y el ticket si lo
// lleva. Así sabes en qué cara estás sin abrir la vista del cubo. Click =
// menú (nombrar, abrir ticket, ver el cubo). Al aterrizar en una cara tras
// un giro, la chapa se enciende un momento.
final class FaceBadge: NSView {
    var onClick: ((NSView) -> Void)?
    private let dot = CALayer()
    private let label = NSTextField(labelWithString: "")
    private var hovering = false { didSet { updateLook() } }
    private var tint: NSColor = Theme.accent

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        dot.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        dot.cornerRadius = 4
        layer?.addSublayer(dot)
        label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        updateLook()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Rellena la chapa; devuelve el ancho que necesita.
    @discardableResult
    func show(_ p: Cube.Plate) -> CGFloat {
        tint = p.tint
        var text = p.title
        if let t = p.ticket, !p.title.contains(t) { text += " · \(t)" }
        label.stringValue = text
        label.sizeToFit()
        let w = min(260, label.frame.width + 32)
        label.frame = NSRect(x: 22, y: (bounds.height - label.frame.height) / 2, width: w - 30,
                             height: label.frame.height)
        dot.position = CGPoint(x: 12, y: bounds.height / 2)
        updateLook()
        return w
    }

    private func updateLook() {
        dot.backgroundColor = tint.cgColor
        layer?.backgroundColor = tint.withAlphaComponent(hovering ? 0.22 : 0.10).cgColor
        layer?.borderColor = tint.withAlphaComponent(hovering ? 0.8 : 0.35).cgColor
        label.textColor = Theme.fg.withAlphaComponent(hovering ? 1 : 0.75)
    }

    /// Destello al llegar a esta cara.
    func flash() {
        guard let layer else { return }
        let a = CAKeyframeAnimation(keyPath: "backgroundColor")
        a.values = [tint.withAlphaComponent(0.75).cgColor, tint.withAlphaComponent(0.10).cgColor]
        a.duration = 0.9
        layer.add(a, forKey: "flash")
        let b = CAKeyframeAnimation(keyPath: "transform.scale")
        b.values = [1.0, 1.12, 1.0]
        b.duration = 0.35
        layer.add(b, forKey: "pop")
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?(self) }
    // que la franja del título no se lleve el click para arrastrar la ventana
    override var mouseDownCanMoveWindow: Bool { false }
}
