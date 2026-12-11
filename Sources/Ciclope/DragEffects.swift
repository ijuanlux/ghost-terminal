import AppKit
import QuartzCore

// MARK: - Efectos de arrastre
//
// El recuadro de "aquí caerá" es cristal esmerilado con brillo de acento:
// aparece con un rebote, se desliza de una zona a otra en vez de saltar, respira
// mientras esperas y lleva una pastilla con lo que va a pasar. El panel que
// arrastras se despega (se atenúa) y al soltar aterriza con un muelle y un
// destello. Cada cambio de zona da un toque de háptica en el trackpad.

final class DropHintView: NSView {
    private let glass = NSVisualEffectView()
    private let tint = NSView()
    private let pill = NSVisualEffectView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private(set) var isShown = false
    private var token = 0
    private var lastText = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) no se usa") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerRadius = 12
        layer?.shadowOffset = .zero
        layer?.shadowRadius = 18
        layer?.shadowOpacity = 0.5
        isHidden = true

        glass.material = .hudWindow
        glass.blendingMode = .withinWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 12
        glass.layer?.masksToBounds = true
        glass.alphaValue = 0.85
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)

        tint.wantsLayer = true
        tint.layer?.cornerRadius = 12
        tint.layer?.borderWidth = 1.5
        tint.frame = bounds
        tint.autoresizingMask = [.width, .height]
        addSubview(tint)

        pill.material = .popover
        pill.blendingMode = .withinWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 15
        pill.layer?.masksToBounds = true
        pill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)

        icon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [icon, label])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(stack)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: centerXAnchor),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),
            pill.heightAnchor.constraint(equalToConstant: 30),
            pill.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -14),
            stack.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        applyTheme()
    }

    func applyTheme() {
        layer?.shadowColor = Theme.accent.cgColor
        tint.layer?.backgroundColor = Theme.accent.withAlphaComponent(0.13).cgColor
        tint.layer?.borderColor = Theme.accent.withAlphaComponent(0.85).cgColor
        icon.contentTintColor = Theme.accent
        label.textColor = Theme.fg
    }

    /// Enseña el recuadro en `target` (coordenadas del superview). Si ya estaba
    /// visible, se desliza hasta allí.
    func show(_ target: NSRect, text: String, symbol: String) {
        token += 1
        if text != lastText {
            lastText = text
            label.stringValue = text
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        if !isShown {
            isShown = true
            isHidden = false
            frame = target.insetBy(dx: target.width * 0.04, dy: target.height * 0.04)
            alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 1.3, 0.35, 1)
                animator().frame = target
                animator().alphaValue = 1
            }
            breathe()
            DragFX.tick()
        } else if frame != target {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.15, 0.4, 1)
                animator().frame = target
                animator().alphaValue = 1
            }
            DragFX.tick()
        }
    }

    /// Lo esconde. `commit` = se soltó aquí: se expande un poco y se funde,
    /// como absorbido por la zona.
    func hide(commit: Bool = false) {
        guard isShown else {
            if !isHidden && alphaValue == 0 { isHidden = true }
            return
        }
        isShown = false
        token += 1
        let mine = token
        let f = frame
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = commit ? 0.26 : 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 0
            animator().frame = commit
                ? f.insetBy(dx: -6, dy: -6)
                : f.insetBy(dx: f.width * 0.03, dy: f.height * 0.03)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.token == mine else { return }
                self.isHidden = true
                self.layer?.removeAnimation(forKey: "breathe")
            }
        })
    }

    /// El brillo late suave mientras esperas a soltar.
    private func breathe() {
        guard let layer, layer.animation(forKey: "breathe") == nil else { return }
        let a = CABasicAnimation(keyPath: "shadowOpacity")
        a.fromValue = 0.3
        a.toValue = 0.8
        a.duration = 1.1
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(a, forKey: "breathe")
    }
}

enum DragFX {
    /// Toque de háptica en el trackpad (si no hay Force Touch no pasa nada).
    static func tick() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// El panel que arrastras se despega: se atenúa.
    static func lift(_ v: NSView) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            v.animator().alphaValue = 0.55
        }
    }

    static func unlift(_ v: NSView) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            v.animator().alphaValue = 1
        }
    }

    /// Aterrizaje: muelle de escala desde el centro y un destello de acento.
    static func land(_ v: NSView) {
        v.alphaValue = 1
        v.wantsLayer = true
        // el layout del split acaba de moverlo: esperar a que se asiente
        DispatchQueue.main.async {
            v.layoutSubtreeIfNeeded()
            guard let layer = v.layer, v.window != nil else { return }
            let b = v.bounds
            let cx = b.midX, cy = b.midY
            var t = CATransform3DMakeTranslation(cx, cy, 0)
            t = CATransform3DScale(t, 0.965, 0.965, 1)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: t)
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            spring.damping = 13
            spring.stiffness = 240
            spring.mass = 1
            spring.initialVelocity = 2
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: "land")

            let flash = FlashView(frame: b)
            flash.autoresizingMask = [.width, .height]
            v.addSubview(flash, positioned: .above, relativeTo: nil)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.6
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                flash.animator().alphaValue = 0
            }, completionHandler: { flash.removeFromSuperview() })
            tick()
        }
    }
}

/// Destello del aterrizaje: borde y velo de acento, sin clicks.
private final class FlashView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 2
        layer?.borderColor = Theme.accent.withAlphaComponent(0.9).cgColor
        layer?.backgroundColor = Theme.accent.withAlphaComponent(0.16).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) no se usa") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
