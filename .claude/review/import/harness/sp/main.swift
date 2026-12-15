import Foundation

func e(_ host: String, _ user: String) -> PasswordEntry { PasswordEntry(host: host, username: user) }
func d(_ host: String, page: String, user: String = "alice", filled: Bool = false, generated: Bool = false,
       existing: [PasswordEntry], never: Set<String> = []) -> String {
    let r = SavePolicy.decide(host: page, username: user, filledByRocket: filled, generated: generated,
                              existing: existing, neverSave: never, isPrivate: false)
    return "\(page) (stored \(host)) -> \(r)"
}

// Cross-owner fill and save suppression on a public suffix that the hand list does not know.
let victim = e("victim.biz.pl", "alice")
print("rank on attacker.biz.pl: \(SiteMatcher.rank(entries: [victim], forPageHost: "attacker.biz.pl").map { "\($0.host) (\($0.username))" })")
print(d("victim.biz.pl", page: "attacker.biz.pl", filled: true, existing: [victim]))

// Never-save: exact host string only
print(d("bank.com", page: "login.bank.com", existing: [], never: ["bank.com"]))
print(d("bank.com", page: "www.bank.com", existing: [], never: ["bank.com"]))
print(d("bank.com", page: "bank.com.", existing: [], never: ["bank.com"]))
print(d("bank.com", page: "BANK.com", existing: [], never: ["bank.com"]))

// Generated password path
print(d("bank.com", page: "bank.com", filled: true, generated: true, existing: [e("bank.com", "alice")]))
print(d("bank.com", page: "bank.com", filled: true, generated: false, existing: [e("bank.com", "alice")]))

// Update is exact-host only; www is treated as the same host
print(d("bank.com", page: "www.bank.com", existing: [e("bank.com", "alice")]))
print(d("localhost:3000", page: "localhost:3001", existing: [e("localhost:3000", "alice")]))
print(d("bank.com", page: "bank.com:8443", existing: [e("bank.com", "alice")]))
print(d("bank.com", page: "bank.com.", existing: [e("bank.com", "alice")]))

// Empty username filled by Rocket on a sibling host suppresses the save (same owner only, documented)
print(d("victim.github.io", page: "attacker.github.io", user: "", filled: true, existing: [e("victim.github.io", "alice")]))
