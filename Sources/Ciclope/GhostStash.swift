import AppKit

// El cajón de Ghost: le sueltas encima rutas de fichero o trozos de texto y se
// los traga. El click en el fantasma abre el cajón y lo que elijas se escribe
// en la terminal activa. Sobrevive a reinicios (UserDefaults, últimos 12).
struct StashItem: Codable {
    enum Kind: String, Codable { case path, text }
    let kind: Kind
    let text: String
    var added = Date()

    /// Lo que se escribe en el terminal: las rutas van escapadas.
    var payload: String {
        kind == .path ? StashItem.escape(text) : text
    }

    /// Etiqueta corta para el menú.
    var label: String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let short = kind == .path ? (flat as NSString).lastPathComponent : flat
        let icon = kind == .path ? "📄" : "✂️"
        return icon + "  " + (short.count > 46 ? short.prefix(45) + "…" : short)
    }

    static func escape(_ path: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/~")
        return path.unicodeScalars.contains(where: { !safe.contains($0) })
            ? "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            : path
    }
}

enum GhostStash {
    private static let key = "ghost.stash"
    static let limit = 12

    static var items: [StashItem] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let list = try? JSONDecoder().decode([StashItem].self, from: data) else { return [] }
            return list
        }
        set {
            let trimmed = Array(newValue.prefix(limit))
            UserDefaults.standard.set(try? JSONEncoder().encode(trimmed), forKey: key)
        }
    }

    /// Mete cosas nuevas arriba, sin repetir lo que ya estaba.
    @discardableResult
    static func push(_ new: [StashItem]) -> Int {
        guard !new.isEmpty else { return 0 }
        var list = items
        for item in new {
            list.removeAll { $0.kind == item.kind && $0.text == item.text }
            list.insert(item, at: 0)
        }
        items = list
        return new.count
    }

    static func remove(at index: Int) {
        var list = items
        guard list.indices.contains(index) else { return }
        list.remove(at: index)
        items = list
    }

    static func clear() { items = [] }
}
