import AppKit
import CryptoKit
import Foundation

// Keeps Battery Guard up to date without a manual download.
//
// It checks the latest GitHub release, downloads Battery-Guard.zip in the
// background, checks it against the SHA-256 digest GitHub publishes for the
// file, and keeps the unzipped app in a staging folder. Nothing is replaced
// while the app runs: when Battery Guard quits, a small script waits for it to
// exit and moves the new copy into place, so the next launch is the new
// version. If the Mac shut down before that could happen, the swap runs at the
// next launch instead.
@MainActor
final class Updater: ObservableObject {
    nonisolated static let repository = "Inkprince/battery-guard"
    nonisolated static let assetName = "Battery-Guard.zip"
    nonisolated static let releasesPage = URL(string: "https://github.com/\(repository)/releases/latest")!
    nonisolated static let checkInterval: TimeInterval = 6 * 60 * 60
    nonisolated static let maxDownloadBytes = 100 * 1024 * 1024
    private static let automaticKey = "updateAutomatically"

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case downloading(version: String)
        /// Downloaded and verified. Installs when the app quits.
        case ready(version: String)
        /// A newer version exists, but this copy can't replace itself.
        case manual(version: String)
        case failed(String)
    }

    struct Release: Equatable {
        let version: String
        let downloadURL: URL
        let sha256: String
        let size: Int
    }

    enum UpdateError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): text }
        }
    }

    @Published private(set) var state = State.idle
    @Published var automatic: Bool {
        didSet {
            UserDefaults.standard.set(automatic, forKey: Self.automaticKey)
            if automatic && !oldValue { check() }
        }
    }

    let currentVersion: String
    private let appURL = Bundle.main.bundleURL
    private let stagingDir: URL
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var installScheduled = false

    private var stagedAppURL: URL { stagingDir.appendingPathComponent("Battery Guard.app") }

    init() {
        currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        automatic = UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool ?? true
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        stagingDir = support.appendingPathComponent("BatteryGuard/Update", isDirectory: true)

        // A copy left over from an earlier download. Keep it only if it's newer
        // than what's running; after an update it's the version now running.
        if let staged = Self.bundleVersion(of: stagedAppURL),
           AppVersion(staged) > AppVersion(currentVersion) {
            state = .ready(version: staged)
        } else {
            try? FileManager.default.removeItem(at: stagingDir)
        }
    }

    /// Starts the background checks. Not called in snapshot mode.
    func start() {
        if automatic { check() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.automatic else { return }
                self.check()
            }
        }
    }

    // MARK: Status for the UI

    var isBusy: Bool {
        switch state {
        case .checking, .downloading: true
        default: false
        }
    }

    var readyVersion: String? {
        if case .ready(let version) = state { return version }
        return nil
    }

    var summary: String {
        switch state {
        case .idle: "You're on version \(currentVersion)."
        case .checking: "Checking for updates…"
        case .upToDate: "Version \(currentVersion) is the latest."
        case .downloading(let version): "Downloading version \(version)…"
        case .ready(let version): "Version \(version) is ready. It installs the next time Battery Guard restarts."
        case .manual(let version): "Version \(version) is out. \(installLocationProblem ?? "Download it from GitHub.")"
        case .failed(let message): "Couldn't update: \(message)"
        }
    }

    /// Why this copy can't replace itself, or nil if it can.
    var installLocationProblem: String? {
        let folder = appURL.deletingLastPathComponent()
        guard appURL.pathExtension == "app", folder.lastPathComponent == "Applications" else {
            return "Move Battery Guard to your Applications folder to get updates automatically."
        }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: folder.path), fm.isWritableFile(atPath: appURL.path) else {
            return "Your account can't change \(folder.path), so download the new version from GitHub."
        }
        return nil
    }

    // MARK: Check and download

    func check() {
        guard task == nil, readyVersion == nil else { return }
        state = .checking
        let current = currentVersion
        let staging = stagingDir
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        task = Task {
            defer { task = nil }
            do {
                let release = try await Self.latestRelease()
                guard AppVersion(release.version) > AppVersion(current) else {
                    state = .upToDate
                    return
                }
                guard installLocationProblem == nil else {
                    state = .manual(version: release.version)
                    return
                }
                state = .downloading(version: release.version)
                let version = try await Self.downloadAndStage(release, bundleID: bundleID,
                                                              newerThan: current, into: staging)
                state = .ready(version: version)
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    nonisolated static func latestRelease() async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError.message("GitHub didn't answer (\((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        return try parseRelease(data)
    }

    /// Reads GitHub's "latest release" JSON.
    nonisolated static func parseRelease(_ data: Data) throws -> Release {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int
            let digest: String?
        }
        struct Payload: Decodable {
            let tag_name: String
            let draft: Bool?
            let prerelease: Bool?
            let assets: [Asset]
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw UpdateError.message("GitHub sent a release Battery Guard can't read.")
        }
        guard payload.draft != true, payload.prerelease != true else {
            throw UpdateError.message("The latest release is not a final release.")
        }
        guard let asset = payload.assets.first(where: { $0.name == assetName }),
              let url = URL(string: asset.browser_download_url),
              url.scheme == "https", url.host == "github.com",
              url.path.hasPrefix("/\(repository)/releases/download/")
        else {
            throw UpdateError.message("The latest release has no \(assetName).")
        }
        guard let digest = asset.digest, digest.hasPrefix("sha256:") else {
            throw UpdateError.message("The latest release has no checksum.")
        }
        let tag = payload.tag_name
        let version = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
        return Release(version: version, downloadURL: url,
                       sha256: digest.dropFirst("sha256:".count).lowercased(), size: asset.size)
    }

    /// Downloads, verifies and unzips the release into `dir`. Returns the
    /// version of the app it staged.
    nonisolated static func downloadAndStage(_ release: Release, bundleID: String,
                                             newerThan current: String, into dir: URL) async throws -> String {
        guard release.size > 0, release.size <= maxDownloadBytes else {
            throw UpdateError.message("The download is an unexpected size.")
        }
        let (zip, response) = try await URLSession.shared.download(from: release.downloadURL)
        defer { try? FileManager.default.removeItem(at: zip) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError.message("The download failed.")
        }
        let data = try Data(contentsOf: zip, options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard data.count == release.size, hash == release.sha256 else {
            throw UpdateError.message("The download didn't match its checksum.")
        }

        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        let unzipped = dir.appendingPathComponent("incoming", isDirectory: true)
        try fm.createDirectory(at: unzipped, withIntermediateDirectories: true)
        do {
            guard run("/usr/bin/ditto", ["-x", "-k", zip.path, unzipped.path]) == 0 else {
                throw UpdateError.message("The download couldn't be unzipped.")
            }
            let apps = try fm.contentsOfDirectory(at: unzipped, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "app" }
            guard apps.count == 1, let app = apps.first else {
                throw UpdateError.message("The download doesn't contain the app.")
            }
            let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
            guard let id = info?["CFBundleIdentifier"] as? String, id == bundleID,
                  let version = info?["CFBundleShortVersionString"] as? String
            else {
                throw UpdateError.message("The download isn't Battery Guard.")
            }
            guard AppVersion(version) > AppVersion(current) else {
                throw UpdateError.message("The download isn't newer than version \(current).")
            }
            guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0 else {
                throw UpdateError.message("The downloaded app's signature is broken.")
            }
            _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
            try fm.moveItem(at: app, to: dir.appendingPathComponent("Battery Guard.app"))
            try? fm.removeItem(at: unzipped)
            return version
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    // MARK: Install

    /// Restarts the app into the downloaded version.
    func restartNow() {
        if installPendingUpdate(relaunch: true) { NSApp.terminate(nil) }
    }

    /// If an update is staged, starts a script that waits for this process to
    /// exit and then swaps the new copy in. Returns true if one was started.
    @discardableResult
    func installPendingUpdate(relaunch: Bool) -> Bool {
        guard !installScheduled, readyVersion != nil, installLocationProblem == nil,
              FileManager.default.fileExists(atPath: stagedAppURL.path)
        else { return false }
        let script = stagingDir.appendingPathComponent("install-update.sh")
        do {
            try Self.installScript.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier),
                                 stagedAppURL.path, appURL.path, relaunch ? "1" : "0"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            installScheduled = true
            return true
        } catch {
            state = .failed("Couldn't start the installer: \(error.localizedDescription)")
            return false
        }
    }

    /// Arguments: the app's process id, the staged app, the installed app, and
    /// 1 to open the app again afterwards. The new copy is first moved next to
    /// the installed one (that can be a slow copy), so the swap itself is two
    /// renames. If the second rename fails the old app is put back.
    nonisolated static let installScript = #"""
    #!/bin/sh
    # Written by Battery Guard. Waits for the app to quit, then swaps in the update.
    pid=$1 new=$2 target=$3 relaunch=$4
    i=0
    while kill -0 "$pid" 2>/dev/null; do
      i=$((i + 1))
      [ "$i" -gt 600 ] && exit 1
      sleep 0.1
    done
    dir=$(dirname "$target")
    name=$(basename "$target")
    incoming="$dir/.$name.new.$$"
    backup="$dir/.$name.old.$$"
    status=1
    if [ -d "$new" ] && [ -d "$target" ] && mv "$new" "$incoming"; then
      if mv "$target" "$backup"; then
        if mv "$incoming" "$target"; then
          status=0
          rm -rf "$backup"
        else
          mv "$backup" "$target"
        fi
      fi
    fi
    rm -rf "$incoming" "$new"
    rm -f "$0"
    [ "$relaunch" = 1 ] && open "$target"
    exit $status
    """#

    // MARK: Helpers

    nonisolated static func bundleVersion(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    @discardableResult
    nonisolated private static func run(_ path: String, _ args: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// A dotted version number such as 1.2.0. Missing parts count as 0, so 1.2 == 1.2.0.
struct AppVersion: Comparable {
    let parts: [Int]

    init(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        parts = text.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    }

    private func part(_ i: Int) -> Int { i < parts.count ? parts[i] : 0 }

    static func == (a: AppVersion, b: AppVersion) -> Bool {
        (0..<max(a.parts.count, b.parts.count)).allSatisfy { a.part($0) == b.part($0) }
    }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) where a.part(i) != b.part(i) {
            return a.part(i) < b.part(i)
        }
        return false
    }
}
