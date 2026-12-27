//
//  SoftwareUpdateService.swift
//  AMRMac
//
//  Headless-safe GitHub Releases OTA update checker & cryptographically verified self-updater.
//  Enforces HTTPS GitHub host allowlisting, SHA-256 digest verification, Apple Developer ID
//  code-signature + TeamIdentifier matching, and Gatekeeper (`spctl`) pre-flight validation
//  so headless Mac mini servers restart cleanly with zero LaunchServices quarantine dialogs.
//

import AppKit
import CryptoKit
import Darwin
import Foundation

public enum SoftwareUpdatePhase: String, Codable, Equatable, Sendable {
    case idle = "idle"
    case checking = "checking"
    case upToDate = "up_to_date"
    case updateAvailable = "update_available"
    case downloading = "downloading"
    case verifying = "verifying"
    case installing = "installing"
    case restarting = "restarting"
    case error = "error"
}

public struct SoftwareReleaseInfo: Codable, Equatable, Sendable {
    public let version: String
    public let tagName: String
    public let title: String
    public let notesSummary: String
    public let htmlURL: String
    public let dmgDownloadURL: String
    public let sha256DownloadURL: String?
    public let dmgSizeBytes: Int64
    public let publishedAt: String

    public init(
        version: String,
        tagName: String,
        title: String,
        notesSummary: String,
        htmlURL: String,
        dmgDownloadURL: String,
        sha256DownloadURL: String?,
        dmgSizeBytes: Int64,
        publishedAt: String
    ) {
        self.version = version
        self.tagName = tagName
        self.title = title
        self.notesSummary = notesSummary
        self.htmlURL = htmlURL
        self.dmgDownloadURL = dmgDownloadURL
        self.sha256DownloadURL = sha256DownloadURL
        self.dmgSizeBytes = dmgSizeBytes
        self.publishedAt = publishedAt
    }

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "version": version,
            "tag_name": tagName,
            "title": title,
            "notes_summary": notesSummary,
            "html_url": htmlURL,
            "dmg_download_url": dmgDownloadURL,
            "dmg_size_bytes": dmgSizeBytes,
            "published_at": publishedAt
        ]
        if let shaURL = sha256DownloadURL {
            dict["sha256_download_url"] = shaURL
        }
        return dict
    }
}

public final class SoftwareUpdateService: @unchecked Sendable {
    public static let shared = SoftwareUpdateService()

    public static let fallbackAppVersion = "3.1.1"
    public static let expectedBundleIdentifier = "org.ksholokhov.amr.mac"
    public static let expectedDeveloperTeamID = "886CSW93R8"
    public static let defaultReleasePageURLString = "https://github.com/1orgar/amr/releases/latest"
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/1orgar/amr/releases/latest")!
    public static let periodicCheckIntervalSeconds: TimeInterval = 6.0 * 3600.0

