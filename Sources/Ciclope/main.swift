import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controllers: [TerminalWindowController] = []
    private var themeMenu: NSMenu?
    private var deskGhostItem: NSMenuItem?

    private var autosaveTimer: Timer?
    /// Saliendo de la app: AppKit cierra las ventanas una a una y cada cierre
    /// guardaba y se quitaba de la lista, así que solo sobrevivía la última
    /// (con el cubo, solo la cara de delante). Se guarda una vez con todas.
    private var terminating = false
    private var cubeSavePending = false

    private var stateURL: URL {
        Support.file("restore.json")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Cube.shared.makeFace = { [weak self] frame in
            self!.openWindow(greet: true, frame: frame)
        }
        // hook de prueba del extractor: CICLOPE_TEST_SCAN=<fichero> imprime los
        // comandos que sacaría de ese volcado de pantalla y sale
        if let path = ProcessInfo.processInfo.environment["CICLOPE_TEST_SCAN"] {
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let cols = Int(ProcessInfo.processInfo.environment["CICLOPE_TEST_COLS"] ?? "") ?? 100
            for c in CommandScan.candidates(in: text, cols: cols) {
                print("[\(c.origin)]\(c.bang ? "!" : " ") \(c.cmd)")
            }
            fflush(stdout)
            exit(0)
        }
        if ProcessInfo.processInfo.environment["CICLOPE_TEST_EXTRAS"] != nil {
            MainActor.assumeIsolated { SelfTest.run() }
        }
        Theme.restore()
        buildMenu()
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            self?.saveState()
        }
        if ProcessInfo.processInfo.environment["CICLOPE_TEST_SETTINGS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.openSettings(nil)
            }
        }
        if Prefs.systemPulse { SystemPulse.shared.start() }
        // hook de prueba: CICLOPE_TEST_DESK=1 saca el fantasma de escritorio
        if Prefs.deskGhost || ProcessInfo.processInfo.environment["CICLOPE_TEST_DESK"] != nil {
            GhostDeskWindow.shared.show()
        }
        StatusSource.shared.start()
        // la bandeja: menciones y correos que rellenan tus comandos
        Inbox.shared.onNew = { [weak self] new in self?.inboxArrived(new) }
        Inbox.shared.start()
        // al quitar el HDMI, las ventanas que se quedan fuera vuelven solas
        MainActor.assumeIsolated { ScreenGuard.start() }
        // contexto de cada Claude y semáforo de producción
        ClaudeTracker.shared.onThreshold = { [weak self] s, ci, level in
            guard let wc = self?.controllers.first(where: { $0.allSessions.contains { $0 === s } }) else { return }
            let msg = T("contexto de \(s.displayName) al \(level) % (\(ci.contextLabel))",
                        "\(s.displayName) context at \(level)% (\(ci.contextLabel))")
            wc.ghostSays(msg)
            if !NSApp.isActive {
                GhostAlertCenter.shared.show(kind: .asking, title: T("Claude se llena", "Claude is filling up"),
                                             body: msg) { [weak wc] in wc?.reveal(s) }
            }
        }
        ClaudeTracker.shared.start { [weak self] in self?.allSessions ?? [] }
        ProdGuard.shared.start { [weak self] in self?.allSessions ?? [] }
        // un nombre nuevo de cara se guarda ya, no a los dos minutos
        NotificationCenter.default.addObserver(forName: Cube.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.terminating, !self.cubeSavePending else { return }
                self.cubeSavePending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.cubeSavePending = false
                    if !self.terminating { self.saveState() }
                }
            }
        }

        // la intro va PRIMERO; las ventanas nacen cuando empieza a fundirse
        IntroSplash.play { [weak self] in
            self?.bootWindows()
        }
    }

    /// Crea o restaura las ventanas de terminal (tras la intro).
    private func bootWindows() {
        // trazas de los hooks de prueba: print va con buffer si stdout no es
        // un tty, hay que hacer flush o se pierden al matar el proceso
        let testing = ProcessInfo.processInfo.environment["CICLOPE_TEST_ARCHIVE"] != nil
        let tlog: (String) -> Void = { if testing { print($0); fflush(stdout) } }
        tlog("TEST: bootWindows")
        let cubeEnv = ProcessInfo.processInfo.environment
        // CICLOPE_TEST_CUBE="r,r,l,o" gira el cubo (r/l) o abre la vista (o)
        // cada 2,5 s; CICLOPE_TEST_CUBE_DUMP=<dir> vuelca las fotos de las caras
        if let spec = cubeEnv["CICLOPE_TEST_CUBE"] {
            for (i, step) in spec.split(separator: ",").enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0 + Double(i) * 2.5) {
                    switch step {
                    case "r": Cube.shared.spin(by: 1)
                    case "l": Cube.shared.spin(by: -1)
                    case "u": Cube.shared.spinVertical(-1)
                    case "d": Cube.shared.spinVertical(1)
                    case "f": (NSApp.orderedWindows.first { $0 is GhostWindow && $0.isVisible })?.toggleFullScreen(nil)
                    case "q": NSApp.terminate(nil)
                    // "N2:Acme ABC-1" pone nombre a la cara 2
                    case let n where n.hasPrefix("N") && n.contains(":"):
                        let parts = n.dropFirst().split(separator: ":", maxSplits: 1)
                        if let slot = Int(parts[0]) { Cube.shared.rename(slot, to: String(parts.last ?? "")) }
                    case let d where d.hasPrefix("D"):
                        Cube.shared.debugDump(to: String(d.dropFirst()))
                    case let k where k.hasPrefix("K"):
                        // K<keycode>: tecla a la ventana con el foco (la vista del cubo)
                        if let code = UInt16(k.dropFirst()), let w = NSApp.keyWindow,
                           let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                     timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                                     characters: "", charactersIgnoringModifiers: "",
                                                     isARepeat: false, keyCode: code) {
                            w.firstResponder?.keyDown(with: ev)
                        }
                    default: Cube.shared.showOverview()
                    }
                    let vis = NSApp.windows.compactMap { $0 as? GhostWindow }.filter { $0.isVisible }
                        .map { "\(Int($0.frame.width))x\(Int($0.frame.height))\($0.isSimpleFull ? " full" : "")" }
                    print("CUBE \(step) → caras=\(Cube.shared.faceCount) delante=\(Cube.shared.current) visibles=\(vis)"); fflush(stdout)
                    if let dir = cubeEnv["CICLOPE_TEST_CUBE_DUMP"] { self.dumpCube(to: dir, tag: i) }
                }
            }
        }
        if restoreState() {
            tlog("TEST: restoreState devolvió true, no hay hooks")
            return
        }
        let wc = openWindow(greet: true)
        tlog("TEST: ventana abierta")
        // hook de prueba: CICLOPE_TEST_TYPE="comando" lo teclea al arrancar
        if let cmd = ProcessInfo.processInfo.environment["CICLOPE_TEST_TYPE"], !cmd.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                wc.currentSession()?.send(cmd + "\n")
            }
        }
        // hook de prueba: CICLOPE_TEST_SCREEN=1 saca la ventana de la pantalla
        // (como al quitar el HDMI), en ventana y a pantalla completa, y la rescata
        if ProcessInfo.processInfo.environment["CICLOPE_TEST_SCREEN"] != nil, let w = wc.window as? GhostWindow {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let hidden = wc.debugStrandDropHint()
                print("HINT visible al dejarlo tirado: \(!hidden())")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    print("HINT escondido 0,8 s despues: \(hidden())"); fflush(stdout)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                let main = NSScreen.main!
                w.setFrame(NSRect(x: main.frame.maxX + 2500, y: 200, width: 1000, height: 700), display: false)
                print("SCREEN normal antes \(w.frame)")
                ScreenGuard.rescueAll()
                print("SCREEN normal despues \(w.frame) visible=\(!ScreenGuard.isLost(w.frame))")
                w.setSimpleFull(true)
                w.setFrame(NSRect(x: main.frame.maxX + 2500, y: 0, width: 2560, height: 1440), display: false)
                print("SCREEN full antes \(w.frame)")
                ScreenGuard.rescueAll()
                print("SCREEN full despues \(w.frame) == pantalla \(w.frame == main.frame)")
                w.setSimpleFull(false)
                print("SCREEN salir de full \(w.frame) visible=\(!ScreenGuard.isLost(w.frame))")
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
        // hook de prueba: CICLOPE_TEST_TALK="frase" finge que se la dices al
        // fantasma a los 5 s; capturas en CICLOPE_TEST_TALK_SNAP-<fase>.png
        if let said = ProcessInfo.processInfo.environment["CICLOPE_TEST_TALK"], !said.isEmpty {
            let prefix = ProcessInfo.processInfo.environment["CICLOPE_TEST_TALK_SNAP"] ?? "/tmp/ghost-talk"
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { wc.debugTalk(said, snapPrefix: prefix) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if let s = wc.currentSession() {
                    print("TALK screen: \(s.view.getTerminal().getLine(row: s.view.getTerminal().buffer.y)?.translateToString(trimRight: true) ?? "?")")
                }
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
        // hook de prueba: CICLOPE_TEST_FILL="0.3,0.75,0.92,0.1" llena al fantasma
        // de contexto por pasos (con "prod," delante marca la terminal como
        // producción) y vuelca capturas en CICLOPE_TEST_FILL_SNAP-<paso>.png
        if let spec = ProcessInfo.processInfo.environment["CICLOPE_TEST_FILL"], !spec.isEmpty {
            let prefix = ProcessInfo.processInfo.environment["CICLOPE_TEST_FILL_SNAP"] ?? "/tmp/ghost-fill"
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { wc.debugFill(spec, snapPrefix: prefix) }
        }
        // hook de prueba: CICLOPE_TEST_INBOX=<png> abre la bandeja, finge un aviso
        // nuevo (bocadillo + tarjeta) y vuelca la ventana de la bandeja
        if let png = ProcessInfo.processInfo.environment["CICLOPE_TEST_INBOX"], !png.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                if let first = Inbox.shared.items.first { self?.inboxArrived([first]) }
                InboxWindow.shared.show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    for w in NSApp.windows where w.title == T("Bandeja de Ghost", "Ghost inbox") {
                        guard let v = w.contentView?.superview,
                              let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: png))
                        print("INBOX \(Inbox.shared.items.count) items → \(png)"); fflush(stdout)
                    }
                    NSApp.terminate(nil)
                }
            }
        }
        // hook de prueba: CICLOPE_TEST_SNAP=<png> vuelca la ventana a los 12 s
        if let png = ProcessInfo.processInfo.environment["CICLOPE_TEST_SNAP"], !png.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                guard let v = wc.window?.contentView?.superview,
                      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: png))
                print("SNAP \(png)"); fflush(stdout)
                // y los paneles nuevos, uno al lado del otro
                if let s = wc.currentSession() {
                    BlocksWindow.show(for: s)
                    GlobalSearchWindow.shared.open()
                    GlobalSearchWindow.shared.debugQuery("nope")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        for (i, w) in NSApp.windows.enumerated() where w is NSPanel && w.isVisible {
                            guard let v = w.contentView?.superview,
                                  let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                            v.cacheDisplay(in: v.bounds, to: rep)
                            let out = png.replacingOccurrences(of: ".png", with: "-panel\(i).png")
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                            print("SNAP \(out) \(w.title)"); fflush(stdout)
                        }
                    }
                }
            }
        }
        // hook de prueba: CICLOPE_TEST_SHARE="cmd" lo corre en un panel y a los
        // 8s pasa su salida a la terminal principal (pasar contexto a Claude)
        if let cmd = ProcessInfo.processInfo.environment["CICLOPE_TEST_SHARE"], !cmd.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let main = wc.currentSession() else { return }
                let pane = wc.addSidePane(.right)
                pane.session.sendWhenStarted(cmd + "\n")
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    wc.shareContext(from: pane.session, to: main)
                }
            }
        }
        // hook de prueba: CICLOPE_TEST_LINK="cmd" lo corre en un panel y a los
        // 5s lo encadena a la terminal principal (la cadena del fantasma)
        if let cmd = ProcessInfo.processInfo.environment["CICLOPE_TEST_LINK"], !cmd.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let main = wc.currentSession() else { return }
                let pane = wc.addSidePane(.right)
                pane.session.sendWhenStarted(cmd + "\n")
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    wc.testLink(target: main, source: pane.session)
                }
            }
        }
        // hook de prueba: CICLOPE_TEST_DUAL="cmd" lo corre en dos paneles y
        // les pone las dos cadenas del fantasma (izquierda y derecha)
        if let cmd = ProcessInfo.processInfo.environment["CICLOPE_TEST_DUAL"], !cmd.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let main = wc.currentSession() else { return }
                let left = wc.addSidePane(.right)
                let right = wc.addSidePane(.right)
                left.session.sendWhenStarted(cmd + "\n")
                right.session.sendWhenStarted("sleep 2; " + cmd + "\n")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    wc.testLink(target: main, source: left.session, slot: 0)
                    wc.testLink(target: main, source: right.session, slot: 1)
                }
            }
        }
        // hook de prueba: CICLOPE_TEST_CHAIN=i[:cadena] tira la cadena (1 = derecha
        // por defecto, 0 = izquierda) hasta la pestaña i; CICLOPE_TEST_CHAIN_HOLD=s
        // la deja colgando del cursor s segundos antes de soltar (para ver la pista)
        if let spec = ProcessInfo.processInfo.environment["CICLOPE_TEST_CHAIN"] {
            let parts = spec.split(separator: ":").compactMap { Int($0) }
            let hold = Double(ProcessInfo.processInfo.environment["CICLOPE_TEST_CHAIN_HOLD"] ?? "") ?? 0
            if let i = parts.first {
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    wc.testChainGesture(toTab: i, slot: parts.count > 1 ? parts[1] : 1, hold: hold)
                }
            }
        }
        // hook de prueba: CICLOPE_TEST_CHAINPROBE=left|top|right abre ese panel y
        // canta qué pasaría al soltar la cadena por toda la ventana
        if let dock = ProcessInfo.processInfo.environment["CICLOPE_TEST_CHAINPROBE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                wc.addSidePane(dock == "top" ? .top : dock == "right" ? .right : .left)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { wc.testChainProbe() }
            // y otra vez con el foco en la principal (la de abajo con panel arriba)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if let main = wc.allSessions.first { wc.reveal(main) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) { wc.testChainProbe() }
        }
        // hooks de pruebas: CICLOPE_TEST_TABS=N / CICLOPE_TEST_PANES=N al arrancar
        let env = ProcessInfo.processInfo.environment
        if let n = Int(env["CICLOPE_TEST_TABS"] ?? ""), n > 0 {
            for i in 0..<n {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + Double(i) * 0.6) {
                    wc.addTab()
                }
            }
        }
        if env["CICLOPE_TEST_RIGHT"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                wc.addSidePane(.right)
            }
        }
        // secuencia de humo de los paneles: crea, maximiza, iguala, mueve el
        // foco, redimensiona y cierra, cantando la geometría en cada paso
        if env["CICLOPE_TEST_PANEOPS"] != nil {
            let steps: [(String, () -> Void)] = [
                ("panel izq", { wc.addSidePane(.left) }),
                ("panel arriba", { wc.addSidePane(.top) }),
                ("panel dcha", { wc.addSidePane(.right) }),
                ("igualar", { wc.equalizePanes() }),
                ("zoom", { wc.toggleZoom() }),
                ("unzoom", { wc.toggleZoom() }),
                ("foco+1", { wc.focusPane(offset: 1) }),
                ("foco+1", { wc.focusPane(offset: 1) }),
                ("ancho+", { wc.resizeFocusedPane(dx: 60, dy: 0) }),
                ("alto+", { wc.resizeFocusedPane(dx: 0, dy: 60) }),
                ("paleta", { wc.showCommandPalette() }),
                ("cerrar panel enfocado", { wc.closeFocusedPaneOrWindow() }),
                ("cerrar panel enfocado", { wc.closeFocusedPaneOrWindow() }),
                ("cerrar panel enfocado", { wc.closeFocusedPaneOrWindow() }),
            ]
            for (i, step) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 + Double(i) * 0.7) {
                    step.1()
                    print("PANEOPS \(step.0) → \(wc.paneDebug)")
                    fflush(stdout)
                }
            }
        }
        if env["CICLOPE_TEST_PALETTE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                wc.showCommandPalette()
            }
        }
        if env["CICLOPE_TEST_BROWSER"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                wc.toggleBrowser()
            }
        }
        if let n = Int(env["CICLOPE_TEST_PANES"] ?? ""), n > 0 {
            for i in 0..<n {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + Double(i) * 0.6) {
                    wc.addSidePane(.left)
                }
            }
        }
        // hook de pruebas: archiva la pestaña 2 y luego restaura la entrada
        // más antigua (ida y vuelta completa snapshot → archivo → pestaña)
        if env["CICLOPE_TEST_ARCHIVE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                tlog("TEST_ARCHIVE: antes=\(SessionArchive.count) archivando pestaña 2")
                wc.archiveTab(1)
                tlog("TEST_ARCHIVE: después=\(SessionArchive.count)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) {
                tlog("TEST_ARCHIVE: restaurando \(SessionArchive.ids.first ?? "nada")")
                if let id = SessionArchive.ids.first { wc.restoreArchived(id) }
                tlog("TEST_ARCHIVE: quedan=\(SessionArchive.count)")
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !controllers.isEmpty { saveState() }
        terminating = true
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // si ya no queda ninguna ventana, el estado bueno se guardó al cerrarla
        if !controllers.isEmpty, !terminating { saveState() }
    }

    private func dumpCube(to dir: String, tag: Int) {
        for wc in controllers {
            guard let slot = Cube.shared.slot(of: wc), let w = wc.window,
                  let img = Cube.snapshot(wc, frame: w.frame) else { continue }
            let rep = NSBitmapImageRep(cgImage: img)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("step\(tag)-face\(slot)-\(w.isVisible ? "front" : "hidden").png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    // MARK: - Persistencia de sesiones

    /// Guarda el estado de todas las ventanas abiertas (pestañas, paneles,
    /// directorios, memoria de Ghost). El scrollback ya vive en los .log.
    func saveState() {
        guard !controllers.isEmpty else { return }
        if ProcessInfo.processInfo.environment["CICLOPE_TEST_CUBE"] != nil {
            print("SAVE ventanas=\(controllers.count) caras=\(controllers.map { Cube.shared.slot(of: $0) ?? -1 })"); fflush(stdout)
        }
        let dict: [String: Any] = ["cubeNames": Cube.shared.names, "windows": controllers.map { wc -> [String: Any] in
            var d = wc.stateSnapshot()
            if let slot = Cube.shared.slot(of: wc) {
                d["cubeSlot"] = slot
                d["cubeFront"] = wc.window?.isVisible == true
            }
            return d
        }]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return }
        try? data.write(to: stateURL)

        // limpiar logs huérfanos (los archivados no lo son: su scrollback
        // tiene que sobrevivir para poder restaurarlos)
        let alive = Set(controllers.flatMap { $0.sessionIDs } + SessionArchive.ids)
        let dir = TerminalSession.sessionsDir
        if let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for f in files where f.hasSuffix(".log") {
                let id = String(f.dropLast(4))
                if !alive.contains(id) {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
                }
            }
        }
    }

    /// Reconstruye las ventanas de la última sesión. Devuelve false si no había nada.
    private func restoreState() -> Bool {
        guard let data = try? Data(contentsOf: stateURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let windows = dict["windows"] as? [[String: Any]], !windows.isEmpty else { return false }
        Cube.shared.restoreNames(dict["cubeNames"] as? [String])

        for (wi, w) in windows.enumerated() {
            let tabDicts = (w["tabs"] as? [[String: Any]]) ?? []
            let sessions = tabDicts.compactMap { TerminalSession.restoreInfo(from: $0) }
                .map { TerminalSession(fontSize: 13, restore: $0) }
            guard let first = sessions.first else { continue }

            let wc = openWindow(greet: wi == 0, adopting: first)
            for s in sessions.dropFirst() { wc.addTab(session: s) }

            for p in (w["panes"] as? [[String: Any]]) ?? [] {
                guard let info = TerminalSession.restoreInfo(from: p) else { continue }
                let dock: TerminalWindowController.Dock = {
                    switch p["dock"] as? String {
                    case "top": return .top
                    case "right": return .right
                    default: return .left
                    }
                }()
                wc.addSidePane(dock, session: TerminalSession(fontSize: 13, restore: info))
            }

            if let active = w["activeIndex"] as? Int { wc.selectTab(active) }
            if let frameStr = w["frame"] as? String, let window = wc.window {
                window.setFrame(NSRectFromString(frameStr), display: true)
            }
            if w["fullscreen"] as? Bool == true { (wc.window as? GhostWindow)?.setSimpleFull(true) }
            // los tamaños de los paneles se aplican al final: attach() coloca
            // los divisores en su reparto por defecto con un async, así que hay
            // que llegar después para no pelearse con él
            if let layout = w["layout"] as? [String: [Double]] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { wc.applyLayout(layout) }
            }
            // las caras del cubo que no miraban al frente vuelven escondidas
            if let slot = w["cubeSlot"] as? Int {
                let front = w["cubeFront"] as? Bool ?? true
                Cube.shared.assign(wc, to: slot, front: front)
                if !front { wc.window?.orderOut(nil) }
            }
        }
        // arrancar con menos pantallas que la última vez: nada fuera de la vista
        MainActor.assumeIsolated { ScreenGuard.rescueAll() }
        return !controllers.isEmpty
    }

    @discardableResult
    func openWindow(greet: Bool, adopting session: TerminalSession? = nil,
                    at screenPoint: NSPoint? = nil, frame: NSRect? = nil) -> TerminalWindowController {
        let wc = TerminalWindowController(greet: greet, adopting: session)
        wc.onClose = { [weak self] closed in
            guard self?.terminating == false else { return }
            // guardar ANTES de quitarla: así cerrar la última ventana también persiste
            self?.saveState()
            self?.controllers.removeAll { $0 === closed }
            Cube.shared.remove(closed)
        }
        controllers.append(wc)
        if let frame { wc.window?.setFrame(frame, display: false) }
        if let screenPoint, let w = wc.window {
            w.setFrameOrigin(NSPoint(x: screenPoint.x - w.frame.width / 2,
                                     y: screenPoint.y - w.frame.height + 30))
        }
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        return wc
    }

    /// Todas las sesiones vivas de todas las ventanas.
    var allSessions: [TerminalSession] {
        controllers.flatMap { $0.allSessions }
    }

    /// Foto de lo que están haciendo tus Claudes ahora mismo.
    struct ClaudeSummary {
        var working = 0
        var waiting = 0
        var asking = 0
        var total: Int { working + waiting + asking }
    }

    func claudeSummary() -> ClaudeSummary {
        var out = ClaudeSummary()
        for s in allSessions where s.isClaude {
            switch s.activity {
            case .working, .background: out.working += 1
            case .attention: out.waiting += 1
            case .asking: out.asking += 1
            case .idle: break
            }
        }
        return out
    }

    /// ⌘⇧A: salta a la terminal que te está esperando. Primero las que
    /// preguntan (te bloquean), luego las que han terminado el turno.
    @objc func gotoWaiting(_ sender: Any?) {
        let sessions = controllers.flatMap { wc in wc.allSessions.map { (wc, $0) } }
        let target = sessions.first { $0.1.activity == .asking }
            ?? sessions.first { $0.1.activity == .attention }
        guard let target else {
            NSSound.beep()
            keyController?.ghostSays(L.t("goto.none"))
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        target.0.reveal(target.1)
    }

    /// Ha llegado algo a la bandeja: el fantasma te lo canta y, si no estás
    /// en Ghost, sale el aviso flotante. Click = la ventana con ese aviso.
    private func inboxArrived(_ new: [InboxItem]) {
        guard let first = new.first else { return }
        let msg: String
        if new.count == 1 {
            let who = first.from.map { " · \($0)" } ?? ""
            let what = first.why ?? first.title ?? ""
            msg = first.kind == "mention"
                ? T("eh, te están mencionando en \(first.sourceLabel)\(who): \(what)",
                    "hey, you're being mentioned on \(first.sourceLabel)\(who): \(what)")
                : T("eh, te ha llegado algo en \(first.sourceLabel)\(who): \(what)",
                    "hey, something new on \(first.sourceLabel)\(who): \(what)")
        } else {
            let bySource = Dictionary(grouping: new, by: \.sourceLabel)
                .map { "\($0.value.count) \($0.key)" }.sorted().joined(separator: ", ")
            msg = T("eh, tienes \(new.count) cosas nuevas: \(bySource) (⌘⇧I)",
                    "hey, \(new.count) new things: \(bySource) (⌘⇧I)")
        }
        keyController?.ghostSays(msg)
        keyController?.ghostFace(.asking, for: 5)
        if !NSApp.isActive || !InboxWindow.shared.isVisible {
            GhostAlertCenter.shared.show(kind: .asking, title: T("Ghost, de chivato", "Ghost, snitching"),
                                         body: msg) {
                InboxWindow.shared.show(select: first.id)
            }
        }
    }

    @objc func toggleInbox(_ sender: Any?) { InboxWindow.shared.toggle() }

    private var keyController: TerminalWindowController? {
        controllers.first { $0.window?.isKeyWindow == true }
            ?? controllers.last { $0.window?.isVisible == true } ?? controllers.last
    }

    // MARK: - Acciones de menú

    @objc func newTab(_ sender: Any?) {
        if let kc = keyController { kc.addTab() }
        else { openWindow(greet: false) }
    }
    @objc func newSplit(_ sender: Any?) {
        if let kc = keyController { kc.addSidePane(.left) }
        else { openWindow(greet: false) }
    }
    @objc func newWindow(_ sender: Any?) { openWindow(greet: false) }
    @objc func toggleBrowser(_ sender: Any?) { keyController?.toggleBrowser() }
    @objc func closePane(_ sender: Any?) { keyController?.closeFocusedPaneOrWindow() }
    @objc func archiveTab(_ sender: Any?) { keyController?.archiveActiveTab() }
    @objc func nextTab(_ sender: Any?) { keyController?.nextTab() }
    @objc func prevTab(_ sender: Any?) { keyController?.prevTab() }
    @objc func cubeRight(_ sender: Any?) { Cube.shared.spin(by: 1) }
    @objc func cubeLeft(_ sender: Any?) { Cube.shared.spin(by: -1) }
    @objc func cubeOverview(_ sender: Any?) { Cube.shared.showOverview() }
    @objc func cubeUp(_ sender: Any?) { Cube.shared.spinVertical(-1) }
    @objc func cubeDown(_ sender: Any?) { Cube.shared.spinVertical(1) }
    @objc func cubeName(_ sender: Any?) { keyController?.renameFace(sender) }
    @objc func cubeTicket(_ sender: Any?) { keyController?.openFaceTicket(sender) }
    @objc func gotoTab(_ sender: Any?) {
        if let n = (sender as? NSMenuItem)?.tag { keyController?.selectTabNumber(n) }
    }
    @objc func grabCommand(_ sender: Any?) { keyController?.showCommandPalette() }
    @objc func zoomPane(_ sender: Any?) { keyController?.toggleZoom() }
    @objc func equalizePanes(_ sender: Any?) { keyController?.equalizePanes() }
    @objc func nextPane(_ sender: Any?) { keyController?.focusPane(offset: 1) }
    @objc func prevPane(_ sender: Any?) { keyController?.focusPane(offset: -1) }
    @objc func paneWider(_ sender: Any?) { keyController?.resizeFocusedPane(dx: 40, dy: 0) }
    @objc func paneNarrower(_ sender: Any?) { keyController?.resizeFocusedPane(dx: -40, dy: 0) }
    @objc func paneTaller(_ sender: Any?) { keyController?.resizeFocusedPane(dx: 0, dy: 40) }
    @objc func paneShorter(_ sender: Any?) { keyController?.resizeFocusedPane(dx: 0, dy: -40) }
    @objc func biggerFont(_ sender: Any?) { keyController?.adjustFont(delta: 1) }
    @objc func smallerFont(_ sender: Any?) { keyController?.adjustFont(delta: -1) }
    /// Fantasma de escritorio: panel flotante fuera de la ventana (⌘⇧G).
    @objc func toggleDeskGhost(_ sender: Any?) {
        GhostDeskWindow.shared.toggle()
        deskGhostItem?.state = GhostDeskWindow.shared.isVisible ? .on : .off
    }

    @objc func clearStash(_ sender: Any?) {
        GhostStash.clear()
    }

    @objc func toggleCyclops(_ sender: Any?) { keyController?.toggleCyclops() }

    @objc func changeTheme(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        applyThemeNamed(item.title)
    }

    // MARK: - Menú

    @objc func openSettings(_ sender: Any?) {
        SettingsWindowController.shared.show()
    }

    func applyThemeNamed(_ name: String) {
        Theme.select(name)
        controllers.forEach { $0.applyTheme() }
        themeMenu?.items.forEach { $0.state = ($0.title == Theme.current.name) ? .on : .off }
    }

    func applyFontSizeEverywhere() {
        controllers.forEach { $0.applyFontSize(Prefs.fontSize) }
    }

    func buildMenu() {
        let main = NSMenu()

        // App
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L.t("menu.about"),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L.t("menu.settings"), action: #selector(openSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L.t("menu.hide"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L.t("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // Shell
        let shellItem = NSMenuItem(); main.addItem(shellItem)
        let shellMenu = NSMenu(title: L.t("menu.shell"))
        shellMenu.addItem(withTitle: L.t("menu.newTab"), action: #selector(newTab(_:)), keyEquivalent: "t")
        shellMenu.addItem(withTitle: L.t("menu.split"), action: #selector(newSplit(_:)), keyEquivalent: "d")
        shellMenu.addItem(withTitle: L.t("menu.browser"), action: #selector(toggleBrowser(_:)), keyEquivalent: "b")
        shellMenu.addItem(withTitle: L.t("menu.newWindow"), action: #selector(newWindow(_:)), keyEquivalent: "n")
        shellMenu.addItem(.separator())
        // "A" mayúscula = ⇧⌘A implícito
        shellMenu.addItem(withTitle: L.t("menu.archiveTab"), action: #selector(archiveTab(_:)), keyEquivalent: "A")
        shellMenu.addItem(withTitle: L.t("menu.close"), action: #selector(closePane(_:)), keyEquivalent: "w")
        shellItem.submenu = shellMenu

        // Edición
        let editItem = NSMenuItem(); main.addItem(editItem)
        let editMenu = NSMenu(title: L.t("menu.edit"))
        editMenu.addItem(withTitle: L.t("menu.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L.t("menu.paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        // ⌘⇧V: pegar recompuesto en una línea (comandos que las TUIs parten)
        editMenu.addItem(withTitle: L.t("menu.pasteJoined"),
                         action: #selector(CiclopeTerminalView.pasteJoined(_:)), keyEquivalent: "V")
        editMenu.addItem(withTitle: L.t("menu.selectAll"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        // ⌘⇧K: caza los comandos que se ven en pantalla (sin seleccionar a mano)
        let grab = NSMenuItem(title: L.t("menu.grabCommand"), action: #selector(grabCommand(_:)), keyEquivalent: "K")
        grab.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(grab)
        editItem.submenu = editMenu

        // Vista
        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let viewMenu = NSMenu(title: L.t("menu.view"))
        viewMenu.addItem(withTitle: L.t("menu.fontBigger"), action: #selector(biggerFont(_:)), keyEquivalent: "+")
        viewMenu.addItem(withTitle: L.t("menu.fontSmaller"), action: #selector(smallerFont(_:)), keyEquivalent: "-")
        viewMenu.addItem(.separator())
        let themeItem = NSMenuItem(title: L.t("menu.theme"), action: nil, keyEquivalent: "")
        let themes = NSMenu(title: L.t("menu.theme"))
        for palette in Theme.all {
            let item = NSMenuItem(title: palette.name, action: #selector(changeTheme(_:)), keyEquivalent: "")
            item.state = (palette.name == Theme.current.name) ? .on : .off
            themes.addItem(item)
        }
        themeItem.submenu = themes
        themeMenu = themes
        viewMenu.addItem(themeItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: L.t("menu.toggleGhost"), action: #selector(toggleCyclops(_:)), keyEquivalent: "e")
        let desk = viewMenu.addItem(withTitle: L.t("menu.deskGhost"),
                                    action: #selector(toggleDeskGhost(_:)), keyEquivalent: "G")
        desk.keyEquivalentModifierMask = [.command, .shift]
        desk.state = GhostDeskWindow.shared.isVisible ? .on : .off
        deskGhostItem = desk
        viewMenu.addItem(withTitle: L.t("menu.stashClear"),
                         action: #selector(clearStash(_:)), keyEquivalent: "")
        viewMenu.addItem(.separator())
        let inbox = viewMenu.addItem(withTitle: T("Bandeja (menciones y correo)", "Inbox (mentions and email)"),
                                     action: #selector(toggleInbox(_:)), keyEquivalent: "I")
        inbox.keyEquivalentModifierMask = [.command, .shift]
        let goto = viewMenu.addItem(withTitle: L.t("menu.gotoWaiting"),
                                    action: #selector(gotoWaiting(_:)), keyEquivalent: "A")
        goto.keyEquivalentModifierMask = [.command, .shift]
        viewItem.submenu = viewMenu

        main.addItem(Extras.shared.menuItem())

        // Paneles
        let paneItem = NSMenuItem(); main.addItem(paneItem)
        let paneMenu = NSMenu(title: L.t("menu.panes"))
        func arrow(_ key: Int) -> String { String(UnicodeScalar(UInt32(key))!) }
        func paneEntry(_ key: String, _ sel: Selector, _ equiv: String, _ mods: NSEvent.ModifierFlags) {
            let item = NSMenuItem(title: L.t(key), action: sel, keyEquivalent: equiv)
            item.keyEquivalentModifierMask = mods
            paneMenu.addItem(item)
        }
        paneEntry("pane.zoom", #selector(zoomPane(_:)), "\r", [.command, .shift])
        paneEntry("pane.equalize", #selector(equalizePanes(_:)), "=", [.command, .option])
        paneMenu.addItem(.separator())
        paneEntry("pane.nextPane", #selector(nextPane(_:)), arrow(NSRightArrowFunctionKey), [.command, .option])
        paneEntry("pane.prevPane", #selector(prevPane(_:)), arrow(NSLeftArrowFunctionKey), [.command, .option])
        paneMenu.addItem(.separator())
        paneEntry("pane.wider", #selector(paneWider(_:)), arrow(NSRightArrowFunctionKey), [.command, .control])
        paneEntry("pane.narrower", #selector(paneNarrower(_:)), arrow(NSLeftArrowFunctionKey), [.command, .control])
        paneEntry("pane.taller", #selector(paneTaller(_:)), arrow(NSDownArrowFunctionKey), [.command, .control])
        paneEntry("pane.shorter", #selector(paneShorter(_:)), arrow(NSUpArrowFunctionKey), [.command, .control])
        paneItem.submenu = paneMenu

        // Ventana
        let winItem = NSMenuItem(); main.addItem(winItem)
        let winMenu = NSMenu(title: L.t("menu.window"))
        winMenu.addItem(withTitle: L.t("menu.minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(.separator())
        let next = NSMenuItem(title: L.t("menu.nextTab"), action: #selector(nextTab(_:)), keyEquivalent: "]")
        next.keyEquivalentModifierMask = [.command, .shift]
        winMenu.addItem(next)
        let prev = NSMenuItem(title: L.t("menu.prevTab"), action: #selector(prevTab(_:)), keyEquivalent: "[")
        prev.keyEquivalentModifierMask = [.command, .shift]
        winMenu.addItem(prev)
        for n in 1...9 {
            let item = NSMenuItem(title: "\(L.t("menu.tab")) \(n)", action: #selector(gotoTab(_:)), keyEquivalent: "\(n)")
            item.tag = n
            winMenu.addItem(item)
        }
        winMenu.addItem(.separator())
        for (key, sel, k) in [("menu.cubeRight", #selector(cubeRight(_:)), NSRightArrowFunctionKey),
                              ("menu.cubeLeft", #selector(cubeLeft(_:)), NSLeftArrowFunctionKey),
                              ("menu.cubeUp", #selector(cubeUp(_:)), NSUpArrowFunctionKey),
                              ("menu.cubeDown", #selector(cubeDown(_:)), NSDownArrowFunctionKey),
                              ("menu.cubeOverview", #selector(cubeOverview(_:)), 0)] {
            let item = NSMenuItem(title: L.t(key), action: sel, keyEquivalent: k == 0 ? "c" : arrow(k))
            item.keyEquivalentModifierMask = [.control, .option]
            winMenu.addItem(item)
        }
        for (key, sel, k) in [("menu.cubeName", #selector(cubeName(_:)), "n"),
                              ("menu.cubeTicket", #selector(cubeTicket(_:)), "l")] {
            let item = NSMenuItem(title: L.t(key), action: sel, keyEquivalent: k)
            item.keyEquivalentModifierMask = [.control, .option]
            winMenu.addItem(item)
        }
        NSApp.windowsMenu = winMenu
        winItem.submenu = winMenu

        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.activate(ignoringOtherApps: true)
app.run()
