import AppKit
UserDefaults.standard.set(false, forKey: "SuggestionsEnabled")
_ = NSApplication.shared
let detail = PasswordDetailView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
var last: PasswordEdit?
detail.onSave = { last = $0 }
let entry = PasswordEntry(host: "bank.example", username: "alice")
func save(_ label: String) {
    last = nil
    detail.perform(NSSelectorFromString("saveTapped"))
    guard let last else { print(label, "-> not saved (no password typed)"); return }
    print(label, "-> keepsNotes:", last.keepsNotes, "notes:", String(describing: last.notes))
}
detail.show(entry)
save("username-only edit, never revealed")
detail.showSecret(PasswordSecret(password: "p", notes: "BACKUP CODES 1234", otpAuth: nil))
save("after reveal")
detail.clearSecrets()
save("after the vault locked and cleared the pane")
detail.beginNew(host: "new.example")
save("new entry with no password")
