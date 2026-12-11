import AppKit

// Ventana de Ajustes (⌘,): idioma, tema, fuente, banner y resúmenes de IA.
// Todo aplica en caliente y persiste en UserDefaults.
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private var languagePopup: NSPopUpButton!
    private var themePopup: NSPopUpButton!
    private var fontStepper: NSStepper!
    private var fontLabel: NSTextField!
    private var scrollPopup: NSPopUpButton!
    private var bannerCheck: NSButton!
    private var introCheck: NSButton!
    private var mirrorCheck: NSButton!
    private var alertsCheck: NSButton!
    private var pulseCheck: NSButton!
    private var statusField: NSTextField!

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.center()
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        buildUI()   // reconstruir con el idioma/estado actual
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildUI() {
        guard let window else { return }
        window.title = L.t("settings.title")

        let grid = NSGridView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 14
        grid.columnSpacing = 12

        // Idioma
        languagePopup = NSPopUpButton()
        languagePopup.addItems(withTitles: ["Español", "English"])
        languagePopup.selectItem(at: Prefs.language == "en" ? 1 : 0)
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged)
        grid.addRow(with: [label(L.t("settings.language")), languagePopup])

        // Tema
        themePopup = NSPopUpButton()
        themePopup.addItems(withTitles: Theme.all.map { $0.name })
        themePopup.selectItem(withTitle: Theme.current.name)
        themePopup.target = self
        themePopup.action = #selector(themeChanged)
        grid.addRow(with: [label(L.t("settings.theme")), themePopup])

        // Fuente
        let fontRow = NSStackView()
        fontRow.orientation = .horizontal
        fontRow.spacing = 8
        fontLabel = label("\(Int(Prefs.fontSize)) pt")
        fontStepper = NSStepper()
        fontStepper.minValue = 9
        fontStepper.maxValue = 28
        fontStepper.increment = 1
        fontStepper.integerValue = Int(Prefs.fontSize)
        fontStepper.target = self
        fontStepper.action = #selector(fontChanged)
        fontRow.addArrangedSubview(fontLabel)
        fontRow.addArrangedSubview(fontStepper)
        grid.addRow(with: [label(L.t("settings.fontSize")), fontRow])

        // Velocidad de scroll (rueda, barra y palanca)
        scrollPopup = NSPopUpButton()
        scrollPopup.addItems(withTitles: Prefs.scrollSpeedOptions.map { L.t($0.key) })
        let current = Prefs.scrollSpeed
        let nearest = Prefs.scrollSpeedOptions.enumerated().min {
            abs($0.element.value - current) < abs($1.element.value - current)
        }?.offset ?? 1
        scrollPopup.selectItem(at: nearest)
        scrollPopup.target = self
        scrollPopup.action = #selector(scrollSpeedChanged)
        grid.addRow(with: [label(L.t("settings.scrollSpeed")), scrollPopup])

        // Banner
        bannerCheck = NSButton(checkboxWithTitle: L.t("settings.banner"),
                               target: self, action: #selector(bannerChanged))
        bannerCheck.state = Prefs.showBanner ? .on : .off
        grid.addRow(with: [NSGridCell.emptyContentView, bannerCheck])

        introCheck = NSButton(checkboxWithTitle: L.t("settings.intro"),
                              target: self, action: #selector(introChanged))
        introCheck.state = Prefs.showIntro ? .on : .off
        grid.addRow(with: [NSGridCell.emptyContentView, introCheck])

        // Lo que hace Ghost ahora
        mirrorCheck = NSButton(checkboxWithTitle: L.t("settings.ghostMirrors"),
                               target: self, action: #selector(mirrorChanged))
        mirrorCheck.state = Prefs.ghostMirrors ? .on : .off
        grid.addRow(with: [NSGridCell.emptyContentView, mirrorCheck])

        alertsCheck = NSButton(checkboxWithTitle: L.t("settings.alerts"),
                               target: self, action: #selector(alertsChanged))
        alertsCheck.state = Prefs.desktopAlerts ? .on : .off
        grid.addRow(with: [NSGridCell.emptyContentView, alertsCheck])

        pulseCheck = NSButton(checkboxWithTitle: L.t("settings.pulse"),
                              target: self, action: #selector(pulseChanged))
        pulseCheck.state = Prefs.systemPulse ? .on : .off
        grid.addRow(with: [NSGridCell.emptyContentView, pulseCheck])

        // Comando de estado del fantasma de escritorio
        statusField = NSTextField(string: Prefs.statusCommand)
        statusField.placeholderString = L.t("settings.statusCmdHint")
        statusField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        statusField.target = self
        statusField.action = #selector(statusChanged)
        statusField.widthAnchor.constraint(equalToConstant: 250).isActive = true
        grid.addRow(with: [label(L.t("settings.statusCmd")), statusField])

        let content = NSView(frame: window.contentLayoutRect)
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -28),
        ])
        window.contentView = content
    }

    private func label(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 13)
        return l
    }

    // MARK: - Acciones

    @objc private func languageChanged() {
        Prefs.language = languagePopup.indexOfSelectedItem == 1 ? "en" : "es"
        (NSApp.delegate as? AppDelegate)?.buildMenu()
        buildUI()
    }

    @objc private func themeChanged() {
        guard let name = themePopup.titleOfSelectedItem else { return }
        (NSApp.delegate as? AppDelegate)?.applyThemeNamed(name)
    }

    @objc private func fontChanged() {
        Prefs.fontSize = CGFloat(fontStepper.integerValue)
        fontLabel.stringValue = "\(fontStepper.integerValue) pt"
        (NSApp.delegate as? AppDelegate)?.applyFontSizeEverywhere()
    }

    @objc private func scrollSpeedChanged() {
        let i = scrollPopup.indexOfSelectedItem
        guard Prefs.scrollSpeedOptions.indices.contains(i) else { return }
        Prefs.scrollSpeed = Prefs.scrollSpeedOptions[i].value
    }

    @objc private func bannerChanged() {
        Prefs.showBanner = bannerCheck.state == .on
    }

    @objc private func introChanged() {
        Prefs.showIntro = introCheck.state == .on
    }

    @objc private func mirrorChanged() {
        Prefs.ghostMirrors = mirrorCheck.state == .on
    }

    @objc private func alertsChanged() {
        Prefs.desktopAlerts = alertsCheck.state == .on
        if !Prefs.desktopAlerts { GhostAlertCenter.shared.dismiss() }
    }

    @objc private func pulseChanged() {
        Prefs.systemPulse = pulseCheck.state == .on
        if Prefs.systemPulse { SystemPulse.shared.start() } else { SystemPulse.shared.stop() }
    }

    @objc private func statusChanged() {
        Prefs.statusCommand = statusField.stringValue.trimmingCharacters(in: .whitespaces)
        StatusSource.shared.start()
    }
}
