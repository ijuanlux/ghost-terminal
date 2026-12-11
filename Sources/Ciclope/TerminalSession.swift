import AppKit
import SwiftTerm

// Una sesión de terminal autocontenida: vista SwiftTerm + shell zsh + integración
// de eventos + buffer de output. Guarda su propia memoria (historial, cwd) para
// poder restaurarse tal cual al reabrir la app.
// Datos para resucitar una sesión cerrada: cwd, historial y log de output.
struct SessionRestoreInfo {
    let id: String
    let cwd: String?
    let history: [(cmd: String, exit: Int)]
    let customName: String?
    var running: String? = nil
    var color: UInt32? = nil
}

final class TerminalSession: NSObject, LocalProcessTerminalViewDelegate {
    let view: CiclopeTerminalView
    let id: String
    let logURL: URL
    private var logHandle: FileHandle?
    private let shell = ShellIntegration()
    private var outputBuffer = Data()
    private var lastCmd: String?

    static var sessionsDir: URL {
        Support.subdir("sessions")
    }

    var onTitleChange: ((String) -> Void)?
    /// Cambio de LED (anterior, nuevo): lo usa la ventana para los avisos.
    var onActivityChanged: ((ActivityState, ActivityState) -> Void)?
    /// Un comando de verdad ha terminado (comando, exit code).
    var onCommandFinished: ((String, Int) -> Void)?
    var onExited: ((TerminalSession) -> Void)?
    var onActivity: (() -> Void)?
    private(set) var title = "zsh"

    /// Nombre puesto por el usuario (doble click en la pestaña); si no, el cwd.
    var customName: String?
    /// Color de la pestaña elegido con el botón derecho (hex RGB).
    var tabColor: UInt32?
    private(set) var lastCommand: String?

    // Memoria de la sesión (historial de comandos con su código de salida)
    var history: [(cmd: String, exit: Int)] = []
    /// Comando en ejecución ahora mismo (exec recibido sin done todavía).
    private(set) var runningCommand: String?
    /// Estado para el LED de actividad (pestañas + esquina del terminal).
    private(set) var activity: ActivityState = .idle
    private var execStartedAt = Date.distantPast
    private var lastOutputAt = Date.distantPast
    private var quietTimer: Timer?
    /// Cuánto lleva corriendo el comando actual (0 si no hay ninguno).
    var runDuration: TimeInterval {
        runningCommand == nil ? 0 : Date().timeIntervalSince(execStartedAt)
    }
    /// Lo que duró el último comando terminado (para decidir si merece aviso).
    private(set) var lastRunDuration: TimeInterval = 0
    /// Desde cuándo lleva pintando sin parar (para las TUIs, que nunca
    /// "terminan": lo que interesa es cuánto ha durado el turno, no la sesión).
    private var workingSince: Date?
    /// Duración del último tramo de trabajo de una TUI.
    var workingRunLength: TimeInterval {
        guard let workingSince else { return 0 }
        return Date().timeIntervalSince(workingSince)
    }
    private var burstStart = Date.distantPast
    private var burstBytes = 0
    /// Procesos que colgaban del shell cuando la TUI se quedó quieta: los que
    /// aparezcan a partir de ahí son trabajo nuevo (azul).
    private var idleDescendants: Set<Int32> = []
    private var subprocessTimer: Timer?
    private var lastSubprocessSeen = Date.distantPast
    /// Comando reanudable pendiente (claude --continue) tras una restauración.
    private(set) var pendingResume: String?
    private var resumeScheduled = false
    private static var resumeStagger = 0
    var commandCount = 0
    private(set) var currentDirectory: String?
    /// `! comandos` que la barra de ejecutar ya ofreció (no se repiten).
    var offeredCommands = Set<String>()

    /// Bloques de comando (estilo Warp): cada comando con su salida, código,
    /// duración y la fila de su prompt en el scrollback.
    private(set) var blocks: [CommandBlock] = []
    /// Fila del prompt actual, a la espera del próximo comando.
    private var pendingMark: (row: Int, text: String)?
    /// Variables del shell que mira el semáforo (AWS_PROFILE, KUBECONFIG...).
    private(set) var shellEnv: [String: String] = [:]
    /// Mirones del output crudo (grabación de la sesión).
    var onOutputTap: ((ArraySlice<UInt8>) -> Void)?
    var onEnvChanged: (() -> Void)?
    var shellPid: Int32? { view.process?.shellPid }

