import Foundation

// Preferencias persistentes de la app (UserDefaults) + idioma.
enum Prefs {
    static let changed = Notification.Name("GhostPrefsChanged")
    private static var d: UserDefaults { .standard }

    /// "es" o "en"
    static var language: String {
        get { d.string(forKey: "ghost.lang") ?? "es" }
        set { d.set(newValue, forKey: "ghost.lang"); NotificationCenter.default.post(name: changed, object: nil) }
    }

    static var fontSize: CGFloat {
        get { d.object(forKey: "ghost.fontSize") as? CGFloat ?? 13 }
        set { d.set(newValue, forKey: "ghost.fontSize") }
    }

    static var showBanner: Bool {
        get { d.object(forKey: "ghost.banner") as? Bool ?? true }
        set { d.set(newValue, forKey: "ghost.banner") }
    }

    /// Ghost refleja en su cara el estado de la terminal activa (idea 1)
    static var ghostMirrors: Bool {
        get { d.object(forKey: "ghost.mirrors") as? Bool ?? true }
        set { d.set(newValue, forKey: "ghost.mirrors") }
    }

    /// Avisos flotantes fuera de la ventana (comando largo terminado, permiso
    /// pendiente, algo vigilado que se cae)
    static var desktopAlerts: Bool {
        get { d.object(forKey: "ghost.alerts") as? Bool ?? true }
        set { d.set(newValue, forKey: "ghost.alerts") }
    }

    /// Segundos que debe durar un comando para que su final merezca un aviso
    static var alertAfterSeconds: Double {
        get { d.object(forKey: "ghost.alertAfter") as? Double ?? 20 }
        set { d.set(newValue, forKey: "ghost.alertAfter") }
    }

    /// El aura del fantasma sigue el pulso de la máquina (CPU, RAM, batería)
    static var systemPulse: Bool {
        get { d.object(forKey: "ghost.pulse") as? Bool ?? true }
        set { d.set(newValue, forKey: "ghost.pulse") }
    }

    /// Fantasma de escritorio: panel flotante fuera de la ventana del terminal
    static var deskGhost: Bool {
        get { d.object(forKey: "ghost.desk") as? Bool ?? false }
        set { d.set(newValue, forKey: "ghost.desk") }
    }

    /// Comando externo que dice cómo está el mundo (una línea:
    /// "ok|warn|alert  mensaje"). Vacío = el fantasma de escritorio solo
    /// enseña el pulso de la máquina.
    static var statusCommand: String {
        get {
            if let env = ProcessInfo.processInfo.environment["GHOST_STATUS_CMD"], !env.isEmpty { return env }
            return d.string(forKey: "ghost.statusCmd") ?? ""
        }
        set { d.set(newValue, forKey: "ghost.statusCmd") }
    }

    /// Modelo PEQUEÑO de LM Studio para el ayudante (describir comandos,
    /// resumir terminales). Vacío = sin ayudante, solo reglas. Uno grande o
    /// "thinking" no sirve: tarda decenas de segundos en contestar.
    static var llmModel: String {
        get {
            if let env = ProcessInfo.processInfo.environment["GHOST_LLM_MODEL"] { return env }
            return d.string(forKey: "ghost.llmModel") ?? "qwen/qwen3-4b-2507"
        }
        set { d.set(newValue, forKey: "ghost.llmModel") }
    }

    /// Modelo para los resúmenes de las cadenas: más grande que el de siempre
    /// porque el 4B se inventaba cosas. Si no está descargado, se usa llmModel.
    static var linkModel: String {
        get {
            if let env = ProcessInfo.processInfo.environment["GHOST_LINK_MODEL"] { return env }
            return d.string(forKey: "ghost.linkModel") ?? "qwen/qwen3.5-9b"
        }
        set { d.set(newValue, forKey: "ghost.linkModel") }
    }

