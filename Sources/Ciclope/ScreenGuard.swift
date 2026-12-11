import AppKit

// Guardián de pantallas: al desconectar una pantalla (quitar el HDMI), al
// cambiar la resolución o al arrancar con menos pantallas que la última vez,
// recoloca las ventanas de Ghost que se hayan quedado fuera.
//
// macOS suele mover solo las ventanas normales, pero no las nuestras: la
// pantalla completa propia (GhostWindow) se salta constrainFrameRect a
// propósito, las caras escondidas del cubo están orderOut y no las toca
// nadie, y el fantasma de escritorio guarda su origen en UserDefaults. Antes
// había que salir y volver a entrar en pantalla completa para rescatarlas.

@MainActor
enum ScreenGuard {
    private static var pending: DispatchWorkItem?

    static func start() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { rescueSoon() }
        }
    }

    /// macOS manda dos o tres avisos seguidos mientras reorganiza las
    /// pantallas: se espera a que se asiente y se rescata una vez.
    static func rescueSoon(after delay: TimeInterval = 0.6) {
        pending?.cancel()
        let item = DispatchWorkItem { MainActor.assumeIsolated { rescueAll() } }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    static func rescueAll() {
        guard !NSScreen.screens.isEmpty else { return }
        for w in NSApp.windows {
            if let g = w as? GhostWindow {
                g.rescueOffscreen()
                (g.windowController as? TerminalWindowController)?.clearDragLeftovers()
            } else if w is GhostDeskPanel, isLost(w.frame) {
                let v = bestScreen(for: w.frame).visibleFrame
                w.setFrameOrigin(NSPoint(x: v.maxX - w.frame.width - 30, y: v.minY + 40))
                UserDefaults.standard.set(NSStringFromPoint(w.frame.origin), forKey: "ghost.deskOrigin")
            }
        }
    }

    // MARK: - Geometría

    /// Pantalla con más trozo de ese rectángulo; si no toca ninguna, la principal.
    static func bestScreen(for r: NSRect) -> NSScreen {
        let screens = NSScreen.screens
        let best = screens.max { area($0.frame.intersection(r)) < area($1.frame.intersection(r)) }
        if let best, area(best.frame.intersection(r)) > 0 { return best }
        return NSScreen.main ?? screens[0]
    }

    /// Perdida = no queda a la vista un trozo de la barra de título por el
    /// que agarrarla (80x20 px) en ninguna pantalla.
    static func isLost(_ r: NSRect) -> Bool {
        let strip = NSRect(x: r.minX, y: r.maxY - 24, width: r.width, height: 24)
        return !NSScreen.screens.contains { s in
            let i = s.visibleFrame.intersection(strip)
            return i.width >= 80 && i.height >= 20
        }
    }

    /// Mete el rectángulo dentro de `v`: si ya tocaba esa pantalla se arrima al
    /// borde; si venía de una pantalla que ya no existe, se centra.
    static func fit(_ r: NSRect, in v: NSRect) -> NSRect {
        var f = r
        f.size.width = min(f.width, v.width)
        f.size.height = min(f.height, v.height)
        if area(v.intersection(r)) == 0 {
            f.origin = NSPoint(x: v.midX - f.width / 2, y: v.midY - f.height / 2)
            return f
        }
        f.origin.x = min(max(f.minX, v.minX), v.maxX - f.width)
        f.origin.y = min(max(f.minY, v.minY), v.maxY - f.height)
        return f
    }

    /// El marco tal cual si se ve, o rescatado a la mejor pantalla si no.
    static func onScreen(_ r: NSRect) -> NSRect {
        isLost(r) ? fit(r, in: bestScreen(for: r).visibleFrame) : r
    }

    private static func area(_ r: NSRect) -> CGFloat {
        r.isNull || r.isEmpty ? 0 : r.width * r.height
    }
}
