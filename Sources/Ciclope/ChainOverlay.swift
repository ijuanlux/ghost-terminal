import AppKit

// La cadena estirada del fantasma: va de su costado a la terminal
// encadenada (una celda de la barra lateral o un panel), con la misma física
// Verlet y los mismos eslabones que las cadenas que le cuelgan. Encima:
// chispas al engancharse y pulsos de luz que suben por ella del origen al
// fantasma mientras la información "le pasa por dentro".
//
// Es una capa transparente sobre toda la ventana que nunca se queda clicks
// (hitTest nil): se ve, pero no estorba.
final class ChainOverlay: NSView {
    /// Extremos en coordenadas de esta vista: (fantasma, otra punta). nil = no hay cadena.
    var endpoints: (() -> (CGPoint, CGPoint)?)?
    /// La punta está enganchada (brilla) o aún colgando del cursor.
    var attached = false
    /// Hay información viajando: pulsos por la cadena.
    var flowing = false

    /// Mientras arrastras: qué pasaría si sueltas aquí. Marco sobre la
    /// pestaña o el panel bajo la punta y una etiqueta junto al cursor.
    struct DropHint { var rect: CGRect?; var text: String; var ok: Bool }
    var dropHint: DropHint? { didSet { needsDisplay = true } }

    private struct Node { var p: CGPoint; var old: CGPoint }
    private struct Spark { var p: CGPoint; var v: CGVector; var life: CGFloat }
    private var nodes: [Node] = []
    private var sparks: [Spark] = []
    private var pulses: [CGFloat] = []      // 0 = otra punta, 1 = fantasma
    /// Orbe de posesión: sale del fantasma y viaja a la otra punta (1 → 0).
    private var orb: CGFloat?
    private var orbTrail: [CGPoint] = []
    /// Chispazo eléctrico a lo largo de un tramo de la cadena mientras fluye.
    private var zap: [CGPoint] = []
    private var zapLife = 0
    private var phase: CGFloat = 0
    private var timer: Timer?
    private let count = 34

