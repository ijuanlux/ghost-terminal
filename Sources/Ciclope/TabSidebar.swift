import AppKit

// Barra lateral izquierda de pestañas: nombre (editable con doble click) +
// resumen del último comando. Click cambia, arrastrar reordena, soltar fuera
// de la sidebar recoloca o desancla.
//
// Importante: las celdas se actualizan EN SITIO cuando no cambia el número de
// pestañas; reconstruirlas en cada refresco mataba los clicks a medias.
final class TabSidebarView: NSView {
    struct Item {
        let name: String
        let subtitle: String
        let state: ActivityState
        /// Color elegido con el botón derecho (nil = el del tema).
        var color: NSColor? = nil
        /// Contexto usado por el Claude de la pestaña (0...1), nil si no hay.
        var context: Double? = nil
        /// Motivo del semáforo de producción, nil si no apunta a prod.
        var prod: String? = nil
    }

    /// Paleta de colores de pestaña: (nombre traducible, hex).
    static let tabColors: [(key: String, hex: UInt32)] = [
        ("color.red", 0xFF5C5C), ("color.orange", 0xFF9F43), ("color.yellow", 0xFFD43B),
        ("color.green", 0x3ED598), ("color.cyan", 0x3BC9DB), ("color.blue", 0x4EA1FF),
        ("color.purple", 0xB07BFF), ("color.pink", 0xFF6FB5),
    ]

