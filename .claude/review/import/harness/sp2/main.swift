import Foundation
for s in ["https://bank.com./", "https://bank.com./login", "https://victim.biz.pl/", "https://1.2.3/"] {
    let u = URL(string: s)!
    print("\(s) -> url.host=\(String(describing: u.host)) SiteMatcher.host=\(String(describing: SiteMatcher.host(from: u)))")
}
