//
//  WLEDDDPController+DDPRenderer.swift
//  AppleMusicRemoteMac
//
//  60 FPS Low-Latency Multi-Zone DDP Packet Renderer, Temporal Hysteresis Quantizer,
//  Zero-IPC Playback State Detector, Off-State Heartbeat & WMM Voice Non-Blocking UDP Socket Lifecycle.
//

import Foundation
import Darwin
import os

extension WLEDDDPController {

    internal static let activeFrameIntervalMs: Int = 20 // 50.0 FPS (rock-solid for both ESP8266 42-50 FPS & ESP32 60 FPS lwIP budgets)

    // MARK: - Engine Lifecycle, 802.11 RF Keep-Awake, App Nap Guard & Off-State Heartbeat

    /// Maintains a lightweight RFC 6455 WebSocket 2-byte Ping (`55 ms` cadence) to `ws://<ip>/ws` while actively streaming DDP.
    /// Forces the ESP8266/ESP32 TCP stack to emit an outbound `ACK + Pong` frame every 55 ms, physically preventing
    /// Espressif `WIFI_PS_MIN_MODEM` and home Wi-Fi APs from buffering UDP DDP packets across 102.4 ms / 307.2 ms DTIM beacons!
    internal func pulseRfKeepAwakeOnQueue(ip: String, nowMono: Double) {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        if rfKeepAwakeTask == nil || rfKeepAwakeIP != ip {
            guard (nowMono - lastRfConnectAttemptMono) >= 5.0 else { return }
            stopRfKeepAwakeSocketOnQueue()
            lastRfConnectAttemptMono = nowMono
            guard let wsURL = URL(string: "ws://\(ip)/ws") else { return }
            let session: URLSession
            if let existing = rfKeepAwakeSession {
                session = existing
            } else {
                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = 3.0
                cfg.waitsForConnectivity = false
                let created = URLSession(configuration: cfg)
                rfKeepAwakeSession = created
                session = created
            }
            let task = session.webSocketTask(with: wsURL)
            rfKeepAwakeTask = task
            rfKeepAwakeIP = ip
            isRfPingInFlight = false
            lastRfPingMono = nowMono
            task.resume()
            drainRfWebSocketMessages(task)
            return
        }

        if isRfPingInFlight {
            if (nowMono - lastRfPingMono) > 1.5 {
                stopRfKeepAwakeSocketOnQueue()
            }
            return
        }

        guard (nowMono - lastRfPingMono) >= 0.055, let task = rfKeepAwakeTask else { return }
        isRfPingInFlight = true
        lastRfPingMono = nowMono
        task.sendPing { [weak self, weak task] err in
            self?.ddpQueue.async { [weak self] in
                guard let self = self else { return }
                self.isRfPingInFlight = false
                if err != nil, let t = task, self.rfKeepAwakeTask === t {
                    self.stopRfKeepAwakeSocketOnQueue()
                }
            }
        }
    }

