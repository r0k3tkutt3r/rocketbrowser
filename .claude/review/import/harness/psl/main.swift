import Foundation

// For every plain (non-wildcard, non-exception) Public Suffix List rule with at least
// two labels, check whether two different registrants under that suffix share a
// registrable domain according to SiteMatcher. A merge is a cross-owner credential leak.
let path = CommandLine.arguments[1]
let text = try! String(contentsOfFile: path, encoding: .utf8)
var section = "ICANN"
var icann: [String] = []
var privateRules: [String] = []
var mergedICANN: [String] = []
var mergedPrivate = 0
var wrongOneLabel: [String] = []
for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
    let line = raw.trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("// ===BEGIN PRIVATE") { section = "PRIVATE"; continue }
    if line.isEmpty || line.hasPrefix("//") { continue }
    if line.hasPrefix("*") || line.hasPrefix("!") { continue }
    guard line.contains(".") else { continue }
    if section == "ICANN" { icann.append(line) } else { privateRules.append(line) }
    let a = "victim.\(line)", b = "attacker.\(line)"
    if SiteMatcher.matches(entryHost: a, pageHost: b) {
        if section == "ICANN" { mergedICANN.append(line) } else { mergedPrivate += 1 }
    }
}
print("ICANN rules with >=2 labels: \(icann.count), private: \(privateRules.count)")
print("ICANN rules that merge two owners: \(mergedICANN.count)")
print(mergedICANN.joined(separator: " "))
print("private rules that merge two owners: \(mergedPrivate)")
