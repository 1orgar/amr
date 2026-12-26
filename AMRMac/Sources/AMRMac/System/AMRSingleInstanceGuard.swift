//
//  AMRSingleInstanceGuard.swift
//  AMRMac
//
//  Enforces strictly one active Audio & Music Remote daemon per macOS user session.
//  Prevents duplicate background LSUIElement instances (e.g. a build-directory or DMG copy
//  running alongside /Applications/Audio & Music Remote.app) from fighting over
//  SDM-Link (:49153), AMRHiResBridge virtual clock, CoreAudio Process Tap, and ports :8080/:8090.
//

import AppKit
import Darwin
import Foundation

@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public struct AMRRunningPeerDescriptor: Equatable, Sendable {
    public let pid: pid_t
    public let bundlePath: String
    public let isTerminated: Bool

    public init(pid: pid_t, bundlePath: String, isTerminated: Bool = false) {
        self.pid = pid
        self.bundlePath = bundlePath
        self.isTerminated = isTerminated
    }
}

public enum AMRSingleInstanceResolution: Equatable, Sendable {
    case allowStartup
    case preemptStaleNonCanonicalPeers([pid_t])
    case yieldToExistingInstance(existingPID: pid_t, existingPath: String)
}

public enum AMRAdvisoryLockAcquireResult: Equatable, Sendable {
    case acquired
    case contended(ownerSummary: String)
    case ioFailure(errnoCode: Int32)
}

public final class AMRAdvisoryFileLock: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    public let lockFileURL: URL

    public init(lockFileURL: URL) {
        self.lockFileURL = lockFileURL
    }

    deinit {
        release()
    }

    public var isHeld: Bool {
        lock.withLock { fd >= 0 }
    }

    public func tryAcquire(
        currentPID: pid_t = getpid(),
        bundlePath: String,
        graceWaitSeconds: TimeInterval = 0.0,
        pollIntervalSeconds: TimeInterval = 0.05
    ) -> AMRAdvisoryLockAcquireResult {
        lock.lock()
        if fd >= 0 {
            lock.unlock()
            return .acquired
        }
        lock.unlock()

        let parentDir = lockFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let openedFD = lockFileURL.path.withCString { cPath in
            Darwin.open(cPath, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        }
        guard openedFD >= 0 else {
            return .ioFailure(errnoCode: errno)
        }

        let deadline = Date().addingTimeInterval(max(0.0, graceWaitSeconds))
        let sleepUs = useconds_t(max(5_000, min(200_000, Int(pollIntervalSeconds * 1_000_000.0))))

        while true {
            if posixFlock(openedFD, LOCK_EX | LOCK_NB) == 0 {
                _ = Darwin.ftruncate(openedFD, 0)
                _ = Darwin.lseek(openedFD, 0, SEEK_SET)
                let metadata = "pid=\(currentPID)\npath=\(bundlePath)\n"
                metadata.withCString { ptr in
                    _ = Darwin.write(openedFD, ptr, strlen(ptr))
                }
                _ = Darwin.fsync(openedFD)

                lock.lock()
                if fd >= 0 {
                    lock.unlock()
                    Darwin.close(openedFD)
                    return .acquired
                }
                fd = openedFD
                lock.unlock()
                return .acquired
            }

            let err = errno
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                Darwin.close(openedFD)
                return .ioFailure(errnoCode: err)
            }
            if Date() >= deadline {
                let ownerInfo = Self.readOwnerSummary(fromFD: openedFD)
                Darwin.close(openedFD)
                return .contended(ownerSummary: ownerInfo)
            }
            Darwin.usleep(sleepUs)
        }
    }

    public func release() {
        lock.lock()
        let currentFD = fd
        fd = -1
        lock.unlock()
        if currentFD >= 0 {
            _ = posixFlock(currentFD, LOCK_UN)
            Darwin.close(currentFD)
        }
    }

    private static func readOwnerSummary(fromFD fd: Int32) -> String {
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        var buffer = [UInt8](repeating: 0, count: 1024)
        let n = Darwin.read(fd, &buffer, buffer.count - 1)
        guard n > 0 else { return "unknown" }
        let raw = String(decoding: buffer.prefix(n), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "unknown" : raw
    }
}

public final class AMRSingleInstanceGuard: @unchecked Sendable {
    public static let shared = AMRSingleInstanceGuard()

    public static let canonicalBundleIdentifier = "org.ksholokhov.amr.mac"
    public static let activateExistingInstanceNotification = Notification.Name(
        "org.ksholokhov.amr.mac.activateExistingInstance"
    )