    /// Cada cuánto se pregunta al comando de estado (segundos)
    static var statusInterval: Double {
        get { d.object(forKey: "ghost.statusEvery") as? Double ?? 60 }
        set { d.set(newValue, forKey: "ghost.statusEvery") }
    }

    /// Intro cinematográfica al arrancar la app
    static var showIntro: Bool {
        get { d.object(forKey: "ghost.intro") as? Bool ?? true }
        set { d.set(newValue, forKey: "ghost.intro") }
    }

    /// Multiplicador de velocidad de scroll (rueda, barra y palanca).
    /// 1 = velocidad nativa; por debajo, más lento y más controlable.
    /// El Magic Mouse manda deltas precisos con inercia igual que un trackpad,
    /// así que sin esto un roce en su superficie vuela páginas enteras.
    static var scrollSpeed: Double {
        get { d.object(forKey: "ghost.scrollSpeed") as? Double ?? 0.6 }
        set { d.set(newValue, forKey: "ghost.scrollSpeed") }
    }

    /// Opciones que se ofrecen en Ajustes, de más lento a más rápido.
    static let scrollSpeedOptions: [(key: String, value: Double)] = [
        ("settings.scroll.verySlow", 0.35),
        ("settings.scroll.slow", 0.6),
        ("settings.scroll.normal", 1.0),
        ("settings.scroll.fast", 1.6),
    ]

}

extension Prefs {
    private static var ud: UserDefaults { .standard }

    /// Ventana de contexto de Claude para la barrita de las pestañas, en
    /// tokens. 0 = automático (200k Haiku, 1M el resto).
    static var contextWindow: Int {
        get { ud.integer(forKey: "ghost.contextWindow") }
        set { ud.set(newValue, forKey: "ghost.contextWindow") }
    }

    /// Semáforo de producción: borde rojo en las terminales que apuntan a prod.
    static var prodGuard: Bool {
        get { ud.object(forKey: "ghost.prodGuard") as? Bool ?? true }
        set { ud.set(newValue, forKey: "ghost.prodGuard") }
    }

