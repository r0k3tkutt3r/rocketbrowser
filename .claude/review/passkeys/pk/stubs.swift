import Cocoa
import WebKit
import CryptoKit

// Stubs for Passkeys.swift's collaborators. PasskeyController, PasskeyBridge,
// Passkeys.script, WebAuthn and SiteMatcher are the real files.

var LOG: [String] = []
func log(_ s: String) { LOG.append(s); print(s); fflush(stdout) }

struct PasskeyEntry: Codable, Equatable {
    let id: UUID; let rpID: String; let credentialID: Data; let userHandle: Data
    var userName: String; var displayName: String?; let created: Date; var lastUsed: Date?
}
struct VaultIndex { var passkeys: [PasskeyEntry] = [] }
struct VaultSecrets { var passkeyKeys: [String: Data] = [:] }
enum VaultError: Error, LocalizedError {
    case other(String)
    var isCancellation: Bool { false }
    var errorDescription: String? { if case .other(let s) = self { return s }; return nil }
}

final class PasswordStore {
    static let shared = PasswordStore()
    var index = VaultIndex()
    var secrets = VaultSecrets()
    var isSetUp: Bool { true }
    func passkeys(forRPID rpID: String) -> [PasskeyEntry] { index.passkeys.filter { $0.rpID == rpID } }
    func mutate<T>(reason: String, _ body: @escaping (inout VaultIndex, inout VaultSecrets) throws -> T,
                   completion: @escaping (Result<T, VaultError>) -> Void) {
        log("AUTH: \(reason)")
        do { let r = try body(&index, &secrets); completion(.success(r)) }
        catch { completion(.failure(.other("\(error)"))) }
    }
    func withSecrets<T>(reason: String, _ body: @escaping (VaultSecrets) throws -> T,
                        completion: @escaping (Result<T, VaultError>) -> Void) {
        mutate(reason: reason, { _, s in try body(s) }, completion: completion)
    }
    func markUsed(id: UUID) {}
}

/// What the "user" does with each sheet: nil = leave it on screen.
var sheetAnswer: ((NSAlert) -> NSApplication.ModalResponse?) = { _ in nil }
var openSheets: [(NSAlert, (NSApplication.ModalResponse) -> Void)] = []

enum PasswordFlows {
    static func run(_ alert: NSAlert, in window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        log("SHEET: \(alert.messageText)")
        if let r = sheetAnswer(alert) { DispatchQueue.main.async { completion(r) } }
        else { openSheets.append((alert, completion)) }
    }
    static func present(_ error: VaultError, in window: NSWindow?) { log("ERROR SHEET: \(error.localizedDescription)") }
    static func ensureSetUp(from window: NSWindow?, completion: @escaping (Bool) -> Void) { completion(true) }
}

final class BrowserWindowController {
    let webView: WKWebView
    var isPrivate = false
    var window: NSWindow? = nil
    lazy var passkeys = PasskeyController(owner: self)
    init(webView: WKWebView) { self.webView = webView }
}

final class AppDelegate {
    static let shared = AppDelegate()
    var controllers: [BrowserWindowController] = []
    func controller(for webView: WKWebView) -> BrowserWindowController? { controllers.first { $0.webView === webView } }
}
struct PasswordEntry { var host: String; var username: String; var lastUsed: Date? }
