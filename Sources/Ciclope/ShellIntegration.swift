import Foundation

// Integración con zsh vía ZDOTDIR: arrancamos el shell con un ZDOTDIR propio que
// primero carga la config del usuario y luego añade hooks preexec/precmd que
// escriben eventos JSON (comando en base64, exit code, cwd) a un fichero que la
// app va leyendo.
final class ShellIntegration {
    let eventsURL: URL
    let zdotdir: URL
    private var offset: UInt64 = 0
    private var pollTimer: Timer?

    var onExec: ((String) -> Void)?
    var onDone: ((Int, String?) -> Void)?   // exit code, cwd
    /// Variables del shell que importan al semáforo de producción, en cada prompt.
    var onEnv: (([String: String]) -> Void)?

    init() {
        zdotdir = Support.subdir("zdot")

        let id = UUID().uuidString
        eventsURL = FileManager.default.temporaryDirectory.appendingPathComponent("ciclope-\(id).jsonl")
        FileManager.default.createFile(atPath: eventsURL.path, contents: nil)

        writeZdotFiles()
        startPolling()
    }

    deinit {
        pollTimer?.invalidate()
        try? FileManager.default.removeItem(at: eventsURL)
    }

    /// Variables propias de la sesión (su id, dónde viven sus cadenas...).
    var extraEnv: [String: String] = [:]

    var environment: [String] {
        var env: [String: String] = ProcessInfo.processInfo.environment
        env.merge(extraEnv) { _, new in new }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["ZDOTDIR"] = zdotdir.path
        env["CICLOPE_EVENTS"] = eventsURL.path
        env["TERM_PROGRAM"] = "Ghost"
        env.removeValue(forKey: "TERMINFO")
        // lanzada desde Finder la app no trae LANG y mdfind (entre otros) se
        // queja por stderr del locale vacío; se fija al del sistema
        if env["LANG"] == nil {
            let loc = Locale.current.identifier.split(separator: "@").first.map(String.init) ?? "en_US"
            env["LANG"] = "\(loc).UTF-8"
        }
        return env.map { "\($0.key)=\($0.value)" }
    }

    private func writeZdotFiles() {
        let zshenv = """
        # Ghost: cargar el zshenv real del usuario
        [ -f "$HOME/.zshenv" ] && source "$HOME/.zshenv"
        """
        let zprofile = """
        [ -f "$HOME/.zprofile" ] && source "$HOME/.zprofile"
        """
        let zshrc = """
        # Ghost: config del usuario primero, luego nuestros hooks
        [ -f "$HOME/.zshrc" ] && source "$HOME/.zshrc"
        export ZDOTDIR="$HOME"  # shells anidados usan la config normal

        autoload -Uz add-zsh-hook

        __ciclope_preexec() {
            [ -n "$CICLOPE_EVENTS" ] || return 0
            local b64=$(print -rn -- "$1" | /usr/bin/base64 | tr -d '\\n')
            print -r -- "{\\"t\\":\\"exec\\",\\"cmd\\":\\"$b64\\"}" >> "$CICLOPE_EVENTS" 2>/dev/null
            __CICLOPE_RUNNING=1
        }

        __ciclope_precmd() {
            local ec=$?
            [ -n "$CICLOPE_EVENTS" ] || return 0
            if [ -n "$__CICLOPE_RUNNING" ]; then
                local cwd64=$(print -rn -- "$PWD" | /usr/bin/base64 | tr -d '\\n')
                print -r -- "{\\"t\\":\\"done\\",\\"exit\\":$ec,\\"cwd\\":\\"$cwd64\\"}" >> "$CICLOPE_EVENTS" 2>/dev/null
                unset __CICLOPE_RUNNING
            fi
            # perfil de AWS y kubeconfig de ESTE shell, solo cuando cambian
            local envsig="${AWS_PROFILE}|${AWS_DEFAULT_PROFILE}|${KUBECONFIG}"
            if [ "$envsig" != "$__CICLOPE_ENVSIG" ]; then
                __CICLOPE_ENVSIG="$envsig"
                local env64=$(print -rn -- "$envsig" | /usr/bin/base64 | tr -d '\\n')
                print -r -- "{\\"t\\":\\"env\\",\\"v\\":\\"$env64\\"}" >> "$CICLOPE_EVENTS" 2>/dev/null
            fi
        }

        add-zsh-hook preexec __ciclope_preexec
        add-zsh-hook precmd __ciclope_precmd

        """
        try? zshenv.write(to: zdotdir.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        try? zprofile.write(to: zdotdir.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        try? zshrc.write(to: zdotdir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
    }

    private func startPolling() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.drain()
        }
    }

    private func drain() {
        guard let fh = try? FileHandle(forReadingFrom: eventsURL) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: offset)
        guard let data = try? fh.readToEnd(), !data.isEmpty else { return }
        offset += UInt64(data.count)

        guard let text = String(data: data, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            guard let d = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let t = json["t"] as? String else { continue }
            switch t {
            case "exec":
                if let cmd = Self.b64(json["cmd"]) { onExec?(cmd) }
            case "done":
                if let exit = json["exit"] as? Int {
                    onDone?(exit, Self.b64(json["cwd"]))
                }
            case "env":
                let parts = (Self.b64(json["v"]) ?? "").components(separatedBy: "|")
                var env: [String: String] = [:]
                for (i, k) in ["AWS_PROFILE", "AWS_DEFAULT_PROFILE", "KUBECONFIG"].enumerated()
                where i < parts.count && !parts[i].isEmpty {
                    env[k] = parts[i]
                }
                onEnv?(env)
            default:
                break
            }
        }
    }

    private static func b64(_ value: Any?) -> String? {
        guard let s = value as? String, let d = Data(base64Encoded: s) else { return nil }
        return String(data: d, encoding: .utf8)
    }
}
