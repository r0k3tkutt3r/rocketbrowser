import Foundation
for s in ["https://bank.com./", "https://BANK.com.:443/x", "https://1.2.3/", "https://www.github.io/"] {
    let h = SiteMatcher.host(from: URL(string: s)!)!
    print(s, "->", h, "rd:", SiteMatcher.registrableDomain(of: h))
}
for (a, b) in [("victim.replit.app", "attacker.replit.app"), ("mail.google.com", "accounts.google.com"), ("a.bbc.co.uk", "b.bbc.co.uk"), ("x.blogspot.de","y.blogspot.de"), ("victim.on.aws","attacker.on.aws")] {
    print(a, b, SiteMatcher.matches(entryHost: a, pageHost: b))
}