    var displayName: String {
        if let customName, !customName.isEmpty { return customName }
        let last = (title as NSString).lastPathComponent
        return last.isEmpty ? title : last
    }

    var subtitle: String {
        if let lastCommand, !lastCommand.isEmpty { return "❯ " + lastCommand }
        return title
    }

    /// Escribe texto en el shell como si lo tecleara el usuario.
    func send(_ text: String) {
        view.send(txt: text)
    }

    // MARK: - LED de actividad

    // La detección es por output, no por proceso: un comando normal avisa por
    // onDone, pero claude/htop "nunca terminan". Mientras el programa escupe
    // output está trabajando (ámbar parpadeando); si con un comando vivo lleva
    // >2s callado es que terminó o espera respuesta (verde) — eso cubre tanto
    // el "claude ha acabado" como sus prompts de permisos.

    /// Output nuevo con un comando en marcha: mantiene vivo el "trabajando".
    /// Desde verde/idle solo se vuelve a trabajar con un chorro sostenido
    /// (>2KB en 1.5s): los repintados menudos de una TUI parada (cursor
    /// parpadeando, relojes) no cuentan como trabajo.
    private func noteOutput(_ bytes: Int) {
        guard runningCommand != nil else { return }
        lastOutputAt = Date()
        if activity == .working { return }
        if Date().timeIntervalSince(burstStart) > 1.5 {
            burstStart = Date()
            burstBytes = 0
        }
        burstBytes += bytes
        if burstBytes > 2048 { setActivity(.working) }
    }