    static func color(hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// Circulito de muestra para el menú.
    static func swatch(_ c: NSColor?) -> NSImage {
        NSImage(size: NSSize(width: 14, height: 14), flipped: false) { r in
            let path = NSBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5))
            if let c { c.setFill(); path.fill() }
            NSColor.secondaryLabelColor.setStroke()
            path.lineWidth = 1
            path.stroke()
            return true
        }
    }

    struct ArchivedItem {
        let id: String
        let name: String
        let subtitle: String
    }

    var onSelect: ((Int) -> Void)?
    var onCloseTab: ((Int) -> Void)?
    var onMove: ((Int, Int) -> Void)?
    var onDropBeyond: ((Int, NSPoint) -> Void)?   // soltada fuera de la sidebar
    var onDragBegan: ((Int) -> Void)?             // empieza el arrastre (para el fantasma)
    var onDragMoved: ((NSPoint) -> Void)?         // arrastre en vivo (para el hint)
    var onDragFinished: (() -> Void)?             // fin del arrastre, caiga donde caiga
    var onRename: ((Int, String) -> Void)?
    var onColor: ((Int, UInt32?) -> Void)?        // botón derecho → color (nil = quitar)
    var onToggleArchive: (() -> Void)?            // click en la barra del archivo
    var onArchiveTab: ((Int) -> Void)?            // pestaña soltada sobre el archivo
    var onRestoreArchived: ((String) -> Void)?    // click en una sesión archivada
    var onDeleteArchived: ((String) -> Void)?     // ✕ de una sesión archivada

    private var cells: [TabCell] = []
    private let cellHeight: CGFloat = 46

    // sección de archivo, anclada abajo: barra siempre visible (es el drop
    // target) y, desplegada, las sesiones congeladas encima de ella
    private var archiveBar: ArchiveBarCell?
    private var archivedCells: [ArchivedCell] = []
    private var archivedIDs: [String] = []
    private var archiveExpanded = false
    private let archiveBarHeight: CGFloat = 24
    private let archivedCellHeight: CGFloat = 36

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.chromeBg.cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(0.18).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 5
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyTheme() {
        layer?.backgroundColor = Theme.chromeBg.cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(0.18).cgColor
        archiveBar?.applyTheme()
        archivedCells.forEach { $0.applyTheme() }
    }

    func update(items: [Item], active: Int, archived: [ArchivedItem], archiveExpanded expanded: Bool) {
        // mismo número de pestañas: refrescar textos y estilo sin reconstruir
        // (apply respeta el nombre mientras se edita)
        if cells.count == items.count {
            for (i, cell) in cells.enumerated() {
                cell.apply(item: items[i], active: i == active)
            }
        } else {
            // cambió el número de pestañas: la reconstrucción manda incluso con
            // un rename a medias; saltarse el update dejaba la sidebar
            // desincronizada (pestañas sin celda ni ✕, cierres al índice equivocado)
            cells.forEach { $0.cancelEditing() }
            cells.forEach { $0.removeFromSuperview() }
            cells = []
            for (i, item) in items.enumerated() {
                let cell = TabCell(index: i, item: item, active: i == active)
                cell.onClick = { [weak self] in self?.onSelect?(i) }
                cell.onClose = { [weak self] in self?.onCloseTab?(i) }
                cell.onRename = { [weak self] name in self?.onRename?(i, name) }
                cell.onColor = { [weak self] hex in self?.onColor?(i, hex) }
                cell.onDragBegan = { [weak self] in self?.onDragBegan?(i) }
                cell.onDragMoved = { [weak self] screenPoint in
                    self?.dragHover(screenPoint)
                    self?.onDragMoved?(screenPoint)
                }
                cell.onDragEnded = { [weak self] screenPoint in
                    self?.handleDrop(from: i, screenPoint: screenPoint)
                }
                addSubview(cell)
                cells.append(cell)
            }
        }
        updateArchive(archived, expanded: expanded)
        layoutCells()
    }

    /// Refresca la sección de archivo; solo reconstruye las celdas si cambió
    /// la lista o el plegado (reconstruir en cada refresco mata los clicks).
    private func updateArchive(_ archived: [ArchivedItem], expanded: Bool) {
        if archiveBar == nil {
            let bar = ArchiveBarCell()
            bar.onClick = { [weak self] in self?.onToggleArchive?() }
            addSubview(bar)
            archiveBar = bar
        }
        archiveBar?.apply(count: archived.count, expanded: expanded)

        let ids = archived.map { $0.id }
        if ids != archivedIDs || expanded != archiveExpanded {
            archivedCells.forEach { $0.removeFromSuperview() }
            archivedCells = (expanded ? archived : []).map { item in
                let cell = ArchivedCell(item: item)
                cell.onRestore = { [weak self] in self?.onRestoreArchived?(item.id) }
                cell.onDelete = { [weak self] in self?.onDeleteArchived?(item.id) }
                addSubview(cell)
                return cell
            }
            archivedIDs = ids
            archiveExpanded = expanded
        }
    }

    override func layout() {
        super.layout()
        layoutCells()
    }

    private func layoutCells() {
        for (i, cell) in cells.enumerated() {
            cell.frame = NSRect(x: 3, y: bounds.height - CGFloat(i + 1) * cellHeight - 4,
                                width: bounds.width - 6, height: cellHeight - 4)
        }
        archiveBar?.frame = NSRect(x: 3, y: 4, width: bounds.width - 6, height: archiveBarHeight)
        // desplegado: las archivadas crecen desde la barra hacia arriba,
        // la primera de la lista queda arriba del todo
        for (i, cell) in archivedCells.enumerated() {
            let fromBottom = archivedCells.count - 1 - i
            cell.frame = NSRect(x: 3, y: 8 + archiveBarHeight + CGFloat(fromBottom) * archivedCellHeight,
                                width: bounds.width - 6, height: archivedCellHeight - 3)
        }
    }

    // MARK: - Apoyo para la animación de archivado (vuelo de pestañas)

    /// Foto de una vista tal y como se pinta ahora + su marco en coordenadas
    /// de la ventana. Punto de partida/destino de los vuelos de archivado.
    private static func snapshot(of view: NSView) -> (image: NSImage, windowFrame: NSRect)? {
        guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let img = NSImage(size: view.bounds.size)
        img.addRepresentation(rep)
        return (img, view.convert(view.bounds, to: nil))
    }

    /// Marco de la barra de archivo en coordenadas de la ventana (destino del
    /// vuelo al archivar); nil si aún no está en pantalla.
    var archiveBarWindowFrame: NSRect? {
        guard let bar = archiveBar, bar.window != nil else { return nil }
        return bar.convert(bar.bounds, to: nil)
    }

    /// Marco de la celda de la pestaña i en coordenadas de la ventana (donde
    /// se engancha la cadena del fantasma); nil si no se ve.
    func cellWindowFrame(_ i: Int) -> NSRect? {
        guard cells.indices.contains(i), window != nil, !isHiddenOrHasHiddenAncestor else { return nil }
        return cells[i].convert(cells[i].bounds, to: nil)
    }

    /// Pestaña cuya celda está bajo un punto de la ventana.
    func cellIndex(atWindowPoint p: NSPoint) -> Int? {
        cells.indices.first { cellWindowFrame($0)?.contains(p) == true }
    }

    /// Foto de la celda de la pestaña i (origen del vuelo cuando se archiva
    /// una pestaña que no está a la vista en el contenedor principal).
    func tabCellSnapshot(_ i: Int) -> (image: NSImage, windowFrame: NSRect)? {
        guard cells.indices.contains(i) else { return nil }
        return Self.snapshot(of: cells[i])
    }

    /// Foto de la celda archivada con ese id (origen del vuelo al restaurar).
    func archivedCellSnapshot(id: String) -> (image: NSImage, windowFrame: NSRect)? {
        guard let idx = archivedIDs.firstIndex(of: id),
              archivedCells.indices.contains(idx) else { return nil }
        return Self.snapshot(of: archivedCells[idx])
    }

    /// Destello de la barra de archivo cuando una pestaña aterriza en ella.
    func flashArchiveBar() {
        guard let layer = archiveBar?.layer else { return }
        let flash = CABasicAnimation(keyPath: "backgroundColor")
        flash.fromValue = Theme.accent.withAlphaComponent(0.5).cgColor
        flash.toValue = Theme.accent.withAlphaComponent(0.06).cgColor
        flash.duration = 0.45
        layer.add(flash, forKey: "flash")
    }

    // MARK: - Arrastre en vivo

    /// Ilumina la barra del archivo mientras una pestaña la sobrevuela, para
    /// que se vea que es un sitio donde soltar. Mismo hit-test que handleDrop.
    private var archiveHovered = false
    private func dragHover(_ screenPoint: NSPoint) {
        let over = pointOverArchiveBar(screenPoint)
        if over != archiveHovered {
            archiveHovered = over
            archiveBar?.setDropTarget(over)
        }
    }

    private func endDragHover() {
        if archiveHovered {
            archiveHovered = false
            archiveBar?.setDropTarget(false)
        }
    }

    private func pointOverArchiveBar(_ screenPoint: NSPoint) -> Bool {
        guard let window, let bar = archiveBar, window.frame.contains(screenPoint) else { return false }
        let local = convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        return bar.frame.insetBy(dx: 0, dy: -10).contains(local)
    }

    private func handleDrop(from: Int, screenPoint: NSPoint) {
        endDragHover()
        onDragFinished?()
        guard let window else { return }
        if window.frame.contains(screenPoint) {
            let local = convert(window.convertPoint(fromScreen: screenPoint), from: nil)
            // sobre la barra del archivo (con margen): congelar la pestaña
            if let bar = archiveBar, bar.frame.insetBy(dx: 0, dy: -10).contains(local) {
                onArchiveTab?(from)
                return
            }
            if bounds.insetBy(dx: -20, dy: -20).contains(local) {
                // dentro de la sidebar: reordenar
                let target = max(0, min(cells.count - 1, Int((bounds.height - local.y - 4) / cellHeight)))
                if target != from { onMove?(from, target) }
                return
            }
        }
        // fuera de la sidebar: el controlador decide (división central, docks o ventana)
        onDropBeyond?(from, screenPoint)
    }
}

