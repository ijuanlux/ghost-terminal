import AppKit

// Grabar una terminal en formato asciinema v2 (.cast): cabecera JSON y una
// línea [segundos, "o", texto] por trozo de salida. Se reproduce con
// `asciinema play` y se pasa a GIF con `agg fichero.cast fichero.gif`.

final class CastRecorder {
    private static var active: [String: CastRecorder] = [:]

    let url: URL
    private let handle: FileHandle
    private let start = Date()
    private var carry = Data()          // bytes UTF-8 a medias entre trozos
    private weak var session: TerminalSession?
    private var lastSize: (Int, Int)

    static func isRecording(_ s: TerminalSession) -> Bool { active[s.id] != nil }

    static func toggle(_ s: TerminalSession) {
        if let r = active[s.id] { stop(r, s) } else { begin(s) }
    }

    private static func begin(_ s: TerminalSession) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let url = dir.appendingPathComponent("ghost-\(f.string(from: Date())).cast")
        guard let r = CastRecorder(session: s, url: url) else { return }
        active[s.id] = r
        s.onOutputTap = { [weak r] slice in r?.write(slice) }
        controller(of: s)?.ghostSays(T("● grabando esta terminal", "● recording this terminal"))
    }

    private static func stop(_ r: CastRecorder, _ s: TerminalSession) {
        s.onOutputTap = nil
        active[s.id] = nil
        try? r.handle.close()
        let hasAgg = ["/opt/homebrew/bin/agg", "/usr/local/bin/agg"].contains { FileManager.default.fileExists(atPath: $0) }
        let name = r.url.lastPathComponent
        controller(of: s)?.ghostSays(hasAgg
            ? T("guardado en el Escritorio: \(name). GIF: agg \(name) demo.gif", "saved to Desktop: \(name). GIF: agg \(name) demo.gif")
            : T("guardado en el Escritorio: \(name) (para GIF: brew install agg)", "saved to Desktop: \(name) (for a GIF: brew install agg)"))
        NSWorkspace.shared.activateFileViewerSelecting([r.url])
    }

    private init?(session s: TerminalSession, url: URL) {
        self.url = url
        session = s
        let t = s.view.getTerminal()
        lastSize = (t.cols, t.rows)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let h = try? FileHandle(forWritingTo: url) else { return nil }
        handle = h
        let header: [String: Any] = [
            "version": 2, "width": t.cols, "height": t.rows,
            "timestamp": Int(Date().timeIntervalSince1970),
            "title": s.displayName,
            "env": ["TERM": "xterm-256color", "SHELL": "/bin/zsh"],
        ]
        if let d = try? JSONSerialization.data(withJSONObject: header) {
            handle.write(d + Data("\n".utf8))
        }
        // lo que hay ahora en pantalla, para que la grabación no empiece en negro
        let screen = (0..<t.rows).map { t.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }
            .joined(separator: "\r\n")
        event("o", "\u{1B}[2J\u{1B}[H" + screen)
    }

    private func event(_ kind: String, _ text: String) {
        let t = Date().timeIntervalSince(start)
        guard let d = try? JSONSerialization.data(withJSONObject: [(t * 1000).rounded() / 1000, kind, text]) else { return }
        handle.write(d + Data("\n".utf8))
    }

    func write(_ slice: ArraySlice<UInt8>) {
        if let s = session {
            let t = s.view.getTerminal()
            if (t.cols, t.rows) != lastSize {
                lastSize = (t.cols, t.rows)
                event("r", "\(t.cols)x\(t.rows)")
            }
        }
        var data = carry + Data(slice)
        // no partir un carácter UTF-8 entre dos eventos: si el último inicio de
        // secuencia multibyte no tiene todos sus bytes, se guarda para el siguiente
        var cut = data.count
        var i = data.count - 1
        while i >= 0, data.count - i <= 4 {
            let b = data[i]
            if b & 0xC0 == 0x80 { i -= 1; continue }
            if b & 0x80 != 0 {
                let need = b & 0xE0 == 0xC0 ? 2 : b & 0xF0 == 0xE0 ? 3 : 4
                if data.count - i < need { cut = i }
            }
            break
        }
        carry = Data(data[cut...])
        data = Data(data[..<cut])
        guard !data.isEmpty else { return }
        event("o", String(decoding: data, as: UTF8.self))
    }
}
