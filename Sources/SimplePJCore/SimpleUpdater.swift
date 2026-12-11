import AppKit
import CryptoKit
import Foundation
import Observation

/// Lightweight, zero-dependency self-updater for cie Adrien M macOS apps (public & internal).
///
/// Feed resolution order:
/// 1. `SIMPLE_UPDATE_URL` environment variable
/// 2. `UserDefaults` key `<bundleID>.updateURL`
/// 3. `Info.plist` key `SimpleUpdateURL`
/// 4. GitHub Releases API fallback (`https://api.github.com/repos/<githubRepo>/releases/latest`)
///
/// Optional Bearer token resolution order (for private internal update channels):
/// 1. `SIMPLE_UPDATE_TOKEN` environment variable
/// 2. `UserDefaults` key `<bundleID>.updateToken`
/// 3. `Info.plist` key `SimpleUpdateToken`
///
/// Features:
/// - Multi-app JSON manifest keyed by `CFBundleIdentifier` or `appName`, single-app manifest, or GitHub Releases API
/// - Streaming disk download with real-time progress (`0.0...1.0`) suitable for 100+ MB bundles
/// - Streaming SHA-256 verification + `codesign --verify --deep --strict` + `TeamIdentifier` match
/// - Atomic `.app` replacement and relaunch (safe with spaces and parentheses in bundle names)
@Observable
@MainActor
public final class SimpleUpdater {
    public struct ReleaseInfo: Equatable, Codable, Sendable {
        public var version: String
        public var build: Int?
        public var downloadURL: URL
        public var sha256: String?
        public var notesFR: String?
        public var notesEN: String?
        public var htmlURL: URL?

        public init(
            version: String,
            build: Int? = nil,
            downloadURL: URL,
            sha256: String? = nil,
            notesFR: String? = nil,
            notesEN: String? = nil,
            htmlURL: URL? = nil
        ) {
            self.version = version
            self.build = build
            self.downloadURL = downloadURL
            self.sha256 = sha256
            self.notesFR = notesFR
            self.notesEN = notesEN
            self.htmlURL = htmlURL
        }

        public var localizedNotes: String {
            if !SimpleUpdater.isFrench {
                if let en = notesEN, !en.isEmpty { return en }
                if let fr = notesFR, !fr.isEmpty { return fr }
            } else {
                if let fr = notesFR, !fr.isEmpty { return fr }
                if let en = notesEN, !en.isEmpty { return en }
            }
            return SimpleUpdater.tr(
                "Mise à jour de maintenance et d'améliorations.",
                "Maintenance and feature update."
            )
        }
    }

    public enum State: Equatable, Sendable {
        case idle
        case checking
        case upToDate(String)
        case updateAvailable(ReleaseInfo)
        case downloading(Double)
        case installing
        case failed(String)
    }

    public let appName: String
    public let bundleID: String
    public let githubRepo: String
    public let currentVersion: String
    public let currentBuild: Int
    private let defaultsPrefix: String

