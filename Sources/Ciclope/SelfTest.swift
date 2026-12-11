import AppKit

// CICLOPE_TEST_EXTRAS=1: pruebas sin interfaz de lo nuevo (semáforo, enlaces,
// hitos, guardián de pantallas, transcript de Claude). Imprime y sale.
@MainActor
enum SelfTest {
    static func run() -> Never {
        var fails = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "OK  " : "FAIL") \(name)\(detail.isEmpty ? "" : "  → \(detail)")")
            if !ok { fails += 1 }
        }
        // semáforo
        for (t, want) in [("aws s3 ls --profile acme-production", true), ("ssh prod-db", true),
                          ("cd live/prod/eks", true), ("kafka producer", false), ("product list", false),
                          ("PROD_DB=1 make", true), ("reproduce", false), ("x_production.tfvars", true)] {
            check("prod \"\(t)\"", ProdGuard.matches(t) == want)
        }
        // enlaces
        UserDefaults.standard.set("https://example.test/issue/{key}", forKey: "ghost.ticketURL")
        let cases: [(String, Int, String?)] = [
            ("see ABC-1234 now", 6, "https://example.test/issue/ABC-1234"),
            ("charset UTF-8 ok", 9, nil),
            ("role arn:aws:iam::123456789012:role/deploy here", 10,
             "https://console.aws.amazon.com/go/view?arn=arn%3Aaws%3Aiam%3A%3A123456789012%3Arole%2Fdeploy"),
            ("PR acme-corp/widgets#312 merged", 8, "https://github.com/acme-corp/widgets/pull/312"),
            ("open https://github.com/a/b#12 x", 20, nil),
            ("CVE-2024-3094 xz", 3, "https://nvd.nist.gov/vuln/detail/CVE-2024-3094"),
            ("edit Package.swift:12", 8, "file://" + FileManager.default.currentDirectoryPath + "/Package.swift"),
        ]
        for (line, col, want) in cases {
            let got = SmartLink.url(in: line, col: col, cwd: FileManager.default.currentDirectoryPath)?.absoluteString
            check("link \"\(line)\"@\(col)", got == want, got ?? "nil")
        }
        UserDefaults.standard.removeObject(forKey: "ghost.ticketURL")
        // hitos
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let table = Milestones.table([.init(at: t0, text: "inicio"), .init(at: t0 + 754, text: "servicios"),
                                      .init(at: t0 + 4000, text: "BD | ok")])
        print(table)
        check("hitos tabla", table.contains("12 min") && table.contains("54 min") && table.contains("BD / ok"))
        // ANSI
        check("stripANSI", TerminalSession.stripANSI("\u{1B}[31mrojo\u{1B}[0m 10%\r50%\r100%\nfin") == "100%\nfin",
              TerminalSession.stripANSI("\u{1B}[31mrojo\u{1B}[0m 10%\r50%\r100%\nfin"))
        check("backspace", TerminalSession.stripANSI("s\u{08}sleep 2") == "sleep 2", TerminalSession.stripANSI("s\u{08}sleep 2"))
        // pantallas: una ventana en una pantalla que no existe vuelve a la principal
        let main = NSScreen.main!.visibleFrame
        let lost = NSRect(x: main.maxX + 3000, y: main.minY, width: 900, height: 600)
        check("screen lost", ScreenGuard.isLost(lost))
        let back = ScreenGuard.onScreen(lost)
        check("screen rescue", !ScreenGuard.isLost(back) && main.contains(back), "\(back)")
        let big = NSRect(x: main.maxX + 10, y: 0, width: 5000, height: 4000)
        let fitted = ScreenGuard.onScreen(big)
        check("screen fit size", fitted.width <= main.width && fitted.height <= main.height, "\(fitted)")
        check("screen ok stays", ScreenGuard.onScreen(main.insetBy(dx: 50, dy: 50)) == main.insetBy(dx: 50, dy: 50))
        // transcript: el Claude vivo más reciente
        if let (pid, info) = ClaudeTracker.shared.debugLatest() {
            check("claude transcript", info.contextTokens > 0 && !info.model.isEmpty,
                  "pid \(pid) \(info.contextLabel) files=\(info.touchedFiles.count) bash=\(info.recentCommands.count) name=\(info.name)")
        } else {
            check("claude transcript", false, "no live claude found")
        }
        print(fails == 0 ? "ALL OK" : "\(fails) FAILED")
        fflush(stdout)
        exit(fails == 0 ? 0 : 1)
    }
}
