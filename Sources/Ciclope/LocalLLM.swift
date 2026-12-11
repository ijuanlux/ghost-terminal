import Foundation

// Ayudante local: un modelo PEQUEÑO en LM Studio (localhost:1234) para tareas
// cortas y concretas que las reglas no resuelven bien: describir comandos,
// ver si piden teclado o son peligrosos, y resumir una terminal para pasársela
// a Claude. No es un personaje ni opina: cada llamada nace de un botón.
//
// Todo es opcional: si LM Studio está apagado o el modelo no está descargado,
// cada llamada devuelve nil y Ghost se queda con lo que saca por reglas.
// Nada sale de la máquina: el modelo corre en local.
final class LocalLLM {
    static let shared = LocalLLM()
    private let base = URL(string: "http://127.0.0.1:1234")!

    private var lastCheck = Date.distantPast
    private var lastAvailable = false
    /// Modelos descargados en LM Studio en la última consulta.
    private var downloaded: Set<String> = []

    /// El modelo configurado está descargado en LM Studio (cacheado: 60s si
    /// sí, 10s si no, para enterarse pronto cuando lo enciendes).
    func available(_ completion: @escaping (Bool) -> Void) {
        let model = Prefs.llmModel
        guard !model.isEmpty else { completion(false); return }
        let ttl: TimeInterval = lastAvailable ? 60 : 10
        if Date().timeIntervalSince(lastCheck) < ttl { completion(lastAvailable); return }
        var req = URLRequest(url: base.appendingPathComponent("api/v0/models"), timeoutInterval: 1.5)
        req.httpMethod = "GET"
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            var ok = false
            var ids: Set<String> = []
            if let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let models = json["data"] as? [[String: Any]] {
                ids = Set(models.compactMap { $0["id"] as? String })
                ok = ids.contains(model)
            }
            if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
                print("LLM available=\(ok) model=\(model)"); fflush(stdout)
            }
            DispatchQueue.main.async {
                self?.lastCheck = Date()
                self?.lastAvailable = ok
                self?.downloaded = ids
                completion(ok)
            }
        }.resume()
    }

    /// Una pregunta, una respuesta. LM Studio carga el modelo si hace falta
    /// (JIT), por eso el timeout es generoso. nil = no hay ayudante.
    /// `model` pide otro modelo para esta tarea (si no está descargado, se usa
    /// el de siempre); `ttl` hace que LM Studio lo descargue de memoria tras
    /// ese rato sin uso, para que un modelo grande no se quede ocupando RAM.
    func ask(system: String, user: String, maxTokens: Int = 400,
             timeout: TimeInterval = 25, model: String? = nil, ttl: Int? = nil,
             completion: @escaping (String?) -> Void) {
        available { [weak self] ok in
            guard ok, let self else { completion(nil); return }
            let chosen = model.flatMap { self.downloaded.contains($0) ? $0 : nil } ?? Prefs.llmModel
            var req = URLRequest(url: self.base.appendingPathComponent("v1/chat/completions"),
                                 timeoutInterval: timeout)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = [
                "model": chosen,
                "messages": [["role": "system", "content": system],
                             ["role": "user", "content": user]],
                "temperature": 0.1,
                "max_tokens": maxTokens,
            ]
            if chosen != Prefs.llmModel {
                if let ttl { body["ttl"] = ttl }
                // los Qwen3.5 razonan por defecto y se comen max_tokens pensando
                body["reasoning_effort"] = "none"
            }
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            let started = Date()
            URLSession.shared.dataTask(with: req) { data, _, _ in
                var text: String?
                if let data,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let choices = json["choices"] as? [[String: Any]],
                   let msg = choices.first?["message"] as? [String: Any],
                   var content = msg["content"] as? String {
                    // por si el modelo es de los que piensan en voz alta
                    if let r = content.range(of: "</think>") { content = String(content[r.upperBound...]) }
                    content = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !content.isEmpty { text = content }
                }
                if ProcessInfo.processInfo.environment["CICLOPE_DEBUG"] != nil {
                    print(String(format: "LLM %.1fs %@", Date().timeIntervalSince(started),
                                 text.map { String($0.prefix(300)) } ?? "nil"))
                    fflush(stdout)
                }
                DispatchQueue.main.async { completion(text) }
            }.resume()
        }
    }

    /// Saca el objeto JSON de una respuesta (los modelos pequeños lo envuelven
    /// a veces en ```json o le añaden una frase).
    static func jsonObject(in text: String) -> [String: Any]? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b else { return nil }
        let slice = String(text[a...b])
        return (try? JSONSerialization.jsonObject(with: Data(slice.utf8))) as? [String: Any]
    }

    /// Tapa lo que huele a secreto antes de que el texto viaje a ningún sitio
    /// (el resumen acaba en el prompt de Claude, que no es local).
    static func redact(_ text: String) -> String {
        var s = text
        let rules: [(String, String)] = [
            ("-----BEGIN [A-Z ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z ]*PRIVATE KEY-----", "[REDACTED KEY]"),
            ("\\b(AKIA|ASIA)[0-9A-Z]{16}\\b", "[REDACTED AWS KEY]"),
            ("(?i)(aws_secret_access_key|aws_session_token)\\s*[=:]\\s*\\S+", "$1=[REDACTED]"),
            ("(?i)\\b(password|passwd|pwd|secret|token|api[_-]?key)\\b(\\s*[=:]\\s*)\\S+", "$1$2[REDACTED]"),
            ("(?i)bearer\\s+[A-Za-z0-9._~+/=-]{16,}", "Bearer [REDACTED]"),
            ("\\bgh[pousr]_[A-Za-z0-9]{30,}\\b", "[REDACTED GH TOKEN]"),
            ("\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\b", "[REDACTED JWT]"),
        ]
        for (pattern, template) in rules {
            s = s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return s
    }
}
