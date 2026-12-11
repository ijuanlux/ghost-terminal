import AppKit

// Ghost, el personaje, y lo que le da vida ahora.
//
// Hasta 2026-08-31 Ghost era un copiloto que hablaba con un LLM local (el
// comando `boo`). Esa idea no siguió y se quitó entera. Lo que hace ahora no
// necesita ningún modelo: refleja el estado real de la terminal, avisa cuando
// tienes que volver, vigila lo que le encargues y lleva puesto el pulso de la
// máquina. Todo con datos que la app ya tiene.
//
// - Espejo (Prefs.ghostMirrors): la cara y el aura siguen a la pestaña activa.
//   Trabajando = pensando con su ruedita, esperándote = fiesta, currando por
//   debajo = de guardia, preguntándote = "!" sobre la cabeza.
// - Guardián: arrástralo sobre un panel y se queda vigilando ese comando; si
//   se cae te lo dice con cara de malas noticias.
// - Pulso (Prefs.systemPulse): con la máquina ahogada se pone nervioso y el
//   aura tira a naranja o rojo. Solo cuando la terminal no tiene nada que decir.
final class Ghost {
    weak var view: CyclopsView?
    weak var bubble: BubbleView?

    /// Sesión bajo vigilancia (el guardián), si la hay.
    private(set) weak var watched: TerminalSession?
    private var watchedCommand: String?

    private var faceTimer: Timer?
    private var celebrateTimer: Timer?
    private var holdUntil = Date.distantPast
    private var mirrored: ActivityState = .idle

    /// Tiene una pregunta abierta (comandos de Claude esperando tu sí): manda
    /// sobre el espejo hasta que contestes.
    var asking = false {
        didSet { if asking != oldValue { applyMirror() } }
    }

    /// Le estás hablando: manda sobre todo lo demás mientras dure.
    var listening = false {
        didSet { if listening != oldValue { applyMirror() } }
    }

    /// En trance: le está pasando por dentro el contexto de otra terminal.
    var trance = false {
        didSet { if trance != oldValue { applyMirror() } }
    }

    init() {
        NotificationCenter.default.addObserver(self, selector: #selector(pulseChanged),
                                               name: SystemPulse.changed, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: - Hablar

    /// Le hace decir algo en el bocadillo (click en el bocadillo = copiar).
    func say(_ text: String, holdFor: TimeInterval = 6) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let bubble = self.bubble else { return }
            bubble.anchor = self.view
            bubble.say(text, holdFor: holdFor)
        }
    }

    /// Le cierra la boca.
    func hush() {
        DispatchQueue.main.async { [weak self] in self?.bubble?.dismiss() }
    }

    /// Le pone una cara un rato y la deja como estaba.
    /// `seconds: nil` la deja fija hasta el siguiente cambio.
    func face(_ f: CyclopsView.Face, for seconds: TimeInterval? = 3) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.faceTimer?.invalidate()
            self.faceTimer = nil
            self.view?.face = f
            guard let seconds else { return }
            self.holdUntil = Date().addingTimeInterval(seconds)
            self.faceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
                self?.holdUntil = .distantPast
                self?.applyMirror()
            }
        }
    }

    // MARK: - Espejo del estado de la terminal

    /// La ventana le cuenta cómo está la pestaña que estás mirando.
    func mirror(_ state: ActivityState) {
        let changed = state != mirrored
        mirrored = state
        if changed, state == .attention {
            // entra en verde: que se note una vez
            view?.face = .party
        }
        if state != .attention {
            celebrateTimer?.invalidate()
            celebrateTimer = nil
        }
        applyMirror()
    }

    private func applyMirror() {
        guard let view else { return }
        if listening {
            view.face = .listening
            return
        }
        guard Prefs.ghostMirrors else {
            view.face = .normal
            view.aura = pulseAura()
            view.agitation = pulseAgitation()
            return
        }
        guard Date() >= holdUntil else { return }   // hay una cara puesta a mano
        view.agitation = pulseAgitation()

        if asking {
            view.face = .asking
            view.aura = Theme.askLED
            return
        }
        if trance {
            view.face = .trance
            view.aura = CyclopsView.tranceC
            return
        }

        if watched != nil, mirrored != .asking {
            // de guardia: el encargo manda sobre el estado de la pestaña
            view.face = .watching
            view.aura = Theme.busyLED
            return
        }

        switch mirrored {
        case .working:
            view.face = .thinking
            view.aura = Theme.workingLED
        case .background:
            view.face = .watching
            view.aura = Theme.busyLED
        case .attention:
            // el bote es para que lo pilles de reojo, no para siempre: a los
            // 4s se calma y deja solo el aura verde de "esto te espera"
            if view.face != .normal || celebrateTimer != nil {
                view.face = .party
                celebrateTimer?.invalidate()
                celebrateTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
                    self?.celebrateTimer = nil
                    if self?.mirrored == .attention { self?.view?.face = .normal }
                }
            }
            view.aura = Theme.doneLED
        case .asking:
            view.face = .asking
            view.aura = Theme.askLED
        case .idle:
            view.face = .normal
            view.aura = pulseAura()
        }
    }

    @objc private func pulseChanged() {
        applyMirror()
    }

    /// Con la terminal en calma, el aura la manda la máquina.
    private func pulseAura() -> NSColor? {
        guard Prefs.systemPulse else { return nil }
        return SystemPulse.shared.warning?.color
    }

    private func pulseAgitation() -> CGFloat {
        Prefs.systemPulse ? SystemPulse.shared.agitation : 0
    }

    // MARK: - Guardián

    /// Empieza a vigilar una sesión: si su comando se cae, te lo dice.
    func watch(_ session: TerminalSession, command: String?) {
        watched = session
        watchedCommand = command
        applyMirror()
    }

    func stopWatching() {
        watched = nil
        watchedCommand = nil
        applyMirror()
    }

    var watchedLabel: String? { watchedCommand }

    /// La sesión vigilada ha terminado un comando: veredicto.
    /// Devuelve true si Ghost tenía algo que decir sobre él.
    @discardableResult
    func watchdogVerdict(session: TerminalSession, command: String, exit: Int) -> Bool {
        guard watched === session else { return false }
        stopWatching()
        if exit == 0 {
            face(.party, for: 4)
            say(String(format: L.t("watch.ok"), Ghost.shorten(command)))
        } else {
            face(.error, for: 6)
            say(String(format: L.t("watch.failed"), Ghost.shorten(command), exit))
        }
        return true
    }

    static func shorten(_ command: String, _ max: Int = 34) -> String {
        let flat = command.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > max ? String(flat.prefix(max - 1)) + "…" : flat
    }
}
