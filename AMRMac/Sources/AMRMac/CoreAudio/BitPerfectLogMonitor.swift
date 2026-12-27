//
//  BitPerfectLogMonitor.swift
//  AMRMac
//
//  Real-time Bit-Perfect Sample Rate Detection via macOS Unified Log Stream
//  Inspired by Choritsu (jcongaku/apple-music-lossless-eq)
//

import Foundation
import Darwin
import os

public final class BitPerfectLogMonitor: @unchecked Sendable {
    public static let shared = BitPerfectLogMonitor()

    // Lock-free / nanosecond spin-locked scalar cache for Real-Time CoreAudio IOProcs.
    // NEVER hold fastSpinLock across UserDefaults, NSLog, NSLock, I/O, or callbacks.
    internal var fastSpinLock = os_unfair_lock_s()
    private var _fastIsEnabled: Bool
    private var _fastIsStereoMasterEnforcementEnabled: Bool
    private var _currentDetectedSampleRate: Double?

    public var isEnabled: Bool {
        get {
            os_unfair_lock_lock(&fastSpinLock)
            let enabled = _fastIsEnabled
            os_unfair_lock_unlock(&fastSpinLock)
            return enabled
        }
        set {
            os_unfair_lock_lock(&fastSpinLock)
            _fastIsEnabled = newValue
            os_unfair_lock_unlock(&fastSpinLock)
            AppStorageProvider.shared.set(newValue, forKey: "BitPerfectAutoSwitchEnabled")
            NSLog("[BitPerfectLogMonitor] Bit-Perfect auto-switch is now: \(newValue ? "ON" : "OFF")")
            syncMusicAppSmartTransitions(forBitPerfectEnabled: newValue)
            if newValue, let rate = currentDetectedSampleRate {
                applyFormat(rate: rate, bitDepth: currentDetectedBitDepth ?? (rate >= 48000.0 ? 24 : 16))
            }
        }
    }

    public var isStereoMasterEnforcementEnabled: Bool {
        get {
            os_unfair_lock_lock(&fastSpinLock)
            let enabled = _fastIsStereoMasterEnforcementEnabled
            os_unfair_lock_unlock(&fastSpinLock)
            return enabled
        }
        set {
            os_unfair_lock_lock(&fastSpinLock)
            _fastIsStereoMasterEnforcementEnabled = newValue
            os_unfair_lock_unlock(&fastSpinLock)
            AppStorageProvider.shared.set(newValue, forKey: "StereoMasterEnforcementEnabled")
            NSLog("[BitPerfectLogMonitor] Stereo Master Enforcement is now: \(newValue ? "ON" : "OFF")")
            syncMusicAppStereoMasterPreferences(enabled: newValue)
        }
    }

    private let transitionsPrefLock = NSLock()
    private var lastSmartTransitionEnforcementAt: Date = .distantPast
    internal var musicTransitionsPrefAccessorForTesting: (read: () -> Bool?, write: (Bool) -> Void)? = nil

    internal let stereoMasterPrefLock = NSLock()
    internal var lastStereoMasterEnforcementAt: Date = .distantPast
    internal var musicStereoMasterPrefAccessorForTesting: StereoMasterPreferencesAccessor? = nil

    private let stateLock = NSLock()
    private var _currentDetectedBitDepth: Int?
    private var _currentDetectedBitRate: Int?
    private var _currentIsLossless: Bool = true
    private var _currentIsSpatialAtmos: Bool = false
    private var _currentQualityDescription: String = "44.1 кГц (Lossless)"
    private var _isFormatLockedForCurrentTrack: Bool = false
    private var _isAuthoritativelyLocked: Bool = false
    private var _currentLockedTrackKey: String?
    private var _currentLockedCatalogId: String?
    private var _pendingNextTrackFormat: (sampleRate: Double, bitDepth: Int, timestamp: Date)?
    private var _pendingNextTrackPrebufferMeta: (reason: String, isHLSAdaptive: Bool)?
    private var _pendingNextTrackLossyPrebuffer: (sampleRate: Double, isSpatialAtmos: Bool, timestamp: Date, reason: String)?
    private var _formatSwitchCountForCurrentTrack: Int = 0
    private var _heldMidTrackHostSampleRateHz: Int? = nil
    private var _isLiveLogStreamRunning: Bool = false
    private var _simulateLiveLogStreamAttachedForTesting: Bool = false
    private var _lastResetTimestamp: Date = .distantPast
    internal var isHoldingGaplessContinuationForVerification: Bool = false
    internal var simulateLiveLogStreamAttachedForTesting: Bool {
        get { stateLock.withLock { _simulateLiveLogStreamAttachedForTesting } }
        set { stateLock.withLock { _simulateLiveLogStreamAttachedForTesting = newValue } }
    }
    internal var isLiveLogStreamRunningOrSimulated: Bool {
        stateLock.withLock { _isLiveLogStreamRunning || _simulateLiveLogStreamAttachedForTesting }
    }
    internal var gaplessContinuationHealDelayForTesting: TimeInterval? = nil
    internal var wasLastAuthoritativeStreamLossless: Bool = true
    internal var lockTimestamp: Date = .distantPast
    internal var lastResetTimestamp: Date {
        get { stateLock.withLock { _lastResetTimestamp } }
        set { stateLock.withLock { _lastResetTimestamp = newValue } }
    }
    internal var isSuppressingTeardownLogs: Bool = false
    internal var teardownSuppressStartedAt: Date = .distantPast
    internal var teardownSuppressDeadline: Date = .distantPast
    internal var hiResFastStartShieldUntil: Date = .distantPast
    internal var lastSameTrackReplayRearmAt: Date = .distantPast
    internal var preBoundaryCrossGridMuteWorkItem: DispatchWorkItem? = nil

    /// Returns `true` during the brief post-transition window (`< 6.0s`) while the live Unified Log stream
    /// is actively awaiting the incoming track's first ALAC/AAC decoder log (`!isFormatLockedForCurrentTrack && currentDetectedSampleRate == nil`),
    /// preventing downstream status/tap/DLNA pipelines from transiently dropping `AMRHiResBridge` or `AudioProcessTapService` to `44.1 kHz / 16-bit`.
    public var isAwaitingInitialTrackFormatLock: Bool {
        let hasDetectedRate = (currentDetectedSampleRate != nil)
        return stateLock.withLock {
            guard _isLiveLogStreamRunning || _simulateLiveLogStreamAttachedForTesting else { return false }
            guard !_isFormatLockedForCurrentTrack && !hasDetectedRate else { return false }
            return Date().timeIntervalSince(_lastResetTimestamp) < 6.0
        }
    }

    /// Returns `true` while `Music.app` is still buffering/opening the incoming track's live audio decoder
    /// (either awaiting initial format lock `< 6.0s` OR pre-locked from `trackFormatCache` with `!_isAuthoritativelyLocked` within `< 2.8s` of track reset),
    /// preventing `AudioProcessTapService` from mistaking normal cloud HLS startup buffering for a zeroed `CATapDescription` and tearing down the tap at `t ~ 1.0s`.
    public var isAwaitingLiveDecoderStartup: Bool {
        let hasDetectedRate = (currentDetectedSampleRate != nil)
        return stateLock.withLock {
            guard _isLiveLogStreamRunning || _simulateLiveLogStreamAttachedForTesting else { return false }
            let sinceReset = Date().timeIntervalSince(_lastResetTimestamp)
            if !_isFormatLockedForCurrentTrack && !hasDetectedRate {
                return sinceReset < 6.0
            }
            if !_isAuthoritativelyLocked && sinceReset < 2.8 {
                return true
            }
            return false
        }
    }

    public internal(set) var currentDetectedSampleRate: Double? {
        get {
            os_unfair_lock_lock(&fastSpinLock)
            let val = _currentDetectedSampleRate
            os_unfair_lock_unlock(&fastSpinLock)
            return val
        }
        set {
            os_unfair_lock_lock(&fastSpinLock)
            _currentDetectedSampleRate = newValue
            os_unfair_lock_unlock(&fastSpinLock)
        }
    }
    public internal(set) var currentDetectedBitDepth: Int? {
        get { stateLock.withLock { _currentDetectedBitDepth } }
        set { stateLock.withLock { _currentDetectedBitDepth = newValue } }
    }
    public internal(set) var currentDetectedBitRate: Int? {
        get { stateLock.withLock { _currentDetectedBitRate } }
        set { stateLock.withLock { _currentDetectedBitRate = newValue } }
    }
    public internal(set) var currentIsLossless: Bool {
        get { stateLock.withLock { _currentIsLossless } }
        set { stateLock.withLock { _currentIsLossless = newValue } }
    }
    public internal(set) var currentIsSpatialAtmos: Bool {
        get { stateLock.withLock { _currentIsSpatialAtmos } }
        set { stateLock.withLock { _currentIsSpatialAtmos = newValue } }
    }
    public internal(set) var currentQualityDescription: String {
        get { stateLock.withLock { _currentQualityDescription } }
        set { stateLock.withLock { _currentQualityDescription = newValue } }
    }
    public internal(set) var isFormatLockedForCurrentTrack: Bool {
        get { stateLock.withLock { _isFormatLockedForCurrentTrack } }
        set { stateLock.withLock { _isFormatLockedForCurrentTrack = newValue } }
    }
    public internal(set) var isAuthoritativelyLocked: Bool {
        get { stateLock.withLock { _isAuthoritativelyLocked } }
        set { stateLock.withLock { _isAuthoritativelyLocked = newValue } }
    }
    public internal(set) var currentLockedTrackKey: String? {
        get { stateLock.withLock { _currentLockedTrackKey } }
        set { stateLock.withLock { _currentLockedTrackKey = newValue } }
    }
    public internal(set) var currentLockedCatalogId: String? {
        get { stateLock.withLock { _currentLockedCatalogId } }
        set { stateLock.withLock { _currentLockedCatalogId = newValue } }
    }
    public internal(set) var pendingNextTrackFormat: (sampleRate: Double, bitDepth: Int, timestamp: Date)? {
        get { stateLock.withLock { _pendingNextTrackFormat } }
        set {
            stateLock.withLock {
                _pendingNextTrackFormat = newValue
                if newValue == nil {
                    _pendingNextTrackPrebufferMeta = nil
                }
            }
        }
    }
    internal var pendingNextTrackPrebufferMeta: (reason: String, isHLSAdaptive: Bool)? {
        get { stateLock.withLock { _pendingNextTrackPrebufferMeta } }
        set { stateLock.withLock { _pendingNextTrackPrebufferMeta = newValue } }
    }
    internal var pendingNextTrackLossyPrebuffer: (sampleRate: Double, isSpatialAtmos: Bool, timestamp: Date, reason: String)? {
        get { stateLock.withLock { _pendingNextTrackLossyPrebuffer } }
        set { stateLock.withLock { _pendingNextTrackLossyPrebuffer = newValue } }
    }
    internal nonisolated(unsafe) var boundaryLocalDACPreSwitchHookForTesting: ((Double, Int) -> Void)? = nil

    /// Returns `true` iff `isFormatLockedForCurrentTrack` is active AND the locked track identity matches `(artist, title, catalogId)`
    /// (or no locked track identity was recorded, e.g. in isolated unit tests that lock without a track key).
    public func isLockedTrackMatching(artist: String, title: String, catalogId: String?) -> Bool {
        guard isFormatLockedForCurrentTrack else { return false }
        let lockedCid = currentLockedCatalogId
        let lockedKey = currentLockedTrackKey ?? ""
        if let cid = catalogId, !cid.isEmpty, let lCid = lockedCid, !lCid.isEmpty {
            if cid == lCid { return true }
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let candidateKey = cleanTitle.isEmpty ? "" : "\(cleanArtist):\(cleanTitle)"
        if !lockedKey.isEmpty && !candidateKey.isEmpty {
            return lockedKey == candidateKey
        }
        if lockedKey.isEmpty && (lockedCid == nil || lockedCid?.isEmpty == true) {
            return true
        }
        return false
    }

    /// Thread-safe zero-wait preview of the incoming track's `0.0s` format (live gapless pre-buffer, already-applied lock, or disk cache)
    /// used by `QueueManager.completeNaturalForwardQueueAdvance` before `broadcastStatus` / `handleTrackChanged`.
    public func peekNaturalTransitionFormatHint(
        artist: String,
        title: String,
        catalogId: String?
    ) -> (sampleRate: Double, bitDepth: Int, isLossless: Bool, qualityString: String)? {
        let now = Date()
        if let pre = self.pendingNextTrackFormat, now.timeIntervalSince(pre.timestamp) < 600.0 {
            let q = formatQualityString(rate: pre.sampleRate, bitDepth: pre.bitDepth, isLossless: true)
            return (pre.sampleRate, pre.bitDepth, true, q)
        }
        if let lossyPre = self.pendingNextTrackLossyPrebuffer,
           now.timeIntervalSince(lossyPre.timestamp) < 600.0,
           now.timeIntervalSince(lossyPre.timestamp) >= self.coldLossyDebounceInterval {
            let khz = lossyPre.sampleRate / 1000.0
            let khzStr = (khz.truncatingRemainder(dividingBy: 1) == 0) ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
            let q = lossyPre.isSpatialAtmos ? "Dolby Atmos (\(khzStr) кГц Downmix)" : "AAC (256 kbps)"
            return (lossyPre.sampleRate, 16, false, q)
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if (!cleanTitle.isEmpty || (catalogId?.isEmpty == false)),
           (currentLockedTrackKey?.isEmpty == false || currentLockedCatalogId?.isEmpty == false),
           isLockedTrackMatching(artist: artist, title: title, catalogId: catalogId),
           let liveRate = currentDetectedSampleRate {
            let liveLossless = currentIsLossless
            let liveDepth = !liveLossless ? 16 : (currentDetectedBitDepth ?? (liveRate >= 48_000.0 ? 24 : 16))
            let q = formatQualityString(rate: liveRate, bitDepth: liveDepth, isLossless: liveLossless)
            return (liveRate, liveDepth, liveLossless, q)
        }
        if let cached = getCachedFormat(artist: artist, title: title, catalogId: catalogId) {
            let q = formatQualityString(rate: cached.sampleRate, bitDepth: cached.bitDepth, isLossless: true)
            return (cached.sampleRate, cached.bitDepth, true, q)
        }
        return nil
    }
    public internal(set) var formatSwitchCountForCurrentTrack: Int {
        get { stateLock.withLock { _formatSwitchCountForCurrentTrack } }
        set { stateLock.withLock { _formatSwitchCountForCurrentTrack = newValue } }
    }
    /// Non-nil while holding an active higher integer-multiple host/DSP clock (e.g. `96.0 kHz` across a mid-track
    /// `48.0 kHz` AAC/ALAC HLS ABR dip) so zero `AMRHiResBridge`, `Process Tap`, or USB DAC disruptions occur.
    public internal(set) var activeHeldMidTrackHostSampleRateHz: Int? {
        get { stateLock.withLock { _heldMidTrackHostSampleRateHz } }
        set { stateLock.withLock { _heldMidTrackHostSampleRateHz = newValue } }
    }

    internal static func canHoldHigherSameFamilyHostClockAcrossMidTrackFallback(
        activeHostRateHz: Int,
        fallbackRateHz: Int
    ) -> Bool {
        guard activeHostRateHz > fallbackRateHz,
              fallbackRateHz >= 44_100,
              activeHostRateHz <= 384_000 else {
            return false
        }
        return (activeHostRateHz % fallbackRateHz) == 0
    }

    private let handlersLock = NSLock()
    private var _onFormatChanged: ((Double, Int?, String) -> Void)?
    private var formatChangedObservers: [String: (Double, Int?, String) -> Void] = [:]
    private var _onSmartTransitionScheduleDetected: ((Double) -> Void)?
    private var _onSmartTransitionBegan: (() -> Void)?

    public var onSmartTransitionScheduleDetected: ((Double) -> Void)? {
        get { handlersLock.withLock { _onSmartTransitionScheduleDetected } }
        set { handlersLock.withLock { _onSmartTransitionScheduleDetected = newValue } }
    }

    public var onSmartTransitionBegan: (() -> Void)? {
        get { handlersLock.withLock { _onSmartTransitionBegan } }
        set { handlersLock.withLock { _onSmartTransitionBegan = newValue } }
    }

    public func addFormatChangedObserver(id: String, handler: @escaping (Double, Int?, String) -> Void) {
        handlersLock.lock()
        formatChangedObservers[id] = handler
        handlersLock.unlock()
    }

    public func removeFormatChangedObserver(id: String) {
        handlersLock.lock()
        formatChangedObservers.removeValue(forKey: id)
        handlersLock.unlock()
    }

    public var onFormatChanged: ((Double, Int?, String) -> Void)? {
        get {
            handlersLock.lock()
            let primary = _onFormatChanged
            let observers = Array(formatChangedObservers.values)
            handlersLock.unlock()
            guard primary != nil || !observers.isEmpty else { return nil }
            return { rate, bitDepth, desc in
                primary?(rate, bitDepth, desc)
                for observer in observers {
                    observer(rate, bitDepth, desc)
                }
            }
        }
        set {
            handlersLock.lock()
            _onFormatChanged = newValue
            handlersLock.unlock()
        }
    }

    internal var process: Process?
    private var outputHandle: FileHandle?
    internal var sigtermSource: DispatchSourceSignal?
    internal var sigintSource: DispatchSourceSignal?
    internal var buffer = Data()
    internal var bufferReadOffset: Int = 0
    internal let queue = DispatchQueue(label: "org.ksholokhov.amr.bitperfect.logstream", qos: .utility)

    internal enum SampleRateLogSource {
        case alacDecoder
        case figPlaybackReport
        case audioQueueStartupSync
        case audioQueueBuild
        case hlsWrapperOrGeneric
    }

    internal var pendingRate: Double?
    internal var pendingBitDepth: Int?
    internal var pendingIsAuthoritative: Bool = false
    internal var pendingHLSUpgradeCandidate: (sampleRate: Double, bitDepth: Int, rpSerial: Int?, timestamp: Date, reason: String)? = nil
    internal var pendingHLSFallbackCandidate: (sampleRate: Double, bitDepth: Int, isLossless: Bool, isSpatialAtmos: Bool, rpSerial: Int?, timestamp: Date, reason: String)? = nil
    internal var lastAudibleQueueStartupSync: (sampleRate: Double, timestamp: Date)? = nil
    internal var lastBuiltAudioQueueInfo: (sampleRate: Double, isLossless: Bool, rpSerial: Int?, timestamp: Date)? = nil
    internal var audioQueueBuildTimestampsByRPSerial: [Int: Date] = [:]
    internal var lastActiveDecoderInstancePointer: String? = nil
    internal var lastConfirmedAudioQueueRPSerial: Int? = nil
    internal var initialAuthoritativeLosslessRateForCurrentTrack: Double? = nil
    internal var peakConfirmedLosslessRateForCurrentTrack: Double? = nil
    internal var preInspectedRateForCurrentTrack: Double? = nil
    internal var hadStartupFallbackFromHigherPreInspectedRate: Bool = false
    internal var isRearmedForSameTrackReplay: Bool = false
    internal var lastPreSwitchLockedTrackKey: String? = nil
    internal var observedFigRenditionsForCurrentTrack: [(token: String?, sampleRate: Double, bitDepth: Int, isLossless: Bool)] = []
    internal var hasConfirmedHigherLosslessUpgradeOnCurrentTrack: Bool = false
    internal var debounceWorkItem: DispatchWorkItem?
    internal var lossyFallbackWorkItem: DispatchWorkItem?
    internal var sawColdLossyStartForCurrentTrack: Bool = false
    internal var sawHLSAdaptiveStreamForCurrentTrack: Bool = false
    internal var coldHLSSettleInterval: TimeInterval = 0.85
    internal var coldLossyDebounceInterval: TimeInterval = 1.8
    internal var hlsHiResFastStartHoldInterval: TimeInterval = 4.2
    internal var midTrackPrebufferRelatchSettleInterval: TimeInterval = 0.06
    internal var allowMidTrackPrebufferRelatchInTesting: Bool = false
    internal var allowSameTrackQueueRebuildRelatchInTesting: Bool = false

    internal func recordAudioQueueBuildTimestamp(rpSerial: Int, timestamp: Date) {
        if audioQueueBuildTimestampsByRPSerial[rpSerial] == nil {
            if audioQueueBuildTimestampsByRPSerial.count >= 16,
               let minKey = audioQueueBuildTimestampsByRPSerial.keys.min() {
                audioQueueBuildTimestampsByRPSerial.removeValue(forKey: minKey)
            }
            audioQueueBuildTimestampsByRPSerial[rpSerial] = timestamp
        }
    }

    // Track format cache to avoid mid-playback re-negotiation on re-played tracks (bounded FIFO <= 2000 entries, persisted to disk)
    public static let maxTrackFormatCacheEntries = 2000

    internal struct PersistedTrackFormatEntry: Codable, Equatable {
        let key: String
        let sampleRate: Double
        let bitDepth: Int
    }

    private let cacheLock = NSLock()
    private var trackFormatCache: [String: (sampleRate: Double, bitDepth: Int)] = [:]
    private var trackFormatCacheOrder: [String] = []
    private let cachePersistenceQueue = DispatchQueue(label: "org.ksholokhov.amr.bitperfect.formatcache", qos: .utility)
    private var cachePersistWorkItem: DispatchWorkItem?
    internal var customFormatCacheFileURLForTesting: URL?

    // Common standard audio sample rates
    public static let standardRates: [Double] = [
        44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0, 705600.0, 768000.0
    ]

    private init() {
        if AppStorageProvider.shared.object(forKey: "BitPerfectAutoSwitchEnabled") == nil {
            self._fastIsEnabled = true
        } else {
            self._fastIsEnabled = AppStorageProvider.shared.bool(forKey: "BitPerfectAutoSwitchEnabled")
        }
        if AppStorageProvider.shared.object(forKey: "StereoMasterEnforcementEnabled") == nil {
            self._fastIsStereoMasterEnforcementEnabled = true
        } else {
            self._fastIsStereoMasterEnforcementEnabled = AppStorageProvider.shared.bool(forKey: "StereoMasterEnforcementEnabled")
        }
        if !PlaybackRouter.shared.isTestingEnvironment {
            loadTrackFormatCacheFromDisk()
        }
    }

    deinit {
        stop()
    }

    // MARK: - Track Format Cache

    internal static func sanitizedCatalogId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let num = Int(trimmed),
              num >= 1_000_000 else {
            return nil
        }
        return trimmed
    }

    public func getCachedFormat(artist: String, title: String, catalogId: String? = nil) -> (sampleRate: Double, bitDepth: Int)? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cid = Self.sanitizedCatalogId(catalogId) {
            // Edition-isolated lookup: different catalog IDs of the same song title (e.g. 44.1 kHz standard vs 96 kHz Hi-Res remaster)
            // never collide when `catalogId` is known!
            return trackFormatCache["cid:\(cid)"]
        }
        guard !title.isEmpty else { return nil }
        let key = "\(artist.trimmingCharacters(in: .whitespacesAndNewlines)):\(title.trimmingCharacters(in: .whitespacesAndNewlines))".lowercased()
        return trackFormatCache[key]
    }

    public func cacheTrackFormat(artist: String, title: String, catalogId: String? = nil, sampleRate: Double, bitDepth: Int) {
        let cid = Self.sanitizedCatalogId(catalogId)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cid != nil || !cleanTitle.isEmpty else { return }
        var didMutate = false
        cacheLock.lock()
        if let cid {
            if storeTrackFormatLocked(key: "cid:\(cid)", sampleRate: sampleRate, bitDepth: bitDepth) {
                didMutate = true
            }
        }
        if !cleanTitle.isEmpty {
            let key = "\(artist.trimmingCharacters(in: .whitespacesAndNewlines)):\(cleanTitle)".lowercased()
            if storeTrackFormatLocked(key: key, sampleRate: sampleRate, bitDepth: bitDepth) {
                didMutate = true
            }
        }
        cacheLock.unlock()
        if didMutate {
            schedulePersistTrackFormatCache()
        }
    }