    public var state: State = .idle
    public var autoCheckOnLaunch: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckOnLaunch, forKey: defaultsPrefix + "autoCheckUpdates")
        }
    }

    public var availableRelease: ReleaseInfo? {
        if case .updateAvailable(let rel) = state { return rel }
        return nil
    }

    public init(
        appName: String,
        bundleID: String,
        githubRepo: String = "",
        currentVersion: String? = nil,
        currentBuild: Int? = nil,
        startAutoCheck: Bool = true
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.githubRepo = githubRepo
        self.defaultsPrefix = "\(bundleID)."
        self.currentVersion = currentVersion
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "1.0.0"
        self.currentBuild = currentBuild
            ?? Int((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1")
            ?? 1

        if UserDefaults.standard.object(forKey: defaultsPrefix + "autoCheckUpdates") == nil {
            self.autoCheckOnLaunch = true
        } else {
            self.autoCheckOnLaunch = UserDefaults.standard.bool(forKey: defaultsPrefix + "autoCheckUpdates")
        }

        if startAutoCheck && self.autoCheckOnLaunch {
            let lastCheck = UserDefaults.standard.double(forKey: defaultsPrefix + "lastUpdateCheckTimestamp")
            let now = Date().timeIntervalSince1970
            if now - lastCheck >= 86_400 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2.5))
                    self?.checkForUpdates(silent: true)
                }
            }
        }
    }

    // MARK: - Localization Helper (zero external dependency)

    public nonisolated static var isFrench: Bool {
        if let lang = ProcessInfo.processInfo.environment["SIMPLE_LANG"]?.lowercased(), !lang.isEmpty {
            return lang.hasPrefix("fr")
        }
        return Locale.preferredLanguages.first?.lowercased().hasPrefix("fr") ?? true
    }

    public nonisolated static func tr(_ fr: String, _ en: String) -> String {
        isFrench ? fr : en
    }

    // MARK: - Feed URL & Auth Token Resolution

    public var configuredFeedURL: URL? {
        if let env = ProcessInfo.processInfo.environment["SIMPLE_UPDATE_URL"],
           !env.isEmpty, let url = URL(string: env) {
            return url
        }
        if let custom = UserDefaults.standard.string(forKey: defaultsPrefix + "updateURL"),
           !custom.isEmpty, let url = URL(string: custom) {
            return url
        }
        if let plistURL = Bundle.main.infoDictionary?["SimpleUpdateURL"] as? String,
           !plistURL.isEmpty, let url = URL(string: plistURL) {
            return url
        }
        if !githubRepo.isEmpty {
            return URL(string: "https://api.github.com/repos/\(githubRepo)/releases/latest")
        }
        return nil
    }

    public var configuredAuthToken: String? {
        if let env = ProcessInfo.processInfo.environment["SIMPLE_UPDATE_TOKEN"], !env.isEmpty {
            return env
        }
        if let custom = UserDefaults.standard.string(forKey: defaultsPrefix + "updateToken"), !custom.isEmpty {
            return custom
        }
        if let plistToken = Bundle.main.infoDictionary?["SimpleUpdateToken"] as? String, !plistToken.isEmpty {
            return plistToken
        }
        return nil
    }

    public nonisolated static func makeRequest(
        for url: URL,
        appName: String,
        currentVersion: String,
        authToken: String?,
        acceptJSON: Bool,
        timeoutInterval: TimeInterval = 15.0
    ) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutInterval)
        if acceptJSON {
            request.setValue("application/vnd.github+json, application/json", forHTTPHeaderField: "Accept")
        }
        request.setValue("\(appName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        if let token = authToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // MARK: - Version Comparison & Feed Parsing

    /// Compares two semantic version strings (including pre-release tags and optional build numbers).
    /// Returns `true` iff `(candidateVersion, candidateBuild)` is strictly newer than `(currentVersion, currentBuild)`.
    public nonisolated static func isNewer(
        candidateVersion: String,
        candidateBuild: Int? = nil,
        thanVersion currentVersion: String,
        currentBuild: Int? = nil
    ) -> Bool {
        let cand = parseVersion(candidateVersion)
        let curr = parseVersion(currentVersion)
        let count = max(cand.core.count, curr.core.count)
        for i in 0..<count {
            let a = i < cand.core.count ? cand.core[i] : 0
            let b = i < curr.core.count ? curr.core[i] : 0
            if a != b { return a > b }
        }
        switch (cand.preRelease, curr.preRelease) {
        case (nil, .some): return true
        case (.some, nil): return false
        case let (lPre?, rPre?) where lPre != rPre:
            return lPre.localizedStandardCompare(rPre) == .orderedDescending
        default:
            break
        }
        if let cb = candidateBuild, let curB = currentBuild {
            return cb > curB
        }
        return false
    }

    private nonisolated static func parseVersion(_ raw: String) -> (core: [Int], preRelease: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
        let parts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreStr = parts.first.map(String.init) ?? trimmed
        let pre = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let core = coreStr.split(separator: ".").map { part in
            Int(part.prefix { $0.isNumber }) ?? 0
        }
        return (core, (pre?.isEmpty == false) ? pre : nil)
    }

    /// Parses either a custom JSON manifest (single-app or multi-app keyed by `bundleID`) or a GitHub Release JSON payload.
    public nonisolated static func parseRelease(from data: Data, bundleID: String, appName: String) throws -> ReleaseInfo {
        let json = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dict = json as? [String: Any] else {
            throw NSError(domain: "SimpleUpdater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: tr("Réponse JSON de mise à jour invalide.", "Invalid update JSON response.")
            ])
        }

        // Case 1: Multi-app family manifest keyed by bundleID or appName
        if let sub = (dict[bundleID] as? [String: Any]) ?? (dict[appName] as? [String: Any]) {
            return try parseManifestDictionary(sub)
        }

        // Case 2: Direct manifest dictionary (`{"version": "...", "url": "..."}`)
        if dict["version"] != nil, (dict["url"] != nil || dict["download_url"] != nil) {
            return try parseManifestDictionary(dict)
        }

        // Case 3: GitHub Releases API (`tag_name`, `assets`, `body`)
        if let tagName = dict["tag_name"] as? String {
            let cleanVersion = tagName.replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
            let body = dict["body"] as? String
            let htmlURL = (dict["html_url"] as? String).flatMap(URL.init(string:))
            let assets = dict["assets"] as? [[String: Any]] ?? []

            let matchingAsset = assets.first { asset in
                guard let name = (asset["name"] as? String)?.lowercased() else { return false }
                return name.hasSuffix(".zip") && name.contains(appName.lowercased())
            } ?? assets.first { asset in
                guard let name = (asset["name"] as? String)?.lowercased() else { return false }
                return name.hasSuffix(".zip")
            }

            if let asset = matchingAsset,
               let urlStr = asset["browser_download_url"] as? String,
               let url = URL(string: urlStr) {
                return ReleaseInfo(
                    version: cleanVersion,
                    build: nil,
                    downloadURL: url,
                    sha256: extractSHA256(from: body),
                    notesFR: body,
                    notesEN: body,
                    htmlURL: htmlURL
                )
            }
        }

        throw NSError(domain: "SimpleUpdater", code: 2, userInfo: [
            NSLocalizedDescriptionKey: tr(
                "Aucune mise à jour publiée pour \(appName).",
                "No published update found for \(appName)."
            )
        ])
    }

    private nonisolated static func parseManifestDictionary(_ dict: [String: Any]) throws -> ReleaseInfo {
        guard let version = dict["version"] as? String,
              let urlStr = (dict["url"] as? String) ?? (dict["download_url"] as? String),
              let url = URL(string: urlStr) else {
            throw NSError(domain: "SimpleUpdater", code: 3, userInfo: [
                NSLocalizedDescriptionKey: tr("Manifeste de mise à jour incomplet.", "Incomplete update manifest.")
            ])
        }
        let build = (dict["build"] as? Int) ?? (dict["build"] as? String).flatMap(Int.init)
        let sha256 = (dict["sha256"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notesFR = (dict["notes_fr"] as? String) ?? (dict["notes"] as? String)
        let notesEN = (dict["notes_en"] as? String) ?? (dict["notes"] as? String)
        let htmlURL = (dict["html_url"] as? String).flatMap(URL.init(string:))
        return ReleaseInfo(
            version: version.replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression),
            build: build,
            downloadURL: url,
            sha256: sha256?.isEmpty == true ? nil : sha256,
            notesFR: notesFR,
            notesEN: notesEN,
            htmlURL: htmlURL
        )
    }

    private nonisolated static func extractSHA256(from text: String?) -> String? {
        guard let text else { return nil }
        let pattern = "(?i)sha256\\s*[:=]\\s*([0-9a-f]{64})"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range]).lowercased()
    }

    public nonisolated static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public nonisolated static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public nonisolated static func verifySHA256(of data: Data, expected: String?) -> Bool {
        guard let expected = expected?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !expected.isEmpty else {
            return true
        }
        return sha256Hex(of: data) == expected
    }

    // MARK: - Network Check & Streaming Atomic Installation

    public func checkForUpdates(silent: Bool = false) {
        guard let feedURL = configuredFeedURL else {
            if !silent {
                state = .failed(Self.tr(
                    "Canal de mise à jour non configuré (SimpleUpdateURL manquant).",
                    "Update feed not configured (missing SimpleUpdateURL)."
                ))
            }
            return
        }
        if !silent {
            state = .checking
        }
        let bundleID = self.bundleID
        let appName = self.appName
        let currentVersion = self.currentVersion
        let currentBuild = self.currentBuild
        let authToken = self.configuredAuthToken
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: defaultsPrefix + "lastUpdateCheckTimestamp")

        Task.detached(priority: .utility) {
            do {
                let request = Self.makeRequest(
                    for: feedURL,
                    appName: appName,
                    currentVersion: currentVersion,
                    authToken: authToken,
                    acceptJSON: true,
                    timeoutInterval: 10.0
                )

                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 404 {
                        await MainActor.run {
                            if !silent {
                                self.state = .upToDate(currentVersion)
                            }
                        }
                        return
                    }
                    guard (200...299).contains(http.statusCode) else {
                        throw NSError(domain: "SimpleUpdater", code: http.statusCode, userInfo: [
                            NSLocalizedDescriptionKey: Self.tr(
                                "Erreur serveur HTTP \(http.statusCode).",
                                "Server returned HTTP \(http.statusCode)."
                            )
                        ])
                    }
                }
                let release = try Self.parseRelease(from: data, bundleID: bundleID, appName: appName)
                let newer = Self.isNewer(
                    candidateVersion: release.version,
                    candidateBuild: release.build,
                    thanVersion: currentVersion,
                    currentBuild: currentBuild
                )
                await MainActor.run {
                    if newer {
                        self.state = .updateAvailable(release)
                    } else if !silent {
                        self.state = .upToDate(currentVersion)
                    }
                }
            } catch {
                await MainActor.run {
                    if !silent {
                        self.state = .failed(error.localizedDescription)
                    }
                }
            }
        }
    }

    public func downloadAndInstall(_ release: ReleaseInfo) {
        state = .downloading(0.02)
        let appName = self.appName
        let currentVersion = self.currentVersion
        let authToken = self.configuredAuthToken

        Task.detached(priority: .userInitiated) {
            do {
                let tempRoot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("SimpleUpdater-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
                let zipFile = tempRoot.appendingPathComponent("\(appName).zip")
                let extractDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)

                let request = Self.makeRequest(
                    for: release.downloadURL,
                    appName: appName,
                    currentVersion: currentVersion,
                    authToken: authToken,
                    acceptJSON: false,
                    timeoutInterval: 300.0
                )

                try await Self.downloadFile(request: request, destination: zipFile) { fraction in
                    Task { @MainActor in
                        self.state = .downloading(max(0.02, min(0.98, fraction)))
                    }
                }

                if let expectedSHA = release.sha256?.lowercased(), !expectedSHA.isEmpty {
                    let actualSHA = try Self.sha256Hex(ofFileAt: zipFile)
                    guard actualSHA == expectedSHA else {
                        throw NSError(domain: "SimpleUpdater", code: 10, userInfo: [
                            NSLocalizedDescriptionKey: Self.tr(
                                "Empreinte SHA-256 invalide (attendu \(expectedSHA.prefix(10))…, reçu \(actualSHA.prefix(10))…).",
                                "SHA-256 checksum mismatch (expected \(expectedSHA.prefix(10))…, got \(actualSHA.prefix(10))…)."
                            )
                        ])
                    }
                }

                await MainActor.run { self.state = .installing }

                try Self.runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipFile.path, extractDir.path])

                guard let newAppURL = Self.findAppBundle(in: extractDir, preferredName: "\(appName).app") else {
                    throw NSError(domain: "SimpleUpdater", code: 11, userInfo: [
                        NSLocalizedDescriptionKey: Self.tr("Aucun bundle .app trouvé dans l'archive.", "No .app bundle found in archive.")
                    ])
                }

                try Self.verifyCodeSignature(of: newAppURL)

                let destURL = Self.targetInstallURL(appName: appName)
                try Self.launchSwapAndRestartScript(newAppURL: newAppURL, destURL: destURL)

                await MainActor.run {
                    NSApp.terminate(nil)
                }
            } catch {
                await MainActor.run {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    private nonisolated static func downloadFile(
        request: URLRequest,
        destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let delegate = StreamingDownloadDelegate(
                destination: destination,
                onProgress: onProgress,
                completion: { result in
                    continuation.resume(with: result)
                }
            )
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            delegate.session = session
            let task = session.downloadTask(with: request)
            task.resume()
        }
    }

    private nonisolated static func targetInstallURL(appName: String) -> URL {
        let currentURL = Bundle.main.bundleURL
        if currentURL.pathExtension == "app" {
            return currentURL
        }
        return URL(fileURLWithPath: "/Applications/\(appName).app")
    }

    private nonisolated static func findAppBundle(in directory: URL, preferredName: String) -> URL? {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            if let exact = items.first(where: { $0.lastPathComponent == preferredName }) {
                return exact
            }
            if let anyApp = items.first(where: { $0.pathExtension == "app" }) {
                return anyApp
            }
        }
        return nil
    }

    private nonisolated static func verifyCodeSignature(of appURL: URL) throws {
        try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", appURL.path])

        let currentAppURL = Bundle.main.bundleURL
        if currentAppURL.pathExtension == "app",
           let currentTeam = teamIdentifier(of: currentAppURL),
           !currentTeam.isEmpty,
           currentTeam != "not set" {
            let newTeam = teamIdentifier(of: appURL)
            guard newTeam == currentTeam else {
                throw NSError(domain: "SimpleUpdater", code: 12, userInfo: [
                    NSLocalizedDescriptionKey: tr(
                        "Certificat développeur différent (\(newTeam ?? "inconnu") ≠ \(currentTeam)).",
                        "Developer certificate mismatch (\(newTeam ?? "unknown") ≠ \(currentTeam))."
                    )
                ])
            }
        }
    }

    private nonisolated static func teamIdentifier(of appURL: URL) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", appURL.path]
        let pipe = Pipe()
        proc.standardError = pipe
        proc.standardOutput = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return nil }
        for line in output.split(separator: "\n") where line.hasPrefix("TeamIdentifier=") {
            return String(line.dropFirst("TeamIdentifier=".count))
        }
        return nil
    }

    internal nonisolated static func runProcess(_ path: String, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(domain: "SimpleUpdater", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: errText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? tr("Échec de la commande \(path)", "Command \(path) failed")
                    : errText.trimmingCharacters(in: .whitespacesAndNewlines)
            ])
        }
    }

    public nonisolated static func makeSwapScript() -> String {
        """
        set -eu
        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 50 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        STAGED="${DEST}.new"
        BACKUP="${DEST}.bak"
        rm -rf "$STAGED" "$BACKUP"
        /usr/bin/ditto "$NEW_APP" "$STAGED"
        /usr/bin/xattr -dr com.apple.quarantine "$STAGED" 2>/dev/null || true
        if [ -e "$DEST" ]; then
            mv "$DEST" "$BACKUP"
        fi
        if mv "$STAGED" "$DEST"; then
            rm -rf "$BACKUP" 2>/dev/null || true
        else
            if [ -e "$BACKUP" ]; then mv "$BACKUP" "$DEST" 2>/dev/null || true; fi
            rm -rf "$STAGED" "$TEMP_ROOT" 2>/dev/null || true
            exit 1
        fi
        /usr/bin/open "$DEST"
        rm -rf "$TEMP_ROOT" 2>/dev/null || true
        """
    }

    private nonisolated static func launchSwapAndRestartScript(newAppURL: URL, destURL: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", makeSwapScript()]
        var env = ProcessInfo.processInfo.environment
        env["PID"] = "\(ProcessInfo.processInfo.processIdentifier)"
        env["NEW_APP"] = newAppURL.path
        env["DEST"] = destURL.path
        env["TEMP_ROOT"] = newAppURL.deletingLastPathComponent().deletingLastPathComponent().path
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }
}

private final class StreamingDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Double) -> Void
    private var completion: ((Result<Void, Error>) -> Void)?
    private let lock = NSLock()
    private var lastReportedFraction: Double = -1
    var session: URLSession?

    init(
        destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        self.destination = destination
        self.onProgress = onProgress
        self.completion = completion
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let cb = completion
        completion = nil
        let sess = session
        session = nil
        lock.unlock()
        sess?.finishTasksAndInvalidate()
        cb?(result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        lock.lock()
        let delta = fraction - lastReportedFraction
        let shouldReport = delta >= 0.01 || fraction >= 0.99
        if shouldReport { lastReportedFraction = fraction }
        lock.unlock()
        if shouldReport {
            onProgress(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            finish(.failure(NSError(domain: "SimpleUpdater", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: SimpleUpdater.tr(
                    "Échec du téléchargement (HTTP \(http.statusCode)).",
                    "Download failed (HTTP \(http.statusCode))."
                )
            ])))
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: location, to: destination)
            finish(.success(()))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }
}