    private let stateLock = NSLock()
    private var hasEnforced = false
    private var heldFileLock: AMRAdvisoryFileLock?
    private var distributedActivationObserverInstalled = false

    private init() {}

    // MARK: - Pure Deterministic Resolution Helpers

    public static func standardizeBundlePath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath()
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// Returns `true` when the `.app` bundle lives inside `/Applications` or `~/Applications`
    /// (and is not a mounted DMG under `/Volumes` or a transient `build/` artifact).
    public static func isCanonicalApplicationsBundlePath(_ rawPath: String, homeDirectory: String = NSHomeDirectory()) -> Bool {
        let path = standardizeBundlePath(rawPath)
        guard path.lowercased().hasSuffix(".app") else { return false }
        if path.hasPrefix("/Volumes/") || path.contains("/build/") || path.contains("/.build/") {
            return false
        }
        if path.hasPrefix("/Applications/") {
            return true
        }
        var stdHome = standardizeBundlePath(homeDirectory)
        if !stdHome.isEmpty {
            if !stdHome.hasSuffix("/") { stdHome += "/" }
            if path.hasPrefix(stdHome + "Applications/") {
                return true
            }
        }
        return false
    }

    public static func resolveStartupDisposition(
        currentPID: pid_t,
        currentBundlePath: String,
        peers: [AMRRunningPeerDescriptor],
        homeDirectory: String = NSHomeDirectory(),
        isProcessAlive: (pid_t) -> Bool = { pid in
            guard pid > 0 else { return false }
            if Darwin.kill(pid, 0) == 0 { return true }
            return errno == EPERM
        }
    ) -> AMRSingleInstanceResolution {
        let livePeers = peers.filter { peer in
            peer.pid != currentPID && !peer.isTerminated && isProcessAlive(peer.pid)
        }
        guard !livePeers.isEmpty else {
            return .allowStartup
        }

        let currentIsCanonical = isCanonicalApplicationsBundlePath(currentBundlePath, homeDirectory: homeDirectory)
        let canonicalPeers = livePeers.filter {
            isCanonicalApplicationsBundlePath($0.bundlePath, homeDirectory: homeDirectory)
        }
        let nonCanonicalPeers = livePeers.filter {
            !isCanonicalApplicationsBundlePath($0.bundlePath, homeDirectory: homeDirectory)
        }

        if currentIsCanonical {
            if !canonicalPeers.isEmpty {
                let primary = canonicalPeers[0]
                return .yieldToExistingInstance(
                    existingPID: primary.pid,
                    existingPath: standardizeBundlePath(primary.bundlePath)
                )
            }
            return .preemptStaleNonCanonicalPeers(nonCanonicalPeers.map(\.pid))
        }

        // Non-canonical bundle (`AMRMac/build/...`, `/Volumes/...`, etc.): always yield to any live instance
        // (preferring the canonical `/Applications` instance in diagnostic reporting when present).
        let preferredExisting = canonicalPeers.first ?? livePeers[0]
        return .yieldToExistingInstance(
            existingPID: preferredExisting.pid,
            existingPath: standardizeBundlePath(preferredExisting.bundlePath)
        )
    }

    // MARK: - Production Enforcement

