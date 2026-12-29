"""Compare the filename fast path against ICU and the original exclusion policy.

Run with python3 -B Tests/test_private_names.py on macOS. Only the pure Swift
filename declarations are compiled. No worker, paired files or provider runs.
"""
from pathlib import Path
import subprocess
import tempfile


CHECKS = r"""
let oldPrivateName = try! NSRegularExpression(
    pattern:
        #"password|passphrase|passkey|\b(?:backup[ _-]?codes?|recovery[ _-]?(?:codes?|key|phrase)|security[ _-]?codes?|authenticator|auth[ _-]?tokens?|private[ _-]?keys?|api[ _-]?keys?|access[ _-]?tokens?|seed[ _-]?phrase|login data|cookies?|credentials?|2fa|mfa|secret[ _-]?keys?|keychains?)\b|browser[ _-]?(?:migration|profile|backup)|credential[s]?[._-]|1password|lastpass|bitwarden|authy|google\.conf|\.1pux$|\.1pif$|\.opvault$|\.asc$|\.jwk$|\.ovpn$"#,
    options: .caseInsensitive)

func test(_ s: String) {
    let old = matches(oldPrivateName, s)
    let raw = matches(privateName, s)
    let fast = isPrivateName(s)
    if old != raw || raw != fast { fatalError("Mismatch " + String(reflecting:s)) }
}
// Exercise every branch defined by production, including future additions.
for entry in PrivateNames.anywhere + PrivateNames.words {
    precondition(PrivateNames.possible(entry.literal))
    precondition(PrivateNames.possible("Report " + entry.literal.uppercased()))
}
var count = 0
let cases = [
  "password", "passphrase", "passkey", "backupcode", "backup codes", "backup_code", "backup-code",
  "Recovery-keys", "recovery_key", "recovery-phrase", "recovery code", "security codes",
  "authenticator", "authokens", "auth token", "private_keys", "apikey", "access token", "seed_phrase",
  "login data", "cookie", "cookies", "credentials", "credential", "2fa", "mfa", "secret keys", "keychains",
  "browser profile", "browser-backup", "browser_migration", "credentials.", "credentials_", "credential-",
  "1password", "lastpass", "bitwarden", "authy", "google.conf", ".1pux", ".1pif", ".opvault", ".asc",
  ".jwk", ".ovpn", "ß", "paßword", "Paſsword", "Maſter", "ΠΑΣ", "İ", "ꞯ", "ä", "🇲🇦", "🧑‍💻",
  "Report 3555.txt", "something", "2FA", "MFA", "PROJECT", "2fA"
]
for text in cases {
    for testName in [text, text.uppercased(), text.capitalized] {
        for left in ["", "x", "_","0","/",".","é","ñ"," ", "abc/", "🔍", "\n"] {
            for right in ["", ".", "x","/sub","0","_", " -", "á", "ö", "\n"] {
                let raw = left + testName + right
                test(raw)
                test(raw.precomposedStringWithCanonicalMapping.folding(options:.caseInsensitive, locale:Locale(identifier:"en_US_POSIX")))
                count += 2
            }
        }
    }
}
var seed: UInt64 = 242
func number(_ n: Int) -> Int {
    seed = seed &* 6364136223846793005 &+ 1
    return Int(seed >> 16) % n
}
let alphabet=Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789. -_\t\n")
for _ in 0..<20000 {
    var text=""
    let n = number(45)
    for _ in 0..<n { text.append(alphabet[number(alphabet.count)]) }
    if number(3) == 0 {text += cases[number(cases.count)]}
    test(text)
    count += 1
}
for name in ["personal_key.txt", "key.txt", "Keys.md", "my key (2).txt", "openai-key.json", "stripe_keys", "wallet key copy.rtf", "KEY.TXT"] {
    precondition(isKeyNote(name), name)
}
for name in ["answer key.txt", "Answer_Key 2.txt", "map key.csv", "monkey.txt", "turkey.md", "keynote.txt", "keyboard shortcuts.txt",
    "key takeaways.md", "personal_key.pdf", "Key.pages", "whiskeys.txt", "hockey.csv", "key.png", "open.key", "Q3 deck.key", "Q3.keys"] {
    precondition(!isKeyNote(name), name)
}
let began = Date()
for name in ["key" + String(repeating: "0", count: 200) + ".png", "key_" + String(repeating: "7", count: 200) + ".png",
    "my key" + String(repeating: " 1(2)", count: 40) + ".zip",
    String(repeating: "a", count: 60000) + "key.zzz", String(repeating: "a_", count: 30000) + "key.zzz"] { precondition(!isKeyNote(name), name) }
precondition(Date().timeIntervalSince(began) < 1, "A long name must not stall the filter")
for name in ["key2.txt", "key 2(3).txt", "Keys (1).txt", "key-2 copy 3.txt"] { precondition(isKeyNote(name), name) }
print("Compared", count, "direct and fast private filename verdicts.")
"""


def test_private_names():
    rules = (Path(__file__).resolve().parents[1] / "Worker/Rules.swift").read_text()
    # Keep private declarations in the same Swift file as the differential tests.
    head, marker, _ = rules.partition("let credential =")
    assert marker and "func isPrivateName" in head, "Update the filename test harness for the new source layout."
    with tempfile.TemporaryDirectory(prefix="BDNamePolicy") as directory:
        folder = Path(directory).resolve()
        src = folder / "Policy.swift"
        exe = folder / "test-names"
        src.write_text(head + CHECKS)
        subprocess.run(["swiftc", "-O", src, "-o", exe], check=True)
        subprocess.run([exe], check=True)


if __name__ == "__main__":
    test_private_names()