    private static let isTestingEnvironment: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }()

    private let lock = NSLock()
    private var _phase: SoftwareUpdatePhase = .idle
    private var _latestRelease: SoftwareReleaseInfo?
    private var _downloadProgress: Double = 0.0
    private var _downloadedBytes: Int64 = 0
    private var _totalBytes: Int64 = 0
    private var _lastCheckedAt: Date?
    private var _lastErrorMessage: String?
    private var _isPeriodicTimerStarted = false
    private var _periodicTimer: DispatchSourceTimer?
    private var _isOperationInFlight = false
    private var _lastProgressBroadcastTime: TimeInterval = 0
    private var _lastRemoteCheckRequestMono: TimeInterval = 0

    public var onStateChanged: (@Sendable ([String: Any]) -> Void)?

    // MARK: - Testing Hooks

    internal var overrideCurrentVersionForTesting: String?
    internal var overrideBundleURLForTesting: URL?
    internal var mockFetchLatestReleaseJSONForTesting: (@Sendable () async throws -> Data)?
    internal var mockInstallHandlerForTesting: (@Sendable (SoftwareReleaseInfo, @Sendable (SoftwareUpdatePhase, Double) -> Void) async throws -> Void)?

    private init() {}

    // MARK: - Version & Self-Update Eligibility

    public var currentVersion: String {
        lock.withLock {
            if let ov = overrideCurrentVersionForTesting, !ov.isEmpty {
                return Self.normalizeVersionString(ov)
            }
            if let infoVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                let norm = Self.normalizeVersionString(infoVer)
                // Under `swift test`, Bundle.main is `xctest` (e.g. 16.x/26.x); check bundle identifier!
                let bundleId = Bundle.main.bundleIdentifier ?? ""
                if bundleId == Self.expectedBundleIdentifier && !norm.isEmpty {
                    return norm
                }
            }
            return Self.fallbackAppVersion
        }
    }

    public static func normalizeVersionString(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True if `candidate` is strictly newer than `current` according to SemVer (`major.minor.patch[-prerelease]`).
    public static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let candNorm = normalizeVersionString(candidate)
        let curNorm = normalizeVersionString(current)
        guard !candNorm.isEmpty, !curNorm.isEmpty, candNorm != curNorm else { return false }

        let candParts = candNorm.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let curParts = curNorm.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)

        let candCore = candParts[0].split(separator: ".").map { Int($0) ?? 0 }
        let curCore = curParts[0].split(separator: ".").map { Int($0) ?? 0 }
        let maxCount = max(candCore.count, curCore.count, 3)

        for i in 0..<maxCount {
            let a = i < candCore.count ? candCore[i] : 0
            let b = i < curCore.count ? curCore[i] : 0
            if a != b {
                return a > b
            }
        }

        let candPre = candParts.count > 1 ? String(candParts[1]) : ""
        let curPre = curParts.count > 1 ? String(curParts[1]) : ""
        // Stable release (`""`) is newer than pre-release (`"rc.1"`) of the same core version
        if candPre.isEmpty && !curPre.isEmpty { return true }
        if !candPre.isEmpty && curPre.isEmpty { return false }
        return candPre.localizedStandardCompare(curPre) == .orderedDescending
    }

    public static func isAllowedPrimaryGitHubReleaseDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil && url.password == nil,
              url.host?.lowercased() == "github.com" else {
            return false
        }
        return url.path.lowercased().hasPrefix("/1orgar/amr/releases/download/")
    }

    public static func isAllowedGitHubReleaseAssetURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil && url.password == nil,
              let host = url.host?.lowercased() else {
            return false
        }
        if host == "github.com" {
            return url.path.lowercased().hasPrefix("/1orgar/amr/releases/download/")
        }
        if host == "objects.githubusercontent.com" || host == "release-assets.githubusercontent.com" {
            return true
        }
        return false
    }

    public static func sanitizeGitHubReleasePageURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              url.user == nil && url.password == nil,
              url.host?.lowercased() == "github.com",
              url.path.lowercased().hasPrefix("/1orgar/amr/") else {
            return defaultReleasePageURLString
        }
        return url.absoluteString
    }

    public static func extractSHA256Hex(from text: String) -> String? {
        let tokens = text
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        for token in tokens where token.count == 64 {
            let isHex = token.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
            }
            if isHex {
                return token
            }
        }
        return nil
    }

    public func evaluateSelfUpdateEligibility() -> (canInstall: Bool, reason: String?) {
        let targetURL: URL = lock.withLock {
            overrideBundleURLForTesting ?? Bundle.main.bundleURL
        }
        let path = targetURL.standardizedFileURL.path
        guard targetURL.pathExtension.lowercased() == "app" else {
            return (
                false,
                AMRLocalization.tr(
                    "Running outside an .app bundle (development build)",
                    "Запущено вне пакета .app (режим разработки)"
                )
            )
        }
        if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") {
            return (
                false,
                AMRLocalization.tr(
                    "Move Audio & Music Remote.app to /Applications before updating",
                    "Переместите Audio & Music Remote.app в папку /Applications перед обновлением"
                )
            )
        }
        var fs = statfs()
        if statfs(path, &fs) == 0 && (fs.f_flags & UInt32(MNT_RDONLY)) != 0 {
            return (
                false,
                AMRLocalization.tr(
                    "Application volume is read-only — move the app to /Applications",
                    "Том приложения доступен только для чтения — переместите приложение в /Applications"
                )
            )
        }
        let parentPath = targetURL.deletingLastPathComponent().path
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parentPath) && fm.isWritableFile(atPath: path) else {
            return (
                false,
                AMRLocalization.tr(
                    "Application folder requires macOS administrator privileges to overwrite",
                    "Папка приложения требует прав администратора macOS для перезаписи"
                )
            )
        }
        return (true, nil)
    }

    // MARK: - Snapshot & Serialization

    public var phase: SoftwareUpdatePhase {
        lock.withLock { _phase }
    }

    public var latestRelease: SoftwareReleaseInfo? {
        lock.withLock { _latestRelease }
    }

    public var isUpdateAvailable: Bool {
        let cur = currentVersion
        return lock.withLock {
            guard let rel = _latestRelease else { return false }
            return Self.isVersion(rel.version, newerThan: cur)
        }
    }

    public func statusDictionary() -> [String: Any] {
        let curVer = currentVersion
        let eligibility = evaluateSelfUpdateEligibility()
        return lock.withLock {
            let hasUpdate: Bool = {
                guard let rel = _latestRelease else { return false }
                return Self.isVersion(rel.version, newerThan: curVer)
            }()
            var dict: [String: Any] = [
                "current_version": curVer,
                "phase": _phase.rawValue,
                "update_available": hasUpdate,
                "is_busy": _isOperationInFlight,
                "progress": _downloadProgress,
                "downloaded_bytes": _downloadedBytes,
                "total_bytes": _totalBytes,
                "can_install_remotely": eligibility.canInstall
            ]
            if let reason = eligibility.reason {
                dict["cannot_install_reason"] = reason
            }
            if let checked = _lastCheckedAt {
                dict["last_checked_at"] = checked.timeIntervalSince1970
            }
            if let err = _lastErrorMessage, !err.isEmpty {
                dict["error"] = err
            }
            if let rel = _latestRelease {
                dict["latest_version"] = rel.version
                dict["release"] = rel.toDictionary()
            } else {
                dict["latest_version"] = curVer
            }
            return dict
        }
    }

    private func notifyListeners(throttledProgress: Bool = false) {
        if throttledProgress {
            let now = ProcessInfo.processInfo.systemUptime
            let shouldEmit: Bool = lock.withLock {
                if now - _lastProgressBroadcastTime < 0.22 && _downloadProgress < 0.999 {
                    return false
                }
                _lastProgressBroadcastTime = now
                return true
            }
            guard shouldEmit else { return }
        }
        let payload = statusDictionary()
        let cb = lock.withLock { onStateChanged }
        cb?(payload)
    }

    // MARK: - Periodic Automatic Background Check

    public func startPeriodicChecksIfNeeded() {
        guard !Self.isTestingEnvironment else { return }
        let shouldStart: Bool = lock.withLock {
            guard !_isPeriodicTimerStarted else { return false }
            _isPeriodicTimerStarted = true
            return true
        }
        guard shouldStart else { return }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 14.0, repeating: Self.periodicCheckIntervalSeconds, leeway: .seconds(60))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            Task.detached(priority: .utility) {
                _ = await self.checkForUpdates(userInitiated: false)
            }
        }
        lock.withLock { _periodicTimer = timer }
        timer.resume()
    }

    public func checkOnWakeIfStale() {
        checkInBackgroundIfStale(maxAgeSeconds: Self.periodicCheckIntervalSeconds)
    }

    public func checkInBackgroundIfStale(maxAgeSeconds: TimeInterval = 1800.0) {
        guard !Self.isTestingEnvironment else { return }
        let isStale: Bool = lock.withLock {
            guard !_isOperationInFlight else { return false }
            guard let last = _lastCheckedAt else { return true }
            return Date().timeIntervalSince(last) >= maxAgeSeconds
        }
        guard isStale else { return }
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.checkForUpdates(userInitiated: false)
        }
    }

    internal func resetForTesting() {
        lock.withLock {
            _phase = .idle
            _latestRelease = nil
            _downloadProgress = 0.0
            _downloadedBytes = 0
            _totalBytes = 0
            _lastCheckedAt = nil
            _lastErrorMessage = nil
            _isOperationInFlight = false
            overrideCurrentVersionForTesting = nil
            overrideBundleURLForTesting = nil
            mockFetchLatestReleaseJSONForTesting = nil
            mockInstallHandlerForTesting = nil
        }
    }

    // MARK: - 1. Check for Updates (GitHub Releases REST API)

    public func checkForUpdatesFromRemoteClient() async -> [String: Any] {
        let nowMono = ProcessInfo.processInfo.systemUptime
        let shouldThrottle: Bool = lock.withLock {
            if _lastRemoteCheckRequestMono > 0 && (nowMono - _lastRemoteCheckRequestMono) < 15.0 && _lastCheckedAt != nil {
                return true
            }
            _lastRemoteCheckRequestMono = nowMono
            return false
        }
        if shouldThrottle {
            return statusDictionary()
        }
        return await checkForUpdates(userInitiated: true)
    }

    @discardableResult
    public func checkForUpdates(userInitiated: Bool = true) async -> [String: Any] {
        let acquired: Bool = lock.withLock {
            guard !_isOperationInFlight else { return false }
            _isOperationInFlight = true
            _phase = .checking
            _lastErrorMessage = nil
            return true
        }
        guard acquired else {
            return statusDictionary()
        }
        notifyListeners()

        do {
            let data = try await fetchLatestReleasePayload()
            let parsed = try Self.parseGitHubReleaseJSON(data)
            let curVer = currentVersion
            let hasNewer = Self.isVersion(parsed.version, newerThan: curVer)

            lock.withLock {
                _latestRelease = parsed
                _lastCheckedAt = Date()
                _lastErrorMessage = nil
                _phase = hasNewer ? .updateAvailable : .upToDate
                _downloadProgress = 0.0
                _downloadedBytes = 0
                _totalBytes = parsed.dmgSizeBytes
                _isOperationInFlight = false
            }
            if hasNewer {
                NSLog("[SoftwareUpdate] ⬆️ New AMR release available: v%@ (current: v%@)", parsed.version, curVer)
            } else if userInitiated {
                NSLog("[SoftwareUpdate] ✅ AMR is up to date (v%@)", curVer)
            }
        } catch {
            let msg = error.localizedDescription
            if userInitiated {
                NSLog("[SoftwareUpdate] ⚠️ Update check failed: %@", msg)
            }
            lock.withLock {
                _lastCheckedAt = Date()
                if userInitiated {
                    _lastErrorMessage = msg
                    _phase = (_latestRelease != nil && Self.isVersion(_latestRelease!.version, newerThan: currentVersion))
                        ? .updateAvailable
                        : .error
                } else {
                    _phase = (_latestRelease != nil && Self.isVersion(_latestRelease!.version, newerThan: currentVersion))
                        ? .updateAvailable
                        : .idle
                }
                _isOperationInFlight = false
            }
        }

        notifyListeners()
        return statusDictionary()
    }

    private func fetchLatestReleasePayload() async throws -> Data {
        if let mock = lock.withLock({ mockFetchLatestReleaseJSONForTesting }) {
            return try await mock()
        }
        let apiRedirectDelegate = AllowedGitHubAPIRedirectDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12.0
        cfg.timeoutIntervalForResource = 20.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg, delegate: apiRedirectDelegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: Self.latestReleaseAPIURL)
        req.httpMethod = "GET"
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("AMR-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await session.data(for: req)
        guard data.count <= 2 * 1024 * 1024 else {
            throw Self.makeError(
                AMRLocalization.tr("GitHub Release payload exceeded 2 MB limit", "Ответ GitHub Releases превысил лимит 2 МБ")
            )
        }
        guard let http = resp as? HTTPURLResponse else {
            throw Self.makeError(
                AMRLocalization.tr("Invalid response from GitHub Releases", "Некорректный ответ от GitHub Releases")
            )
        }
        guard (200...299).contains(http.statusCode) else {
            throw Self.makeError(
                AMRLocalization.tr(
                    "GitHub Releases returned HTTP \(http.statusCode)",
                    "Сервер GitHub Releases вернул ошибку HTTP \(http.statusCode)"
                )
            )
        }
        return data
    }

    public static func parseGitHubReleaseJSON(_ data: Data) throws -> SoftwareReleaseInfo {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw makeError(
                AMRLocalization.tr("Malformed GitHub Release JSON", "Неверный формат JSON релиза GitHub")
            )
        }
        if (json["draft"] as? Bool) == true || (json["prerelease"] as? Bool) == true {
            throw makeError(
                AMRLocalization.tr("Latest GitHub entry is a draft/prerelease", "Последняя запись на GitHub является черновиком или пре-релизом")
            )
        }
        let tagName = ((json["tag_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normVersion = normalizeVersionString(tagName)
        guard !normVersion.isEmpty else {
            throw makeError(
                AMRLocalization.tr("Missing tag_name in GitHub Release", "В релизе GitHub отсутствует tag_name")
            )
        }

        let rawTitle = ((json["name"] as? String) ?? tagName).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "v\(normVersion)" : rawTitle
        let htmlURL = sanitizeGitHubReleasePageURL((json["html_url"] as? String) ?? defaultReleasePageURLString)
        let publishedAt = ((json["published_at"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBody = ((json["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let notesSummary = summarizeMarkdownReleaseNotes(rawBody)

        let assets = (json["assets"] as? [[String: Any]]) ?? []
        var dmgURLStr: String?
        var dmgSize: Int64 = 0
        var shaURLStr: String?

        for asset in assets {
            let name = ((asset["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let dlURL = ((asset["browser_download_url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsedURL = URL(string: dlURL), isAllowedPrimaryGitHubReleaseDownloadURL(parsedURL) else {
                continue
            }
            if name == "AMR-Universal.dmg" || (dmgURLStr == nil && name.lowercased().hasSuffix(".dmg")) {
                dmgURLStr = dlURL
                dmgSize = (asset["size"] as? NSNumber)?.int64Value ?? Int64((asset["size"] as? Int) ?? 0)
            } else if name == "AMR-Universal.dmg.sha256" || name.lowercased().hasSuffix(".dmg.sha256") {
                shaURLStr = dlURL
            }
        }

        guard let validDMG = dmgURLStr else {
            throw makeError(
                AMRLocalization.tr(
                    "Release v\(normVersion) does not contain a verified AMR-Universal.dmg asset",
                    "Релиз v\(normVersion) не содержит образа AMR-Universal.dmg"
                )
            )
        }

        return SoftwareReleaseInfo(
            version: normVersion,
            tagName: tagName,
            title: title,
            notesSummary: notesSummary,
            htmlURL: htmlURL,
            dmgDownloadURL: validDMG,
            sha256DownloadURL: shaURLStr,
            dmgSizeBytes: dmgSize,
            publishedAt: publishedAt
        )
    }

    private static func summarizeMarkdownReleaseNotes(_ markdown: String) -> String {
        guard !markdown.isEmpty else { return "" }
        var lines: [String] = []
        for rawLine in markdown.components(separatedBy: .newlines) {
            let t = rawLine.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("<") || t.hasPrefix("![") || t.hasPrefix("---") || t.hasPrefix("🌐") {
                continue
            }
            if t.hasPrefix("# ") { continue }
            let cleaned = t
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
            lines.append(cleaned)
            if lines.count >= 6 { break }
        }
        let joined = lines.joined(separator: "\n")
        return joined.count > 520 ? String(joined.prefix(517)) + "…" : joined
    }

    // MARK: - 2. Cryptographically Verified OTA Download, Gatekeeper Pre-Flight & Headless Swap

    @discardableResult
    public func startInstallUpdate() async -> [String: Any] {
        // Refresh release metadata first if we haven't checked yet
        if latestRelease == nil {
            _ = await checkForUpdates(userInitiated: true)
        }

        let curVer = currentVersion
        let eligibility = evaluateSelfUpdateEligibility()

        let targetRelease: SoftwareReleaseInfo
        let canProceed: (ok: Bool, err: String?) = lock.withLock {
            if _isOperationInFlight {
                return (false, AMRLocalization.tr("An update operation is already in progress", "Операция обновления уже выполняется"))
            }
            guard let rel = _latestRelease, Self.isVersion(rel.version, newerThan: curVer) else {
                return (false, AMRLocalization.tr("AMR is already on the latest version (v\(curVer))", "Уже установлена актуальная версия AMR (v\(curVer))"))
            }
            guard eligibility.canInstall else {
                return (false, eligibility.reason ?? AMRLocalization.tr("Automatic installation is unavailable", "Автоматическая установка недоступна"))
            }
            _isOperationInFlight = true
            _phase = .downloading
            _downloadProgress = 0.01
            _downloadedBytes = 0
            _totalBytes = rel.dmgSizeBytes
            _lastErrorMessage = nil
            return (true, nil)
        }

        if !canProceed.ok {
            if let errMsg = canProceed.err, !lock.withLock({ _isOperationInFlight }) {
                lock.withLock {
                    _lastErrorMessage = errMsg
                    if _latestRelease == nil { _phase = .error }
                }
                notifyListeners()
            }
            return statusDictionary()
        }

        guard let release = latestRelease else {
            lock.withLock { _isOperationInFlight = false }
            return statusDictionary()
        }
        targetRelease = release
        notifyListeners()

        do {
            if let mockInstaller = lock.withLock({ mockInstallHandlerForTesting }) {
                try await mockInstaller(targetRelease) { [weak self] phase, prog in
                    guard let self = self else { return }
                    self.lock.withLock {
                        self._phase = phase
                        self._downloadProgress = prog
                    }
                    self.notifyListeners()
                }
                lock.withLock {
                    _isOperationInFlight = false
                }
                notifyListeners()
                return statusDictionary()
            }

            try await performVerifiedDownloadAndHeadlessSwap(release: targetRelease)
        } catch {
            let msg = error.localizedDescription
            NSLog("[SoftwareUpdate] ❌ Update installation failed: %@", msg)
            lock.withLock {
                _lastErrorMessage = msg
                _phase = .error
                _downloadProgress = 0.0
                _isOperationInFlight = false
            }
            notifyListeners()
        }

        return statusDictionary()
    }

    private func performVerifiedDownloadAndHeadlessSwap(release: SoftwareReleaseInfo) async throws {
        guard let dmgURL = URL(string: release.dmgDownloadURL),
              Self.isAllowedGitHubReleaseAssetURL(dmgURL) else {
            throw Self.makeError(
                AMRLocalization.tr("Untrusted update download URL blocked", "Заблокирован недоверенный URL загрузки обновления")
            )
        }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("amr-ota-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(workDir.path, mode_t(S_IRWXU))

        var keepWorkDirForDetachedSwap = false
        defer {
            if !keepWorkDirForDetachedSwap {
                try? fm.removeItem(at: workDir)
            }
        }

        // 1. Download mandatory SHA-256 digest published on the release (fail closed if absent)
        guard let shaURLStr = release.sha256DownloadURL,
              let shaURL = URL(string: shaURLStr),
              Self.isAllowedPrimaryGitHubReleaseDownloadURL(shaURL) else {
            throw Self.makeError(
                AMRLocalization.tr(
                    "Release is missing mandatory AMR-Universal.dmg.sha256 verification file",
                    "В релизе отсутствует обязательный файл проверки AMR-Universal.dmg.sha256"
                )
            )
        }
        let shaData = try await downloadSmallAllowedAsset(url: shaURL, maxBytes: 4096)
        guard let shaText = String(data: shaData, encoding: .utf8),
              let expectedSHA256 = Self.extractSHA256Hex(from: shaText) else {
            throw Self.makeError(
                AMRLocalization.tr("Invalid SHA-256 checksum file on GitHub Release", "Некорректный файл контрольной суммы SHA-256 в релизе")
            )
        }

        // 2. Stream AMR-Universal.dmg via non-quarantining URLSession with live progress telemetry
        let dmgLocalURL = workDir.appendingPathComponent("AMR-Universal.dmg")
        try await downloadDMGWithProgress(from: dmgURL, to: dmgLocalURL, expectedTotalBytes: release.dmgSizeBytes)

        // 3. Cryptographic SHA-256, Code-Signature, TeamID & Gatekeeper (`spctl`) Pre-Flight Verification
        lock.withLock {
            _phase = .verifying
            _downloadProgress = 1.0
        }
        notifyListeners()

        let actualHex = try Self.computeFileSHA256Hex(url: dmgLocalURL)
        guard actualHex.lowercased() == expectedSHA256.lowercased() else {
            throw Self.makeError(
                AMRLocalization.tr(
                    "SHA-256 checksum mismatch for AMR-Universal.dmg",
                    "Контрольная сумма SHA-256 образа AMR-Universal.dmg не совпала"
                )
            )
        }
        NSLog("[SoftwareUpdate] 🔐 Verified DMG SHA-256 checksum: %@", actualHex)

        let mountDir = workDir.appendingPathComponent("mnt", isDirectory: true)
        try fm.createDirectory(at: mountDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let attachRes = try Self.runProcess(
            executable: "/usr/bin/hdiutil",
            arguments: ["attach", "-nobrowse", "-noautoopen", "-owners", "off", "-noidme", "-readonly", "-mountpoint", mountDir.path, dmgLocalURL.path]
        )
        guard attachRes.exitCode == 0 else {
            throw Self.makeError(
                AMRLocalization.tr(
                    "Failed to mount update disk image (\(attachRes.stderr.prefix(120)))",
                    "Не удалось смонтировать образ обновления (\(attachRes.stderr.prefix(120)))"
                )
            )
        }

        var isMounted = true
        defer {
            if isMounted {
                _ = try? Self.runProcess(executable: "/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force"])
            }
        }

        let mountedAppURL = mountDir.appendingPathComponent("Audio & Music Remote.app", isDirectory: true)
        var st = stat()
        let lstatOK = mountedAppURL.path.withCString { cPath in lstat(cPath, &st) == 0 }
        let isRealDirNotSymlink = lstatOK && ((st.st_mode & S_IFMT) == S_IFDIR)
        let resolvedMountRoot = mountDir.resolvingSymlinksInPath().path
        let resolvedMountedApp = mountedAppURL.resolvingSymlinksInPath().path
        guard isRealDirNotSymlink,
              resolvedMountedApp.hasPrefix(resolvedMountRoot.hasSuffix("/") ? resolvedMountRoot : (resolvedMountRoot + "/")) else {
            throw Self.makeError(
                AMRLocalization.tr(
                    "Audio & Music Remote.app not found (or invalid symlink) inside update DMG",
                    "Внутри образа DMG не найдено корректное приложение Audio & Music Remote.app"
                )
            )
        }

        let targetAppURL = (lock.withLock { overrideBundleURLForTesting } ?? Bundle.main.bundleURL).standardizedFileURL
        // Pre-verify signature, Developer ID TeamIdentifier & Gatekeeper directly on the mounted read-only DMG bundle BEFORE copying into /Applications
        try Self.verifyStagedAppBundleSecurity(stagedAppURL: mountedAppURL, currentAppURL: targetAppURL, expectedMinVersion: release.version)

        let targetParentURL = targetAppURL.deletingLastPathComponent()
        let sameVolumeStagedAppURL = targetParentURL.appendingPathComponent(
            ".Audio & Music Remote.staged-\(UUID().uuidString.prefix(8)).app",
            isDirectory: true
        )
        try? fm.removeItem(at: sameVolumeStagedAppURL)

        let dittoRes = try Self.runProcess(
            executable: "/usr/bin/ditto",
            arguments: [mountedAppURL.path, sameVolumeStagedAppURL.path]
        )
        _ = try? Self.runProcess(executable: "/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force"])
        isMounted = false

        guard dittoRes.exitCode == 0, fm.fileExists(atPath: sameVolumeStagedAppURL.path) else {
            try? fm.removeItem(at: sameVolumeStagedAppURL)
            throw Self.makeError(
                AMRLocalization.tr(
                    "Failed to stage updated application bundle",
                    "Не удалось подготовить обновлённый пакет приложения"
                )
            )
        }

        do {
            try Self.verifyStagedAppBundleSecurity(stagedAppURL: sameVolumeStagedAppURL, currentAppURL: targetAppURL, expectedMinVersion: release.version)
        } catch {
            try? fm.removeItem(at: sameVolumeStagedAppURL)
            throw error
        }

        // 4. Broadcast `restarting`, spawn detached atomic swap helper, and gracefully terminate
        lock.withLock {
            _phase = .installing
        }
        notifyListeners()

        lock.withLock {
            _phase = .restarting
        }
        notifyListeners()
        try? await Task.sleep(nanoseconds: 320_000_000)

        do {
            try Self.spawnDetachedAtomicSwapHelper(
                currentPID: getpid(),
                stagedAppPath: sameVolumeStagedAppURL.path,
                targetAppPath: targetAppURL.path,
                workDirPath: workDir.path
            )
            keepWorkDirForDetachedSwap = true
        } catch {
            try? fm.removeItem(at: sameVolumeStagedAppURL)
            throw error
        }

        NSLog("[SoftwareUpdate] 🚀 Staged verified AMR v%@ — terminating for atomic swap & headless relaunch...", release.version)
        await MainActor.run {
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Code Signature, Team ID & Gatekeeper Verification

    internal static func verifyStagedAppBundleSecurity(
        stagedAppURL: URL,
        currentAppURL: URL,
        expectedMinVersion: String
    ) throws {
        let plistURL = stagedAppURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any] else {
            throw makeError(
                AMRLocalization.tr("Staged update is missing Contents/Info.plist", "В пакете обновления отсутствует Contents/Info.plist")
            )
        }
        let bundleID = (plist["CFBundleIdentifier"] as? String) ?? ""
        guard bundleID == expectedBundleIdentifier else {
            throw makeError(
                AMRLocalization.tr(
                    "Bundle identifier mismatch (\(bundleID))",
                    "Несовпадение идентификатора пакета (\(bundleID))"
                )
            )
        }
        let stagedVer = normalizeVersionString((plist["CFBundleShortVersionString"] as? String) ?? "")
        if !stagedVer.isEmpty && isVersion(expectedMinVersion, newerThan: stagedVer) {
            throw makeError(
                AMRLocalization.tr(
                    "Staged bundle version (\(stagedVer)) is older than expected (\(expectedMinVersion))",
                    "Версия внутри образа (\(stagedVer)) ниже ожидаемой (\(expectedMinVersion))"
                )
            )
        }

        let execURL = stagedAppURL.appendingPathComponent("Contents/MacOS/Audio & Music Remote")
        guard FileManager.default.isExecutableFile(atPath: execURL.path) else {
            throw makeError(
                AMRLocalization.tr("Staged update executable is missing", "В пакете обновления отсутствует исполняемый файл")
            )
        }

        let verifySig = try runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", stagedAppURL.path]
        )
        guard verifySig.exitCode == 0 else {
            throw makeError(
                AMRLocalization.tr(
                    "Apple code signature verification failed on update bundle",
                    "Проверка цифровой подписи Apple пакета обновления завершилась ошибкой"
                )
            )
        }

        let currentSigInfo = inspectCodesignIdentity(appURL: currentAppURL)
        let stagedSigInfo = inspectCodesignIdentity(appURL: stagedAppURL)

        let requiredTeam: String = {
            if let curTeam = currentSigInfo.teamID, !curTeam.isEmpty, curTeam != "not set" {
                return curTeam
            }
            return expectedDeveloperTeamID
        }()
        guard stagedSigInfo.isDeveloperID, stagedSigInfo.teamID == requiredTeam else {
            throw makeError(
                AMRLocalization.tr(
                    "Developer ID / Team ID verification failed on update (\(stagedSigInfo.teamID ?? "none"))",
                    "Подпись Developer ID или Team ID в обновлении не прошли проверку (\(stagedSigInfo.teamID ?? "нет"))"
                )
            )
        }

        // Mandatory pre-flight Gatekeeper assessment (`spctl --assess --type execute`):
        // confirms Apple Notarization is valid & stapled so macOS launches the updated binary with zero prompts.
        let spctlRes = try runProcess(
            executable: "/usr/sbin/spctl",
            arguments: ["--assess", "--type", "execute", stagedAppURL.path]
        )
        guard spctlRes.exitCode == 0 else {
            throw makeError(
                AMRLocalization.tr(
                    "macOS Gatekeeper rejected the update (notarization ticket missing or invalid)",
                    "macOS Gatekeeper отклонил пакет обновления (отсутствует или недействительна нотаризация Apple)"
                )
            )
        }
    }

    private static func inspectCodesignIdentity(appURL: URL) -> (teamID: String?, isDeveloperID: Bool) {
        guard let res = try? runProcess(executable: "/usr/bin/codesign", arguments: ["-dv", "--verbose=2", appURL.path]) else {
            return (nil, false)
        }
        let combined = res.stdout + "\n" + res.stderr
        var teamID: String?
        var isDevID = false
        for line in combined.components(separatedBy: .newlines) {
            if line.hasPrefix("TeamIdentifier=") {
                teamID = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if line.contains("Authority=Developer ID Application") {
                isDevID = true
            }
        }
        return (teamID, isDevID)
    }

    private static func spawnDetachedAtomicSwapHelper(
        currentPID: pid_t,
        stagedAppPath: String,
        targetAppPath: String,
        workDirPath: String
    ) throws {
        // Positional parameters ($1..$4) eliminate any shell-escaping / metacharacter risk
        let script = """
        OLD_PID="$1"
        STAGED_APP="$2"
        TARGET_APP="$3"
        WORK_DIR="$4"
        BACKUP_APP="${TARGET_APP}.prev-update"
        (
          i=0
          while kill -0 "$OLD_PID" 2>/dev/null && [ "$i" -lt 60 ]; do
            sleep 0.2
            i=$((i + 1))
          done
          if kill -0 "$OLD_PID" 2>/dev/null; then
            kill -TERM "$OLD_PID" 2>/dev/null || true
            sleep 1.5
          fi
          if kill -0 "$OLD_PID" 2>/dev/null; then
            rm -rf "$STAGED_APP" "$WORK_DIR" 2>/dev/null || true
            exit 1
          fi
          rm -rf "$BACKUP_APP" 2>/dev/null || true
          if [ -d "$TARGET_APP" ]; then
            if ! mv "$TARGET_APP" "$BACKUP_APP"; then
              rm -rf "$STAGED_APP" "$WORK_DIR" 2>/dev/null || true
              exit 1
            fi
          fi
          if mv "$STAGED_APP" "$TARGET_APP"; then
            rm -rf "$BACKUP_APP" "$WORK_DIR" 2>/dev/null || true
            /usr/bin/open "$TARGET_APP" >/dev/null 2>&1 || "$TARGET_APP/Contents/MacOS/Audio & Music Remote" >/dev/null 2>&1 &
          else
            if [ -d "$BACKUP_APP" ] && [ ! -d "$TARGET_APP" ]; then
              mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
              /usr/bin/open "$TARGET_APP" >/dev/null 2>&1 || "$TARGET_APP/Contents/MacOS/Audio & Music Remote" >/dev/null 2>&1 &
            fi
            rm -rf "$WORK_DIR" 2>/dev/null || true
            exit 1
          fi
        ) >/dev/null 2>&1 &
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "amr-ota-helper", "\(currentPID)", stagedAppPath, targetAppPath, workDirPath]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw makeError(
                AMRLocalization.tr("Failed to launch update helper process", "Не удалось запустить фоновый процесс установки обновления")
            )
        }
    }

    // MARK: - Download & Hashing Helpers

    private func downloadSmallAllowedAsset(url: URL, maxBytes: Int) async throws -> Data {
        let delegate = AllowedGitHubRedirectDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15.0
        cfg.timeoutIntervalForResource = 30.0
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.setValue("AMR-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), data.count <= maxBytes else {
            throw Self.makeError(
                AMRLocalization.tr("Failed to download SHA-256 verification file", "Не удалось загрузить файл контрольной суммы SHA-256")
            )
        }
        return data
    }

    private func downloadDMGWithProgress(from url: URL, to destinationURL: URL, expectedTotalBytes: Int64) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = DMGDownloadProgressDelegate(
                destinationURL: destinationURL,
                expectedTotalBytes: expectedTotalBytes,
                onProgress: { [weak self] written, total in
                    guard let self = self else { return }
                    let effTotal = total > 0 ? total : max(written, expectedTotalBytes)
                    let frac = effTotal > 0 ? min(0.99, max(0.01, Double(written) / Double(effTotal))) : 0.5
                    self.lock.withLock {
                        self._downloadedBytes = written
                        self._totalBytes = effTotal
                        self._downloadProgress = frac
                    }
                    self.notifyListeners(throttledProgress: true)
                },
                onComplete: { result in
                    cont.resume(with: result)
                }
            )
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30.0
            cfg.timeoutIntervalForResource = 600.0
            let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            var req = URLRequest(url: url)
            req.setValue("AMR-macOS/\(self.currentVersion)", forHTTPHeaderField: "User-Agent")
            let task = session.downloadTask(with: req)
            task.resume()
        }
    }

    public static func computeFileSHA256Hex(url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = try fh.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func runProcess(executable: String, arguments: [String]) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        // Drain stdout and stderr concurrently so >64 KB diagnostic output on either pipe never deadlocks waitUntilExit()
        final class PipeDataBox: @unchecked Sendable {
            var data = Data()
        }
        let outBox = PipeDataBox()
        let errBox = PipeDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(data: outBox.data, encoding: .utf8) ?? "",
            String(data: errBox.data, encoding: .utf8) ?? ""
        )
    }

    private static func makeError(_ description: String) -> NSError {
        NSError(domain: "SoftwareUpdateService", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}

private final class AllowedGitHubAPIRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              nextURL.scheme?.lowercased() == "https",
              nextURL.user == nil && nextURL.password == nil,
              nextURL.host?.lowercased() == "api.github.com" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class AllowedGitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url, SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(nextURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class DMGDownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let expectedTotalBytes: Int64
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let onComplete: @Sendable (Result<Void, Error>) -> Void
    private let lock = NSLock()
    private var completed = false

    init(
        destinationURL: URL,
        expectedTotalBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onComplete: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedTotalBytes = expectedTotalBytes
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    private func finishOnce(_ result: Result<Void, Error>, session: URLSession) {
        let shouldFire: Bool = lock.withLock {
            guard !completed else { return false }
            completed = true
            return true
        }
        guard shouldFire else { return }
        session.finishTasksAndInvalidate()
        onComplete(result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url, SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(nextURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedTotalBytes
        onProgress(totalBytesWritten, total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let err = NSError(
                domain: "SoftwareUpdateService",
                code: http.statusCode,
                userInfo: [
                    NSLocalizedDescriptionKey: AMRLocalization.tr(
                        "Failed to download update DMG (HTTP \(http.statusCode))",
                        "Ошибка загрузки образа обновления DMG (HTTP \(http.statusCode))"
                    )
                ]
            )
            finishOnce(.failure(err), session: session)
            return
        }
        do {
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.moveItem(at: location, to: destinationURL)
            finishOnce(.success(()), session: session)
        } catch {
            finishOnce(.failure(error), session: session)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            finishOnce(.failure(error), session: session)
        }
    }
}
