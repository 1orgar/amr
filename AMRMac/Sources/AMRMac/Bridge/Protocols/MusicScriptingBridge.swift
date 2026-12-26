//
//  MusicScriptingBridge.swift
//  AMRMac
//
//  ScriptingBridge protocol declarations, SBObject extensions, and
//  Music.app process connection provider.
//

import AppKit
import Foundation
import ScriptingBridge

// MARK: - ScriptingBridge Objective-C Enums & Protocols

@objc public enum MusicEPlS: Int {
    case stopped = 0x6b505353        // 'kPSS'
    case playing = 0x6b505350        // 'kPSP'
    case paused = 0x6b505370         // 'kPSp'
    case fastForwarding = 0x6b505346 // 'kPSF'
    case rewinding = 0x6b505352      // 'kPSR'
}

@objc public enum MusicERpt: CInt {
    case off = 0x6b52704f // 'kRpO'
    case one = 0x6b527031 // 'kRp1'
    case all = 0x6b416c6c // 'kAll'
}

@objc public protocol MusicArtworkProtocol: NSObjectProtocol {
    var data: NSImage? { get }
    var rawData: NSData? { get }
}

@objc public protocol SBAMTrackProtocol: NSObjectProtocol {
    var name: String? { get }
    var artist: String? { get }
    var album: String? { get }
    var duration: Double { get }
    var databaseID: Int { get }
    var persistentID: String? { get }
    var playedCount: Int { get }
    var playedDate: Date? { get }
    var dateAdded: Date? { get }
    var favorited: Bool { get set }
    var loved: Bool { get set }
    func artworks() -> [MusicArtworkProtocol]
    func playOnce(_ once: Bool)
}

@objc public protocol MusicApplicationProtocol: NSObjectProtocol {
    var playerState: MusicEPlS { get }
    var playerPosition: Double { get set }
    var soundVolume: Int { get set }
    var shuffleEnabled: Bool { get set }
    var songRepeat: MusicERpt { get set }
    @objc optional var EQEnabled: Bool { get set }
    var currentTrack: SBObject? { get }
    var currentPlaylist: SBObject? { get }
    func playlists() -> SBElementArray
    func tracks() -> SBElementArray
    func playpause()
    func playOnce(_ once: Bool)
    func pause()
    @objc optional func stop()
    func nextTrack()
    func previousTrack()
    func backTrack()
}

// MARK: - SBObject Convenience Extensions

extension SBObject {
    public var sbName: String { (value(forKey: "name") as? String) ?? "" }
    public var sbArtist: String { (value(forKey: "artist") as? String) ?? "" }
    public var sbAlbum: String { (value(forKey: "album") as? String) ?? "" }
    public var sbDuration: Double { (value(forKey: "duration") as? Double) ?? 0 }
    public var sbDatabaseID: Int { (value(forKey: "databaseID") as? Int) ?? 0 }
    public var sbPlayedCount: Int { (value(forKey: "playedCount") as? Int) ?? 0 }
    public var sbPlayedDate: Date? { value(forKey: "playedDate") as? Date }
    public var sbDateAdded: Date? { value(forKey: "dateAdded") as? Date }
    public var sbBitRate: Int { (value(forKey: "bitRate") as? Int) ?? 0 }
    public var sbSampleRate: Int { (value(forKey: "sampleRate") as? Int) ?? 0 }
    public var sbKind: String { (value(forKey: "kind") as? String) ?? "" }
    public var sbFavorited: Bool {
        get { (value(forKey: "favorited") as? Bool) ?? false }
        set { setValue(newValue, forKey: "favorited") }
    }
    public var sbTracks: SBElementArray? { value(forKey: "tracks") as? SBElementArray }
    public var sbArtworks: SBElementArray? { value(forKey: "artworks") as? SBElementArray }
}

// MARK: - Music Application Connection Provider

public final class MusicAppProvider: @unchecked Sendable {
    public static let shared = MusicAppProvider()

