import Foundation
func show(_ s: String) { print(s) }
func rd(_ h: String) -> String { SiteMatcher.registrableDomain(of: h) }
func mt(_ a: String, _ b: String) -> String { "\(a) vs \(b) -> match=\(SiteMatcher.matches(entryHost: a, pageHost: b))  rd=\(rd(a)) | \(rd(b))" }
// IPv4 variants
show(mt("10.0.0.1", "99.0.0.1"))
show(mt("1.2.3", "9.2.3"))
show(mt("0x0a.0.0.1", "0x0b.0.0.1"))
show(mt("0x0a.0.0.1", "11.0.0.1"))
show(mt("10.0.1", "10.0.2"))
// trailing dot / case / port
show(mt("bank.com.", "bank.com"))
show(mt("bank.com", "bank.com:8443"))
show(mt("victim.com", "victim.com:8443"))
show(mt("evil.com", "EVIL.com"))
// empty labels
show(mt("victim.github.io", "victim.github.io..attacker.com"))
show(mt("bank.com", "bank.com..evil.io"))
show(mt("bank.com..evil.io", "evil.io"))
// ccTLD second levels not in list
show(mt("victim.biz.pl", "attacker.biz.pl"))
show(mt("victim.info.pl", "attacker.info.pl"))
show(mt("victim.firm.in", "attacker.firm.in"))
show(mt("victim.pe.kr", "attacker.pe.kr"))
show(mt("victim.k12.tr", "attacker.k12.tr"))
show(mt("victim.tur.ar", "attacker.tur.ar"))
show(mt("victim.co.jp", "attacker.co.jp"))
show(mt("victim.com.au", "attacker.com.au"))
show(mt("victim.lg.jp", "attacker.lg.jp"))
show(mt("[::1]:8080", "[::1]"))
let k = "\u{212A}ey.com"
show("kelvin URL host: \(String(describing: URL(string: "https://\(k)")?.host))")
show("kelvin SiteMatcher.host: \(String(describing: URL(string: "https://\(k)").flatMap { SiteMatcher.host(from: $0) }))")
show("unicode host: \(String(describing: URL(string: "https://BÜCHER.de")?.host))")
for u in ["https://1.2.3/", "https://0x0a.0.0.1/", "https://10.1/", "https://0x7f.1/"] {
    show("raw \(u) -> SiteMatcher.host \(String(describing: URL(string: u).flatMap { SiteMatcher.host(from: $0) }))")
}
