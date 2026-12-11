import AppKit
import QuartzCore

// El cubo: seis caras (cuatro alrededor, arriba y abajo), cada una un Ghost entero (sus pestañas, sus paneles,
// su sidebar). En vez de abrir más ventanas, giras el cubo. Por dentro cada
// cara es una ventana normal de Ghost; las que no miran al frente están
// escondidas (orderOut) pero vivas, con sus shells currando. El giro es una
// capa 3D flotando sobre el escritorio con la foto de la cara que se va y la
// de la que llega. Girar hacia una cara vacía hace nacer un Ghost nuevo ahí.

final class Cube {
    static let shared = Cube()
    static let sides = 4
    static let top = 4
    static let bottom = 5
    static let slotCount = 6

    /// Fabrica la ventana de una cara nueva con ese marco (la pone AppDelegate).
    var makeFace: ((NSRect) -> TerminalWindowController)?

    // 0-3 alrededor, 4 arriba, 5 abajo
    private var slots: [TerminalWindowController?] = Array(repeating: nil, count: Cube.slotCount)
    private(set) var current = 0
    /// La última cara lateral en la que estuviste: desde arriba o abajo se
    /// vuelve a ella.
    private var lastSide = 0
    private var overlay: CubeOverlay?
    var isBusy: Bool { overlay != nil }

    /// Hook de prueba: vuelca la capa del cubo (lo 2D: chapas, minimapa,
    /// raíces; el 3D no sale en render(in:)) a un PNG.
    func debugDump(to path: String) { overlay?.debugDump(to: path) }

    static func isSide(_ i: Int) -> Bool { i < sides }
    static func wrap(_ i: Int) -> Int { ((i % sides) + sides) % sides }

    // MARK: - Nombres, colores y tickets

    /// Algo de las caras cambió (nombre, quién vive en cuál): las chapas de
    /// las ventanas se repintan y el estado se guarda.
    static let changed = Notification.Name("GhostCubeChanged")

    /// Nombre que le ha puesto el usuario a cada cara ("" = sin nombre). Vive
    /// en el hueco, no en la ventana: una cara vacía también puede llevarlo y
    /// el Ghost que nazca ahí lo hereda.
    private(set) var names = Array(repeating: "", count: Cube.slotCount)

    /// Un color por cara, para distinguirlas de un vistazo (borde en el cubo,
    /// punto en la chapa de la ventana, celda del minimapa). Botánicos: musgo,
    /// ámbar, agua, flor, polen arriba y raíz abajo.
    static let tints: [NSColor] = [0x3ED598, 0xFFB547, 0x4EC9F0, 0xB07BFF, 0xF5D76E, 0xE07A5F].map {
        NSColor(srgbRed: CGFloat(($0 >> 16) & 0xFF) / 255, green: CGFloat(($0 >> 8) & 0xFF) / 255,
                blue: CGFloat($0 & 0xFF) / 255, alpha: 1)
    }

    static func defaultName(_ i: Int) -> String {
        i == top ? (L.isEN ? "Top" : "Arriba")
            : i == bottom ? (L.isEN ? "Bottom" : "Abajo")
            : (L.isEN ? "Side \(i + 1)" : "Cara \(i + 1)")
    }

    func title(_ i: Int) -> String {
        guard names.indices.contains(i), !names[i].isEmpty else { return Self.defaultName(i) }
        return names[i]
    }

    func isNamed(_ wc: TerminalWindowController) -> Bool {
        slot(of: wc).map { !names[$0].isEmpty } ?? false
    }

