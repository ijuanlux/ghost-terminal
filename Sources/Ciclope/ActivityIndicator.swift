import AppKit

// Estado de actividad de una sesión, para las pestañas y el LED del terminal:
// qué está haciendo el programa de dentro (claude, un build...).
enum ActivityState {
    case idle        // nada que contar
    case working     // comando en marcha escupiendo output (claude currando)
    case attention   // terminó o se quedó esperándote: verde hasta que teclees
    case background  // la TUI está quieta pero tiene un proceso suyo currando
    case asking      // parada esperando que le contestes tú (permiso, [y/N]...)
}

// LED de estado compartido por la sidebar y la esquina del terminal:
// ámbar parpadeando = trabajando, verde fijo = ha acabado y te espera,
// azul respirando = la pantalla está quieta pero por debajo corre un script
// (típico: claude sin pintar nada mientras su herramienta ejecuta algo largo),
// violeta latiendo = está parada esperando que le contestes tú.
final class ActivityDot: NSView {
    private(set) var state: ActivityState = .idle

    init(size: CGFloat = 7) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = size / 2
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ new: ActivityState) {
        // el parpadeo se re-arma aunque el estado no cambie: las animaciones de
        // capa se pierden al reciclar/mover la vista y apply() pasa por aquí
        let animated = (new == .working || new == .background || new == .asking)
        if new == state, !animated || layer?.animation(forKey: "blink") != nil { return }
        state = new
        layer?.removeAnimation(forKey: "blink")
        layer?.opacity = 1
        switch new {
        case .idle:
            isHidden = true
        case .working:
            isHidden = false
            layer?.backgroundColor = Theme.workingLED.cgColor
            glow(Theme.workingLED)
            let blink = CABasicAnimation(keyPath: "opacity")
            blink.fromValue = 1.0
            blink.toValue = 0.15
            blink.duration = 0.45
            blink.autoreverses = true
            blink.repeatCount = .infinity
            layer?.add(blink, forKey: "blink")
        case .background:
            isHidden = false
            layer?.backgroundColor = Theme.busyLED.cgColor
            glow(Theme.busyLED)
            // respiración lenta: se distingue del ámbar (parpadeo nervioso) y
            // del verde (fijo) de un vistazo, sin llamar la atención
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 1.0
            breathe.toValue = 0.35
            breathe.duration = 1.1
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(breathe, forKey: "blink")
        case .asking:
            isHidden = false
            layer?.backgroundColor = Theme.askLED.cgColor
            glow(Theme.askLED)
            // latido con pausa: pide turno sin el nerviosismo del ámbar
            let beat = CABasicAnimation(keyPath: "opacity")
            beat.fromValue = 1.0
            beat.toValue = 0.2
            beat.duration = 0.7
            beat.autoreverses = true
            beat.repeatCount = .infinity
            layer?.add(beat, forKey: "blink")
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 2.2
            pop.toValue = 1.0
            pop.duration = 0.35
            pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(pop, forKey: "pop")
        case .attention:
            isHidden = false
            layer?.backgroundColor = Theme.doneLED.cgColor
            glow(Theme.doneLED)
            // pop de aterrizaje para que el verde llame la atención al aparecer
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 2.0
            pop.toValue = 1.0
            pop.duration = 0.35
            pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(pop, forKey: "pop")
        }
    }

    private func glow(_ color: NSColor) {
        layer?.shadowColor = color.cgColor
        layer?.shadowOpacity = 0.9
        layer?.shadowRadius = 3
        layer?.shadowOffset = .zero
    }
}
