//
//  ExternalAmpTCPController+PowerLifecycle.swift
//  AMRMac
//
//  Smart Amplifier Power Lifecycle:
//  - Manual TCP Power ON / Standby control
//  - Auto-Wake on Playback Start with configurable warm-up countdown & cancellation
//  - Auto-Standby after configurable idle silence duration
//

import Foundation

extension ExternalAmpTCPController {

    // MARK: - Power Configuration Properties

    /// Automatically sends Power ON when playback starts while the amplifier is in Standby.
    public var isAutoWakeOnPlayEnabled: Bool {
        get { lock.withLock { _isAutoWakeOnPlayEnabled } }
        set {
            let changed = lock.withLock { () -> Bool in
                let prev = _isAutoWakeOnPlayEnabled
                _isAutoWakeOnPlayEnabled = newValue
                AppStorageProvider.shared.set(newValue, forKey: kAutoWakeKey)
                return prev != newValue
            }
            if changed {
                notifyStateChanged()
            }
        }
    }

    /// Warm-up wait duration in seconds (`0...60`) after waking the amplifier from Standby before starting audio.
    public var powerOnDelaySeconds: Int {
        get { lock.withLock { max(0, min(60, _powerOnDelaySeconds)) } }
        set {
            let clamped = max(0, min(60, newValue))
            let changed = lock.withLock { () -> Bool in
                let prev = _powerOnDelaySeconds
                _powerOnDelaySeconds = clamped
                AppStorageProvider.shared.set(clamped, forKey: kPowerOnDelayKey)
                return prev != clamped
            }
            if changed {
                notifyStateChanged()
            }
        }
    }

    /// Idle timeout in seconds (`0` = disabled, `1...7200`) before automatically placing the amplifier into Standby.
    public var idleStandbySeconds: Int {
        get { lock.withLock { max(0, min(7200, _idleStandbySeconds)) } }
        set {
            let clamped = max(0, min(7200, newValue))
            let (changed, shouldRearm): (Bool, Bool) = lock.withLock {
                let prev = _idleStandbySeconds
                _idleStandbySeconds = clamped
                AppStorageProvider.shared.set(clamped, forKey: kIdleStandbyKey)
                if clamped == 0 {
                    _idleSince = nil
                }
                return (prev != clamped, clamped > 0 && _idleSince != nil)
            }
            if clamped == 0 {
                queue.async { [weak self] in
                    self?.idleStandbyTimer?.cancel()
                    self?.idleStandbyTimer = nil
                }
            } else if shouldRearm {
                scheduleIdleStandbyTimerIfNeeded(resetStartTime: false)
            }
            if changed {
                notifyStateChanged()
            }
        }
    }

    /// Last known power state of the amplifier (`true` = ON, `false` = Standby, `nil` = not yet reported).
    public var isPoweredOn: Bool? {
        lock.withLock { _isPoweredOn }
    }

    /// True while AMR is waiting for the amplifier's soft-start / speaker protection relay warm-up countdown.
    public var isWarmingUp: Bool {
        lock.withLock {
            guard _isWarmingUp, let deadline = _warmupDeadline else { return false }
            return deadline.timeIntervalSinceNow > 0.02
        }
    }

    /// Remaining whole seconds of amplifier warm-up (`0` when not warming up).
    public var warmupRemainingSeconds: Int {
        lock.withLock {
            guard _isWarmingUp, let deadline = _warmupDeadline else { return 0 }
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0.02 else { return 0 }
            return max(1, Int(ceil(rem)))
        }
    }

    // MARK: - Manual & Programmatic Power Control