    func rename(_ i: Int, to raw: String) {
        guard names.indices.contains(i) else { return }
        let clean = String(raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ").prefix(40))
        guard clean != names[i] else { return }
        names[i] = clean
        if !clean.isEmpty { Self.remember(clean) }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    func restoreNames(_ list: [String]?) {
        guard let list else { return }
        for (i, n) in list.prefix(Cube.slotCount).enumerated() { names[i] = n }
    }

    /// Una clave de ticket en el nombre (ABC-123, OPS-42...) enlaza la
    /// cara con su ticket: así cada cara del cubo es una tarea con su sitio.
    static func ticket(in name: String) -> String? {
        guard let r = name.range(of: #"\b[A-Z][A-Z0-9]{1,6}-\d{1,6}\b"#, options: .regularExpression) else { return nil }
        return String(name[r])
    }

    /// Plantilla de la URL del ticket, con `{key}` donde va la clave. Se
    /// configura con `defaults write com.juan.ghost ghost.ticketURL <url>`;
    /// sin configurar, se busca la clave en Linear.
    static var ticketURLTemplate: String {
        UserDefaults.standard.string(forKey: "ghost.ticketURL") ?? "https://linear.app/search?q={key}"
    }

    func ticket(of i: Int) -> String? {
        names.indices.contains(i) ? Self.ticket(in: names[i]) : nil
    }

    @discardableResult
    func openTicket(of i: Int) -> Bool {
        guard let key = ticket(of: i),
              let url = URL(string: Self.ticketURLTemplate.replacingOccurrences(of: "{key}", with: key))
        else { NSSound.beep(); return false }
        NSWorkspace.shared.open(url)
        return true
    }

    /// Nombres usados hace poco, para el desplegable de nombrar.
    private static let recentKey = "ghost.cubeRecentNames"
    static var recentNames: [String] { UserDefaults.standard.stringArray(forKey: recentKey) ?? [] }
    private static func remember(_ name: String) {
        var list = recentNames.filter { $0 != name }
        list.insert(name, at: 0)
        UserDefaults.standard.set(Array(list.prefix(12)), forKey: recentKey)
    }

    /// Lo que se pinta en la chapa de una cara: nombre, color, ticket y
    /// cómo van sus terminales (los Claudes currando, esperándote, preguntando).
    struct Plate {
        var slot: Int
        var title: String
        var named: Bool
        var tint: NSColor
        var ticket: String?
        var empty: Bool
        var terminals = 0
        var working = 0
        var waiting = 0
        var asking = 0
    }

    func plate(_ i: Int) -> Plate {
        var p = Plate(slot: i, title: title(i), named: !names[i].isEmpty, tint: Self.tints[i],
                      ticket: ticket(of: i), empty: slots[i] == nil)
        if let wc = slots[i] {
            let all = wc.allSessions
            p.terminals = all.count
            for s in all {
                switch s.activity {
                case .working, .background: p.working += 1
                case .attention: p.waiting += 1
                case .asking: p.asking += 1
                case .idle: break
                }
            }
        }
        return p
    }

    var plates: [Plate] { (0..<Cube.slotCount).map { plate($0) } }

    /// La cara de una ventana, metiéndola en el cubo si aún andaba suelta
    /// (la primera ventana no entra hasta que se gira por primera vez).
    @discardableResult
    func ensureSlot(for wc: TerminalWindowController) -> Int? {
        if let i = slot(of: wc) { return i }
        let pick = slots[current] == nil ? current : slots.firstIndex(where: { $0 == nil })
        guard let free = pick else { return nil }
        slots[free] = wc
        if wc.window?.isVisible == true {
            current = free
            if Self.isSide(free) { lastSide = free }
        }
        NotificationCenter.default.post(name: Self.changed, object: self)
        return free
    }

    /// ⌃⌥N: ponerle nombre a la cara de esa ventana.
    func promptRename(_ wc: TerminalWindowController) {
        guard let w = wc.window, let i = ensureSlot(for: wc) else { return }
        let alert = NSAlert()
        alert.messageText = L.isEN ? "Name this face of the cube" : "Ponle nombre a esta cara del cubo"
        alert.informativeText = L.isEN
            ? "A ticket key in the name (ABC-1234) links the face to its ticket: ⌃⌥L opens it."
            : "Si el nombre lleva una clave de ticket (ABC-1234), la cara queda enlazada: ⌃⌥L lo abre."
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        field.addItems(withObjectValues: Self.recentNames)
        field.completes = true
        field.stringValue = names[i]
        field.placeholderString = Self.defaultName(i)
        alert.accessoryView = field
        alert.addButton(withTitle: L.isEN ? "Name it" : "Nombrar")
        alert.addButton(withTitle: L.isEN ? "Cancel" : "Cancelar")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.rename(i, to: field.stringValue)
        }
    }

    // MARK: - Pertenencia

    func slot(of wc: TerminalWindowController) -> Int? {
        slots.firstIndex { $0 === wc }
    }

    var faceCount: Int { slots.compactMap { $0 }.count }

    /// Mete una ventana en el cubo (restauración o primera vez que se gira).
    func assign(_ wc: TerminalWindowController, to slot: Int, front: Bool) {
        guard slots.indices.contains(slot) else { return }
        if slots[slot] == nil { slots[slot] = wc }
        if front {
            current = slot
            if Self.isSide(slot) { lastSide = slot }
        }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    /// Una cara se cerró: si era la de delante, se enseña la vecina más
    /// cercana para no quedarse mirando al vacío (ni cerrar la app con
    /// Ghosts vivos escondidos detrás).
    func remove(_ wc: TerminalWindowController) {
        guard let i = slot(of: wc) else { return }
        let wasFront = wc.window?.isVisible == true || i == current
        slots[i] = nil
        NotificationCenter.default.post(name: Self.changed, object: self)
        guard wasFront, faceCount > 0 else { return }
        let near = Self.isSide(i) ? [Self.wrap(i + 1), Self.wrap(i - 1), Self.wrap(i + 2)] : [lastSide]
        for j in near + Array(0..<Cube.slotCount) where j != i {
            if let next = slots[j], let w = next.window {
                if let f = wc.window?.frame { (w as? GhostWindow)?.matchMode(of: wc.window, frame: f) }
                current = j
                if Self.isSide(j) { lastSide = j }
                w.makeKeyAndOrderFront(nil)
                return
            }
        }
    }

    /// La ventana desde la que se gira: si aún no es cara, entra en el cubo.
    private func frontController() -> TerminalWindowController? {
        // manda la ventana que tienes delante, no la contabilidad: si `current`
        // se quedó viejo (tapa/fondo) se giraba desde otra cara o se negaba
        if let k = (NSApp.keyWindow ?? NSApp.mainWindow)?.windowController as? TerminalWindowController,
           k.window?.isVisible == true, let i = slot(of: k) {
            current = i
            if Self.isSide(i) { lastSide = i }
            return k
        }
        if let s = slots[current], s.window?.isVisible == true { return s }
        let visible = NSApp.orderedWindows.first {
            $0.isVisible && $0.windowController is TerminalWindowController
        }?.windowController as? TerminalWindowController
        guard let key = NSApp.keyWindow?.windowController as? TerminalWindowController
                ?? NSApp.mainWindow?.windowController as? TerminalWindowController
                ?? visible else { return nil }
        if let i = slot(of: key) { current = i; return key }
        // una ventana suelta: entra en el primer hueco libre (laterales antes)
        guard let free = slots.firstIndex(where: { $0 == nil }) else { return nil }
        slots[free] = key
        current = free
        if Self.isSide(free) { lastSide = free }
        return key
    }

    // MARK: - Girar

    /// ⌃⌥→ / ⌃⌥←: una cara a la derecha o a la izquierda.
    func spin(by step: Int) {
        guard !isBusy, let src = frontController() else { return }
        guard Self.isSide(current) else {
            // desde la tapa o el fondo, ←/→ bajan a la lateral vecina de la
            // que venías en vez de pitar y soltar un sermón del fantasma
            verticalRotate(from: src, to: Self.wrap(lastSide + step))
            return
        }
        let ring = (0..<Cube.sides).map { Self.wrap(current + $0) }
        rotate(from: src, ring: ring, axis: .around, steps: step)
    }

    /// ⌃⌥↑ / ⌃⌥↓: a la cara de arriba (-1) o a la de abajo (+1), y desde
    /// ellas de vuelta a la lateral de la que venías.
    func spinVertical(_ dir: Int) {
        guard !isBusy, let src = frontController() else { return }
        if current == Cube.top && dir < 0 || current == Cube.bottom && dir > 0 {
            NSSound.beep()
            return
        }
        let target = Self.isSide(current) ? (dir < 0 ? Cube.top : Cube.bottom) : lastSide
        verticalRotate(from: src, to: target)
    }

    /// Anillo vertical: posición 0 delante, 1 abajo, 2 detrás, 3 arriba.
    /// Arriba y abajo tocan a las cuatro laterales, así que siempre hay un
    /// anillo que lleva de una a otra en uno o dos pasos.
    private func verticalRotate(from src: TerminalWindowController, to target: Int,
                                completion: (() -> Void)? = nil) {
        let c = current
        let ring: [Int]
        let steps: Int
        switch (c, target) {
        case (let k, Cube.top) where Self.isSide(k):
            ring = [k, Cube.bottom, Self.wrap(k + 2), Cube.top]; steps = -1
        case (let k, Cube.bottom) where Self.isSide(k):
            ring = [k, Cube.bottom, Self.wrap(k + 2), Cube.top]; steps = 1
        case (Cube.top, let j) where Self.isSide(j):
            ring = [Cube.top, j, Cube.bottom, Self.wrap(j + 2)]; steps = 1
        case (Cube.bottom, let j) where Self.isSide(j):
            ring = [Cube.bottom, Self.wrap(j + 2), Cube.top, j]; steps = -1
        case (Cube.top, Cube.bottom):
            ring = [Cube.top, lastSide, Cube.bottom, Self.wrap(lastSide + 2)]; steps = 2
        case (Cube.bottom, Cube.top):
            ring = [Cube.bottom, Self.wrap(lastSide + 2), Cube.top, lastSide]; steps = -2
        default:
            completion?(); return
        }
        rotate(from: src, ring: ring, axis: .vertical, steps: steps, completion: completion)
    }

    /// Gira hasta la cara de esa ventana (avisos, ⌘⇧A) y luego `then`.
    func bringToFront(_ wc: TerminalWindowController, then: @escaping () -> Void) {
        guard let i = slot(of: wc), wc.window?.isVisible != true, !isBusy,
              let src = frontController(), src !== wc else { then(); return }
        if Self.isSide(i) && Self.isSide(current) {
            var d = i - current
            if d > 2 { d -= Cube.sides }
            if d < -2 { d += Cube.sides }
            let ring = (0..<Cube.sides).map { Self.wrap(current + $0) }
            rotate(from: src, ring: ring, axis: .around, steps: d, completion: then)
        } else {
            verticalRotate(from: src, to: i, completion: then)
        }
    }

    /// Gira el anillo `ring` (cuatro caras, la 0 es la de delante) `steps`
    /// posiciones y aterriza en la cara a la que se llega.
    private func rotate(from src: TerminalWindowController, ring: [Int], axis: CubeOverlay.Axis,
                        steps: Int, completion: (() -> Void)? = nil) {
        guard let sw = src.window, steps != 0 else { completion?(); return }
        let frame = sw.frame
        let images = ring.map { i in slots[i].flatMap { Self.snapshot($0, frame: frame) } }
        let ov = CubeOverlay(windowFrame: frame, screen: sw.screen, faces: images, axis: axis,
                             ring: ring)
        overlay = ov
        ov.show(above: sw)
        sw.alphaValue = 0
        let target = ring[Self.wrap(steps)]
        ov.announce(plate(target))
        ov.animateSpin(from: 0, to: CGFloat(steps)) { [weak self] in
            self?.land(on: target, from: src, frame: frame, overlay: ov, completion: completion)
        }
    }

    /// Fin del giro: la cara de llegada se pone delante (o nace) y la capa 3D
    /// desaparece un instante después, ya tapada por la ventana real.
    private func land(on target: Int, from src: TerminalWindowController?, frame: NSRect,
                      overlay ov: CubeOverlay, completion: (() -> Void)?) {
        let dst: TerminalWindowController
        var born = false
        if let existing = slots[target] {
            dst = existing
            (dst.window as? GhostWindow)?.matchMode(of: src?.window, frame: frame)
            dst.window?.makeKeyAndOrderFront(nil)
        } else if let make = makeFace {
            dst = make(frame)
            (dst.window as? GhostWindow)?.matchMode(of: src?.window, frame: frame)
            slots[target] = dst
            born = true
            NotificationCenter.default.post(name: Self.changed, object: self)
        } else { ov.dismiss(); overlay = nil; return }
        current = target
        if Self.isSide(target) { lastSide = target }
        if let src, src !== dst {
            src.window?.orderOut(nil)
            src.window?.alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            ov.dismiss()
            self?.overlay = nil
            if born { dst.ghostSays(self?.bornLine(target) ?? "") }
            dst.flashFaceBadge()
            completion?()
        }
    }

    private func bornLine(_ slot: Int) -> String {
        if !names[slot].isEmpty {
            return L.isEN ? "\(names[slot]) sprouts here. Boo." : "Aquí brota «\(names[slot])». Buu."
        }
        switch slot {
        case Cube.top: return L.isEN ? "Top of the cube. Lovely view from here. Boo." : "Tapa del cubo. Qué vistas desde aquí. Buu."
        case Cube.bottom: return L.isEN ? "Bottom of the cube. Damp, dark, perfect. Boo." : "El fondo del cubo. Húmedo, oscuro, perfecto. Buu."
        default: return L.isEN ? "New side of the cube. Boo." : "Cara nueva del cubo. Buu."
        }
    }

    // MARK: - Vista del cubo (⌃⌥C)

    func showOverview() {
        guard !isBusy, let src = frontController(), let sw = src.window else { return }
        let frame = sw.frame
        let images = (0..<Cube.sides).map { i in slots[i].flatMap { Self.snapshot($0, frame: frame) } }
        let topImg = slots[Cube.top].flatMap { Self.snapshot($0, frame: frame) }
        let bottomImg = slots[Cube.bottom].flatMap { Self.snapshot($0, frame: frame) }
        let ov = CubeOverlay(windowFrame: frame, screen: sw.screen, faces: images,
                             top: topImg, bottom: bottomImg)
        ov.labels = (0..<Cube.slotCount).map { label(for: $0) }
        ov.updatePlates(plates)
        ov.livePlates = { [weak self] in
            guard let self else { return ([], []) }
            return (self.plates, (0..<Cube.slotCount).map { self.label(for: $0) })
        }
        ov.onRename = { [weak self] slot, name in
            guard let self else { return }
            self.rename(slot, to: name)
            ov.labels = (0..<Cube.slotCount).map { self.label(for: $0) }
            ov.updatePlates(self.plates)
        }
        ov.onTicket = { [weak self] slot in self?.openTicket(of: slot) ?? false }
        ov.liveFace = { [weak self] i in self?.slots[i].flatMap { Self.snapshot($0, frame: frame) } }
        ov.liveTop = { [weak self] in self?.slots[Cube.top].flatMap { Self.snapshot($0, frame: frame) } }
        ov.liveBottom = { [weak self] in self?.slots[Cube.bottom].flatMap { Self.snapshot($0, frame: frame) } }
        overlay = ov
        ov.show(above: sw, interactive: true)
        sw.alphaValue = 0
        let start = current
        // entra en la lateral elegida; si ya estabas en ella, solo se quita la capa
        let enter: (Int, (() -> Void)?) -> Void = { [weak self] r, then in
            guard let self else { return }
            let target = Self.wrap(r)
            if target == start {
                sw.alphaValue = 1
                sw.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    ov.dismiss(); self.overlay = nil
                    then?()
                }
            } else {
                self.land(on: target, from: src, frame: frame, overlay: ov, completion: then)
            }
        }
        ov.onPick = { r in enter(r, nil) }
        ov.onVertical = { [weak self] r, dir in
            enter(r) { DispatchQueue.main.async { self?.spinVertical(dir) } }
        }
        // con el cubo inclinado del todo: se entra directo arriba o abajo
        ov.onPickLid = { [weak self] r, slot in
            guard let self else { return }
            self.lastSide = Self.wrap(r)
            if slot == start {
                sw.alphaValue = 1
                sw.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { ov.dismiss(); self.overlay = nil }
            } else {
                self.land(on: slot, from: src, frame: frame, overlay: ov, completion: nil)
            }
        }
        if current == Cube.top { ov.startPitch = 1 } else if current == Cube.bottom { ov.startPitch = -1 }
        ov.enterOverview(at: CGFloat(Self.isSide(current) ? current : lastSide))
    }

    private func label(for i: Int) -> (String, String) {
        let n = title(i)
        guard let wc = slots[i] else {
            return (n, L.isEN ? "empty · ↩ to spawn a Ghost here · n to name it"
                              : "vacía · ↩ para que nazca un Ghost aquí · n para nombrarla")
        }
        let p = plate(i)
        var what = L.isEN ? "\(p.terminals) terminal\(p.terminals == 1 ? "" : "s")"
                          : "\(p.terminals) terminal\(p.terminals == 1 ? "" : "es")"
        if p.working > 0 { what += L.isEN ? " · \(p.working) working" : " · \(p.working) currando" }
        if p.waiting > 0 { what += L.isEN ? " · \(p.waiting) waiting" : " · \(p.waiting) te esperan" }
        if p.asking > 0 { what += L.isEN ? " · \(p.asking) asking" : " · \(p.asking) te preguntan" }
        if let t = p.ticket { what += " · \(t) (l)" }
        let sub = names[i].isEmpty ? (wc.window?.title ?? "ghost") : (wc.window?.title ?? "")
        return (sub.isEmpty || sub == n ? n : "\(n) · \(sub)", what)
    }

    // MARK: - Fotos

    /// Foto del contenido de una cara, visible o escondida. Si estaba
    /// escondida con otro tamaño, primero se le da el de la cara de delante.
    static func snapshot(_ wc: TerminalWindowController, frame: NSRect) -> CGImage? {
        guard let w = wc.window, let content = w.contentView else { return nil }
        if !w.isVisible, w.frame.size != frame.size {
            w.setFrame(frame, display: false)
            content.layoutSubtreeIfNeeded()
        }
        let b = content.bounds
        guard b.width > 0, b.height > 0,
              let rep = content.bitmapImageRepForCachingDisplay(in: b) else { return nil }
        content.cacheDisplay(in: b, to: rep)
        return rep.cgImage
    }
}

// MARK: - La capa 3D

private final class CubeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class CubeOverlay: NSView, NSTextFieldDelegate {
    private let win: CubeWindow
    private let faceSize: CGSize
    private let faceCenter: CGPoint          // centro de la cara, en coordenadas de la vista
    private let stage = CALayer()
    private let cube = CATransformLayer()
    private var faces: [CALayer] = []
    private let lid = CALayer()
    private let floorLid = CALayer()
    private let backdrop = CALayer()
    private let floorShadow = CAGradientLayer()
    private let titleLayer = CATextLayer()
    private let subLayer = CATextLayer()
    private let hintLayer = CATextLayer()

    // luz: una sombra y un brillo por cara, que dependen de hacia dónde mira
    private var shades: [CALayer] = []
    private var sheens: [CAGradientLayer] = []
    private let lidShade = CALayer()
    private let floorShade = CALayer()
    /// Qué cara (slot del cubo) va en cada una de las cuatro capas del anillo.
    private let ring: [Int]
    // chapas con el nombre de cada cara (slot → chapa)
    private var plateBoxes: [Int: CALayer] = [:]
    private var plateTexts: [Int: CATextLayer] = [:]
    private var plateHosts: [Int: CGSize] = [:]
    private var plates: [Cube.Plate] = []
    // las raíces que crecen bajo el cubo y el mapa de raíces (minimapa)
    private let roots = CALayer()
    private let minimap = CALayer()
    private var miniCells: [Int: (box: CALayer, text: CATextLayer)] = [:]
    private var miniRects: [Int: CGRect] = [:]
    private var miniKey: (Int, Int)?
    // el nombre de la cara de destino durante un giro
    private let announceBox = CALayer()
    private let announceText = CATextLayer()
    private var renameField: NSTextField?
    private var renameSlot = 0
    private var liveTicks = 0

    var labels: [(String, String)] = []
    /// Chapas y rótulos al día (contadores de Claudes), para la vista viva.
    var livePlates: (() -> ([Cube.Plate], [(String, String)]))?
    var onRename: ((Int, String) -> Void)?
    var onTicket: ((Int) -> Bool)?
    var liveFace: ((Int) -> CGImage?)?
    var onPick: ((Int) -> Void)?
    /// ↑/↓ en la vista del cubo: sale por la cara lateral más cercana y
    /// luego gira en vertical hacia arriba (-1) o abajo (+1).
    var onVertical: ((Int, Int) -> Void)?
    /// La cara de arriba en vivo, para la tapa de la vista del cubo.
    var liveTop: (() -> CGImage?)?
    var liveBottom: (() -> CGImage?)?
    /// Entrar en la cara de arriba o abajo desde la vista: (lateral más cercana, slot).
    var onPickLid: ((Int, Int) -> Void)?
    /// Inclinación con la que abre la vista (1 arriba, -1 abajo).
    var startPitch: CGFloat = 0

    /// Eje del giro: alrededor (las cuatro laterales) o vertical (cara,
    /// abajo, la de detrás, arriba).
    enum Axis { case around, vertical }
    private let axis: Axis
    /// Profundidad de la caja: en vertical las caras de arriba y abajo
    /// tienen que medir lo mismo que la ventana (ancho x alto).
    private var depth: CGFloat { axis == .around ? faceSize.width : faceSize.height }

    // pose actual
    private var r: CGFloat = 0               // giro, en caras
    private var s: CGFloat = 1               // escala
    private var tilt: CGFloat = 0            // inclinación (rad)
    private var pitch: CGFloat = 0           // 1 = cara de arriba de frente, -1 = la de abajo
    private var center: CGPoint = .zero
    private var timer: Timer?
    private var liveTimer: Timer?
    private var interactive = false

    // arrastre
    private var dragStart: CGPoint?
    private var dragR: CGFloat = 0
    private var dragPitch: CGFloat = 0
    private var movedY: CGFloat = 0
    private var moved: CGFloat = 0
    private var lastDrag: (x: CGFloat, t: TimeInterval)?
    private var velocity: CGFloat = 0        // caras por segundo
    private var scrollIdle: Timer?

    init(windowFrame: NSRect, screen: NSScreen?, faces images: [CGImage?],
         axis: Axis = .around, ring: [Int] = [0, 1, 2, 3], top: CGImage? = nil, bottom: CGImage? = nil) {
        self.axis = axis
        self.ring = ring
        let area = (screen ?? NSScreen.main)?.frame ?? windowFrame.insetBy(dx: -400, dy: -300)
        win = CubeWindow(contentRect: area, styleMask: [.borderless], backing: .buffered, defer: false)
        faceSize = windowFrame.size
        faceCenter = CGPoint(x: windowFrame.midX - area.minX, y: windowFrame.midY - area.minY)
        super.init(frame: NSRect(origin: .zero, size: area.size))
        center = faceCenter
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.level = .floating
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.transient, .ignoresCycle]
        win.contentView = self
        wantsLayer = true
        buildLayers(images, top: top, bottom: bottom)
        apply()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    // MARK: Construcción

    private func buildLayers(_ images: [CGImage?], top: CGImage?, bottom: CGImage?) {
        guard let root = layer else { return }
        let W = faceSize.width, H = faceSize.height

        backdrop.frame = bounds
        backdrop.backgroundColor = NSColor.black.cgColor
        backdrop.opacity = 0
        root.addSublayer(backdrop)

        floorShadow.type = .radial
        floorShadow.colors = [NSColor.black.withAlphaComponent(0.55).cgColor, NSColor.clear.cgColor]
        floorShadow.startPoint = CGPoint(x: 0.5, y: 0.5)
        floorShadow.endPoint = CGPoint(x: 1, y: 1)
        floorShadow.opacity = 0
        root.addSublayer(floorShadow)

        stage.frame = bounds
        var p = CATransform3DIdentity
        p.m34 = -1 / (max(W, 600) * 2.4)
        stage.sublayerTransform = p
        root.addSublayer(stage)

        cube.bounds = CGRect(x: 0, y: 0, width: W, height: H)
        stage.addSublayer(cube)

        let placeholder = Self.emptyFace(size: faceSize)
        for k in 0..<Cube.sides {
            let f = CALayer()
            f.bounds = cube.bounds
            f.position = CGPoint(x: W / 2, y: H / 2)
            f.backgroundColor = Theme.bg.cgColor
            f.contents = images[k] ?? placeholder
            f.contentsGravity = .resize
            f.cornerRadius = 10
            f.masksToBounds = true
            f.borderWidth = 1.5
            f.borderColor = tint(ring[k]).withAlphaComponent(0.5).cgColor
            f.isDoubleSided = false
            let rot = axis == .around ? CATransform3DMakeRotation(CGFloat(k) * .pi / 2, 0, 1, 0)
                                      : CATransform3DMakeRotation(CGFloat(k) * .pi / 2, 1, 0, 0)
            f.transform = CATransform3DTranslate(rot, 0, 0, depth / 2)
            if images[k] != nil { addTrafficLights(to: f) }
            let (shade, sheen) = addLighting(to: f)
            shades.append(shade)
            sheens.append(sheen)
            addPlate(to: f, slot: ring[k])
            cube.addSublayer(f)
            faces.append(f)
        }

        // la tapa de arriba, que solo se ve en la vista del cubo: enseña en
        // vivo la cara de arriba (o el logo si está vacía)
        if axis == .around {
        lid.bounds = CGRect(x: 0, y: 0, width: W, height: W)
        lid.position = CGPoint(x: W / 2, y: H / 2)
        lid.backgroundColor = Theme.chromeBg.cgColor
        lid.borderWidth = 1
        lid.borderColor = Theme.accent.withAlphaComponent(0.5).cgColor
        lid.isDoubleSided = false
        lid.contents = top ?? Self.lidImage(size: CGSize(width: W, height: W))
        lid.contentsGravity = .resizeAspect
        lid.transform = CATransform3DTranslate(
            CATransform3DMakeRotation(-.pi / 2, 1, 0, 0), 0, 0, H / 2)
        lid.borderColor = tint(Cube.top).withAlphaComponent(0.5).cgColor
        lidShade.frame = lid.bounds
        lidShade.backgroundColor = NSColor.black.cgColor
        lid.addSublayer(lidShade)
        addPlate(to: lid, slot: Cube.top)
        cube.addSublayer(lid)

        // y el fondo, que se ve al inclinar el cubo hacia arriba
        floorLid.bounds = lid.bounds
        floorLid.position = lid.position
        floorLid.backgroundColor = Theme.chromeBg.cgColor
        floorLid.borderWidth = 1
        floorLid.borderColor = lid.borderColor
        floorLid.isDoubleSided = false
        floorLid.contents = bottom ?? Self.lidImage(size: CGSize(width: W, height: W))
        floorLid.contentsGravity = .resizeAspect
        floorLid.transform = CATransform3DTranslate(
            CATransform3DMakeRotation(.pi / 2, 1, 0, 0), 0, 0, H / 2)
        floorLid.borderColor = tint(Cube.bottom).withAlphaComponent(0.5).cgColor
        floorShade.frame = floorLid.bounds
        floorShade.backgroundColor = NSColor.black.cgColor
        floorLid.addSublayer(floorShade)
        addPlate(to: floorLid, slot: Cube.bottom)
        cube.addSublayer(floorLid)
        }

        roots.frame = bounds
        roots.opacity = 0
        root.insertSublayer(roots, above: floorShadow)
        minimap.frame = bounds
        minimap.opacity = 0
        root.addSublayer(minimap)

        announceBox.cornerRadius = 12
        announceBox.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        announceBox.borderWidth = 1.5
        announceBox.opacity = 0
        announceText.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        announceText.alignmentMode = .center
        announceBox.addSublayer(announceText)
        root.addSublayer(announceBox)

        for (t, size, alpha) in [(titleLayer, CGFloat(20), CGFloat(1)),
                                  (subLayer, 13, 0.7), (hintLayer, 11, 0.45)] {
            t.alignmentMode = .center
            t.font = NSFont.monospacedSystemFont(ofSize: size, weight: size > 14 ? .bold : .regular)
            t.fontSize = size
            t.foregroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
            t.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            t.opacity = 0
            root.addSublayer(t)
        }
        hintLayer.string = L.isEN
            ? "drag or ← → ↑ ↓  ·  ↩ enter  ·  1-6 jump  ·  n name  ·  l ticket  ·  esc back"
            : "arrastra o ← → ↑ ↓  ·  ↩ entrar  ·  1-6 saltar  ·  n nombrar  ·  l ticket  ·  esc volver"
    }

    private func tint(_ slot: Int) -> NSColor {
        Cube.tints.indices.contains(slot) ? Cube.tints[slot] : Theme.accent
    }

    /// Sombra (oscurece la cara cuanto más de canto mira) y un brillo
    /// diagonal que resbala por ella al girar: sin esto el cubo era plano,
    /// seis fotos pegadas sin volumen.
    private func addLighting(to f: CALayer) -> (CALayer, CAGradientLayer) {
        let sheen = CAGradientLayer()
        sheen.frame = f.bounds
        sheen.colors = [NSColor.white.withAlphaComponent(0).cgColor,
                        NSColor.white.withAlphaComponent(0.13).cgColor,
                        NSColor.white.withAlphaComponent(0).cgColor]
        sheen.startPoint = CGPoint(x: 0, y: 1)
        sheen.endPoint = CGPoint(x: 1, y: 0)
        sheen.locations = [0.25, 0.5, 0.75]
        sheen.opacity = 0
        f.addSublayer(sheen)
        let shade = CALayer()
        shade.frame = f.bounds
        shade.backgroundColor = NSColor.black.cgColor
        shade.opacity = 0
        f.addSublayer(shade)
        return (shade, sheen)
    }

    // MARK: Chapas con el nombre

    /// Chapa con el nombre de la cara, pegada a la cara (gira con ella). Se
    /// dimensiona en proporción a la ventana para que a escala 0,55 se lea.
    private func addPlate(to host: CALayer, slot: Int) {
        guard plateBoxes[slot] == nil else { return }
        let box = CALayer()
        box.cornerRadius = 10
        box.backgroundColor = NSColor.black.withAlphaComponent(0.66).cgColor
        box.borderWidth = 2
        box.borderColor = tint(slot).withAlphaComponent(0.85).cgColor
        box.opacity = 0
        let text = CATextLayer()
        text.contentsScale = (NSScreen.main?.backingScaleFactor ?? 2) * 2   // se ve a escala: más nitidez
        text.alignmentMode = .center
        text.truncationMode = .end
        box.addSublayer(text)
        host.addSublayer(box)
        plateBoxes[slot] = box
        plateTexts[slot] = text
        plateHosts[slot] = host.bounds.size
    }

    private var plateHeight: CGFloat { min(76, max(34, faceSize.height * 0.09)) }

    func updatePlates(_ list: [Cube.Plate]) {
        plates = list
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for p in list {
            guard let box = plateBoxes[p.slot], let text = plateTexts[p.slot],
                  let host = plateHosts[p.slot] else { continue }
            let hidden = p.empty && !p.named
            box.isHidden = hidden
            if hidden { continue }
            let h = plateHeight
            let str = Self.plateString(p, size: h * 0.46)
            let w = min(host.width * 0.9, str.size().width + h * 1.1)
            box.bounds = CGRect(x: 0, y: 0, width: w, height: h)
            box.position = CGPoint(x: host.width / 2, y: host.height * 0.13 + h / 2)
            text.frame = CGRect(x: h * 0.4, y: (h - str.size().height) / 2 - 1, width: w - h * 0.8,
                                height: str.size().height + 2)
            text.string = str
            box.borderColor = (p.asking > 0 ? Theme.askLED : tint(p.slot)).withAlphaComponent(0.9).cgColor
            if p.asking > 0, box.animation(forKey: "ask") == nil {
                let a = CABasicAnimation(keyPath: "borderWidth")
                a.fromValue = 2; a.toValue = 6
                a.duration = 0.6; a.autoreverses = true; a.repeatCount = .infinity
                box.add(a, forKey: "ask")
            } else if p.asking == 0 {
                box.removeAnimation(forKey: "ask")
            }
        }
        CATransaction.commit()
        updateMinimap(force: true)
    }

    /// "● Acme · ABC-123   ● 2  ● 1": nombre con su color, el ticket si
    /// lo hay y los LEDs de lo que hacen sus terminales.
    static func plateString(_ p: Cube.Plate, size: CGFloat) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let bold = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
        let reg = NSFont.monospacedSystemFont(ofSize: size * 0.82, weight: .medium)
        let tint = Cube.tints[p.slot]
        out.append(NSAttributedString(string: "● ", attributes: [.font: bold, .foregroundColor: tint]))
        out.append(NSAttributedString(string: p.title, attributes: [
            .font: bold, .foregroundColor: NSColor.white.withAlphaComponent(p.empty ? 0.55 : 1)]))
        if let t = p.ticket, !p.title.contains(t) {
            out.append(NSAttributedString(string: "  \(t)", attributes: [.font: reg, .foregroundColor: tint]))
        }
        for (n, c) in [(p.working, Theme.workingLED), (p.waiting, Theme.doneLED), (p.asking, Theme.askLED)] where n > 0 {
            out.append(NSAttributedString(string: "  ●", attributes: [.font: reg, .foregroundColor: c]))
            out.append(NSAttributedString(string: "\(n)", attributes: [
                .font: reg, .foregroundColor: NSColor.white.withAlphaComponent(0.85)]))
        }
        return out
    }

    // MARK: El nombre de la cara de destino (giro)

    func announce(_ p: Cube.Plate) {
        let str = Self.plateString(p, size: 19)
        let sz = str.size()
        let w = sz.width + 44, h: CGFloat = 46
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        announceBox.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        announceBox.position = CGPoint(x: faceCenter.x, y: faceCenter.y + faceSize.height / 2 - 70)
        announceBox.borderColor = tint(p.slot).withAlphaComponent(0.9).cgColor
        announceText.frame = CGRect(x: 22, y: (h - sz.height) / 2 - 1, width: sz.width + 2, height: sz.height + 2)
        announceText.string = str
        CATransaction.commit()
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 0, 1, 1]
        fade.keyTimes = [0, 0.25, 0.55, 1]
        fade.duration = 0.6
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [0.8, 0.8, 1.06, 1]
        pop.keyTimes = [0, 0.25, 0.6, 1]
        pop.duration = 0.6
        announceBox.add(fade, forKey: "fade")
        announceBox.add(pop, forKey: "pop")
    }

