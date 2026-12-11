import AppKit

// Dígitos 0/1 en pixel (3x5), para los efectos "tech" del fantasma y de la
// llegada de información.
enum PixelBits {
    private static let glyphs: [[String]] = [
        ["xxx", "x.x", "x.x", "x.x", "xxx"],   // 0
        [".x.", "xx.", ".x.", ".x.", "xxx"],   // 1
    ]

    /// Pinta un 0 o un 1 con la esquina inferior izquierda en `p`.
    static func draw(_ bit: Int, at p: CGPoint, px: CGFloat, in ctx: CGContext) {
        let g = glyphs[bit & 1]
        for (r, line) in g.enumerated() {
            for (c, ch) in line.enumerated() where ch == "x" {
                ctx.fill(CGRect(x: (p.x + CGFloat(c) * px).rounded(),
                                y: (p.y + CGFloat(g.count - 1 - r) * px).rounded(),
                                width: px, height: px))
            }
        }
    }
}

// La info llega: cuando una cadena trae un resumen nuevo (el script de la
// otra terminal ha terminado), sale del fantasma un chorro de 0/1 hacia la
// terminal donde preguntas y, al llegar, su marco se enciende y la recorre
// una línea de escaneo. Así se ve que "ya lo tiene".
//
// Capa transparente sobre toda la ventana, sin clicks (hitTest nil), que
// solo anima mientras hay algo que enseñar.
final class ArrivalOverlay: NSView {
    private struct Bit { var t: CGFloat; var speed: CGFloat; var bit: Int; var dest: CGPoint; var lift: CGFloat }
    private struct Arrival {
        var from: CGPoint
        var rect: CGRect
        var bits: [Bit] = []
        var emitted = 0
        var glow: CGFloat = 0      // 0...1 marco encendido
        var scan: CGFloat = -1     // 0...1 línea de escaneo; -1 = aún no
        var rain: [(p: CGPoint, bit: Int, life: CGFloat)] = []
        var done: Bool { emitted >= Arrival.total && bits.isEmpty && glow <= 0 && scan < 0 && rain.isEmpty }
        static let total = 26
    }
    private var arrivals: [Arrival] = []
    private var timer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Lanza la llegada: de `from` (el fantasma) al rectángulo de la terminal
    /// destino, ambos en coordenadas de esta vista.
    func deliver(from: CGPoint, to rect: CGRect) {
        arrivals.append(Arrival(from: from, rect: rect))
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
            RunLoop.main.add(timer!, forMode: .common)
        }
    }

    private func tick() {
        for i in arrivals.indices {
            var a = arrivals[i]
            // el chorro sale a ráfagas de 2 por frame
            if a.emitted < Arrival.total {
                for _ in 0..<2 where a.emitted < Arrival.total {
                    let dest = CGPoint(x: a.rect.minX + .random(in: 0.1...0.9) * a.rect.width,
                                       y: a.rect.maxY - .random(in: 8...40))
                    a.bits.append(Bit(t: 0, speed: .random(in: 0.035...0.06), bit: Int.random(in: 0...1),
                                      dest: dest, lift: .random(in: 20...70)))
                    a.emitted += 1
                }
            }
            var landed = 0
            for j in a.bits.indices {
                a.bits[j].t += a.bits[j].speed * (0.6 + a.bits[j].t)   // acelera al llegar
                if a.bits[j].t >= 1 { landed += 1 }
            }
            for b in a.bits where b.t >= 1 {
                a.rain.append((b.dest, b.bit, 1))
            }
            a.bits.removeAll { $0.t >= 1 }
            // el primer bit que llega enciende el marco y arranca el escaneo
            if landed > 0 { a.glow = 1; if a.scan < 0 { a.scan = 0 } }
            else { a.glow = max(0, a.glow - 0.03) }
            if a.scan >= 0 { a.scan += 0.035; if a.scan > 1 { a.scan = -1 } }
            for k in a.rain.indices {
                a.rain[k].p.y -= 2.2
                a.rain[k].life -= 0.04
            }
            a.rain.removeAll { $0.life <= 0 || $0.p.y < a.rect.minY }
            arrivals[i] = a
        }
        arrivals.removeAll { $0.done }
        if arrivals.isEmpty {
            timer?.invalidate()
            timer = nil
        }
        needsDisplay = true
    }

    private func position(of b: Bit, from: CGPoint) -> CGPoint {
        let t = min(1, b.t)
        // curva: sube un poco y cae sobre el destino
        let x = from.x + (b.dest.x - from.x) * t
        let y = from.y + (b.dest.y - from.y) * t + sin(t * .pi) * b.lift
        return CGPoint(x: x, y: y)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let c = CyclopsView.tranceC
        for a in arrivals {
            // marco que se enciende al llegar
            if a.glow > 0 {
                ctx.setShouldAntialias(true)
                let path = CGPath(roundedRect: a.rect.insetBy(dx: 2, dy: 2), cornerWidth: 8, cornerHeight: 8, transform: nil)
                for (w, alpha) in [(9.0, 0.18), (4.0, 0.4), (1.5, 0.95)] as [(CGFloat, CGFloat)] {
                    ctx.addPath(path)
                    ctx.setLineWidth(w)
                    ctx.setStrokeColor(c.withAlphaComponent(alpha * a.glow).cgColor)
                    ctx.strokePath()
                }
            }
            // línea de escaneo bajando por la terminal
            if a.scan >= 0 {
                let y = a.rect.maxY - a.rect.height * a.scan
                let band = CGRect(x: a.rect.minX + 3, y: y - 14, width: a.rect.width - 6, height: 14)
                ctx.saveGState()
                ctx.clip(to: band)
                let grad = CGGradient(colorsSpace: nil,
                                      colors: [c.withAlphaComponent(0).cgColor, c.withAlphaComponent(0.22).cgColor] as CFArray,
                                      locations: [0, 1])!
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: band.minY), end: CGPoint(x: 0, y: band.maxY), options: [])
                ctx.restoreGState()
                ctx.setFillColor(c.withAlphaComponent(0.8).cgColor)
                ctx.fill(CGRect(x: a.rect.minX + 3, y: y, width: a.rect.width - 6, height: 1.5))
            }
            ctx.setShouldAntialias(false)
            // bits en vuelo, con un eco detrás
            for b in a.bits {
                let p = position(of: b, from: a.from)
                let back = position(of: Bit(t: max(0, b.t - 0.08), speed: 0, bit: b.bit, dest: b.dest, lift: b.lift), from: a.from)
                ctx.setFillColor(c.withAlphaComponent(0.35).cgColor)
                PixelBits.draw(b.bit, at: back, px: 1.5, in: ctx)
                ctx.setFillColor(NSColor.white.cgColor)
                PixelBits.draw(b.bit, at: p, px: 2, in: ctx)
            }
            // y al aterrizar, caen un poco dentro de la terminal y se apagan
            for r in a.rain {
                ctx.setFillColor(c.withAlphaComponent(r.life).cgColor)
                PixelBits.draw(r.bit, at: r.p, px: 1.5, in: ctx)
            }
        }
    }
}