    private static let metal = NSColor(srgbRed: 0.66, green: 0.69, blue: 0.76, alpha: 1)
    private static let metalD = NSColor(srgbRed: 0.42, green: 0.44, blue: 0.52, alpha: 1)
    private static let spark = NSColor(srgbRed: 1.0, green: 0.82, blue: 0.35, alpha: 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Arranca/para la animación (solo corre con una cadena a la vista).
    func activate(_ on: Bool) {
        if on, timer == nil {
            nodes = []
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
            RunLoop.main.add(timer!, forMode: .common)
        } else if !on {
            timer?.invalidate()
            timer = nil
            nodes = []
            sparks = []
            pulses = []
            orb = nil
            orbTrail = []
            zap = []
            attached = false
            flowing = false
            dropHint = nil
            needsDisplay = true
        }
    }

    /// Chisporroteo en un punto (al enganchar la cadena a una pestaña).
    func burst(at p: CGPoint, amount: Int = 26) {
        for _ in 0..<amount {
            let a = CGFloat.random(in: 0...(2 * .pi))
            let sp = CGFloat.random(in: 1.5...5.5)
            sparks.append(Spark(p: p, v: CGVector(dx: cos(a) * sp, dy: sin(a) * sp + 1.5),
                                life: CGFloat.random(in: 0.6...1)))
        }
    }

    /// Posesión: un orbe de luz sale disparado del fantasma por la cadena y
    /// revienta al llegar a la terminal enganchada.
    func possess() {
        orb = 1
        orbTrail = []
    }

    /// Punto de la cadena en t (0 = otra punta, 1 = fantasma).
    private func point(at t: CGFloat) -> CGPoint {
        let f = (1 - t) * CGFloat(count - 1)
        let i = min(count - 2, max(0, Int(f)))
        let k = f - CGFloat(i)
        return CGPoint(x: nodes[i].p.x + (nodes[i + 1].p.x - nodes[i].p.x) * k,
                       y: nodes[i].p.y + (nodes[i + 1].p.y - nodes[i].p.y) * k)
    }

    private func tick() {
        guard let (a, b) = endpoints?() else {
            if !nodes.isEmpty { nodes = []; needsDisplay = true }
            return
        }
        phase += 0.05
        step(from: a, to: b)
        // chispas: gravedad y se apagan
        for i in sparks.indices {
            sparks[i].p.x += sparks[i].v.dx
            sparks[i].p.y += sparks[i].v.dy
            sparks[i].v.dy -= 0.35
            sparks[i].life -= 0.035
        }
        sparks.removeAll { $0.life <= 0 }
        // enganchada: alguna chispa suelta de vez en cuando en la punta
        if attached, Int.random(in: 0..<14) == 0 { burst(at: b, amount: 3) }
        // pulsos de información subiendo hacia el fantasma
        if flowing, pulses.count < 5, Int.random(in: 0..<7) == 0 { pulses.append(0) }
        pulses = pulses.map { $0 + 0.022 }.filter { $0 < 1 }
        // el orbe acelera según baja, con estela
        if let o = orb, nodes.count == count {
            let next = o - (0.02 + (1 - o) * 0.05)
            orbTrail.append(point(at: max(0, o)))
            if orbTrail.count > 9 { orbTrail.removeFirst() }
            if next <= 0 {
                orb = nil
                orbTrail = []
                burst(at: b, amount: 40)
            } else {
                orb = next
            }
        }
        // chispazo: un tramo de cadena electrificado unos frames
        if zapLife > 0 { zapLife -= 1 } else { zap = [] }
        if flowing, zap.isEmpty, nodes.count == count, Int.random(in: 0..<9) == 0 {
            let start = Int.random(in: 2..<(count - 10))
            zap = (start...(start + 8)).map { i in
                CGPoint(x: nodes[i].p.x + .random(in: -6...6), y: nodes[i].p.y + .random(in: -6...6))
            }
            zapLife = 3
        }
        needsDisplay = true
    }

    private func step(from a: CGPoint, to b: CGPoint) {
        let dist = hypot(b.x - a.x, b.y - a.y)
        let spacing = max(3, dist * 1.06 / CGFloat(count - 1))   // un pelín de holgura: que cuelgue
        if nodes.count != count {
            nodes = (0..<count).map { i in
                let t = CGFloat(i) / CGFloat(count - 1)
                let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                return Node(p: p, old: p)
            }
        }
        for i in 1..<(count - 1) {
            var n = nodes[i]
            let vx = (n.p.x - n.old.x) * 0.92
            let vy = (n.p.y - n.old.y) * 0.92
            n.old = n.p
            n.p.x += vx + sin(phase + CGFloat(i) * 0.4) * 0.05
            n.p.y += vy - 0.9
            nodes[i] = n
        }
        for _ in 0..<6 {
            nodes[0].p = a
            nodes[count - 1].p = b
            for i in 0..<(count - 1) {
                let p = nodes[i].p, q = nodes[i + 1].p
                let dx = q.x - p.x, dy = q.y - p.y
                let d = max(0.001, hypot(dx, dy))
                let diff = (d - spacing) / d * 0.5
                if i != 0 { nodes[i].p.x += dx * diff; nodes[i].p.y += dy * diff }
                if i + 1 != count - 1 { nodes[i + 1].p.x -= dx * diff; nodes[i + 1].p.y -= dy * diff }
            }
        }
        nodes[0].p = a
        nodes[count - 1].p = b
    }

    override func draw(_ dirtyRect: NSRect) {
        guard nodes.count == count, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setShouldAntialias(true)
        let s: CGFloat = 3   // mismo pixel que el fantasma

        // halo tenue por debajo cuando está enganchada: se nota que conduce
        if attached {
            ctx.saveGState()
            let path = CGMutablePath()
            path.move(to: nodes[0].p)
            nodes.dropFirst().forEach { path.addLine(to: $0.p) }
            ctx.addPath(path)
            ctx.setLineWidth(7)
            ctx.setLineCap(.round)
            let glow = flowing ? 0.28 + 0.12 * sin(phase * 4) : 0.12
            ctx.setStrokeColor(CyclopsView.tranceC.withAlphaComponent(glow).cgColor)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // eslabones: aro plano / barra de canto, como las cadenas del fantasma
        for i in 0..<(count - 1) {
            let a = nodes[i].p, b = nodes[i + 1].p
            ctx.saveGState()
            ctx.translateBy(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            ctx.rotate(by: atan2(b.y - a.y, b.x - a.x))
            let seg = hypot(b.x - a.x, b.y - a.y)
            if i % 2 == 0 {
                let len = max(seg * 1.4, s * 2.4), w = s * 2
                ctx.addPath(CGPath(roundedRect: CGRect(x: -len / 2, y: -w / 2, width: len, height: w),
                                   cornerWidth: w / 2, cornerHeight: w / 2, transform: nil))
                ctx.setLineWidth(s * 0.85)
                ctx.setStrokeColor(Self.metal.cgColor)
                ctx.strokePath()
            } else {
                let len = max(seg * 1.05, s * 1.6), w = s * 0.9
                ctx.addPath(CGPath(roundedRect: CGRect(x: -len / 2, y: -w / 2, width: len, height: w),
                                   cornerWidth: w / 2, cornerHeight: w / 2, transform: nil))
                ctx.setFillColor(Self.metalD.cgColor)
                ctx.fillPath()
            }
            ctx.restoreGState()
        }

        // pulsos: bolitas de luz que recorren la cadena hacia el fantasma
        for t in pulses {
            let f = (1 - t) * CGFloat(count - 1)
            let i = min(count - 2, Int(f))
            let k = f - CGFloat(i)
            let p = CGPoint(x: nodes[i].p.x + (nodes[i + 1].p.x - nodes[i].p.x) * k,
                            y: nodes[i].p.y + (nodes[i + 1].p.y - nodes[i].p.y) * k)
            for (r, alpha) in [(9.0, 0.18), (5.0, 0.45), (2.5, 1.0)] as [(CGFloat, CGFloat)] {
                ctx.setFillColor(CyclopsView.tranceC.withAlphaComponent(alpha).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            }
        }

        // chispazo eléctrico: zigzag blanco con halo del color del trance
        if zap.count > 1 {
            for (c, w) in [(CyclopsView.tranceC.withAlphaComponent(0.5), 3.5), (NSColor.white, 1.4)] as [(NSColor, CGFloat)] {
                let path = CGMutablePath()
                path.move(to: zap[0])
                zap.dropFirst().forEach { path.addLine(to: $0) }
                ctx.addPath(path)
                ctx.setLineWidth(w)
                ctx.setLineJoin(.miter)
                ctx.setStrokeColor(c.cgColor)
                ctx.strokePath()
            }
        }

        // orbe de posesión con su estela
        if let o = orb {
            for (k, p) in orbTrail.enumerated() {
                let f = CGFloat(k + 1) / CGFloat(orbTrail.count + 1)
                let r = 2 + 4 * f
                ctx.setFillColor(CyclopsView.tranceC.withAlphaComponent(0.35 * f).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            }
            let p = point(at: o)
            for (r, alpha) in [(16.0, 0.12), (10.0, 0.3), (6.0, 0.7), (3.0, 1.0)] as [(CGFloat, CGFloat)] {
                let c = r <= 3 ? NSColor.white : CyclopsView.tranceC
                ctx.setFillColor(c.withAlphaComponent(alpha).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            }
        }

        // la punta: gancho que brilla si está enganchado
        if let end = nodes.last?.p {
            let r: CGFloat = attached ? 4.5 : 3.5
            ctx.setFillColor((attached ? CyclopsView.tranceC : Self.metal).cgColor)
            ctx.fillEllipse(in: CGRect(x: end.x - r, y: end.y - r, width: r * 2, height: r * 2))
        }

        if let h = dropHint { drawDropHint(h, at: nodes.last?.p ?? .zero, ctx: ctx) }

        // chispas en pixel, como el resto del bicho
        ctx.setShouldAntialias(false)
        for sp in sparks {
            let c = sp.life > 0.5 ? Self.spark : NSColor.orange
            ctx.setFillColor(c.withAlphaComponent(min(1, sp.life * 1.4)).cgColor)
            ctx.fill(CGRect(x: sp.p.x.rounded(), y: sp.p.y.rounded(), width: 2, height: 2))
        }
    }

    private static let warn = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.3, alpha: 1)

    private func drawDropHint(_ h: DropHint, at tip: CGPoint, ctx: CGContext) {
        let c = h.ok ? CyclopsView.tranceC : Self.warn
        ctx.saveGState()
        ctx.setShouldAntialias(true)
        if let r = h.rect {
            let box = r.insetBy(dx: 2, dy: 2)
            let path = CGPath(roundedRect: box, cornerWidth: 7, cornerHeight: 7, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(c.withAlphaComponent(0.10).cgColor)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setLineWidth(2)
            ctx.setLineDash(phase: -phase * 20, lengths: [7, 4])
            ctx.setStrokeColor(c.withAlphaComponent(0.9).cgColor)
            ctx.strokePath()
        }
        ctx.restoreGState()

        // etiqueta junto a la punta: lo que va a pasar, antes de soltar
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        let str = NSAttributedString(string: h.text, attributes: attrs)
        let sz = str.size()
        var pill = CGRect(x: tip.x + 14, y: tip.y + 10, width: sz.width + 16, height: sz.height + 8)
        if pill.maxX > bounds.maxX - 6 { pill.origin.x = tip.x - 14 - pill.width }
        if pill.maxY > bounds.maxY - 6 { pill.origin.y = tip.y - 10 - pill.height }
        pill.origin.x = max(6, pill.origin.x)
        pill.origin.y = max(6, pill.origin.y)
        let bg = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
        c.withAlphaComponent(0.95).setFill()
        bg.fill()
        str.draw(at: NSPoint(x: pill.minX + 8, y: pill.minY + 4))
    }
}
