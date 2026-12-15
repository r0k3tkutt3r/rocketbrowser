import Foundation

/// RFC 4180: quoted fields, doubled quotes, commas and newlines inside quotes, CRLF or
/// lone CR line breaks, an optional UTF-8 BOM. Blank lines are dropped.
enum CSVParser {
    static func parse(_ text: String) -> [[String]] {
        var scalars = Array(text.unicodeScalars)
        if scalars.first == "\u{FEFF}" { scalars.removeFirst() }
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var inQuotes = false
        // RFC 4180: a quote opens a quoted field only as its first character. Anywhere
        // else it is literal, so `ab"cd` stays one password instead of swallowing the
        // rows after it into an endless quoted field.
        var atFieldStart = true
        var index = 0
        func endField() { row.append(String(field)); field = String.UnicodeScalarView(); atFieldStart = true }
        func endRow() {
            endField()
            if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
            row = []
        }
        while index < scalars.count {
            let scalar = scalars[index]
            if inQuotes {
                if scalar == "\"" {
                    if index + 1 < scalars.count, scalars[index + 1] == "\"" {
                        field.append("\"")
                        index += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(scalar)
                }
            } else {
                switch scalar {
                case "\"" where atFieldStart: inQuotes = true; atFieldStart = false
                case ",": endField()
                // Only CRLF and LF end a row. A lone CR is kept as text: as a row end it
                // cut a password in two and imported the first half without a word.
                case "\r" where index + 1 < scalars.count && scalars[index + 1] == "\n":
                    index += 1
                    endRow()
                case "\n": endRow()
                default: field.append(scalar); atFieldStart = false
                }
            }
            index += 1
        }
        if !field.isEmpty || !row.isEmpty { endRow() }
        return rows
    }
}

struct ImportedCredential: Equatable {
    var host: String
    var url: String?
    var username: String
    var password: String
    var title: String?
    var notes: String?
    var otpAuth: String?
}

struct ImportResult {
    var credentials: [ImportedCredential]
    /// Rows with no password or no usable site — counted, never silently dropped.
    var unreadableRows: Int
}

/// Maps a password CSV by header name, so Apple Passwords, Chrome/Google and Firefox
/// exports all import without the user having to say which one it is.
enum PasswordImport {

    private static let aliases: [String: [String]] = [
        "url": ["url", "website", "web site", "site", "login_uri", "formactionorigin", "hostname"],
        "username": ["username", "user name", "login", "user", "login_username", "email"],
        "password": ["password", "login_password", "pass"],
        "title": ["title", "name"],
        "notes": ["notes", "note", "extra", "comments", "comment"],
        "otpauth": ["otpauth", "totp", "otp", "one-time password"],
    ]

    static func parse(csv: String) -> ImportResult? {
        let rows = CSVParser.parse(csv)
        guard let header = rows.first else { return nil }
        var columns: [String: Int] = [:]
        for (position, raw) in header.enumerated() {
            let name = raw.trimmingCharacters(in: .whitespaces).lowercased()
            for (field, names) in aliases where names.contains(name) && columns[field] == nil {
                columns[field] = position
            }
        }
        guard let passwordColumn = columns["password"], columns["url"] != nil || columns["title"] != nil else {
            return nil
        }
        var credentials: [ImportedCredential] = []
        var unreadable = 0
        for row in rows.dropFirst() {
            func value(_ field: String) -> String? {
                guard let column = columns[field], column < row.count else { return nil }
                let text = row[column].trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            }
            guard passwordColumn < row.count,
                  !row[passwordColumn].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { unreadable += 1; continue }
            let rawURL = value("url").map { undefused($0) }
            guard let (host, url) = site(from: rawURL, title: value("title")) else { unreadable += 1; continue }
            credentials.append(ImportedCredential(
                host: host, url: url,
                username: value("username").map { undefused($0, usernameColumn: true) } ?? "",
                password: row[passwordColumn],
                title: value("title").map { undefused($0) }, notes: value("notes").map { undefused($0) },
                otpAuth: value("otpauth").map { undefused($0) }))
        }
        return ImportResult(credentials: credentials, unreadableRows: unreadable)
    }