    internal func cacheLockedTrackKeyFormat(_ lockedKey: String, catalogId: String? = nil, sampleRate: Double, bitDepth: Int) {
        let cid = Self.sanitizedCatalogId(catalogId)
        guard !lockedKey.isEmpty || cid != nil else { return }
        var didMutate = false
        cacheLock.lock()
        if let cid {
            if storeTrackFormatLocked(key: "cid:\(cid)", sampleRate: sampleRate, bitDepth: bitDepth) {
                didMutate = true
            }
        }
        if !lockedKey.isEmpty {
            if storeTrackFormatLocked(key: lockedKey, sampleRate: sampleRate, bitDepth: bitDepth) {
                didMutate = true
            }
        }
        cacheLock.unlock()
        if didMutate {
            schedulePersistTrackFormatCache()
        }
    }

    public func removeCachedFormat(artist: String, title: String, catalogId: String? = nil) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = cleanTitle.isEmpty ? nil : "\(cleanArtist):\(cleanTitle)".lowercased()
        evictCachedTrackFormat(lockedKey: key, catalogId: catalogId)
    }

    internal func evictCachedTrackFormat(lockedKey: String?, catalogId: String? = nil) {
        let cid = Self.sanitizedCatalogId(catalogId)
        let cleanKey = lockedKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !cleanKey.isEmpty || cid != nil else { return }

        var keysToRemove = Set<String>()
        if let cid {
            keysToRemove.insert("cid:\(cid)")
        }
        var targetArtist = ""
        var targetTitleSuffix = ""
        if !cleanKey.isEmpty {
            keysToRemove.insert(cleanKey)
            if let colonIdx = cleanKey.firstIndex(of: ":") {
                targetArtist = String(cleanKey[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let titlePart = String(cleanKey[cleanKey.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !titlePart.isEmpty {
                    targetTitleSuffix = ":\(titlePart)"
                }
            }
        }

        var didMutate = false
        cacheLock.lock()
        if !targetTitleSuffix.isEmpty && !targetArtist.isEmpty {
            let targetTokens = Set(targetArtist.split(whereSeparator: \.isWhitespace).map(String.init))
            for existingKey in trackFormatCache.keys where !existingKey.hasPrefix("cid:") && existingKey.hasSuffix(targetTitleSuffix) {
                if let colonIdx = existingKey.firstIndex(of: ":") {
                    let otherArtist = String(existingKey[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let otherTokens = Set(otherArtist.split(whereSeparator: \.isWhitespace).map(String.init))
                    if MusicKitManager.artistsOverlap(targetArtist, otherArtist) ||
                       (!targetTokens.isEmpty && targetTokens == otherTokens) {
                        keysToRemove.insert(existingKey)
                    }
                }
            }
        }
        for k in keysToRemove {
            if trackFormatCache.removeValue(forKey: k) != nil {
                didMutate = true
            }
        }
        if didMutate {
            trackFormatCacheOrder.removeAll { keysToRemove.contains($0) }
        }
        cacheLock.unlock()
        if didMutate {
            schedulePersistTrackFormatCache()
        }
    }

    @discardableResult
    private func storeTrackFormatLocked(key: String, sampleRate: Double, bitDepth: Int) -> Bool {
        if let existing = trackFormatCache[key],
           abs(existing.sampleRate - sampleRate) < 0.5,
           existing.bitDepth == bitDepth {
            return false
        }
        if trackFormatCache[key] == nil {
            while trackFormatCache.count >= Self.maxTrackFormatCacheEntries, !trackFormatCacheOrder.isEmpty {
                let evicted = trackFormatCacheOrder.removeFirst()
                trackFormatCache.removeValue(forKey: evicted)
            }
            trackFormatCacheOrder.append(key)
        }
        trackFormatCache[key] = (sampleRate, bitDepth)
        return true
    }

    private func resolvedFormatCacheFileURL() -> URL? {
        if let custom = customFormatCacheFileURLForTesting {
            return custom
        }
        guard !PlaybackRouter.shared.isTestingEnvironment else { return nil }
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("AMR", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("track_format_cache_v2.json")
    }

    private func schedulePersistTrackFormatCache() {
        guard resolvedFormatCacheFileURL() != nil else { return }
        cacheLock.lock()
        cachePersistWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.flushTrackFormatCacheToDisk()
        }
        cachePersistWorkItem = item
        cacheLock.unlock()
        cachePersistenceQueue.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    public func flushTrackFormatCacheToDisk(to explicitURL: URL? = nil) {
        guard let targetURL = explicitURL ?? resolvedFormatCacheFileURL() else { return }
        let entries: [PersistedTrackFormatEntry] = cacheLock.withLock {
            cachePersistWorkItem?.cancel()
            cachePersistWorkItem = nil
            return trackFormatCacheOrder.compactMap { key in
                guard let val = trackFormatCache[key] else { return nil }
                return PersistedTrackFormatEntry(key: key, sampleRate: val.sampleRate, bitDepth: val.bitDepth)
            }
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        let parentDir = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try? data.write(to: targetURL, options: .atomic)
    }

    public func loadTrackFormatCacheFromDisk(from explicitURL: URL? = nil) {
        if explicitURL == nil,
           customFormatCacheFileURLForTesting == nil,
           !PlaybackRouter.shared.isTestingEnvironment,
           let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let legacyV1 = appSupport
                .appendingPathComponent("AMR", isDirectory: true)
                .appendingPathComponent("track_format_cache_v1.json")
            if FileManager.default.fileExists(atPath: legacyV1.path) {
                try? FileManager.default.removeItem(at: legacyV1)
                NSLog("[BitPerfectLogMonitor] 🧹 Purged legacy track_format_cache_v1.json (migrated to v2)")
            }
        }
        guard let sourceURL = explicitURL ?? resolvedFormatCacheFileURL(),
              let data = try? Data(contentsOf: sourceURL),
              let decoded = try? JSONDecoder().decode([PersistedTrackFormatEntry].self, from: data) else {
            return
        }
        cacheLock.lock()
        trackFormatCache.removeAll(keepingCapacity: true)
        trackFormatCacheOrder.removeAll(keepingCapacity: true)
        let tail = decoded.suffix(Self.maxTrackFormatCacheEntries)
        for entry in tail where !entry.key.isEmpty && entry.sampleRate >= 44_100.0 && entry.bitDepth > 0 {
            if trackFormatCache[entry.key] == nil {
                trackFormatCacheOrder.append(entry.key)
            }
            trackFormatCache[entry.key] = (entry.sampleRate, entry.bitDepth)
        }
        cacheLock.unlock()
    }

    internal func clearTrackFormatCacheForTesting() {
        cacheLock.lock()
        cachePersistWorkItem?.cancel()
        cachePersistWorkItem = nil
        trackFormatCache.removeAll()
        trackFormatCacheOrder.removeAll()
        cacheLock.unlock()
    }

    internal var trackFormatCacheCountForTesting: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return trackFormatCache.count
    }

    // MARK: - Lifecycle

    public func start() {
        queue.async { [weak self] in
            self?.startInternal()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopInternal()
        }
    }

    /// Discards any pre-buffered next-track sample rate (e.g. when the user enables Repeat One after Music.app pre-buffered the next song).
    public func clearPendingNextTrackFormat() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingNextTrackFormat = nil
            self.pendingNextTrackLossyPrebuffer = nil
            self.pendingHLSUpgradeCandidate = nil
            self.pendingHLSFallbackCandidate = nil
            self.lastAudibleQueueStartupSync = nil
            AudioProcessTapService.shared.resetMidTrackPrebufferRelatchState(
                synchronizeOnQueueForTesting: self.allowMidTrackPrebufferRelatchInTesting
            )
        }
    }

    /// Re-opens the HLS ABR quality upgrade window when the same track restarts from `0:00`
    /// (e.g. `Repeat One` loop wrap or pressing `⏮` / scrubbing back to `0:00`), without releasing
    /// the current hardware DAC lock if `Music.app` continues silently at the existing sample rate.
    public func rearmUpgradeWindowForSameTrackReplay() {
        queue.async { [weak self] in
            self?.rearmUpgradeWindowForSameTrackReplayInternal()
        }
    }

    public func rearmUpgradeWindowForSameTrackReplaySyncForTesting() {
        queue.sync {
            self.lastSameTrackReplayRearmAt = .distantPast
            self.rearmUpgradeWindowForSameTrackReplayInternal()
        }
    }

    internal func rearmUpgradeWindowForSameTrackReplayInternal() {
        let now = Date()
        let dedupWindow = min(1.2, max(0.08, self.hlsHiResFastStartHoldInterval * 0.5))
        if self.isFormatLockedForCurrentTrack && now.timeIntervalSince(self.lastSameTrackReplayRearmAt) < dedupWindow {
            // Ignore duplicate poll-driven re-arm (`PlayerStatusEngine` ~400ms after `seek(0)`) so an already-confirmed
            // Segment-1 Hi-Res lock and active Segment-0 fast-start shield are never wiped mid-startup!
            return
        }
        self.lastSameTrackReplayRearmAt = now
        self.lastResetTimestamp = now
        self.debounceWorkItem?.cancel()
        self.debounceWorkItem = nil
        self.pendingRate = nil
        self.pendingBitDepth = nil
        self.pendingIsAuthoritative = false
        self.pendingHLSUpgradeCandidate = nil
        self.pendingHLSFallbackCandidate = nil
        self.lastAudibleQueueStartupSync = nil
        self.lastBuiltAudioQueueInfo = nil
        self.audioQueueBuildTimestampsByRPSerial.removeAll(keepingCapacity: true)
        self.lastActiveDecoderInstancePointer = nil
        self.lastConfirmedAudioQueueRPSerial = nil
        self.pendingNextTrackFormat = nil
        self.pendingNextTrackLossyPrebuffer = nil
        self.initialAuthoritativeLosslessRateForCurrentTrack = self.currentIsLossless ? self.currentDetectedSampleRate : nil
        self.peakConfirmedLosslessRateForCurrentTrack = self.currentIsLossless ? self.currentDetectedSampleRate : nil
        self.activeHeldMidTrackHostSampleRateHz = nil
        self.hadStartupFallbackFromHigherPreInspectedRate = false
        self.observedFigRenditionsForCurrentTrack.removeAll(keepingCapacity: true)
        self.hasConfirmedHigherLosslessUpgradeOnCurrentTrack = false
        if self.isFormatLockedForCurrentTrack {
            self.lockTimestamp = now
            self.isRearmedForSameTrackReplay = true
            self.sawHLSAdaptiveStreamForCurrentTrack = true
            let holdSec = (self.coldHLSSettleInterval <= 0.0) ? 0.0 : self.hlsHiResFastStartHoldInterval
            let curDepth = self.currentDetectedBitDepth ?? 16
            if holdSec > 0.0,
               self.currentIsLossless,
               let curRate = self.currentDetectedSampleRate,
               (curRate > 48_300.0 || (curRate >= 47_900.0 && curDepth >= 24)) {
                self.hiResFastStartShieldUntil = now.addingTimeInterval(holdSec)
            } else {
                self.hiResFastStartShieldUntil = .distantPast
            }
        }
    }

    /// Suppresses trailing decoder teardown logs of the outgoing track while AMR stops/replaces the queue in `Music.app`,
    /// preventing old-track decoder lines from locking onto the incoming track before `play` executes.
    public func beginExplicitTrackSwitch() {
        if !PlaybackRouter.shared.isTestingEnvironment {
            SDMLinkTransportManager.shared.holdForTrackTransitionIfActive()
            AudioProcessTapService.shared.flushStreamBuffersForDiscontinuity()
            if !DLNADiscoveryManager.shared.hasActiveRenderer && AudioEngineController.shared.isActivePipelineHook {
                AudioEngineController.shared.requestTrackSwitchFadeOutMute(maxHoldMs: 750)
            }
        }
        queue.async { [weak self] in
            guard let self = self else { return }
            if let curKey = self.currentLockedTrackKey, !curKey.isEmpty {
                self.lastPreSwitchLockedTrackKey = curKey
            }
            let now = Date()
            self.isSuppressingTeardownLogs = true
            self.teardownSuppressStartedAt = now
            self.teardownSuppressDeadline = now.addingTimeInterval(2.5)
            self.debounceWorkItem?.cancel()
            self.debounceWorkItem = nil
            self.lossyFallbackWorkItem?.cancel()
            self.lossyFallbackWorkItem = nil
            self.pendingRate = nil
            self.pendingBitDepth = nil
            self.pendingIsAuthoritative = false
            self.pendingHLSUpgradeCandidate = nil
            self.pendingHLSFallbackCandidate = nil
            self.lastAudibleQueueStartupSync = nil
            self.lastBuiltAudioQueueInfo = nil
            self.audioQueueBuildTimestampsByRPSerial.removeAll(keepingCapacity: true)
            self.lastActiveDecoderInstancePointer = nil
            self.lastConfirmedAudioQueueRPSerial = nil
            self.initialAuthoritativeLosslessRateForCurrentTrack = nil
            self.preInspectedRateForCurrentTrack = nil
            self.hadStartupFallbackFromHigherPreInspectedRate = false
            self.isRearmedForSameTrackReplay = false
            self.observedFigRenditionsForCurrentTrack.removeAll(keepingCapacity: true)
            self.hasConfirmedHigherLosslessUpgradeOnCurrentTrack = false
            self.pendingNextTrackFormat = nil
            self.pendingNextTrackLossyPrebuffer = nil
            self.sawColdLossyStartForCurrentTrack = false
            self.sawHLSAdaptiveStreamForCurrentTrack = false
            self.currentIsSpatialAtmos = false
            self.isHoldingGaplessContinuationForVerification = false
            self.isFormatLockedForCurrentTrack = false
            self.isAuthoritativelyLocked = false
            self.currentLockedTrackKey = nil
            self.currentLockedCatalogId = nil
        }
    }

    /// Pre-stages an incoming track right as `MPMusicPlayerController.play` starts while keeping
    /// `isSuppressingTeardownLogs = true` across the brief post-`play` `/usr/bin/log stream` pipe flush
    /// (`<= maxPostPlayTeardownSuppression`, or until `com.apple.Music.playerInfo` confirms the new track).
    /// Starts USB DAC UAC2 PLL relock ~150 ms earlier without letting the outgoing track's teardown decoder log leak onto the new track.
    public func preLockExpectedTrackDuringExplicitSwitch(
        trackKey: String?,
        catalogId: String? = nil,
        expectedSampleRate: Double? = nil,
        expectedBitDepth: Int? = nil,
        maxPostPlayTeardownSuppression: TimeInterval = 0.22
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let suppressToken = self.teardownSuppressStartedAt
            self.resetTrackStateInternal(
                trackKey: trackKey,
                catalogId: catalogId,
                expectedSampleRate: expectedSampleRate,
                expectedBitDepth: expectedBitDepth,
                clearPrebuffer: true
            )
            if self.isSuppressingTeardownLogs {
                if maxPostPlayTeardownSuppression > 0 {
                    self.teardownSuppressDeadline = Date().addingTimeInterval(maxPostPlayTeardownSuppression)
                    self.queue.asyncAfter(deadline: .now() + maxPostPlayTeardownSuppression) { [weak self] in
                        guard let self = self else { return }
                        if self.isSuppressingTeardownLogs && self.teardownSuppressStartedAt == suppressToken {
                            self.isSuppressingTeardownLogs = false
                        }
                    }
                } else {
                    self.isSuppressingTeardownLogs = false
                    self.teardownSuppressDeadline = .distantPast
                }
            }
        }
    }

    /// Releases the teardown suppression gate right as the new track begins playback in `Music.app`.
    public func endExplicitTrackSwitch(
        trackKey: String?,
        catalogId: String? = nil,
        expectedSampleRate: Double? = nil,
        expectedBitDepth: Int? = nil
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isSuppressingTeardownLogs = false
            let cleanKey = trackKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let cleanCid = Self.sanitizedCatalogId(catalogId)
            let alreadyInitializedForSameSwitch: Bool = {
                guard Date().timeIntervalSince(self.lastResetTimestamp) < 5.0 else { return false }
                if let key = cleanKey, !key.isEmpty, let lockedKey = self.currentLockedTrackKey {
                    return self.matchesCurrentLockedTrack(incomingKey: key, lockedKey: lockedKey, incomingCatalogId: cleanCid)
                }
                if let cid = cleanCid, let lockedCid = self.currentLockedCatalogId {
                    return cid == lockedCid
                }
                return false
            }()
            if alreadyInitializedForSameSwitch {
                return
            }
            self.resetTrackStateInternal(
                trackKey: trackKey,
                catalogId: catalogId,
                expectedSampleRate: expectedSampleRate,
                expectedBitDepth: expectedBitDepth,
                clearPrebuffer: true
            )
        }
    }

    public func resetTrackState(
        trackKey: String? = nil,
        catalogId: String? = nil,
        expectedSampleRate: Double? = nil,
        expectedBitDepth: Int? = nil,
        clearPrebuffer: Bool = false
    ) {
        queue.async { [weak self] in
            self?.resetTrackStateInternal(
                trackKey: trackKey,
                catalogId: catalogId,
                expectedSampleRate: expectedSampleRate,
                expectedBitDepth: expectedBitDepth,
                clearPrebuffer: clearPrebuffer
            )
        }
    }

    public func resetTrackStateSyncForTesting(
        trackKey: String? = nil,
        catalogId: String? = nil,
        expectedSampleRate: Double? = nil,
        expectedBitDepth: Int? = nil
    ) {
        queue.sync {
            self.isSuppressingTeardownLogs = false
            self.resetTrackStateInternal(
                trackKey: trackKey,
                catalogId: catalogId,
                expectedSampleRate: expectedSampleRate,
                expectedBitDepth: expectedBitDepth,
                clearPrebuffer: trackKey == nil
            )
        }
    }

    public func processLogMessageForTesting(_ message: String) {
        queue.sync {
            self.parseMessage(message)
        }
    }

    private func matchesCurrentLockedTrack(incomingKey: String, lockedKey: String, incomingCatalogId: String?) -> Bool {
        if let inCid = incomingCatalogId, let curCid = self.currentLockedCatalogId {
            return inCid == curCid
        }
        if incomingKey == lockedKey {
            return true
        }
        if (self.currentLockedCatalogId == nil) != (incomingCatalogId == nil),
           let targetCid = self.currentLockedCatalogId ?? incomingCatalogId {
            let candidateKey = (self.currentLockedCatalogId != nil) ? incomingKey : lockedKey
            if let colonIdx = candidateKey.firstIndex(of: ":") {
                let candArtist = String(candidateKey[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let candTitle = String(candidateKey[candidateKey.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candTitle.isEmpty {
                    let lockedExpected: TrackInfo? = PlaybackStateStore.shared.withLock {
                        guard PlaybackStateStore.shared.isCustomQueuePlayback else { return nil }
                        let q = PlaybackStateStore.shared.activeCustomQueue
                        guard !q.isEmpty else { return nil }
                        for other in q {
                            let otherCid = MusicKitManager.extractNumericCatalogId(from: other)
                            if otherCid != targetCid,
                               QueueManager.shared.isTrackMatching(expected: other, candidateName: candTitle, candidateArtist: candArtist) {
                                return nil
                            }
                        }
                        let idx = PlaybackStateStore.shared.activeCustomQueueIndex
                        if idx >= 0 && idx < q.count,
                           MusicKitManager.extractNumericCatalogId(from: q[idx]) == targetCid {
                            return q[idx]
                        }
                        return q.first(where: { MusicKitManager.extractNumericCatalogId(from: $0) == targetCid })
                    }
                    if let expected = lockedExpected {
                        if QueueManager.shared.isTrackMatching(expected: expected, candidateName: candTitle, candidateArtist: candArtist) {
                            return true
                        }
                        if !LibraryService.hasConflictingVersionQualifier(expected.name, candTitle) {
                            for variant in MusicKitManager.shared.cachedTitleVariants(catalogId: targetCid) where !variant.name.isEmpty {
                                let probe = TrackInfo(
                                    id: expected.id,
                                    numericId: nil,
                                    name: variant.name,
                                    artist: variant.artist.isEmpty ? expected.artist : variant.artist,
                                    album: expected.album,
                                    duration: expected.duration
                                )
                                if QueueManager.shared.isTrackMatching(expected: probe, candidateName: candTitle, candidateArtist: candArtist) {
                                    return true
                                }
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    private func resetTrackStateInternal(
        trackKey: String?,
        catalogId: String? = nil,
        expectedSampleRate: Double?,
        expectedBitDepth: Int?,
        clearPrebuffer: Bool = false
    ) {
        let cleanKey = trackKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanCid = Self.sanitizedCatalogId(catalogId)

        // While staging a manual track switch, ignore intermediate unkeyed `stopped` / transport resets until `endExplicitTrackSwitch` runs
        if self.isSuppressingTeardownLogs {
            if Date() < self.teardownSuppressDeadline {
                if (cleanKey == nil || cleanKey?.isEmpty == true) && cleanCid == nil {
                    return
                }
            } else {
                self.isSuppressingTeardownLogs = false
            }
        }

        // Guard against false resetTrackState() on intermediate or localized (`'wayne shorter:...'` -> `'уэйн шортер:...'`)
        // playerInfo / StatusBuilder notifications for the SAME active track!
        if let key = cleanKey, !key.isEmpty,
           let lockedKey = self.currentLockedTrackKey,
           self.matchesCurrentLockedTrack(incomingKey: key, lockedKey: lockedKey, incomingCatalogId: cleanCid) {
            let hadNoCatalogIdBefore = (self.currentLockedCatalogId == nil && cleanCid != nil)
            if let cid = cleanCid, self.currentLockedCatalogId == nil {
                self.currentLockedCatalogId = cid
            }
            if key != lockedKey {
                self.currentLockedTrackKey = key
                if self.isFormatLockedForCurrentTrack, self.isAuthoritativelyLocked, self.currentIsLossless,
                   self.activeHeldMidTrackHostSampleRateHz == nil,
                   let rate = self.currentDetectedSampleRate {
                    let depth = self.currentDetectedBitDepth ?? (rate >= 48000.0 ? 24 : 16)
                    self.cacheLockedTrackKeyFormat(key, catalogId: self.currentLockedCatalogId, sampleRate: rate, bitDepth: depth)
                }
            }
            // If an earlier notification pre-locked from an un-ID'd title cache (`isAuthoritativelyLocked == false`)
            // and a subsequent notification for the same track supplies its exact `catalogId` whose edition-specific
            // `expectedSampleRate` differs (e.g. `44.1 kHz` standard vs `96.0 kHz` Hi-Res edition), apply the updated pre-inspected rate!
            let needsPreInspectedEditionCorrection: Bool = {
                guard self.isFormatLockedForCurrentTrack,
                      !self.isAuthoritativelyLocked,
                      !self.isHoldingGaplessContinuationForVerification,
                      hadNoCatalogIdBefore,
                      let expSr = expectedSampleRate,
                      let normExp = self.normalizeRate(expSr),
                      let curRate = self.currentDetectedSampleRate else {
                    return false
                }
                let rawExpDepth = expectedBitDepth ?? (normExp >= 48000.0 ? 24 : 16)
                let curDepth = self.currentDetectedBitDepth ?? (curRate >= 48000.0 ? 24 : 16)
                return abs(normExp - curRate) > 100.0 || rawExpDepth != curDepth
            }()
            if self.isFormatLockedForCurrentTrack && !needsPreInspectedEditionCorrection {
                NSLog("[BitPerfectLogMonitor] 🛡 Ignoring redundant resetTrackState for already-locked track '%@'", key)
                return
            }
            if !self.isFormatLockedForCurrentTrack && !clearPrebuffer && expectedSampleRate == nil && Date().timeIntervalSince(self.lastResetTimestamp) < 2.5 {
                // Ignore duplicate `PlayerStatusEngine` + `DistributedNotificationCenter` resets arriving milliseconds apart for the same awaiting-decoder track
                return
            }
        }

        // Guard against unkeyed transport resetTrackState() wiping a format lock that was just established by a keyed track notification < 1.2s ago
        if !clearPrebuffer, (cleanKey == nil || cleanKey?.isEmpty == true), expectedSampleRate == nil,
           let lockedKey = self.currentLockedTrackKey, !lockedKey.isEmpty,
           self.isFormatLockedForCurrentTrack, Date().timeIntervalSince(self.lockTimestamp) < 1.2 {
            NSLog("[BitPerfectLogMonitor] 🛡 Ignoring unkeyed resetTrackState within 1.2s of locking '%@'", lockedKey)
            return
        }

        // Guard against delayed keyed track notification (`PlayerStatusEngine` / `playerInfo` arriving 0.4–1.8s after `next` / `previous`)
        // overwriting a fresh authoritative `ACAppleLosslessDecoder` lock established moments earlier after `lastResetTimestamp`!
        let isActivelyStagingCloud = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isActivelyStagingInBuffer
        }
        if !clearPrebuffer, !isActivelyStagingCloud,
           let key = cleanKey, !key.isEmpty,
           self.currentLockedTrackKey == nil,
           self.isFormatLockedForCurrentTrack, self.isAuthoritativelyLocked,
           self.lockTimestamp >= self.lastResetTimestamp.addingTimeInterval(-0.05),
           Date().timeIntervalSince(self.lockTimestamp) < 4.5,
           let lockedRate = self.currentDetectedSampleRate {
            self.currentLockedTrackKey = key
            self.currentLockedCatalogId = cleanCid
            self.lossyFallbackWorkItem?.cancel()
            self.lossyFallbackWorkItem = nil
            // Keep `isFormatLockedForCurrentTrack = true` so `AACStreamDefault16Bit44kHz` NEVER fires and DAC stays locked,
            // while setting `isAuthoritativelyLocked = false` so if `previous` flushed an outgoing seek before opening the real decoder <12s later, it still self-heals once.
            self.isAuthoritativelyLocked = false
            self.lockTimestamp = Date()
            let lockedDepth = self.currentDetectedBitDepth ?? (lockedRate >= 48000.0 ? 24 : 16)
            if self.currentIsLossless {
                self.cacheLockedTrackKeyFormat(key, catalogId: cleanCid, sampleRate: lockedRate, bitDepth: lockedDepth)
            }
            SpectralIntegrityAnalyzer.shared.resetForNewTrack(trackKey: key)
            NSLog("[BitPerfectLogMonitor] 🛡 Adopted track key '%@' onto active authoritative lock (%.1f kHz, %d-bit)", key, lockedRate / 1000.0, lockedDepth)
            return
        }

        let prevLockedKey = self.currentLockedTrackKey
        let effectivePrevLockedKey = self.currentLockedTrackKey ?? self.lastPreSwitchLockedTrackKey
        self.lastPreSwitchLockedTrackKey = nil
        let prevDetectedRate = self.currentDetectedSampleRate
        let prevDetectedDepth = self.currentDetectedBitDepth
        let wasPrevFormatLocked = self.isFormatLockedForCurrentTrack
        let prevIsLossless = self.currentIsLossless
        let prevIsSpatialAtmos = self.currentIsSpatialAtmos
        let prevLockAge = Date().timeIntervalSince(self.lockTimestamp)
        let wasHoldingGaplessContinuation = self.isHoldingGaplessContinuationForVerification
        let prevHeldMidTrackHostRate = self.activeHeldMidTrackHostSampleRateHz

        if let key = cleanKey, !key.isEmpty {
            if self.currentLockedTrackKey != key {
                self.currentLockedCatalogId = cleanCid
            } else if let cleanCid {
                self.currentLockedCatalogId = cleanCid
            }
            self.currentLockedTrackKey = key
        } else {
            self.currentLockedTrackKey = nil
            self.currentLockedCatalogId = cleanCid
        }
        self.lastResetTimestamp = Date()

        self.debounceWorkItem?.cancel()
        self.debounceWorkItem = nil
        self.lossyFallbackWorkItem?.cancel()
        self.lossyFallbackWorkItem = nil
        self.preBoundaryCrossGridMuteWorkItem?.cancel()
        self.preBoundaryCrossGridMuteWorkItem = nil
        AudioProcessTapService.shared.resetMidTrackPrebufferRelatchState(
            synchronizeOnQueueForTesting: self.allowMidTrackPrebufferRelatchInTesting
        )
        self.pendingRate = nil
        self.pendingBitDepth = nil
        self.pendingIsAuthoritative = false
        self.pendingHLSUpgradeCandidate = nil
        self.pendingHLSFallbackCandidate = nil
        self.lastAudibleQueueStartupSync = nil
        self.lastBuiltAudioQueueInfo = nil
        self.audioQueueBuildTimestampsByRPSerial.removeAll(keepingCapacity: true)
        self.lastActiveDecoderInstancePointer = nil
        self.lastConfirmedAudioQueueRPSerial = nil
        self.initialAuthoritativeLosslessRateForCurrentTrack = nil
        self.peakConfirmedLosslessRateForCurrentTrack = nil
        self.activeHeldMidTrackHostSampleRateHz = nil
        self.preInspectedRateForCurrentTrack = nil
        self.hadStartupFallbackFromHigherPreInspectedRate = false
        self.isRearmedForSameTrackReplay = false
        self.observedFigRenditionsForCurrentTrack.removeAll(keepingCapacity: true)
        self.hasConfirmedHigherLosslessUpgradeOnCurrentTrack = false
        self.hiResFastStartShieldUntil = .distantPast
        self.lastSameTrackReplayRearmAt = .distantPast
        self.sawColdLossyStartForCurrentTrack = false
        self.sawHLSAdaptiveStreamForCurrentTrack = false
        self.currentIsSpatialAtmos = false
        self.isHoldingGaplessContinuationForVerification = false
        self.formatSwitchCountForCurrentTrack = 0
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.scheduledSmartTransitionStart = nil
            PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
            PlaybackStateStore.shared.lastPlayResumeCommandTime = .distantPast
        }
        SpectralIntegrityAnalyzer.shared.resetForNewTrack(trackKey: cleanKey ?? "")
        let didSwitchTrack = clearPrebuffer || (
            effectivePrevLockedKey != nil &&
            effectivePrevLockedKey?.isEmpty == false &&
            cleanKey != nil &&
            cleanKey?.isEmpty == false &&
            effectivePrevLockedKey != cleanKey
        )
        if didSwitchTrack && AudioEngineController.shared.isActivePipelineHook {
            AudioEngineController.shared.requestDiscontinuityFlush()
        }

        let keySuffix = (cleanKey?.isEmpty == false) ? " for '\(cleanKey!)'" : ""
        if !clearPrebuffer,
           let key = cleanKey, !key.isEmpty,
           let prebuffered = self.pendingNextTrackFormat,
           Date().timeIntervalSince(prebuffered.timestamp) < 600.0 {
            let prebufferMeta = self.pendingNextTrackPrebufferMeta
            self.pendingNextTrackFormat = nil
            self.pendingNextTrackLossyPrebuffer = nil
            let isLiveMonitorActive = (self.process?.isRunning == true) || self.simulateLiveLogStreamAttachedForTesting
            let holdSec = (self.coldHLSSettleInterval <= 0.0) ? 0.0 : self.hlsHiResFastStartHoldInterval
            let triggerReason: String
            if let rawReason = prebufferMeta?.reason, !rawReason.isEmpty {
                triggerReason = "PendingNextTrackPrebuffer [\(rawReason)]"
                if Self.extractFigRenditionToken(from: rawReason) != nil {
                    self.recordObservedFigRendition(
                        reason: rawReason,
                        sampleRate: prebuffered.sampleRate,
                        bitDepth: prebuffered.bitDepth,
                        isLossless: true
                    )
                }
            } else {
                triggerReason = "PendingNextTrackPrebuffer"
            }
            // When `Music.app` pre-buffers FairPlay HLS fast-start Segment 0 (`24-bit`, `<= 48.0 kHz` for a Hi-Res `> 48.3 kHz` track,
            // or `16-bit`, `44.1 kHz` for a `48.0 kHz / 24-bit` track such as `ONE OK ROCK — Prove`), lock the target clock immediately
            // at the `0:00` track boundary and stage Segment 0 as a deferred fast-start fallback (`4.2s` window). This prevents double
            // `768 <-> 705.6 kHz` USB DAC / UPnP `SetAVTransportURI` teardowns while still self-healing after `4.2s` if CDN downgraded!
            if isLiveMonitorActive,
               holdSec > 0.0,
               let sr = expectedSampleRate,
               let norm = self.normalizeRate(sr),
               Self.canShieldLosslessTargetAcrossFastStartSegment0(
                   lockedRate: norm,
                   lockedDepth: {
                       let raw = expectedBitDepth ?? (norm >= 48_000.0 ? 24 : 16)
                       return raw > 0 ? raw : (norm >= 48_000.0 ? 24 : 16)
                   }(),
                   segmentRate: prebuffered.sampleRate,
                   segmentDepth: prebuffered.bitDepth,
                   require24BitSegmentForHiResPrebuffer: true
               ) {
                let rawExpDepth = expectedBitDepth ?? 24
                let expDepth = rawExpDepth > 0 ? rawExpDepth : 24
                let lockNow = Date()
                self.isFormatLockedForCurrentTrack = true
                self.isAuthoritativelyLocked = false
                self.wasLastAuthoritativeStreamLossless = true
                self.preInspectedRateForCurrentTrack = norm
                self.lockTimestamp = lockNow
                self.hiResFastStartShieldUntil = lockNow.addingTimeInterval(holdSec)
                self.sawHLSAdaptiveStreamForCurrentTrack = true
                NSLog(
                    "[BitPerfectLogMonitor] 🔄 Track state reset%@ with pre-inspected Hi-Res format: %.1f kHz, %d-bit (holding across %.1f kHz fast-start prebuffer)",
                    keySuffix,
                    norm / 1000.0,
                    expDepth,
                    prebuffered.sampleRate / 1000.0
                )
                self.confirmSampleRate(norm, bitDepth: expDepth, isLossless: true, reason: "PreInspectedTrackFormat")
                _ = self.stageDeferredHiResFastStartFallback(
                    toRate: prebuffered.sampleRate,
                    bitDepth: prebuffered.bitDepth,
                    rpSerial: nil,
                    sampleTimeSeconds: 0.0,
                    reason: triggerReason
                )
            } else {
                // Live gapless pre-buffer telemetry emitted directly by Music.app's decoder takes strict priority over
                // historical disk cache (`expectedSampleRate`), immediately healing any stale cached entry at the 0.0s boundary!
                self.isFormatLockedForCurrentTrack = true
                self.isAuthoritativelyLocked = true
                self.wasLastAuthoritativeStreamLossless = true
                let lockNow = Date()
                self.lockTimestamp = lockNow
                if (prebuffered.sampleRate > 48_300.0 || (isLiveMonitorActive && prebuffered.sampleRate >= 47_900.0 && prebuffered.bitDepth >= 24)),
                   holdSec > 0.0 {
                    self.hiResFastStartShieldUntil = lockNow.addingTimeInterval(holdSec)
                    self.sawHLSAdaptiveStreamForCurrentTrack = true
                } else {
                    self.sawHLSAdaptiveStreamForCurrentTrack = prebufferMeta?.isHLSAdaptive ?? false
                }
                NSLog("[BitPerfectLogMonitor] ⚡️ Applying gapless pre-buffered format on new track start%@: %.1f kHz, %d-bit", keySuffix, prebuffered.sampleRate / 1000.0, prebuffered.bitDepth)
                self.confirmSampleRate(prebuffered.sampleRate, bitDepth: prebuffered.bitDepth, isLossless: true, reason: triggerReason)
            }
        } else if !clearPrebuffer,
                  let key = cleanKey, !key.isEmpty,
                  let lossyPrebuf = self.pendingNextTrackLossyPrebuffer,
                  Date().timeIntervalSince(lossyPrebuf.timestamp) < 600.0 {
            // Music.app pre-buffered a lossy (AAC / MP3 / Atmos) decoder for the incoming track (e.g. CDN no longer serves Lossless,
            // possibly on a DIFFERENT crystal clock grid such as 48.0 kHz AAC vs cached 44.1 kHz Lossless or 44.1 kHz AAC vs cached 96.0 kHz).
            // If the lossy prebuffer was already created >= `coldLossyDebounceInterval` ago during the outgoing track without any
            // follow-up lossless prebuffer, switch to `lossyPrebuf.sampleRate` and evict stale lossless cache immediately at 0.0s
            // (avoiding 1.8s on the wrong clock grid!); otherwise wait only the remaining settle window.
            let prebufAge = Date().timeIntervalSince(lossyPrebuf.timestamp)
            self.pendingNextTrackFormat = nil
            self.pendingNextTrackLossyPrebuffer = nil
            self.sawColdLossyStartForCurrentTrack = true
            self.sawHLSAdaptiveStreamForCurrentTrack = true
            self.currentIsSpatialAtmos = lossyPrebuf.isSpatialAtmos
            if Self.extractFigRenditionToken(from: lossyPrebuf.reason) != nil {
                self.recordObservedFigRendition(
                    reason: lossyPrebuf.reason,
                    sampleRate: lossyPrebuf.sampleRate,
                    bitDepth: 16,
                    isLossless: false
                )
            }
            if prebufAge >= self.coldLossyDebounceInterval {
                self.evictCachedTrackFormat(lockedKey: key, catalogId: self.currentLockedCatalogId)
                NSLog(
                    "[BitPerfectLogMonitor] ⬇️ [Lossy Stream Self-Heal] Applying pre-buffered lossy stream on track start for '%@' (%.1f kHz) and evicting stale lossless cache",
                    key,
                    lossyPrebuf.sampleRate / 1000.0
                )
                self.isFormatLockedForCurrentTrack = true
                self.isAuthoritativelyLocked = false
                self.lockTimestamp = Date()
                self.confirmSampleRate(
                    lossyPrebuf.sampleRate,
                    bitDepth: 16,
                    isLossless: false,
                    reason: "PendingNextTrackLossyPrebuffer [\(lossyPrebuf.reason)]",
                    allowHardwareSwitch: true,
                    isAuthoritativeSelfHeal: true
                )
            } else {
                if let sr = expectedSampleRate, let norm = self.normalizeRate(sr) {
                    let rawDepth = expectedBitDepth ?? (norm >= 48000.0 ? 24 : 16)
                    let depth = rawDepth > 0 ? rawDepth : (norm >= 48000.0 ? 24 : 16)
                    self.isFormatLockedForCurrentTrack = true
                    self.isAuthoritativelyLocked = false
                    self.lockTimestamp = Date()
                    self.currentDetectedSampleRate = norm
                    self.currentDetectedBitDepth = depth
                    self.currentIsLossless = true
                } else {
                    self.currentDetectedSampleRate = nil
                    self.currentDetectedBitDepth = nil
                    self.currentIsLossless = false
                    self.isFormatLockedForCurrentTrack = false
                    self.isAuthoritativelyLocked = false
                    self.lockTimestamp = .distantPast
                }
                self.pendingRate = lossyPrebuf.sampleRate
                self.pendingBitDepth = 16
                self.pendingIsAuthoritative = false
                let lossyDelay = max(0.05, self.coldLossyDebounceInterval - max(0.0, prebufAge))
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.debounceWorkItem = nil
                    guard !self.isAuthoritativelyLocked,
                          self.currentLockedTrackKey == key else {
                        return
                    }
                    let lossyRate = self.pendingRate ?? lossyPrebuf.sampleRate
                    self.pendingRate = nil
                    self.pendingBitDepth = nil
                    self.pendingIsAuthoritative = false
                    self.currentIsSpatialAtmos = lossyPrebuf.isSpatialAtmos
                    self.evictCachedTrackFormat(lockedKey: key, catalogId: self.currentLockedCatalogId)
                    NSLog(
                        "[BitPerfectLogMonitor] ⬇️ [Lossy Stream Self-Heal] Applying pre-buffered lossy stream for '%@' (%.1f kHz) and evicting stale lossless cache",
                        key,
                        lossyRate / 1000.0
                    )
                    self.isFormatLockedForCurrentTrack = true
                    self.isAuthoritativelyLocked = false
                    self.lockTimestamp = Date()
                    self.confirmSampleRate(
                        lossyRate,
                        bitDepth: 16,
                        isLossless: false,
                        reason: "PendingNextTrackLossyPrebuffer [\(lossyPrebuf.reason)]",
                        allowHardwareSwitch: true,
                        isAuthoritativeSelfHeal: true
                    )
                }
                self.debounceWorkItem = item
                self.queue.asyncAfter(deadline: .now() + lossyDelay, execute: item)
            }
        } else if let sr = expectedSampleRate, let norm = self.normalizeRate(sr) {
            let rawDepth = expectedBitDepth ?? (norm >= 48000.0 ? 24 : 16)
            let depth = rawDepth > 0 ? rawDepth : (norm >= 48000.0 ? 24 : 16)
            let isLiveMonitorActive = (self.process?.isRunning == true) || self.simulateLiveLogStreamAttachedForTesting
            let prevDepthResolved = !prevIsLossless
                ? 16
                : (prevDetectedRate.map { r in prevDetectedDepth ?? (r >= 48000.0 ? 24 : 16) } ?? 16)
            let is24BitOr48kLosslessCrossRateTransition: Bool = {
                guard !clearPrebuffer,
                      isLiveMonitorActive,
                      wasPrevFormatLocked,
                      prevIsLossless,
                      let pRate = prevDetectedRate,
                      let key = cleanKey, !key.isEmpty,
                      let pKey = prevLockedKey, !pKey.isEmpty, pKey != key else {
                    return false
                }
                return (pRate >= 47_900.0 || prevDepthResolved >= 24) && abs(norm - pRate) > 100.0
            }()
            let shouldHoldGaplessContinuation: Bool = {
                guard !clearPrebuffer,
                      prevHeldMidTrackHostRate == nil,
                      isLiveMonitorActive,
                      wasPrevFormatLocked,
                      prevLockAge >= 3.5 || wasHoldingGaplessContinuation,
                      let pRate = prevDetectedRate,
                      let key = cleanKey, !key.isEmpty,
                      let pKey = prevLockedKey, !pKey.isEmpty, pKey != key else {
                    return false
                }
                if is24BitOr48kLosslessCrossRateTransition {
                    // Do NOT hold the outgoing track's 48.0/88.2/96.0 kHz clock grid across a known cross-grid 24-bit lossless
                    // transition (e.g. `Prove 48.0 kHz -> Mad World 88.2 kHz`): FairPlay HLS shares the outgoing 48.0 kHz / 24-bit
                    // AudioQueue only for Mad World's 0..2.4s fast-start Segment 0 before upgrading to 88.2 kHz, so holding 48.0 kHz
                    // forces ~1s of wrong-grid 24.576 MHz Native DSD before tearing down to 22.5792 MHz!
                    return false
                }
                return !prevIsLossless || abs(norm - pRate) > 100.0 || depth != prevDepthResolved
            }()

            if shouldHoldGaplessContinuation, let pRate = prevDetectedRate, let key = cleanKey {
                // Music.app advanced naturally from an active locked track (`pRate`, `prevIsLossless`) with `pendingNextTrackFormat == nil`
                // (no new lossless decoder was pre-created during pre-buffering!). When consecutive tracks share the same stream format
                // (either `44.1/16 Lossless -> 44.1/16 Lossless` or `AAC -> AAC` when CDN stopped serving Lossless!), CoreMedia silently
                // reuses the existing AudioQueue without emitting a new `Input format:` log. Hold `(pRate, prevDepthResolved, prevIsLossless)`
                // unauthoritatively instead of jumping to an unverified cache entry (`norm`); if Music.app actually opens a lossless decoder
                // right after 0.0s, `wasUnauthoritative` immediately switches hardware, otherwise after 3.6s we heal or evict the stale cache!
                self.pendingNextTrackFormat = nil
                self.pendingNextTrackLossyPrebuffer = nil
                self.isFormatLockedForCurrentTrack = true
                self.isAuthoritativelyLocked = false
                self.isHoldingGaplessContinuationForVerification = true
                self.lockTimestamp = Date()
                if norm > pRate + 100.0 {
                    self.preInspectedRateForCurrentTrack = norm
                    self.sawHLSAdaptiveStreamForCurrentTrack = true
                }
                AudioProcessTapService.shared.clearTransientCrossGridBoundaryMute()
                self.currentIsSpatialAtmos = !prevIsLossless && prevIsSpatialAtmos
                self.currentDetectedSampleRate = pRate
                self.currentDetectedBitDepth = prevDepthResolved
                self.currentIsLossless = prevIsLossless
                self.currentDetectedBitRate = prevIsLossless
                    ? Int(pRate * Double(prevDepthResolved) * 2 / 1000.0)
                    : (self.currentIsSpatialAtmos ? 768 : 256)
                let heldDesc = self.formatQualityString(rate: pRate, bitDepth: prevDepthResolved, isLossless: prevIsLossless)
                self.currentQualityDescription = heldDesc
                NSLog(
                    "[BitPerfectLogMonitor] 🛡 Gapless continuation for '%@': holding active %.1f kHz (%d-bit, lossless=%d) while verifying cached %.1f kHz (%d-bit) against live Music.app decoder",
                    key,
                    pRate / 1000.0,
                    prevDepthResolved,
                    prevIsLossless ? 1 : 0,
                    norm / 1000.0,
                    depth
                )

                let callback = self.onFormatChanged
                let enabled = self.isEnabled
                let dspActive = AudioEngineController.shared.isActivePipelineHook
                let dspConfigured = AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough
                let activeSDMLink = DLNADiscoveryManager.shared.hasActiveRenderer && (DLNADiscoveryManager.shared.getActiveRenderer()?.isSDMLink == true)
                DispatchQueue.main.async {
                    callback?(pRate, prevDepthResolved, heldDesc)
                    if enabled || dspActive || dspConfigured || activeSDMLink {
                        NotificationCenter.default.post(
                            name: .bitPerfectFormatDidChange,
                            object: nil,
                            userInfo: [
                                "sampleRate": pRate,
                                "bitDepth": prevDepthResolved,
                                "description": heldDesc,
                                "reason": "GaplessHeldContinuation",
                                "isEnabled": enabled || dspActive || dspConfigured || activeSDMLink
                            ]
                        )
                    }
                    MenuManager.shared.updateMenuState()
                }

                let defaultVerifyDelay: TimeInterval = (norm > 48_300.0 && pRate < 48_300.0) ? 6.5 : 3.6
                let verifyDelay = self.gaplessContinuationHealDelayForTesting ?? defaultVerifyDelay
                let staleCachedRate = norm
                let checkItem = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    guard self.isHoldingGaplessContinuationForVerification,
                          self.isFormatLockedForCurrentTrack,
                          !self.isAuthoritativelyLocked,
                          self.currentLockedTrackKey == key else {
                        return
                    }
                    let hasAudioStarted: Bool
                    if self.simulateLiveLogStreamAttachedForTesting || PlaybackRouter.shared.isTestingEnvironment {
                        hasAudioStarted = true
                    } else {
                        let (stillTransitioning, cachedState, cachedPos) = PlaybackStateStore.shared.withLock {
                            (
                                PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isTransitioningTrack,
                                PlaybackStateStore.shared.lastPlayerStatusCache?.status.playerState ?? "stopped",
                                PlaybackStateStore.shared.lastPlayerStatusCache?.status.position ?? 0.0
                            )
                        }
                        hasAudioStarted = !stillTransitioning && (
                            (cachedState == "playing" && cachedPos > 0.25) ||
                            AudioProcessTapService.isMusicAppRunningAudioOutput()
                        )
                    }
                    guard hasAudioStarted else {
                        if Date().timeIntervalSince(self.lastResetTimestamp) < 15.0,
                           let retryItem = self.lossyFallbackWorkItem, !retryItem.isCancelled {
                            self.queue.asyncAfter(deadline: .now() + 2.5, execute: retryItem)
                        }
                        return
                    }

                    self.isHoldingGaplessContinuationForVerification = false
                    if prevIsLossless {
                        self.isAuthoritativelyLocked = true
                        self.cacheLockedTrackKeyFormat(key, catalogId: self.currentLockedCatalogId, sampleRate: pRate, bitDepth: prevDepthResolved)
                    } else {
                        self.isAuthoritativelyLocked = false
                        self.wasLastAuthoritativeStreamLossless = false
                        self.evictCachedTrackFormat(lockedKey: key, catalogId: self.currentLockedCatalogId)
                    }
                    let desc = self.formatQualityString(rate: pRate, bitDepth: prevDepthResolved, isLossless: prevIsLossless)
                    self.currentQualityDescription = desc
                    if prevIsLossless {
                        NSLog(
                            "[BitPerfectLogMonitor] ✅ Confirmed gapless stream continuation for '%@': %.1f kHz, %d-бит (%@) [Healed stale %.1f kHz cache]",
                            key,
                            pRate / 1000.0,
                            prevDepthResolved,
                            desc,
                            staleCachedRate / 1000.0
                        )
                    } else {
                        NSLog(
                            "[BitPerfectLogMonitor] ⬇️ Confirmed gapless lossy stream continuation for '%@': %.1f kHz (%@) [Evicted stale %.1f kHz lossless cache]",
                            key,
                            pRate / 1000.0,
                            desc,
                            staleCachedRate / 1000.0
                        )
                    }
                    let cb = self.onFormatChanged
                    let isEn = self.isEnabled
                    let isDsp = AudioEngineController.shared.isActivePipelineHook
                    let isDspCfg = AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough
                    let isSDMLink = DLNADiscoveryManager.shared.hasActiveRenderer && (DLNADiscoveryManager.shared.getActiveRenderer()?.isSDMLink == true)
                    DispatchQueue.main.async {
                        cb?(pRate, prevDepthResolved, desc)
                        if isEn || isDsp || isDspCfg || isSDMLink {
                            NotificationCenter.default.post(
                                name: .bitPerfectFormatDidChange,
                                object: nil,
                                userInfo: [
                                    "sampleRate": pRate,
                                    "bitDepth": prevDepthResolved,
                                    "description": desc,
                                    "reason": "GaplessConfirmedContinuation",
                                    "isEnabled": isEn || isDsp || isDspCfg || isSDMLink
                                ]
                            )
                        }
                        MenuManager.shared.updateMenuState()
                    }
                    DispatchQueue.global(qos: .utility).async {
                        UPnPMediaRendererServer.shared.notifySubscribers(force: true)
                    }
                }
                self.lossyFallbackWorkItem = checkItem
                self.queue.asyncAfter(deadline: .now() + verifyDelay, execute: checkItem)
            } else {
                self.isFormatLockedForCurrentTrack = true
                // Pre-inspected format comes from cache/metadata (not live ACAppleLosslessDecoder), so keep `isAuthoritativelyLocked = false`
                // allowing live ACAppleLosslessDecoder verification within 12.0s to confirm or self-heal the rate & bit depth!
                self.isAuthoritativelyLocked = false
                self.preInspectedRateForCurrentTrack = norm
                let lockNow = Date()
                self.lockTimestamp = lockNow
                self.pendingNextTrackFormat = nil
                self.pendingNextTrackLossyPrebuffer = nil
                let holdSec = (self.coldHLSSettleInterval <= 0.0) ? 0.0 : self.hlsHiResFastStartHoldInterval
                if holdSec > 0.0,
                   ((is24BitOr48kLosslessCrossRateTransition && norm > 48_300.0)
                    || (isLiveMonitorActive && norm >= 47_900.0 && depth >= 24)) {
                    self.hiResFastStartShieldUntil = lockNow.addingTimeInterval(holdSec)
                    self.sawHLSAdaptiveStreamForCurrentTrack = true
                }
                NSLog("[BitPerfectLogMonitor] 🔄 Track state reset%@ with pre-inspected format: %.1f kHz, %d-bit [Format Locked]", keySuffix, norm / 1000.0, depth)
                self.confirmSampleRate(norm, bitDepth: depth, isLossless: true, reason: "PreInspectedTrackFormat")

                if is24BitOr48kLosslessCrossRateTransition, let pRate = prevDetectedRate, let key = cleanKey {
                    let silentFallbackDelay = max(
                        self.gaplessContinuationHealDelayForTesting ?? 3.6,
                        holdSec > 0.0 ? (holdSec + 0.3) : 0.0
                    )
                    let expectedLockTime = lockNow
                    let checkItem = DispatchWorkItem { [weak self] in
                        guard let self = self else { return }
                        guard self.isFormatLockedForCurrentTrack,
                              !self.isAuthoritativelyLocked,
                              self.currentLockedTrackKey == key,
                              self.lockTimestamp == expectedLockTime,
                              self.debounceWorkItem == nil else {
                            return
                        }
                        self.hiResFastStartShieldUntil = .distantPast
                        self.isAuthoritativelyLocked = true
                        self.lockTimestamp = Date()
                        self.confirmSampleRate(
                            pRate,
                            bitDepth: prevDepthResolved,
                            isLossless: true,
                            reason: "SilentCrossRateContinuationSelfHeal",
                            allowHardwareSwitch: true,
                            isAuthoritativeSelfHeal: true
                        )
                    }
                    self.lossyFallbackWorkItem = checkItem
                    self.queue.asyncAfter(deadline: .now() + silentFallbackDelay, execute: checkItem)
                }
            }
        } else {
            if clearPrebuffer || cleanKey != nil {
                self.pendingNextTrackFormat = nil
                self.pendingNextTrackLossyPrebuffer = nil
            } else if let prebuffered = self.pendingNextTrackFormat, Date().timeIntervalSince(prebuffered.timestamp) >= 600.0 {
                self.pendingNextTrackFormat = nil
                self.pendingNextTrackLossyPrebuffer = nil
            }
            self.currentDetectedSampleRate = nil
            self.currentDetectedBitDepth = nil
            self.currentIsLossless = self.wasLastAuthoritativeStreamLossless
            self.isFormatLockedForCurrentTrack = false
            self.isAuthoritativelyLocked = false
            self.lockTimestamp = .distantPast
            NSLog("[BitPerfectLogMonitor] 🔄 Track state reset on track change%@ (Format lock released)", keySuffix)

            // Silent-decoder continuation safety net:
            // If Music.app reuses an already-open AudioQueue across tracks (or AMR attaches mid-track) without emitting a new
            // decoder log line, NEVER switch the hardware DAC mid-song and NEVER falsely downgrade ALAC Lossless to AAC 256!
            if !PlaybackRouter.shared.isTestingEnvironment, let key = cleanKey, !key.isEmpty {
                let checkItem = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    guard !self.isFormatLockedForCurrentTrack, self.currentLockedTrackKey == key else { return }
                    let (stillTransitioning, cachedState, cachedPos, cachedQual) = PlaybackStateStore.shared.withLock {
                        (
                            PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isTransitioningTrack,
                            PlaybackStateStore.shared.lastPlayerStatusCache?.status.playerState ?? "stopped",
                            PlaybackStateStore.shared.lastPlayerStatusCache?.status.position ?? 0.0,
                            PlaybackStateStore.shared.lastPlayerStatusCache?.status.audioQuality ?? ""
                        )
                    }
                    let hasAudioStarted = !stillTransitioning && (
                        (cachedState == "playing" && cachedPos > 0.25) ||
                        AudioProcessTapService.isMusicAppRunningAudioOutput()
                    )
                    guard hasAudioStarted else { return }

                    var activeHwRate = 44100.0
                    var activeHwDepth = 16
                    if let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0 {
                        let hw = HALDeviceManager.nominalSampleRate(deviceID: defID)
                        if let normHw = self.normalizeRate(hw), normHw >= 44100.0 {
                            activeHwRate = normHw
                        }
                        if activeHwRate >= 48000.0 {
                            activeHwDepth = 24
                        }
                    }
                    let explicitLossyMeta = cachedQual.contains("AAC") || cachedQual.contains("MP3")
                    let inferredLossless = explicitLossyMeta ? false : self.wasLastAuthoritativeStreamLossless
                    self.isFormatLockedForCurrentTrack = true
                    self.isAuthoritativelyLocked = false
                    self.lockTimestamp = Date()
                    self.confirmSampleRate(
                        activeHwRate,
                        bitDepth: inferredLossless ? activeHwDepth : 16,
                        isLossless: inferredLossless,
                        reason: "SilentDecoderContinuationGuard(NoMidTrackDACSwitch)",
                        allowHardwareSwitch: false
                    )
                }
                self.lossyFallbackWorkItem = checkItem
                self.queue.asyncAfter(deadline: .now() + 3.6, execute: checkItem)
            }
        }
    }

    public func reportLocalTrackFormat(sampleRate: Double, bitDepth: Int = 16, isLossless: Bool = true) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isFormatLockedForCurrentTrack || self.isHoldingGaplessContinuationForVerification else { return }
            guard let normalized = self.normalizeRate(sampleRate) else { return }
            let depth = !isLossless ? 16 : (bitDepth > 0 ? bitDepth : (normalized >= 48000.0 ? 24 : 16))
            self.debounceWorkItem?.cancel()
            self.debounceWorkItem = nil
            self.lossyFallbackWorkItem?.cancel()
            self.lossyFallbackWorkItem = nil
            self.isHoldingGaplessContinuationForVerification = false
            self.isFormatLockedForCurrentTrack = true
            self.confirmSampleRate(normalized, bitDepth: depth, isLossless: isLossless, reason: "LocalTrackMetadata")
        }
    }

    public func syncMusicAppSmartTransitions(forBitPerfectEnabled enabled: Bool, minimumEnforceInterval: TimeInterval = 0) {
        transitionsPrefLock.lock()
        defer { transitionsPrefLock.unlock() }

        if enabled && minimumEnforceInterval > 0 {
            let now = Date()
            if now.timeIntervalSince(lastSmartTransitionEnforcementAt) < minimumEnforceInterval {
                return
            }
            lastSmartTransitionEnforcementAt = now
        }

        let readTransitionsEnabled: () -> Bool?
        let writeTransitionsEnabled: (Bool) -> Void

        if let testAccessor = musicTransitionsPrefAccessorForTesting {
            readTransitionsEnabled = testAccessor.read
            writeTransitionsEnabled = testAccessor.write
        } else {
            guard !PlaybackRouter.shared.isTestingEnvironment else { return }
            let domain = "com.apple.Music" as CFString
            let key = "TransitionsEnabled" as CFString
            readTransitionsEnabled = {
                CFPreferencesAppSynchronize(domain)
                guard let raw = CFPreferencesCopyAppValue(key, domain) else { return nil }
                if let num = raw as? NSNumber {
                    return num.boolValue
                }
                return nil
            }
            writeTransitionsEnabled = { newBool in
                CFPreferencesSetAppValue(key, newBool ? kCFBooleanTrue : kCFBooleanFalse, domain)
                CFPreferencesAppSynchronize(domain)
            }
        }

        let savedRestoreKey = "BitPerfectSavedMusicTransitionsEnabled"
        if enabled {
            let current = readTransitionsEnabled()
            if current == true {
                AppStorageProvider.shared.set(true, forKey: savedRestoreKey)
                writeTransitionsEnabled(false)
                NSLog("[BitPerfectLogMonitor] 🛡 Bit-Perfect ON: Automatically disabled Music.app Smart Transition (AutoMix / Crossfade)")
            } else if current == nil {
                writeTransitionsEnabled(false)
                NSLog("[BitPerfectLogMonitor] 🛡 Bit-Perfect ON: Explicitly set Music.app TransitionsEnabled = false")
            }
        } else {
            let shouldRestore = AppStorageProvider.shared.bool(forKey: savedRestoreKey)
            AppStorageProvider.shared.removeObject(forKey: savedRestoreKey)
            if shouldRestore {
                writeTransitionsEnabled(true)
                NSLog("[BitPerfectLogMonitor] 🔄 Bit-Perfect OFF: Restored Music.app Smart Transition (TransitionsEnabled = true)")
            }
        }
    }

    private func startInternal() {
        if PlaybackRouter.shared.isTestingEnvironment {
            return
        }

        if self.isEnabled {
            syncMusicAppSmartTransitions(forBitPerfectEnabled: true)
        }
        if self.isStereoMasterEnforcementEnabled {
            syncMusicAppStereoMasterPreferences(enabled: true)
        }

        if let existing = self.process, existing.isRunning {
            return
        }
        stopInternal()
        reapPreviousLogStreamPIDFile()
        installSignalCleanupIfNeeded()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")

        // Process-scoped exact case-sensitive predicate (`process == "Music"`) with `--type log --no-backtrace`:
        // filters by PID inside diagnosticd (`~0.00%` idle CPU vs `2–3.5%` with cross-process `subsystem` + `CONTAINS[c]`)
        // while capturing 100% of ALAC / qlac / AAC decoder, FigPlaybackReport, AudioQueue, and Smart Transition events.
        let predicate = #"process == "Music" AND (eventMessage CONTAINS "Input format:" OR eventMessage CONTAINS "fpfs_ReportAudioPlaybackThroughFigLog" OR eventMessage CONTAINS "subaq_buildCAAudioQueue" OR eventMessage CONTAINS "srcASBD" OR eventMessage CONTAINS "Observe transition start:" OR eventMessage CONTAINS "overlapStartSourceTime:" OR eventMessage CONTAINS "smartTransitionWillBegin" OR eventMessage CONTAINS "overlappedPlaybackWillBegin")"#

        proc.arguments = [
            "stream",
            "--type", "log",
            "--no-backtrace",
            "--style", "ndjson",
            "--level", "debug",
            "--predicate", predicate
        ]

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let handle = outPipe.fileHandleForReading
        self.outputHandle = handle

        handle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty {
                // EOF reached / stream closed: remove handler immediately to prevent 100% CPU busy spin!
                h.readabilityHandler = nil
                return
            }
            self?.queue.async {
                self?.buffer.append(data)
                self?.drainBuffer()
            }
        }

        proc.terminationHandler = { [weak self] p in
            NSLog("[BitPerfectLogMonitor] Log process terminated with code \(p.terminationStatus)")
            self?.queue.async {
                self?.stopInternal()
            }
        }

        do {
            try proc.run()
            self.process = proc
            stateLock.withLock { _isLiveLogStreamRunning = true }
            writeLogStreamPIDFile(proc.processIdentifier)
            NSLog("[BitPerfectLogMonitor] 🚀 Focused log stream started successfully (PID: \(proc.processIdentifier)).")
        } catch {
            NSLog("[BitPerfectLogMonitor] ❌ Failed to start log stream: \(error)")
            stopInternal()
        }
    }

    private func stopInternal() {
        stateLock.withLock { _isLiveLogStreamRunning = false }
        outputHandle?.readabilityHandler = nil
        outputHandle = nil
        buffer.removeAll()
        bufferReadOffset = 0

        if let proc = process {
            process = nil
            proc.terminationHandler = nil
            clearLogStreamPIDFile()
            if proc.isRunning {
                let pid = proc.processIdentifier
                proc.terminate()
                queue.asyncAfter(deadline: .now() + 0.15) {
                    if proc.isRunning {
                        kill(pid, SIGKILL)
                    }
                }
            }
        }
    }

    // MARK: - DAC Reconnect / Device Switch Support

    public func reapplyCurrentFormat() {
        let dspActive = AudioEngineController.shared.isActivePipelineHook
        let dspConfigured = AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough
        let dlnaActive = DLNADiscoveryManager.shared.hasActiveRenderer
        let activeSDMLink = dlnaActive && (DLNADiscoveryManager.shared.getActiveRenderer()?.isSDMLink == true)
        if AudioEngineController.shared.isHardwareReconfigurationInFlight && !dlnaActive && !dspActive && !dspConfigured {
            // `AudioEngineController.stopPipeline()` is actively releasing Hog Mode & restoring exact track format once;
            // skip duplicate listener-triggered format resets during DefaultOutputDevice restoration.
            return
        }
        guard (isEnabled || dspActive || (dlnaActive && (dspConfigured || activeSDMLink))), let rate = currentDetectedSampleRate else { return }
        let bitDepth = currentDetectedBitDepth ?? (rate >= 48000.0 ? 24 : 16)
        if dspActive || (dspConfigured && !dlnaActive && AudioEngineController.shared.isHardwareReconfigurationInFlight) {
            let effectiveTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: Int(rate.rounded()))
            Self.routeFormatSwitchToActiveDSP(
                effectiveTapRate: effectiveTapRate,
                bitDepth: bitDepth,
                dlnaActive: dlnaActive
            )
            if dlnaActive {
                DispatchQueue.global(qos: .userInitiated).async {
                    DLNADiscoveryManager.shared.handleTrackFormatChanged(sampleRate: effectiveTapRate, bitDepth: bitDepth)
                }
            }
            return
        }
        NSLog("[BitPerfectLogMonitor] 🔄 Reapplying current format to audio device: %.1f kHz, %d-бит", rate / 1000.0, bitDepth)
        applyFormat(rate: rate, bitDepth: bitDepth)
        if dlnaActive {
            let effectiveTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: Int(rate.rounded()))
            DispatchQueue.global(qos: .userInitiated).async {
                DLNADiscoveryManager.shared.handleTrackFormatChanged(sampleRate: effectiveTapRate, bitDepth: bitDepth)
            }
        }
    }

    // MARK: - Debounce & Apply

    /// Returns the base crystal clock family (`44100` vs `48000`) for standard PCM sample rates.
    internal static func baseClockFamilyHz(for rate: Double) -> Int? {
        let hz = Int(rate.rounded())
        guard hz > 0 else { return nil }
        let m44 = (rate / 44_100.0).rounded()
        if hz % 44_100 == 0 || (m44 >= 1.0 && abs(rate - 44_100.0 * m44) <= 300.0) {
            return 44_100
        }
        let m48 = (rate / 48_000.0).rounded()
        if hz % 48_000 == 0 || (m48 >= 1.0 && abs(rate - 48_000.0 * m48) <= 300.0) {
            return 48_000
        }
        return nil
    }

    /// Evaluates whether a lossless HLS step-up can be applied immediately from a software `ACAppleLosslessDecoder`
    /// log without waiting for separate `FigPlaybackReport` / `subaq_performStartupSync` audible confirmation:
    /// - Upgrading from lossy (`!currentIsLossless`) to any lossless ALAC tier is always valid immediately.
    /// - Within the same `24-bit` crystal clock family (`48 -> 96/192 kHz` or `44.1 -> 88.2/176.4 kHz`), `ACAppleLosslessDecoder`
    ///   can upgrade directly during the opening `3.6s` HLS ladder.
    /// - Cross-family (`44.1 kHz -> 48/96/192 kHz`) or `16-bit -> 24-bit` (`0x1 -> 0x3`) lossless jumps — as well as
    ///   `ACCPEDecoderWrapper` (`qlac`) FairPlay wrapper probes — are staged in `pendingHLSUpgradeCandidate` and promoted
    ///   as soon as `fpfs_ReportAudioPlaybackThroughFigLog` or `subaq_performStartupSync` confirms active audible playback
    ///   (preventing aborted HLS Hi-Res probes like `Judgement 44.1k/16 -> 96k/24` from switching the DAC or poisoning cache,
    ///   while still allowing genuine delayed or second-play Hi-Res upgrades!).
    internal static func isDirectDecoderLosslessHLSStepUp(
        fromRate curRate: Double,
        fromDepth curDepth: Int,
        currentIsLossless: Bool,
        isAuthoritativelyLocked: Bool,
        toRate newRate: Double,
        toDepth newDepth: Int,
        newIsLossless: Bool
    ) -> Bool {
        guard newIsLossless else { return false }
        let isStrictlyHigher = !currentIsLossless
            || newRate > curRate + 100.0
            || (abs(newRate - curRate) <= 100.0 && newDepth > curDepth)
        guard isStrictlyHigher else { return false }
        guard currentIsLossless && isAuthoritativelyLocked else {
            return true
        }
        if abs(newRate - curRate) <= 100.0 {
            return newDepth > curDepth
        }
        guard curDepth >= 24, curRate <= 48_300.0, newRate > 48_300.0 else {
            return false
        }
        if let fromFamily = Self.baseClockFamilyHz(for: curRate),
           let toFamily = Self.baseClockFamilyHz(for: newRate),
           fromFamily != toFamily {
            return false
        }
        return true
    }

    internal static func canShieldLosslessTargetAcrossFastStartSegment0(
        lockedRate: Double,
        lockedDepth: Int,
        segmentRate: Double,
        segmentDepth: Int,
        require24BitSegmentForHiResPrebuffer: Bool = false
    ) -> Bool {
        if lockedRate > 48_300.0 {
            if require24BitSegmentForHiResPrebuffer {
                return segmentRate <= 48_300.0 && segmentDepth >= 24
            }
            return segmentRate + 100.0 < lockedRate
        }
        if lockedRate >= 47_900.0 && lockedDepth >= 24 {
            return segmentRate <= 44_250.0 && segmentDepth <= 16
        }
        return false
    }

    /// Returns `true` when `pendingNextTrackFormat` already holds a fresh (`< 45s`) Hi-Res lossless format (`> 48.3 kHz`,
    /// e.g. `ACCPEDecoderWrapper 88.2 / 96.0 / 176.4 / 192.0 kHz`) and an incoming pre-boundary log reports a FairPlay HLS
    /// `24-bit` `<= 48.3 kHz` fast-start Segment-0 rung (such as `[Boundary FigReport] 48.0 kHz / 24-bit` arriving ~2.4–15s
    /// after `Mad World`'s `88.2 kHz` decoder was already instantiated during `Prove -> Mad World` gapless pre-buffering).
    internal func shouldPreservePrebufferedHiResAgainstFastStartSegment0(
        incomingRate: Double,
        incomingBitDepth: Int,
        incomingIsLossless: Bool,
        now: Date
    ) -> Bool {
        guard incomingIsLossless,
              let existing = pendingNextTrackFormat,
              existing.sampleRate > 48_300.0,
              incomingRate <= 48_300.0,
              now.timeIntervalSince(existing.timestamp) < 45.0 else {
            return false
        }
        return Self.canShieldLosslessTargetAcrossFastStartSegment0(
            lockedRate: existing.sampleRate,
            lockedDepth: existing.bitDepth,
            segmentRate: incomingRate,
            segmentDepth: incomingBitDepth,
            require24BitSegmentForHiResPrebuffer: true
        )
    }

    /// Holds an active Hi-Res (`> 48.3 kHz`) or `48.0 kHz / 24-bit` track lock across `Music.app`'s `0.0–2.8s` FairPlay HLS
    /// fast-start Segment 0 (`48.0 / 44.1 kHz` for Hi-Res, or `44.1 kHz / 16-bit` for `48.0 kHz / 24-bit` tracks like `Prove`),
    /// avoiding a double `768 <-> 705.6 kHz` USB DAC / UPnP `SetAVTransportURI` teardown while preserving `0 ms` self-heal
    /// when HLS fast-start hold is not armed. If no target segment confirms within `hlsHiResFastStartHoldInterval` (`4.2s`),
    /// honestly downgrades hardware and updates `trackFormatCache`.
    internal func stageDeferredHiResFastStartFallback(
        toRate rate: Double,
        bitDepth validDepth: Int,
        rpSerial: Int?,
        sampleTimeSeconds: Double?,
        reason: String
    ) -> Bool {
        let now = Date()
        let holdSec = (coldHLSSettleInterval <= 0.0) ? 0.0 : hlsHiResFastStartHoldInterval
        let shieldActive = (now < hiResFastStartShieldUntil)
        let curDepth = currentDetectedBitDepth ?? ((currentDetectedSampleRate ?? 0.0) >= 48_000.0 ? 24 : 16)
        // Hold cached/pre-inspected Hi-Res (`> 48.3 kHz`, e.g. `Save Yourself` `88.2 kHz`) across FairPlay HLS `24-bit`
        // `<= 48.3 kHz` `qlac` fast-start Segment 0 on direct/explicit track start, and hold `48.0 kHz / 24-bit` (`Prove`)
        // across `44.1 kHz / 16-bit` HLS fast-start Segment 0 when the live fast-start shield is active.
        let isPreInspectedHLSFastStartSegment0 = !isAuthoritativelyLocked
            && sawHLSAdaptiveStreamForCurrentTrack
            && ((validDepth >= 24 && rate <= 48_300.0 && (currentDetectedSampleRate ?? 0.0) > 48_300.0)
                || (shieldActive && rate <= 44_250.0 && validDepth <= 16))
        guard holdSec > 0.0,
              isFormatLockedForCurrentTrack,
              (isRearmedForSameTrackReplay || shieldActive || isPreInspectedHLSFastStartSegment0),
              currentIsLossless,
              let curRate = currentDetectedSampleRate,
              Self.canShieldLosslessTargetAcrossFastStartSegment0(
                  lockedRate: curRate,
                  lockedDepth: curDepth,
                  segmentRate: rate,
                  segmentDepth: validDepth
              ),
              now.timeIntervalSince(lockTimestamp) < 12.0 else {
            return false
        }

        // If `ACCPEDecoderWrapper` ALREADY confirmed the target Hi-Res Segment-1 decoder (`88.2 / 96 / 192 kHz`, setting
        // `isAuthoritativelyLocked = true` and `isRearmedForSameTrackReplay = false`) a few milliseconds BEFORE `FigPlaybackReport`
        // or `subaq_performStartupSync` reports Segment 0 (`48.0 kHz` at `0:00`, `amr.log:3328-3330`), keep `curRate` locked
        // unconditionally across Segment 0 without arming a fallback downgrade timer!
        if isAuthoritativelyLocked && !isRearmedForSameTrackReplay && shieldActive {
            if let st = sampleTimeSeconds, st >= holdSec + 0.5 {
                return false
            }
            NSLog(
                "[BitPerfectLogMonitor] 🛡 Shielded confirmed %.1f kHz Hi-Res lock from trailing %.1f kHz (%d-bit) HLS Segment-0 report",
                curRate / 1000.0,
                rate / 1000.0,
                validDepth
            )
            return true
        }

        if hiResFastStartShieldUntil < now.addingTimeInterval(holdSec) {
            hiResFastStartShieldUntil = now.addingTimeInterval(holdSec)
        }
        lossyFallbackWorkItem?.cancel()
        lossyFallbackWorkItem = nil
        sawHLSAdaptiveStreamForCurrentTrack = true
        if debounceWorkItem != nil,
           pendingIsAuthoritative,
           let pr = pendingRate,
           abs(pr - rate) <= 100.0 {
            pendingBitDepth = validDepth
            return true
        }

        pendingRate = rate
        pendingBitDepth = validDepth
        pendingIsAuthoritative = true
        let expectedKey = currentLockedTrackKey
        let expectedLockTime = lockTimestamp
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.debounceWorkItem = nil
            guard self.isFormatLockedForCurrentTrack,
                  self.currentLockedTrackKey == expectedKey,
                  self.lockTimestamp == expectedLockTime,
                  (!self.isAuthoritativelyLocked || self.isRearmedForSameTrackReplay),
                  let activeRate = self.currentDetectedSampleRate,
                  activeRate > rate + 100.0 else {
                return
            }
            if let rp = rpSerial {
                self.lastConfirmedAudioQueueRPSerial = max(self.lastConfirmedAudioQueueRPSerial ?? rp, rp)
            }
            let prevPeak = self.peakConfirmedLosslessRateForCurrentTrack ?? 0.0
            if activeRate > prevPeak {
                self.peakConfirmedLosslessRateForCurrentTrack = activeRate
            }
            let targetRate = self.pendingRate ?? rate
            let targetDepth = self.pendingBitDepth ?? validDepth
            self.pendingRate = nil
            self.pendingBitDepth = nil
            self.pendingIsAuthoritative = false
            self.pendingHLSUpgradeCandidate = nil
            self.pendingHLSFallbackCandidate = nil
            self.lastAudibleQueueStartupSync = nil
            self.isRearmedForSameTrackReplay = false
            self.hiResFastStartShieldUntil = .distantPast
            self.isAuthoritativelyLocked = true
            self.currentIsLossless = true
            self.lockTimestamp = Date()
            NSLog(
                "[BitPerfectLogMonitor] ⬇️ [HLS Fast-Start Fallback] No %.1f kHz Hi-Res segment arrived within %.1fs for '%@' — switching to %.1f kHz (%d-bit)",
                activeRate / 1000.0,
                holdSec,
                self.currentLockedTrackKey ?? "-",
                targetRate / 1000.0,
                targetDepth
            )
            self.confirmSampleRate(
                targetRate,
                bitDepth: targetDepth,
                isLossless: true,
                reason: "HLSFastStartFallbackConfirmed [\(reason)]",
                allowHardwareSwitch: true,
                isQualityUpgrade: true,
                isAuthoritativeSelfHeal: true,
                confirmedSampleTimeSeconds: sampleTimeSeconds,
                isMidTrackABRFallback: true
            )
        }
        debounceWorkItem = item
        NSLog(
            "[BitPerfectLogMonitor] ⏳ Holding %.1f kHz Hi-Res lock across %.1f kHz (%d-bit) HLS fast-start segment (%.1fs window)",
            curRate / 1000.0,
            rate / 1000.0,
            validDepth,
            holdSec
        )
        queue.asyncAfter(deadline: .now() + holdSec, execute: item)
        return true
    }

    internal func sampleRateDetected(
        _ rate: Double,
        bitDepth: Int,
        isAuthoritative: Bool,
        isLossless: Bool = true,
        source: SampleRateLogSource = .alacDecoder,
        rpSerial: Int? = nil,
        sampleTimeSeconds: Double? = nil,
        decoderInstancePointer: String? = nil,
        reason: String
    ) {
        // Filter out unreasonable rates
        guard rate >= 44100.0 && rate <= 768000.0 else { return }
        let validDepth = !isLossless ? 16 : (bitDepth > 0 ? bitDepth : (rate >= 48000.0 ? 24 : 16))

        // 0. Explicit Track Switch Teardown Gate:
        // Ignore trailing ALACDecoder / AudioQueue logs from the dying outgoing track while AMR is replacing the queue in Music.app!
        if isSuppressingTeardownLogs {
            if Date() < teardownSuppressDeadline {
                NSLog("[BitPerfectLogMonitor] 🛡 Ignored teardown decoder log (%.1f kHz, %d-bit) while staging new track", rate / 1000.0, validDepth)
                return
            }
            isSuppressingTeardownLogs = false
        }

        let now = Date()

        // 1. Strict Mid-Playback Format Lock, Audible-Confirmed HLS ABR Quality Upgrade/Fallback & Gapless Pre-buffering Isolation:
        if isFormatLockedForCurrentTrack {
            let elapsed = now.timeIntervalSince(lockTimestamp)
            let curRate = currentDetectedSampleRate ?? 0.0
            let curDepth = currentDetectedBitDepth ?? 16
            let isStrictlyHigherLosslessQuality = isLossless && (
                !currentIsLossless ||
                rate > curRate + 100.0 ||
                (abs(rate - curRate) <= 100.0 && validDepth > curDepth)
            )
            let isDirectDecoderUpgrade = Self.isDirectDecoderLosslessHLSStepUp(
                fromRate: curRate,
                fromDepth: curDepth,
                currentIsLossless: currentIsLossless,
                isAuthoritativelyLocked: isAuthoritativelyLocked,
                toRate: rate,
                toDepth: validDepth,
                newIsLossless: isLossless
            )
            let (isNearTrackEnd, currentPlayheadPos): (Bool, Double) = PlaybackStateStore.shared.withLock {
                let recentSeek = Date().timeIntervalSince(PlaybackStateStore.shared.lastSeekCommandTime) < 2.5
                    || Date().timeIntervalSince(PlaybackStateStore.shared.seekTargetDate) < 2.5
                let seekPos = PlaybackStateStore.shared.seekTargetPosition ?? PlaybackStateStore.shared.lastKnownPosition
                guard let cached = PlaybackStateStore.shared.lastPlayerStatusCache else {
                    return (false, recentSeek ? seekPos : 0.0)
                }
                let dur = cached.status.duration
                let pos = recentSeek
                    ? seekPos
                    : max(PlaybackStateStore.shared.lastKnownPosition, cached.status.position)
                let endWindow = (dur > 35.0) ? 28.0 : 15.0
                let nearEnd = dur > 0 && (dur - pos) < endWindow && pos > 4.0
                return (nearEnd, pos)
            }
            let trackLosslessCeiling = max(
                peakConfirmedLosslessRateForCurrentTrack ?? 0.0,
                preInspectedRateForCurrentTrack ?? 0.0
            )
            let isRecoveringPriorConfirmedLosslessOnCurrentTrack = !isNearTrackEnd
                && isLossless
                && trackLosslessCeiling > curRate + 100.0
                && rate <= trackLosslessCeiling + 100.0
            let withinOpeningLosslessABRWindow = !currentIsLossless
                || !isAuthoritativelyLocked
                || currentPlayheadPos <= 20.0
                || isRecoveringPriorConfirmedLosslessOnCurrentTrack
            let incomingFigItemCode: String? = (source == .figPlaybackReport)
                ? Self.extractFigPlaybackItemCode(from: reason)
                : nil
            let isDifferentFigPlaybackItem: Bool = {
                guard source == .figPlaybackReport,
                      !isRearmedForSameTrackReplay,
                      let inCode = incomingFigItemCode else {
                    return false
                }
                let observedCodes = observedFigRenditionsForCurrentTrack.compactMap {
                    $0.token.flatMap(Self.extractFigPlaybackItemCode)
                }
                return !observedCodes.isEmpty && !observedCodes.contains(inCode)
            }()

            // 1-lossy. Pre-inspected / Held Cache / Same-Track Replay vs Live Lossy Stream Self-Heal (including cross-grid 44.1 <-> 48.0 kHz AAC):
            // When a track was pre-locked from `trackFormatCache`, held via gapless continuation (`isAuthoritativelyLocked == false`),
            // or restarted from `0:00` (`isRearmedForSameTrackReplay == true`), wait `coldLossyDebounceInterval` (1.8s) for a follow-up
            // lossless ALAC/qlac upgrade; if none arrives, evict any stale lossless cache entry and switch hardware & SDM to the live lossy rate!
            let isUnauthoritativeColdLossyFigReport = (source == .figPlaybackReport)
                && !isDifferentFigPlaybackItem
                && !isNearTrackEnd
                && !isLossless
                && currentIsLossless
                && !isAuthoritativelyLocked
                && !isRearmedForSameTrackReplay
                && elapsed < 12.0
            let canSelfHealLossyStartup = (!isAuthoritativelyLocked || isRearmedForSameTrackReplay)
                && (source != .figPlaybackReport || isUnauthoritativeColdLossyFigReport)
                && source != .audioQueueStartupSync
            let isLossyStartupOrCrossGridShift = !isLossless && canSelfHealLossyStartup && elapsed < 15.0 && (
                currentIsLossless ||
                isHoldingGaplessContinuationForVerification ||
                abs(rate - curRate) > 100.0
            )
            if isLossyStartupOrCrossGridShift {
                if source == .figPlaybackReport {
                    recordObservedFigRendition(reason: reason, sampleRate: rate, bitDepth: 16, isLossless: false)
                }
                sawColdLossyStartForCurrentTrack = true
                sawHLSAdaptiveStreamForCurrentTrack = true
                if isHoldingGaplessContinuationForVerification {
                    lossyFallbackWorkItem?.cancel()
                    lossyFallbackWorkItem = nil
                    isHoldingGaplessContinuationForVerification = false
                }
                let isSpatialNow = currentIsSpatialAtmos
                pendingRate = rate
                pendingBitDepth = 16
                pendingIsAuthoritative = false
                debounceWorkItem?.cancel()
                let lossyDelay = max(0.05, coldLossyDebounceInterval)
                let expectedKey = currentLockedTrackKey
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.debounceWorkItem = nil
                    guard (!self.isAuthoritativelyLocked || self.isRearmedForSameTrackReplay),
                          self.currentLockedTrackKey == expectedKey else {
                        return
                    }
                    let lossyRate = self.pendingRate ?? rate
                    self.pendingRate = nil
                    self.pendingBitDepth = nil
                    self.pendingIsAuthoritative = false
                    self.isRearmedForSameTrackReplay = false
                    self.pendingHLSFallbackCandidate = nil
                    self.currentIsSpatialAtmos = isSpatialNow
                    self.evictCachedTrackFormat(lockedKey: self.currentLockedTrackKey, catalogId: self.currentLockedCatalogId)
                    NSLog(
                        "[BitPerfectLogMonitor] ⬇️ [Lossy Stream Self-Heal] No lossless decoder arrived within %.1fs for '%@' — evicting stale lossless cache and switching to %.1f kHz lossy stream",
                        lossyDelay,
                        self.currentLockedTrackKey ?? "-",
                        lossyRate / 1000.0
                    )
                    self.isFormatLockedForCurrentTrack = true
                    self.isAuthoritativelyLocked = false
                    self.lockTimestamp = Date()
                    self.confirmSampleRate(
                        lossyRate,
                        bitDepth: 16,
                        isLossless: false,
                        reason: "LossyFallbackSelfHeal [\(reason)]",
                        allowHardwareSwitch: true,
                        isAuthoritativeSelfHeal: true
                    )
                }
                debounceWorkItem = item
                queue.asyncAfter(deadline: .now() + lossyDelay, execute: item)
                return
            }

            // 1a. Active Playback Report (`fpfs_ReportAudioPlaybackThroughFigLog`):
            // Fires strictly for the currently audible stream (never for aborted probes and never for silent next-track pre-buffering!).
            // Authoritatively confirms ANY active HLS ABR upgrade OR active mid-track ABR fallback (including `88.2 kHz Lossless -> 48.0 kHz AAC/Lossless`).
            if source == .figPlaybackReport {
                let candidateDepth: Int? = (!isAuthoritative && isLossless) ? (
                    pendingHLSUpgradeCandidate.flatMap { cand in
                        (abs(cand.sampleRate - rate) <= 100.0 && now.timeIntervalSince(cand.timestamp) < 30.0) ? cand.bitDepth : nil
                    } ?? pendingHLSFallbackCandidate.flatMap { fb in
                        (fb.isLossless && abs(fb.sampleRate - rate) <= 100.0 && now.timeIntervalSince(fb.timestamp) < 30.0) ? fb.bitDepth : nil
                    }
                ) : nil
                let effectiveDepth = isLossless ? (candidateDepth ?? validDepth) : 16

                // When `FigStreamPlayer` begins rendering the incoming next track ~300–550 ms ahead of `playerInfo`
                // (identified by a new `FigPlaybackItem` code `<0x...|I/DKW.01>` != `<0x...|I/GQA.01>`, or by `isNearTrackEnd`
                // while authoritatively locked on the outgoing song), buffer its exact format in `pendingNextTrackFormat`
                // (`Judgement 44.1/16 -> WINNER 96.0/24`) instead of dropping it or attributing it to the outgoing track!
                if isDifferentFigPlaybackItem || (isNearTrackEnd && isAuthoritativelyLocked && !isRearmedForSameTrackReplay) {
                    if isDifferentFigPlaybackItem {
                        pendingHLSFallbackCandidate = nil
                    }
                    let differsFromOutgoing = abs(rate - curRate) > 100.0
                        || effectiveDepth != curDepth
                        || isLossless != currentIsLossless
                    if isDifferentFigPlaybackItem || differsFromOutgoing {
                        if isLossless {
                            if shouldPreservePrebufferedHiResAgainstFastStartSegment0(
                                incomingRate: rate,
                                incomingBitDepth: effectiveDepth,
                                incomingIsLossless: true,
                                now: now
                            ) {
                                let preservedRate = pendingNextTrackFormat?.sampleRate ?? rate
                                let preservedDepth = pendingNextTrackFormat?.bitDepth ?? effectiveDepth
                                NSLog(
                                    "[BitPerfectLogMonitor] 🛡 [Boundary FigReport] Preserved pre-buffered Hi-Res %.1f kHz across %.1f kHz (%d-bit) HLS Segment-0 report",
                                    preservedRate / 1000.0,
                                    rate / 1000.0,
                                    effectiveDepth
                                )
                                if isDifferentFigPlaybackItem {
                                    preSwitchLocalBitPerfectDACOnBoundaryFigReportIfNeeded(
                                        targetRate: preservedRate,
                                        targetBitDepth: preservedDepth,
                                        outgoingRate: curRate
                                    )
                                }
                                return
                            }
                            pendingNextTrackLossyPrebuffer = nil
                            pendingNextTrackFormat = (sampleRate: rate, bitDepth: effectiveDepth, timestamp: now)
                            pendingNextTrackPrebufferMeta = (
                                reason: reason,
                                isHLSAdaptive: reason.lowercased().contains("qlac")
                            )
                            armCrossGridGaplessPrebufferBoundaryMuteIfNeeded(nextRate: rate, currentRate: curRate)
                        } else {
                            let lowerReason = reason.lowercased()
                            let isSpatial = lowerReason.contains("qec3") || lowerReason.contains("ec-3") || lowerReason.contains("atmos")
                            pendingNextTrackFormat = nil
                            pendingNextTrackLossyPrebuffer = (
                                sampleRate: rate,
                                isSpatialAtmos: isSpatial,
                                timestamp: now,
                                reason: reason
                            )
                        }
                        NSLog(
                            "[BitPerfectLogMonitor] 🛡 [Boundary FigReport] Buffered incoming next-track format (%.1f kHz, %d-bit, lossless=%d) ahead of playerInfo",
                            rate / 1000.0,
                            effectiveDepth,
                            isLossless ? 1 : 0
                        )
                        if isDifferentFigPlaybackItem {
                            preSwitchLocalBitPerfectDACOnBoundaryFigReportIfNeeded(
                                targetRate: rate,
                                targetBitDepth: effectiveDepth,
                                outgoingRate: curRate
                            )
                        }
                    }
                    return
                }

                let isHigherAudibleLossless = isLossless && (
                    !currentIsLossless ||
                    rate > curRate + 100.0 ||
                    (abs(rate - curRate) <= 100.0 && effectiveDepth > curDepth)
                )
                let wasUnauthoritative = (!isAuthoritativelyLocked || isRearmedForSameTrackReplay)
                    && isLossless
                    && (isAuthoritative || candidateDepth != nil || abs(rate - curRate) <= 100.0)
                let isConfirmedAudibleUpgrade = isHigherAudibleLossless && !isNearTrackEnd && (
                    elapsed < 30.0 || sawHLSAdaptiveStreamForCurrentTrack || !currentIsLossless
                )
                let isConfirmedAudibleFallback = !isNearTrackEnd && (
                    (isLossless && currentIsLossless && (rate + 100.0 < curRate || (abs(rate - curRate) <= 100.0 && effectiveDepth < curDepth))) ||
                    (!isLossless && (currentIsLossless || abs(rate - curRate) > 100.0))
                )

                if isLossless && abs(rate - curRate) <= 100.0,
                   let cand = pendingHLSUpgradeCandidate, abs(cand.sampleRate - curRate) > 100.0 {
                    // Active audible stream is still running at `curRate` -> clear stale unconfirmed higher-rate probe
                    if let pendingNext = pendingNextTrackFormat,
                       abs(pendingNext.sampleRate - cand.sampleRate) <= 100.0,
                       abs(pendingNext.timestamp.timeIntervalSince(cand.timestamp)) < 1.0 {
                        pendingNextTrackFormat = nil
                    }
                    pendingHLSUpgradeCandidate = nil
                }

                if isConfirmedAudibleFallback && isLossless,
                   stageDeferredHiResFastStartFallback(
                       toRate: rate,
                       bitDepth: effectiveDepth,
                       rpSerial: rpSerial,
                       sampleTimeSeconds: sampleTimeSeconds,
                       reason: reason
                   ) {
                    return
                }

                if isConfirmedAudibleFallback && isAuthoritativelyLocked {
                    let figToken = Self.extractFigRenditionToken(from: reason)
                    let hasFreshFallbackDecoderOrQueueCandidate: Bool = {
                        guard let fb = pendingHLSFallbackCandidate else { return false }
                        return abs(fb.sampleRate - rate) <= 100.0
                            && fb.isLossless == isLossless
                            && fb.timestamp > lockTimestamp.addingTimeInterval(0.15)
                            && now.timeIntervalSince(fb.timestamp) < 25.0
                    }()
                    let isSupersededSegment0Rendition: Bool = {
                        guard hasConfirmedHigherLosslessUpgradeOnCurrentTrack,
                              let tok = figToken else {
                            return false
                        }
                        let sawLowerWithSameToken = observedFigRenditionsForCurrentTrack.contains(where: {
                            $0.token == tok && ($0.sampleRate + 100.0 < curRate || (!$0.isLossless && currentIsLossless))
                        })
                        let sawCurrentWithSameToken = observedFigRenditionsForCurrentTrack.contains(where: {
                            $0.token == tok && abs($0.sampleRate - curRate) <= 100.0 && $0.isLossless == currentIsLossless
                        })
                        return sawLowerWithSameToken && !sawCurrentWithSameToken
                    }()
                    let sinceUserPlayResume = PlaybackStateStore.shared.withLock {
                        now.timeIntervalSince(PlaybackStateStore.shared.lastPlayResumeCommandTime)
                    }
                    let isSelfInducedTransportOrClockResumeEcho =
                        AudioEngineController.shared.isHoldingTransportForHardwareClockLock
                        || AudioEngineController.shared.isHardwareReconfigurationInFlight
                        || AudioEngineController.shared.secondsSinceLastTransportResumeOrClockRelock < 2.2
                        || sinceUserPlayResume < 2.2

                    if !hasFreshFallbackDecoderOrQueueCandidate && (isSupersededSegment0Rendition || isSelfInducedTransportOrClockResumeEcho) {
                        recordObservedFigRendition(reason: reason, sampleRate: rate, bitDepth: effectiveDepth, isLossless: isLossless)
                        hasConfirmedHigherLosslessUpgradeOnCurrentTrack = true
                        NSLog(
                            "[BitPerfectLogMonitor] 🛡 Ignored stale Segment-0 FigPlaybackReport (%@ %.1f kHz) while authoritatively locked on %.1f kHz",
                            figToken ?? "-",
                            rate / 1000.0,
                            curRate / 1000.0
                        )
                        return
                    }
                }

                if (wasUnauthoritative && elapsed < 15.0) || isConfirmedAudibleUpgrade || isConfirmedAudibleFallback {
                    let wasAuthoritativeBeforeFigSwitch = isAuthoritativelyLocked
                    recordObservedFigRendition(reason: reason, sampleRate: rate, bitDepth: effectiveDepth, isLossless: isLossless)
                    if isConfirmedAudibleUpgrade || (wasUnauthoritative && (!currentIsLossless || rate > curRate + 100.0)) {
                        hasConfirmedHigherLosslessUpgradeOnCurrentTrack = true
                    }
                    debounceWorkItem?.cancel()
                    debounceWorkItem = nil
                    pendingRate = nil
                    pendingBitDepth = nil
                    pendingIsAuthoritative = false
                    lossyFallbackWorkItem?.cancel()
                    lossyFallbackWorkItem = nil
                    isHoldingGaplessContinuationForVerification = false
                    isRearmedForSameTrackReplay = false
                    hiResFastStartShieldUntil = .distantPast
                    pendingNextTrackFormat = nil
                    pendingNextTrackLossyPrebuffer = nil
                    pendingHLSUpgradeCandidate = nil
                    pendingHLSFallbackCandidate = nil
                    lastAudibleQueueStartupSync = nil
                    let alreadyMatching = (abs(rate - curRate) <= 100.0 && effectiveDepth == curDepth && isLossless == currentIsLossless)
                    if !isLossless {
                        isAuthoritativelyLocked = false
                    } else if isAuthoritative || isConfirmedAudibleUpgrade || isConfirmedAudibleFallback || (wasUnauthoritative && abs(rate - curRate) <= 100.0) {
                        isAuthoritativelyLocked = true
                    }
                    currentIsLossless = isLossless
                    if alreadyMatching {
                        if isLossless && isAuthoritativelyLocked && initialAuthoritativeLosslessRateForCurrentTrack == nil {
                            initialAuthoritativeLosslessRateForCurrentTrack = rate
                        }
                        if activeHeldMidTrackHostSampleRateHz == nil {
                            if isLossless, let lockedKey = currentLockedTrackKey, !lockedKey.isEmpty {
                                cacheLockedTrackKeyFormat(lockedKey, catalogId: currentLockedCatalogId, sampleRate: rate, bitDepth: effectiveDepth)
                            } else if !isLossless {
                                evictCachedTrackFormat(lockedKey: currentLockedTrackKey, catalogId: currentLockedCatalogId)
                            }
                        }
                        if wasUnauthoritative && isAuthoritative {
                            let keyLabel = (currentLockedTrackKey?.isEmpty == false) ? " for '\(currentLockedTrackKey!)'" : ""
                            let desc = formatQualityString(rate: rate, bitDepth: effectiveDepth, isLossless: isLossless)
                            NSLog(
                                "[BitPerfectLogMonitor] ✅ Confirmed live original stream format%@: %.1f kHz, %d-бит (%@) [Source: %@]",
                                keyLabel,
                                rate / 1000.0,
                                effectiveDepth,
                                desc,
                                reason
                            )
                        }
                        return
                    }
                    let isMidTrackAuthoritativeFigFallback =
                        isConfirmedAudibleFallback
                        && wasAuthoritativeBeforeFigSwitch
                        && (elapsed > 6.0 || (sampleTimeSeconds ?? 0.0) >= 4.0)
                        && rate + 100.0 < curRate
                        && ((peakConfirmedLosslessRateForCurrentTrack ?? 0.0) > rate + 100.0
                            || (initialAuthoritativeLosslessRateForCurrentTrack ?? 0.0) > rate + 100.0
                            || hasConfirmedHigherLosslessUpgradeOnCurrentTrack)
                    let isMidTrackLosslessABRDowngradeAfterHiResConfirm =
                        isConfirmedAudibleFallback
                        && isLossless
                        && isAuthoritativelyLocked
                        && elapsed > 6.0
                        && curRate > 48_300.0
                        && ((initialAuthoritativeLosslessRateForCurrentTrack ?? 0.0) > rate + 100.0 || hasConfirmedHigherLosslessUpgradeOnCurrentTrack)
                    if isConfirmedAudibleUpgrade {
                        lockTimestamp = now
                        NSLog("[BitPerfectLogMonitor] ⬆️ [HLS ABR Upgrade] Confirmed active playback upgrade via FigPlaybackReport: %.1f kHz (%d-bit) -> %.1f kHz (%d-bit)", curRate / 1000.0, curDepth, rate / 1000.0, effectiveDepth)
                    } else if isConfirmedAudibleFallback {
                        lockTimestamp = now
                        let targetLabel = isLossless ? "\(effectiveDepth)-bit" : "AAC"
                        NSLog("[BitPerfectLogMonitor] ⬇️ [HLS ABR Fallback] Active playback reverted via FigPlaybackReport: %.1f kHz (%d-bit) -> %.1f kHz (%@)", curRate / 1000.0, curDepth, rate / 1000.0, targetLabel)
                    }
                    confirmSampleRate(
                        rate,
                        bitDepth: effectiveDepth,
                        isLossless: isLossless,
                        reason: reason,
                        allowHardwareSwitch: true,
                        isQualityUpgrade: isConfirmedAudibleUpgrade || isConfirmedAudibleFallback,
                        isAuthoritativeSelfHeal: wasUnauthoritative || isConfirmedAudibleFallback,
                        confirmedSampleTimeSeconds: sampleTimeSeconds,
                        preserveExistingHigherHiResCache: isMidTrackLosslessABRDowngradeAfterHiResConfirm,
                        isMidTrackABRFallback: isMidTrackAuthoritativeFigFallback
                    )
                } else if abs(rate - curRate) <= 100.0 && effectiveDepth == curDepth && isLossless == currentIsLossless {
                    recordObservedFigRendition(reason: reason, sampleRate: rate, bitDepth: effectiveDepth, isLossless: isLossless)
                }
                return
            }

            // 1a-sync. Active FigAudioQueue Startup Sync (`subaq_performStartupSync` / `faq->srcASBD->mSampleRate`):
            // Fires only when CoreMedia starts rendering an AudioQueue to hardware output (never during failed HLS probes or idle pre-buffering).
            if source == .audioQueueStartupSync {
                if isNearTrackEnd {
                    if isLossless,
                       (sampleTimeSeconds ?? 1.0) < 0.75,
                       abs(rate - curRate) > 100.0 {
                        let keepDepth = pendingNextTrackFormat.flatMap {
                            abs($0.sampleRate - rate) <= 100.0 ? $0.bitDepth : nil
                        } ?? validDepth
                        if !shouldPreservePrebufferedHiResAgainstFastStartSegment0(
                            incomingRate: rate,
                            incomingBitDepth: keepDepth,
                            incomingIsLossless: true,
                            now: now
                        ) {
                            pendingNextTrackLossyPrebuffer = nil
                            pendingNextTrackFormat = (sampleRate: rate, bitDepth: keepDepth, timestamp: now)
                        }
                    }
                    return
                }
                if let rp = rpSerial, let confirmedRP = lastConfirmedAudioQueueRPSerial, rp < confirmedRP {
                    // Ignore trailing timestamp read on a retired older AudioQueue (`RP/MT.69` queried ~200ms after `RP/MT.70` took over)
                    return
                }

                // 1a-sync-up: Active AudioQueue HLS ABR Upgrade (including post-fallback recovery `48k AAC -> 48k/88.2k Lossless`
                // and mid-track Segment 1 Hi-Res switch `44.1k/16 -> 96k/24` on `Minor Piece` where a newly constructed `FigAudioQueue`
                // naturally reports its own internal `mSampleTime ~ 0.0s` even when `elapsed > 3.0s`!).
                let resolvedUpgradeCandidate: (sampleRate: Double, bitDepth: Int, rpSerial: Int?, timestamp: Date, reason: String)? = {
                    if let cand = pendingHLSUpgradeCandidate {
                        return cand
                    }
                    if let sampleSec = sampleTimeSeconds,
                       sampleSec >= 4.0,
                       !isNearTrackEnd,
                       let nextFmt = pendingNextTrackFormat,
                       pendingNextTrackPrebufferMeta?.isHLSAdaptive == true,
                       let curFam = Self.baseClockFamilyHz(for: curRate),
                       let newFam = Self.baseClockFamilyHz(for: rate),
                       curFam == newFam,
                       rate > curRate + 100.0 {
                        return (
                            sampleRate: nextFmt.sampleRate,
                            bitDepth: nextFmt.bitDepth,
                            rpSerial: nil,
                            timestamp: nextFmt.timestamp,
                            reason: pendingNextTrackPrebufferMeta?.reason ?? reason
                        )
                    }
                    return nil
                }()
                if let cand = resolvedUpgradeCandidate,
                   (!currentIsLossless || rate > curRate + 100.0 || (abs(rate - curRate) <= 100.0 && cand.bitDepth > curDepth)),
                   abs(cand.sampleRate - rate) <= 100.0,
                   now.timeIntervalSince(cand.timestamp) < 25.0,
                   (rpSerial == nil || cand.rpSerial == nil || rpSerial! >= cand.rpSerial!) {
                    let candTimestamp = cand.timestamp
                    if let resolvedRP = rpSerial ?? cand.rpSerial {
                        lastConfirmedAudioQueueRPSerial = max(lastConfirmedAudioQueueRPSerial ?? resolvedRP, resolvedRP)
                    }
                    lossyFallbackWorkItem?.cancel()
                    lossyFallbackWorkItem = nil
                    isHoldingGaplessContinuationForVerification = false
                    isRearmedForSameTrackReplay = false
                    hiResFastStartShieldUntil = .distantPast
                    pendingNextTrackFormat = nil
                    pendingNextTrackLossyPrebuffer = nil
                    pendingHLSUpgradeCandidate = nil
                    pendingHLSFallbackCandidate = nil
                    lastAudibleQueueStartupSync = nil
                    hasConfirmedHigherLosslessUpgradeOnCurrentTrack = true
                    isAuthoritativelyLocked = true
                    currentIsLossless = true
                    lockTimestamp = now
                    NSLog("[BitPerfectLogMonitor] ⬆️ [HLS ABR Upgrade] Confirmed active AudioQueue upgrade: %.1f kHz (%d-bit) -> %.1f kHz (%d-bit)", curRate / 1000.0, curDepth, rate / 1000.0, cand.bitDepth)
                    confirmSampleRate(
                        rate,
                        bitDepth: cand.bitDepth,
                        isLossless: true,
                        reason: "\(reason) [ConfirmedCandidate: \(cand.reason)]",
                        allowHardwareSwitch: true,
                        isQualityUpgrade: true,
                        confirmedSampleTimeSeconds: sampleTimeSeconds,
                        upgradeCandidateTimestamp: candTimestamp
                    )
                    return
                }

                if elapsed > 3.0, let st = sampleTimeSeconds, st < 0.75 {
                    // When a mid-track HLS ABR downward switch constructs a new `FigAudioQueue` with an exact `RP/...` serial match
                    // to a fresh `subaq_buildCAAudioQueue` / `ACCPEDecoderWrapper` fallback candidate on the SAME `FigPlaybackItem`
                    // (`!isNearTrackEnd`, e.g. `WINNER 96.0 kHz -> 48.0 kHz / 24-bit` where the newly constructed queue reports `mSampleTime ~ 0.0s`),
                    // allow `1a-sync-down` below to evaluate it instead of misclassifying it as an incoming next track!
                    let hasExactMidTrackFallbackRPSerial: Bool = {
                        guard let fb = pendingHLSFallbackCandidate,
                              let rp = rpSerial,
                              let fbRP = fb.rpSerial,
                              rp == fbRP,
                              abs(fb.sampleRate - rate) <= 100.0,
                              fb.timestamp > lockTimestamp.addingTimeInterval(0.35),
                              now.timeIntervalSince(fb.timestamp) < 12.0 else {
                            return false
                        }
                        if let metaReason = pendingNextTrackPrebufferMeta?.reason,
                           let prebufItem = Self.extractFigPlaybackItemCode(from: metaReason) {
                            let observedCodes = observedFigRenditionsForCurrentTrack.compactMap {
                                $0.token.flatMap(Self.extractFigPlaybackItemCode)
                            }
                            if !observedCodes.isEmpty && !observedCodes.contains(prebufItem) {
                                return false
                            }
                        }
                        return true
                    }()
                    if !hasExactMidTrackFallbackRPSerial {
                        if isLossless && abs(rate - curRate) > 100.0 {
                            if rate > curRate + 100.0 && elapsed < 30.0 && withinOpeningLosslessABRWindow {
                                lastAudibleQueueStartupSync = (sampleRate: rate, timestamp: now)
                            }
                            if (pendingNextTrackFormat == nil || abs((pendingNextTrackFormat?.sampleRate ?? 0.0) - rate) > 100.0),
                               !shouldPreservePrebufferedHiResAgainstFastStartSegment0(
                                   incomingRate: rate,
                                   incomingBitDepth: validDepth,
                                   incomingIsLossless: true,
                                   now: now
                               ) {
                                pendingNextTrackLossyPrebuffer = nil
                                pendingNextTrackFormat = (sampleRate: rate, bitDepth: validDepth, timestamp: now)
                            }
                        }
                        // `mSampleTime ~ 0.0s` after `elapsed > 3.0s` without an upward HLS candidate or exact same-item `RP` fallback queue
                        // is a brand-new next track starting at `0:00` right before `playerInfo`, NEVER a mid-track downward switch!
                        return
                    }
                }

                // 1a-sync-down: Active AudioQueue Mid-Track HLS ABR Fallback (`88.2/96.0k Lossless -> 48k AAC/Lossless` or `48k Lossless -> 48k AAC`)
                if let fb = pendingHLSFallbackCandidate,
                   (sampleTimeSeconds == nil
                    || sampleTimeSeconds! >= 0.75
                    || elapsed <= 3.0
                    || (rpSerial != nil && fb.rpSerial != nil && rpSerial! == fb.rpSerial!)),
                   abs(fb.sampleRate - rate) <= 100.0,
                   fb.timestamp > lockTimestamp.addingTimeInterval(0.35),
                   now.timeIntervalSince(fb.timestamp) < 25.0,
                   (rpSerial == nil || fb.rpSerial == nil || rpSerial! >= fb.rpSerial!),
                   (rate + 100.0 < curRate || (currentIsLossless && !fb.isLossless) || (fb.isLossless && currentIsLossless && abs(rate - curRate) <= 100.0 && fb.bitDepth < curDepth)) {
                    if fb.isLossless,
                       stageDeferredHiResFastStartFallback(
                           toRate: rate,
                           bitDepth: fb.bitDepth,
                           rpSerial: rpSerial ?? fb.rpSerial,
                           sampleTimeSeconds: sampleTimeSeconds,
                           reason: "\(reason) [DeferredFallback: \(fb.reason)]"
                       ) {
                        return
                    }
                    let isMidTrackAuthoritativeQueueFallback =
                        isAuthoritativelyLocked
                        && (elapsed > 6.0 || (sampleTimeSeconds ?? 0.0) >= 4.0)
                        && rate + 100.0 < curRate
                        && ((peakConfirmedLosslessRateForCurrentTrack ?? 0.0) > rate + 100.0
                            || (initialAuthoritativeLosslessRateForCurrentTrack ?? 0.0) > rate + 100.0
                            || hasConfirmedHigherLosslessUpgradeOnCurrentTrack)
                    let wasAlreadyAuthoritativeHiRes =
                        fb.isLossless
                        && isAuthoritativelyLocked
                        && elapsed > 6.0
                        && curRate > 48_300.0
                        && ((initialAuthoritativeLosslessRateForCurrentTrack ?? 0.0) > rate + 100.0 || hasConfirmedHigherLosslessUpgradeOnCurrentTrack)
                    if let resolvedRP = rpSerial ?? fb.rpSerial {
                        lastConfirmedAudioQueueRPSerial = max(lastConfirmedAudioQueueRPSerial ?? resolvedRP, resolvedRP)
                    }
                    debounceWorkItem?.cancel()
                    debounceWorkItem = nil
                    pendingRate = nil
                    pendingBitDepth = nil
                    pendingIsAuthoritative = false
                    lossyFallbackWorkItem?.cancel()
                    lossyFallbackWorkItem = nil
                    isHoldingGaplessContinuationForVerification = false
                    isRearmedForSameTrackReplay = false
                    hiResFastStartShieldUntil = .distantPast
                    pendingNextTrackFormat = nil
                    pendingNextTrackLossyPrebuffer = nil
                    pendingHLSUpgradeCandidate = nil
                    pendingHLSFallbackCandidate = nil
                    lastAudibleQueueStartupSync = nil
                    let targetDepth = fb.isLossless ? fb.bitDepth : 16
                    isAuthoritativelyLocked = fb.isLossless
                    currentIsLossless = fb.isLossless
                    currentIsSpatialAtmos = !fb.isLossless && fb.isSpatialAtmos
                    sawHLSAdaptiveStreamForCurrentTrack = true
                    lockTimestamp = now
                    let targetLabel = fb.isLossless ? "\(targetDepth)-bit" : "AAC"
                    NSLog("[BitPerfectLogMonitor] ⬇️ [HLS ABR Fallback] Confirmed active AudioQueue fallback: %.1f kHz (%d-bit) -> %.1f kHz (%@)", curRate / 1000.0, curDepth, rate / 1000.0, targetLabel)
                    confirmSampleRate(
                        rate,
                        bitDepth: targetDepth,
                        isLossless: fb.isLossless,
                        reason: "\(reason) [ConfirmedFallback: \(fb.reason)]",
                        allowHardwareSwitch: true,
                        isQualityUpgrade: true,
                        isAuthoritativeSelfHeal: true,
                        confirmedSampleTimeSeconds: sampleTimeSeconds,
                        preserveExistingHigherHiResCache: wasAlreadyAuthoritativeHiRes,
                        isMidTrackABRFallback: isMidTrackAuthoritativeQueueFallback
                    )
                    return
                }

                if abs(rate - curRate) <= 100.0 {
                    let prevConfirmedRP = lastConfirmedAudioQueueRPSerial
                    if let rp = rpSerial {
                        lastConfirmedAudioQueueRPSerial = max(prevConfirmedRP ?? rp, rp)
                    }
                    let syncedQueueBuiltAt: Date? = {
                        if let rp = rpSerial, let ts = audioQueueBuildTimestampsByRPSerial[rp] {
                            return ts
                        }
                        if let built = lastBuiltAudioQueueInfo,
                           abs(built.sampleRate - rate) <= 100.0,
                           now.timeIntervalSince(built.timestamp) < 8.0 {
                            return built.timestamp
                        }
                        return nil
                    }()
                    if isLossless && currentIsLossless {
                        hiResFastStartShieldUntil = .distantPast
                    }
                    let tapSyncRateHz = activeHeldMidTrackHostSampleRateHz ?? Int(rate.rounded())
                    if isLossless && currentIsLossless && (!isAuthoritativelyLocked || isRearmedForSameTrackReplay) {
                        debounceWorkItem?.cancel()
                        debounceWorkItem = nil
                        pendingRate = nil
                        pendingBitDepth = nil
                        pendingIsAuthoritative = false
                        pendingHLSFallbackCandidate = nil
                        isRearmedForSameTrackReplay = false
                        isAuthoritativelyLocked = true
                        if activeHeldMidTrackHostSampleRateHz == nil {
                            AudioProcessTapService.shared.notifyLiveTrackDecoderConfirmed(sampleRateHz: tapSyncRateHz)
                        }
                        AudioProcessTapService.shared.notifySameTrackAudioQueueStartupSynced(
                            sampleRateHz: tapSyncRateHz,
                            rpSerial: rpSerial,
                            queueBuiltAt: syncedQueueBuiltAt,
                            allowInTesting: allowSameTrackQueueRebuildRelatchInTesting
                        )
                    } else if isLossless && currentIsLossless {
                        let isNewerOrUntrackedRP = (rpSerial == nil) || (prevConfirmedRP == nil) || (rpSerial! > prevConfirmedRP!)
                        if isNewerOrUntrackedRP {
                            AudioProcessTapService.shared.notifySameTrackAudioQueueStartupSynced(
                                sampleRateHz: tapSyncRateHz,
                                rpSerial: rpSerial,
                                queueBuiltAt: syncedQueueBuiltAt,
                                allowInTesting: allowSameTrackQueueRebuildRelatchInTesting
                            )
                        }
                    }
                    if currentIsLossless, let cand = pendingHLSUpgradeCandidate, abs(cand.sampleRate - curRate) > 100.0 {
                        if let pendingNext = pendingNextTrackFormat,
                           abs(pendingNext.sampleRate - cand.sampleRate) <= 100.0,
                           abs(pendingNext.timestamp.timeIntervalSince(cand.timestamp)) < 1.0 {
                            pendingNextTrackFormat = nil
                        }
                        pendingHLSUpgradeCandidate = nil
                    }
                    return
                }
                if isLossless && elapsed < 30.0 && !(elapsed < 3.0 && (sampleTimeSeconds ?? 0.0) > elapsed + 5.0) {
                    lastAudibleQueueStartupSync = (sampleRate: rate, timestamp: now)
                }
                return
            }

            if source == .audioQueueBuild && isLossless && !isNearTrackEnd {
                let isHLSQueueBuild = sawHLSAdaptiveStreamForCurrentTrack || reason.lowercased().contains("qlac")
                if isHLSQueueBuild {
                    sawHLSAdaptiveStreamForCurrentTrack = true
                }
                if isStrictlyHigherLosslessQuality && (isHLSQueueBuild || !currentIsLossless) && (elapsed < 30.0 || !currentIsLossless || isRecoveringPriorConfirmedLosslessOnCurrentTrack) && withinOpeningLosslessABRWindow {
                    if pendingHLSUpgradeCandidate == nil || abs((pendingHLSUpgradeCandidate?.sampleRate ?? 0.0) - rate) > 100.0 {
                        pendingHLSUpgradeCandidate = (sampleRate: rate, bitDepth: validDepth, rpSerial: rpSerial, timestamp: now, reason: reason)
                    }
                } else if currentIsLossless && rate + 100.0 < curRate && isHLSQueueBuild && elapsed > 0.35 {
                    pendingHLSFallbackCandidate = (
                        sampleRate: rate,
                        bitDepth: validDepth,
                        isLossless: true,
                        isSpatialAtmos: false,
                        rpSerial: rpSerial,
                        timestamp: now,
                        reason: reason
                    )
                } else if currentIsLossless && isAuthoritativelyLocked && !isRearmedForSameTrackReplay && abs(rate - curRate) <= 100.0 && elapsed < 5.0 {
                    let builtAt = rpSerial.flatMap { audioQueueBuildTimestampsByRPSerial[$0] } ?? now
                    AudioProcessTapService.shared.notifySameTrackStartupQueueRebuilding(
                        sampleRateHz: Int(curRate.rounded()),
                        rpSerial: rpSerial,
                        queueBuiltAt: builtAt,
                        allowInTesting: allowSameTrackQueueRebuildRelatchInTesting
                    )
                }
                return
            }

            if isAuthoritative {
                // If FigStreamPlayer previously probed a higher-rate HLS candidate (e.g. `96 kHz` on `Judgement`) without
                // audible AudioQueue/FigPlaybackReport confirmation and now re-emits the active `curRate` (`44.1 kHz, 16-bit`),
                // discard the aborted probe so it neither switches hardware nor lingers as a false next-track prebuffer!
                if isAuthoritativelyLocked &&
                   !isRearmedForSameTrackReplay &&
                   abs(rate - curRate) <= 100.0 &&
                   validDepth == curDepth &&
                   isLossless == currentIsLossless {
                    if let cand = pendingHLSUpgradeCandidate, abs(cand.sampleRate - curRate) > 100.0 {
                        if let pendingNext = pendingNextTrackFormat,
                           abs(pendingNext.sampleRate - cand.sampleRate) <= 100.0,
                           abs(pendingNext.timestamp.timeIntervalSince(cand.timestamp)) < 1.0 {
                            pendingNextTrackFormat = nil
                        }
                        pendingHLSUpgradeCandidate = nil
                        NSLog("[BitPerfectLogMonitor] 🛡 Discarded unconfirmed %.1f kHz HLS probe after active stream resumed %.1f kHz (%d-bit)", cand.sampleRate / 1000.0, curRate / 1000.0, curDepth)
                        return
                    }
                    // Within the first 5.0s of locking the current track, duplicate ALACDecoder / qlac
                    // lines belong to the active track itself; if `Music.app` instantiates a BRAND-NEW C++ decoder pointer
                    // (e.g. `coldrain — Vengeance` disposing `RP/LA.158 (0x8e11bb3e0)` and starting `RP/LA.159 (0x8e1864ba0)` 100 ms after tap relatch!),
                    // trigger a same-track startup queue rebuild relatch so `HALS_MultiTap` never stays desynced!
                    if elapsed < 5.0 {
                        if let ptr = decoderInstancePointer {
                            let prevPtr = lastActiveDecoderInstancePointer
                            lastActiveDecoderInstancePointer = ptr
                            if let prevPtr, prevPtr != ptr {
                                let builtAt = rpSerial.flatMap { audioQueueBuildTimestampsByRPSerial[$0] } ?? now
                                AudioProcessTapService.shared.notifySameTrackStartupQueueRebuilding(
                                    sampleRateHz: Int(curRate.rounded()),
                                    rpSerial: rpSerial,
                                    queueBuiltAt: builtAt,
                                    allowInTesting: allowSameTrackQueueRebuildRelatchInTesting
                                )
                            }
                        }
                        return
                    }
                }
                let isReplayStartupLosslessFallback = isRearmedForSameTrackReplay
                    && elapsed < 12.0
                    && isLossless
                    && (rate + 100.0 < curRate || (abs(rate - curRate) <= 100.0 && validDepth < curDepth))
                let isReplaySameFormatConfirmation = isRearmedForSameTrackReplay
                    && elapsed < 12.0
                    && isLossless
                    && currentIsLossless
                    && abs(rate - curRate) <= 100.0
                    && validDepth >= curDepth
                let wasUnauthoritative = !isAuthoritativelyLocked || isReplayStartupLosslessFallback || isReplaySameFormatConfirmation
                let isSameRateUpgrade = abs(rate - curRate) <= 100.0 && (
                    validDepth > curDepth || (isLossless && !currentIsLossless)
                )
                if (wasUnauthoritative && elapsed < 12.0) ||
                   (isSameRateUpgrade && elapsed < 3.5) {
                    if isLossless && rate + 100.0 < curRate,
                       stageDeferredHiResFastStartFallback(
                           toRate: rate,
                           bitDepth: validDepth,
                           rpSerial: rpSerial,
                           sampleTimeSeconds: sampleTimeSeconds,
                           reason: reason
                       ) {
                        return
                    }
                    if let rp = rpSerial {
                        lastConfirmedAudioQueueRPSerial = max(lastConfirmedAudioQueueRPSerial ?? rp, rp)
                    }
                    if let ptr = decoderInstancePointer {
                        lastActiveDecoderInstancePointer = ptr
                    }
                    debounceWorkItem?.cancel()
                    debounceWorkItem = nil
                    pendingRate = nil
                    pendingBitDepth = nil
                    pendingIsAuthoritative = false
                    lossyFallbackWorkItem?.cancel()
                    lossyFallbackWorkItem = nil
                    isHoldingGaplessContinuationForVerification = false
                    isRearmedForSameTrackReplay = false
                    let alreadyMatching = (abs(rate - curRate) <= 100.0 && validDepth == curDepth && isLossless == currentIsLossless)
                    if !alreadyMatching || (rate <= 48_300.0 && !(rate >= 47_900.0 && validDepth >= 24)) {
                        // Preserve `hiResFastStartShieldUntil` when `ACCPEDecoderWrapper` confirms `88.2 / 96 / 192 kHz` (or `48.0 kHz / 24-bit`)
                        // Segment 1 ahead of `FigPlaybackReport` reporting Segment 0 (`48.0` or `44.1 kHz / 16-bit`)!
                        hiResFastStartShieldUntil = .distantPast
                    }
                    pendingNextTrackFormat = nil
                    pendingNextTrackLossyPrebuffer = nil
                    pendingHLSUpgradeCandidate = nil
                    pendingHLSFallbackCandidate = nil
                    lastAudibleQueueStartupSync = nil
                    if isLossless && (!currentIsLossless || rate > curRate + 100.0 || !observedFigRenditionsForCurrentTrack.isEmpty) {
                        hasConfirmedHigherLosslessUpgradeOnCurrentTrack = true
                    }
                    isAuthoritativelyLocked = true
                    currentIsLossless = isLossless
                    if alreadyMatching {
                        if isLossless && isAuthoritativelyLocked && initialAuthoritativeLosslessRateForCurrentTrack == nil {
                            initialAuthoritativeLosslessRateForCurrentTrack = rate
                        }
                        if isLossless, activeHeldMidTrackHostSampleRateHz == nil, let lockedKey = currentLockedTrackKey, !lockedKey.isEmpty {
                            cacheLockedTrackKeyFormat(lockedKey, catalogId: currentLockedCatalogId, sampleRate: rate, bitDepth: validDepth)
                        }
                        if wasUnauthoritative {
                            let keyLabel = (currentLockedTrackKey?.isEmpty == false) ? " for '\(currentLockedTrackKey!)'" : ""
                            let desc = formatQualityString(rate: rate, bitDepth: validDepth, isLossless: isLossless)
                            NSLog(
                                "[BitPerfectLogMonitor] ✅ Confirmed live original stream format%@: %.1f kHz, %d-бит (%@) [Source: %@]",
                                keyLabel,
                                rate / 1000.0,
                                validDepth,
                                desc,
                                reason
                            )
                            if activeHeldMidTrackHostSampleRateHz == nil {
                                AudioProcessTapService.shared.notifyLiveTrackDecoderConfirmed(sampleRateHz: Int(rate.rounded()))
                            }
                        }
                        return
                    }
                    lockTimestamp = now
                    confirmSampleRate(
                        rate,
                        bitDepth: validDepth,
                        isLossless: isLossless,
                        reason: reason,
                        allowHardwareSwitch: true,
                        isQualityUpgrade: isStrictlyHigherLosslessQuality,
                        isAuthoritativeSelfHeal: wasUnauthoritative,
                        confirmedSampleTimeSeconds: sampleTimeSeconds
                    )
                    return
                }

                // 1b-i. Decoder log arriving right AFTER `subaq_performStartupSync` (`faq->srcASBD->mSampleRate`) already
                // confirmed active audible AudioQueue startup at `rate`:
                if isStrictlyHigherLosslessQuality && elapsed < 30.0 && !isNearTrackEnd,
                   let recentSync = lastAudibleQueueStartupSync,
                   abs(recentSync.sampleRate - rate) <= 100.0,
                   now.timeIntervalSince(recentSync.timestamp) < 2.5 {
                    if let rp = rpSerial {
                        lastConfirmedAudioQueueRPSerial = max(lastConfirmedAudioQueueRPSerial ?? rp, rp)
                    }
                    lossyFallbackWorkItem?.cancel()
                    lossyFallbackWorkItem = nil
                    isRearmedForSameTrackReplay = false
                    pendingNextTrackFormat = nil
                    pendingHLSUpgradeCandidate = nil
                    pendingHLSFallbackCandidate = nil
                    lastAudibleQueueStartupSync = nil
                    hasConfirmedHigherLosslessUpgradeOnCurrentTrack = true
                    isAuthoritativelyLocked = true
                    currentIsLossless = true
                    lockTimestamp = now
                    NSLog("[BitPerfectLogMonitor] ⬆️ [HLS ABR Upgrade] Upgrading active track format (pre-synced AudioQueue): %.1f kHz (%d-bit) -> %.1f kHz (%d-bit)", curRate / 1000.0, curDepth, rate / 1000.0, validDepth)
                    confirmSampleRate(
                        rate,
                        bitDepth: validDepth,
                        isLossless: true,
                        reason: reason,
                        allowHardwareSwitch: true,
                        isQualityUpgrade: true,
                        confirmedSampleTimeSeconds: sampleTimeSeconds
                    )
                    return
                }

                // 1b-ii. Direct Multi-step HLS Adaptive Bitrate (ABR) Upward Upgrade (`AAC -> Lossless` or same-family 24-bit `48->96/192` / `44.1->88.2/176.4`):
                let maxDecoderABRUpgradeWindowSec: TimeInterval = currentIsLossless ? 3.6 : 12.0
                let canDirectUpgradeWithoutQueueSync = !currentIsLossless || isAuthoritative
                if isDirectDecoderUpgrade && canDirectUpgradeWithoutQueueSync && sawHLSAdaptiveStreamForCurrentTrack && elapsed < maxDecoderABRUpgradeWindowSec && !isNearTrackEnd {
                    if let rp = rpSerial {
                        lastConfirmedAudioQueueRPSerial = max(lastConfirmedAudioQueueRPSerial ?? rp, rp)
                    }
                    if let ptr = decoderInstancePointer {
                        lastActiveDecoderInstancePointer = ptr
                    }
                    debounceWorkItem?.cancel()
                    debounceWorkItem = nil
                    pendingRate = nil
                    pendingBitDepth = nil
                    pendingIsAuthoritative = false
                    lossyFallbackWorkItem?.cancel()
                    lossyFallbackWorkItem = nil
                    isRearmedForSameTrackReplay = false
                    pendingNextTrackFormat = nil
                    pendingNextTrackLossyPrebuffer = nil
                    pendingHLSUpgradeCandidate = nil
                    pendingHLSFallbackCandidate = nil
                    lastAudibleQueueStartupSync = nil
                    hasConfirmedHigherLosslessUpgradeOnCurrentTrack = true
                    isAuthoritativelyLocked = true
                    currentIsLossless = true
                    lockTimestamp = now
                    NSLog("[BitPerfectLogMonitor] ⬆️ [HLS ABR Upgrade] Upgrading active track format: %.1f kHz (%d-bit) -> %.1f kHz (%d-bit)", curRate / 1000.0, curDepth, rate / 1000.0, validDepth)
                    confirmSampleRate(
                        rate,
                        bitDepth: validDepth,
                        isLossless: true,
                        reason: reason,
                        allowHardwareSwitch: true,
                        isQualityUpgrade: true,
                        confirmedSampleTimeSeconds: sampleTimeSeconds
                    )
                    return
                }

                // 1b-iii. Unconfirmed HLS Hi-Res Probe or Mid-Track Lossless Fallback Candidate:
                // Hold awaiting audible confirmation (`FigPlaybackReport` or `subaq_performStartupSync`), while still isolating
                // genuine end-of-track next-track prebuffers in `pendingNextTrackFormat`.
                let isHLSAdaptiveNow = sawHLSAdaptiveStreamForCurrentTrack || reason.lowercased().contains("qlac")
                if isHLSAdaptiveNow && !isNearTrackEnd {
                    sawHLSAdaptiveStreamForCurrentTrack = true
                }
                let isStagedHLSCandidate: Bool
                if isStrictlyHigherLosslessQuality && (elapsed < 30.0 || !currentIsLossless || isRecoveringPriorConfirmedLosslessOnCurrentTrack) && withinOpeningLosslessABRWindow && !isNearTrackEnd {
                    pendingHLSUpgradeCandidate = (sampleRate: rate, bitDepth: validDepth, rpSerial: rpSerial, timestamp: now, reason: reason)
                    isStagedHLSCandidate = true
                } else {
                    if isLossless && currentIsLossless && (rate + 100.0 < curRate || (abs(rate - curRate) <= 100.0 && validDepth < curDepth)) && isHLSAdaptiveNow && !isNearTrackEnd {
                        let keepRP: Int? = rpSerial ?? pendingHLSFallbackCandidate.flatMap { fb in
                            (abs(fb.sampleRate - rate) <= 100.0 && now.timeIntervalSince(fb.timestamp) < 2.0) ? fb.rpSerial : nil
                        }
                        pendingHLSFallbackCandidate = (
                            sampleRate: rate,
                            bitDepth: validDepth,
                            isLossless: true,
                            isSpatialAtmos: false,
                            rpSerial: keepRP,
                            timestamp: now,
                            reason: reason
                        )
                    }
                    isStagedHLSCandidate = false
                }

                // 1c. Gapless Pre-buffering Isolation: store pre-buffered next track format in RAM during genuine pre-buffering
                // (never on pause, never within 4.5s of a seek, and never write speculative prebuffer logs into persistent disk cache
                // before the incoming track actually starts playing!).
                if isLossless {
                    let (isPaused, sinceSeek) = PlaybackStateStore.shared.withLock { () -> (Bool, TimeInterval) in
                        let seekAge = Date().timeIntervalSince(PlaybackStateStore.shared.lastSeekCommandTime)
                        return (PlaybackStateStore.shared.isUserPaused, seekAge)
                    }
                    // Seeking within the current track only re-initializes the current track's own `(curRate, curDepth)` decoder (~0.5–1.5s);
                    // when the user scrubs near the end of the outgoing song (`isNearTrackEnd`, e.g. `Judgement 44.1/16` sought to `211.9s / 222s`),
                    // `Music.app` pre-buffers the cross-format incoming track (`WINNER 96.0/24`) within `~140 ms` (`0.0s` settle required!).
                    let isCrossFormatNextTrackPrebuffer = !isStagedHLSCandidate && (abs(rate - curRate) > 100.0 || validDepth != curDepth)
                    let minSeekSettleSec: TimeInterval = isCrossFormatNextTrackPrebuffer
                        ? (isNearTrackEnd ? 0.0 : 0.6)
                        : (isNearTrackEnd ? 1.2 : 4.5)
                    let isSameAsCurrentLockedFormat = (abs(rate - curRate) <= 100.0 && validDepth == curDepth)
                    let isSelfInducedHardwareReconfigSameFormatLog = isSameAsCurrentLockedFormat && (
                        AudioEngineController.shared.isHardwareReconfigurationInFlight
                        || AudioEngineController.shared.isHoldingTransportForHardwareClockLock
                        || AudioEngineController.shared.secondsSinceLastHardwareReconfigurationCompleted < 1.2
                    )
                    guard !isPaused, !isSelfInducedHardwareReconfigSameFormatLog, sinceSeek >= minSeekSettleSec else {
                        return
                    }
                    // Protect already-buffered next-track telemetry against outgoing track EOF decoder teardown logs:
                    // when an outgoing track (e.g. `96.0 kHz, 24-bit`) finishes, `ACCPEDecoderWrapper` logs its own `(curRate, curDepth)`
                    // on teardown ~0.5–3s before `playerInfo`. Never let that same-as-current teardown clobber an already-buffered
                    // cross-rate lossless prebuffer (`44.1 kHz, 16-bit`) or an already-buffered lossy AAC next-track prebuffer!
                    if abs(rate - curRate) <= 100.0 && validDepth == curDepth && pendingHLSUpgradeCandidate == nil {
                        if let existing = pendingNextTrackFormat,
                           (abs(existing.sampleRate - curRate) > 100.0 || existing.bitDepth != curDepth),
                           now.timeIntervalSince(existing.timestamp) < 180.0 {
                            return
                        }
                        if let lossyNext = pendingNextTrackLossyPrebuffer,
                           now.timeIntervalSince(lossyNext.timestamp) < 180.0 {
                            return
                        }
                    }
                    if shouldPreservePrebufferedHiResAgainstFastStartSegment0(
                        incomingRate: rate,
                        incomingBitDepth: validDepth,
                        incomingIsLossless: true,
                        now: now
                    ) {
                        return
                    }
                    let isDuplicateBurst = pendingNextTrackFormat.map {
                        abs($0.sampleRate - rate) < 1.0 && $0.bitDepth == validDepth && now.timeIntervalSince($0.timestamp) < 2.0
                    } ?? false
                    pendingNextTrackLossyPrebuffer = nil
                    pendingNextTrackFormat = (sampleRate: rate, bitDepth: validDepth, timestamp: now)
                    pendingNextTrackPrebufferMeta = (
                        reason: reason,
                        isHLSAdaptive: sawHLSAdaptiveStreamForCurrentTrack || reason.lowercased().contains("qlac")
                    )
                    if !isStagedHLSCandidate && abs(rate - curRate) > 100.0 {
                        notifyMidTrackCrossRatePrebufferIfNeeded(nextRate: rate, currentRate: curRate)
                    }
                    if !isDuplicateBurst {
                        if isStagedHLSCandidate {
                            NSLog("[BitPerfectLogMonitor] ⏳ Staged HLS upgrade candidate %.1f kHz (%d-bit) while locked on %.1f kHz (awaiting audible FigReport/AudioQueue confirmation)", rate / 1000.0, validDepth, curRate / 1000.0)
                        } else {
                            NSLog("[BitPerfectLogMonitor] 🛡 [Strict Format Lock] Buffered next-track format (%.1f kHz, %d-bit) while locked on %.1f kHz", rate / 1000.0, validDepth, curRate / 1000.0)
                            armCrossGridGaplessPrebufferBoundaryMuteIfNeeded(nextRate: rate, currentRate: curRate)
                        }
                    }
                }
            }
            return
        }

        if source == .audioQueueStartupSync && isLossless {
            if let rp = rpSerial {
                lastConfirmedAudioQueueRPSerial = max(lastConfirmedAudioQueueRPSerial ?? rp, rp)
            }
            lastAudibleQueueStartupSync = (sampleRate: rate, timestamp: now)
        }

        // 2a. Cold HLS ABR Intermediate Step Coalescing (`AAC -> 44.1/48 kHz Lossless -> Hi-Res Lossless`):
        // When a track opened with a cold lossy AAC probe, Music.app often steps through an intermediate <=48 kHz lossless
        // rung ~0.6–0.9s before opening the real Hi-Res (>48 kHz) decoder. Hold <=48 kHz briefly so Hi-Res locks in a single
        // hitless switch without re-clocking the DAC twice!
        if sawColdLossyStartForCurrentTrack && isLossless && rate <= 48000.0 && coldHLSSettleInterval > 0 {
            if pendingRate == rate && pendingBitDepth == validDepth, debounceWorkItem != nil {
                pendingIsAuthoritative = pendingIsAuthoritative || isAuthoritative
                return
            }
            pendingRate = rate
            pendingBitDepth = validDepth
            pendingIsAuthoritative = isAuthoritative
            debounceWorkItem?.cancel()
            let settleDelay = coldHLSSettleInterval
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                guard !self.isFormatLockedForCurrentTrack else { return }
                let auth = self.pendingIsAuthoritative
                self.lossyFallbackWorkItem?.cancel()
                self.lossyFallbackWorkItem = nil
                self.isFormatLockedForCurrentTrack = true
                self.isAuthoritativelyLocked = auth
                self.lockTimestamp = Date()
                self.pendingNextTrackFormat = nil
                self.pendingHLSUpgradeCandidate = nil
                self.pendingHLSFallbackCandidate = nil
                self.lastAudibleQueueStartupSync = nil
                self.confirmSampleRate(rate, bitDepth: validDepth, isLossless: true, reason: reason)
            }
            debounceWorkItem = item
            queue.asyncAfter(deadline: .now() + settleDelay, execute: item)
            return
        }

        // 2b. Authoritative ALAC / Fig report: lock track format immediately and apply!
        if isAuthoritative {
            if source == .figPlaybackReport {
                recordObservedFigRendition(reason: reason, sampleRate: rate, bitDepth: validDepth, isLossless: isLossless)
            }
            if let rp = rpSerial {
                lastConfirmedAudioQueueRPSerial = max(lastConfirmedAudioQueueRPSerial ?? rp, rp)
            }
            if let ptr = decoderInstancePointer {
                lastActiveDecoderInstancePointer = ptr
            }
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            lossyFallbackWorkItem?.cancel()
            lossyFallbackWorkItem = nil
            pendingRate = nil
            pendingBitDepth = nil
            pendingIsAuthoritative = false
            isFormatLockedForCurrentTrack = true
            isAuthoritativelyLocked = true
            lockTimestamp = Date()
            pendingNextTrackFormat = nil
            pendingHLSUpgradeCandidate = nil
            pendingHLSFallbackCandidate = nil
            lastAudibleQueueStartupSync = nil
            confirmSampleRate(rate, bitDepth: validDepth, isLossless: isLossless, reason: reason)
            return
        }

        // 2c. Active Audible AudioQueue Startup Sync (`subaq_performStartupSync` with `mHostTime > 0`):
        // CoreMedia is already rendering audible lossless PCM at `rate` — lock immediately (`0 ms` debounce!)
        // while keeping `isAuthoritativelyLocked = false` so a trailing `ALACDecoder` / `FigPlaybackReport` still refines bit depth.
        if source == .audioQueueStartupSync && isLossless && !sawColdLossyStartForCurrentTrack {
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            lossyFallbackWorkItem?.cancel()
            lossyFallbackWorkItem = nil
            pendingRate = nil
            pendingBitDepth = nil
            pendingIsAuthoritative = false
            isFormatLockedForCurrentTrack = true
            isAuthoritativelyLocked = false
            lockTimestamp = Date()
            pendingNextTrackFormat = nil
            confirmSampleRate(rate, bitDepth: validDepth, isLossless: true, reason: reason)
            return
        }

        // 3. Preliminary / fallback logs: debounce (longer for transient cold-start AAC when lossless is expected)
        if source == .figPlaybackReport {
            recordObservedFigRendition(reason: reason, sampleRate: rate, bitDepth: validDepth, isLossless: isLossless)
        }
        if pendingRate == rate && pendingBitDepth == validDepth, debounceWorkItem != nil {
            return
        }

        pendingRate = rate
        pendingBitDepth = validDepth
        pendingIsAuthoritative = false

        let debounceDelay: TimeInterval
        if !isLossless && wasLastAuthoritativeStreamLossless {
            debounceDelay = max(0.05, coldLossyDebounceInterval)
        } else if source == .audioQueueBuild && isLossless && !sawColdLossyStartForCurrentTrack {
            debounceDelay = min(0.12, max(0.05, coldLossyDebounceInterval))
        } else {
            debounceDelay = min(0.6, max(0.05, coldLossyDebounceInterval))
        }

        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard !self.isFormatLockedForCurrentTrack else { return }
            self.lossyFallbackWorkItem?.cancel()
            self.lossyFallbackWorkItem = nil
            self.isFormatLockedForCurrentTrack = true
            self.isAuthoritativelyLocked = false
            self.lockTimestamp = Date()
            self.confirmSampleRate(rate, bitDepth: validDepth, isLossless: isLossless, reason: reason)
        }
        debounceWorkItem = item
        queue.asyncAfter(deadline: .now() + debounceDelay, execute: item)
    }

    internal static func extractFigRenditionToken(from text: String) -> String? {
        guard let pipeRange = text.range(of: "|I/") else { return nil }
        guard let openIdx = text[..<pipeRange.lowerBound].lastIndex(of: "<"),
              let closeIdx = text[pipeRange.upperBound...].firstIndex(of: ">") else {
            return nil
        }
        let token = String(text[openIdx...closeIdx])
        return token.count <= 64 ? token : nil
    }

    /// Extracts the `FigPlaybackItem` code (`"I/GQA"`) from `<0x90e584e00|I/GQA.01>`.
    /// Within a single playing track (across cold start, HLS ABR upgrades/fallbacks, and seeks), `FigStreamPlayer`
    /// preserves the same `I/XXX` item tag; a new `I/YYY` tag arriving while locked (`!isRearmedForSameTrackReplay`)
    /// deterministically identifies the incoming next track starting playback ahead of `playerInfo`.
    internal static func extractFigPlaybackItemCode(from text: String) -> String? {
        guard let pipeRange = text.range(of: "|I/") else { return nil }
        let itemStart = text.index(after: pipeRange.lowerBound)
        let rest = text[itemStart...]
        let endIdx = rest.firstIndex(where: { $0 == "." || $0 == ">" || $0.isWhitespace }) ?? rest.endIndex
        let code = String(rest[..<endIdx])
        return (code.count >= 3 && code.count <= 24) ? code : nil
    }

    internal func recordObservedFigRendition(reason: String, sampleRate: Double, bitDepth: Int, isLossless: Bool) {
        let tok = Self.extractFigRenditionToken(from: reason)
        if observedFigRenditionsForCurrentTrack.contains(where: {
            $0.token == tok && abs($0.sampleRate - sampleRate) <= 100.0 && $0.bitDepth == bitDepth && $0.isLossless == isLossless
        }) {
            return
        }
        if observedFigRenditionsForCurrentTrack.count >= 8 {
            observedFigRenditionsForCurrentTrack.removeFirst()
        }
        observedFigRenditionsForCurrentTrack.append((token: tok, sampleRate: sampleRate, bitDepth: bitDepth, isLossless: isLossless))
    }

    /// Arms a precision pre-EOF Process Tap boundary mute (`~180 ms` before sample `0` of the incoming track)
    /// whenever `Music.app` pre-buffers a cross-rate next-track decoder (`abs(nextRate - currentRate) > 100.0`),
    /// covering both AMR custom queues and native `Music.app` album/playlist playback so `0.00s` of the next track
    /// leaks into the outgoing clock grid before `playerInfo` triggers the DAC / UPnP stream switch.
    internal func notifyMidTrackCrossRatePrebufferIfNeeded(nextRate: Double, currentRate: Double) {
        guard abs(nextRate - currentRate) > 100.0 else { return }
        if !allowMidTrackPrebufferRelatchInTesting {
            guard !PlaybackRouter.shared.isTestingEnvironment else { return }
            let hasMutedRouteConsumer = AudioEngineController.shared.isActivePipelineHook
                || DLNADiscoveryManager.shared.hasActiveRenderer
                || RoomAcousticService.shared.isLocalPassthroughEQActive
            guard hasMutedRouteConsumer else { return }
        }
        AudioProcessTapService.shared.notifyMidTrackCrossRatePrebufferAttached(
            trackKey: currentLockedTrackKey,
            activeTrackRateHz: Int(currentRate.rounded()),
            prebufferedRateHz: Int(nextRate.rounded()),
            settleDelaySeconds: midTrackPrebufferRelatchSettleInterval,
            allowInTesting: allowMidTrackPrebufferRelatchInTesting
        )
    }

    internal func armCrossGridGaplessPrebufferBoundaryMuteIfNeeded(nextRate: Double, currentRate: Double) {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              abs(nextRate - currentRate) > 100.0 else {
            return
        }
        let hasMutedRouteConsumer = AudioEngineController.shared.isActivePipelineHook
            || DLNADiscoveryManager.shared.hasActiveRenderer
            || RoomAcousticService.shared.isLocalPassthroughEQActive
        guard hasMutedRouteConsumer else { return }

        let remainingToEnd: Double? = PlaybackStateStore.shared.withLock {
            guard !PlaybackStateStore.shared.isUserPaused,
                  PlaybackStateStore.shared.repeatMode != "one",
                  !PlaybackStateStore.shared.stopAfterCurrentTrack,
                  let cached = PlaybackStateStore.shared.lastPlayerStatusCache,
                  cached.status.playerState == "playing" else {
                return nil
            }
            let dur = cached.status.duration
            guard dur > 5.0 else { return nil }
            let age = max(0.0, Date().timeIntervalSince(cached.timestamp))
            let interpPos = max(PlaybackStateStore.shared.lastKnownPosition, cached.status.position + age)
            return dur - interpPos
        }

        var liveRemaining = remainingToEnd
        if let app = MusicAppProvider.shared.getMusicApp(),
           app.playerState == .playing,
           let curDur = PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.lastPlayerStatusCache?.status.duration }),
           curDur > 5.0 {
            let directPos = app.playerPosition
            if directPos > 1.0 {
                liveRemaining = curDur - directPos
            }
        }

        guard let rem = liveRemaining, rem > -0.15 && rem <= 12.0 else { return }
        preBoundaryCrossGridMuteWorkItem?.cancel()
        if rem <= 0.24 {
            preBoundaryCrossGridMuteWorkItem = nil
            AudioProcessTapService.shared.armTransientCrossGridBoundaryMute(maxDurationSeconds: 1.65)
            return
        }

        let lockedKeySnapshot = currentLockedTrackKey
        let fireDelay = max(0.01, rem - 0.18)
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.preBoundaryCrossGridMuteWorkItem = nil
            guard self.isFormatLockedForCurrentTrack,
                  self.currentLockedTrackKey == lockedKeySnapshot,
                  let pending = self.pendingNextTrackFormat,
                  let activeRate = self.currentDetectedSampleRate,
                  abs(pending.sampleRate - activeRate) > 100.0 else {
                return
            }
            let stillPlaying = PlaybackStateStore.shared.withLock { !PlaybackStateStore.shared.isUserPaused }
            guard stillPlaying else { return }
            AudioProcessTapService.shared.armTransientCrossGridBoundaryMute(maxDurationSeconds: 1.65)
        }
        preBoundaryCrossGridMuteWorkItem = item
        queue.asyncAfter(deadline: .now() + fireDelay, execute: item)
    }

    internal func confirmSampleRate(
        _ rate: Double,
        bitDepth: Int,
        isLossless: Bool = true,
        reason: String,
        allowHardwareSwitch: Bool = true,
        isQualityUpgrade: Bool = false,
        isAuthoritativeSelfHeal: Bool = false,
        confirmedSampleTimeSeconds: Double? = nil,
        upgradeCandidateTimestamp: Date? = nil,
        preserveExistingHigherHiResCache: Bool = false,
        isMidTrackABRFallback: Bool = false
    ) {
        lossyFallbackWorkItem?.cancel()
        lossyFallbackWorkItem = nil
        isHoldingGaplessContinuationForVerification = false

        let validDepth = !isLossless ? 16 : (bitDepth > 0 ? bitDepth : (rate >= 48000.0 ? 24 : 16))
        if isLossless {
            currentIsSpatialAtmos = false
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            pendingRate = nil
            pendingBitDepth = nil
            pendingIsAuthoritative = false
            if isAuthoritativelyLocked {
                let prevPeak = peakConfirmedLosslessRateForCurrentTrack ?? 0.0
                if rate > prevPeak {
                    peakConfirmedLosslessRateForCurrentTrack = rate
                }
                if let preRate = preInspectedRateForCurrentTrack,
                   initialAuthoritativeLosslessRateForCurrentTrack == nil,
                   rate + 100.0 < preRate {
                    hadStartupFallbackFromHigherPreInspectedRate = true
                }
                if initialAuthoritativeLosslessRateForCurrentTrack == nil {
                    initialAuthoritativeLosslessRateForCurrentTrack = rate
                } else if isAuthoritativeSelfHeal,
                          let prevInit = initialAuthoritativeLosslessRateForCurrentTrack,
                          rate + 100.0 < prevInit {
                    hadStartupFallbackFromHigherPreInspectedRate = true
                    initialAuthoritativeLosslessRateForCurrentTrack = rate
                }
            }
        } else if isAuthoritativeSelfHeal, initialAuthoritativeLosslessRateForCurrentTrack != nil {
            hadStartupFallbackFromHigherPreInspectedRate = true
            initialAuthoritativeLosslessRateForCurrentTrack = nil
        }
        wasLastAuthoritativeStreamLossless = isLossless
        currentDetectedSampleRate = rate
        currentDetectedBitDepth = validDepth
        currentIsLossless = isLossless
        currentDetectedBitRate = isLossless ? Int(rate * Double(validDepth) * 2 / 1000.0) : (currentIsSpatialAtmos ? 768 : 256)

        let desc = formatQualityString(rate: rate, bitDepth: validDepth, isLossless: isLossless)
        currentQualityDescription = desc

        // Never switch the hardware DAC mid-song once playback is already audibly underway (> 2.2s into the track),
        // EXCEPT on a genuine upward HLS ABR quality upgrade OR when the first authoritative decoder self-heals a stale cached/pre-inspected rate!
        var canSwitchHardware = allowHardwareSwitch
        if canSwitchHardware && !isQualityUpgrade && !isAuthoritativeSelfHeal && !PlaybackRouter.shared.isTestingEnvironment {
            let sinceReset = Date().timeIntervalSince(self.lastResetTimestamp)
            if sinceReset > 2.4 {
                let (stillTransitioning, isPlayingNow, curPos) = PlaybackStateStore.shared.withLock { () -> (Bool, Bool, Double) in
                    let trans = PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isTransitioningTrack
                    var pos = PlaybackStateStore.shared.lastKnownPosition
                    var playing = false
                    if let cached = PlaybackStateStore.shared.lastPlayerStatusCache {
                        playing = (cached.status.playerState == "playing")
                        let age = max(0.0, Date().timeIntervalSince(cached.timestamp))
                        let interp = playing ? cached.status.position + age : cached.status.position
                        pos = max(pos, interp)
                    }
                    return (trans, playing, pos)
                }
                if !stillTransitioning && isPlayingNow && curPos > 2.2 {
                    canSwitchHardware = false
                    NSLog("[BitPerfectLogMonitor] 🛡 Suppressed mid-playback hardware DAC switch at pos=%.1fs (%.1f kHz, %d-bit cached for next play)", curPos, rate / 1000.0, validDepth)
                }
            }
        }

        let enabled = self.isEnabled
        let dspActive = AudioEngineController.shared.isActivePipelineHook
        let dspConfigured = AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough
        let dlnaActive = DLNADiscoveryManager.shared.hasActiveRenderer
        let activeSDMLink = dlnaActive && (DLNADiscoveryManager.shared.getActiveRenderer()?.isSDMLink == true)
        let targetRateHz = Int(rate.rounded())
        let existingHeldHostRate = self.activeHeldMidTrackHostSampleRateHz

        let isHostStillRunningAtRate: (Int) -> Bool = { expectedHz in
            if dspActive || (dspConfigured && !dlnaActive) {
                return AudioEngineController.shared.currentSourceSampleRateHz == expectedHz
            }
            if dlnaActive {
                return AudioProcessTapService.shared.sampleRate == expectedHz
            }
            if enabled && !PlaybackRouter.shared.isTestingEnvironment,
               let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(),
               defID != 0 {
                return abs(HALDeviceManager.nominalSampleRate(deviceID: defID) - Double(expectedHz)) < 1.0
            }
            return true
        }

        var didHoldSameFamilyMidTrackHostClock = false
        var didResumeAlreadyHeldHostClock = false
        if canSwitchHardware {
            if isMidTrackABRFallback {
                var candidateHostRateHz = existingHeldHostRate ?? 0
                if dspActive || (dspConfigured && !dlnaActive) {
                    candidateHostRateHz = max(candidateHostRateHz, AudioEngineController.shared.currentSourceSampleRateHz)
                } else if dlnaActive {
                    candidateHostRateHz = max(candidateHostRateHz, AudioProcessTapService.shared.sampleRate)
                } else if enabled {
                    if !PlaybackRouter.shared.isTestingEnvironment,
                       let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(),
                       defID != 0 {
                        let hwRate = Int(HALDeviceManager.nominalSampleRate(deviceID: defID).rounded())
                        candidateHostRateHz = max(candidateHostRateHz, hwRate)
                    } else if let peak = self.peakConfirmedLosslessRateForCurrentTrack {
                        candidateHostRateHz = max(candidateHostRateHz, Int(peak.rounded()))
                    }
                }
                if Self.canHoldHigherSameFamilyHostClockAcrossMidTrackFallback(
                    activeHostRateHz: candidateHostRateHz,
                    fallbackRateHz: targetRateHz
                ) {
                    self.activeHeldMidTrackHostSampleRateHz = candidateHostRateHz
                    canSwitchHardware = false
                    didHoldSameFamilyMidTrackHostClock = true
                } else {
                    self.activeHeldMidTrackHostSampleRateHz = nil
                }
            } else if let held = existingHeldHostRate {
                let hostStillAtHeldRate = isHostStillRunningAtRate(held)
                if hostStillAtHeldRate && Self.canHoldHigherSameFamilyHostClockAcrossMidTrackFallback(
                    activeHostRateHz: held,
                    fallbackRateHz: targetRateHz
                ) {
                    // Intermediate HLS ABR recovery rung (`96k -> 48k AAC -> 48k 24-bit ALAC -> 96k 24-bit ALAC`
                    // or `192k -> 48k -> 96k -> 192k`): keep holding the active higher same-family host clock (`96/192 kHz`)
                    // instead of tearing down `96 -> 48 -> 96 kHz` across intermediate rungs!
                    self.activeHeldMidTrackHostSampleRateHz = held
                    canSwitchHardware = false
                    didHoldSameFamilyMidTrackHostClock = true
                } else if hostStillAtHeldRate && held == targetRateHz && isLossless {
                    self.activeHeldMidTrackHostSampleRateHz = nil
                    canSwitchHardware = false
                    didResumeAlreadyHeldHostClock = true
                } else {
                    self.activeHeldMidTrackHostSampleRateHz = nil
                }
            }
        }

        if isLossless {
            if let lockedKey = currentLockedTrackKey, !lockedKey.isEmpty {
                let canPersistCacheNow: Bool = {
                    if preserveExistingHigherHiResCache || didHoldSameFamilyMidTrackHostClock {
                        return false
                    }
                    if isAuthoritativeSelfHeal {
                        return true
                    }
                    if isQualityUpgrade,
                       let initialRate = self.initialAuthoritativeLosslessRateForCurrentTrack,
                       rate > initialRate + 100.0,
                       let initFam = Self.baseClockFamilyHz(for: initialRate),
                       let newFam = Self.baseClockFamilyHz(for: rate),
                       initFam != newFam {
                        let sinceReset = Date().timeIntervalSince(self.lastResetTimestamp)
                        let stagedSinceReset = (upgradeCandidateTimestamp ?? Date()).timeIntervalSince(self.lastResetTimestamp)
                        let audibleOffset = confirmedSampleTimeSeconds ?? 0.0
                        // FairPlay HLS Fast-Start Segment-0 (`48.0 kHz / 24-bit`, `~5.75s` long on `ONE OK ROCK — Mad World`)
                        // instantiates its `88.2 / 176.4 kHz` Segment-1 decoder within `~1.7–2.2s` of track start (`stagedSinceReset < 3.8s`),
                        // while `subaq_performStartupSync` only fires at `mSampleTime ~ 5.75s` once Segment-0 finishes playing.
                        // Persist `88.2 / 176.4 kHz` into `trackFormatCache` when there was NO startup fallback from a higher cached rate!
                        let isFastStartSegment1HiResUpgrade = !self.hadStartupFallbackFromHigherPreInspectedRate
                            && initialRate >= 47_900.0
                            && initialRate <= 48_300.0
                            && rate > 48_300.0
                            && stagedSinceReset < 3.8
                            && sinceReset < 12.0
                        if !isFastStartSegment1HiResUpgrade && (self.hadStartupFallbackFromHigherPreInspectedRate || sinceReset >= 4.0 || audibleOffset >= 4.0) {
                            return false
                        }
                    }
                    guard isQualityUpgrade && !PlaybackRouter.shared.isTestingEnvironment else { return true }
                    guard Date().timeIntervalSince(self.lastResetTimestamp) > 6.0 else { return true }
                    return PlaybackStateStore.shared.withLock {
                        guard let cached = PlaybackStateStore.shared.lastPlayerStatusCache else { return false }
                        return Date().timeIntervalSince(cached.timestamp) <= 3.5
                    }
                }()
                if canPersistCacheNow {
                    cacheLockedTrackKeyFormat(lockedKey, catalogId: currentLockedCatalogId, sampleRate: rate, bitDepth: validDepth)
                }
            }
        } else if !didHoldSameFamilyMidTrackHostClock {
            evictCachedTrackFormat(lockedKey: currentLockedTrackKey, catalogId: currentLockedCatalogId)
        }
        // Do NOT call PlaybackStateStore.shared.invalidateStatusCache() here!
        // PlayerStatusEngine.getPlayerStatus() dynamically overlays BitPerfectLogMonitor's sampleRate/bitDepth/audioQuality
        // onto the cached Music.app track state without forcing a 17-property Tier 2 AppleScript during DAC clock switching.
        MusicAppLifecycleManager.shared.reportAudioActivity()

        NSLog("[BitPerfectLogMonitor] 🎯 Locked track format: %.1f kHz, %d-бит (%@) [Trigger: %@]", rate / 1000.0, validDepth, desc, reason)
        if didHoldSameFamilyMidTrackHostClock, let heldNow = self.activeHeldMidTrackHostSampleRateHz {
            NSLog(
                "[BitPerfectLogMonitor] 🛡 [Hitless HLS ABR] Holding active %.1f kHz same-family host clock across %.1f kHz (%@) ABR rung (0 ms interruption)",
                Double(heldNow) / 1000.0,
                rate / 1000.0,
                desc
            )
        } else if didResumeAlreadyHeldHostClock {
            NSLog(
                "[BitPerfectLogMonitor] ✅ [Hitless HLS ABR] Stream recovered to %.1f kHz (%d-bit) on already-held host clock (0 ms interruption)",
                rate / 1000.0,
                validDepth
            )
        }

        let effectiveTapRate = canSwitchHardware
            ? AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: targetRateHz)
            : targetRateHz
        let engineWillOwnRateReconfig = canSwitchHardware
            && (dspActive || (dspConfigured && !dlnaActive))
            && (AudioEngineController.shared.currentSourceSampleRateHz != effectiveTapRate
                || AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration)
        if isAuthoritativelyLocked && !didHoldSameFamilyMidTrackHostClock && !engineWillOwnRateReconfig {
            AudioProcessTapService.shared.notifyLiveTrackDecoderConfirmed(sampleRateHz: targetRateHz)
        }

        if canSwitchHardware {
            formatSwitchCountForCurrentTrack += 1
            if dspActive || (dspConfigured && !dlnaActive && AudioEngineController.shared.isHardwareReconfigurationInFlight) {
                Self.routeFormatSwitchToActiveDSP(
                    effectiveTapRate: effectiveTapRate,
                    bitDepth: validDepth,
                    dlnaActive: dlnaActive
                )
            } else if enabled || (dlnaActive && (dspConfigured || activeSDMLink)) {
                applyFormat(rate: rate, bitDepth: validDepth)
            } else if !dspConfigured && !dlnaActive {
                AudioEngineController.shared.requestSourceSampleRateChange(rate)
            }
        } else if !didHoldSameFamilyMidTrackHostClock && !didResumeAlreadyHeldHostClock && !dspActive && !dspConfigured && !dlnaActive {
            AudioEngineController.shared.requestSourceSampleRateChange(rate)
        }

        let callback = self.onFormatChanged
        DispatchQueue.main.async {
            callback?(rate, validDepth, desc)
            if enabled || dspActive || dspConfigured || activeSDMLink {
                NotificationCenter.default.post(
                    name: .bitPerfectFormatDidChange,
                    object: nil,
                    userInfo: [
                        "sampleRate": rate,
                        "bitDepth": validDepth,
                        "description": desc,
                        "reason": reason,
                        "isEnabled": enabled || dspActive || dspConfigured || activeSDMLink
                    ]
                )
            }
            MenuManager.shared.updateMenuState()
        }
        DispatchQueue.global(qos: .utility).async {
            UPnPMediaRendererServer.shared.notifySubscribers(force: true)
        }
    }

    internal static func routeFormatSwitchToActiveDSP(
        effectiveTapRate: Int,
        bitDepth: Int?,
        dlnaActive: Bool
    ) {
        let isTestEnv = PlaybackRouter.shared.isTestingEnvironment || AppStorageProvider.isRunningUnderXCTest
        let engineOwnsNetworkDSPTap = dlnaActive
            && (DLNADiscoveryManager.shared.getActiveRenderer()?.supportsNetworkDSPEngine == true)
            && (AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough)
        if dlnaActive && !engineOwnsNetworkDSPTap {
            AudioEngineController.shared.requestSourceSampleRateChange(Double(effectiveTapRate))
            AudioProcessTapService.shared.setFormat(
                sampleRate: effectiveTapRate,
                bitDepth: bitDepth,
                notifyEngineOnRateChange: false
            )
            return
        }
        // Local Hog DSP & Network UPnP DSP: let AudioEngineController own the serialized
        // `Suspend Tap -> Switch AMRHiResBridge -> Pre-Bind Clock-Anchored Tap -> Switch DAC/Stream` sequence
        // so tapQueue never recreates CATapDescription concurrently with AMRHiResBridge clock switching.
        let engineOwnsTapSyncInTest = AudioEngineController.shared.isSyncTapEnabledForTesting
        if !isTestEnv || engineOwnsTapSyncInTest {
            let engineNeedsRateReconfig = !AudioEngineController.shared.isActivePipelineHook
                || AudioEngineController.shared.isHardwareReconfigurationInFlight
                || AudioEngineController.shared.currentSourceSampleRateHz != effectiveTapRate
            if engineNeedsRateReconfig {
                if let bd = bitDepth {
                    AudioProcessTapService.shared.setFormat(
                        sampleRate: nil,
                        bitDepth: bd,
                        notifyEngineOnRateChange: false
                    )
                }
                AudioEngineController.shared.requestSourceSampleRateChange(Double(effectiveTapRate))
            } else {
                AudioProcessTapService.shared.setFormat(
                    sampleRate: effectiveTapRate,
                    bitDepth: bitDepth,
                    notifyEngineOnRateChange: false,
                    originatedFromDSPEngine: true
                )
            }
        } else {
            AudioEngineController.shared.requestSourceSampleRateChange(Double(effectiveTapRate))
            AudioProcessTapService.shared.setFormat(
                sampleRate: effectiveTapRate,
                bitDepth: bitDepth,
                notifyEngineOnRateChange: false
            )
        }
    }

    /// Pre-switches the local USB DAC immediately at `t = 0.00s` when `FigStreamPlayer` emits `[Boundary FigReport]`
    /// for a new `FigPlaybackItem` (`~380–550 ms` ahead of lazy `com.apple.Music.playerInfo`), eliminating `0.5–0.75s`
    /// of audible wrong-clock pre-play and subsequent `0.74s -> 0.00s` double-start in `Bit-Perfect Passthrough`.
    private func preSwitchLocalBitPerfectDACOnBoundaryFigReportIfNeeded(
        targetRate: Double,
        targetBitDepth: Int,
        outgoingRate: Double
    ) {
        let testHook = boundaryLocalDACPreSwitchHookForTesting
        guard testHook != nil || !PlaybackRouter.shared.isTestingEnvironment else { return }
        guard isEnabled,
              abs(targetRate - outgoingRate) > 100.0,
              !DLNADiscoveryManager.shared.hasActiveRenderer,
              !AudioEngineController.shared.isActivePipelineHook,
              !AudioEngineController.shared.isHardwareReconfigurationInFlight,
              AudioEngineController.shared.currentConfigurationSnapshot().mode == .bitPerfectPassthrough else {
            return
        }
        let blocked = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused
                || PlaybackStateStore.shared.isStagingCloudTrack
                || PlaybackStateStore.shared.isActivelyStagingInBuffer
                || PlaybackStateStore.shared.stopAfterCurrentTrack
                || PlaybackStateStore.shared.repeatMode == "one"
        }
        guard !blocked else { return }

        if let testHook {
            testHook(targetRate, targetBitDepth)
            return
        }

        NSLog(
            "[BitPerfectLogMonitor] ⚡️ [Boundary FigReport] Pre-switching local DAC %.1f -> %.1f kHz (%d-bit) at 0.00s ahead of playerInfo",
            outgoingRate / 1000.0,
            targetRate / 1000.0,
            targetBitDepth
        )
        applyFormat(rate: targetRate, bitDepth: targetBitDepth)
    }

    internal func applyFormat(rate: Double, bitDepth: Int) {
        if AudioEngineController.shared.isActivePipelineHook {
            let effectiveTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: Int(rate.rounded()))
            Self.routeFormatSwitchToActiveDSP(
                effectiveTapRate: effectiveTapRate,
                bitDepth: bitDepth,
                dlnaActive: DLNADiscoveryManager.shared.hasActiveRenderer
            )
        } else if DLNADiscoveryManager.shared.hasActiveRenderer {
            let requestedTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(
                forRequestedRate: Int(rate.rounded())
            )
            let effectiveTapDepth = (bitDepth == 16) ? 16 : 24
            if (AudioProcessTapService.shared.subscriberCount > 0 || AudioEngineController.shared.networkSubscriberCount > 0),
               (AudioProcessTapService.shared.sampleRate != requestedTapRate || AudioProcessTapService.shared.bitDepth != effectiveTapDepth) {
                DLNADiscoveryManager.shared.closeLiveStreamConnectionsForFormatSwitch()
            }
            // Do NOT call `CoreAudioDeviceManager.shared.setFormat` synchronously on `BitPerfectLogMonitor.queue` when streaming
            // to a network renderer: `AudioProcessTapService.setFormat` already engages/reclocks the virtual or local host device
            // atomically on `AudioProcessTapService.queue` without blocking `BitPerfectLogMonitor.queue` for ~275 ms or racing tap recreation.
            AudioProcessTapService.shared.setFormat(sampleRate: requestedTapRate, bitDepth: bitDepth)
        } else {
            CoreAudioDeviceManager.shared.setFormat(sampleRate: rate, bitDepth: bitDepth)
            var effectiveLocalRate = rate
            if !PlaybackRouter.shared.isTestingEnvironment,
               let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0 {
                let avail = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: defID)
                if !avail.isEmpty && !avail.contains(where: { abs($0 - rate) < 1.0 }) {
                    let candidates = [rate / 2.0, rate / 4.0, (Int(rate.rounded()) % 48_000 == 0) ? 48_000.0 : 44_100.0]
                    if let subRate = candidates.first(where: { cand in cand >= 44_100.0 && avail.contains(where: { abs($0 - cand) < 1.0 }) }) {
                        effectiveLocalRate = subRate
                    } else {
                        let hwRate = HALDeviceManager.nominalSampleRate(deviceID: defID)
                        if hwRate >= 44_100.0 {
                            effectiveLocalRate = hwRate
                        }
                    }
                }
            }
            if RoomAcousticService.shared.isLocalPassthroughEQActive {
                RoomAcousticService.shared.notifyLocalOutputFormatChanged(sampleRateHz: effectiveLocalRate)
            }
            AudioEngineController.shared.requestSourceSampleRateChange(effectiveLocalRate)
            AudioProcessTapService.shared.setFormat(sampleRate: Int(effectiveLocalRate.rounded()), bitDepth: bitDepth)
        }
    }

    public func formatQualityString(rate: Double, bitDepth: Int, isLossless: Bool = true) -> String {
        let khz = rate / 1000.0
        let khzStr = (khz.truncatingRemainder(dividingBy: 1) == 0) ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
        guard isLossless else {
            if currentIsSpatialAtmos {
                return "Dolby Atmos (\(khzStr) кГц Downmix)"
            }
            return "AAC (256 kbps)"
        }

        if rate > 48000.0 {
            return "\(khzStr) кГц (Hi-Res Lossless \(bitDepth)-бит)"
        } else {
            return "\(khzStr) кГц (Lossless \(bitDepth)-бит)"
        }
    }
}

public extension Notification.Name {
    static let bitPerfectFormatDidChange = Notification.Name("BitPerfectFormatDidChangeNotification")
}