    /// Más señales de producción además de la palabra prod/production: trozos
    /// de texto separados por comas (ids de cuenta, nombres de host...). Se
    /// pone con `defaults write com.juan.ghost ghost.prodPatterns "a,b"`; en
    /// el código no va nada de nadie porque el repo es público.
    static var prodPatterns: [String] {
        (ud.string(forKey: "ghost.prodPatterns") ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Ghost habla cuando Claude te pide permiso y llevas un rato sin tocar el Mac.
    static var voice: Bool {
        get { ud.object(forKey: "ghost.voice") as? Bool ?? true }
        set { ud.set(newValue, forKey: "ghost.voice") }
    }

    /// Segundos sin teclado ni ratón para que Ghost hable.
    static var voiceIdleSeconds: Double {
        get { ud.object(forKey: "ghost.voiceIdle") as? Double ?? 45 }
        set { ud.set(newValue, forKey: "ghost.voiceIdle") }
    }
}

/// Texto según idioma, para lo nuevo (más cómodo que dos tablas de claves).
func T(_ es: String, _ en: String) -> String { L.isEN ? en : es }

// Textos de la interfaz en español e inglés. La UI se construye por código,
// así que localizamos con una tabla propia y reconstruimos al cambiar idioma.
enum L {
    static func t(_ key: String) -> String {
        (Prefs.language == "en" ? en[key] : es[key]) ?? es[key] ?? key
    }
    static var isEN: Bool { Prefs.language == "en" }

    private static let es: [String: String] = [
        "menu.about": "Acerca de Ghost",
        "menu.settings": "Ajustes…",
        "menu.hide": "Ocultar Ghost",
        "menu.quit": "Salir de Ghost",
        "menu.shell": "Shell",
        "menu.newTab": "Nueva pestaña",
        "menu.split": "Dividir terminal (izquierda)",
        "menu.browser": "Navegador (dividir a la derecha)",
        "menu.newWindow": "Nueva ventana",
        "menu.close": "Cerrar",
        "menu.archiveTab": "Archivar pestaña",
        "archive.title": "archivo",
        "archive.tip": "arrastra pestañas aquí para archivarlas · click despliega",
        "archive.cell.tip": "click: restaurar · ✕: borrar del archivo para siempre",
        "menu.edit": "Edición",
        "menu.copy": "Copiar",
        "menu.paste": "Pegar",
        "menu.pasteJoined": "Pegar como una línea",
        "menu.selectAll": "Seleccionar todo",
        "menu.view": "Vista",
        "menu.fontBigger": "Aumentar fuente",
        "menu.fontSmaller": "Reducir fuente",
        "menu.theme": "Tema",
        "menu.toggleGhost": "Mostrar/ocultar Ghost",
        "menu.deskGhost": "Fantasma de escritorio",
        "menu.stashClear": "Vaciar el cajón de Ghost",
        "settings.ghostMirrors": "Ghost refleja el estado de la terminal",
        "settings.alerts": "Avisos flotantes cuando no estás en la app",
        "settings.pulse": "Ghost lleva el pulso de la máquina (CPU, RAM, batería)",
        "settings.statusCmd": "Comando de estado",
        "settings.statusCmdHint": "una línea: ok | warn | alert  mensaje",
        "alert.done": "Ya está",
        "alert.failed": "Se ha caído",
        "alert.asking": "Te está preguntando algo",
        "alert.claudeAsking": "Claude te está pidiendo permiso",
        "alert.claudeDone": "Claude ha terminado",
        "menu.gotoWaiting": "Ir a la terminal que te espera",
        "goto.none": "ninguna terminal te espera",
        "desk.claudeWorking": "%d currando",
        "desk.claudeWaiting": "%d te espera",
        "desk.claudeAsking": "%d te pregunta",
        "desk.claudeIdle": "sin Claude corriendo",
        "watch.claudeOn": "de guardia sobre Claude en %@",
        "alert.watchOk": "Lo que vigilaba ha terminado",
        "alert.watchFailed": "Lo que vigilaba se ha caído",
        "alert.estate": "Aviso del estado",
        "watch.on": "de guardia sobre %@",
        "watch.off": "levanto la guardia",
        "watch.nothing": "aquí no corre nada que vigilar",
        "watch.ok": "%@ ha terminado bien",
        "watch.failed": "%@ se ha caído (exit %d)",
        "stash.title": "El cajón",
        "stash.clear": "Vaciar el cajón",
        "stash.cleared": "cajón vacío",
        "stash.empty": "el cajón está vacío, suéltame cosas encima",
        "stash.tookN": "%d cosas al cajón",
        "status.ok": "todo tranquilo",
        "status.warn": "algo que mirar",
        "status.alert": "hay fuego",
        "status.noAnswer": "sin respuesta del comando de estado",
        "pulse.cpu": "CPU al %d%%",
        "pulse.ram": "memoria al %d%%",
        "pulse.battery": "batería al %d%%",
        "menu.grabCommand": "Coger comando de la pantalla…",
        "palette.filter": "filtra los comandos que se ven…",
        "palette.hint": "⏎ pegar en el prompt · ⌘⏎ pegar y ejecutar · ⌥⏎ pegar con ! delante · ⌘C copiar · esc cerrar",
        "palette.empty": "no veo ningún comando en pantalla",
        "palette.history": "historial",
        "menu.panes": "Paneles",
        "pane.zoom": "Maximizar panel",
        "pane.unzoom": "Restaurar panel",
        "pane.close": "Cerrar panel",
        "pane.equalize": "Igualar tamaños",
        "pane.nextPane": "Panel siguiente",
        "pane.prevPane": "Panel anterior",
        "pane.wider": "Ensanchar panel",
        "pane.narrower": "Estrechar panel",
        "pane.taller": "Agrandar panel",
        "pane.shorter": "Encoger panel",
        "pane.moveLeft": "Mover a la izquierda",
        "pane.moveTop": "Mover arriba",
        "pane.moveRight": "Mover a la derecha",
        "pane.toTab": "Convertir en pestaña",
        "pane.toWindow": "Sacar a ventana propia",
        "pane.main": "principal",
        "menu.window": "Ventana",
        "menu.minimize": "Minimizar",
        "menu.nextTab": "Pestaña siguiente",
        "menu.cubeRight": "Girar el cubo a la derecha",
        "menu.cubeLeft": "Girar el cubo a la izquierda",
        "menu.cubeOverview": "Ver el cubo",
        "menu.cubeUp": "Girar el cubo hacia arriba",
        "menu.cubeDown": "Girar el cubo hacia abajo",
        "menu.cubeName": "Nombrar esta cara…",
        "menu.cubeTicket": "Abrir el ticket de esta cara",
        "menu.prevTab": "Pestaña anterior",
        "menu.tab": "Pestaña",
        "settings.title": "Ajustes",
        "settings.language": "Idioma",
        "settings.theme": "Tema",
        "settings.fontSize": "Tamaño de fuente",
        "settings.scrollSpeed": "Velocidad de scroll",
        "settings.scroll.verySlow": "Muy lento",
        "settings.scroll.slow": "Lento",
        "settings.scroll.normal": "Normal",
        "settings.scroll.fast": "Rápido",
        "settings.banner": "Banner de bienvenida en terminales nuevas",
        "settings.intro": "Intro al arrancar",
        "banner.tagline": "terminal a medida · v1.2 · ⌘T pestañas · ⌘D split · ⌘E fantasma · ⌘K comandos",
        "banner.license": "licencia: uso personal, sin garantías. si algo peta, Ghost dirá buu.",
        "ctx.copyCmd": "Copiar como comando (una línea)",
        "offer.run": "▶ Sí, ejecutar",
        "offer.pane": "En panel",
        "offer.ghost1": "Buu. Claude te ha dejado un comando. ¿Lo lanzo?",
        "offer.ghostMany": "Buu. Claude te ha dejado %d comandos, cada uno a su aire. Dime cuáles lanzo:",
        "offer.ghostOrdered": "Buu. Claude te ha dejado %d comandos y van EN ORDEN: empieza por el 1.",
        "offer.in": "(en «%@»)",
        "offer.danger": "⚠ peligroso",
        "offer.caution": "cambia cosas",
        "offer.tty": "🔑 te pedirá teclear algo: mejor en panel",
        "offer.refined": "afinado por el ayudante local",
        "ctx.share": "Pasar a Claude lo de otra terminal",
        "ctx.shareNone": "(no hay otras terminales)",
        "share.working": "Leyendo «%@» para pasárselo a Claude…",
        "share.done": "Listo: lo de «%@» está en el prompt. Revisa y dale a Enter.",
        "share.raw": "Sin ayudante: te pego las últimas líneas de «%@» tal cual.",
        "share.header": "Contexto de otra terminal («%@», %@):",
        "share.howLLM": "resumido por el ayudante local",
        "share.howRaw": "últimas líneas",
        "link.fileHeader": "Resumen vivo de la terminal «%@» (Ghost, %@). Úsalo si la pregunta tiene que ver con ella:",
        "link.fullPointer": "Texto completo sin resumir (%d líneas): %@. Léelo con Read/grep sólo si el resumen no basta o te lo piden.",
        "link.on": "Encadenado: «%@» → «%@». Pregúntale a Claude aquí lo que quieras de allí; le paso lo nuevo en cada pregunta.",
        "link.onNoClaude": "Encadenado «%@» → «%@». Ojo: aquí no hay un Claude escuchando todavía.",
        "link.off": "Cadena con «%@» suelta.",
        "link.miss": "Suéltala sobre una pestaña o un panel, no al vacío.",
        "link.cut": "Soltar la cadena con «%@»",
        "link.resync": "Volver a leer la otra terminal ahora",
        "link.left": "izquierda",
        "link.right": "derecha",
        "link.cutAll": "Soltar las dos cadenas",
        "link.offAll": "Cadenas sueltas. Vuelvo a ser un fantasma libre.",
        "link.dup": "«%@» ya va por la otra cadena.",
        "link.loop": "He soltado la cadena inversa: «%@» ya no recibe lo de aquí. Con las dos puestas os leeríais el uno al otro.",
        "link.hint": "Soltar: «%@» → «%@»",
        "link.hintCut": "Soltar aquí = desencadenar",
        "link.hintNone": "Aquí no engancha: busca una pestaña o un panel",
        "link.hintBack": "Soltar aquí = vuelve a colgar",
        "link.hintSelf": "Es la terminal en la que escribes: suéltala en otra",
        "tab.color": "Color de la pestaña",
        "tab.rename": "Renombrar…",
        "color.red": "Rojo", "color.orange": "Naranja", "color.yellow": "Amarillo",
        "color.green": "Verde", "color.cyan": "Turquesa", "color.blue": "Azul",
        "color.purple": "Morado", "color.pink": "Rosa", "color.none": "Sin color",
        "offer.summary": "Resumido",
        "offer.summaryTip": "Lo lanza en un panel y a Claude solo le llega el resumen de la salida (ahorra tokens con salidas largas).",
        "sum.started": "Lanzado en un panel. Cuando acabe, le resumo la salida a Claude.",
        "sum.header": "Salida de `%@` (exit %d, %@):",
        "sum.done": "Resumen en el prompt de Claude: ~%d tokens de salida → ~%d. Revisa y dale a Enter.",
        "sum.doneRaw": "Sin ayudante: pego las últimas líneas (~%d → ~%d tokens). Revisa y dale a Enter.",
        "offer.first": "primero",
        "offer.after": "después del %d",
        "offer.closeAll": "Cerrar todos",
        "offer.noTip": "No ejecutar este",
        "offer.runTip": "Lo teclea con ! en Claude, en una línea. Claude ve la salida.",
        "offer.paneTip": "Lo lanza en un panel nuevo con terminal de verdad: para lo que pide contraseña o login.",
        "ctx.clear": "Limpiar pantalla",
        "ctx.finder": "Abrir carpeta en Finder",
        "restored": "── sesión restaurada ──",
        "copied": "copiado ✓",
        "thinking": "a ver, dame un segundo...",
    ]

    private static let en: [String: String] = [
        "menu.about": "About Ghost",
        "menu.settings": "Settings…",
        "menu.hide": "Hide Ghost",
        "menu.quit": "Quit Ghost",
        "menu.shell": "Shell",
        "menu.newTab": "New Tab",
        "menu.split": "Split Terminal (left)",
        "menu.browser": "Browser (split right)",
        "menu.newWindow": "New Window",
        "menu.close": "Close",
        "menu.archiveTab": "Archive Tab",
        "archive.title": "archive",
        "archive.tip": "drag tabs here to archive them · click to expand",
        "archive.cell.tip": "click: restore · ✕: delete from archive forever",
        "menu.edit": "Edit",
        "menu.copy": "Copy",
        "menu.paste": "Paste",
        "menu.pasteJoined": "Paste as one line",
        "menu.selectAll": "Select All",
        "menu.view": "View",
        "menu.fontBigger": "Increase Font Size",
        "menu.fontSmaller": "Decrease Font Size",
        "menu.theme": "Theme",
        "menu.toggleGhost": "Show/Hide Ghost",
        "menu.deskGhost": "Desktop ghost",
        "menu.stashClear": "Empty Ghost's stash",
        "settings.ghostMirrors": "Ghost mirrors the terminal state",
        "settings.alerts": "Floating alerts when you are away from the app",
        "settings.pulse": "Ghost carries the machine pulse (CPU, RAM, battery)",
        "settings.statusCmd": "Status command",
        "settings.statusCmdHint": "one line: ok | warn | alert  message",
        "alert.done": "All done",
        "alert.failed": "It crashed",
        "alert.asking": "It is asking you something",
        "alert.claudeAsking": "Claude is asking for permission",
        "alert.claudeDone": "Claude is done",
        "menu.gotoWaiting": "Go to the terminal waiting for you",
        "goto.none": "no terminal is waiting for you",
        "desk.claudeWorking": "%d working",
        "desk.claudeWaiting": "%d waiting",
        "desk.claudeAsking": "%d asking",
        "desk.claudeIdle": "no Claude running",
        "watch.claudeOn": "on watch over Claude in %@",
        "alert.watchOk": "What I was watching finished",
        "alert.watchFailed": "What I was watching crashed",
        "alert.estate": "Status alert",
        "watch.on": "on watch over %@",
        "watch.off": "standing down",
        "watch.nothing": "nothing running here to watch",
        "watch.ok": "%@ finished fine",
        "watch.failed": "%@ crashed (exit %d)",
        "stash.title": "The stash",
        "stash.clear": "Empty the stash",
        "stash.cleared": "stash empty",
        "stash.empty": "the stash is empty, drop things on me",
        "stash.tookN": "%d things stashed",
        "status.ok": "all quiet",
        "status.warn": "something to look at",
        "status.alert": "there is a fire",
        "status.noAnswer": "no answer from the status command",
        "pulse.cpu": "CPU at %d%%",
        "pulse.ram": "memory at %d%%",
        "pulse.battery": "battery at %d%%",
        "menu.grabCommand": "Grab Command from Screen…",
        "palette.filter": "filter the commands on screen…",
        "palette.hint": "⏎ paste at the prompt · ⌘⏎ paste and run · ⌥⏎ paste with a leading ! · ⌘C copy · esc close",
        "palette.empty": "no commands in sight",
        "palette.history": "history",
        "menu.panes": "Panes",
        "pane.zoom": "Maximize Pane",
        "pane.unzoom": "Restore Pane",
        "pane.close": "Close Pane",
        "pane.equalize": "Equalize Sizes",
        "pane.nextPane": "Next Pane",
        "pane.prevPane": "Previous Pane",
        "pane.wider": "Widen Pane",
        "pane.narrower": "Narrow Pane",
        "pane.taller": "Grow Pane",
        "pane.shorter": "Shrink Pane",
        "pane.moveLeft": "Move Left",
        "pane.moveTop": "Move Top",
        "pane.moveRight": "Move Right",
        "pane.toTab": "Turn into Tab",
        "pane.toWindow": "Pop Out to Window",
        "pane.main": "main",
        "menu.window": "Window",
        "menu.minimize": "Minimize",
        "menu.nextTab": "Next Tab",
        "menu.cubeRight": "Spin Cube Right",
        "menu.cubeLeft": "Spin Cube Left",
        "menu.cubeOverview": "Show the Cube",
        "menu.cubeUp": "Spin Cube Up",
        "menu.cubeDown": "Spin Cube Down",
        "menu.cubeName": "Name This Face…",
        "menu.cubeTicket": "Open This Face's Ticket",
        "menu.prevTab": "Previous Tab",
        "menu.tab": "Tab",
        "settings.title": "Settings",
        "settings.language": "Language",
        "settings.theme": "Theme",
        "settings.fontSize": "Font size",
        "settings.scrollSpeed": "Scroll speed",
        "settings.scroll.verySlow": "Very slow",
        "settings.scroll.slow": "Slow",
        "settings.scroll.normal": "Normal",
        "settings.scroll.fast": "Fast",
        "settings.banner": "Welcome banner on new terminals",
        "settings.intro": "Startup intro",
        "banner.tagline": "custom terminal · v1.2 · ⌘T tabs · ⌘D split · ⌘E ghost · ⌘K commands",
        "banner.license": "license: personal use, no warranty. if something breaks, Ghost will just say boo.",
        "ctx.copyCmd": "Copy as command (one line)",
        "offer.run": "▶ Yes, run it",
        "offer.pane": "In a pane",
        "offer.ghost1": "Boo. Claude left you a command. Shall I run it?",
        "offer.ghostMany": "Boo. Claude left you %d commands, each on its own. Pick which ones:",
        "offer.ghostOrdered": "Boo. Claude left you %d commands and they go IN ORDER: start with #1.",
        "offer.in": "(in “%@”)",
        "offer.danger": "⚠ dangerous",
        "offer.caution": "changes things",
        "offer.tty": "🔑 will ask you to type something: better in a pane",
        "offer.refined": "refined by the local helper",
        "ctx.share": "Send another terminal's output to Claude",
        "ctx.shareNone": "(no other terminals)",
        "share.working": "Reading “%@” to hand it to Claude…",
        "share.done": "Done: “%@” is in the prompt. Review it and press Enter.",
        "share.raw": "No helper: pasting the last lines of “%@” as they are.",
        "share.header": "Context from another terminal (“%@”, %@):",
        "share.howLLM": "summarised by the local helper",
        "share.howRaw": "last lines",
        "link.fileHeader": "Live briefing of terminal “%@” (Ghost, %@). Use it if the question relates to it:",
        "link.fullPointer": "Full unsummarised text (%d lines): %@. Read/grep it only if the briefing is not enough or you are asked to.",
        "link.on": "Chained: “%@” → “%@”. Ask Claude here anything about it; I pass along what's new with each question.",
        "link.onNoClaude": "Chained “%@” → “%@”. Heads up: no Claude listening here yet.",
        "link.off": "Chain to “%@” released.",
        "link.miss": "Drop it on a tab or a pane, not into the void.",
        "link.cut": "Release the chain to “%@”",
        "link.resync": "Re-read the other terminal now",
        "link.left": "left",
        "link.right": "right",
        "link.cutAll": "Release both chains",
        "link.offAll": "Chains released. Free ghost again.",
        "link.dup": "“%@” is already on the other chain.",
        "link.loop": "Dropped the reverse chain: “%@” no longer gets this one. With both, each would read the other reading it.",
        "link.hint": "Drop: “%@” → “%@”",
        "link.hintCut": "Drop here = unchain",
        "link.hintNone": "Nothing to hook here: aim for a tab or a pane",
        "link.hintBack": "Drop here = hang it back",
        "link.hintSelf": "That's the terminal you type in: drop it on another",
        "tab.color": "Tab colour",
        "tab.rename": "Rename…",
        "color.red": "Red", "color.orange": "Orange", "color.yellow": "Yellow",
        "color.green": "Green", "color.cyan": "Teal", "color.blue": "Blue",
        "color.purple": "Purple", "color.pink": "Pink", "color.none": "No colour",
        "offer.summary": "Summarised",
        "offer.summaryTip": "Runs it in a pane and Claude only gets a summary of the output (saves tokens on long output).",
        "sum.started": "Running in a pane. When it ends I'll summarise the output for Claude.",
        "sum.header": "Output of `%@` (exit %d, %@):",
        "sum.done": "Summary in Claude's prompt: ~%d output tokens → ~%d. Review and press Enter.",
        "sum.doneRaw": "No helper: pasting the last lines (~%d → ~%d tokens). Review and press Enter.",
        "offer.first": "first",
        "offer.after": "after #%d",
        "offer.closeAll": "Dismiss all",
        "offer.noTip": "Don't run this one",
        "offer.runTip": "Types it with ! into Claude, as one line. Claude sees the output.",
        "offer.paneTip": "Runs it in a new pane with a real terminal: for anything asking for a password or login.",
        "ctx.clear": "Clear screen",
        "ctx.finder": "Reveal folder in Finder",
        "restored": "── session restored ──",
        "copied": "copied ✓",
        "thinking": "let me think for a sec...",
    ]
}
