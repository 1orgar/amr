//
//  DLNADiscoveryManager.swift
//  AMRMac
//
//  Discovers DLNA / UPnP MediaRenderer devices and BluOS streamers.
//  Manages active renderer selection, streamSessionToken rotation, host IP caching,
//  and discovery lifecycle.
//

import Darwin
import Foundation
import Network

public final class DLNADiscoveryManager: @unchecked Sendable {
    public static let shared = DLNADiscoveryManager()

    public static let defaultsKey = "DiscoverDLNARenderers"
    public static let activeRendererDefaultsKey = "ActiveDLNARendererUID"
    public static let sdmLinkEnabledDefaultsKey = "SDMLinkTransportEnabled"
    internal static let rendererVolumesDefaultsKey = "amr.dlna.rendererVolumes.v1"
    internal static let streamSessionTokenDefaultsKey = "amr.dlna.streamSessionToken.v1"
    internal static let maxDiscoveredRenderers = 64
    public static let startupOfflineRendererFallbackTimeout: TimeInterval = 4.5

    internal let lock = NSLock()
    internal let queue = DispatchQueue(label: "org.ksholokhov.amr.dlna.discovery", qos: .utility)
    internal var scanTimer: DispatchSourceTimer?
    internal var cleanupTimer: DispatchSourceTimer?
    internal var udpSocketFD: Int32 = -1
    internal var readSource: DispatchSourceRead?
    internal var netServiceBrowser: NetServiceBrowser?
    internal var netServiceDelegate: BluOSNetServiceDelegate?
    internal var sdmLinkNetServiceBrowser: NetServiceBrowser?
    internal var sdmLinkNetServiceDelegate: SDMLinkNetServiceDelegate?

    internal var discoveredRenderers: [String: DiscoveredDLNARenderer] = [:]
    internal var resolvedHostIPs: [String: Set<String>] = [:]
    internal var _streamSessionToken: String = {
        if let saved = AppStorageProvider.shared.string(forKey: "amr.dlna.streamSessionToken.v1")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           saved.count >= 32 {
            return saved
        }
        let generated = ClientDeviceRecord.generateRandomHexSecret(byteCount: 16)
        AppStorageProvider.shared.set(generated, forKey: "amr.dlna.streamSessionToken.v1")
        return generated
    }()
    internal var _previousStreamSessionToken: String? = nil
    internal var broadcastDebounceWorkItem: DispatchWorkItem?
    internal var pendingRendererFallbackWorkItem: DispatchWorkItem?

    private let handlersLock = NSLock()
    private var _onDevicesChanged: (([DiscoveredDLNARenderer]) -> Void)?
    private var devicesChangedObservers: [String: ([DiscoveredDLNARenderer]) -> Void] = [:]

    internal var bluOSPollingTask: Task<Void, Never>?
    internal var lastKnownBluOSState: String = ""
    internal var isExplicitlyPaused: Bool = false
    internal var lastLocalActionDate: Date = Date.distantPast
    internal var lastBluOSStreamRecoveryDate: Date = Date.distantPast
    internal var lastLocalVolumeCommandDate: Date = Date.distantPast
    internal var pendingVolumeWorkItem: DispatchWorkItem?
    internal var pendingVolumeCompletion: ((Bool, String) -> Void)?
    internal var rendererVolumesByUID: [String: Int] = (AppStorageProvider.shared.dictionary(forKey: "amr.dlna.rendererVolumes.v1") as? [String: Int]) ?? [:]
    internal var rendererMutedState: Bool = false
    internal var lastTrackId: String = ""
    internal var lastTrackCatalogId: String = ""
    internal var lastTrackTitle: String = ""
    internal var lastTrackArtist: String = ""
    internal var lastObservedTrackPosition: Double = 0.0
    internal var lastObservedTrackDuration: Double = 0.0
    internal var lastObservedTrackPositionDate: Date = Date.distantPast
    internal var lastObservedTrackWasPlaying: Bool = false
    internal var lastManualDiscontinuityDate: Date = Date.distantPast
    internal var lastSentStreamRate: Int = 0
    internal var lastSentStreamDepth: Int = 0
    internal var lastSentStreamTitle: String = ""
    internal var lastSentStreamPath: String = ""
    internal var lastSentStreamDate: Date = Date.distantPast
    internal var seekRefreshWorkItem: DispatchWorkItem?
    internal var activeStreamInstanceID: String = ""
    internal var activeStreamFirstConnectedAt: Date? = nil
    internal var activeStreamLastClientDisconnectedAt: Date? = nil
    internal var lastBluOSPrevTriggerDate: Date = Date.distantPast
    internal var avTransportTransitionGeneration: UInt64 = 0
    internal var inFlightAVTransportTransitionGen: UInt64 = 0
    internal var inFlightTransitionPendingStop: Bool = false
    internal var upnpHoldSafetyWorkItem: DispatchWorkItem? = nil
    internal var allowTransportStopBeforeSwitchInTesting: Bool = false