    /// Powers the amplifier ON (`true`), places it into Standby (`false`), or toggles when `nil`.
    @discardableResult
    public func setPower(_ powerOn: Bool? = nil, reason: String = "manual") -> Bool {
        let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let (active, prof, targetPower): (Bool, ExternalAmpProfile, Bool) = lock.withLock {
            _cachedVolumeLockedTo100 = lockedTo100
            let isAct = _isEnabled && lockedTo100 && !_host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let nextPower = powerOn ?? !(_isPoweredOn ?? true)
            if isAct {
                _isPoweredOn = nextPower
                lastPowerCommandTime = Date()
                _idleSince = nil
                if !nextPower {
                    _isWarmingUp = false
                    _warmupDeadline = nil
                    _warmupGeneration &+= 1
                }
            }
            return (isAct, _profile, nextPower)
        }
        guard active else { return false }

        NSLog("[ExternalAmpTCP] ⚡ Power command -> %@ (%@, reason=%@)", targetPower ? "ON" : "STANDBY", prof.displayName, reason)
        queue.async { [weak self] in
            guard let self else { return }
            self.idleStandbyTimer?.cancel()
            self.idleStandbyTimer = nil
            if !targetPower {
                self.warmupTickTimer?.cancel()
                self.warmupTickTimer = nil
            }
        }
        sendPowerCommand(targetPower, profile: prof)
        notifyStateChanged()
        return true
    }