    public var onMusicAppTerminated: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onMusicAppTerminated
        }
        set {
            lock.lock()
            _onMusicAppTerminated = newValue
            lock.unlock()
        }
    }

    public var onMusicAppLaunched: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onMusicAppLaunched
        }
        set {
            lock.lock()
            _onMusicAppLaunched = newValue
            lock.unlock()
        }
    }

    private let lock = NSLock()
    private var _onMusicAppTerminated: (@Sendable () -> Void)?
    private var _onMusicAppLaunched: (@Sendable () -> Void)?
    private var launchedObservers: [() -> Void] = []
    private var terminatedObservers: [() -> Void] = []
    private var musicApp: MusicApplicationProtocol?
    private var _mockMusicAppForTesting: MusicApplicationProtocol?
    private var lastMusicPid: pid_t = 0
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    internal var mockMusicAppForTesting: MusicApplicationProtocol? {
        get { lock.withLock { _mockMusicAppForTesting } }
        set { lock.withLock { _mockMusicAppForTesting = newValue } }
    }

    public func addMusicAppLaunchedObserver(_ observer: @escaping () -> Void) {
        lock.lock()
        launchedObservers.append(observer)
        lock.unlock()
    }

    public func addMusicAppTerminatedObserver(_ observer: @escaping () -> Void) {
        lock.lock()
        terminatedObservers.append(observer)
        lock.unlock()
    }

    public var isMusicAppRunning: Bool {
        if mockMusicAppForTesting != nil { return true }
        if AppStorageProvider.isRunningUnderXCTest { return false }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty
    }

    public var isMusicAppHealthy: Bool {
        isMusicAppRunning && MusicAppLifecycleManager.shared.isHealthy
    }

    private init() {
        setupLifecycleObservers()
    }

    deinit {
        if let obs = launchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let obs = terminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    private func setupLifecycleObservers() {
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.apple.Music",
                  let self = self else { return }
            NSLog("[MusicAppProvider] 🟢 Music.app launched (PID: %d)", app.processIdentifier)
            self.lock.lock()
            self.musicApp = nil
            self.lastMusicPid = 0
            let primaryCallback = self._onMusicAppLaunched
            let extraObservers = self.launchedObservers
            self.lock.unlock()

            PlaybackStateStore.shared.invalidateStatusCache()
            PlaybackStateStore.shared.invalidateQueueCache()
            MusicAppLifecycleManager.shared.handleAppLaunched(pid: app.processIdentifier)
            primaryCallback?()
            for observer in extraObservers {
                observer()
            }

            if !PlaybackRouter.shared.isTestingEnvironment {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                    PlaybackTransportController.shared.checkAndEnforceVolumeLock()
                }
            }

            DispatchQueue.main.async {
                MenuManager.shared.updateMenuState()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                WebSocketServer.shared.broadcastStatus(includeQueue: true)
                UPnPMediaRendererServer.shared.notifySubscribers(force: true)
            }
        }

        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.apple.Music",
                  let self = self else { return }
            NSLog("[MusicAppProvider] ⚪ Music.app terminated (PID: %d)", app.processIdentifier)
            self.lock.lock()
            self.musicApp = nil
            self.lastMusicPid = 0
            let primaryCallback = self._onMusicAppTerminated
            let extraObservers = self.terminatedObservers
            self.lock.unlock()

            PlaybackStateStore.shared.resetPlaybackState()
            MusicAppLifecycleManager.shared.handleAppTerminated(pid: app.processIdentifier)
            primaryCallback?()
            for observer in extraObservers {
                observer()
            }

            DispatchQueue.main.async {
                MenuManager.shared.updateMenuState()
            }
            DispatchQueue.global(qos: .utility).async {
                WebSocketServer.shared.broadcastStatus(includeQueue: true)
                UPnPMediaRendererServer.shared.notifySubscribers(force: true)
            }
        }
    }

    @discardableResult
    public func ensureMusicAppRunning() -> Bool {
        if mockMusicAppForTesting != nil { return true }
        if PlaybackRouter.shared.isTestingEnvironment || AppStorageProvider.isRunningUnderXCTest { return false }
        if isMusicAppRunning { return true }
        return launchMusicApp()
    }

    @discardableResult
    public func launchMusicApp(completion: ((Bool) -> Void)? = nil) -> Bool {
        if PlaybackRouter.shared.isTestingEnvironment || AppStorageProvider.isRunningUnderXCTest {
            completion?(false)
            return false
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") else {
            completion?(false)
            return false
        }
        let conf = NSWorkspace.OpenConfiguration()
        conf.activates = false
        conf.hides = true
        NSWorkspace.shared.openApplication(at: url, configuration: conf) { _, error in
            let success = (error == nil)
            if let error = error {
                NSLog("[MusicAppProvider] Failed to launch Music.app: %@", error.localizedDescription)
            } else {
                NSLog("[MusicAppProvider] Successfully requested Music.app launch in background")
            }
            completion?(success)
        }
        return true
    }

    public func getMusicApp() -> MusicApplicationProtocol? {
        if let mock = mockMusicAppForTesting {
            return mock
        }
        if AppStorageProvider.isRunningUnderXCTest {
            return nil
        }
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
        guard let musicProc = runningApps.first else {
            lock.lock()
            musicApp = nil
            lastMusicPid = 0
            lock.unlock()
            return nil
        }

        let currentPid = musicProc.processIdentifier
        lock.lock()
        defer { lock.unlock() }

        if let app = musicApp, currentPid == lastMusicPid {
            return app
        }

        lastMusicPid = currentPid
        if let raw = SBApplication(bundleIdentifier: "com.apple.Music") {
            // 30 ticks = 0.5 seconds (1/60s per tick in SBApplication / AESendMessage)
            // Keeps synchronous SBApplication calls fast so busy AppleEvent queues never stall threads for 2s.
            raw.timeout = 30
            let app = unsafeBitCast(raw, to: MusicApplicationProtocol.self)
            self.musicApp = app
            return app
        }
        return nil
    }

    /// Creates a thread-private `SBApplication` instance with an isolated `SBContext` (`lastError()`),
    /// preventing cross-thread `lastError()` data races during watchdog health probes.
    public func createIsolatedMusicApp(timeoutTicks: Int = 90) -> MusicApplicationProtocol? {
        if let mock = mockMusicAppForTesting {
            return mock
        }
        if AppStorageProvider.isRunningUnderXCTest {
            return nil
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty,
              let raw = SBApplication(bundleIdentifier: "com.apple.Music") else {
            return nil
        }
        raw.timeout = max(15, timeoutTicks)
        return unsafeBitCast(raw, to: MusicApplicationProtocol.self)
    }
}
