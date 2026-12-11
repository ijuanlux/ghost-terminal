import AppKit
import AVFoundation

// Menú "Ghost" con lo nuevo (hitos, búsqueda, bloques, cambios de Claude,
// grabación, semáforo, voz) y la voz del fantasma.

final class Extras: NSObject {
    static let shared = Extras()

    private var wc: TerminalWindowController? {
        (NSApp.keyWindow?.windowController as? TerminalWindowController)
            ?? (NSApp.mainWindow?.windowController as? TerminalWindowController)
            ?? (NSApp.orderedWindows.first { $0.windowController is TerminalWindowController && $0.isVisible }?
                .windowController as? TerminalWindowController)
    }
    private var session: TerminalSession? { wc?.currentSession() }

    func menuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let m = NSMenu(title: "Ghost")
        m.autoenablesItems = false
        func add(_ title: String, _ sel: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command]) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
            m.addItem(i)
        }
        func arrow(_ k: Int) -> String { String(UnicodeScalar(UInt32(k))!) }

        add(T("Hito…", "Milestone…"), #selector(milestone), "m", [.control, .option])
        add(T("Copiar tabla de hitos", "Copy milestone table"), #selector(copyMilestones))
        add(T("Abrir carpeta de hitos", "Open milestones folder"), #selector(openMilestones))
        m.addItem(.separator())
        add(T("Buscar en todas las terminales…", "Search all terminals…"), #selector(search), "F", [.command, .shift])
        m.addItem(.separator())
        add(T("Bloques de comando…", "Command blocks…"), #selector(blocks), "B", [.command, .shift])
        add(T("Comando anterior", "Previous command"), #selector(prevBlock), arrow(NSUpArrowFunctionKey))
        add(T("Comando siguiente", "Next command"), #selector(nextBlock), arrow(NSDownArrowFunctionKey))
        add(T("Copiar salida del último comando", "Copy last command output"), #selector(copyLast), "C", [.command, .shift])
        m.addItem(.separator())
        add(T("Cambios de Claude…", "Claude's changes…"), #selector(changes), "D", [.command, .shift])
        add(T("Grabar / parar esta terminal", "Record / stop this terminal"), #selector(record), "R", [.command, .shift])
        m.addItem(.separator())
        let prod = NSMenuItem(title: T("Semáforo de producción", "Production guard"), action: #selector(toggleProd), keyEquivalent: "")
        prod.target = self
        prod.state = Prefs.prodGuard ? .on : .off
        m.addItem(prod)
        let voice = NSMenuItem(title: T("Voz cuando Claude pregunta", "Voice when Claude asks"), action: #selector(toggleVoice), keyEquivalent: "")
        voice.target = self
        voice.state = Prefs.voice ? .on : .off
        m.addItem(voice)
        item.submenu = m
        return item
    }

    @objc private func milestone() { Milestones.prompt(from: wc) }
    @objc private func copyMilestones() { Milestones.copyTable(from: wc) }
    @objc private func openMilestones() { Milestones.openFolder() }
    @objc private func search() { GlobalSearchWindow.shared.open() }
    @objc private func blocks() { if let s = session { BlocksWindow.show(for: s) } }
    @objc private func prevBlock() { session?.view.jumpBlock(-1) }
    @objc private func nextBlock() { session?.view.jumpBlock(1) }
    @objc private func copyLast() {
        guard let b = session?.lastFinishedBlock else { NSSound.beep(); return }
        CiclopeTerminalView.copyToPasteboard(b.outputText)
        wc?.ghostSays(T("salida de «\(Ghost.shorten(b.cmd, 30))» copiada", "output of “\(Ghost.shorten(b.cmd, 30))” copied"))
    }
    @objc private func changes() {
        guard let s = session else { return }
        if ClaudeTracker.shared.info(for: s) == nil {
            wc?.ghostSays(T("aquí no veo ningún Claude", "no Claude in this terminal"))
            return
        }
        ChangesWindow.show(for: s)
    }
    @objc private func record() { if let s = session { CastRecorder.toggle(s) } }
    @objc private func toggleProd(_ sender: NSMenuItem) {
        Prefs.prodGuard.toggle()
        sender.state = Prefs.prodGuard ? .on : .off
        ProdGuard.shared.evaluate((NSApp.delegate as? AppDelegate)?.allSessions ?? [])
    }
    @objc private func toggleVoice(_ sender: NSMenuItem) {
        Prefs.voice.toggle()
        sender.state = Prefs.voice ? .on : .off
    }
}

// MARK: - Voz

enum GhostVoice {
    private static let synth = AVSpeechSynthesizer()
    private static var lastSpoken: [String: Date] = [:]

    /// Segundos desde la última tecla o movimiento de ratón en todo el Mac.
    static var idleSeconds: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// Claude te pide permiso y llevas un rato sin tocar el Mac: dilo en voz alta.
    static func claudeAsking(_ s: TerminalSession, face: String) {
        guard Prefs.voice, idleSeconds >= Prefs.voiceIdleSeconds else { return }
        if let last = lastSpoken[s.id], Date().timeIntervalSince(last) < 120 { return }
        lastSpoken[s.id] = Date()
        let name = s.displayName
        let text = T("Buu. Claude te pide permiso en \(name)\(face.isEmpty ? "" : ", cara \(face)").",
                     "Boo. Claude needs your permission in \(name)\(face.isEmpty ? "" : ", face \(face)").")
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: L.isEN ? "en-GB" : "es-ES")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.02
        synth.speak(u)
    }
}
