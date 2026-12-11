import AppKit

// Pantalla completa propia de Ghost (estilo iTerm "non-native"): la ventana
// ocupa la pantalla entera en el MISMO Space, con barra de menús y Dock
// escondidos mientras tenga el foco. La nativa de macOS mete cada ventana en
// su propio Space, y ahí las otras caras del cubo no pueden aparecer: con
// esta el cubo gira igual a pantalla completa. El botón verde, ⌃⌘F y el menú
// llaman a toggleFullScreen, que se redirige aquí.

final class GhostWindow: NSWindow {
    private(set) var isSimpleFull = false
    /// Marco normal al que se vuelve al salir de pantalla completa.
    private(set) var normalFrame: NSRect = .zero

    override func toggleFullScreen(_ sender: Any?) { setSimpleFull(!isSimpleFull) }

    func setSimpleFull(_ on: Bool, normal: NSRect? = nil) {
        guard let screen = screen ?? NSScreen.main else { return }
        if on {
            if !isSimpleFull { normalFrame = normal ?? frame }
            else if let normal { normalFrame = normal }
            isSimpleFull = true
            setFrame(screen.frame, display: true)
        } else {
            guard isSimpleFull else { return }
            isSimpleFull = false
            // el marco normal puede ser de una pantalla que ya no está
            setFrame(ScreenGuard.onScreen(normal ?? normalFrame), display: true)
        }
        isMovable = !isSimpleFull
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(b)?.isHidden = isSimpleFull
        }
        Self.updatePresentation()
    }

    /// Tras un cambio de pantallas: a pantalla completa, ocupar entera la
    /// pantalla en la que está (o la que queda, si la suya desapareció) y
    /// traerse el marco normal; en ventana, rescatarla si quedó fuera.
    func rescueOffscreen() {
        if isSimpleFull {
            let target = ScreenGuard.bestScreen(for: frame)
            if frame != target.frame { setFrame(target.frame, display: isVisible) }
            if ScreenGuard.isLost(normalFrame) || !target.frame.intersects(normalFrame) {
                normalFrame = ScreenGuard.fit(normalFrame, in: target.visibleFrame)
            }
        } else if ScreenGuard.isLost(frame) {
            setFrame(ScreenGuard.onScreen(frame), display: isVisible)
        }
    }

    /// La cara que llega se pone en el mismo modo que la que se va.
    func matchMode(of other: NSWindow?, frame: NSRect) {
        if let o = other as? GhostWindow, o.isSimpleFull {
            // a la MISMA pantalla que la que se va: una cara escondida puede
            // seguir apuntando a otra (o a una que ya no existe)
            setFrame(o.frame, display: false)
            setSimpleFull(true, normal: o.normalFrame)
        } else {
            if isSimpleFull { setSimpleFull(false, normal: frame) }
            else { setFrame(frame, display: true) }
        }
    }

    /// A pantalla completa no hay que dejar que AppKit baje la ventana por
    /// debajo de la barra de menús.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        isSimpleFull ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    override func becomeKey() {
        super.becomeKey()
        Self.updatePresentation()
    }

    override func resignKey() {
        super.resignKey()
        DispatchQueue.main.async { Self.updatePresentation() }
    }

    /// Menús y Dock escondidos solo mientras la ventana con el foco esté a
    /// pantalla completa (la capa del cubo no cuenta: no cambia nada).
    static func updatePresentation() {
        let key = NSApp.keyWindow
        if key != nil, !(key is GhostWindow) { return }
        let full = (key as? GhostWindow)?.isSimpleFull == true
        let want: NSApplication.PresentationOptions = full ? [.autoHideMenuBar, .autoHideDock] : []
        if NSApp.presentationOptions != want { NSApp.presentationOptions = want }
    }
}
