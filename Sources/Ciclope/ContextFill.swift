import AppKit

// El fantasma se llena de contexto.
//
// La sábana se tiñe de abajo arriba con el contexto usado del Claude que corre
// en la terminal con el foco (ClaudeTracker): verde agua con poco, ámbar hacia
// la mitad, rojo cerca del compact. Desde el 70 % el líquido se agita y
// burbujea; desde el 85 % además le cae una gota de sudor junto al ojo.
// Cuando Claude compacta (el contexto cae de golpe) se vacía deprisa y suelta
// por la falda una lluvia de bits 0/1 que caen y se apagan.
//
// Todo va en el mismo pixel art del sprite: el líquido se mezcla con el
// blanco de la sábana en vez de taparlo, para que siga siendo un fantasma.

struct ContextFillState {
    /// Lo que pinta ahora (persigue al objetivo poco a poco).
    var shown: CGFloat = 0
    /// Vaciándose tras un compact: baja mucho más rápido.
    var draining = false

    struct Bubble { var col: Int; var row: CGFloat; var speed: CGFloat }
    var bubbles: [Bubble] = []

    struct SpillBit { var x, y, vx, vy: CGFloat; var bit: Int; var life: CGFloat }
    var spill: [SpillBit] = []

    /// Gota de sudor: <0 = no hay; 0...1 = bajando.
    var sweat: CGFloat = -1

    /// Filas del cuerpo que puede llenar (de la falda a la coronilla).
    static let bodyRows: CGFloat = 20
    /// Columnas por las que suben burbujas (dentro de la sábana).
    static let bubbleCols = 4...19

    var busy: Bool { shown > 0.69 || draining || !spill.isEmpty }

    /// Color del líquido según lo lleno que está.
    static func liquid(_ f: CGFloat) -> NSColor {
        let green = NSColor(srgbRed: 0.30, green: 0.92, blue: 0.68, alpha: 1)
        let amber = NSColor(srgbRed: 1.00, green: 0.74, blue: 0.18, alpha: 1)
        let red   = NSColor(srgbRed: 1.00, green: 0.28, blue: 0.24, alpha: 1)
        if f < 0.5 { return green }
        if f < 0.7 { return green.blended(withFraction: (f - 0.5) / 0.2, of: amber) ?? amber }
        if f < 0.85 { return amber.blended(withFraction: (f - 0.7) / 0.15, of: red) ?? red }
        return red
    }

    /// Nivel de la superficie (en filas desde la falda) en una columna.
    func surface(col: Int, phase: CGFloat) -> CGFloat {
        let amp: CGFloat = shown >= 0.7 ? 0.6 + (shown - 0.7) * 4 : 0.35
        let speed: CGFloat = shown >= 0.85 ? 5 : 3
        return shown * Self.bodyRows + 0.6 + sin(phase * speed + CGFloat(col) * 0.7) * amp
    }

    /// El objetivo ha cambiado. Devuelve true si ha sido un compact.
    mutating func retarget(from old: CGFloat?, to new: CGFloat?, spillAt origin: (x: ClosedRange<CGFloat>, y: CGFloat)) -> Bool {
        guard let old, let new, old - new > 0.15 else { return false }
        draining = true
        let n = Int(min(40, max(14, (old - new) * 70)))
        for _ in 0..<n {
            spill.append(SpillBit(x: .random(in: origin.x), y: origin.y + .random(in: 0...6),
                                  vx: .random(in: -1.3...1.3), vy: .random(in: 0.6...2.6),
                                  bit: Int.random(in: 0...1), life: .random(in: 0.8...1.0)))
        }
        return true
    }

    /// Directo al nivel, sin animación ni efectos (ventana tapada).
    mutating func settle(at target: CGFloat) {
        shown = target
        draining = false
        bubbles.removeAll()
        spill.removeAll()
        sweat = -1
    }

    /// Un fotograma de física.
    mutating func step(target: CGFloat, phase: CGFloat) {
        let diff = target - shown
        let rate: CGFloat = draining ? 0.03 : 0.008
        if abs(diff) <= rate { shown = target; draining = false } else { shown += diff > 0 ? rate : -rate }

        // burbujas: más cuanto más lleno, solo pasado el 70 %
        if shown >= 0.7 && !draining {
            let p = Double(0.06 + (shown - 0.7) * 1.1)
            if Double.random(in: 0...1) < p {
                bubbles.append(Bubble(col: Int.random(in: Self.bubbleCols), row: CGFloat.random(in: 1...3),
                                      speed: .random(in: 0.18...0.42)))
            }
        }
        bubbles = bubbles.compactMap { b in
            var b = b
            b.row += b.speed
            return b.row < surface(col: b.col, phase: phase) - 0.5 ? b : nil
        }

        // sudor pasado el 85 %
        if sweat >= 0 {
            sweat += 0.025
            if sweat > 1 { sweat = -1 }
        } else if shown >= 0.85 && !draining && Double.random(in: 0...1) < 0.012 {
            sweat = 0
        }

        spill = spill.compactMap { s in
            var s = s
            s.x += s.vx
            s.y += s.vy
            s.vy -= 0.32
            s.life -= 0.022
            return s.life > 0 ? s : nil
        }
    }
}

extension CyclopsView {
    /// Pinta burbujas, sudor y bits derramados (el líquido va en el bucle de celdas).
    func drawContextExtras(ctx: CGContext, state: ContextFillState, rows: Int, baseY: CGFloat,
                           sway: CGFloat, scale: CGFloat, xPad: CGFloat) {
        let liquid = ContextFillState.liquid(state.shown)
        for b in state.bubbles {
            NSColor.white.withAlphaComponent(0.85).setFill()
            ctx.fill(CGRect(x: xPad + CGFloat(b.col) * scale + sway,
                            y: b.row.rounded() * scale + baseY, width: scale, height: scale))
        }
        if state.sweat >= 0 {
            // junto al ojo, a la derecha, resbalando por la mejilla
            let x = xPad + 17 * scale + sway
            let y0 = CGFloat(rows - 1 - 6) * scale + baseY
            let y = (y0 - state.sweat * 5 * scale).rounded()
            let drop = NSColor(srgbRed: 0.55, green: 0.85, blue: 1.0, alpha: 1 - state.sweat * 0.5)
            drop.setFill()
            ctx.fill(CGRect(x: x, y: y, width: scale, height: scale * 2))
            ctx.fill(CGRect(x: x - scale * 0.5, y: y - scale, width: scale * 2, height: scale))
        }
        guard !state.spill.isEmpty else { return }
        ctx.setShouldAntialias(true)
        let font = NSFont.monospacedSystemFont(ofSize: 7, weight: .heavy)
        for s in state.spill {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: liquid.withAlphaComponent(max(0, min(1, s.life))),
            ]
            ("\(s.bit)" as NSString).draw(at: NSPoint(x: s.x.rounded(), y: s.y.rounded()), withAttributes: attrs)
        }
        ctx.setShouldAntialias(false)
    }
}