// ✕ de cierre de celda: más grande que un NSButton pelado, con hover rojo para
// que se vea que está ahí y zona de click generosa (18x18). El estilo se
// reaplica en applyIdleStyle para sobrevivir a los cambios de tema.
private final class CloseButton: NSButton {
    init(target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        title = "✕"
        self.target = target
        self.action = action
        isBordered = false
        font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        wantsLayer = true
        layer?.cornerRadius = 3
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 18),
            heightAnchor.constraint(equalToConstant: 18),
        ])
        applyIdleStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyIdleStyle() {
        layer?.backgroundColor = NSColor.clear.cgColor
        contentTintColor = Theme.dimFg.withAlphaComponent(0.85)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = Theme.danger.withAlphaComponent(0.30).cgColor
        contentTintColor = Theme.fg
    }

    override func mouseExited(with event: NSEvent) { applyIdleStyle() }
}

private final class TabCell: NSView, NSTextFieldDelegate {
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var onRename: ((String) -> Void)?
    var onColor: ((UInt32?) -> Void)?
    var onDragBegan: (() -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: ((NSPoint) -> Void)?
    private(set) var isEditing = false

    private var dragging = false
    private var downPoint: NSPoint = .zero
    private var active: Bool

    private let bar = NSView()
    private let num = NSTextField(labelWithString: "")
    private let nameField = NSTextField(labelWithString: "")
    private let sub = NSTextField(labelWithString: "")
    private var close: CloseButton!
    private let dot = ActivityDot()
    /// Barrita de contexto de Claude, abajo de la celda.
    private let ctxTrack = NSView()
    private let ctxFill = NSView()

    init(index: Int, item: TabSidebarView.Item, active: Bool) {
        self.active = active
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4

        bar.wantsLayer = true
        bar.layer?.cornerRadius = 1
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)

        num.stringValue = "\(index + 1)"
        num.font = Theme.font(size: 9)
        num.translatesAutoresizingMaskIntoConstraints = false
        addSubview(num)

        nameField.font = Theme.font(size: 11)
        nameField.lineBreakMode = .byTruncatingTail
        nameField.delegate = self
        nameField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameField)