    internal struct ProbedSDMLinkHardwareCaps: Sendable, Equatable {
        let hasConnectedDAC: Bool
        let maxPCMRateHz: Int
        let maxDSDRate: Int
        let dsdFormats: [String]
        let probedAt: Date
    }
    internal var probedSDMLinkCapsByHost: [String: ProbedSDMLinkHardwareCaps] = [:]
    internal var lastSDMLinkStatusProbeAtByHost: [String: Date] = [:]
    internal var sdmLinkStatusBaseURLByHost: [String: URL] = [:]

    /// Returns `true` if `sid` belongs to an older UPnP `SetAVTransportURI` stream URL that has already been
    /// superseded by a newer `activeStreamInstanceID` (preventing stale renderer HTTP GETs from flipping the DSP/Tap rate backwards).
    public func isSupersededDLNAStreamInstance(sid: String?) -> Bool {
        guard let cleanSid = sid?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleanSid.isEmpty else {
            return false
        }
        return lock.withLock {
            !activeStreamInstanceID.isEmpty && activeStreamInstanceID != cleanSid
        }
    }

    public var currentStreamSessionToken: String {
        lock.lock()
        defer { lock.unlock() }
        return _streamSessionToken
    }

    public var isRendererPausedOrStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isExplicitlyPaused || lastKnownBluOSState == "pause" || lastKnownBluOSState == "stop"
    }

    public func validateStreamSessionToken(_ candidate: String?) -> Bool {
        guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count >= 32 else {
            return false
        }
        let (expected, previous): (String, String?) = lock.withLock {
            (_streamSessionToken, _previousStreamSessionToken)
        }
        if ClientDeviceRecord.constantTimeEqual(raw, expected) {
            return true
        }
        if let prev = previous, prev.count >= 32, ClientDeviceRecord.constantTimeEqual(raw, prev) {
            return true
        }
        return false
    }

    public func addDevicesChangedObserver(id: String, handler: @escaping ([DiscoveredDLNARenderer]) -> Void) {
        handlersLock.lock()
        devicesChangedObservers[id] = handler
        handlersLock.unlock()
    }

    public var onDevicesChanged: (([DiscoveredDLNARenderer]) -> Void)? {
        get {
            handlersLock.lock()
            let primary = _onDevicesChanged
            let observers = Array(devicesChangedObservers.values)
            handlersLock.unlock()
            guard primary != nil || !observers.isEmpty else { return nil }
            return { devices in
                primary?(devices)
                for observer in observers {
                    observer(devices)
                }
            }
        }
        set {
            handlersLock.lock()
            _onDevicesChanged = newValue
            handlersLock.unlock()
        }
    }

    public var currentVolume: Int {
        lock.lock()
        defer { lock.unlock() }
        guard let uid = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) else {
            return 50
        }
        let cleanId = uid.hasPrefix("dlna:") ? String(uid.dropFirst(5)) : uid
        if rendererMutedState {
            return 0
        }
        return max(0, min(100, rendererVolumesByUID[cleanId] ?? 35))
    }

    public var isRendererMuted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rendererMutedState
    }

    public func markLocalAction() {
        lock.lock()
        lastLocalActionDate = Date()
        lock.unlock()
    }

    public func timeSinceLastLocalAction() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Date().timeIntervalSince(lastLocalActionDate)
    }

    public var activeRendererUID: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey)
        }
        set {
            lock.lock()
            if let val = newValue {
                AppStorageProvider.shared.set(val, forKey: Self.activeRendererDefaultsKey)
            } else {
                AppStorageProvider.shared.removeObject(forKey: Self.activeRendererDefaultsKey)
            }
            lock.unlock()
        }
    }

    public var hasActiveRenderer: Bool {
        return activeRendererUID != nil
    }

    public func noteManualTrackDiscontinuity() {
        lock.lock()
        lastManualDiscontinuityDate = Date()
        lock.unlock()
    }

    internal func resetSentStreamTrackingLocked() {
        lastTrackId = ""
        lastTrackCatalogId = ""
        lastTrackTitle = ""
        lastTrackArtist = ""
        lastObservedTrackPosition = 0.0
        lastObservedTrackDuration = 0.0
        lastObservedTrackPositionDate = .distantPast
        lastObservedTrackWasPlaying = false
        lastManualDiscontinuityDate = .distantPast
        lastSentStreamRate = 0
        lastSentStreamDepth = 0
        lastSentStreamTitle = ""
        lastSentStreamPath = ""
        lastSentStreamDate = .distantPast
        activeStreamInstanceID = ""
        activeStreamFirstConnectedAt = nil
        activeStreamLastClientDisconnectedAt = nil
        inFlightAVTransportTransitionGen = 0
        inFlightTransitionPendingStop = false
    }

    @discardableResult
    public func selectRenderer(uid: String) -> DiscoveredDLNARenderer? {
        lock.lock()
        let cleanId = uid.hasPrefix("dlna:") ? String(uid.dropFirst(5)) : uid
        guard let renderer = discoveredRenderers[cleanId] ?? discoveredRenderers.values.first(where: { $0.id == cleanId || "dlna:\($0.id)" == uid }) else {
            lock.unlock()
            return nil
        }
        let targetStoredUID = "dlna:\(renderer.id)"
        let previousUID = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey)
        let didSwitchRenderer = (previousUID != targetStoredUID)
        var previousRendererToStop: DiscoveredDLNARenderer? = nil
        var supersededVolumeCompletion: ((Bool, String) -> Void)? = nil

        if didSwitchRenderer {
            if let prevUID = previousUID {
                let prevClean = prevUID.hasPrefix("dlna:") ? String(prevUID.dropFirst(5)) : prevUID
                previousRendererToStop = discoveredRenderers[prevClean]
                    ?? discoveredRenderers.values.first(where: { $0.id == prevClean || "dlna:\($0.id)" == prevUID })
            }
            supersededVolumeCompletion = pendingVolumeCompletion
            pendingVolumeCompletion = nil
            pendingVolumeWorkItem?.cancel()
            pendingVolumeWorkItem = nil
            seekRefreshWorkItem?.cancel()
            seekRefreshWorkItem = nil
            isExplicitlyPaused = false
            rendererMutedState = false
            resetSentStreamTrackingLocked()

            _previousStreamSessionToken = _streamSessionToken
            let rotated = ClientDeviceRecord.generateRandomHexSecret(byteCount: 16)
            _streamSessionToken = rotated
            if !PlaybackRouter.shared.isTestingEnvironment {
                AppStorageProvider.shared.set(rotated, forKey: Self.streamSessionTokenDefaultsKey)
            }
        }
        AppStorageProvider.shared.set(targetStoredUID, forKey: Self.activeRendererDefaultsKey)
        pendingRendererFallbackWorkItem?.cancel()
        pendingRendererFallbackWorkItem = nil
        lock.unlock()

        supersededVolumeCompletion?(true, "superseded")
        if didSwitchRenderer {
            if !CoreAudioDeviceManager.shared.isMutingGuardActive,
               !PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isDLNAMuted }) {
                AudioProcessTapService.shared.setMutingGuardZeroFill(false)
            }
            if previousUID != nil {
                closeLiveStreamConnectionsForFormatSwitch()
                if let prevRenderer = previousRendererToStop {
                    stopSpecificRenderer(prevRenderer)
                }
            }
        }

        resolveAndCacheHostIfNeeded(renderer.locationURL.host)
        resolveAndCacheHostIfNeeded(renderer.bluOSBaseURL?.host)

        if !PlaybackRouter.shared.isTestingEnvironment,
           let app = MusicAppProvider.shared.getMusicApp(),
           app.soundVolume != 100 {
            app.soundVolume = 100
        }
        RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()

        if renderer.isBluOS {
            startBluOSStatusMonitoring(renderer: renderer)
        } else {
            stopBluOSStatusMonitoring()
            fetchUPnPRendererVolume(renderer: renderer)
            if renderer.hasSDMLinkCapability {
                refreshSDMLinkLiveCapabilitiesIfNeeded(for: renderer, force: true)
            }
        }
        return renderer
    }

    internal static func normalizeHost(_ raw: String) -> String {
        var h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.hasPrefix("["), let closeBracket = h.firstIndex(of: "]") {
            h = String(h[h.index(after: h.startIndex)..<closeBracket])
        } else {
            h = h.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        }
        if let pct = h.firstIndex(of: "%") {
            h = String(h[..<pct])
        }
        if h.hasPrefix("::ffff:") {
            h = String(h.dropFirst("::ffff:".count))
        }
        return h
    }

    private static func isNumericIP(_ host: String) -> Bool {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 { return true }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 { return true }
        return false
    }

    internal func resolveAndCacheHostIfNeeded(_ rawHost: String?) {
        guard let rawHost = rawHost else { return }
        let host = Self.normalizeHost(rawHost)
        guard !host.isEmpty, !Self.isNumericIP(host) else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return }
            defer { freeaddrinfo(first) }
            var resolved = Set<String>()
            var ptr: UnsafeMutablePointer<addrinfo>? = first
            while let info = ptr {
                if info.pointee.ai_family == AF_INET, let sa = info.pointee.ai_addr {
                    sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        var addr = sin.pointee.sin_addr
                        if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                            resolved.insert(Self.normalizeHost(String(cString: buf)))
                        }
                    }
                } else if info.pointee.ai_family == AF_INET6, let sa = info.pointee.ai_addr {
                    sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                        var addr = sin6.pointee.sin6_addr
                        if inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                            resolved.insert(Self.normalizeHost(String(cString: buf)))
                        }
                    }
                }
                ptr = info.pointee.ai_next
            }
            if !resolved.isEmpty {
                self.lock.lock()
                self.resolvedHostIPs[host] = resolved
                self.lock.unlock()
            }
        }
    }

    public func matchesSelectedRendererIP(_ remoteIP: String) -> Bool {
        let cleanRemote = Self.normalizeHost(remoteIP)
        guard !cleanRemote.isEmpty else { return false }
        guard let selected = getActiveRenderer() else {
            if let activeUID = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey),
               activeUID.lowercased().contains("bluos:"),
               let knownHosts = AppStorageProvider.shared.stringArray(forKey: "BluOSKnownHosts") {
                return knownHosts.map(Self.normalizeHost).contains(cleanRemote)
            }
            return false
        }

        var candidateHosts: [String] = []
        if let locHost = selected.locationURL.host {
            let norm = Self.normalizeHost(locHost)
            if !norm.isEmpty {
                candidateHosts.append(norm)
            }
        }
        if let bluHost = selected.bluOSBaseURL?.host {
            let norm = Self.normalizeHost(bluHost)
            if !norm.isEmpty && !candidateHosts.contains(norm) {
                candidateHosts.append(norm)
            }
        }
        if let sdmHost = selected.sdmLink?.host {
            let norm = Self.normalizeHost(sdmHost)
            if !norm.isEmpty && !candidateHosts.contains(norm) {
                candidateHosts.append(norm)
            }
        }
        guard !candidateHosts.isEmpty else { return false }

        for host in candidateHosts {
            if cleanRemote == host {
                return true
            }
            let cached: Set<String>? = lock.withLock { resolvedHostIPs[host] }
            if let ips = cached, ips.contains(cleanRemote) {
                return true
            }
            if cached == nil && !Self.isNumericIP(host) {
                resolveAndCacheHostIfNeeded(host)
            }
        }
        return false
    }

    public func deselectRenderer() {
        lock.lock()
        let hadActiveRenderer = !(AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? "").isEmpty
        let supersededCompletion = pendingVolumeCompletion
        pendingVolumeCompletion = nil
        pendingVolumeWorkItem?.cancel()
        pendingVolumeWorkItem = nil
        seekRefreshWorkItem?.cancel()
        seekRefreshWorkItem = nil
        pendingRendererFallbackWorkItem?.cancel()
        pendingRendererFallbackWorkItem = nil
        isExplicitlyPaused = false
        rendererMutedState = false
        resetSentStreamTrackingLocked()
        _previousStreamSessionToken = nil
        let rotated = ClientDeviceRecord.generateRandomHexSecret(byteCount: 16)
        _streamSessionToken = rotated
        if !PlaybackRouter.shared.isTestingEnvironment {
            AppStorageProvider.shared.set(rotated, forKey: Self.streamSessionTokenDefaultsKey)
        }
        AppStorageProvider.shared.removeObject(forKey: Self.activeRendererDefaultsKey)
        lock.unlock()
        supersededCompletion?(false, "Renderer deselected")
        if !CoreAudioDeviceManager.shared.isMutingGuardActive,
           !PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isDLNAMuted }) {
            AudioProcessTapService.shared.setMutingGuardZeroFill(false)
        }
        stopBluOSStatusMonitoring()
        SDMLinkTransportManager.shared.stopSession(sendEOS: true)
        if hadActiveRenderer {
            _ = DSPPresetManager.shared.resetToBitPerfectIfLeavingNetworkDSD512()
        }
        if !AudioEngineController.shared.isActivePipelineHook || AudioEngineController.shared.isNetworkTransportActive {
            AMRHiResBridgeManager.shared.disengageFromHogDSP()
        }
        RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
    }

    public var selectedDevice: DiscoveredDLNARenderer? {
        return getActiveRenderer()
    }

    public func getActiveRenderer() -> DiscoveredDLNARenderer? {
        lock.lock()
        defer { lock.unlock() }
        guard let uid = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) else { return nil }
        let cleanId = uid.hasPrefix("dlna:") ? String(uid.dropFirst(5)) : uid
        return discoveredRenderers[cleanId] ?? discoveredRenderers.values.first(where: { $0.id == cleanId || "dlna:\($0.id)" == uid })
    }

    public var isEnabled: Bool {
        get {
            if AppStorageProvider.shared.object(forKey: Self.defaultsKey) == nil {
                return true
            }
            return AppStorageProvider.shared.bool(forKey: Self.defaultsKey)
        }
        set {
            AppStorageProvider.shared.set(newValue, forKey: Self.defaultsKey)
            if newValue {
                start()
            } else {
                deselectRenderer()
                stop()
            }
        }
    }

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleFormatChangedNotification(_:)),
            name: .bitPerfectFormatDidChange,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stop()
    }

    // MARK: - Lifecycle

    public func startIfEnabled() {
        if isEnabled {
            start()
        }
    }

    public func start() {
        queue.async { [weak self] in
            self?.startInternal()
        }
    }

    public func stop() {
        lock.lock()
        discoveredRenderers.removeAll()
        broadcastDebounceWorkItem?.cancel()
        broadcastDebounceWorkItem = nil
        lock.unlock()
        queue.async { [weak self] in
            self?.stopInternal(clearDevices: true)
        }
    }

    public func setEnabled(_ enabled: Bool) {
        self.isEnabled = enabled
    }

    internal func startInternal() {
        stopInternal(clearDevices: false)

        if let active = getActiveRenderer(), active.isBluOS {
            startBluOSStatusMonitoring(renderer: active)
        }

        NSLog("[DLNADiscovery] 🔍 Starting DLNA & BluOS MediaRenderer discovery...")
        setupUDPSocket()
        sendMSearchOnQueue()

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let browser = NetServiceBrowser()
            let delegate = BluOSNetServiceDelegate(manager: self)
            browser.delegate = delegate
            browser.schedule(in: .main, forMode: .common)
            browser.searchForServices(ofType: "_musc._tcp.", inDomain: "local.")
            self.netServiceBrowser = browser
            self.netServiceDelegate = delegate

            let sdmBrowser = NetServiceBrowser()
            let sdmDelegate = SDMLinkNetServiceDelegate(manager: self)
            sdmBrowser.delegate = sdmDelegate
            sdmBrowser.schedule(in: .main, forMode: .common)
            sdmBrowser.searchForServices(ofType: SDMLinkConstants.bonjourServiceType, inDomain: "local.")
            self.sdmLinkNetServiceBrowser = sdmBrowser
            self.sdmLinkNetServiceDelegate = sdmDelegate
            NSLog("[DLNADiscovery] 🔍 Started Bonjour discovery for BluOS (_musc._tcp) & SDM-Link (_sdmlink._tcp)")
        }

        probeKnownDLNAHosts()
        probeKnownBluOSHosts()

        if !PlaybackRouter.shared.isTestingEnvironment {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 30.0, repeating: 30.0)
            timer.setEventHandler { [weak self] in
                self?.sendMSearchOnQueue()
                self?.probeKnownDLNAHosts()
                self?.probeKnownBluOSHosts()
            }
            timer.resume()
            self.scanTimer = timer

            let cTimer = DispatchSource.makeTimerSource(queue: queue)
            cTimer.schedule(deadline: .now() + 60.0, repeating: 60.0)
            cTimer.setEventHandler { [weak self] in
                self?.cleanupStaleDevices()
            }
            cTimer.resume()
            self.cleanupTimer = cTimer

            schedulePendingRendererFallbackIfNeeded()
        }
    }

    internal func schedulePendingRendererFallbackIfNeeded() {
        lock.lock()
        pendingRendererFallbackWorkItem?.cancel()
        pendingRendererFallbackWorkItem = nil
        let persistedUID = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? ""
        guard !persistedUID.isEmpty else {
            lock.unlock()
            return
        }
        let cleanId = persistedUID.hasPrefix("dlna:") ? String(persistedUID.dropFirst(5)) : persistedUID
        let alreadyDiscovered = (discoveredRenderers[cleanId] != nil)
            || discoveredRenderers.values.contains(where: { $0.id == cleanId || "dlna:\($0.id)" == persistedUID })
        guard !alreadyDiscovered else {
            lock.unlock()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isEnabled else { return }
            _ = self.fallbackFromOfflinePersistedRendererIfNeeded()
        }
        pendingRendererFallbackWorkItem = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + Self.startupOfflineRendererFallbackTimeout, execute: work)
    }

    /// If a previously selected DLNA/SDM-Link renderer UID was persisted in `UserDefaults`,
    /// but the endpoint is offline / unreachable on the current network (`getActiveRenderer() == nil`),
    /// cleanly deselects the offline renderer and restores unmuted local macOS CoreAudio output.
    @discardableResult
    public func fallbackFromOfflinePersistedRendererIfNeeded() -> Bool {
        guard let staleUID = activeRendererUID, !staleUID.isEmpty else {
            return false
        }
        guard getActiveRenderer() == nil else {
            return false
        }
        NSLog(
            "[DLNADiscovery] ⚠️ Persisted network renderer (%@) is offline after discovery timeout — falling back to local macOS CoreAudio output.",
            staleUID
        )
        deselectRenderer()
        let (wasMuted, restoreVol) = PlaybackStateStore.shared.withLock { () -> (Bool, Int) in
            let m = PlaybackStateStore.shared.isDLNAMuted
            let v = PlaybackStateStore.shared.preDLNAVolume > 0 ? PlaybackStateStore.shared.preDLNAVolume : 100
            PlaybackStateStore.shared.isDLNAMuted = false
            return (m, v)
        }
        if !CoreAudioDeviceManager.shared.isMutingGuardActive {
            AudioProcessTapService.shared.setMutingGuardZeroFill(false)
        }
        if wasMuted, !PlaybackRouter.shared.isTestingEnvironment {
            if let app = MusicAppProvider.shared.getMusicApp() {
                app.soundVolume = PlaybackStateStore.shared.isVolumeLockedTo100 ? 100 : restoreVol
            }
        }
        if !PlaybackRouter.shared.isTestingEnvironment {
            AudioProcessTapService.shared.reconcileCaptureAfterRouteChange()
            let postCfg = AudioEngineController.shared.currentConfigurationSnapshot()
            if postCfg.mode != .bitPerfectPassthrough {
                Task {
                    _ = await AudioEngineController.shared.startOrReconfigurePipeline()
                    WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                    WebSocketServer.shared.broadcastAudioDevices()
                    WebSocketServer.shared.broadcastStatus(includeQueue: false)
                    await MainActor.run {
                        MenuManager.shared.updateMenuState()
                        SettingsWindow.refreshIfVisible()
                    }
                }
            }
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
            WebSocketServer.shared.broadcastAudioDevices()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            WebSocketServer.shared.broadcastEvent(name: "room_acoustic_settings", data: RoomAcousticService.shared.statusDictionary())
            Task { @MainActor in
                MenuManager.shared.updateMenuState()
                SettingsWindow.refreshIfVisible()
            }
        }
        return true
    }

    internal func stopInternal(clearDevices: Bool = true) {
        lock.lock()
        pendingRendererFallbackWorkItem?.cancel()
        pendingRendererFallbackWorkItem = nil
        lock.unlock()

        scanTimer?.cancel()
        scanTimer = nil

        cleanupTimer?.cancel()
        cleanupTimer = nil

        if let source = readSource {
            udpSocketFD = -1
            readSource = nil
            source.cancel()
        } else if udpSocketFD >= 0 {
            close(udpSocketFD)
            udpSocketFD = -1
        }

        DispatchQueue.main.async { [weak self] in
            self?.netServiceBrowser?.stop()
            self?.netServiceBrowser = nil
            self?.netServiceDelegate = nil
            self?.sdmLinkNetServiceBrowser?.stop()
            self?.sdmLinkNetServiceBrowser = nil
            self?.sdmLinkNetServiceDelegate = nil
        }

        if clearDevices {
            if !isEnabled {
                lock.lock()
                discoveredRenderers.removeAll()
                lock.unlock()
            }
            SDMLinkTransportManager.shared.stopSession(sendEOS: true)
        }

        stopBluOSStatusMonitoring()
        NSLog("[DLNADiscovery] ⏹ DLNA discovery stopped and cleared.")
    }

    // MARK: - SDM-Link v1 Transport Toggle (DMR Direct :49153 vs UPnP HTTP Files)

    /// Controls whether dual-stack DMRs advertising `SDM-Link v1` use direct `:49153` (`UDP-ISO` / `TCP`)
    /// or fall back to standard UPnP `AVTransport` HTTP file streams (`.dff` / `.dsf` / `.wav`).
    public var isSDMLinkEnabled: Bool {
        if AppStorageProvider.shared.object(forKey: Self.sdmLinkEnabledDefaultsKey) == nil {
            return true
        }
        return AppStorageProvider.shared.bool(forKey: Self.sdmLinkEnabledDefaultsKey)
    }

    /// Returns all currently discovered dual-stack DMRs that advertise both `SDM-Link v1` and UPnP `AVTransport`.
    public var discoveredSDMLinkDMRs: [DiscoveredDLNARenderer] {
        getDiscoveredRenderers().filter { $0.hasSDMLinkCapability && $0.hasUPnPAVTransport }
    }

    public func setSDMLinkEnabled(_ enabled: Bool) {
        let previous = isSDMLinkEnabled
        AppStorageProvider.shared.set(enabled, forKey: Self.sdmLinkEnabledDefaultsKey)
        guard previous != enabled else { return }

        lock.withLock {
            resetSentStreamTrackingLocked()
        }
        PlaybackStateStore.shared.invalidateStatusCache()

        let currentRenderers = getDiscoveredRenderers()
        let activeDualStack: DiscoveredDLNARenderer? = {
            guard let active = getActiveRenderer(),
                  active.hasSDMLinkCapability && active.hasUPnPAVTransport else {
                return nil
            }
            return active
        }()

        NSLog(
            "[DLNADiscovery] ⚙️ SDM-Link v1 transport on DMRs set to %@ (active dual-stack DMR: %@)",
            enabled ? "ENABLED (:49153 direct)" : "DISABLED (UPnP HTTP .dff/.dsf/.wav files)",
            activeDualStack?.friendlyName ?? "none"
        )

        onDevicesChanged?(currentRenderers)

        if PlaybackRouter.shared.isTestingEnvironment {
            return
        }

        if activeDualStack != nil {
            let resumeAfterHandoff: @Sendable () -> Void = { [weak self] in
                Task.detached(priority: .userInitiated) {
                    await AudioEngineController.shared.suspendForDLNARouting()
                    let status = MusicBridge.shared.getPlayerStatus()
                    let isPinkNoise = RoomAcousticService.shared.isTestSignalPlaying
                    if status.isPlaying || isPinkNoise {
                        self?.play(forceStreamRefresh: true)
                    }
                    WebSocketServer.shared.broadcastAudioDevices()
                    WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                    WebSocketServer.shared.broadcastStatus(includeQueue: false)
                    await MainActor.run {
                        MenuManager.shared.updateMenuState()
                        SettingsWindow.refreshIfVisible()
                    }
                }
            }

            if !enabled {
                // Switching SDM-Link (:49153) -> UPnP HTTP files (.dff/.dsf/.wav):
                // Send 0-byte EOS and close :49153 first so ALSA hw: is released before SetAVTransportURI + Play.
                SDMLinkTransportManager.shared.stopSession(sendEOS: true) { _, _ in
                    resumeAfterHandoff()
                }
            } else {
                // Switching UPnP HTTP files -> SDM-Link (:49153):
                // Close live HTTP stream sockets and stop UPnP AVTransport first so ALSA hw: is released before :49153 handshake.
                if let active = activeDualStack {
                    refreshSDMLinkLiveCapabilitiesIfNeeded(for: active, force: true)
                }
                closeLiveStreamConnectionsForFormatSwitch()
                sendAVTransportAction(action: "Stop", bodyContent: "") { _, _ in
                    resumeAfterHandoff()
                }
            }
        } else {
            WebSocketServer.shared.broadcastAudioDevices()
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            Task { @MainActor in
                MenuManager.shared.updateMenuState()
                SettingsWindow.refreshIfVisible()
            }
        }
    }
}
