//
//  DiagnosticLogger.swift
//  AMRMac
//
//  Persistent file logger that captures all NSLog / stdout / stderr output
//  into ~/Library/Logs/AMR/amr.log with automatic multi-generation log rotation.
//

import AppKit
import Darwin
import Foundation

public struct LogRotationPreset: Equatable, Sendable {
    public let tag: Int
    public let maxFileSizeMB: Int
    public let maxBackupCount: Int

    public init(tag: Int, maxFileSizeMB: Int, maxBackupCount: Int) {
        self.tag = tag
        self.maxFileSizeMB = maxFileSizeMB
        self.maxBackupCount = maxBackupCount
    }

    public static let presets: [LogRotationPreset] = [
        LogRotationPreset(tag: 203, maxFileSizeMB: 2, maxBackupCount: 3),
        LogRotationPreset(tag: 505, maxFileSizeMB: 5, maxBackupCount: 5),
        LogRotationPreset(tag: 1005, maxFileSizeMB: 10, maxBackupCount: 5),
        LogRotationPreset(tag: 2510, maxFileSizeMB: 25, maxBackupCount: 10)
    ]

    public func localizedTitle(isEn: Bool) -> String {
        if isEn {
            return "\(maxFileSizeMB) MB × \(maxBackupCount) archives (up to \(maxFileSizeMB * (maxBackupCount + 1)) MB)"
        }
        let word: String
        switch maxBackupCount {
        case 1: word = "архив"
        case 2...4: word = "архива"
        default: word = "архивов"
        }
        return "\(maxFileSizeMB) МБ × \(maxBackupCount) \(word) (до \(maxFileSizeMB * (maxBackupCount + 1)) МБ)"
    }
}

