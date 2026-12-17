import Foundation

// Run with scripts/test-updater.sh. Uses no network and touches no installed app.
@main
enum UpdaterTests {
    static func main() throws {
        testVersions()
        try testReleaseParsing()
        try testInstallScript()
        print("Updater tests passed")
    }

    static func testVersions() {
        precondition(AppVersion("1.0") == AppVersion("1.0.0"), "Missing parts count as 0")
        precondition(AppVersion("v1.2.0") == AppVersion("1.2"), "A leading v is ignored")
        precondition(AppVersion("1.10.0") > AppVersion("1.9.9"), "Parts compare as numbers, not text")
        precondition(AppVersion("2.0") > AppVersion("1.99"), "Major version wins")
        precondition(!(AppVersion("1.0.0") > AppVersion("1.0")), "Equal versions are not newer")
        precondition(AppVersion("1.0.1") > AppVersion("1.0"), "A patch release is newer")
    }

    static func release(tag: String = "v1.2.0", name: String = "Battery-Guard.zip",
                        url: String = "https://github.com/\(Updater.repository)/releases/download/v1.2.0/Battery-Guard.zip",
                        digest: String? = "sha256:ABCDEF", prerelease: Bool = false) -> Data {
        let digestField = digest.map { "\"digest\": \"\($0)\"," } ?? ""
        return Data("""
        {"tag_name": "\(tag)", "draft": false, "prerelease": \(prerelease),
         "assets": [{"name": "\(name)", "size": 546212, \(digestField) "browser_download_url": "\(url)"}]}
        """.utf8)
    }

    static func rejects(_ data: Data, _ why: String) {
        precondition((try? Updater.parseRelease(data)) == nil, why)
    }

    static func testReleaseParsing() throws {
        let parsed = try Updater.parseRelease(release())
        precondition(parsed.version == "1.2.0", "The tag's v is dropped")
        precondition(parsed.sha256 == "abcdef", "The digest is read without its prefix, in lower case")
        precondition(parsed.size == 546212)

        rejects(release(digest: nil), "A release without a checksum is refused")
        rejects(release(digest: "md5:abc"), "Only SHA-256 checksums are accepted")
        rejects(release(name: "Other.zip"), "The asset must be Battery-Guard.zip")
        rejects(release(prerelease: true), "Pre-releases are ignored")
        rejects(release(url: "http://github.com/\(Updater.repository)/releases/download/v1.2.0/Battery-Guard.zip"),
                "Downloads must use HTTPS")
        rejects(release(url: "https://example.com/\(Updater.repository)/releases/download/v1.2.0/Battery-Guard.zip"),
                "Downloads must come from github.com")
        rejects(release(url: "https://github.com/someone/else/releases/download/v1.2.0/Battery-Guard.zip"),
                "Downloads must come from this repository")
        rejects(Data("not json".utf8), "Junk is refused")
    }

    static func testInstallScript() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("bg-updater-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let script = root.appendingPathComponent("install-update.sh")
        let apps = root.appendingPathComponent("Applications")
        let target = apps.appendingPathComponent("Battery Guard.app")
        let staged = root.appendingPathComponent("Update/Battery Guard.app")

        func makeApp(_ url: URL, marker: String) throws {
            try fm.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try marker.write(to: url.appendingPathComponent("Contents/marker"), atomically: true, encoding: .utf8)
        }
        func marker(_ url: URL) -> String? {
            try? String(contentsOf: url.appendingPathComponent("Contents/marker"), encoding: .utf8)
        }
        func run(pid: Int32) throws -> (status: Int32, seconds: Double) {
            try Updater.installScript.write(to: script, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [script.path, String(pid), staged.path, target.path, "0"]
            let start = Date()
            try p.run()
            p.waitUntilExit()
            return (p.terminationStatus, Date().timeIntervalSince(start))
        }

        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try makeApp(target, marker: "old")
        try makeApp(staged, marker: "new")

        // It waits for the app's process to exit before touching anything.
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/sleep")
        app.arguments = ["1"]
        try app.run()
        let swap = try run(pid: app.processIdentifier)
        precondition(swap.status == 0, "The swap succeeds")
        precondition(swap.seconds >= 0.8, "The script waits for the app to quit")
        precondition(marker(target) == "new", "The new app is in place")
        precondition(!fm.fileExists(atPath: staged.path), "The staged copy is used up")
        precondition(!fm.fileExists(atPath: script.path), "The script removes itself")
        let leftovers = try fm.contentsOfDirectory(atPath: apps.path)
        precondition(leftovers == ["Battery Guard.app"], "No backup is left behind: \(leftovers)")

        // With the app gone from Applications, nothing is installed and the
        // staged copy is dropped so it isn't retried forever.
        try fm.removeItem(at: target)
        try makeApp(staged, marker: "newer")
        let missing = try run(pid: 999_999)
        precondition(missing.status != 0, "The swap fails when there is no app to replace")
        precondition(!fm.fileExists(atPath: target.path), "Nothing is put in Applications")
        precondition(!fm.fileExists(atPath: staged.path), "The staged copy is dropped")
        let remaining = try fm.contentsOfDirectory(atPath: apps.path)
        precondition(remaining.isEmpty, "No temporary copy is left: \(remaining)")
    }
}