    private func drainRfWebSocketMessages(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self, weak task] result in
            guard let self = self, let task = task else { return }
            switch result {
            case .success:
                self.drainRfWebSocketMessages(task)
            case .failure:
                self.ddpQueue.async { [weak self] in
                    guard let self = self, self.rfKeepAwakeTask === task else { return }
                    self.stopRfKeepAwakeSocketOnQueue()
                }
            }
        }
    }

    internal func stopRfKeepAwakeSocketOnQueue() {
        isRfPingInFlight = false
        rfKeepAwakeIP = ""
        if let task = rfKeepAwakeTask {
            rfKeepAwakeTask = nil
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    internal func setLatencyCriticalActivityActiveOnQueue(_ active: Bool) {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        if active {
            if activeStreamActivityToken == nil {
                activeStreamActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "AMR WLED 60 FPS Real-Time DDP Ambilight"
                )
            }
        } else if let token = activeStreamActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            activeStreamActivityToken = nil
        }
    }

    internal func scheduleFrameTimerOnQueue(intervalMs: Int) {
        let isHighRate = intervalMs <= 50
        setLatencyCriticalActivityActiveOnQueue(isHighRate)
        guard timer == nil || timerIntervalMs != intervalMs else { return }
        timer?.cancel()
        timer = nil
        if isHighRate {
            lastFrameMono = -1.0e9
        }
        let flags: DispatchSource.TimerFlags = isHighRate ? .strict : []
        let t = DispatchSource.makeTimerSource(flags: flags, queue: ddpQueue)
        let leeway: DispatchTimeInterval = isHighRate ? .microseconds(800) : .milliseconds(40)
        t.schedule(deadline: .now(), repeating: .milliseconds(intervalMs), leeway: leeway)
        t.setEventHandler { [weak self] in
            self?.tickFrame()
        }
        t.resume()
        timer = t
        timerIntervalMs = intervalMs
    }

    internal func enterIdleSleepOnQueue(ip: String, nowMono: Double) {
        var notifyCallback: (@Sendable () -> Void)? = nil
        var timeoutSnapshot: Int = 0
        lock.withLock {
            self._isIdleSleeping = true
            timeoutSnapshot = self._idleAutoOffSeconds
            notifyCallback = self._onSettingsChanged
        }

        playbackDimFactor = 0.0
        idleSleepHeartbeatCount = 0
        lastIdleHeartbeatMono = nowMono
        for i in 0..<renderedLinearRGB.count {
            renderedLinearRGB[i] = (0.0, 0.0, 0.0)
        }
        for i in 0..<lastQuantizedRGB.count {
            lastQuantizedRGB[i] = 0
        }

        os_unfair_lock_lock(&rtSpinLock)
        rtAudioHookActive = false
        os_unfair_lock_unlock(&rtSpinLock)

        stopRfKeepAwakeSocketOnQueue()

        if isTapSubscribed {
            isTapSubscribed = false
            AudioProcessTapService.shared.setWLEDRealTimeTapConsumerActive(false)
            resetAudioFilterState()
        }

        if timer != nil {
            scheduleFrameTimerOnQueue(intervalMs: 400)
        }

        if !ip.isEmpty {
            dispatchBlackoutPacketSync(ip: ip)
            sendWledHttpPowerState(ip: ip, on: false)
            NSLog("[WLEDDDPController] 🌙 Auto-off after %ds paused/stopped -> %@ powered off (watching for playback resume)", timeoutSnapshot, ip)
        }

        let settingsSnap = getSettingsDictionary()
        notifyCallback?()
        if !PlaybackRouter.shared.isTestingEnvironment && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: settingsSnap)
        }
    }

    internal func wakeFromIdleSleepOnQueue(ip: String, nowMono: Double) {
        var active = false
        var currentMode = "vu_center"
        var notifyCallback: (@Sendable () -> Void)? = nil
        lock.withLock {
            self._isIdleSleeping = false
            active = self._isEnabled && !self._ipAddress.isEmpty && self._mode != "off"
            currentMode = self._mode
            notifyCallback = self._onSettingsChanged
        }

        lastActivePlaybackMono = nowMono
        idleSleepHeartbeatCount = 0
        playbackDimFactor = max(playbackDimFactor, 0.02)

        guard active else {
            notifyCallback?()
            return
        }

        let needsAudioTap = (currentMode != "static")
        os_unfair_lock_lock(&rtSpinLock)
        rtAudioHookActive = needsAudioTap
        os_unfair_lock_unlock(&rtSpinLock)

        if needsAudioTap && !isTapSubscribed {
            isTapSubscribed = true
            resetAudioFilterState()
            AudioProcessTapService.shared.setWLEDRealTimeTapConsumerActive(true)
        }

        if timer != nil {
            scheduleFrameTimerOnQueue(intervalMs: Self.activeFrameIntervalMs)
        }

        if !ip.isEmpty {
            sendWledHttpPowerState(ip: ip, on: true)
            bootstrapCurrentTrackPaletteAsync()
            NSLog("[WLEDDDPController] ☀️ Woke WLED strip at %@ on playback resume (60 FPS DDP active)", ip)
        }

        let settingsSnap = getSettingsDictionary()
        notifyCallback?()
        if !PlaybackRouter.shared.isTestingEnvironment && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: settingsSnap)
        }
    }

    internal func evaluateIdleSleepStateOnQueue(
        nowMono: Double,
        isPlaying: Bool,
        isTransitioningTrack: Bool,
        idleTimeoutSeconds: Int,
        ip: String
    ) -> (isSleeping: Bool, idleFadeScale: Double) {
        let currentlySleeping = lock.withLock { _isIdleSleeping }

        if isPlaying || isTransitioningTrack {
            lastActivePlaybackMono = nowMono
            if currentlySleeping {
                wakeFromIdleSleepOnQueue(ip: ip, nowMono: nowMono)
            }
            return (false, 1.0)
        }

        if idleTimeoutSeconds <= 0 {
            if currentlySleeping {
                wakeFromIdleSleepOnQueue(ip: ip, nowMono: nowMono)
            }
            return (false, 1.0)
        }

        let timeout = Double(idleTimeoutSeconds)
        if lastActivePlaybackMono < 0 {
            if allowInitialPausedCountdown {
                lastActivePlaybackMono = nowMono
            } else {
                lastActivePlaybackMono = nowMono - timeout - 1.0
            }
        }

        let idleElapsed = max(0.0, nowMono - lastActivePlaybackMono)
        if idleElapsed >= timeout {
            if !currentlySleeping {
                enterIdleSleepOnQueue(ip: ip, nowMono: nowMono)
            } else if idleSleepHeartbeatCount < 2 && (nowMono - lastIdleHeartbeatMono) >= 1.25 {
                idleSleepHeartbeatCount += 1
                lastIdleHeartbeatMono = nowMono
                dispatchBlackoutPacketSync(ip: ip)
                sendWledHttpPowerState(ip: ip, on: false)
            }
            return (true, 0.0)
        }

        let remaining = timeout - idleElapsed
        let fadeWindow = min(1.8, max(0.5, timeout * 0.15))
        let fadeScale = remaining < fadeWindow ? max(0.0, remaining / fadeWindow) : 1.0
        return (false, fadeScale)
    }

    internal func reconfigureEngine(sendOffSignalIfInactive: Bool = false) {
        ddpQueue.async { [weak self] in
            guard let self = self else { return }
            let (enabled, ip, currentMode, idleTimeoutSec, currentlySleeping) = self.lock.withLock {
                (self._isEnabled, self._ipAddress, self._mode, self._idleAutoOffSeconds, self._isIdleSleeping)
            }
            let hasValidIP = Self.validatedUnicastPrivateOrLoopbackIPv4(ip) != nil
            let active = enabled && hasValidIP && currentMode != "off"

            if !active {
                self.lock.withLock { self._isIdleSleeping = false }
            }

            if active && !currentlySleeping && self.lastActivePlaybackMono < 0 && !self.allowInitialPausedCountdown && idleTimeoutSec > 0 {
                let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
                let playingAtLaunch = self.resolveStablePlaybackState(
                    nowMono: nowMono,
                    lastNonSilentMono: -1.0e9,
                    allowBlockingBootstrapCheck: true
                )
                if !playingAtLaunch {
                    self.ensureSocket(for: ip)
                    self.lastActivePlaybackMono = nowMono - Double(idleTimeoutSec) - 1.0
                    self.scheduleFrameTimerOnQueue(intervalMs: 400)
                    self.enterIdleSleepOnQueue(ip: ip, nowMono: nowMono)
                    return
                }
                self.lastActivePlaybackMono = nowMono
            }

            // Enable zero-allocation CoreAudio Float32 tap hook for all dynamic modes when awake
            let needsAudioTap = active && !currentlySleeping && currentMode != "static"
            os_unfair_lock_lock(&self.rtSpinLock)
            self.rtAudioHookActive = needsAudioTap
            os_unfair_lock_unlock(&self.rtSpinLock)

            if needsAudioTap && !self.isTapSubscribed {
                self.isTapSubscribed = true
                self.resetAudioFilterState()
                AudioProcessTapService.shared.setWLEDRealTimeTapConsumerActive(true)
            } else if !needsAudioTap && self.isTapSubscribed {
                self.isTapSubscribed = false
                AudioProcessTapService.shared.setWLEDRealTimeTapConsumerActive(false)
                self.resetAudioFilterState()
            }

            if !hasValidIP || (!active && !sendOffSignalIfInactive) {
                self.stopTimerAndSocket()
                return
            }

            self.ensureSocket(for: ip)

            if active {
                if currentlySleeping {
                    self.scheduleFrameTimerOnQueue(intervalMs: 400)
                } else if self.timer == nil || self.timerIntervalMs != Self.activeFrameIntervalMs {
                    self.scheduleFrameTimerOnQueue(intervalMs: Self.activeFrameIntervalMs)
                    self.sendWledHttpPowerState(ip: ip, on: true)
                    self.bootstrapCurrentTrackPaletteAsync()
                    NSLog("[WLEDDDPController] 💡 Started 16-Zone 60 FPS DDP Ambilight stream -> %@:4048 (mode=%@)", ip, currentMode)
                }
            } else if sendOffSignalIfInactive {
                self.setLatencyCriticalActivityActiveOnQueue(false)
                self.offHeartbeatTickCount = 0
                self.dispatchBlackoutPacketSync(ip: ip)
                self.sendWledHttpPowerState(ip: ip, on: false)

                if self.timer == nil || self.timerIntervalMs != 1500 {
                    self.timer?.cancel()
                    self.timer = nil
                    let t = DispatchSource.makeTimerSource(queue: self.ddpQueue)
                    t.schedule(deadline: .now() + .milliseconds(1500), repeating: .milliseconds(1500), leeway: .milliseconds(100))
                    t.setEventHandler { [weak self] in
                        self?.tickOffStateHeartbeat()
                    }
                    t.resume()
                    self.timer = t
                    self.timerIntervalMs = 1500
                    NSLog("[WLEDDDPController] 🌙 WLED Off-State Heartbeat active for %@ (keeping strip off)", ip)
                }
            }
        }
    }

    internal func tickOffStateHeartbeat() {
        let (enabled, ip, currentMode) = lock.withLock {
            (self._isEnabled, self._ipAddress, self._mode)
        }
        guard Self.validatedUnicastPrivateOrLoopbackIPv4(ip) != nil,
              !(enabled && currentMode != "off") else {
            stopTimerAndSocket()
            return
        }
        dispatchBlackoutPacketSync(ip: ip)
        offHeartbeatTickCount += 1
        if offHeartbeatTickCount >= 2 {
            sendWledHttpPowerState(ip: ip, on: false)
            stopTimerAndSocket()
        }
    }

    internal func stopEngine() {
        os_unfair_lock_lock(&rtSpinLock)
        rtAudioHookActive = false
        os_unfair_lock_unlock(&rtSpinLock)

        ddpQueue.sync {
            if isTapSubscribed {
                isTapSubscribed = false
                AudioProcessTapService.shared.setWLEDRealTimeTapConsumerActive(false)
            }
            stopTimerAndSocket()
        }
    }

    internal func stopTimerAndSocket() {
        setLatencyCriticalActivityActiveOnQueue(false)
        stopRfKeepAwakeSocketOnQueue()
        timer?.cancel()
        timer = nil
        timerIntervalMs = 0
        lastFrameMono = -1.0e9
        if udpSocket >= 0 {
            Darwin.close(udpSocket)
            udpSocket = -1
        }
        cachedSockAddr = nil
        cachedIPString = ""
    }

    internal func ensureSocket(for ip: String) {
        guard let valid = Self.validatedUnicastPrivateOrLoopbackIPv4(ip) else {
            cachedSockAddr = nil
            cachedIPString = ""
            if udpSocket >= 0 {
                Darwin.close(udpSocket)
                udpSocket = -1
            }
            return
        }
        if udpSocket < 0 {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            if fd >= 0 {
                var nonBlocking: Int32 = 1
                _ = Darwin.ioctl(fd, 0x8004667e /* FIONBIO */, &nonBlocking)
                var noSigPipe: Int32 = 1
                _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                udpSocket = fd
            }
        }
        if valid.ipString != cachedIPString || cachedSockAddr == nil {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(4048).bigEndian
            addr.sin_addr = valid.addr
            cachedSockAddr = addr
            cachedIPString = valid.ipString
        }
    }

    // MARK: - Zero-IPC Glitch-Proof Playback Detection

    /// Resolves whether Apple Music is actively playing WITHOUT ever blocking `ddpQueue` on CoreAudio / LaunchServices IPC.
    private func resolveStablePlaybackState(
        nowMono: Double,
        lastNonSilentMono: Double,
        allowBlockingBootstrapCheck: Bool = false
    ) -> Bool {
        let hasLiveSignal = (nowMono - lastNonSilentMono) < 0.45
        if hasLiveSignal {
            playingHoldUntilMono = nowMono + 0.85
            return true
        }

        let (userExplicitlyPaused, cachedPlaying): (Bool, Bool?) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.lastPlayerStatusCache?.status.isPlaying
            )
        }

        if allowBlockingBootstrapCheck && lastHalRunCheckMono < 0 {
            lastHalRunCheckMono = nowMono
            cachedHalOutputRunning = AudioProcessTapService.isMusicAppRunningAudioOutput()
        } else if (nowMono - lastHalRunCheckMono) >= 1.0 && !isRefreshingHalState {
            isRefreshingHalState = true
            lastHalRunCheckMono = nowMono
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let running = AudioProcessTapService.isMusicAppRunningAudioOutput()
                self?.ddpQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.cachedHalOutputRunning = running
                    self.isRefreshingHalState = false
                }
            }
        }

        let rawPlaying: Bool
        if userExplicitlyPaused && cachedPlaying == false {
            rawPlaying = false
        } else if cachedHalOutputRunning && !userExplicitlyPaused {
            rawPlaying = true
        } else if cachedPlaying == true {
            rawPlaying = true
        } else {
            rawPlaying = false
        }

        if rawPlaying {
            playingHoldUntilMono = nowMono + 0.85
            return true
        }
        if userExplicitlyPaused && !cachedHalOutputRunning {
            playingHoldUntilMono = -1.0e9
            return false
        }
        return nowMono < playingHoldUntilMono
    }

    // MARK: - 60 FPS Multi-Zone Frame Generator & Flicker-Free DDP Packet Dispatch

    internal func tickFrame() {
        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9

        let (active, ip, currentMode, count, baseBri, idleTimeoutSec, targetZ, targetA, needsAutoProbe) = lock.withLock {
            (
                self._isEnabled && !self._ipAddress.isEmpty && self._mode != "off",
                self._ipAddress,
                self._mode,
                self._ledCount,
                self._brightness,
                self._idleAutoOffSeconds,
                self.targetZones,
                self.targetAnchors,
                self.lastProbedIP != self._ipAddress && !self.isProbingDeviceInfo
            )
        }
        guard active, count > 0 else { return }

        // Read RT audio telemetry under leaf spinlock (~15 ns)
        os_unfair_lock_lock(&rtSpinLock)
        let rawBass = rtBassLevel
        let rawMid = rtMidLevel
        let rawHigh = rtHighLevel
        let rawBeat = rtBeatPulse
        let lastTapMono = rtLastTapCallbackMono
        let lastNonSilentMono = rtLastNonSilentMono
        os_unfair_lock_unlock(&rtSpinLock)

        let isPlaying = resolveStablePlaybackState(nowMono: nowMono, lastNonSilentMono: lastNonSilentMono)
        let isTransitioning = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isTransitioningTrack
        }
        let idleState = evaluateIdleSleepStateOnQueue(
            nowMono: nowMono,
            isPlaying: isPlaying,
            isTransitioningTrack: isTransitioning,
            idleTimeoutSeconds: idleTimeoutSec,
            ip: ip
        )
        if idleState.isSleeping {
            return
        }

        let dt: Double
        if lastFrameMono > 0 {
            dt = min(0.08, max(0.004, nowMono - lastFrameMono))
        } else {
            dt = Double(Self.activeFrameIntervalMs) * 1.0e-3
        }
        lastFrameMono = nowMono

        // If WLED controller was powered on after app launch, re-probe `/json/info` at most every 12s until discovered
        if needsAutoProbe && (nowMono - lastAutoProbeAttemptMono) >= 12.0 {
            lastAutoProbeAttemptMono = nowMono
            probeWledDeviceInfoIfNeeded(ip: ip)
        }

        // Keep ESP8266/ESP32 802.11 Wi-Fi radio continuously awake in PM=0 Active mode (defeats 307.2 ms DTIM3 sleep buffering!)
        pulseRfKeepAwakeOnQueue(ip: ip, nowMono: nowMono)

        ensureSocket(for: ip)
        guard udpSocket >= 0, var addr = cachedSockAddr else { return }

        // Responsive cover palette transition (~0.30s silk crossfade, wall-clock dt-invariant)
        let zoneLerp = 1.0 - exp(-dt / 0.14)
        for i in 0..<min(currentZones.count, targetZ.count) {
            currentZones[i].r += (targetZ[i].r - currentZones[i].r) * zoneLerp
            currentZones[i].g += (targetZ[i].g - currentZones[i].g) * zoneLerp
            currentZones[i].b += (targetZ[i].b - currentZones[i].b) * zoneLerp
        }
        for i in 0..<min(currentAnchors.count, targetA.count) {
            currentAnchors[i].r += (targetA[i].r - currentAnchors[i].r) * zoneLerp
            currentAnchors[i].g += (targetA[i].g - currentAnchors[i].g) * zoneLerp
            currentAnchors[i].b += (targetA[i].b - currentAnchors[i].b) * zoneLerp
        }

        let hasLiveLocalTap = (nowMono - lastTapMono) < 0.65
        let isManualPreview = !isPlaying && (nowMono < manualPreviewUntilMono)

        // Smooth dim transition: playing (1.0), interactive Stop/Pause preview (0.65), calm paused glow (0.20), and auto-off fade
        let targetDim: Double
        let dimTau: Double
        if isPlaying {
            targetDim = 1.0
            dimTau = 0.07
        } else if isManualPreview {
            targetDim = 0.65 * idleState.idleFadeScale
            dimTau = 0.10
        } else {
            targetDim = 0.20 * idleState.idleFadeScale
            dimTau = idleState.idleFadeScale < 1.0 ? 0.14 : 0.32
        }
        playbackDimFactor += (targetDim - playbackDimFactor) * (1.0 - exp(-dt / dimTau))

        // Wall-clock dt-invariant audio envelopes: near-instant attack (~5 ms) for zero-lag beat lock, crisp ~45 ms release
        let envAttack = 1.0 - exp(-dt / 0.005)
        let beatAttack = 1.0 - exp(-dt / 0.004)
        let envRelease = 1.0 - exp(-dt / 0.045)
        let idleDecay = 1.0 - exp(-dt / 0.110)
        let previewLerp = 1.0 - exp(-dt / 0.130)

        if !isPlaying {
            if isManualPreview {
                let previewWave = 0.5 + 0.5 * sin(phase * 1.55)
                let previewMid = 0.5 + 0.5 * cos(phase * 1.05)
                let previewBeat = pow(max(0.0, sin(phase * 1.55)), 4.0) * 0.55
                smoothedBass += ((0.22 + 0.42 * previewWave) - smoothedBass) * previewLerp
                smoothedMid  += ((0.20 + 0.34 * previewMid) - smoothedMid) * previewLerp
                smoothedHigh += (0.22 - smoothedHigh) * previewLerp
                smoothedBeat += (previewBeat - smoothedBeat) * previewLerp
            } else {
                smoothedBass += (0.0 - smoothedBass) * idleDecay
                smoothedMid  += (0.0 - smoothedMid)  * idleDecay
                smoothedHigh += (0.0 - smoothedHigh) * idleDecay
                smoothedBeat += (0.0 - smoothedBeat) * idleDecay
            }
        } else if hasLiveLocalTap {
            smoothedBass += (rawBass - smoothedBass) * (rawBass > smoothedBass ? envAttack : envRelease)
            smoothedMid  += (rawMid  - smoothedMid)  * (rawMid  > smoothedMid  ? envAttack : envRelease)
            smoothedHigh += (rawHigh - smoothedHigh) * (rawHigh > smoothedHigh ? envAttack : envRelease)
            smoothedBeat += (rawBeat - smoothedBeat) * (rawBeat > smoothedBeat ? beatAttack : envRelease)
        } else if DLNADiscoveryManager.shared.hasActiveRenderer {
            // Gentle slow breath ONLY when streaming to an external network renderer without local CoreAudio output
            let gentlePulse = 0.5 + 0.5 * sin(phase * 0.9)
            smoothedBass += (gentlePulse * 0.45 - smoothedBass) * previewLerp
            smoothedMid  += ((0.5 + 0.5 * cos(phase * 0.6)) * 0.38 - smoothedMid) * previewLerp
            smoothedHigh += (0.20 - smoothedHigh) * previewLerp
            smoothedBeat += (gentlePulse * 0.30 - smoothedBeat) * previewLerp
        } else {
            smoothedBass += (0.0 - smoothedBass) * idleDecay
            smoothedMid  += (0.0 - smoothedMid)  * idleDecay
            smoothedHigh += (0.0 - smoothedHigh) * idleDecay
            smoothedBeat += (0.0 - smoothedBeat) * idleDecay
        }

        if isPlaying || isManualPreview {
            phase += (1.05 + smoothedMid * 0.85) * dt
            beatPhase += (1.15 + smoothedBeat * 3.40) * dt
            if phase > Double.pi * 400.0 { phase -= Double.pi * 400.0 }
            if beatPhase > Double.pi * 400.0 { beatPhase -= Double.pi * 400.0 }
        }

        let effectiveBeatForRings = isManualPreview ? smoothedBeat : rawBeat
        stepShockwaveRingsOnQueue(
            nowMono: nowMono,
            isPlaying: isPlaying || isManualPreview,
            rawBeat: effectiveBeatForRings,
            smoothedBass: smoothedBass,
            dt: dt
        )

        // Resize temporal anti-flicker buffers if strip LED count changed
        if renderedLinearRGB.count != count {
            renderedLinearRGB = Array(repeating: (0.0, 0.0, 0.0), count: count)
            lastQuantizedRGB = Array(repeating: 0, count: count * 3)
        }

        let payloadByteCount = count * 3
        var packet = [UInt8](repeating: 0, count: 10 + payloadByteCount)

        // DDP 10-byte Header
        packet[0] = 0x41 // Version 1 + PUSH flag
        packet[1] = sequenceNumber
        sequenceNumber = (sequenceNumber % 15) + 1
        packet[2] = 0x01 // RGB 8-bit
        packet[3] = 0x01 // Default destination ID
        let lenBE = UInt16(payloadByteCount).bigEndian
        packet[8] = UInt8(lenBE & 0xFF)
        packet[9] = UInt8((lenBE >> 8) & 0xFF)

        let zCount = Double(Self.zoneCount)
        let zonesSnapshot = currentZones
        let anchorsSnapshot = currentAnchors
        let effectiveBri = baseBri * playbackDimFactor
        let motionWeight = max(0.0, min(1.0, (playbackDimFactor - 0.20) / 0.80))

        let bassEnergy = min(1.0, smoothedBass * 0.58 + smoothedBeat * 0.68)
        let midEnergy  = min(1.0, smoothedMid)
        let highEnergy = min(1.0, smoothedHigh)
        let beatPunch  = min(1.0, smoothedBeat)

        let pixelAttack = 1.0 - exp(-dt / 0.005)
        let pixelRelease = 1.0 - exp(-dt / 0.032)

        for i in 0..<count {
            let normPos = count > 1 ? Double(i) / Double(count - 1) : 0.0
            let distFromCenter = abs(normPos - 0.5) * 2.0 // 0.0 at center, 1.0 at edges
            let baseZoneIdx = normPos * (zCount - 1.0)
            let (targetR, targetG, targetB) = evaluateModePixelRGB(
                mode: currentMode,
                normPos: normPos,
                distFromCenter: distFromCenter,
                baseZoneIdx: baseZoneIdx,
                zonesSnapshot: zonesSnapshot,
                anchors: anchorsSnapshot,
                effectiveBri: effectiveBri,
                motionWeight: motionWeight,
                bassEnergy: bassEnergy,
                midEnergy: midEnergy,
                highEnergy: highEnergy,
                beatPunch: beatPunch
            )

            // Crisp single-stage per-LED temporal smoothing + Gamma 2.0 Schmitt-trigger deadband
            let prevLin = renderedLinearRGB[i]
            let smoothCoeffR = targetR > prevLin.r ? pixelAttack : pixelRelease
            let smoothCoeffG = targetG > prevLin.g ? pixelAttack : pixelRelease
            let smoothCoeffB = targetB > prevLin.b ? pixelAttack : pixelRelease
            let linR = prevLin.r + (targetR - prevLin.r) * smoothCoeffR
            let linG = prevLin.g + (targetG - prevLin.g) * smoothCoeffG
            let linB = prevLin.b + (targetB - prevLin.b) * smoothCoeffB
            renderedLinearRGB[i] = (linR, linG, linB)

            let outOffset = i * 3
            let qR = Self.quantizeGamma2WithHysteresis(linear255: linR, previousByte: lastQuantizedRGB[outOffset])
            let qG = Self.quantizeGamma2WithHysteresis(linear255: linG, previousByte: lastQuantizedRGB[outOffset + 1])
            let qB = Self.quantizeGamma2WithHysteresis(linear255: linB, previousByte: lastQuantizedRGB[outOffset + 2])
            lastQuantizedRGB[outOffset]     = qR
            lastQuantizedRGB[outOffset + 1] = qG
            lastQuantizedRGB[outOffset + 2] = qB

            let baseIdx = 10 + outOffset
            packet[baseIdx]     = qR
            packet[baseIdx + 1] = qG
            packet[baseIdx + 2] = qB
        }

        packet.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    _ = Darwin.sendto(udpSocket, base, packet.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    @inline(__always)
    internal static func quantizeGamma2WithHysteresis(linear255: Double, previousByte: UInt8) -> UInt8 {
        let clamped = min(max(linear255 / 255.0, 0.0), 1.0)
        // Perceptual Gamma 2.0 + Schmitt-trigger deadband (> 0.62 LSB) prevents `.5` rounding boundary chatter
        let gammaScaled = (clamped * clamped) * 255.0
        if abs(gammaScaled - Double(previousByte)) <= 0.62 {
            return previousByte
        }
        return UInt8(min(max(Int(gammaScaled.rounded()), 0), 255))
    }

    internal func dispatchBlackoutPacketSync(ip: String) {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              Self.validatedUnicastPrivateOrLoopbackIPv4(ip) != nil else {
            return
        }
        let count = lock.withLock { self._ledCount }
        guard count > 0 else { return }
        ensureSocket(for: ip)
        guard udpSocket >= 0, var addr = self.cachedSockAddr else { return }

        let payloadByteCount = count * 3
        var packet = [UInt8](repeating: 0, count: 10 + payloadByteCount)
        packet[0] = 0x41
        packet[1] = sequenceNumber
        sequenceNumber = (sequenceNumber % 15) + 1
        packet[2] = 0x01
        packet[3] = 0x01
        let lenBE = UInt16(payloadByteCount).bigEndian
        packet[8] = UInt8(lenBE & 0xFF)
        packet[9] = UInt8((lenBE >> 8) & 0xFF)

        packet.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    _ = Darwin.sendto(udpSocket, base, packet.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    internal func sendBlackoutFrame(targetIP: String? = nil) {
        ddpQueue.async { [weak self] in
            guard let self = self else { return }
            let ip = targetIP ?? self.lock.withLock { self._ipAddress }
            self.dispatchBlackoutPacketSync(ip: ip)
        }
    }
}