        sub.font = Theme.font(size: 9)
        sub.lineBreakMode = .byTruncatingTail
        sub.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sub)

        close = CloseButton(target: self, action: #selector(closeTapped))
        addSubview(close)

        // LED de actividad bajo la ✕: ámbar parpadeando = claude trabajando,
        // verde = terminó y te espera, azul = quieto pero con un script suyo
        // corriendo por debajo
        addSubview(dot)

        for v in [ctxTrack, ctxFill] {
            v.wantsLayer = true
            v.layer?.cornerRadius = 1
            v.isHidden = true
            addSubview(v)
        }

        NSLayoutConstraint.activate([
            dot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            dot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 2),
            bar.heightAnchor.constraint(equalTo: heightAnchor, constant: -12),
            num.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            num.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            nameField.leadingAnchor.constraint(equalTo: num.trailingAnchor, constant: 6),
            nameField.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            nameField.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -4),
            sub.leadingAnchor.constraint(equalTo: num.trailingAnchor, constant: 6),
            sub.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 2),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -2),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            close.topAnchor.constraint(equalTo: topAnchor, constant: 4),
        ])

        apply(item: item, active: active)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Refresca contenido y estilo sin reconstruir la celda (los clicks sobreviven).
    func apply(item: TabSidebarView.Item, active: Bool) {
        self.active = active
        if !isEditing { nameField.stringValue = item.name }
        sub.stringValue = item.subtitle
        dot.set(item.state)
        applyContext(item.context)
        toolTip = item.prod.map { "PROD · \($0)" }
        if let c = item.color {
            // con color propio la pestaña se reconoce aunque no esté activa
            layer?.backgroundColor = c.withAlphaComponent(active ? 0.24 : 0.11).cgColor
            bar.layer?.backgroundColor = c.withAlphaComponent(active ? 1 : 0.75).cgColor
            num.textColor = c
        } else {
            layer?.backgroundColor = active ? Theme.accent.withAlphaComponent(0.10).cgColor : NSColor.clear.cgColor
            bar.layer?.backgroundColor = active ? Theme.accent.cgColor : NSColor.clear.cgColor
            num.textColor = active ? Theme.accent : Theme.dimFg.withAlphaComponent(0.6)
        }
        nameField.textColor = active ? Theme.fg : Theme.dimFg
        sub.textColor = Theme.dimFg.withAlphaComponent(active ? 0.9 : 0.55)
        // semáforo de producción: borde rojo y número en rojo, mande el color que mande
        layer?.borderWidth = item.prod == nil ? 0 : 1.5
        layer?.borderColor = Theme.prodRed.cgColor
        if item.prod != nil { num.textColor = Theme.prodRed }
        close.applyIdleStyle()
    }

    /// Verde hasta el 50 %, ámbar hasta el 70 %, rojo después (el compact
    /// automático anda por el final).
    private func applyContext(_ f: Double?) {
        guard let f else { ctxTrack.isHidden = true; ctxFill.isHidden = true; return }
        ctxTrack.isHidden = false
        ctxFill.isHidden = false
        let x: CGFloat = 26, y: CGFloat = 3, w = max(0, bounds.width - x - 30)
        ctxTrack.frame = NSRect(x: x, y: y, width: w, height: 2)
        ctxFill.frame = NSRect(x: x, y: y, width: max(2, w * CGFloat(f)), height: 2)
        ctxTrack.layer?.backgroundColor = Theme.dimFg.withAlphaComponent(0.18).cgColor
        let c = f < 0.5 ? Theme.doneLED : f < 0.7 ? Theme.workingLED : Theme.errorLED
        ctxFill.layer?.backgroundColor = c.cgColor
        lastContext = f
    }

    private var lastContext: Double?

    override func layout() {
        super.layout()
        if let f = lastContext { applyContext(f) }
    }

    /// Corta un rename a medias SIN disparar onRename (para reconstrucciones):
    /// se apaga isEditing antes de soltar el first responder para que
    /// controlTextDidEndEditing no cuele un rename fantasma.
    func cancelEditing() {
        guard isEditing else { return }
        isEditing = false
        nameField.isEditable = false
        nameField.isBordered = false
        nameField.drawsBackground = false
        if nameField.currentEditor() != nil { window?.makeFirstResponder(nil) }
    }

    @objc private func closeTapped() { onClose?() }

    // MARK: - Botón derecho: color y renombrar

    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu()
        m.addItem(withTitle: L.t("tab.color"), action: nil, keyEquivalent: "").isEnabled = false
        for c in TabSidebarView.tabColors {
            let item = ClosureMenuItem(title: L.t(c.key)) { [weak self] in self?.onColor?(c.hex) }
            item.image = TabSidebarView.swatch(TabSidebarView.color(hex: c.hex))
            m.addItem(item)
        }
        let none = ClosureMenuItem(title: L.t("color.none")) { [weak self] in self?.onColor?(nil) }
        none.image = TabSidebarView.swatch(nil)
        m.addItem(none)
        m.addItem(.separator())
        m.addItem(ClosureMenuItem(title: L.t("tab.rename")) { [weak self] in self?.beginEditing() })
        return m
    }

    // MARK: - Renombrar (doble click)

    private func beginEditing() {
        isEditing = true
        nameField.isEditable = true
        nameField.isBordered = true
        nameField.drawsBackground = true
        nameField.backgroundColor = NSColor.black
        nameField.textColor = Theme.fg
        window?.makeFirstResponder(nameField)
        nameField.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard isEditing else { return }
        isEditing = false
        nameField.isEditable = false
        nameField.isBordered = false
        nameField.drawsBackground = false
        onRename?(nameField.stringValue.trimmingCharacters(in: .whitespaces))
    }

    // MARK: - Ratón (umbral de 5px para distinguir click de arrastre)

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            beginEditing()
            return
        }
        dragging = false
        downPoint = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isEditing else { return }
        let p = event.locationInWindow
        if !dragging && hypot(p.x - downPoint.x, p.y - downPoint.y) < 5 { return }
        if !dragging {
            dragging = true
            alphaValue = 0.35
            onDragBegan?()
        }
        onDragMoved?(NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        alphaValue = 1
        guard !isEditing else { return }
        if dragging {
            onDragEnded?(NSEvent.mouseLocation)
        } else if event.clickCount == 1 {
            onClick?()
        }
        dragging = false
    }
}

