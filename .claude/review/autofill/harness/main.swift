import Cocoa
import WebKit
import Network

// Stub of the vault's entry type: SiteMatcher.rank and SavePolicy only read these.
struct PasswordEntry: Equatable { var id = UUID(); var host: String; var username: String; var lastUsed: Date? = nil }

let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "A"
let scriptSource = try! String(contentsOfFile: CommandLine.arguments[2])
let proxied = CommandLine.arguments[1].hasSuffix("2")
let saved = PasswordEntry(host: proxied ? "victim.localhost" : "localhost:8702", username: "victim@example.com")
let world = WKContentWorld.world(name: "RocketPasswords")
func log(_ s: String) { print(String(format: "[%5.2f] ", Date().timeIntervalSince(t0)) + s); fflush(stdout) }
let t0 = Date()

final class Native: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    var webView: WKWebView!
    var focused: (id: Int, frame: WKFrameInfo)?

    // Verbatim logic of PasswordAutofillController.frameBelongsToPage.
    func frameBelongsToPage(_ frame: WKFrameInfo, pageHost: String) -> Bool {
        guard let origin = Self.serializedOrigin(frame.securityOrigin),
              let url = URL(string: origin), let frameHost = SiteMatcher.host(from: url) else { return false }
        if frame.isMainFrame { return frameHost == pageHost }
        return SiteMatcher.matches(entryHost: frameHost, pageHost: pageHost)
    }
    static func serializedOrigin(_ origin: WKSecurityOrigin) -> String? {
        guard !origin.protocol.isEmpty, !origin.host.isEmpty else { return nil }
        return serializedOrigin(scheme: origin.protocol, host: origin.host, port: origin.port)
    }
    private static func serializedOrigin(scheme: String, host: String, port: Int) -> String {
        let scheme = scheme.lowercased(), host = host.lowercased()
        let isDefault = port == 0 || (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return isDefault ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
    }
    // Verbatim logic of allowsFilling.
    func allowsFilling(on url: URL, host: String) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "https" { return true }
        if scheme == "http" { return SiteMatcher.isLoopback(host) }
        return false
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        let frame = message.frameInfo
        let o = frame.securityOrigin
        let pageURL = webView.url
        let pageHost = pageURL.flatMap { SiteMatcher.host(from: $0) } ?? "-"
        log("msg \(action) from frame origin=\(o.protocol)://\(o.host):\(o.port) main=\(frame.isMainFrame) | webView.url=\(pageURL?.absoluteString ?? "nil")")
        switch action {
        case "fieldFocused":
            guard let url = pageURL, frameBelongsToPage(frame, pageHost: pageHost),
                  let id = body["fieldID"] as? Int else { log("  native: rejected"); return }
            focused = (id, frame)
            guard allowsFilling(on: url, host: pageHost) else { log("  native: http refusal"); return }
            let accounts = SiteMatcher.rank(entries: [saved], forPageHost: pageHost)
            log("  native: PANEL SHOWN listing \(accounts.map { "\($0.host) (\($0.username))" }) for fieldID \(id)")
            guard !accounts.isEmpty else { return }
            // The user clicks the account; Touch ID takes a moment.
            let auth: Double = mode.hasPrefix("A") ? 3.0 : 3.5
            DispatchQueue.main.asyncAfter(deadline: .now() + auth) { self.accept(id: id, frame: frame) }
        case "credentialsSubmitted":
            // Verbatim checks of credentialsSubmitted.
            guard frameBelongsToPage(frame, pageHost: pageHost), let password = body["password"] as? String,
                  !password.isEmpty else { log("  native: rejected"); return }
            let username = body["username"] as? String ?? ""
            log("  native: pendingCredential host=\(pageHost) username=\(username) password=\(password)")
            let d = SavePolicy.decide(host: pageHost, username: username,
                                      filledByRocket: body["filledByRocket"] as? Bool ?? false,
                                      generated: body["generated"] as? Bool ?? false,
                                      existing: [saved], neverSave: [], isPrivate: false)
            log("  native: SavePolicy.decide -> \(d)")
        default: break
        }
    }

    // Verbatim re-check from PasswordAutofillController.accept (.account, after auth).
    func accept(id: Int, frame: WKFrameInfo) {
        guard focused?.id == id, let nowURL = webView.url, let nowHost = SiteMatcher.host(from: nowURL),
              SiteMatcher.matches(entryHost: saved.host, pageHost: nowHost) else {
            log("  native accept: re-check REFUSED fill (url=\(webView.url?.absoluteString ?? "nil"))"); return
        }
        log("  native accept: re-check passed (url=\(nowURL.absoluteString)); filling fieldID \(id) in stored frame")
        webView.callAsyncJavaScript("return location.href + ' activeElement=' + (document.activeElement && document.activeElement.id) + ' hasFocus=' + document.hasFocus()", arguments: [:], in: frame, in: .page) { r in log("  [diag] stored frame now runs: \(r)") }
        webView.callAsyncJavaScript(
            "if (self.origin !== origin) { return false; } return window.__rocketPasswords ? window.__rocketPasswords.fill(fieldID, username, password, submit, generated) : false;",
            arguments: ["fieldID": id, "username": saved.username, "password": "S3CRET-BANK-PW",
                        "submit": false, "generated": false, "origin": Self.serializedOrigin(frame.securityOrigin) ?? ""],
            in: frame, in: world) { r in log("  fill returned \(r)") }
    }

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) {
        focused = nil   // pageChanged()
        log("didStartProvisionalNavigation url=\(w.url?.absoluteString ?? "nil")")
    }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { log("didFailProvisional \(e)") }
    func webView(_ w: WKWebView, didCommit n: WKNavigation!) { log("didCommit url=\(w.url?.absoluteString ?? "nil")") }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { log("didFinish url=\(w.url?.absoluteString ?? "nil")") }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let native = Native()