    /// Cancels any active warm-up countdown (e.g. when the user presses Pause or Stop before warm-up completes).
    public func cancelPendingWarmupWait() {
        let wasWarming = lock.withLock { () -> Bool in
            let prev = _isWarmingUp
            _isWarmingUp = false
            _warmupDeadline = nil
            _warmupGeneration &+= 1
            return prev
        }
        if wasWarming {
            queue.async { [weak self] in
                self?.warmupTickTimer?.cancel()
                self?.warmupTickTimer = nil
            }
            notifyStateChanged()
            if !PlaybackRouter.shared.isTestingEnvironment {
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
        }
    }

    // MARK: - Auto-Wake Gate on Playback Start

    /// Ensures the amplifier is powered ON and warmed up before audio playback begins.
    /// Returns `false` ONLY if the user explicitly cancelled playback (Pause/Stop) during the warm-up countdown.
    public func ensurePoweredOnBeforePlayback() async -> Bool {
        let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let isTestEnv = PlaybackRouter.shared.isTestingEnvironment

        enum WakeDecision {
            case bypass
            case sendIdempotentWakeOnly(ExternalAmpProfile)
            case sendWakeImmediateZeroDelay(ExternalAmpProfile, Int)
            case waitWarmup(profile: ExternalAmpProfile, deadline: Date, generation: UInt64, sendPowerCmd: Bool)
        }

        let decision: WakeDecision = lock.withLock {
            _cachedVolumeLockedTo100 = lockedTo100
            _idleSince = nil
            let active = _isEnabled && lockedTo100 && !_host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard active, _isAutoWakeOnPlayEnabled else { return .bypass }
            if isTestEnv && !allowWarmupInTesting {
                return .bypass
            }

            // Already confirmed ON and not mid-warmup
            if _isPoweredOn == true && !_isWarmingUp {
                return .bypass
            }

            // Power state not yet reported (e.g. fresh connect to an already-running amp): send idempotent ON without blocking
            if _isPoweredOn == nil && !_isWarmingUp {
                lastPowerCommandTime = Date()
                return .sendIdempotentWakeOnly(_profile)
            }

            // Amplifier is known to be in Standby (_isPoweredOn == false) or already warming up!
            let durationSec = customWarmupDurationOverrideForTesting ?? Double(max(0, min(60, _powerOnDelaySeconds)))
            if durationSec <= 0.01 {
                _isPoweredOn = true
                _isWarmingUp = false
                _warmupDeadline = nil
                lastPowerCommandTime = Date()
                return .sendWakeImmediateZeroDelay(_profile, _currentVolume)
            }

            let now = Date()
            let shouldSendPower: Bool
            let deadline: Date
            if _isWarmingUp, let existing = _warmupDeadline, existing > now {
                shouldSendPower = false
                deadline = existing
            } else {
                shouldSendPower = true
                deadline = now.addingTimeInterval(durationSec)
                _isWarmingUp = true
                _warmupDeadline = deadline
                _warmupGeneration &+= 1
                lastPowerCommandTime = now
            }
            return .waitWarmup(
                profile: _profile,
                deadline: deadline,
                generation: _warmupGeneration,
                sendPowerCmd: shouldSendPower
            )
        }

        queue.async { [weak self] in
            self?.idleStandbyTimer?.cancel()
            self?.idleStandbyTimer = nil
        }

        switch decision {
        case .bypass:
            return true

        case .sendIdempotentWakeOnly(let prof):
            sendPowerCommand(true, profile: prof)
            return true

        case .sendWakeImmediateZeroDelay(let prof, let vol):
            sendPowerCommand(true, profile: prof)
            if vol > 0 {
                sendVolumeCommand(vol, profile: prof)
            }
            notifyStateChanged()
            return true

        case .waitWarmup(let prof, let deadline, let capturedGen, let sendPowerCmd):
            if sendPowerCmd {
                let totalSec = max(1, Int(ceil(deadline.timeIntervalSinceNow)))
                NSLog("[ExternalAmpTCP] ⏳ Auto-Wake on Play: powering ON %@ and waiting %ds warm-up...", prof.displayName, totalSec)
                sendPowerCommand(true, profile: prof)
                startWarmupTickTimer()
            }
            PlaybackStateStore.shared.invalidateStatusCache(optimisticState: "playing")
            notifyStateChanged()
            if !isTestEnv {
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }

            while true {
                if Task.isCancelled {
                    return false
                }
                let (stillValid, remaining) = lock.withLock { () -> (Bool, TimeInterval) in
                    let valid = _isWarmingUp && _warmupGeneration == capturedGen && _isEnabled && _cachedVolumeLockedTo100
                    let rem = (_warmupDeadline ?? .distantPast).timeIntervalSinceNow
                    return (valid, rem)
                }
                if !stillValid {
                    NSLog("[ExternalAmpTCP] ⏹ Warm-up wait cancelled before completion.")
                    return false
                }
                if remaining <= 0.01 {
                    break
                }
                let sleepNs = UInt64(min(0.1, max(0.02, remaining)) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
            }

            let postWakeSync: (completed: Bool, vol: Int, muted: Bool) = lock.withLock {
                guard _warmupGeneration == capturedGen else {
                    return (false, 0, false)
                }
                _isWarmingUp = false
                _warmupDeadline = nil
                _isPoweredOn = true
                lastPowerCommandTime = Date()
                return (true, _currentVolume, _isMuted)
            }
            guard postWakeSync.completed else { return false }

            queue.async { [weak self] in
                self?.warmupTickTimer?.cancel()
                self?.warmupTickTimer = nil
            }
            if !postWakeSync.muted && postWakeSync.vol > 0 {
                sendVolumeCommand(postWakeSync.vol, profile: prof)
            }
            sendQueryStatusIfConnected(profile: prof)
            notifyStateChanged()
            if !isTestEnv {
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
            NSLog("[ExternalAmpTCP] ✅ %@ warm-up complete — starting audio playback.", prof.displayName)
            return true
        }
    }

    private func startWarmupTickTimer() {
        queue.async { [weak self] in
            guard let self else { return }
            self.warmupTickTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(80))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let active = self.lock.withLock {
                    self._isWarmingUp && (self._warmupDeadline?.timeIntervalSinceNow ?? 0) > 0.02
                }
                if !active {
                    self.warmupTickTimer?.cancel()
                    self.warmupTickTimer = nil
                    return
                }
                self.notifyStateChanged()
                if !PlaybackRouter.shared.isTestingEnvironment {
                    WebSocketServer.shared.broadcastStatus(includeQueue: false)
                }
            }
            self.warmupTickTimer = timer
            timer.resume()
        }
    }

    // MARK: - Auto-Standby on Idle Silence

    /// Notifies the amplifier controller whether audio playback (or test signal / warm-up) is currently active.
    public func notifyPlaybackState(isPlaying: Bool) {
        if isPlaying {
            let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
            let (hadIdle, shouldFastReconnect, host, port) = lock.withLock { () -> (Bool, Bool, String, UInt16) in
                _cachedVolumeLockedTo100 = lockedTo100
                let transitionedToPlaying = !_wasPlaybackActive
                _wasPlaybackActive = true
                let prev = (_idleSince != nil)
                _idleSince = nil
                let active = _isEnabled && lockedTo100 && !_host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                // Only accelerate reconnect on an actual paused/stopped -> playing transition (never on routine 1s status
                // polls during ongoing playback, and never 0 ms after a disconnect where backoff was just scheduled!).
                let sinceDisconnect = Date().timeIntervalSince(_lastDisconnectAt)
                let needsReconnect = active && !_isConnected && _isReconnecting && transitionedToPlaying && sinceDisconnect >= 2.5
                return (prev, needsReconnect, _host, _port)
            }
            if hadIdle || shouldFastReconnect {
                queue.async { [weak self] in
                    guard let self else { return }
                    if hadIdle {
                        self.idleStandbyTimer?.cancel()
                        self.idleStandbyTimer = nil
                    }
                    if shouldFastReconnect && !self.lock.withLock({ self._isConnected }) {
                        self.triggerImmediateReconnectIfDisconnectedOnQueue(host: host, port: port, reason: "playback-started")
                    }
                }
            }
            return
        }

        lock.withLock {
            _wasPlaybackActive = false
        }
        scheduleIdleStandbyTimerIfNeeded(resetStartTime: false)
    }

    internal func scheduleIdleStandbyTimerIfNeeded(resetStartTime: Bool, customTimeoutForTesting: TimeInterval? = nil) {
        let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let delayToSchedule: TimeInterval? = lock.withLock {
            _cachedVolumeLockedTo100 = lockedTo100
            let active = _isEnabled && lockedTo100 && !_host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let configuredSec = customTimeoutForTesting ?? Double(_idleStandbySeconds)
            guard active, configuredSec > 0, _isPoweredOn != false, !_isWarmingUp else {
                _idleSince = nil
                return nil
            }
            let now = Date()
            if resetStartTime || _idleSince == nil {
                // Only reschedule timer when transitioning into idle (avoid resetting timer on every status poll!)
                let wasNil = (_idleSince == nil)
                _idleSince = now
                return (wasNil || resetStartTime || customTimeoutForTesting != nil) ? configuredSec : nil
            }
            return nil
        }

        guard let delay = delayToSchedule else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.idleStandbyTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + max(0.05, delay), leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in
                self?.handleIdleStandbyTimerFired()
            }
            self.idleStandbyTimer = timer
            timer.resume()
        }
    }

    private func handleIdleStandbyTimerFired() {
        idleStandbyTimer?.cancel()
        idleStandbyTimer = nil

        if RoomAcousticService.shared.isTestSignalPlaying {
            lock.withLock { _idleSince = nil }
            return
        }

        let isStillPausedOrStopped: Bool = PlaybackStateStore.shared.withLock {
            if PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isActivelyStagingInBuffer {
                return false
            }
            if PlaybackStateStore.shared.isUserPaused {
                return true
            }
            if let cached = PlaybackStateStore.shared.lastPlayerStatusCache?.status {
                return cached.playerState != "playing"
            }
            return true
        }
        guard isStillPausedOrStopped else {
            lock.withLock { _idleSince = nil }
            return
        }

        let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let shouldPowerOff: Bool = lock.withLock {
            _cachedVolumeLockedTo100 = lockedTo100
            let active = _isEnabled && lockedTo100 && !_host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard active, _idleStandbySeconds > 0, _isPoweredOn != false, !_isWarmingUp, _idleSince != nil else {
                return false
            }
            return true
        }
        guard shouldPowerOff else { return }

        _ = setPower(false, reason: "auto-idle-standby")
        if !PlaybackRouter.shared.isTestingEnvironment {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }
}
