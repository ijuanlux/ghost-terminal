import AppKit
import AVFoundation
import Speech

// Los oídos de Ghost: mantienes pulsado al fantasma (o ⌃⌥Espacio), le hablas
// y él te escucha. Reconocimiento de Apple, en el propio Mac cuando el idioma
// lo permite: no sale audio a ningún servidor si hay modelo local.
//
// Solo escucha mientras lo tienes pulsado. Al soltar entrega el texto final.
final class GhostEars {
    static let shared = GhostEars()

    /// Nivel de voz 0...1 (para que el bicho mueva las ondas).
    var onLevel: ((CGFloat) -> Void)?
    /// Lo que va entendiendo mientras hablas.
    var onPartial: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var lastText = ""
    private var finish: ((String) -> Void)?
    private var finishTimer: Timer?
    private(set) var listening = false

    /// Pide los dos permisos (micro y reconocimiento). `done(true)` si hay ambos.
    func authorize(_ done: @escaping (Bool, String?) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else {
                DispatchQueue.main.async {
                    done(false, T("no tengo permiso de reconocimiento de voz (Ajustes › Privacidad › Reconocimiento de voz)",
                                  "no speech recognition permission (Settings › Privacy › Speech Recognition)"))
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    done(ok, ok ? nil : T("no tengo permiso de micrófono (Ajustes › Privacidad › Micrófono)",
                                          "no microphone permission (Settings › Privacy › Microphone)"))
                }
            }
        }
    }

    /// Empieza a escuchar. Devuelve un motivo si no puede.
    func start() -> String? {
        guard !listening else { return nil }
        let locale = Locale(identifier: L.isEN ? "en-GB" : "es-ES")
        guard let rec = SFSpeechRecognizer(locale: locale), rec.isAvailable else {
            return T("el reconocimiento de voz no está disponible ahora", "speech recognition is not available right now")
        }
        recognizer = rec
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        // vocabulario de la casa: lo que más se dicta en una terminal
        req.contextualStrings = ["claude", "git", "kubectl", "terraform", "ssh", "ls", "cd", "grep",
                                 "docker", "make", "npm", "swift", "brew", "Ghost"]
        request = req
        lastText = ""

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            return T("no encuentro micrófono", "no microphone found")
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            self?.request?.append(buf)
            guard let ch = buf.floatChannelData?[0] else { return }
            let n = Int(buf.frameLength)
            guard n > 0 else { return }
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            let rms = sqrt(sum / Float(n))
            // rms de voz normal ~0.01-0.1: a escala logarítmica para que se vea
            let db = 20 * log10(max(rms, 0.000_01))
            let level = CGFloat(max(0, min(1, (db + 55) / 40)))
            DispatchQueue.main.async { self?.onLevel?(level) }
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            request = nil
            return T("no puedo abrir el micrófono: \(error.localizedDescription)",
                     "can't open the microphone: \(error.localizedDescription)")
        }

        task = rec.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let result {
                    self.lastText = result.bestTranscription.formattedString
                    self.onPartial?(self.lastText)
                    if result.isFinal { self.deliver() }
                } else if error != nil {
                    self.deliver()
                }
            }
        }
        listening = true
        return nil
    }

    /// Deja de escuchar y entrega lo entendido (cadena vacía si nada).
    func stop(_ done: @escaping (String) -> Void) {
        guard listening else { done(""); return }
        listening = false
        finish = done
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        onLevel?(0)
        // el resultado final llega un pelín después de cortar el audio; si se
        // retrasa, nos quedamos con lo último que entendió
        finishTimer?.invalidate()
        finishTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            self?.deliver()
        }
    }

    private func deliver() {
        guard let f = finish else { return }
        finish = nil
        finishTimer?.invalidate()
        finishTimer = nil
        task?.cancel()
        task = nil
        request = nil
        f(lastText.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - Qué hacer con lo que oye

/// Frases cortas que van para el propio fantasma (no a la terminal).
enum GhostHeard {
    enum Act { case hello, hop, flip, sleep, party, think, spook, yes, no, thanks }

    static func normalize(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_ES"))
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined()
            .split(separator: " ").joined(separator: " ")
    }

    /// Si la frase es una orden para él, cuál. Solo frases cortas: una frase
    /// larga es algo que quieres escribir, aunque lleve "salta" dentro.
    static func act(for text: String) -> Act? {
        var t = normalize(text)
        for vocative in ["fantasma ", "ghost ", "oye ", "hey "] where t.hasPrefix(vocative) {
            t = String(t.dropFirst(vocative.count))
        }
        guard t.split(separator: " ").count <= 4 else { return nil }
        let table: [(Act, [String])] = [
            (.hello, ["hola", "buenas", "que tal", "buenos dias", "buenas tardes", "hello", "hi"]),
            (.hop, ["salta", "brinca", "jump", "hop"]),
            (.flip, ["gira", "date la vuelta", "vuelta", "media vuelta", "turn around", "spin"]),
            (.sleep, ["duerme", "a dormir", "vete a dormir", "sleep"]),
            (.party, ["baila", "fiesta", "bien hecho", "muy bien", "dance", "party"]),
            (.think, ["piensa", "pensando", "think"]),
            (.spook, ["asustame", "dame miedo", "buu", "bu", "boo", "scare me"]),
            (.yes, ["di que si", "asiente", "nod"]),
            (.no, ["di que no", "niega"]),
            (.thanks, ["gracias", "thanks", "thank you"]),
        ]
        for (act, phrases) in table where phrases.contains(where: { t == $0 }) { return act }
        return nil
    }

    /// Palabra final que manda Enter: "…, envía".
    static func splitSend(_ text: String) -> (body: String, send: Bool) {
        let words = text.split(separator: " ")
        guard let last = words.last else { return (text, false) }
        let n = normalize(String(last))
        guard ["envia", "enviar", "intro", "enter", "send"].contains(n) else { return (text, false) }
        var body = words.dropLast().joined(separator: " ")
        while let c = body.last, ",.;:".contains(c) { body.removeLast() }
        return (body, true)
    }

    /// Ajuste para un shell: sin la mayúscula de frase ni el punto final que
    /// pone el reconocedor. A Claude se le deja la frase tal cual.
    static func forShell(_ text: String) -> String {
        var t = text
        while let c = t.last, ".".contains(c) { t.removeLast() }
        if let f = t.first, f.isUppercase, !(t.count > 1 && t.dropFirst().first?.isUppercase == true) {
            t = f.lowercased() + t.dropFirst()
        }
        return t
    }
}