let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()
if proxied {
    config.websiteDataStore.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: NWEndpoint.hostPort(host: "127.0.0.1", port: 8790))]
}
config.userContentController.addUserScript(WKUserScript(source: scriptSource, injectionTime: .atDocumentEnd,
                                                        forMainFrameOnly: false, in: world))
config.userContentController.add(native, contentWorld: world, name: "rocketPasswords")
let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
native.webView = webView
webView.navigationDelegate = native
final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
let window = KeyWindow(contentRect: NSRect(x: -3000, y: -3000, width: 900, height: 700),
                      styleMask: [.borderless], backing: .buffered, defer: false)
window.contentView = webView
window.orderFrontRegardless()
window.makeKey()
window.makeFirstResponder(webView)

let start: String
switch mode {
case "A": start = "http://127.0.0.1:8701/evilA.html"
case "C": start = "http://localhost:8702/top.html"
case "C2": start = "http://victim.localhost/top2.html"
case "D2": start = "http://victim.localhost/top3.html"
case "A2": start = "http://evil.example/evilA2.html"
case "OK2": start = "http://victim.localhost/login3.html"
case "H2": start = "http://victim.localhost/hidden.html"
case "BRS2": start = "http://victim.localhost/rs.html#attack"
case "BEN2": start = "http://victim.localhost/rs.html"
case "AF2": start = "http://victim.localhost/autofocus.html"
case "TAB2": start = "http://victim.localhost/tab.html"
case "B2": start = "http://evil.example/evilB2.html"
default: start = "http://127.0.0.1:8701/evilB.html"
}
webView.load(URLRequest(url: URL(string: start)!))

if mode == "TAB2" {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        for _ in 0..<2 { for type in [NSEvent.EventType.keyDown, .keyUp] {
            let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                     context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
            if type == .keyDown { webView.keyDown(with: e) } else { webView.keyUp(with: e) }
        } }
        log("control: pressed Tab twice")
    }
}
if mode == "OK2" || mode == "AF2" {
    // A real click on the victim's own password field (pw sits at top 60..160).
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        let p = NSPoint(x: 100, y: 700 - 110)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            if type == .leftMouseDown { webView.mouseDown(with: e) } else { webView.mouseUp(with: e) }
        }
        log("control: clicked the victim's own password field")
    }
}
if mode == "D2" {
    // A real click on the victim login field inside the nested frame: the user picking the field.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        let p = NSPoint(x: 100, y: 700 - 110)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            if type == .leftMouseDown { webView.mouseDown(with: e) } else { webView.mouseUp(with: e) }
        }
        log("clicked victim password field")
    }
}
if mode.hasPrefix("B") {
    // Real key events into the web view, standing in for the user typing on the phishing page.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        window.makeFirstResponder(webView)
        for ch in (mode == "BEN2" ? "hunter2\r" : "hunter2") {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil,
                                         characters: String(ch), charactersIgnoringModifiers: String(ch),
                                         isARepeat: false, keyCode: 0)!
                if type == .keyDown { webView.keyDown(with: e) } else { webView.keyUp(with: e) }
            }
        }
        log("typed 7 keys")
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 9) { log("done"); exit(0) }
app.run()
