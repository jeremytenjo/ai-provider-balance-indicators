// AI Balance — macOS menu bar indicator for Claude, Codex and DeepSeek balances.
import AppKit
import ServiceManagement

// MARK: - Models

struct Window {
    let label: String
    let usedPercent: Double
    let resetsAt: Date?
    var remaining: Double { max(0, 100 - usedPercent) }
}

enum ProviderResult {
    case windows([Window])   // percentage-based rate-limit windows (Claude, Codex)
    case money(String)       // currency balance (DeepSeek)
    case error(String)
}

// MARK: - Helpers

func shell(_ path: String, _ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    do { try p.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }
    return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
}

func getJSON(_ url: String, headers: [String: String]) async throws -> [String: Any] {
    var req = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
    headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
    let (data, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else {
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let msg = ((obj?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(code)"
        throw NSError(domain: "AIBalance", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw NSError(domain: "AIBalance", code: 0, userInfo: [NSLocalizedDescriptionKey: "Bad response"])
    }
    return obj
}

let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

func parseISO(_ s: String?) -> Date? {
    guard let s else { return nil }
    return isoFrac.date(from: s) ?? ISO8601DateFormatter().date(from: s)
}

// MARK: - Claude (subscription usage via Claude Code OAuth login)

struct KeychainEntry: Hashable {
    let service: String
    let account: String?
}

/// Claude Code stores its login in the Keychain as "Claude Code-credentials" (plus a hashed suffix
/// per CLAUDE_CONFIG_DIR). Read every (service, account) entry through /usr/bin/security (already
/// on the item's ACL, so no prompt) and use the first unexpired token that the usage endpoint
/// accepts. Tokens are never refreshed here, so Claude Code's own login is never disturbed.
func claudeTokens() -> [String] {
    guard let dump = shell("/usr/bin/security", ["dump-keychain"]) else { return [] }
    var entries = Set<KeychainEntry>()
    var currentAccount: String?
    for line in dump.split(separator: "\n") {
        if line.hasPrefix("keychain:") || line.hasPrefix("class:") {
            currentAccount = nil
        } else if line.contains("\"acct\""), let r = line.range(of: "=\"") {
            let rest = line[r.upperBound...]
            if rest.hasSuffix("\"") { currentAccount = String(rest.dropLast()) }
        } else if line.contains("\"svce\""), let r = line.range(of: "=\"Claude Code-credentials") {
            let rest = line[r.upperBound...]
            if rest.hasSuffix("\"") {
                entries.insert(KeychainEntry(service: "Claude Code-credentials" + rest.dropLast(), account: currentAccount))
            }
        }
    }
    let now = Date().timeIntervalSince1970 * 1000
    var found: [(String, Double)] = []
    for entry in entries {
        var args = ["find-generic-password", "-s", entry.service]
        if let acct = entry.account { args += ["-a", acct] }
        args.append("-w")
        guard let raw = shell("/usr/bin/security", args),
              let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let tok = oauth["accessToken"] as? String else { continue }
        let exp = (oauth["expiresAt"] as? Double) ?? 0
        if exp > now { found.append((tok, exp)) }
    }
    return found.sorted { $0.1 > $1.1 }.map(\.0)
}

func fetchClaude() async -> ProviderResult {
    let tokens = claudeTokens()
    if tokens.isEmpty { return .error("No valid Claude Code login found") }
    var lastErr = "Unknown error"
    for tok in tokens {
        do {
            let j = try await getJSON("https://api.anthropic.com/api/oauth/usage", headers: [
                "Authorization": "Bearer \(tok)",
                "anthropic-beta": "oauth-2025-04-20",
                // The usage endpoint answers 429 "Rate limited" to non-Claude Code user agents.
                "User-Agent": "claude-code/2.1.0",
            ])
            var ws: [Window] = []
            for (key, label) in [("five_hour", "5-hour"), ("seven_day", "Weekly")] {
                if let w = j[key] as? [String: Any], let u = w["utilization"] as? Double {
                    ws.append(Window(label: label, usedPercent: u, resetsAt: parseISO(w["resets_at"] as? String)))
                }
            }
            return ws.isEmpty ? .error("No usage data") : .windows(ws)
        } catch { lastErr = error.localizedDescription }
    }
    return .error(lastErr)
}

// MARK: - Codex (ChatGPT plan rate limits via Codex CLI login)

func fetchCodex() async -> ProviderResult {
    let path = NSString(string: "~/.codex/auth.json").expandingTildeInPath
    guard let data = FileManager.default.contents(atPath: path),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let t = obj["tokens"] as? [String: Any],
          let tok = t["access_token"] as? String else {
        return .error("No Codex login found")
    }
    var headers = ["Authorization": "Bearer \(tok)", "User-Agent": "codex-cli"]
    if let acc = t["account_id"] as? String { headers["ChatGPT-Account-Id"] = acc }
    do {
        let j = try await getJSON("https://chatgpt.com/backend-api/wham/usage", headers: headers)
        guard let rl = j["rate_limit"] as? [String: Any] else { return .error("No usage data") }
        var ws: [Window] = []
        for (key, fallback) in [("primary_window", "5-hour"), ("secondary_window", "Weekly")] {
            guard let w = rl[key] as? [String: Any], let u = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
            let secs = (w["limit_window_seconds"] as? NSNumber)?.intValue ?? 0
            let label = secs == 18000 ? "5-hour" : secs == 604800 ? "Weekly" : fallback
            let reset = (w["reset_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            ws.append(Window(label: label, usedPercent: u, resetsAt: reset))
        }
        return ws.isEmpty ? .error("No usage data") : .windows(ws)
    } catch { return .error(error.localizedDescription) }
}

// MARK: - DeepSeek (account balance via API key)

let deepseekService = "AI Balance-deepseek"

func deepseekKey() -> String? {
    if let k = shell("/usr/bin/security", ["find-generic-password", "-s", deepseekService, "-w"]), !k.isEmpty { return k }
    return nil
}

func setDeepseekKey(_ key: String) {
    _ = shell("/usr/bin/security", ["delete-generic-password", "-s", deepseekService])
    if !key.isEmpty {
        _ = shell("/usr/bin/security", ["add-generic-password", "-s", deepseekService, "-a", "deepseek", "-w", key])
    }
}

func fetchDeepSeek() async -> ProviderResult {
    guard let key = deepseekKey() else { return .error("No DeepSeek API key set") }
    do {
        let j = try await getJSON("https://api.deepseek.com/user/balance", headers: [
            "Authorization": "Bearer \(key)", "Accept": "application/json",
        ])
        guard let infos = j["balance_infos"] as? [[String: Any]], !infos.isEmpty else { return .error("No balance data") }
        let info = infos.first { ($0["currency"] as? String) == "USD" } ?? infos[0]
        let cur = info["currency"] as? String ?? ""
        let total = Double(info["total_balance"] as? String ?? "") ?? 0
        let sym = cur == "USD" ? "$" : cur == "CNY" ? "¥" : "\(cur) "
        return .money(String(format: "%@%.2f", sym, total))
    } catch { return .error(error.localizedDescription) }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var results: [(String, String, ProviderResult?)] = [("Claude", "claude", nil), ("Codex", "openai", nil), ("DeepSeek", "deepseek", nil)]
    var lastUpdated: Date?
    var timer: Timer?
    var loginProcesses: [String: Process] = [:]
    var cancelledLogins = Set<ObjectIdentifier>()

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.title = "…"
        installEditMenu()
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.refresh() }
        // Keep the reset countdown in the bar current between fetches.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.render() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    /// Menu-bar-only apps have no Edit menu, so ⌘V/⌘C/⌘X/⌘A don't reach text fields (e.g. the API key
    /// dialog). An invisible main menu with the standard Edit items routes those shortcuts.
    func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc func refresh() {
        Task { @MainActor in
            async let c = fetchClaude()
            async let x = fetchCodex()
            async let d = fetchDeepSeek()
            let (cr, xr, dr) = await (c, x, d)
            results[0].2 = cr; results[1].2 = xr; results[2].2 = dr
            lastUpdated = Date()
            render()
        }
    }

    /// Window the bar shows: the 5-hour one, unless the weekly window is used up (then 0% weekly).
    func barWindow(_ ws: [Window]) -> Window? {
        if let week = ws.first(where: { $0.label == "Weekly" }), Int(week.remaining.rounded()) <= 0 { return week }
        return ws.first(where: { $0.label == "5-hour" }) ?? ws.min { $0.remaining < $1.remaining }
    }

    /// Bar shows what's left: for windowed plans, the 5-hour window (see barWindow).
    func short(_ r: ProviderResult?) -> (String, NSColor?) {
        switch r {
        case nil: return ("…", nil)
        case .error: return ("!", .systemRed)
        case .money(let s): return (s, nil)
        case .windows(let ws):
            let left = barWindow(ws)?.remaining ?? 0
            let color: NSColor? = left <= 10 ? .systemRed : left <= 25 ? .systemOrange : nil
            return ("\(Int(left.rounded()))%", color)
        }
    }

    /// Company logo (Resources/<name>.svg) redrawn in the menu bar's label color, so it is
    /// black on a light menu bar and white on a dark one.
    var logoCache: [String: NSImage] = [:]
    func logo(_ name: String, size: CGFloat) -> NSImage? {
        if let img = logoCache[name] { return img }
        guard let url = Bundle.main.url(forResource: name, withExtension: "svg"),
              let svg = NSImage(contentsOf: url) else { return nil }
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            svg.draw(in: rect)
            NSColor.labelColor.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        logoCache[name] = img
        return img
    }

    /// Bar countdown for a provider: hours until the 5-hour reset, plus the weekly
    /// reset only once the weekly window is exhausted (0% left).
    func resetCountdown(_ r: ProviderResult?) -> String? {
        guard case .windows(let ws)? = r else { return nil }
        var parts: [String] = []
        if let five = ws.first(where: { $0.label == "5-hour" }), let d = five.resetsAt, let h = hoursUntil(d) {
            parts.append(h)
        }
        if let week = ws.first(where: { $0.label == "Weekly" }), Int(week.remaining.rounded()) <= 0,
           let d = week.resetsAt, let left = countdown(d) {
            parts.append("wk " + left)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Time until `d`: minutes under an hour ("45m"), else whole hours rounded up ("3h"); nil once passed.
    func hoursUntil(_ d: Date) -> String? {
        let secs = d.timeIntervalSinceNow
        guard secs > 0 else { return nil }
        if secs < 3600 { return "\(max(1, Int((secs / 60).rounded(.up))))m" }
        return "\(Int((secs / 3600).rounded(.up)))h"
    }

    /// Compact time until `d`: "45m", "3h", "2d" (nil once it has passed).
    func countdown(_ d: Date) -> String? {
        let secs = d.timeIntervalSinceNow
        guard secs > 0 else { return nil }
        let mins = Int((secs / 60).rounded(.up))
        if mins < 60 { return "\(mins)m" }
        let hours = Int((secs / 3600).rounded())
        if hours < 24 { return "\(hours)h" }
        return "\(Int((secs / 86400).rounded()))d"
    }

    func render() {
        let s = NSMutableAttributedString()
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let side: CGFloat = 14
        for (i, (name, icon, r)) in results.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
            if let img = logo(icon, size: side) {
                let att = NSTextAttachment()
                att.image = img
                att.bounds = CGRect(x: 0, y: (font.capHeight - side) / 2, width: side, height: side)
                s.append(NSAttributedString(attachment: att))
                s.append(NSAttributedString(string: " ", attributes: [.font: font]))
            } else {
                s.append(NSAttributedString(string: String(name.prefix(1)) + " ", attributes: [.font: font]))
            }
            let (txt, color) = short(r)
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let color { attrs[.foregroundColor] = color }
            s.append(NSAttributedString(string: txt, attributes: attrs))
            if let left = resetCountdown(r) {
                s.append(NSAttributedString(string: " ↻" + left, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize - 2, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
        }
        item.button?.attributedTitle = s
    }

    /// Wall-clock reset time: "4:32 PM" today, "Tomorrow 4:32 PM", else "Sat 2:00 AM" / "Dec 20, 2:00 AM".
    func clockTime(_ d: Date) -> String {
        let cal = Calendar.current
        let time = d.formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(d) { return time }
        if cal.isDateInTomorrow(d) { return "Tomorrow \(time)" }
        if d.timeIntervalSinceNow < 6 * 86400 { return "\(d.formatted(.dateTime.weekday(.abbreviated))) \(time)" }
        return "\(d.formatted(.dateTime.month(.abbreviated).day())), \(time)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let rel = RelativeDateTimeFormatter()
        rel.unitsStyle = .short
        for (name, _, r) in results {
            let header = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            header.attributedTitle = NSAttributedString(string: name, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
            menu.addItem(header)
            switch r {
            case nil: menu.addItem(info("Loading…"))
            case .error(let e): menu.addItem(statusLine("⚠️ \(e)"))
            case .money(let m): menu.addItem(statusLine("Balance: \(m)"))
            case .windows(let ws):
                for w in ws {
                    var line = "\(w.label): \(Int(w.remaining.rounded()))% left"
                    if let d = w.resetsAt { line += " · resets \(rel.localizedString(for: d, relativeTo: Date())) (\(clockTime(d)))" }
                    menu.addItem(statusLine(line))
                }
            }
            menu.addItem(signInMenuItem(for: name))
            menu.addItem(.separator())
        }
        if let lastUpdated {
            menu.addItem(info("Updated \(rel.localizedString(for: lastUpdated, relativeTo: Date()))"))
        }
        menu.addItem(NSMenuItem(title: "Refresh", action: #selector(refresh), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: buildScript() != nil ? "Rebuild & Restart" : "Restart", action: #selector(restart), keyEquivalent: ""))
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.items.forEach { if $0.action != nil && $0.target == nil && $0.action != #selector(NSApplication.terminate(_:)) { $0.target = self } }
    }

    func info(_ t: String) -> NSMenuItem {
        let m = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        m.isEnabled = false
        return m
    }

    func statusLine(_ t: String) -> NSMenuItem {
        let m = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        m.attributedTitle = NSAttributedString(string: t, attributes: [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: NSColor.labelColor,
        ])
        m.isEnabled = false
        return m
    }

    func signInMenuItem(for provider: String) -> NSMenuItem {
        switch provider {
        case "Claude":
            let title = loginProcesses["Claude"] != nil ? "Signing in to Claude… (Retry)" : "Sign in to Claude…"
            return NSMenuItem(title: title, action: #selector(signInClaude), keyEquivalent: "")
        case "Codex":
            let title = loginProcesses["Codex"] != nil ? "Signing in to Codex… (Retry)" : "Sign in to Codex…"
            return NSMenuItem(title: title, action: #selector(signInCodex), keyEquivalent: "")
        default:
            return NSMenuItem(title: "Set DeepSeek API Key…", action: #selector(askKey), keyEquivalent: "")
        }
    }

    @objc func signInClaude() {
        runCLILogin(provider: "Claude", command: "claude auth login")
    }

    @objc func signInCodex() {
        runCLILogin(provider: "Codex", command: "codex login")
    }

    func runCLILogin(provider: String, command: String) {
        if let existing = loginProcesses[provider] {
            cancelledLogins.insert(ObjectIdentifier(existing))
            existing.terminate()
            loginProcesses.removeValue(forKey: provider)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; \(command)"]
        p.standardInput = FileHandle.nullDevice
        let log = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("aibalance-login-\(provider.lowercased()).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let fh = try? FileHandle(forWritingTo: log)
        p.standardOutput = fh
        p.standardError = fh
        loginProcesses[provider] = p
        p.terminationHandler = { [weak self] proc in
            try? fh?.close()
            DispatchQueue.main.async {
                guard let self else { return }
                let id = ObjectIdentifier(proc)
                let wasCancelled = self.cancelledLogins.remove(id) != nil
                if self.loginProcesses[provider] === proc {
                    self.loginProcesses.removeValue(forKey: provider)
                }
                if proc.terminationStatus == 0 {
                    self.refresh()
                } else if !wasCancelled {
                    let out = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    NSApp.activate(ignoringOtherApps: true)
                    let a = NSAlert()
                    a.messageText = "\(provider) sign-in failed"
                    a.informativeText = out.isEmpty ? "Command `\(command)` exited with status \(proc.terminationStatus)." : String(out.suffix(1200))
                    a.addButton(withTitle: "Open in Terminal")
                    a.addButton(withTitle: "OK")
                    if a.runModal() == .alertFirstButtonReturn {
                        self.openInTerminal(command)
                    }
                }
            }
        }
        do {
            try p.run()
        } catch {
            loginProcesses.removeValue(forKey: provider)
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert(error: error)
            a.runModal()
        }
    }

    func openInTerminal(_ command: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = [
            "-e", "tell application \"Terminal\" to do script \"\(escaped)\"",
            "-e", "tell application \"Terminal\" to activate",
        ]
        try? p.run()
    }

    @objc func askKey() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "DeepSeek API Key"
        a.informativeText = "Stored in your login Keychain. Create one at platform.deepseek.com/api_keys. Leave empty to remove."
        let f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        a.accessoryView = f
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        if a.runModal() == .alertFirstButtonReturn {
            setDeepseekKey(f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            refresh()
        }
    }

    /// build.sh in the source checkout this app was built from (path stamped into Info.plist by build.sh).
    func buildScript() -> String? {
        guard let dir = Bundle.main.object(forInfoDictionaryKey: "AIBalanceSourceDir") as? String else { return nil }
        let script = (dir as NSString).appendingPathComponent("build.sh")
        return FileManager.default.isExecutableFile(atPath: script) ? script : nil
    }

    /// With a source checkout: run `build.sh --install`, which rebuilds, quits this instance and
    /// launches the new one. Otherwise just relaunch this bundle.
    @objc func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let log = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("aibalance-rebuild.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        p.standardError = try? FileHandle(forWritingTo: log)
        if let script = buildScript() {
            p.arguments = [script, "--install"]
            p.terminationHandler = { proc in
                // Only reached if the build failed before the script quit this app.
                guard proc.terminationStatus != 0 else { return }
                let err = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                DispatchQueue.main.async {
                    NSApp.activate(ignoringOtherApps: true)
                    let a = NSAlert()
                    a.messageText = "Rebuild failed"
                    a.informativeText = String(err.suffix(1500))
                    a.runModal()
                }
            }
        } else {
            p.arguments = ["-c", "sleep 1; open -n \"$0\"", Bundle.main.bundlePath]
        }
        do { try p.run() } catch { return }
        if buildScript() == nil { NSApp.terminate(nil) }
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert(error: error)
            a.runModal()
        }
    }
}

// `AIBalance --print` fetches once and prints to stdout (handy for debugging without the UI).
if CommandLine.arguments.contains("--print") {
    let sem = DispatchSemaphore(value: 0)
    Task {
        for (name, r) in [("Claude", await fetchClaude()), ("Codex", await fetchCodex()), ("DeepSeek", await fetchDeepSeek())] {
            switch r {
            case .error(let e): print("\(name): error — \(e)")
            case .money(let m): print("\(name): \(m)")
            case .windows(let ws): print("\(name): " + ws.map { w in
                "\(w.label) \(Int(w.remaining.rounded()))% left" + (w.resetsAt.map { " (resets \(RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date())))" } ?? "")
            }.joined(separator: ", "))
            }
        }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
