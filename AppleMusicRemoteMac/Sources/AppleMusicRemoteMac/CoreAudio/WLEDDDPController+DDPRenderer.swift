//
//  WLEDDDPController+DDPRenderer.swift
//  AppleMusicRemoteMac
//
//  Low-Latency Multi-Zone WLED Native DRGB Packet Renderer (~36 FPS / 28 ms),
//  Temporal Hysteresis Quantizer, Delta-Skip Keepalive & Non-Blocking UDP Socket Lifecycle.
//

import Foundation
import Darwin
import os

extension WLEDDDPController {

    // 28 ms (~35.7 FPS) matches WLED's hardware strip budget (`hw.led.fps = 42`) with zero queue buildup or packet loss
    internal static let activeFrameIntervalMs: Int = 28
    // Low-power paused glow cadence (releases `.latencyCritical` & `.strict` timer while refreshing 2s DRGB timeout)
    internal static let pausedGlowFrameIntervalMs: Int = 250
    internal static let pausedFadeFrameIntervalMs: Int = 90

    // MARK: - Engine Lifecycle, App Nap Guard & Off-State Heartbeat

    internal func setLatencyCriticalActivityActiveOnQueue(_ active: Bool) {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        if active {
            if activeStreamActivityToken == nil {
                activeStreamActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "AMR WLED Real-Time DRGB Ambilight"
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

        lastSentRGBPayload.removeAll(keepingCapacity: true)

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
            let portSnap = lock.withLock { self._udpPort }
            sendWledHttpPowerState(ip: ip, on: true)
            bootstrapCurrentTrackPaletteAsync()
            NSLog("[WLEDDDPController] ☀️ Woke WLED strip at %@:%u on playback resume (DRGB Realtime active)", ip, portSnap)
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
            let (enabled, ip, udpPort, currentMode, idleTimeoutSec, currentlySleeping) = self.lock.withLock {
                (self._isEnabled, self._ipAddress, self._udpPort, self._mode, self._idleAutoOffSeconds, self._isIdleSleeping)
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
                    self.ensureSocket(for: ip, port: udpPort)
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

            self.ensureSocket(for: ip, port: udpPort)

            if active {
                if currentlySleeping {
                    self.scheduleFrameTimerOnQueue(intervalMs: 400)
                } else if self.timer == nil || self.timerIntervalMs != Self.activeFrameIntervalMs {
                    self.scheduleFrameTimerOnQueue(intervalMs: Self.activeFrameIntervalMs)
                    self.sendWledHttpPowerState(ip: ip, on: true)
                    self.bootstrapCurrentTrackPaletteAsync()
                    NSLog("[WLEDDDPController] 💡 Started 16-Zone DRGB Realtime Ambilight stream -> %@:%u (mode=%@, interval=%dms)", ip, udpPort, currentMode, Self.activeFrameIntervalMs)
                }
            } else if sendOffSignalIfInactive {
                self.setLatencyCriticalActivityActiveOnQueue(false)
                self.dispatchBlackoutPacketSync(ip: ip)
                self.sendWledHttpPowerState(ip: ip, on: false)
                self.stopTimerAndSocket()
                NSLog("[WLEDDDPController] 🌙 WLED powered off cleanly -> %@", ip)
            }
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
        timer?.cancel()
        timer = nil
        timerIntervalMs = 0
        lastFrameMono = -1.0e9
        lastSentRGBPayload.removeAll(keepingCapacity: false)
        if udpSocket >= 0 {
            Darwin.close(udpSocket)
            udpSocket = -1
        }
        cachedSockAddr = nil
        cachedIPString = ""
        cachedUDPPort = 0
    }

    internal func ensureSocket(for ip: String, port: UInt16 = 21324) {
        guard let valid = Self.validatedUnicastPrivateOrLoopbackIPv4(ip) else {
            cachedSockAddr = nil
            cachedIPString = ""
            cachedUDPPort = 0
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
        let targetPort: UInt16 = port > 0 ? port : 21324
        if valid.ipString != cachedIPString || targetPort != cachedUDPPort || cachedSockAddr == nil {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = targetPort.bigEndian
            addr.sin_addr = valid.addr
            cachedSockAddr = addr
            cachedIPString = valid.ipString
            cachedUDPPort = targetPort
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

        let halCheckIntervalSec: Double = (cachedPlaying == true) ? 1.0 : 3.0
        if allowBlockingBootstrapCheck && lastHalRunCheckMono < 0 {
            lastHalRunCheckMono = nowMono
            cachedHalOutputRunning = AudioProcessTapService.isMusicAppRunningAudioOutput()
        } else if (nowMono - lastHalRunCheckMono) >= halCheckIntervalSec && !isRefreshingHalState {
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

    // MARK: - Low-Latency Multi-Zone Frame Generator & Native DRGB Packet Dispatch

    internal static func buildDRGBPacket(rgbPayload: [UInt8], timeoutSeconds: UInt8 = 2) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 2 + rgbPayload.count)
        packet[0] = 0x02 // WLED Native Realtime DRGB protocol (zero AsyncUDP contention on ESP32/ESP8266)
        packet[1] = timeoutSeconds
        if !rgbPayload.isEmpty {
            packet.replaceSubrange(2..<(2 + rgbPayload.count), with: rgbPayload)
        }
        return packet
    }

    internal func tickFrame() {
        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9

        let (active, ip, udpPort, currentMode, count, baseBri, idleTimeoutSec, targetZ, targetA, needsAutoProbe) = lock.withLock {
            (
                self._isEnabled && !self._ipAddress.isEmpty && self._mode != "off",
                self._ipAddress,
                self._udpPort,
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

        ensureSocket(for: ip, port: udpPort)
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

        if isPlaying || isManualPreview || isTransitioning {
            pausedIdleSinceMono = -1.0e9
            if timer != nil && timerIntervalMs != Self.activeFrameIntervalMs {
                scheduleFrameTimerOnQueue(intervalMs: Self.activeFrameIntervalMs)
            }
        } else {
            if pausedIdleSinceMono < 0 {
                pausedIdleSinceMono = nowMono
            } else if (nowMono - pausedIdleSinceMono) >= 1.8 && timer != nil {
                let desiredPausedInterval = idleState.idleFadeScale < 0.999
                    ? Self.pausedFadeFrameIntervalMs
                    : Self.pausedGlowFrameIntervalMs
                if timerIntervalMs != desiredPausedInterval {
                    scheduleFrameTimerOnQueue(intervalMs: desiredPausedInterval)
                }
            }
        }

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
            lastSentRGBPayload.removeAll(keepingCapacity: true)
        }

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
        }

        // Delta-Skip Keepalive: when quantized RGB bytes are identical (static/paused glow), refresh WLED's 2s lock only every 0.75s
        if lastSentRGBPayload == lastQuantizedRGB && (nowMono - lastUdpSendMono) < 0.75 {
            return
        }
        lastSentRGBPayload = lastQuantizedRGB
        lastUdpSendMono = nowMono

        let packet = Self.buildDRGBPacket(rgbPayload: lastQuantizedRGB, timeoutSeconds: 2)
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
        let (count, udpPort) = lock.withLock { (self._ledCount, self._udpPort) }
        guard count > 0 else { return }
        ensureSocket(for: ip, port: udpPort)
        guard udpSocket >= 0, var addr = self.cachedSockAddr else { return }

        lastSentRGBPayload.removeAll(keepingCapacity: true)
        let packet = Self.buildDRGBPacket(rgbPayload: [UInt8](repeating: 0, count: count * 3), timeoutSeconds: 1)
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
