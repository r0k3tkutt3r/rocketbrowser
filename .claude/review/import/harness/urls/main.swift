import Foundation
let csv = """
Title,URL,Username,Password
a,javascript://example.com/%0aalert(1),u,p1
b,https://bank.com@evil.io/login,u,p2
c,https://user:pw@shop.example/x?y=1,u,p3
d,example.org,u,p4
e,HTTP://Mixed.Example:8080/p,u,p5
"""
let r = PasswordImport.parse(csv: csv)!
for c in r.credentials { print(c.host, "|", c.url ?? "nil") }
print("unreadable:", r.unreadableRows)