// Barra del archivo, abajo del todo de la sidebar: muestra el contador, hace
// de drop target para congelar pestañas y con un click despliega/pliega.
private final class ArchiveBarCell: NSView {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        toolTip = L.t("archive.tip")
        label.font = Theme.font(size: 10)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
        ])
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(count: Int, expanded: Bool) {
        let chevron = expanded ? "▾" : "▸"
        label.stringValue = "\(chevron) 🗃 \(L.t("archive.title"))" + (count > 0 ? " (\(count))" : "")
        label.textColor = count > 0 ? Theme.dimFg : Theme.dimFg.withAlphaComponent(0.5)
    }

    func applyTheme() {
        layer?.backgroundColor = Theme.accent.withAlphaComponent(0.06).cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(0.25).cgColor
        layer?.borderWidth = 1
    }

    /// Encendida mientras una pestaña arrastrada la sobrevuela: "suéltala aquí".
    func setDropTarget(_ on: Bool) {
        layer?.backgroundColor = Theme.accent.withAlphaComponent(on ? 0.30 : 0.06).cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(on ? 1.0 : 0.25).cgColor
        layer?.borderWidth = on ? 1.5 : 1
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

// Una sesión congelada en el archivo: click restaura, ✕ la borra del archivo.
private final class ArchivedCell: NSView {
    var onRestore: (() -> Void)?
    var onDelete: (() -> Void)?
    private let nameLabel = NSTextField(labelWithString: "")
    private let sub = NSTextField(labelWithString: "")

    init(item: TabSidebarView.ArchivedItem) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        toolTip = L.t("archive.cell.tip")

        nameLabel.stringValue = "👻 " + item.name
        nameLabel.font = Theme.font(size: 10)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)

        sub.stringValue = item.subtitle
        sub.font = Theme.font(size: 8)
        sub.lineBreakMode = .byTruncatingTail
        sub.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sub)

        let close = NSButton(title: "✕", target: self, action: #selector(deleteTapped))
        close.isBordered = false
        close.font = NSFont.systemFont(ofSize: 9)
        close.contentTintColor = Theme.dimFg.withAlphaComponent(0.7)
        close.translatesAutoresizingMaskIntoConstraints = false
        addSubview(close)

        NSLayoutConstraint.activate([
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            nameLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -4),
            sub.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            sub.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 1),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            close.topAnchor.constraint(equalTo: topAnchor, constant: 4),
        ])
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyTheme() {
        layer?.backgroundColor = Theme.chromeBg.cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(0.15).cgColor
        layer?.borderWidth = 1
        nameLabel.textColor = Theme.dimFg
        sub.textColor = Theme.dimFg.withAlphaComponent(0.55)
    }

    @objc private func deleteTapped() { onDelete?() }

    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 1, bounds.contains(convert(event.locationInWindow, from: nil)) {
            onRestore?()
        }
    }
}