    private func setActivity(_ new: ActivityState) {
        guard new != activity else { return }
        let old = activity
        activity = new
        view.activityDot.set(new)
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
            print("ACT \(id.prefix(4)) \(old) -> \(new)")
            fflush(stdout)
        }
        onActivity?()   // la ventana refresca la sidebar
        onActivityChanged?(old, new)
        if new == .working {
            lastOutputAt = Date()
            if old != .working { workingSince = Date() }
            startQuietTimer()
            stopSubprocessWatch()
        } else {
            quietTimer?.invalidate()
            quietTimer = nil
            // en verde/violeta con un programa vivo se vigila lo que corre por
            // debajo; el azul ya está vigilado (no se re-arma ni se pierde la
            // foto de los procesos que había al empezar el silencio)
            if new != .idle, runningCommand != nil { startSubprocessWatch() }
            if new == .idle { stopSubprocessWatch() }
        }
    }

    // MARK: - Procesos por debajo (azul)

    // El verde dice "te espera", pero claude parado con una herramienta suya
    // ejecutando algo largo (un build, un terraform, un script) también está
    // callado: pinta poco y el LED se ponía verde igual. Si mientras está
    // quieto le cuelgan procesos que no estaban al empezar el silencio, es que
    // hay trabajo de fondo y el LED se pone azul.

    private func startSubprocessWatch() {
        guard subprocessTimer == nil, let pid = view.process?.shellPid, pid > 0 else { return }
        idleDescendants = Self.descendants(of: pid)
        lastSubprocessSeen = .distantPast
        subprocessTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.pollSubprocesses()
        }
    }

    private func stopSubprocessWatch() {
        subprocessTimer?.invalidate()
        subprocessTimer = nil
        idleDescendants = []
    }

    private func pollSubprocesses() {
        guard runningCommand != nil, let pid = view.process?.shellPid, pid > 0 else {
            stopSubprocessWatch()
            return
        }
        if !Self.descendants(of: pid).subtracting(idleDescendants).isEmpty {
            lastSubprocessSeen = Date()
        }
        // margen de 1,5s: las herramientas encadenan procesos cortísimos (git,
        // grep) y sin él el LED se pondría a parpadear entre azul y verde
        let busy = Date().timeIntervalSince(lastSubprocessSeen) < 1.5
        // Orden de mando: la pregunta gana, porque es lo único que se destraba
        // contigo. Si no hay pregunta pero sí procesos nuevos, azul. Si no hay
        // ni una cosa ni otra, verde de "ha terminado". Una pregunta vieja no
        // se queda pegada: en cuanto la TUI repinta, el final del buffer es la
        // pantalla de ahora y deja de coincidir.
        if looksLikeQuestion {
            if activity != .asking { setActivity(.asking) }
        } else if busy {
            if activity != .background { setActivity(.background) }
        } else if activity != .attention {
            setActivity(.attention)
        }
    }

    /// Árbol de procesos del sistema (ppid -> hijos), cacheado 0,8s para que
    /// todas las sesiones que vigilan compartan la misma foto.
    private static var procCache: (at: Date, table: [Int32: [Int32]])?

    private static func childrenTable() -> [Int32: [Int32]] {
        if let c = procCache, Date().timeIntervalSince(c.at) < 0.8 { return c.table }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var buf = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = buf.count * stride
        guard sysctl(&mib, 4, &buf, &size, nil, 0) == 0 else { return [:] }
        var table: [Int32: [Int32]] = [:]
        for i in 0 ..< (size / stride) {
            table[buf[i].kp_eproc.e_ppid, default: []].append(buf[i].kp_proc.p_pid)
        }
        procCache = (Date(), table)
        return table
    }

    /// Todo lo que cuelga de un pid, a cualquier profundidad.
    /// Descendientes por niveles (hijos, luego nietos...): para encontrar el
    /// proceso más cercano al shell que cumple algo.
    static func descendantsBreadthFirst(of pid: Int32) -> [Int32] {
        let table = childrenTable()
        var out: [Int32] = []
        var seen: Set<Int32> = [pid]
        var level = table[pid] ?? []
        while !level.isEmpty {
            var next: [Int32] = []
            for p in level where seen.insert(p).inserted {
                out.append(p)
                next.append(contentsOf: table[p] ?? [])
            }
            level = next
        }
        return out
    }

    private static func descendants(of pid: Int32) -> Set<Int32> {
        let table = childrenTable()
        var seen: Set<Int32> = []
        var queue = table[pid] ?? []
        while let p = queue.popLast() {
            if seen.insert(p).inserted { queue.append(contentsOf: table[p] ?? []) }
        }
        return seen
    }

    /// Vigila el silencio mientras trabaja: >2s sin pintar con el comando aún
    /// vivo = TUI esperándote → verde. (Si el comando murió, onDone ya decidió.)
    /// Solo aplica a programas interactivos (mouse reporting o pantalla
    /// alternativa, o sea claude/htop/vim): un comando normal que calla un rato
    /// (sleep, un build pensando) NO ha terminado, sigue en ámbar hasta su done.
    private func startQuietTimer() {
        quietTimer?.invalidate()
        quietTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.activity == .working else { return }
            if self.runningCommand != nil, self.looksInteractive,
               Date().timeIntervalSince(self.lastOutputAt) > 2.0 {
                self.setActivity(self.looksLikeQuestion ? .asking : .attention)
            }
        }
    }

    /// ¿Lo que corre aquí es Claude Code? Se mira el comando en marcha sin las
    /// variables de entorno de delante (FOO=1 claude --continue sigue siendo
    /// claude) y aguanta claude, claude-code y rutas absolutas al binario.
    var isClaude: Bool {
        guard let cmd = runningCommand?.trimmingCharacters(in: .whitespaces), !cmd.isEmpty else { return false }
        for word in cmd.split(separator: " ") {
            let w = String(word)
            if w.contains("=") { continue }          // VAR=valor delante del comando
            let name = (w as NSString).lastPathComponent
            return name == "claude" || name.hasPrefix("claude-") || name == "claude.js"
        }
        return false
    }

    /// Nombre corto de lo que corre, para los avisos.
    var runningLabel: String {
        isClaude ? "Claude" : (runningCommand.map { String($0.prefix(40)) } ?? displayName)
    }

    // MARK: - ¿Te está preguntando algo?

    // Verde y violeta son dos cosas distintas: "ha terminado, míralo cuando
    // puedas" y "está parado esperando que le contestes tú". Lo segundo se
    // reconoce por lo que hay pintado en la última pantalla: los prompts de
    // permiso de claude, los [y/N] de siempre y los "press enter to continue".
    // Afinados a lo que pinta Claude Code cuando para y espera: la caja de
    // permiso ("Do you want to proceed?" con su lista numerada), la de confianza
    // al abrir una carpeta nueva y el "don't ask again". Detrás van los prompts
    // clásicos de shell, que también te bloquean la terminal.
    static let questionMarks: [String] = [
        "do you want to", "do you trust the files", "would you like to",
        "1. yes", "❯ 1.", "> 1.", "and don't ask again", "no, and tell claude",
        "[y/n]", "(y/n)", "y/n?", "press enter to continue",
        "press any key to continue", "overwrite?", "are you sure",
        "passphrase for", "password:", "enter passphrase",
    ]

    // Lo que Claude pinta MIENTRAS trabaja: si esto está en pantalla no te está
    // preguntando nada, por mucho que arriba quede una caja de permiso vieja.
    static let busyMarks: [String] = [
        "esc to interrupt", "esc para interrumpir", "ctrl+t to show todos",
    ]

    private var questionCheckedAt = Date.distantPast
    private var questionCache = false

    /// Una pregunta vive SIEMPRE al final de lo pintado, así que solo se miran
    /// las últimas líneas. Esto importa con Claude Code: no usa pantalla
    /// alternativa, va imprimiendo hacia abajo, y el buffer sigue lleno de sus
    /// líneas de trabajo anteriores. Mirando 3KB de golpe, un "esc to
    /// interrupt" de hace veinte líneas tapaba la caja de permiso de abajo.
    ///
    /// Se comprueba como mucho una vez por segundo: esto corre en timers y
    /// limpiar ANSI en el hilo principal a cada tic sale caro.
    private var looksLikeQuestion: Bool {
        if Date().timeIntervalSince(questionCheckedAt) < 0.9 { return questionCache }
        questionCheckedAt = Date()
        questionCache = Self.isQuestion(Self.lastLines(of: outputBuffer))
        return questionCache
    }

    /// Últimas líneas con contenido de lo pintado, sin ANSI y en minúsculas.
    static func lastLines(of buffer: Data, count: Int = 14) -> [String] {
        let raw = String(decoding: buffer.suffix(4000), as: UTF8.self)
        guard !raw.isEmpty else { return [] }
        let clean = raw
            .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "\n")
            .lowercased()
        let lines = clean.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        return Array(lines.suffix(count))
    }

    /// ¿Las últimas líneas son una pregunta esperando respuesta?
    static func isQuestion(_ lines: [String]) -> Bool {
        guard !lines.isEmpty else { return false }
        // el spinner de Claude ("esc to interrupt") va SIEMPRE en las últimas
        // líneas mientras curra: si está ahí abajo, está trabajando, no
        // preguntando, por mucha caja de permiso que quede más arriba
        if lines.suffix(3).contains(where: { l in busyMarks.contains { l.contains($0) } }) {
            return false
        }
        return lines.contains { l in questionMarks.contains { l.contains($0) } }
    }

    /// Pinta de programa interactivo: claude mantiene el mouse reporting
    /// encendido incluso parado (por eso existe el anti-jiggler), y vim/htop
    /// viven en la pantalla alternativa.
    private var looksInteractive: Bool {
        let t = view.getTerminal()
        if t.isCurrentBufferAlternate { return true }
        if case .off = t.mouseMode { return false }
        return true
    }

    /// El usuario ha tecleado en esta terminal: el verde ya está visto. El azul
    /// no se apaga al teclear, que es un hecho (hay algo corriendo), no un aviso.
    func userTyped() {
        if activity == .attention { setActivity(.idle) }
    }

    /// Cierra el shell de verdad: zsh interactivo ignora SIGTERM, hay que colgarle (SIGHUP).
    func terminate() {
        onExited = nil
        quietTimer?.invalidate()
        quietTimer = nil
        stopSubprocessWatch()
        if let pid = view.process?.shellPid, pid > 0 {
            kill(pid, SIGHUP)
        }
        view.terminate()
    }

    // Banner de bienvenida (solo ventanas nuevas, no restauraciones ni splits).
    // Blanco puro (97m) sobre el tema que sea, estilo Ghost.
    private static var banner: String {
        let w = "\u{1B}[97m"   // blanco brillante
        let d = "\u{1B}[2m"    // atenuado
        let r = "\u{1B}[0m"    // reset
        let art = [
            #"   ▄██████▄     ▄████▄  ██  ██  ▄████▄  ▄████▄ ██████"#,
            #"  ██  ██████   ██       ██  ██ ██    ██ ██        ██"#,
            #"  ██████████   ██  ▄▄▄  ██████ ██    ██ ▀████▄    ██"#,
            #"  ██████████   ██   ██  ██  ██ ██    ██     ██    ██"#,
            #"  ▀▀█▀▀█▀▀█▀    ▀███▀   ██  ██  ▀████▀  ▀████▀    ██"#,
        ]
        var lines = [""]
        lines += art.map { w + $0 + r }
        lines += [
            "",
            "  \(d)" + L.t("banner.tagline") + r,
            "  \(d)" + L.t("banner.license") + r,
            "",
            "",
        ]
        return lines.joined(separator: "\r\n")
    }

    init(fontSize: CGFloat, restore: SessionRestoreInfo? = nil, banner: Bool = false) {
        view = CiclopeTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        id = restore?.id ?? UUID().uuidString
        logURL = Self.sessionsDir.appendingPathComponent("\(id).log")
        super.init()

        view.processDelegate = self
        view.session = self
        // el hook de Claude Code (ghost-link.sh) busca con esto el contexto
        // encadenado a esta terminal
        shell.extraEnv = ["GHOST_SESSION_ID": id, "GHOST_LINK_DIR": GhostLink.dir.path]
        view.font = Theme.font(size: fontSize)
        view.nativeBackgroundColor = Theme.bg
        view.nativeForegroundColor = Theme.fg
        view.caretColor = Theme.accent
        view.installColors(Theme.ansi)
        view.getTerminal().setCursorStyle(.blinkBlock)
        view.changeScrollback(10000)

        // restaurar sesión anterior: historial + scrollback con colores.
        // El replay NO se hace aquí de golpe: 256KB de ANSI síncronos por sesión
        // clavaban la CPU y congelaban la app al arrancar. Se trocea más abajo.
        var replayData: [UInt8]? = nil
        if let restore {
            history = restore.history
            commandCount = history.count
            customName = restore.customName
            tabColor = restore.color
            currentDirectory = restore.cwd
            if let data = try? Data(contentsOf: logURL), !data.isEmpty {
                replayData = [UInt8](data.suffix(98_304))
            }
        } else {
            try? FileManager.default.removeItem(at: logURL)
            if banner { view.feed(text: Self.banner) }
        }
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        logHandle = try? FileHandle(forWritingTo: logURL)
        _ = try? logHandle?.seekToEnd()

        view.onOutput = { [weak self] slice in
            guard let self else { return }
            self.noteOutput(slice.count)
            self.onOutputTap?(slice)
            self.captureBlockOutput(slice)
            self.outputBuffer.append(contentsOf: slice)
            if self.outputBuffer.count > 16384 {
                self.outputBuffer.removeFirst(self.outputBuffer.count - 16384)
            }
            self.logHandle?.write(Data(slice))
        }
        shell.onExec = { [weak self] cmd in
            guard let self else { return }
            self.lastCmd = cmd
            self.runningCommand = cmd
            self.lastCommand = String(cmd.prefix(60))
            self.execStartedAt = Date()
            self.lastOutputAt = Date()
            // el LED solo se enciende si el comando dura: los rápidos (ls, cd)
            // parpadearían en cada tecleo y serían puro ruido
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.runningCommand != nil else { return }
                self.setActivity(.working)
            }
            self.outputBuffer.removeAll(keepingCapacity: true)
            self.openBlock(cmd)
            self.onActivity?()
        }
        shell.onDone = { [weak self] exit, cwd in
            guard let self, let cmd = self.lastCmd else { return }
            self.runningCommand = nil
            self.lastRunDuration = Date().timeIntervalSince(self.execStartedAt)
            // verde solo si el comando dio para irse a otra cosa; los cortos
            // mueren en silencio
            self.setActivity(Date().timeIntervalSince(self.execStartedAt) > 3 ? .attention : .idle)
            if let cwd { self.currentDirectory = cwd }
            self.closeBlock(exit: exit)
            self.history.append((cmd, exit))
            if self.history.count > 40 { self.history.removeFirst() }
            self.commandCount += 1
            self.onCommandFinished?(cmd, exit)
        }
        shell.onEnv = { [weak self] env in
            guard let self, env != self.shellEnv else { return }
            self.shellEnv = env
            self.onEnvChanged?()
        }

        let fallback = FileManager.default.currentDirectoryPath
        var startDir = restore?.cwd ?? (fallback == "/" ? NSHomeDirectory() : fallback)
        if !FileManager.default.fileExists(atPath: startDir) { startDir = NSHomeDirectory() }
        pendingStartDir = startDir
        pendingReplay = replayData

        // Si la sesión murió con un programa reanudable en marcha (claude...),
        // se apunta como pendiente: NO se lanza aquí. Lanzar N claudes a la vez
        // al restaurar reventaba la CPU; se reanuda solo al hacerse visible.
        pendingResume = restore?.running.flatMap { Self.resumeCommand(for: $0) }

        // El replay y el shell se activan cuando la vista tiene su TAMAÑO REAL:
        // reproducir con el ancho inicial (400px) partía mal las líneas del
        // scrollback restaurado (se veía roto, sobre todo en splits).
        view.onReady = { [weak self] in self?.activate() }
        // fallback por si nunca llega layout (pestaña de fondo): activar igual
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.activate()
        }
    }

    private var pendingReplay: [UInt8]?
    private var pendingStartDir = ""
    private var activated = false
    private var pendingInput: String?
    private var shellStarted = false

    /// Teclea en el shell en cuanto exista (una sesión recién creada arranca
    /// zsh cuando la vista ya tiene su ancho, no al instante).
    func sendWhenStarted(_ text: String) {
        if shellStarted { send(text) } else { pendingInput = (pendingInput ?? "") + text }
    }

    /// Reproduce el scrollback (ya con el ancho real) y arranca el shell. Una vez.
    private func activate() {
        guard !activated else { return }
        activated = true
        view.onReady = nil

        let startShell: () -> Void = { [weak self] in
            guard let self else { return }
            self.view.startProcess(executable: "/bin/zsh", args: [],
                                   environment: self.shell.environment, execName: "-zsh",
                                   currentDirectory: self.pendingStartDir)
            self.shellStarted = true
            // fila del primer prompt, para el primer bloque
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.markPrompt() }
            // el PTY guarda lo tecleado hasta que zsh lo lee: basta con que exista
            if let input = self.pendingInput {
                self.pendingInput = nil
                self.send(input)
            }
        }
        if let replayData = pendingReplay {
            pendingReplay = nil
            replayLog(replayData) { [weak self] in
                guard let self else { return }
                let sanitize = "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l\u{1B}[?1015l"
                    + "\u{1B}[?1004l\u{1B}[?2004l\u{1B}[?1049l\u{1B}[?25h\u{1B}>\u{1B}[0m"
                self.view.feed(text: sanitize + "\u{1B}[999;1H\r\n\u{1B}[2m" + L.t("restored") + "\u{1B}[0m\r\n")
                startShell()
            }
        } else {
            startShell()
        }
    }

    /// Reproduce el log en chunks de 16KB espaciados para no bloquear el main thread.
    private func replayLog(_ data: [UInt8], completion: @escaping () -> Void) {
        let chunkSize = 16_384
        var chunks: [[UInt8]] = []
        var i = 0
        while i < data.count {
            chunks.append(Array(data[i..<min(i + chunkSize, data.count)]))
            i += chunkSize
        }
        guard !chunks.isEmpty else { completion(); return }
        for (n, chunk) in chunks.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(n) * 0.03) { [weak self] in
                self?.view.feed(byteArray: chunk[...])
                if n == chunks.count - 1 { completion() }
            }
        }
    }

    /// Reanuda el programa pendiente si la sesión está a la vista (pestaña
    /// activa o panel visible). Escalonado para no arrancar varios a la vez.
    func resumeIfPending() {
        guard pendingResume != nil, !resumeScheduled else { return }
        resumeScheduled = true
        let delay = 2.5 + Double(Self.resumeStagger) * 3.0
        Self.resumeStagger += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.resumeScheduled = false
            Self.resumeStagger = max(0, Self.resumeStagger - 1)
            guard let cmd = self.pendingResume,
                  self.view.superview != nil,
                  self.view.window?.isVisible == true,
                  !self.view.isHiddenOrHasHiddenAncestor else { return }
            self.pendingResume = nil
            self.send(cmd + "\n")
        }
    }

    /// Comandos que saben retomar su estado tras un cierre abrupto.
    static func resumeCommand(for cmd: String) -> String? {
        let first = cmd.split(separator: " ").first.map(String.init) ?? cmd
        switch first {
        case "claude": return "claude --continue"
        default: return nil
        }
    }

    deinit {
        quietTimer?.invalidate()
        try? logHandle?.close()
    }

    // MARK: - Persistencia

    /// Estado serializable de la sesión (para restaurar al reabrir la app).
    func snapshot() -> [String: Any] {
        compactLogIfNeeded()
        return [
            "id": id,
            "cwd": currentDirectory ?? "",
            "name": customName ?? "",
            "color": tabColor.map { Int($0) } ?? -1,
            "history": history.suffix(30).map { [$0.cmd, $0.exit] as [Any] },
            "running": runningCommand ?? "",
        ]
    }

    static func restoreInfo(from dict: [String: Any]) -> SessionRestoreInfo? {
        guard let id = dict["id"] as? String else { return nil }
        let cwd = (dict["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let name = (dict["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var history: [(cmd: String, exit: Int)] = []
        for entry in (dict["history"] as? [[Any]]) ?? [] {
            if let cmd = entry.first as? String, let exit = entry.last as? Int {
                history.append((cmd, exit))
            }
        }
        let running = (dict["running"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let color = (dict["color"] as? Int).flatMap { $0 >= 0 ? UInt32($0) : nil }
        return SessionRestoreInfo(id: id, cwd: cwd, history: history, customName: name,
                                  running: running, color: color)
    }

    /// Mantiene el log de output a raya (recorta al último cuarto de mega).
    private func compactLogIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? Int, size > 400_000,
              let data = try? Data(contentsOf: logURL) else { return }
        try? logHandle?.close()
        try? data.suffix(262_144).write(to: logURL)
        logHandle = try? FileHandle(forWritingTo: logURL)
        _ = try? logHandle?.seekToEnd()
    }

    func setFontSize(_ size: CGFloat) {
        view.font = Theme.font(size: size)
    }

    /// Re-aplica los colores del tema activo al terminal.
    func applyTheme() {
        view.nativeBackgroundColor = Theme.bg
        view.nativeForegroundColor = Theme.fg
        view.caretColor = Theme.accent
        view.installColors(Theme.ansi)
        view.needsDisplay = true
    }

    func cleanOutputTail() -> String {
        guard let raw = String(data: outputBuffer, encoding: .utf8) else { return "" }
        var s = raw
        for pattern in [
            "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)",
            "\u{1B}\\[[0-9;?]*[ -/]*[@-~]",
            "\u{1B}[@-_]",
        ] {
            s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return s.replacingOccurrences(of: "\r", with: "")
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        guard !title.isEmpty else { return }
        self.title = title
        onTitleChange?(title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory, let url = URL(string: directory) else { return }
        let path = url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        title = path
        onTitleChange?(path)
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        onExited?(self)
    }
}

// MARK: - Bloques de comando

struct CommandBlock {
    let cmd: String
    let started: Date
    var duration: TimeInterval = 0
    /// nil = todavía corriendo
    var exit: Int?
    /// Fila del prompt en el scrollback (yDisp abajo del todo + cursor) y su
    /// texto, para comprobar al saltar que no se ha movido.
    var row: Int?
    var rowText = ""
    var output = Data()
    var truncated = false

    var outputText: String { TerminalSession.stripANSI(String(decoding: output, as: UTF8.self)) }
}

extension TerminalSession {
    static let maxBlocks = 200
    static let maxBlockBytes = 512 * 1024

    /// Apunta la fila del prompt que acaba de pintarse (se llama tras cada
    /// comando y al arrancar el shell). Solo si se está abajo del todo y en
    /// la pantalla normal: con scroll o en vim la fila no sería la buena.
    func markPrompt() {
        let t = view.getTerminal()
        guard !t.isCurrentBufferAlternate else { return }
        if view.canScroll, view.scrollPosition < 0.999 { return }
        let y = t.getCursorLocation().y
        let row = t.getTopVisibleRow() + y
        let text = t.getLine(row: y)?.translateToString(trimRight: true) ?? ""
        pendingMark = (row, text)
    }

    fileprivate func openBlock(_ cmd: String) {
        var b = CommandBlock(cmd: cmd, started: Date())
        if let m = pendingMark { b.row = m.row; b.rowText = m.text }
        pendingMark = nil
        blocksAppend(b)
    }

    fileprivate func closeBlock(exit: Int) {
        guard let i = blocks.indices.last, blocks[i].exit == nil else { return }
        blocksUpdate(i) { b in
            b.exit = exit
            b.duration = Date().timeIntervalSince(b.started)
        }
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil, let b = blocks.last {
            print("BLOCK \(id.prefix(4)) exit=\(exit) dur=\(String(format: "%.1f", b.duration)) row=\(b.row.map(String.init) ?? "-") text=\(b.rowText.prefix(30)) out=\(b.output.count)B cmd=\(b.cmd)")
            fflush(stdout)
        }
        // el prompt nuevo se pinta justo después del precmd
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.markPrompt()
            self?.view.blocksChanged()
        }
    }

    fileprivate func captureBlockOutput(_ slice: ArraySlice<UInt8>) {
        guard let i = blocks.indices.last, blocks[i].exit == nil else { return }
        blocksUpdate(i) { b in
            b.output.append(contentsOf: slice)
            if b.output.count > Self.maxBlockBytes {
                // se queda el final, que es donde suelen estar los errores
                b.output = Data(b.output.suffix(Self.maxBlockBytes * 3 / 4))
                b.truncated = true
            }
        }
    }

    fileprivate func blocksAppend(_ b: CommandBlock) {
        blocks.append(b)
        if blocks.count > Self.maxBlocks { blocks.removeFirst(blocks.count - Self.maxBlocks) }
    }

    fileprivate func blocksUpdate(_ i: Int, _ change: (inout CommandBlock) -> Void) {
        change(&blocks[i])
    }

    /// Último bloque terminado.
    var lastFinishedBlock: CommandBlock? { blocks.last { $0.exit != nil } }

    /// Bloque cuyo prompt queda en esa fila del scrollback o por encima.
    func block(atRow row: Int) -> CommandBlock? {
        blocks.last { ($0.row ?? .max) <= row }
    }

    static func stripANSI(_ raw: String) -> String {
        var s = raw
        for pattern in [
            "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)",
            "\u{1B}\\[[0-9;?]*[ -/]*[@-~]",
            "\u{1B}[@-_]",
        ] {
            s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        // retrocesos (zle repinta lo tecleado con \u{08}): se comen el carácter de antes
        while let r = s.range(of: "[^\n\u{08}]\u{08}", options: .regularExpression) { s.removeSubrange(r) }
        s = s.replacingOccurrences(of: "\u{08}", with: "")
        // \r suelto: la última versión de la línea gana (barras de progreso)
        return s.components(separatedBy: "\n").map { line in
            line.components(separatedBy: "\r").last { !$0.isEmpty } ?? ""
        }.joined(separator: "\n")
    }
}
