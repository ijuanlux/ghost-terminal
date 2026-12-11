import AppKit

// El fantasma fuera de la app: un panel sin marco que flota sobre el escritorio
// en todos los espacios, con el sprite vivo y una línea de estado. Sirve para
// no tener que volver a la ventana del terminal a ver cómo van tus Claudes.
//
// Lo que enseña, por orden de importancia:
//   1. tus sesiones de Claude Code (cuántas currando, cuántas te esperan y
//      cuántas te están pidiendo permiso), que es lo que de verdad te frena
//   2. una alerta del comando de estado, si lo has configurado (Zabbix, la
//      consola de Tier-1, lo que quieras)
//   3. el pulso de la máquina, cuando no hay nada más que contar
//
// Click = salta a la terminal que te espera. Arrastrándolo se mueve el panel.
final class GhostDeskPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class GhostDeskWindow {
    static let shared = GhostDeskWindow()

    private var panel: GhostDeskPanel?
    private var sprite: CyclopsView?
    private var label: NSTextField?
    private var refreshTimer: Timer?
    private var lastAlerted = ""

    private init() {}

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        SystemPulse.shared.start()
        StatusSource.shared.start()

        let width: CGFloat = 250
        let spriteSize = CyclopsView.spriteSize
        let height = spriteSize.height + 34

        let panel = self.panel ?? makePanel(size: NSSize(width: width, height: height))
        self.panel = panel
        panel.orderFrontRegardless()
        Prefs.deskGhost = true

        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: SystemPulse.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: StatusSource.changed, object: nil)
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    func hide() {
        panel?.orderOut(nil)
        refreshTimer?.invalidate()
        refreshTimer = nil
        NotificationCenter.default.removeObserver(self)
        Prefs.deskGhost = false
    }

    /// Le pide al comando de estado una lectura fresca ahora mismo.
    func refreshNow() {
        StatusSource.shared.poll()
    }

    private func makePanel(size: NSSize) -> GhostDeskPanel {
        let panel = GhostDeskPanel(contentRect: NSRect(origin: .zero, size: size),
                                   styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovableByWindowBackground = false

        let content = NSView(frame: NSRect(origin: .zero, size: size))
        panel.contentView = content

        let spriteSize = CyclopsView.spriteSize
        let ghost = CyclopsView(frame: NSRect(x: (size.width - spriteSize.width) / 2, y: 30,
                                              width: spriteSize.width, height: spriteSize.height))
        ghost.dragMovesWindow = true
        // click = ir a la sesión que te espera (y de paso refrescar el estado)
        ghost.onClick = { [weak self] in
            self?.refreshNow()
            (NSApp.delegate as? AppDelegate)?.gotoWaiting(nil)
        }
        content.addSubview(ghost)
        sprite = ghost

        let text = NSTextField(labelWithString: "")
        text.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        text.alignment = .center
        text.textColor = .white
        text.frame = NSRect(x: 6, y: 6, width: size.width - 12, height: 18)
        text.wantsLayer = true
        text.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        text.layer?.cornerRadius = 9
        text.drawsBackground = false
        content.addSubview(text)
        label = text

        // posición guardada, o abajo a la derecha la primera vez
        if let saved = UserDefaults.standard.string(forKey: "ghost.deskOrigin") {
            panel.setFrameOrigin(NSPointFromString(saved))
        } else if let visible = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 30, y: visible.minY + 40))
        }
        return panel
    }

    // MARK: - Estado

    @objc private func refresh() {
        guard let sprite else { return }
        let status = StatusSource.shared.status
        let pulse = SystemPulse.shared

        sprite.agitation = Prefs.systemPulse ? pulse.agitation : 0

        // Lo primero, tus Claudes: si alguno te está pidiendo permiso, eso es
        // lo único que quieres ver desde el otro lado de la pantalla.
        let claude = (NSApp.delegate as? AppDelegate)?.claudeSummary() ?? .init()
        if claude.asking > 0 {
            sprite.face = .asking
            sprite.aura = Theme.askLED
            label?.stringValue = String(format: L.t("desk.claudeAsking"), claude.asking)
            return
        }
        if claude.waiting > 0 {
            sprite.face = .party
            sprite.aura = Theme.doneLED
            label?.stringValue = String(format: L.t("desk.claudeWaiting"), claude.waiting)
            return
        }
        if claude.working > 0, status.state != .alert {
            sprite.face = .thinking
            sprite.aura = Theme.workingLED
            label?.stringValue = String(format: L.t("desk.claudeWorking"), claude.working)
            return
        }

        // el estado del mundo manda sobre el de la máquina: si el estate está
        // ardiendo da igual que la CPU esté tranquila
        switch status.state {
        case .alert:
            sprite.face = .error
            sprite.aura = Theme.errorLED
            label?.stringValue = short(status.text.isEmpty ? L.t("status.alert") : status.text)
            announce(status.text)
        case .warn:
            sprite.face = .watching
            sprite.aura = Theme.warnLED
            label?.stringValue = short(status.text.isEmpty ? L.t("status.warn") : status.text)
        case .ok:
            sprite.face = .normal
            sprite.aura = machineWarning()?.color
            label?.stringValue = machineWarning()?.text ?? short(status.text.isEmpty ? L.t("status.ok") : status.text)
            lastAlerted = ""
        case .unknown:
            sprite.face = .normal
            sprite.aura = machineWarning()?.color
            if let w = machineWarning() {
                label?.stringValue = w.text
            } else if StatusSource.shared.isConfigured, !status.text.isEmpty {
                label?.stringValue = short(status.text)
            } else {
                label?.stringValue = claude.total == 0 && !StatusSource.shared.isConfigured
                    ? machineLine()
                    : L.t("desk.claudeIdle")
            }
        }
    }

    private func machineWarning() -> (color: NSColor, text: String)? {
        Prefs.systemPulse ? SystemPulse.shared.warning : nil
    }

    private func machineLine() -> String {
        let s = SystemPulse.shared.sample
        var parts = ["CPU \(Int(s.cpu * 100))%", "RAM \(Int(s.memory * 100))%"]
        if s.hasBattery { parts.append("BAT \(Int(s.battery * 100))%\(s.charging ? "+" : "")") }
        return parts.joined(separator: "  ·  ")
    }

    private func short(_ text: String) -> String {
        text.count > 34 ? String(text.prefix(33)) + "…" : text
    }

    /// Una alerta nueva del estate se anuncia una sola vez con el aviso grande.
    private func announce(_ text: String) {
        guard text != lastAlerted else { return }
        lastAlerted = text
        GhostAlertCenter.shared.show(kind: .failed,
                                     title: L.t("alert.estate"),
                                     body: text) { [weak self] in self?.refreshNow() }
    }
}
