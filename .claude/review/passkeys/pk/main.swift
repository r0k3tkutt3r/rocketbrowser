import Cocoa
import WebKit
import CryptoKit

// usage: t <url> [click]
let args = CommandLine.arguments
let url = URL(string: args[1])!
let scenario = args.count > 2 ? args[2] : ""
let timeout = 6.0

class Nav: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        let o = m.frameInfo.securityOrigin
        log("PAGE[\(m.frameInfo.isMainFrame ? "main" : "sub") \(o.protocol)://\(o.host):\(o.port)]: \(m.body)")
    }
}
let nav = Nav()

// Seed one passkey for the main site (rpID = url.host).
let rp = url.host!
let key = P256.Signing.PrivateKey()
let entry = PasskeyEntry(id: UUID(), rpID: rp, credentialID: Data([1, 2, 3, 4]), userHandle: Data("victim-user".utf8),
                         userName: "victim@\(rp)", displayName: nil, created: Date(), lastUsed: nil)
PasswordStore.shared.index.passkeys = [entry]
PasswordStore.shared.secrets.passkeyKeys[entry.id.uuidString] = key.rawRepresentation

if scenario == "click" || scenario == "incog" { sheetAnswer = { _ in .alertFirstButtonReturn } }

let config = WKWebViewConfiguration()
let ucc = config.userContentController
ucc.add(nav, name: "log")
ucc.addScriptMessageHandler(PasskeyBridge.shared, contentWorld: .page, name: Passkeys.handlerName)
for s in Passkeys.userScripts() { ucc.addUserScript(s) }
let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
wv.navigationDelegate = nav
let bwc = BrowserWindowController(webView: wv)
AppDelegate.shared.controllers = [bwc]
if scenario == "incog" { bwc.isPrivate = true }
wv.load(URLRequest(url: url))

if scenario == "lateclick" {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
        log("USER clicks Continue on \(openSheets.count) open sheet(s)")
        for (_, done) in openSheets { done(.alertFirstButtonReturn) }
    }
}

DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
    let c = bwc.passkeys.conditional.map { "\($0.requestID) rp=\($0.request.rpID) origin=\($0.origin.serialized)" } ?? "none"
    log("END conditional parked: \(c); open sheets: \(openSheets.map { $0.0.messageText })")
    exit(0)
}
NSApplication.shared.setActivationPolicy(.prohibited)
NSApplication.shared.run()