    // MARK: Raíces (vista del cubo)

    /// Raíces que brotan de la base del cubo y se abren hacia los bordes,
    /// con savia que circula por las principales. El cubo es el rizoma: cada
    /// cara un tallo, todo conectado por debajo.
    private func growRoots(from base: CGPoint, width: CGFloat) {
        roots.sublayers?.forEach { $0.removeFromSuperlayer() }
        let paths = [CGMutablePath(), CGMutablePath(), CGMutablePath()]
        var tips: [CGPoint] = []
        var rng = SystemRandomNumberGenerator()
        func walk(_ start: CGPoint, _ angle0: CGFloat, depth: Int, len: Int) {
            var p = start, a = angle0
            paths[depth].move(to: p)
            for i in 0..<len {
                a += CGFloat.random(in: -0.32...0.32, using: &rng)
                // las raíces bajan: se corrige hacia abajo si se van al cielo
                if sin(a) > -0.15 { a -= 0.18 * (a > -.pi / 2 ? 1 : -1) }
                let step = CGFloat.random(in: 14...26, using: &rng) * (depth == 0 ? 1.15 : 0.85)
                let q = CGPoint(x: p.x + cos(a) * step, y: p.y + sin(a) * step)
                let mid = CGPoint(x: (p.x + q.x) / 2 + CGFloat.random(in: -4...4, using: &rng),
                                  y: (p.y + q.y) / 2 + CGFloat.random(in: -4...4, using: &rng))
                paths[depth].addQuadCurve(to: q, control: mid)
                p = q
                if p.y < -10 || p.x < -10 || p.x > bounds.width + 10 { break }
                if depth < 2, i > 1, CGFloat.random(in: 0...1, using: &rng) < 0.16 {
                    let side: CGFloat = Bool.random(using: &rng) ? 1 : -1
                    walk(p, a + side * CGFloat.random(in: 0.5...1.0, using: &rng), depth: depth + 1,
                         len: Int(Double(len - i) * 0.6))
                    paths[depth].move(to: p)
                }
            }
            if depth == 0 { tips.append(p) }
        }
        let n = 9
        for i in 0..<n {
            let u = CGFloat(i) / CGFloat(n - 1)            // 0...1 de izquierda a derecha
            let x = base.x + (u - 0.5) * width * 0.8
            let out = (u - 0.5) * 2                          // -1...1: las de fuera se abren
            walk(CGPoint(x: x, y: base.y), -.pi / 2 + out * 0.9, depth: 0, len: Int.random(in: 14...26, using: &rng))
        }
        let c = Theme.accent
        let widths: [CGFloat] = [2.2, 1.3, 0.8]
        let alphas: [CGFloat] = [0.5, 0.36, 0.24]
        for d in 0..<3 {
            let l = CAShapeLayer()
            l.path = paths[d]
            l.fillColor = nil
            l.strokeColor = c.withAlphaComponent(alphas[d]).cgColor
            l.lineWidth = widths[d]
            l.lineCap = .round
            l.strokeEnd = 1
            let g = CABasicAnimation(keyPath: "strokeEnd")
            g.fromValue = 0; g.toValue = 1
            g.duration = 1.3 + Double(d) * 0.45
            g.beginTime = CACurrentMediaTime() + Double(d) * 0.25
            g.fillMode = .backwards
            g.timingFunction = CAMediaTimingFunction(name: .easeOut)
            l.add(g, forKey: "grow")
            roots.addSublayer(l)
        }
        // la savia: destellos que bajan por las raíces principales
        let sap = CAShapeLayer()
        sap.path = paths[0]
        sap.fillColor = nil
        sap.strokeColor = c.withAlphaComponent(0.95).cgColor
        sap.lineWidth = 2.6
        sap.lineCap = .round
        sap.lineDashPattern = [2, 46]
        sap.opacity = 0
        let flow = CABasicAnimation(keyPath: "lineDashPhase")
        flow.fromValue = 48; flow.toValue = 0
        flow.duration = 1.1
        flow.repeatCount = .infinity
        sap.add(flow, forKey: "flow")
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 0; show.toValue = 1
        show.beginTime = CACurrentMediaTime() + 1.2
        show.duration = 0.6
        show.fillMode = .forwards
        show.isRemovedOnCompletion = false
        sap.add(show, forKey: "show")
        roots.addSublayer(sap)
        // y un nódulo en cada punta
        for t in tips where t.y > 0 {
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: 5, height: 5)
            dot.cornerRadius = 2.5
            dot.position = t
            dot.backgroundColor = c.withAlphaComponent(0.8).cgColor
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0.15; a.toValue = 0.9
            a.duration = Double.random(in: 0.9...1.6)
            a.autoreverses = true
            a.repeatCount = .infinity
            a.beginTime = CACurrentMediaTime() + 1.4
            a.fillMode = .backwards
            dot.add(a, forKey: "pulse")
            roots.addSublayer(dot)
        }
    }

    // MARK: Mapa de raíces (minimapa)

    private let miniW: CGFloat = 92, miniH: CGFloat = 46, miniGap: CGFloat = 6

    /// El cubo desplegado en cruz, arriba a la derecha: la lateral más
    /// cercana en el centro, sus vecinas a los lados, la tapa encima y el
    /// fondo debajo. Click en una celda = ir a esa cara.
    private func updateMinimap(force: Bool = false) {
        guard labels.count > Cube.bottom else { return }
        let n = Cube.wrap(nearest())
        let key = (n, nearestPitch)
        if !force, let k = miniKey, k == key { return }
        miniKey = key
        let x0 = bounds.maxX - 28 - 4 * miniW - 3 * miniGap
        let y0 = bounds.maxY - 64 - 3 * miniH - 2 * miniGap
        var rects: [Int: CGRect] = [:]
        for c in 0..<4 {
            let slot = Cube.wrap(n - 1 + c)
            rects[slot] = CGRect(x: x0 + CGFloat(c) * (miniW + miniGap), y: y0 + miniH + miniGap,
                                 width: miniW, height: miniH)
        }
        rects[Cube.top] = CGRect(x: x0 + miniW + miniGap, y: y0 + 2 * (miniH + miniGap), width: miniW, height: miniH)
        rects[Cube.bottom] = CGRect(x: x0 + miniW + miniGap, y: y0, width: miniW, height: miniH)
        miniRects = rects
        let focused = focusedSlot()
        if miniCells.isEmpty {
            let head = CATextLayer()
            head.string = L.isEN ? "ROOT MAP" : "MAPA DE RAÍCES"
            head.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
            head.fontSize = 10
            head.foregroundColor = Theme.accent.withAlphaComponent(0.8).cgColor
            head.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            head.frame = CGRect(x: x0, y: y0 + 3 * miniH + 2 * miniGap + 8, width: 4 * miniW, height: 14)
            minimap.addSublayer(head)
            for slot in 0..<Cube.slotCount {
                let box = CALayer()
                box.cornerRadius = 6
                box.borderWidth = 1
                let text = CATextLayer()
                text.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
                text.isWrapped = true
                text.alignmentMode = .center
                text.truncationMode = .end
                box.addSublayer(text)
                minimap.addSublayer(box)
                miniCells[slot] = (box, text)
            }
        }
        for (slot, cell) in miniCells {
            guard let r = rects[slot] else { continue }
            let p = plates.first { $0.slot == slot }
            let on = slot == focused
            let t = tint(slot)
            cell.box.frame = r
            cell.box.backgroundColor = t.withAlphaComponent(p?.empty == false ? (on ? 0.34 : 0.14) : 0.04).cgColor
            cell.box.borderColor = (p?.asking ?? 0 > 0 ? Theme.askLED : t).withAlphaComponent(on ? 1 : 0.55).cgColor
            cell.box.borderWidth = on ? 2 : 1
            let s = NSMutableAttributedString(string: (p?.title ?? Cube.defaultName(slot)) + "\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(p?.empty == false ? 0.95 : 0.5)])
            var any = false
            if let p {
                for (k, c) in [(p.working, Theme.workingLED), (p.waiting, Theme.doneLED), (p.asking, Theme.askLED)] where k > 0 {
                    s.append(NSAttributedString(string: "●\(k) ", attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 9, weight: .medium), .foregroundColor: c]))
                    any = true
                }
                if !any {
                    s.append(NSAttributedString(string: p.empty ? (L.isEN ? "empty" : "vacía")
                                                         : "\(p.terminals) tty", attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 9, weight: .regular),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.4)]))
                }
            }
            cell.text.string = s
            cell.text.frame = r.insetBy(dx: 4, dy: 6).offsetBy(dx: -r.minX, dy: -r.minY)
        }
    }

    /// La cara que tienes delante en la vista (lateral, tapa o fondo).
    private func focusedSlot() -> Int {
        if labels.count > Cube.bottom {
            if nearestPitch == 1 { return Cube.top }
            if nearestPitch == -1 { return Cube.bottom }
        }
        return ring[Cube.wrap(nearest())]
    }

    /// Ir a una cara concreta desde la vista: el camino más corto y dentro.
    private func jump(to slot: Int) {
        if slot == Cube.top || slot == Cube.bottom {
            animate(duration: 0.4, r: nearest().cg, pitch: slot == Cube.top ? 0.75 : -0.75) { [weak self] in
                self?.pick()
            }
            return
        }
        let cur = nearest()
        var d = slot - Cube.wrap(cur)
        if d > 2 { d -= Cube.sides }
        if d < -2 { d += Cube.sides }
        animate(duration: 0.4, r: CGFloat(cur + d), pitch: 0) { [weak self] in self?.pick() }
    }

    // MARK: Nombrar en la vista (n)

    private func beginRename() {
        guard renameField == nil else { return }
        renameSlot = focusedSlot()
        let p = plates.first { $0.slot == renameSlot }
        let f = NSTextField(frame: NSRect(x: bounds.midX - 200, y: titleLayer.frame.minY - 2, width: 400, height: 32))
        f.stringValue = p?.named == true ? p!.title : ""
        f.placeholderString = Cube.defaultName(renameSlot)
        f.font = NSFont.monospacedSystemFont(ofSize: 18, weight: .bold)
        f.alignment = .center
        f.isBordered = false
        f.drawsBackground = true
        f.backgroundColor = Theme.chromeBg
        f.textColor = .white
        f.focusRingType = .none
        f.wantsLayer = true
        f.layer?.cornerRadius = 6
        f.layer?.borderWidth = 2
        f.layer?.borderColor = tint(renameSlot).cgColor
        f.delegate = self
        addSubview(f)
        renameField = f
        titleLayer.opacity = 0
        win.makeFirstResponder(f)
    }

    private func finishRename(commit: Bool) {
        guard let f = renameField else { return }
        renameField = nil
        let text = f.stringValue
        f.removeFromSuperview()
        titleLayer.opacity = backdrop.opacity / 0.45
        win.makeFirstResponder(self)
        if commit { onRename?(renameSlot, text) }
        apply()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { finishRename(commit: true); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) { finishRename(commit: false); return true }
        return false
    }

    /// Los tres semáforos de la ventana, que la foto del contenido no trae.
    private func addTrafficLights(to f: CALayer) {
        let colors: [NSColor] = [.systemRed, .systemYellow, .systemGreen]
        for (i, c) in colors.enumerated() {
            let d = CALayer()
            d.frame = CGRect(x: 14 + CGFloat(i) * 20, y: faceSize.height - 22, width: 12, height: 12)
            d.cornerRadius = 6
            d.backgroundColor = c.withAlphaComponent(0.85).cgColor
            f.addSublayer(d)
        }
    }

    private static func emptyFace(size: CGSize) -> CGImage? {
        let img = NSImage(size: size)
        img.lockFocus()
        Theme.bg.setFill()
        NSRect(origin: .zero, size: size).fill()
        let inset = NSRect(origin: .zero, size: size).insetBy(dx: 28, dy: 28)
        let path = NSBezierPath(roundedRect: inset, xRadius: 14, yRadius: 14)
        path.lineWidth = 2
        path.setLineDash([10, 8], count: 2, phase: 0)
        Theme.accent.withAlphaComponent(0.5).setStroke()
        path.stroke()
        let plus: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 96, weight: .ultraLight),
            .foregroundColor: Theme.accent.withAlphaComponent(0.8)]
        let p = NSAttributedString(string: "+", attributes: plus)
        let ps = p.size()
        p.draw(at: NSPoint(x: (size.width - ps.width) / 2, y: size.height / 2 - ps.height / 2 + 14))
        let txt: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 15, weight: .medium),
            .foregroundColor: Theme.fg.withAlphaComponent(0.7)]
        let t = NSAttributedString(string: L.isEN ? "new Ghost" : "Ghost nuevo", attributes: txt)
        let ts = t.size()
        t.draw(at: NSPoint(x: (size.width - ts.width) / 2, y: size.height / 2 - 52))
        img.unlockFocus()
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private static func lidImage(size: CGSize) -> CGImage? {
        let img = NSImage(size: size)
        img.lockFocus()
        Theme.chromeBg.setFill()
        NSRect(origin: .zero, size: size).fill()
        Theme.accent.withAlphaComponent(0.12).setStroke()
        let step: CGFloat = 32
        var x: CGFloat = 0
        while x < size.width {
            NSBezierPath.strokeLine(from: NSPoint(x: x, y: 0), to: NSPoint(x: x, y: size.height))
            NSBezierPath.strokeLine(from: NSPoint(x: 0, y: x), to: NSPoint(x: size.width, y: x))
            x += step
        }
        let a: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: min(size.width / 7, 120), weight: .black),
            .foregroundColor: Theme.accent.withAlphaComponent(0.55)]
        let t = NSAttributedString(string: "GHOST", attributes: a)
        let ts = t.size()
        t.draw(at: NSPoint(x: (size.width - ts.width) / 2, y: (size.height - ts.height) / 2))
        img.unlockFocus()
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // MARK: Pose

    private func apply() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.bounds = bounds
        stage.position = center
        cube.position = CGPoint(x: bounds.midX, y: bounds.midY)
        var t = axis == .around ? CATransform3DMakeRotation(-r * .pi / 2, 0, 1, 0)
                                : CATransform3DMakeRotation(-r * .pi / 2, 1, 0, 0)
        t = CATransform3DConcat(t, CATransform3DMakeRotation(totalTilt, 1, 0, 0))
        t = CATransform3DConcat(t, CATransform3DMakeScale(s, s, s))
        t = CATransform3DConcat(t, CATransform3DMakeTranslation(0, 0, -depth / 2 * s))
        cube.transform = t
        let sw = faceSize.width * s * 1.5, sh = 60 * s + 30
        floorShadow.frame = CGRect(x: center.x - sw / 2, y: center.y - faceSize.height * s / 2 - sh * 0.75,
                                   width: sw, height: sh)
        let below = center.y - faceSize.height * s / 2 - 70
        titleLayer.frame = CGRect(x: 0, y: below, width: bounds.width, height: 28)
        subLayer.frame = CGRect(x: 0, y: below - 22, width: bounds.width, height: 20)
        hintLayer.frame = CGRect(x: 0, y: below - 48, width: bounds.width, height: 18)
        updateLabels()
        applyLighting()
        CATransaction.commit()
        updateMinimap()
    }

    /// Luz fija de frente y un poco de arriba: la cara que te mira, clara y
    /// con el borde encendido; las que se van de canto, a oscuras.
    private func applyLighting() {
        let tiltCos = axis == .around ? cos(totalTilt) : 1
        for k in faces.indices {
            let ang = (CGFloat(k) - r) * .pi / 2
            let facing = max(0, cos(ang) * tiltCos)
            shades[k].opacity = Float((1 - facing) * 0.72)
            let c = 0.5 - sin(ang) * 0.7
            sheens[k].locations = [c - 0.28, c, c + 0.28].map { NSNumber(value: Double($0)) }
            sheens[k].opacity = Float(facing * 0.9)
            faces[k].borderColor = tint(ring[k]).withAlphaComponent(0.2 + 0.7 * facing).cgColor
        }
        if axis == .around {
            let up = max(0, sin(totalTilt)), down = max(0, -sin(totalTilt))
            lidShade.opacity = Float((1 - up) * 0.72)
            floorShade.opacity = Float((1 - down) * 0.72)
            lid.borderColor = tint(Cube.top).withAlphaComponent(0.2 + 0.7 * up).cgColor
            floorLid.borderColor = tint(Cube.bottom).withAlphaComponent(0.2 + 0.7 * down).cgColor
        }
    }

    private func nearest() -> Int { Int((r).rounded()) }

    /// La inclinación base de la vista, más lo que se haya volcado el cubo
    /// hacia arriba (tapa de frente a 90°) o hacia abajo (fondo a -90°).
    private var totalTilt: CGFloat {
        pitch >= 0 ? tilt + pitch * (.pi / 2 - tilt) : tilt + pitch * (.pi / 2 + tilt)
    }
    private var nearestPitch: Int { Int(pitch.rounded()) }

    private func updateLabels() {
        guard !labels.isEmpty else { return }
        var i = ((nearest() % Cube.sides) + Cube.sides) % Cube.sides
        if labels.count > Cube.bottom {
            if nearestPitch == 1 { i = Cube.top } else if nearestPitch == -1 { i = Cube.bottom }
        }
        titleLayer.string = labels[i].0
        subLayer.string = labels[i].1
    }

    /// Anima la pose hacia un destino con ease-in-out (o ease-out), a 120 Hz.
    private func animate(duration: TimeInterval, easeOut: Bool = false,
                         r r1: CGFloat? = nil, s s1: CGFloat? = nil, tilt t1: CGFloat? = nil,
                         pitch p1: CGFloat? = nil,
                         center c1: CGPoint? = nil, backdrop b1: Float? = nil,
                         dip: CGFloat = 0, completion: (() -> Void)? = nil) {
        timer?.invalidate()
        // una animación explícita manda sobre el snap pendiente del scroll: si no,
        // el snap saltaba después y se cargaba esta, completion incluida
        scrollIdle?.invalidate(); scrollIdle = nil
        let r0 = r, s0 = s, t0 = tilt, p0 = pitch, c0 = center, b0 = backdrop.opacity
        let start = CACurrentMediaTime()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] tm in
            guard let self else { tm.invalidate(); return }
            let u = min(1, CGFloat((CACurrentMediaTime() - start) / duration))
            let e = easeOut ? 1 - pow(1 - u, 3) : (u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2)
            if let r1 { self.r = r0 + (r1 - r0) * e }
            let baseS = s1.map { s0 + ($0 - s0) * e } ?? s0
            self.s = baseS * (1 - dip * sin(.pi * u))
            if let t1 { self.tilt = t0 + (t1 - t0) * e }
            if let p1 { self.pitch = p0 + (p1 - p0) * e }
            if let c1 { self.center = CGPoint(x: c0.x + (c1.x - c0.x) * e, y: c0.y + (c1.y - c0.y) * e) }
            if let b1 {
                let v = b0 + (b1 - b0) * Float(e)
                self.backdrop.opacity = v
                self.floorShadow.opacity = v * 2
                for l in [self.titleLayer, self.subLayer, self.hintLayer, self.roots, self.minimap]
                    + Array(self.plateBoxes.values) { l.opacity = min(1, v / 0.45) }
                if self.renameField != nil { self.titleLayer.opacity = 0 }
            }
            self.apply()
            if u >= 1 { tm.invalidate(); self.timer = nil; completion?() }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: Ciclo de vida

    func show(above window: NSWindow, interactive: Bool = false) {
        self.interactive = interactive
        win.ignoresMouseEvents = !interactive
        win.order(.above, relativeTo: window.windowNumber)
        win.orderFrontRegardless()
        if interactive {
            win.makeKey()
            win.makeFirstResponder(self)
        }
    }

    func debugDump(to path: String) {
        guard let root = layer else { return }
        let sc: CGFloat = 1
        let w = Int(bounds.width * sc), h = Int(bounds.height * sc)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(NSColor.darkGray.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // render(in:) ignora las animaciones: se pinta el estado del modelo
        root.render(in: ctx)
        // las chapas viven en las caras (3D): se pintan sueltas debajo
        var y: CGFloat = 20
        for (_, box) in plateBoxes.sorted(by: { $0.key < $1.key }) where !box.isHidden {
            ctx.saveGState()
            ctx.translateBy(x: 20, y: y)
            box.render(in: ctx)
            ctx.restoreGState()
            y += box.bounds.height + 10
        }
        if let img = ctx.makeImage() {
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: path))
        }
    }

    func dismiss() {
        renameField?.removeFromSuperview(); renameField = nil
        timer?.invalidate(); liveTimer?.invalidate(); scrollIdle?.invalidate()
        win.orderOut(nil)
        win.contentView = nil
        // los callbacks capturan el propio overlay (ciclo de retención): sin esto
        // cada vista del cubo dejaba vivas sus fotos de caras a resolución completa
        livePlates = nil; onRename = nil; onTicket = nil; liveFace = nil
        onPick = nil; onVertical = nil; liveTop = nil; liveBottom = nil; onPickLid = nil
        roots.sublayers?.forEach { $0.removeAllAnimations() }
    }

    func animateSpin(from a: CGFloat, to b: CGFloat, completion: @escaping () -> Void) {
        r = a
        apply()
        let dur = 0.55 + 0.12 * Double(abs(b - a) - 1)
        animate(duration: dur, r: b, dip: 0.14, completion: completion)
    }

    private var overviewScale: CGFloat {
        min(0.55, (bounds.width * 0.5) / faceSize.width, (bounds.height * 0.5) / faceSize.height)
    }

    func enterOverview(at slot: CGFloat) {
        r = slot
        homeR = slot
        apply()
        let c = CGPoint(x: bounds.midX, y: bounds.midY + 40)
        pitch = startPitch
        growRoots(from: CGPoint(x: c.x, y: c.y - faceSize.height * overviewScale / 2 - 6),
                  width: faceSize.width * overviewScale)
        updateMinimap(force: true)
        animate(duration: 0.5, s: overviewScale, tilt: 0.22, pitch: startPitch * 0.75, center: c, backdrop: 0.45)
        liveTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshVisibleFaces()
        }
    }

    /// Turno del refresco: una foto por tick, rotando entre las caras visibles.
    private var refreshTurn = 0

    /// En la vista del cubo las caras siguen vivas. Cada foto es un
    /// `cacheDisplay` de la ventana entera en el hilo principal (decenas de ms
    /// a pantalla completa en Retina), así que: nada mientras arrastras, giras
    /// o haces scroll (era lo que dejaba el cubo pillado), solo las caras que
    /// de verdad se ven, y una sola por tick en vez de cuatro de golpe.
    private func refreshVisibleFaces() {
        liveTicks += 1
        if liveTicks % 4 == 0, let live = livePlates?() {
            labels = live.1
            updatePlates(live.0)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            updateLabels()
            CATransaction.commit()
        }
        guard dragStart == nil, timer == nil, scrollIdle?.isValid != true else { return }
        enum Target { case side(Int), top, bottom }
        var visible: [Target] = []
        let frac = r - floor(r)
        let base = Int(floor(r))
        if frac < 0.99 { visible.append(.side(base)) }
        if frac > 0.01 { visible.append(.side(base + 1)) }
        if totalTilt > 0.01, liveTop != nil { visible.append(.top) }
        if totalTilt < -0.01, liveBottom != nil { visible.append(.bottom) }
        guard !visible.isEmpty else { return }
        refreshTurn = (refreshTurn + 1) % visible.count
        let layer: CALayer
        let img: CGImage?
        switch visible[refreshTurn] {
        case .side(let v):
            let i = ((v % Cube.sides) + Cube.sides) % Cube.sides
            layer = faces[i]; img = liveFace?(i)
        case .top: layer = lid; img = liveTop?()
        case .bottom: layer = floorLid; img = liveBottom?()
        }
        guard let img else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.contents = img
        CATransaction.commit()
    }

    /// Sale de la vista entrando en la cara más cercana (o en `slot`).
    private func pick(_ slot: Int? = nil, then: ((Int) -> Void)? = nil) {
        guard interactive else { return }
        if renameField != nil { finishRename(commit: true) }
        interactive = false
        liveTimer?.invalidate()
        scrollIdle?.invalidate(); scrollIdle = nil
        dragStart = nil
        win.ignoresMouseEvents = true
        let target: CGFloat = slot.map { CGFloat($0) } ?? CGFloat(nearest())
        let p = slot == nil && then == nil ? nearestPitch : 0
        if p != 0 {
            // arriba o abajo: el cubo se vuelca del todo y se entra en esa cara
            animate(duration: 0.45, r: target, s: 1, tilt: 0, pitch: CGFloat(p),
                    center: faceCenter, backdrop: 0) { [weak self] in
                self?.onPickLid?(Int(target), p == 1 ? Cube.top : Cube.bottom)
            }
            return
        }
        animate(duration: 0.45, r: target, s: 1, tilt: 0, pitch: 0, center: faceCenter, backdrop: 0) { [weak self] in
            if let then { then(Int(target)) } else { self?.onPick?(Int(target)) }
        }
    }

    private func snap(after v: CGFloat = 0) {
        // con pick() saliendo de la vista, nadie puede pisarle la animación
        guard interactive else { return }
        let target = (r + v * 0.22).rounded()
        animate(duration: 0.35 + min(0.3, Double(abs(target - r)) * 0.15), easeOut: true, r: target,
                pitch: CGFloat(nearestPitch) * 0.75)
    }

    /// Vuelca el cubo: 1 enseña la cara de arriba, -1 la de abajo, 0 las laterales.
    private func tiltTo(_ p: Int) {
        animate(duration: 0.4, r: nearest().cg, pitch: CGFloat(max(-1, min(1, p))) * 0.75)
    }

    // MARK: Interacción (solo en la vista del cubo)

    override func keyDown(with event: NSEvent) {
        guard interactive else { return }
        switch event.keyCode {
        case 123: animate(duration: 0.4, r: nearest().cg - 1)           // ←
        case 124: animate(duration: 0.4, r: nearest().cg + 1)           // →
        case 36, 76, 49: pick()                                          // ↩, enter, espacio
        case 126: tiltTo(nearestPitch + 1)                               // ↑ ver arriba
        case 125: tiltTo(nearestPitch - 1)                               // ↓ ver abajo
        case 53:                                                         // esc: a donde estabas
            let home = labels.isEmpty ? nearest() : nearestHome()
            pick(home)
        case 45: beginRename()                                           // n: nombrar
        case 37: _ = onTicket?(focusedSlot())                            // l: abrir su ticket
        default:
            if let c = event.charactersIgnoringModifiers, let n = Int(c), n == 5 || n == 6,
               labels.count > Cube.bottom {
                jump(to: n == 5 ? Cube.top : Cube.bottom)
            } else if let c = event.charactersIgnoringModifiers, let n = Int(c), (1...Cube.sides).contains(n) {
                // el camino más corto hasta esa cara
                let cur = nearest()
                var d = (n - 1) - ((cur % Cube.sides) + Cube.sides) % Cube.sides
                if d > 2 { d -= Cube.sides }
                if d < -2 { d += Cube.sides }
                animate(duration: 0.4, r: CGFloat(cur + d), pitch: 0) { [weak self] in self?.pick() }
            }
        }
    }

    /// Esc vuelve a la cara de la que saliste: el giro inicial.
    private var homeR: CGFloat?
    private func nearestHome() -> Int {
        let h = Int((homeR ?? r).rounded())
        // la vuelta más corta hasta la casa
        var d = (h - nearest()) % Cube.sides
        if d > 2 { d -= Cube.sides }
        if d < -2 { d += Cube.sides }
        return nearest() + d
    }

    override func mouseDown(with event: NSEvent) {
        guard interactive else { return }
        if renameField != nil { finishRename(commit: true) }
        let at = convert(event.locationInWindow, from: nil)
        if let hit = miniRects.first(where: { $0.value.contains(at) }) {
            jump(to: hit.key)
            return
        }
        // click en el rótulo de debajo (el nombre): nombrar esa cara
        if let w = (titleLayer.string as? String).map({ CGFloat($0.count) * 12 + 60 }),
           CGRect(x: bounds.midX - w / 2, y: titleLayer.frame.minY - 4, width: w,
                  height: titleLayer.frame.height + 8).contains(at) {
            beginRename()
            return
        }
        timer?.invalidate(); timer = nil
        scrollIdle?.invalidate(); scrollIdle = nil
        dragStart = convert(event.locationInWindow, from: nil)
        dragR = r
        dragPitch = pitch
        moved = 0
        movedY = 0
        velocity = 0
        lastDrag = (dragStart!.x, event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        guard interactive, let start = dragStart else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dx = p.x - start.x
        let dy = p.y - start.y
        moved = max(moved, abs(dx))
        movedY = max(movedY, abs(dy))
        r = dragR - dx / (faceSize.width * s)
        // arrastrar hacia abajo vuelca la tapa hacia ti; hacia arriba, el fondo
        pitch = max(-1, min(1, dragPitch - dy / (faceSize.height * s * 1.2)))
        if let last = lastDrag, event.timestamp > last.t {
            let inst = -(p.x - last.x) / (faceSize.width * s) / CGFloat(event.timestamp - last.t)
            velocity = velocity * 0.6 + inst * 0.4
        }
        lastDrag = (p.x, event.timestamp)
        apply()
    }

    override func mouseUp(with event: NSEvent) {
        guard interactive, dragStart != nil else { return }
        dragStart = nil
        if moved < 4 && movedY < 4 { pick() } else { snap(after: velocity) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactive else { return }
        if event.momentumPhase != [] { return }   // nada de inercia del Magic Mouse
        timer?.invalidate(); timer = nil
        let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        r -= event.scrollingDeltaX * k / (faceSize.width * s)
        pitch = max(-1, min(1, pitch + event.scrollingDeltaY * k / (faceSize.height * s * 1.2)))
        apply()
        scrollIdle?.invalidate()
        scrollIdle = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: false) { [weak self] _ in
            self?.snap()
        }
    }
}

private extension Int {
    var cg: CGFloat { CGFloat(self) }
}
