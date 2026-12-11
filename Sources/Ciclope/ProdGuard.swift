import AppKit

// Semáforo de producción. Una terminal se pone en rojo cuando algo de lo que
// hace apunta a producción:
//
// - AWS_PROFILE / AWS_DEFAULT_PROFILE / KUBECONFIG de ESE shell (los reporta
//   el hook de precmd de ShellIntegration);
// - el comando en marcha (ssh prod-db, --profile x-production, -n prod...);
// - la carpeta en la que está (live/prod/..., x-production/...);
// - los comandos de Bash que ha lanzado su Claude en los últimos 10 minutos;
// - el contexto de kubectl si es de prod Y en esa terminal se usa kubectl,
//   helm, k9s... (el contexto es global: sin esa condición se pondrían rojas
//   todas las terminales).
//
// Cuenta la palabra prod/production como palabra o trozo de nombre separado
// por guiones, puntos, barras o subrayados: prod-db y x_production sí,
// producer o product no. Más señales en Prefs.prodPatterns.

final class ProdGuard {
    static let shared = ProdGuard()
    static let changed = Notification.Name("GhostProdChanged")

    private(set) var reasons: [String: String] = [:]   // id de sesión -> motivo
    private var timer: Timer?
    private var kubeCache: (path: String, mtime: Date, ctx: String)?

    private static let word = try! NSRegularExpression(
        pattern: "(^|[^A-Za-z0-9])(prod|production)([^A-Za-z0-9]|$)", options: [.caseInsensitive])
    private static let kubeTools = try! NSRegularExpression(
        pattern: "(^|[\\s;&|/])(kubectl|k|helm|k9s|kubectx|kubens|argocd|flux|stern|kustomize)(\\s|$)")

    func start(sessions: @escaping () -> [TerminalSession]) {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.evaluate(sessions())
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func reason(for s: TerminalSession) -> String? { reasons[s.id] }

    func evaluate(_ sessions: [TerminalSession]) {
        var next: [String: String] = [:]
        if Prefs.prodGuard {
            for s in sessions {
                if let r = check(s) { next[s.id] = r }
            }
        }
        guard next != reasons else { return }
        let old = reasons
        reasons = next
        if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
            print("PROD \(next.map { "\($0.key.prefix(4))=\($0.value)" })"); fflush(stdout)
        }
        NotificationCenter.default.post(name: Self.changed, object: nil, userInfo: ["old": old])
    }

    static func matches(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if word.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { return true }
        return Prefs.prodPatterns.contains { text.localizedCaseInsensitiveContains($0) }
    }

    private func check(_ s: TerminalSession) -> String? {
        for k in ["AWS_PROFILE", "AWS_DEFAULT_PROFILE"] {
            if let v = s.shellEnv[k], Self.matches(v) { return "\(k)=\(v)" }
        }
        if let cmd = s.runningCommand, Self.matches(cmd) {
            return Ghost.shorten(cmd, 48)
        }
        if let dir = s.currentDirectory, Self.matches(dir) {
            return (dir as NSString).abbreviatingWithTildeInPath
        }
        let recentClaude = ClaudeTracker.shared.info(for: s)?.recentCommands
            .filter { Date().timeIntervalSince($0.at) < 600 }.map(\.cmd) ?? []
        if let hit = recentClaude.last(where: Self.matches) {
            return "Claude: " + Ghost.shorten(hit, 44)
        }
        // kubectl: solo si en esta terminal se está usando
        let lately = [s.runningCommand ?? ""] + s.history.suffix(3).map(\.cmd) + recentClaude.suffix(5)
        let usesKube = lately.contains { c in
            Self.kubeTools.firstMatch(in: c, range: NSRange(c.startIndex..., in: c)) != nil
        }
        if usesKube, let ctx = kubeContext(s.shellEnv["KUBECONFIG"]), Self.matches(ctx) {
            return "kube: \(ctx)"
        }
        return nil
    }

    /// current-context del kubeconfig de esa terminal (el primero de la lista
    /// si hay varios), cacheado por fecha de modificación.
    private func kubeContext(_ kubeconfig: String?) -> String? {
        let first = kubeconfig?.split(separator: ":").first.map(String.init)
        let path = (first ?? "~/.kube/config" as String).replacingOccurrences(of: "~", with: NSHomeDirectory(),
                                                                              options: .anchored)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        if let c = kubeCache, c.path == path, c.mtime == mtime { return c.ctx }
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let ctx = text.split(separator: "\n").first { $0.hasPrefix("current-context:") }
            .map { $0.dropFirst("current-context:".count).trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) } ?? ""
        kubeCache = (path, mtime, ctx)
        return ctx
    }
}

/// Marco rojo + etiqueta "PROD" encima de una terminal. No intercepta el ratón.
final class ProdFrameView: NSView {
    private let pill = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 2
        layer?.borderColor = Theme.prodRed.cgColor
        layer?.cornerRadius = 3
        isHidden = true

        pill.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        pill.textColor = .white
        pill.drawsBackground = true
        pill.backgroundColor = Theme.prodRed.withAlphaComponent(0.9)
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 4
        pill.lineBreakMode = .byTruncatingMiddle
        pill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)
        NSLayoutConstraint.activate([
            pill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            pill.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.6),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func set(_ reason: String?) {
        isHidden = reason == nil
        pill.stringValue = reason.map { " PROD · \($0) " } ?? ""
        toolTip = reason
    }
}
