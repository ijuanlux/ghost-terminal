import AppKit
import WebKit

// Panel de navegador integrado (⌘B): WKWebView con barra estilo Ghost
// (atrás/adelante, campo de URL, ✕). Se acopla al split derecho como un
// panel más: terminal a un lado, web al otro.
final class BrowserPane: NSView, WKNavigationDelegate, WKUIDelegate, NSTextFieldDelegate {
    var onCloseRequested: ((BrowserPane) -> Void)?

    private let webView: WKWebView
    private let bar = NSView()
    private let backButton = NSButton(title: "‹", target: nil, action: nil)
    private let fwdButton = NSButton(title: "›", target: nil, action: nil)
    private let urlField = NSTextField()
    private let closeButton = NSButton(title: "✕", target: nil, action: nil)

    override init(frame: NSRect) {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        webView = WKWebView(frame: .zero, configuration: config)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.bg.cgColor

        bar.wantsLayer = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)

        for (btn, action) in [(backButton, #selector(goBack)), (fwdButton, #selector(goForward)),
                              (closeButton, #selector(closeTapped))] {
            btn.isBordered = false
            btn.font = NSFont.systemFont(ofSize: btn === closeButton ? 13 : 16, weight: .medium)
            btn.target = self
            btn.action = action
            btn.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(btn)
        }

        urlField.font = Theme.font(size: 11)
        urlField.placeholderString = "url…"
        urlField.isBordered = false
        urlField.drawsBackground = true
        urlField.wantsLayer = true
        urlField.layer?.cornerRadius = 4
        urlField.focusRingType = .none
        urlField.delegate = self
        urlField.target = self
        urlField.action = #selector(urlEntered)
        urlField.lineBreakMode = .byTruncatingTail
        urlField.cell?.sendsActionOnEndEditing = false
        urlField.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(urlField)

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 26),
            backButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 6),
            backButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 18),
            fwdButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 2),
            fwdButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            fwdButton.widthAnchor.constraint(equalToConstant: 18),
            urlField.leadingAnchor.constraint(equalTo: fwdButton.trailingAnchor, constant: 6),
            urlField.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            urlField.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),
            urlField.heightAnchor.constraint(equalToConstant: 18),
            closeButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            webView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyTheme() {
        layer?.backgroundColor = Theme.bg.cgColor
        bar.layer?.backgroundColor = Theme.chromeBg.cgColor
        urlField.backgroundColor = Theme.bg
        urlField.textColor = Theme.fg
        backButton.contentTintColor = Theme.dimFg
        fwdButton.contentTintColor = Theme.dimFg
        closeButton.contentTintColor = Theme.dimFg
    }

    /// Deja el cursor listo en la barra de URL (al abrir con ⌘B).
    func focusURLBar() {
        window?.makeFirstResponder(urlField)
    }

    /// Carga lo tecleado: URL directa si lo parece, búsqueda si no.
    @objc private func urlEntered() {
        let text = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        load(text)
        window?.makeFirstResponder(webView)
    }

    func load(_ text: String) {
        let url: URL?
        if text.contains("://") {
            url = URL(string: text)
        } else if text.contains(".") && !text.contains(" ") {
            url = URL(string: "https://" + text)
        } else {
            let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            url = URL(string: "https://www.google.com/search?q=" + q)
        }
        if let url { webView.load(URLRequest(url: url)) }
    }

    @objc private func goBack() { webView.goBack() }
    @objc private func goForward() { webView.goForward() }
    @objc private func closeTapped() { onCloseRequested?(self) }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url { urlField.stringValue = url.absoluteString }
        backButton.contentTintColor = webView.canGoBack ? Theme.fg : Theme.dimFg.withAlphaComponent(0.4)
        fwdButton.contentTintColor = webView.canGoForward ? Theme.fg : Theme.dimFg.withAlphaComponent(0.4)
    }

    // target=_blank y popups: se cargan en el mismo webview, sin ventanas nuevas
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }
}
