import Foundation

// Carpeta de estado de la app (sesiones, archivo, zdot).
enum Support {
    /// Con CICLOPE_TEST_SUPPORT apunta a otra carpeta: así se puede arrancar
    /// una instancia de pruebas sin pisar las sesiones vivas de la de verdad
    /// (FileManager ignora $HOME, no hay forma de aislarlo desde fuera).
    static var dir: URL {
        let base: URL
        if let test = ProcessInfo.processInfo.environment["CICLOPE_TEST_SUPPORT"], !test.isEmpty {
            base = URL(fileURLWithPath: test)
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Ciclope", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    static func subdir(_ name: String) -> URL {
        let d = dir.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
}
