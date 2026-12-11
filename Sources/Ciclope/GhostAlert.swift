import AppKit

// El aviso que se sale de la ventana: cuando un comando largo termina, cuando
// claude te pide permiso o cuando se cae algo que Ghost vigilaba, el fantasma
// aparece flotando en la esquina de la PANTALLA (no de la ventana) aunque la
// app esté en segundo plano. Click = te lleva a esa terminal.
final class GhostAlertWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

enum GhostAlertKind {
    case done       // terminó y tú no estabas mirando
    case asking     // te está pidiendo una respuesta
    case failed     // se ha caído algo

    var tint: NSColor {
        switch self {
        case .done: return Theme.doneLED
        case .asking: return Theme.askLED
        case .failed: return Theme.errorLED
        }
    }
}

final class GhostAlertCenter {
    static let shared = GhostAlertCenter()

    private var window: GhostAlertWindow?
    private var hideTimer: Timer?
    private var onClick: (() -> Void)?

    private init() {}

    /// Enseña el aviso. Si ya había uno, lo sustituye (no se apilan carteles).
    func show(kind: GhostAlertKind, title: String, body: String, onClick: @escaping () -> Void) {
        guard Prefs.desktopAlerts else { return }
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
            print("ALERT \(kind) \(title) · \(body)")
            fflush(stdout)
        }
        self.onClick = onClick
        let card = buildCard(kind: kind, title: title, body: body)
        let size = NSSize(width: 320, height: 92)

        let win = window ?? makeWindow(size: size)
        window = win
        win.contentView = card
        win.setContentSize(size)
        place(win, size: size)
        win.alphaValue = 0
        win.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            win.animator().alphaValue = 1
        }
        // entra deslizándose desde abajo
        let final = win.frame.origin
        win.setFrameOrigin(NSPoint(x: final.x, y: final.y - 26))
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.34
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            win.animator().setFrameOrigin(final)
        }

        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 14, repeats: false) { [weak self] _ in
            self?.dismiss()
        }
    }

    func dismiss() {
        hideTimer?.invalidate()
        hideTimer = nil
        guard let win = window else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            win.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.window?.orderOut(nil)
        })
    }

    fileprivate func cardTapped() {
        let action = onClick
        dismiss()
        NSApp.activate(ignoringOtherApps: true)
        action?()
    }

    private func makeWindow(size: NSSize) -> GhostAlertWindow {
        let win = GhostAlertWindow(contentRect: NSRect(origin: .zero, size: size),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.ignoresMouseEvents = false
        return win
    }

    private func place(_ win: NSWindow, size: NSSize) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        win.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 18,
                                   y: visible.minY + 18))
    }

    private func buildCard(kind: GhostAlertKind, title: String, body: String) -> NSView {
        let card = ClickThroughCard(frame: NSRect(x: 0, y: 0, width: 320, height: 92))
        card.wantsLayer = true
        card.layer?.backgroundColor = Theme.bg.blended(withFraction: 0.06, of: .white)?.cgColor
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        card.layer?.borderColor = kind.tint.withAlphaComponent(0.75).cgColor
        card.target = self

        let ghost = NSImageView(frame: NSRect(x: 14, y: 16, width: 60, height: 60))
        ghost.image = CyclopsView.spriteImage(pixel: 2.4)
        ghost.imageScaling = .scaleProportionallyUpOrDown
        card.addSubview(ghost)

        let dot = NSView(frame: NSRect(x: 78, y: 57, width: 8, height: 8))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = kind.tint.cgColor
        dot.layer?.cornerRadius = 4
        card.addSubview(dot)

        let t = NSTextField(labelWithString: title)
        t.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        t.textColor = Theme.fg
        t.frame = NSRect(x: 92, y: 52, width: 214, height: 18)
        card.addSubview(t)

        let b = NSTextField(labelWithString: body)
        b.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        b.textColor = Theme.fg.withAlphaComponent(0.7)
        b.lineBreakMode = .byTruncatingMiddle
        b.frame = NSRect(x: 92, y: 20, width: 214, height: 30)
        b.maximumNumberOfLines = 2
        card.addSubview(b)

        return card
    }
}

/// Tarjeta que se traga el click entero (sin activar la app hasta pulsarla).
private final class ClickThroughCard: NSView {
    weak var target: GhostAlertCenter?

    override func mouseDown(with event: NSEvent) {
        target?.cardTapped()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}