public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()

    private let userDefaultsKey: String
    private let maxSizeMBKey: String
    private let maxBackupsKey: String
    private let installStdioTeeAllowed: Bool
    private let queue = DispatchQueue(label: "com.amr.diagnostic.logger", qos: .utility)
    private let stateLock = NSLock()
    private let clientRateLock = NSLock()
    private var clientLogTimestamps: [TimeInterval] = []
    private let maxGlobalClientLogsPerWindow: Int = 30
    private let clientLogWindowSeconds: TimeInterval = 10.0

    private var _isEnabled: Bool
    private var _maxLogFileBytes: UInt64
    private var _maxBackupCount: Int
    private var isPipeInstalled: Bool = false
    private var origStderrFD: Int32 = -1
    private var redirectedExternalLogPath: String? = nil
    private var externalBytesWrittenSinceCheck: Int = 0
    private var pipeReadFD: Int32 = -1
    private var pipeWriteFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var logFileFD: Int32 = -1
    private var currentLogFileBytes: UInt64 = 0
    private var bytesWrittenSinceStatCheck: Int = 0

    public let logDirectoryURL: URL
    public let logFileURL: URL
    public let oldLogFileURL: URL

    internal init(
        customDirectoryURL: URL? = nil,
        maxLogFileBytesOverride: UInt64? = nil,
        maxBackupCountOverride: Int? = nil,
        storageKeyPrefix: String = "AMR",
        installStdioTeeAllowed: Bool = true
    ) {
        let logsDir = customDirectoryURL ?? AMRDataDirectory.logs
        self.logDirectoryURL = logsDir
        self.logFileURL = logsDir.appendingPathComponent("amr.log", isDirectory: false)
        self.oldLogFileURL = logsDir.appendingPathComponent("amr.old.log", isDirectory: false)
        self.userDefaultsKey = "\(storageKeyPrefix)FileLoggingEnabled"
        self.maxSizeMBKey = "\(storageKeyPrefix)LogMaxFileSizeMB"
        self.maxBackupsKey = "\(storageKeyPrefix)LogMaxBackupCount"
        self.installStdioTeeAllowed = installStdioTeeAllowed

        if AppStorageProvider.shared.object(forKey: userDefaultsKey) == nil {
            self._isEnabled = false
        } else {
            self._isEnabled = AppStorageProvider.shared.bool(forKey: userDefaultsKey)
        }

        if let overrideBytes = maxLogFileBytesOverride, overrideBytes >= 512 {
            self._maxLogFileBytes = overrideBytes
        } else {
            let storedMB = AppStorageProvider.shared.integer(forKey: maxSizeMBKey)
            let clampedMB = (storedMB >= 1 && storedMB <= 100) ? storedMB : 5
            self._maxLogFileBytes = UInt64(clampedMB) * 1024 * 1024
        }

        if let overrideBackups = maxBackupCountOverride, overrideBackups >= 1 {
            self._maxBackupCount = min(20, overrideBackups)
        } else {
            let storedBackups = AppStorageProvider.shared.integer(forKey: maxBackupsKey)
            self._maxBackupCount = (storedBackups >= 1 && storedBackups <= 20) ? storedBackups : 5
        }
    }

    public var isEnabled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isEnabled
        }
        set {
            stateLock.lock()
            let changed = (_isEnabled != newValue)
            _isEnabled = newValue
            stateLock.unlock()

            AppStorageProvider.shared.set(newValue, forKey: userDefaultsKey)
            guard changed else { return }

            if newValue {
                enableLogging()
            } else {
                disableLogging()
            }
        }
    }

    public var maxLogFileBytes: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _maxLogFileBytes
    }

    public var maxFileSizeMB: Int {
        Int(max(1, maxLogFileBytes / (1024 * 1024)))
    }

    public var maxBackupCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _maxBackupCount
    }

    public func updateRotationPolicy(maxFileSizeMB: Int, maxBackupCount: Int) {
        let clampedMB = max(1, min(100, maxFileSizeMB))
        let clampedBackups = max(1, min(20, maxBackupCount))
        let newMaxBytes = UInt64(clampedMB) * 1024 * 1024

        stateLock.lock()
        _maxLogFileBytes = newMaxBytes
        _maxBackupCount = clampedBackups
        stateLock.unlock()

        AppStorageProvider.shared.set(clampedMB, forKey: maxSizeMBKey)
        AppStorageProvider.shared.set(clampedBackups, forKey: maxBackupsKey)

        queue.sync {
            pruneExcessArchivesLocked(forBaseURL: logFileURL, keepCount: clampedBackups)
            rotateIfNeededLocked()
        }
    }

    public func activePresetTag() -> Int {
        let mb = maxFileSizeMB
        let cnt = maxBackupCount
        if let match = LogRotationPreset.presets.first(where: { $0.maxFileSizeMB == mb && $0.maxBackupCount == cnt }) {
            return match.tag
        }
        return 505
    }

    public func archiveFileURL(index: Int, forBaseURL baseURL: URL? = nil) -> URL {
        let target = baseURL ?? logFileURL
        let dir = target.deletingLastPathComponent()
        let ext = target.pathExtension
        let stem = ext.isEmpty ? target.lastPathComponent : target.deletingPathExtension().lastPathComponent
        let name = ext.isEmpty ? "\(stem).\(index)" : "\(stem).\(index).\(ext)"
        return dir.appendingPathComponent(name, isDirectory: false)
    }

    public func rotatedArchiveURLs() -> [URL] {
        let limit = max(maxBackupCount, 20)
        var found: [URL] = []
        for idx in 1...limit {
            let url = archiveFileURL(index: idx)
            var st = Darwin.stat()
            if Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                found.append(url)
            }
        }
        var oldSt = Darwin.stat()
        if Darwin.lstat(oldLogFileURL.path, &oldSt) == 0, (oldSt.st_mode & S_IFMT) == S_IFREG {
            found.append(oldLogFileURL)
        }
        return found
    }

    public func setupAtLaunch() {
        let hasExternalRedirectedLog = Self.detectRedirectedRegularLogPath(fd: STDERR_FILENO) != nil
        if isEnabled {
            enableLogging()
        } else if hasExternalRedirectedLog && installStdioTeeAllowed {
            queue.sync {
                installStdioTeeIfNeededLocked()
                rotateExternalRedirectedLogIfNeededLocked(forceCheck: true)
            }
        }
    }

    private func enableLogging() {
        queue.sync {
            migrateLegacyOldLogIfNeededLocked()
            ensureLogDirectoryAndFileLocked()
            rotateIfNeededLocked()
            if installStdioTeeAllowed {
                installStdioTeeIfNeededLocked()
                rotateExternalRedirectedLogIfNeededLocked(forceCheck: true)
            }
            let mb = max(1, Int(maxLogFileBytes / (1024 * 1024)))
            let banner = "\n================================================================================\n" +
                         "[\(Self.isoTimestamp())] Diagnostic File Logging ENABLED — AMR — Audio & Music Remote v3.1.3\n" +
                         "Log File: \(logFileURL.path) (rotation: \(mb) MB × \(maxBackupCount) archives)\n" +
                         "================================================================================\n"
            writeRawToLogFileLocked(banner)
        }
    }

    private func disableLogging() {
        queue.sync {
            let footer = "[\(Self.isoTimestamp())] Diagnostic File Logging DISABLED by user.\n"
            writeRawToLogFileLocked(footer)
            if logFileFD >= 0 {
                Darwin.close(logFileFD)
                logFileFD = -1
                currentLogFileBytes = 0
                bytesWrittenSinceStatCheck = 0
            }
        }
    }

    /// Synchronously writes a line directly into `logFileURL` and triggers rotation if needed.
    /// Useful both for explicit diagnostic checkpoints and deterministic unit testing.
    internal func appendDiagnosticLineForTesting(_ line: String) {
        queue.sync {
            ensureLogDirectoryAndFileLocked()
            let payload = line.hasSuffix("\n") ? line : (line + "\n")
            writeRawToLogFileLocked(payload)
            rotateIfNeededLocked()
        }
    }

    @discardableResult
    public func rotateNow() -> Bool {
        queue.sync {
            ensureLogDirectoryAndFileLocked()
            return performRotationLocked(force: true)
        }
    }

    public func logClientEvent(device: String, level: String, message: String) {
        let now = Date().timeIntervalSince1970
        let allowed: Bool = {
            clientRateLock.lock()
            defer { clientRateLock.unlock() }
            clientLogTimestamps.removeAll { now - $0 >= clientLogWindowSeconds }
            guard clientLogTimestamps.count < maxGlobalClientLogsPerWindow else {
                return false
            }
            clientLogTimestamps.append(now)
            return true
        }()
        guard allowed else { return }

        let safeDevice = Self.sanitizeLogToken(device, maxChars: 64)
        let safeLevel = Self.sanitizeLogToken(level, maxChars: 16).uppercased()
        let safeMsg = Self.sanitizeLogToken(message, maxChars: 500)
        guard !safeMsg.isEmpty else { return }
        NSLog("[ClientLog][%@][%@] %@", safeDevice, safeLevel, safeMsg)
    }

    internal static func sanitizeLogToken(_ raw: String, maxChars: Int) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, maxChars))
        var count = 0
        for scalar in raw.unicodeScalars {
            if count >= maxChars { break }
            if scalar == "\r" || scalar == "\n" || scalar == "\t" {
                out.unicodeScalars.append(" ")
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            } else {
                out.unicodeScalars.append(scalar)
            }
            count += 1
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func clearLog() {
        queue.sync {
            if logFileFD >= 0 {
                Darwin.close(logFileFD)
                logFileFD = -1
            }
            currentLogFileBytes = 0
            bytesWrittenSinceStatCheck = 0
            if !Self.isSymlinkPath(logFileURL.path) {
                try? FileManager.default.removeItem(at: logFileURL)
            }
            if !Self.isSymlinkPath(oldLogFileURL.path) {
                try? FileManager.default.removeItem(at: oldLogFileURL)
            }
            for idx in 1...20 {
                let archURL = archiveFileURL(index: idx)
                if !Self.isSymlinkPath(archURL.path) {
                    try? FileManager.default.removeItem(at: archURL)
                }
            }
            if isEnabled {
                ensureLogDirectoryAndFileLocked()
                let header = "[\(Self.isoTimestamp())] Log cleared by user.\n"
                writeRawToLogFileLocked(header)
            }
        }
    }

    public func logFileSizeDescription() -> String {
        let isEn = AMRLocalization.isEnglish
        let activeBytes = Self.regularFileSize(atPath: logFileURL.path)
        let archives = rotatedArchiveURLs()
        var archiveBytes: UInt64 = 0
        for url in archives {
            archiveBytes += Self.regularFileSize(atPath: url.path)
        }
        let activeFormatted = Self.formatByteCount(activeBytes, isEn: isEn)
        guard !archives.isEmpty else {
            return activeFormatted
        }
        let totalFormatted = Self.formatByteCount(activeBytes + archiveBytes, isEn: isEn)
        if isEn {
            return "\(activeFormatted) + \(archives.count) rotated (\(totalFormatted) total)"
        }
        return "\(activeFormatted) + архивов: \(archives.count) (всего \(totalFormatted))"
    }

    private static func regularFileSize(atPath path: String) -> UInt64 {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return 0
        }
        return UInt64(max(0, st.st_size))
    }

    internal static func formatByteCount(_ size: UInt64, isEn: Bool) -> String {
        if size == 0 {
            return isEn ? "0 KB" : "0 КБ"
        } else if size < 1024 {
            return isEn ? "\(size) B" : "\(size) Б"
        } else if size < 1024 * 1024 {
            return String(format: isEn ? "%.1f KB" : "%.1f КБ", Double(size) / 1024.0)
        } else {
            return String(format: isEn ? "%.2f MB" : "%.2f МБ", Double(size) / (1024.0 * 1024.0))
        }
    }

    @MainActor
    public func openLogFile() {
        queue.sync {
            ensureLogDirectoryAndFileLocked()
        }
        guard !Self.isSymlinkPath(logFileURL.path), !AppStorageProvider.isRunningUnderXCTest else { return }
        NSWorkspace.shared.open(logFileURL)
    }

    @MainActor
    public func revealInFinder() {
        queue.sync {
            ensureLogDirectoryAndFileLocked()
        }
        guard !Self.isSymlinkPath(logFileURL.path), !AppStorageProvider.isRunningUnderXCTest else { return }
        NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
    }

    // MARK: - Internal POSIX Pipe Tee & Multi-Generation Rotation

    private static func isSymlinkPath(_ path: String) -> Bool {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func detectRedirectedRegularLogPath(fd: Int32) -> String? {
        guard fd >= 0 else { return nil }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(fd, F_GETPATH, &pathBuf) == 0 else {
            return nil
        }
        let path = String(cString: pathBuf)
        guard !path.isEmpty, path.lowercased().hasSuffix(".log"), !isSymlinkPath(path) else {
            return nil
        }
        return path
    }

    private func migrateLegacyOldLogIfNeededLocked() {
        guard !Self.isSymlinkPath(oldLogFileURL.path) else { return }
        var st = Darwin.stat()
        guard Darwin.lstat(oldLogFileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        let firstArchive = archiveFileURL(index: 1)
        guard !Self.isSymlinkPath(firstArchive.path) else { return }
        if !FileManager.default.fileExists(atPath: firstArchive.path) {
            if (try? FileManager.default.moveItem(at: oldLogFileURL, to: firstArchive)) != nil {
                _ = Darwin.chmod(firstArchive.path, S_IRUSR | S_IWUSR)
            }
        } else {
            try? FileManager.default.removeItem(at: oldLogFileURL)
        }
    }

    private func pruneExcessArchivesLocked(forBaseURL baseURL: URL, keepCount: Int) {
        guard keepCount < 20 else { return }
        for idx in (keepCount + 1)...20 {
            let url = archiveFileURL(index: idx, forBaseURL: baseURL)
            if !Self.isSymlinkPath(url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func shiftArchivesAndMoveActiveFileLocked(baseURL: URL, keepCount: Int) -> Bool {
        guard keepCount >= 1, !Self.isSymlinkPath(baseURL.path) else { return false }
        pruneExcessArchivesLocked(forBaseURL: baseURL, keepCount: keepCount)

        let oldestURL = archiveFileURL(index: keepCount, forBaseURL: baseURL)
        if !Self.isSymlinkPath(oldestURL.path) {
            try? FileManager.default.removeItem(at: oldestURL)
        }

        if keepCount >= 2 {
            for idx in stride(from: keepCount - 1, through: 1, by: -1) {
                let src = archiveFileURL(index: idx, forBaseURL: baseURL)
                let dst = archiveFileURL(index: idx + 1, forBaseURL: baseURL)
                guard !Self.isSymlinkPath(src.path), !Self.isSymlinkPath(dst.path) else { continue }
                if FileManager.default.fileExists(atPath: src.path) {
                    try? FileManager.default.removeItem(at: dst)
                    if (try? FileManager.default.moveItem(at: src, to: dst)) != nil {
                        _ = Darwin.chmod(dst.path, S_IRUSR | S_IWUSR)
                    }
                }
            }
        }

        let firstArchive = archiveFileURL(index: 1, forBaseURL: baseURL)
        guard !Self.isSymlinkPath(firstArchive.path) else { return false }
        try? FileManager.default.removeItem(at: firstArchive)
        if (try? FileManager.default.moveItem(at: baseURL, to: firstArchive)) != nil {
            _ = Darwin.chmod(firstArchive.path, S_IRUSR | S_IWUSR)
            return true
        }
        return false
    }

    private func ensureLogDirectoryAndFileLocked() {
        guard !Self.isSymlinkPath(logDirectoryURL.path) else { return }
        try? FileManager.default.createDirectory(
            at: logDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(logDirectoryURL.path, S_IRWXU)

        if logFileFD < 0 {
            guard !Self.isSymlinkPath(logFileURL.path) else { return }
            let fd = Darwin.open(
                logFileURL.path,
                O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
                S_IRUSR | S_IWUSR
            )
            guard fd >= 0 else { return }
            var st = Darwin.stat()
            if Darwin.fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG {
                Darwin.close(fd)
                return
            }
            _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
            logFileFD = fd
            currentLogFileBytes = UInt64(max(0, st.st_size))
            bytesWrittenSinceStatCheck = 0
        }
    }

    private func rotateIfNeededLocked() {
        _ = performRotationLocked(force: false)
    }

    @discardableResult
    private func performRotationLocked(force: Bool) -> Bool {
        guard logFileFD >= 0 else { return false }
        let threshold = maxLogFileBytes
        let backups = maxBackupCount

        var st = Darwin.stat()
        guard Darwin.fstat(logFileFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        let diskSize = UInt64(max(0, st.st_size))
        currentLogFileBytes = diskSize
        if force {
            guard diskSize > 0 else { return false }
        } else {
            guard diskSize >= threshold else { return false }
        }

        Darwin.close(logFileFD)
        logFileFD = -1
        currentLogFileBytes = 0
        bytesWrittenSinceStatCheck = 0

        let moved = shiftArchivesAndMoveActiveFileLocked(baseURL: logFileURL, keepCount: backups)
        ensureLogDirectoryAndFileLocked()
        if moved {
            let sizeText = Self.formatByteCount(diskSize, isEn: true)
            let firstName = archiveFileURL(index: 1).lastPathComponent
            let rotatedNotice = "[\(Self.isoTimestamp())] Log rotated at \(sizeText) (archived to \(firstName), keeping up to \(backups) archives)\n"
            writeRawToLogFileLocked(rotatedNotice)
        }
        return moved
    }

    private func rotateExternalRedirectedLogIfNeededLocked(forceCheck: Bool) {
        guard origStderrFD >= 0,
              let extPath = redirectedExternalLogPath,
              extPath != logFileURL.path,
              !Self.isSymlinkPath(extPath) else {
            return
        }
        if !forceCheck && externalBytesWrittenSinceCheck < 32768 {
            return
        }
        externalBytesWrittenSinceCheck = 0

        var st = Darwin.stat()
        guard Darwin.fstat(origStderrFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              UInt64(max(0, st.st_size)) >= maxLogFileBytes else {
            return
        }

        let extURL = URL(fileURLWithPath: extPath)
        let backups = maxBackupCount
        let moved = shiftArchivesAndMoveActiveFileLocked(baseURL: extURL, keepCount: backups)
        guard moved else { return }

        let newFD = Darwin.open(
            extPath,
            O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        guard newFD >= 0 else { return }
        _ = Darwin.fchmod(newFD, mode_t(S_IRUSR | S_IWUSR))
        Darwin.close(origStderrFD)
        origStderrFD = newFD
        let notice = "[\(Self.isoTimestamp())] External stdout/stderr log rotated (keeping up to \(backups) archives)\n"
        if let data = notice.data(using: .utf8) {
            data.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    _ = Darwin.write(origStderrFD, base, rawBuf.count)
                }
            }
        }
    }

    private func writeRawToLogFileLocked(_ string: String) {
        guard logFileFD >= 0, let data = string.data(using: .utf8) else { return }
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let written = Darwin.write(logFileFD, base, rawBuf.count)
            if written > 0 {
                currentLogFileBytes &+= UInt64(written)
            }
        }
    }

    private func installStdioTeeIfNeededLocked() {
        guard !isPipeInstalled else { return }

        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { return }
        pipeReadFD = fds[0]
        pipeWriteFD = fds[1]

        _ = Darwin.fcntl(pipeReadFD, F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(pipeWriteFD, F_SETFD, FD_CLOEXEC)

        // Only pipeReadFD is non-blocking so DispatchSourceRead drains cleanly;
        // pipeWriteFD (stdout/stderr) stays blocking so bursts never drop output with EAGAIN.
        let readFlags = Darwin.fcntl(pipeReadFD, F_GETFL, 0)
        if readFlags >= 0 {
            _ = Darwin.fcntl(pipeReadFD, F_SETFL, readFlags | O_NONBLOCK)
        }

        origStderrFD = Darwin.dup(STDERR_FILENO)
        if origStderrFD < 0 {
            origStderrFD = Darwin.dup(STDOUT_FILENO)
        }
        if origStderrFD >= 0 {
            _ = Darwin.fcntl(origStderrFD, F_SETFD, FD_CLOEXEC)
            redirectedExternalLogPath = Self.detectRedirectedRegularLogPath(fd: origStderrFD)
        }

        Darwin.fflush(stdout)
        Darwin.fflush(stderr)
        _ = Darwin.dup2(pipeWriteFD, STDOUT_FILENO)
        _ = Darwin.dup2(pipeWriteFD, STDERR_FILENO)
        if pipeWriteFD > STDERR_FILENO {
            Darwin.close(pipeWriteFD)
            pipeWriteFD = -1
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: pipeReadFD, queue: queue)
        source.setEventHandler { [weak self] in
            self?.handlePipeReadableLocked()
        }
        source.resume()
        readSource = source
        isPipeInstalled = true
    }

    private func handlePipeReadableLocked() {
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let bytesRead = Darwin.read(pipeReadFD, &buffer, buffer.count)
            if bytesRead > 0 {
                // 1. Always forward to original stderr so terminal / launchd redirection stays intact
                if origStderrFD >= 0 {
                    _ = Darwin.write(origStderrFD, &buffer, bytesRead)
                    if redirectedExternalLogPath != nil {
                        externalBytesWrittenSinceCheck += bytesRead
                        rotateExternalRedirectedLogIfNeededLocked(forceCheck: false)
                    }
                }

                // 2. If file logging is enabled, write to ~/Library/Logs/AMR/amr.log
                if isEnabled {
                    if logFileFD < 0 {
                        ensureLogDirectoryAndFileLocked()
                    }
                    if logFileFD >= 0 {
                        let written = Darwin.write(logFileFD, &buffer, bytesRead)
                        if written > 0 {
                            currentLogFileBytes &+= UInt64(written)
                            bytesWrittenSinceStatCheck += written
                        }
                        if currentLogFileBytes >= maxLogFileBytes || bytesWrittenSinceStatCheck >= 32768 {
                            bytesWrittenSinceStatCheck = 0
                            rotateIfNeededLocked()
                        }
                    }
                }
            } else {
                break
            }
        }
    }

    private static func isoTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