    public func enforceSingleInstanceOrExit() {
        if AppStorageProvider.isRunningUnderXCTest || PlaybackRouter.shared.isTestingEnvironment {
            return
        }

        let alreadyChecked = stateLock.withLock { () -> Bool in
            if hasEnforced { return true }
            hasEnforced = true
            return false
        }
        guard !alreadyChecked else { return }

        let currentPID = getpid()
        let currentBundlePath = Self.standardizeBundlePath(Bundle.main.bundleURL.path)
        let bundleID = Bundle.main.bundleIdentifier ?? Self.canonicalBundleIdentifier

        let snapshotPeers = { () -> [AMRRunningPeerDescriptor] in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map { app in
                AMRRunningPeerDescriptor(
                    pid: app.processIdentifier,
                    bundlePath: Self.standardizeBundlePath(app.bundleURL?.path ?? ""),
                    isTerminated: app.isTerminated
                )
            }
        }

        var disposition = Self.resolveStartupDisposition(
            currentPID: currentPID,
            currentBundlePath: currentBundlePath,
            peers: snapshotPeers()
        )

        // If an instance at the exact same bundle path is currently shutting down (e.g., manual restart or OTA swap),
        // wait briefly (up to 1.6 s) before concluding it is an active duplicate.
        if case .yieldToExistingInstance(_, let existingPath) = disposition,
           !currentBundlePath.isEmpty,
           existingPath == currentBundlePath {
            let waitDeadline = Date().addingTimeInterval(1.6)
            while Date() < waitDeadline {
                Darwin.usleep(80_000)
                disposition = Self.resolveStartupDisposition(
                    currentPID: currentPID,
                    currentBundlePath: currentBundlePath,
                    peers: snapshotPeers()
                )
                if disposition == .allowStartup {
                    break
                }
            }
        }

        switch disposition {
        case .allowStartup:
            break

        case .preemptStaleNonCanonicalPeers(let stalePIDs):
            NSLog(
                "[SingleInstanceGuard] 🧹 Preempting stale non-/Applications AMR instance(s) %@ before starting canonical bundle at '%@'",
                stalePIDs.map(String.init).joined(separator: ", "),
                currentBundlePath
            )
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            for pid in stalePIDs {
                if let app = runningApps.first(where: { $0.processIdentifier == pid }) {
                    _ = app.terminate()
                } else {
                    _ = Darwin.kill(pid, SIGTERM)
                }
            }
            let termDeadline = Date().addingTimeInterval(1.4)
            while Date() < termDeadline {
                let remaining = stalePIDs.filter { Darwin.kill($0, 0) == 0 }
                if remaining.isEmpty { break }
                Darwin.usleep(60_000)
            }
            for pid in stalePIDs where Darwin.kill(pid, 0) == 0 {
                if let app = NSRunningApplication(processIdentifier: pid) {
                    _ = app.forceTerminate()
                }
                _ = Darwin.kill(pid, SIGKILL)
            }
            Darwin.usleep(120_000)

        case .yieldToExistingInstance(let existingPID, let existingPath):
            Self.notifyExistingInstanceToOpenSettings()
            NSLog(
                "[SingleInstanceGuard] ⚠️ Another AMR instance (PID %d at '%@') is already running — activating existing instance and exiting duplicate (PID %d at '%@').",
                existingPID,
                existingPath,
                currentPID,
                currentBundlePath
            )
            Darwin.exit(0)
        }

        // Kernel-level advisory file lock (`flock`) ensures race-free mutual exclusion even if two processes
        // start simultaneously or outside a standard LaunchServices `.app` bundle.
        let lockURL = AMRDataDirectory.applicationSupport.appendingPathComponent("amr.instance.lock")
        let advisoryLock = AMRAdvisoryFileLock(lockFileURL: lockURL)
        let lockResult = advisoryLock.tryAcquire(
            currentPID: currentPID,
            bundlePath: currentBundlePath.isEmpty ? CommandLine.arguments.first ?? "amr" : currentBundlePath,
            graceWaitSeconds: 1.8
        )
        switch lockResult {
        case .acquired:
            stateLock.withLock {
                heldFileLock = advisoryLock
            }
        case .contended(let ownerSummary):
            Self.notifyExistingInstanceToOpenSettings()
            NSLog(
                "[SingleInstanceGuard] ⚠️ Advisory instance lock contended (%@) — exiting duplicate AMR process (PID %d at '%@').",
                ownerSummary,
                currentPID,
                currentBundlePath
            )
            Darwin.exit(0)
        case .ioFailure(let errCode):
            NSLog("[SingleInstanceGuard] ⚠️ Could not open advisory lock file (errno=%d); proceeding with NSRunningApplication guard.", errCode)
        }
    }

    public func installActivationObserverOnPrimaryInstance() {
        if AppStorageProvider.isRunningUnderXCTest || PlaybackRouter.shared.isTestingEnvironment {
            return
        }
        let shouldInstall = stateLock.withLock { () -> Bool in
            if distributedActivationObserverInstalled { return false }
            distributedActivationObserverInstalled = true
            return true
        }
        guard shouldInstall else { return }

        DistributedNotificationCenter.default().addObserver(
            forName: Self.activateExistingInstanceNotification,
            object: nil,
            queue: .main
        ) { _ in
            NSLog("[SingleInstanceGuard] 🪟 Received activation request from secondary launch — presenting Settings window.")
            Task { @MainActor in
                SettingsWindow.shared.show()
            }
        }
    }

    public func releaseForTermination() {
        let lockToRelease = stateLock.withLock { () -> AMRAdvisoryFileLock? in
            let existing = heldFileLock
            heldFileLock = nil
            return existing
        }
        lockToRelease?.release()
    }

    private static func notifyExistingInstanceToOpenSettings() {
        DistributedNotificationCenter.default().postNotificationName(
            activateExistingInstanceNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
