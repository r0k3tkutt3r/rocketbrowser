import Foundation

/// Which saved accounts belong to which page. A saved `accounts.google.com` login is
/// offered on `mail.google.com` (same registrable domain), never on
/// `google.com.evil.io`, and never across tenants of a shared host: `victim.github.io`
/// and `attacker.github.io` are different people, and anyone can register the second.
///
/// The registrable domain comes from the full Public Suffix List, both its ICANN half
/// (`co.uk`, `biz.pl`) and its private half (`github.io`, `replit.app`). A hand list
/// was tried first and measured against the real one: it merged thousands of
/// suffixes' tenants. Getting this too NARROW only hides an account; too BROAD hands
/// one site's password to another, so every doubtful case resolves narrow.
enum SiteMatcher {

    /// Shared hosts where unrelated people get subdomains that the Public Suffix List
    /// does not (yet) carry. Adding one is always safe.
    private static let extraSuffixes: [String] = [
        "netlify.com", "herokussl.com", "cloudapp.azure.com", "railway.app", "koyeb.app",
        "neocities.org", "glitch.me", "replit.dev", "codesandbox.io", "stackblitz.io",
        "storage.googleapis.com", "digitaloceanspaces.com", "backblazeb2.com",
        "wordpress.com", "tumblr.com", "medium.com", "substack.com", "bigcartel.com",
        "squarespace.com", "weebly.com", "zendesk.com", "freshdesk.com", "statuspage.io",
        "atlassian.net", "myjetbrains.com", "loca.lt", "serveo.net", "localtunnel.me",
        "gitpod.io", "no-ip.com", "elb.amazonaws.com", "awsapprunner.com",
        "lambda-url.on.aws", "execute-api.amazonaws.com", "azurecontainer.io", "run.app",
        "firebaseio.com", "cdn.prod.website-files.com", "platformsh.site", "scalingo.io",
        "bhs.io", "rtfd.io", "oraclecloud.com", "herokudns.com", "modal.run",
        "shopifypreview.com", "sharepoint.com", "onmicrosoft.com", "salesforce.com",
        "force.com", "visualforce.com", "lightning.force.com", "my.salesforce.com",
        "servicenow.com", "zohosites.com", "zoho.com", "hubspotpagebuilder.com",
        "kinsta.cloud", "wpengine.com", "wpcomstaging.com", "ghost.io", "cargo.site",
        "durable.co", "strikingly.com", "retool.com", "airtableblocks.com", "typeform.com",
        "discoursehosting.net", "helpscoutdocs.com", "intercom-mail.com", "canny.io",
        "frill.co", "productboard.com", "gitea.io", "sourceforge.io", "sch.uk",
    ]

    private struct Rules {
        var plain: Set<String> = []
        /// `*.ck` stored as `ck`: every label directly under it is a public suffix.
        var wildcard: Set<String> = []
        /// `!www.ck` stored as `www.ck`: carved back out of a wildcard.
        var exception: Set<String> = []
    }

    private static let rules: Rules = {
        var rules = Rules()
        for line in PublicSuffixList.rules.split(separator: "\n") {
            if line.hasPrefix("!") {
                rules.exception.insert(String(line.dropFirst()))
            } else if line.hasPrefix("*.") {
                rules.wildcard.insert(String(line.dropFirst(2)))
            } else {
                rules.plain.insert(String(line))
            }
        }
        rules.plain.formUnion(extraSuffixes)
        return rules
    }()

    /// Lowercased host with the port kept when it is not the scheme's default. A
    /// trailing dot is dropped: `bank.com.` is the same name in DNS, and keeping it
    /// would let it slip past anything keyed on `bank.com`, such as Never Save.
    static func host(from url: URL) -> String? {
        guard var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        if let port = url.port {
            let isDefault = (url.scheme == "https" && port == 443) || (url.scheme == "http" && port == 80)
            if !isDefault { return "\(host):\(port)" }
        }
        return host
    }

    /// The public suffix plus one label, or the whole host when there is no such thing
    /// (an IP address, a port, a single label, or a host that is itself a suffix).
    /// `www.` is not stripped first: `www.github.io` is a tenant like any other.
    static func registrableDomain(of host: String) -> String {
        let bare = host.lowercased()
        if bare.contains(":") || isIPAddress(bare) || !bare.contains(".") { return bare }
        let labels = bare.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !labels.contains(where: \.isEmpty) else { return bare }
        let suffix = publicSuffixLength(of: labels)
        guard suffix < labels.count else { return bare }
        return labels.suffix(suffix + 1).joined(separator: ".")
    }

    /// How many trailing labels form the public suffix, by the list's own algorithm:
    /// the longest matching rule wins, an exception beats the wildcard it carves from,
    /// and an unlisted TLD is a one-label suffix.
    private static func publicSuffixLength(of labels: [String]) -> Int {
        for start in labels.indices {
            let candidate = labels[start...].joined(separator: ".")
            let length = labels.count - start
            if rules.exception.contains(candidate) { return length - 1 }
            if rules.plain.contains(candidate) { return length }
            if length > 1, rules.wildcard.contains(labels[(start + 1)...].joined(separator: ".")) { return length }
        }
        return 1
    }

    static func matches(entryHost: String, pageHost: String) -> Bool {
        registrableDomain(of: entryHost) == registrableDomain(of: pageHost)
    }

    static func isExact(entryHost: String, pageHost: String) -> Bool {
        stripWWW(entryHost) == stripWWW(pageHost)
    }

    static func displayHost(_ host: String) -> String { stripWWW(host) }

    /// Exact-host matches first, then the rest of the domain; most recently used first
    /// inside each group, so the account you used last is the one under the cursor.
    static func rank(entries: [PasswordEntry], forPageHost pageHost: String) -> [PasswordEntry] {
        let matching = entries.filter { matches(entryHost: $0.host, pageHost: pageHost) }
        return matching.sorted { lhs, rhs in
            let le = isExact(entryHost: lhs.host, pageHost: pageHost)
            let re = isExact(entryHost: rhs.host, pageHost: pageHost)
            if le != re { return le }
            let lu = lhs.lastUsed ?? .distantPast
            let ru = rhs.lastUsed ?? .distantPast
            if lu != ru { return lu > ru }
            return lhs.username.lowercased() < rhs.username.lowercased()
        }
    }

    private static func stripWWW(_ host: String) -> String {
        let lower = host.lowercased()
        return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
    }

    /// Loopback, where "unencrypted" carries no network risk. `localhost:3000` and
    /// friends are the one place autofill still works over plain http.
    static func isLoopback(_ host: String) -> Bool {
        let bare = host.split(separator: ":").first.map(String.init)?.lowercased() ?? host
        return bare == "localhost" || bare == "127.0.0.1" || bare == "::1" || bare == "[::1]"
            || bare.hasSuffix(".localhost")
    }

    /// By the URL standard a host whose last label is numeric is an IPv4 address,
    /// whatever its shape: `1.2.3` is 1.2.0.3 and `0x0a.0.0.1` is 10.0.0.1. Treating
    /// only dotted quads as addresses let `1.2.3` and `9.2.3` share a "domain".
    private static func isIPAddress(_ host: String) -> Bool {
        guard let last = host.split(separator: ".").last else { return false }
        if last.allSatisfy(\.isNumber) { return true }
        let lower = last.lowercased()
        return lower.hasPrefix("0x") && lower.dropFirst(2).allSatisfy(\.isHexDigit)
    }
}
