import Foundation

// Cómo está el mundo, según un comando tuyo. Ghost no sabe nada de Zabbix ni de
// ninguna consola: ejecuta cada N segundos el comando configurado en Ajustes
// (o el de la variable GHOST_STATUS_CMD) y lee UNA línea:
//
//     ok       todo tranquilo
//     warn     3 triggers de aviso
//     alert    SQL06 caído
//
// La primera palabra es el estado y el resto el mensaje. Cualquier otra cosa
// (o un comando que peta) se toma como estado desconocido y Ghost no se
// inventa nada. Así puedes enchufarle tu script de Zabbix, un curl, un gh o lo
// que sea sin meter credenciales dentro de la app.
final class StatusSource {
    static let shared = StatusSource()

    enum State: String {
        case ok, warn, alert, unknown
    }

    struct Status {
        var state: State = .unknown
        var text = ""
        var at = Date.distantPast
    }

    private(set) var status = Status()
    static let changed = Notification.Name("GhostStatusChanged")

    private var timer: Timer?
    private var running = false

    private init() {}

    var isConfigured: Bool { !Prefs.statusCommand.trimmingCharacters(in: .whitespaces).isEmpty }

    func start() {
        stop()
        guard isConfigured else {
            status = Status()
            NotificationCenter.default.post(name: Self.changed, object: nil)
            return
        }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: max(10, Prefs.statusInterval), repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Ejecuta el comando fuera del hilo principal, con correa: 20s y muere.
    func poll() {
        let command = Prefs.statusCommand
        guard !running, !command.isEmpty else { return }
        running = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let out = Self.run(command)
            DispatchQueue.main.async {
                guard let self else { return }
                self.running = false
                self.status = Self.parse(out)
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
        }
    }

    private static func run(_ command: String) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-lc", command]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        do { try task.run() } catch { return nil }

        // correa: si el comando se cuelga, se le corta a los 20s
        let deadline = DispatchTime.now() + 20
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            task.waitUntilExit()
            done.signal()
        }
        if done.wait(timeout: deadline) == .timedOut {
            task.terminate()
            return nil
        }
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        return String(data: data, encoding: .utf8)
    }

    private static func parse(_ output: String?) -> Status {
        guard let line = output?
                .split(separator: "\n")
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .last(where: { !$0.isEmpty }) else {
            return Status(state: .unknown, text: L.t("status.noAnswer"), at: Date())
        }
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let head = parts.first.map { String($0).lowercased() } ?? ""
        let rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        guard let state = State(rawValue: head), state != .unknown else {
            // sin formato reconocible: se enseña la línea tal cual, sin estado
            return Status(state: .unknown, text: line, at: Date())
        }
        return Status(state: state, text: rest, at: Date())
    }
}