    /// A schemeless "example.org" becomes https://example.org; with no URL at all, a
    /// title that looks like a host is used, so hand-made spreadsheets still import.
    private static func site(from rawURL: String?, title: String?) -> (String, String?)? {
        var candidate = rawURL ?? ""
        if candidate.isEmpty, let title, title.contains("."), !title.contains(" ") { candidate = title }
        guard !candidate.isEmpty else { return nil }
        if !candidate.contains("://") { candidate = "https://" + candidate }
        // The URL is stored and later opened from the manager, so it is rebuilt rather
        // than kept as written: web schemes only (`javascript://example.com/...` has a
        // host too), and no `user@` part, which makes `https://bank.com@evil.io/`
        // read as the bank while it opens evil.io.
        guard var parts = URLComponents(string: candidate),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        parts.user = nil
        parts.password = nil
        guard let url = parts.url, let host = SiteMatcher.host(from: url) else { return nil }
        return (host, url.absoluteString)
    }

    struct MergePlan {
        var additions: [ImportedCredential] = []
        var updates: [(entry: PasswordEntry, credential: ImportedCredential)] = []
        var skipped = 0
        /// Additions that are a second, different password for an account already
        /// saved or already in the file. Kept as their own entries rather than
        /// overwriting, because an import cannot tell which one is current.
        var keptSeparately = 0
    }

    /// Nothing is dropped. An exact repeat (same site, username and password) is
    /// skipped. The first different password for a saved account updates it, and the
    /// apply step keeps the old one in the notes. Any further different password for
    /// the same account, in the file or against what is saved, becomes its own entry.
    /// File order never decides which password survives.
    static func merge(_ credentials: [ImportedCredential], into existing: [PasswordEntry],
                      passwordFor: (UUID) -> String?) -> MergePlan {
        var plan = MergePlan()
        var known: [String: Set<String>] = [:]   // account key → passwords already handled
        var updated: Set<UUID> = []
        for credential in credentials {
            let key = "\(SiteMatcher.displayHost(credential.host))\u{0}\(credential.username)"
            let match = existing.first(where: {
                SiteMatcher.isExact(entryHost: $0.host, pageHost: credential.host) && $0.username == credential.username
            })
            if known[key] == nil, let match, let saved = passwordFor(match.id) { known[key] = [saved] }
            if known[key]?.contains(credential.password) == true {
                plan.skipped += 1
                continue
            }
            let isFirstForAccount = known[key] == nil
            known[key, default: []].insert(credential.password)
            if let match, !updated.contains(match.id) {
                plan.updates.append((match, credential))
                updated.insert(match.id)
            } else {
                plan.additions.append(credential)
                if !isFirstForAccount { plan.keptSeparately += 1 }
            }
        }
        return plan
    }

    /// Export puts a `'` in front of text a spreadsheet would run as a formula
    /// (`PasswordExport.defuse`); this takes it off again so the round trip is exact.
    static func undefused(_ text: String, usernameColumn: Bool = false) -> String {
        guard text.hasPrefix("'"), let next = text.dropFirst().first else { return text }
        let formulaStarts: String = usernameColumn ? "=" : "=+-@\t\r"
        return formulaStarts.contains(next) ? String(text.dropFirst()) : text
    }
}

/// Apple's column set, so the file goes straight back into Passwords or Chrome.
enum PasswordExport {
    static let header = "Title,URL,Username,Password,Notes,OTPAuth"

    static func csv(entries: [PasswordEntry], secrets: VaultSecrets) -> String {
        var lines = [header]
        for entry in entries {
            let secret = secrets[entry.id]
            // Only the descriptive columns are defused: a spreadsheet treats a leading
            // =, +, - or @ as a formula, and a title or note can come from a site or an
            // imported file. Passwords are left byte-exact, because a credential that
            // survives the round trip matters more than a spreadsheet someone opened
            // this file in by mistake. Usernames are too, except for a leading `=`:
            // `@alice` and `-bob` are real names, but a page chooses the username the
            // save bubble records, and one starting with `=` is a formula, not a person.
            let username = entry.username.hasPrefix("=") ? "'" + entry.username : entry.username
            let fields = [defuse(entry.title ?? SiteMatcher.displayHost(entry.host)),
                          defuse(entry.url ?? "https://\(entry.host)"),
                          username,
                          secret?.password ?? "",
                          defuse(secret?.notes ?? ""),
                          defuse(secret?.otpAuth ?? "")]
            lines.append(fields.map(escape).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Neutralises spreadsheet formula injection without changing what the text says.
    static func defuse(_ field: String) -> String {
        guard let first = field.first, "=+-@\t\r".contains(first) else { return field }
        return "'" + field
    }

    static func escape(_ field: String) -> String {
        // Scalars, not Characters: "\r\n" is a single Character equal to neither "\r"
        // nor "\n", so a note with a Windows line break went out unquoted and split
        // into two rows on the way back in.
        guard field.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
