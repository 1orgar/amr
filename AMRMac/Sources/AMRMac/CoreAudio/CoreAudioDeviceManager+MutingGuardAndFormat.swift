//
//  CoreAudioDeviceManager+MutingGuardAndFormat.swift
//  AMRMac
//
//  Generation-Safe DAC Muting Guard (Click-Free Relay Switching),
//  Stream Physical Bit-Depth Configuration & Hardware Output Volume
//

import Foundation
import CoreAudio
import Darwin

extension CoreAudioDeviceManager {

    // MARK: - DAC Muting Guard Implementation (Click-Free Relay Switching)

    /// Executes a deterministic DAC Muting Guard cycle around a custom format-switch closure (used in live switching & unit tests).
    public func performClickFreeSwitchCycle(
        deviceID: AudioDeviceID = 0,
        fromRate: Double,
        toRate: Double,
        isExternalDAC: Bool = false,
        isTargetingDefaultOutput: Bool = false,
        didSuspendPassiveTap: Bool = false,
        targetBitDepth: Int? = nil,
        switchOperation: () -> Void,
        completion: (() -> Void)? = nil
    ) {
        let needsSwitch = abs(fromRate - toRate) >= 0.5
        let isCrossGrid = Self.isCrossClockGridSwitch(fromRate: fromRate, toRate: toRate)
        guard isMutingGuardEnabled && needsSwitch else {
            switchOperation()
            completion?()
            return
        }
        let guardMs = mutingGuardDurationMs
        let generation = engageMutingGuardPreSwitch(
            deviceID: deviceID,
            durationMs: guardMs,
            fromRate: fromRate,
            toRate: toRate,
            isExternalDAC: isExternalDAC,
            isCrossGrid: isCrossGrid,
            needsRateSwitch: needsSwitch,
            isTargetingDefaultOutput: isTargetingDefaultOutput,
            didSuspendPassiveTap: didSuspendPassiveTap,
            targetBitDepth: targetBitDepth
        )
        switchOperation()
        scheduleMutingGuardPostSwitchRelease(
            deviceID: deviceID,
            durationMs: guardMs,
            targetRate: toRate,
            generation: generation,
            isExternalDAC: isExternalDAC,
            isCrossGrid: isCrossGrid,
            completion: completion
        )
    }

    public func updateSavedGuardVolumeIfNeeded(_ newVol: Int, isDucked: Bool) {
        mutingGuardLock.lock()
        if isMutingGuardActiveInternal {
            preGuardAppVolume = newVol
            pendingAsyncVolumeRestoreTarget = nil
            preGuardWasDucked = isDucked
            if !isDucked {
                preGuardUnduckedVolume = newVol
            } else if preGuardUnduckedVolume == nil {
                preGuardUnduckedVolume = AudioDuckingController.shared.originalVolume
            }
        }
        mutingGuardLock.unlock()
    }

    @discardableResult
    internal func engageMutingGuardPreSwitch(
        deviceID: AudioDeviceID,
        durationMs: Int,
        fromRate: Double,
        toRate: Double,
        isExternalDAC: Bool = false,
        isCrossGrid: Bool = false,
        needsRateSwitch: Bool = true,
        isTargetingDefaultOutput: Bool = true,
        didSuspendPassiveTap: Bool = false,
        targetBitDepth: Int? = nil
    ) -> UInt64 {
        AudioProcessTapService.shared.setMutingGuardZeroFill(true)

        let isTestEnv = PlaybackRouter.shared.isTestingEnvironment
        let allowLiveMute = !isTestEnv || mutingGuardLock.withLock({ allowLiveSoftwareMuteInTesting })
        let isDuckedNow = !isTestEnv ? AudioDuckingController.shared.isDucked : AudioDuckingController.shared.isDucked
        let duckOriginalVol = isDuckedNow ? AudioDuckingController.shared.originalVolume : nil

        // Always allow Music.app digital stream zeroing (`soundVolume = 0`) when the USB DDC/DAC lacks hardware
        // `kAudioDevicePropertyMute` — even when `ExternalAmpTCPController` + `Volume Lock 100%` are active!
        // `soundVolume` only zeroes the digital PCM samples feeding the DAC across the clock/crystal switch (never touching
        // the TCP amplifier), `checkAndEnforceVolumeLock()` honors `isMutingGuardActive`, and `releaseMutingGuard`
        // restores `100%` unity before playback resumes.
        var needSoftwareMute = false
        var staleHardwareMutedDev: AudioDeviceID?
        var staleHardwareMutedElems: [AudioObjectPropertyElement] = []
        var shouldAttemptHardwareMute = false

        mutingGuardLock.lock()
        mutingGuardGeneration &+= 1
        let generation = mutingGuardGeneration
        unmuteWorkItem?.cancel()
        unmuteWorkItem = nil
        let wasAlreadyActive = isMutingGuardActiveInternal
        isMutingGuardActiveInternal = true
        mutingGuardActivationCountInternal += 1
        if didSuspendPassiveTap {
            didSuspendPassiveTapForGuard = true
        }
        if let targetBitDepth {
            pendingGuardBitDepth = targetBitDepth
        }

        if allowLiveMute {
            if !wasAlreadyActive {
                preGuardWasDucked = isDuckedNow
                preGuardUnduckedVolume = duckOriginalVol
                // If an async volume restore from a just-finished guard cycle has not reached Music.app yet,
                // preserve that target volume so we NEVER capture 0 on back-to-back sample-rate switches!
                if let pendingVol = pendingAsyncVolumeRestoreTarget, preGuardAppVolume == nil {
                    preGuardAppVolume = pendingVol
                }
                shouldAttemptHardwareMute = (!isTestEnv && deviceID != 0)
            } else if !isTestEnv, deviceID != 0, hardwareMutedDeviceID != deviceID {
                staleHardwareMutedDev = hardwareMutedDeviceID
                staleHardwareMutedElems = hardwareMutedElements
                hardwareMutedDeviceID = nil
                hardwareMutedElements = []
                shouldAttemptHardwareMute = true
            }
        }
        mutingGuardLock.unlock()

        if let oldDev = staleHardwareMutedDev, oldDev != 0 {
            _ = setHardwareMute(false, for: oldDev, elementsOverride: staleHardwareMutedElems)
        }

        if allowLiveMute {
            var mutedElems: [AudioObjectPropertyElement] = []
            if shouldAttemptHardwareMute {
                mutedElems = applyHardwareMuteElements(true, for: deviceID)
                if !mutedElems.isEmpty && !isTestEnv {
                    let uid = stringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? ""
                    if !uid.isEmpty {
                        AppStorageProvider.shared.set(uid, forKey: Self.persistedMutingGuardMutedUIDKey)
                    }
                }
            }
            let hwMuted = !mutedElems.isEmpty
            mutingGuardLock.lock()
            if mutingGuardGeneration == generation && isMutingGuardActiveInternal {
                if hwMuted {
                    hardwareMutedDeviceID = deviceID
                    hardwareMutedElements = mutedElems
                } else if !wasAlreadyActive && hardwareMutedDeviceID == nil {
                    needSoftwareMute = true
                }
            }
            mutingGuardLock.unlock()
        }

        var didApplySoftwareMute = false
        let musicApp: MusicApplicationProtocol? = {
            guard allowLiveMute else { return nil }
            if isTestEnv {
                return MusicAppProvider.shared.getMusicApp()
            }
            return MusicAppProvider.shared.createIsolatedMusicApp(timeoutTicks: 18) ?? MusicAppProvider.shared.getMusicApp()
        }()

        if needSoftwareMute, let app = musicApp {
            let currentVol = app.soundVolume
            if currentVol >= 0 {
                let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
                let isDLNAMuted = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isDLNAMuted }
                mutingGuardLock.lock()
                if mutingGuardGeneration == generation && isMutingGuardActiveInternal && preGuardAppVolume == nil {
                    if currentVol > 0 {
                        preGuardAppVolume = currentVol
                    } else if lockedTo100 && !isDLNAMuted {
                        preGuardAppVolume = 100
                    } else {
                        preGuardAppVolume = currentVol
                    }
                }
                mutingGuardLock.unlock()
            }
            app.soundVolume = 0
            didApplySoftwareMute = true
        }

        // On external USB / Thunderbolt DAC sample-rate switches (especially natural gapless cross-grid transitions like
        // 88.2 kHz -> 48.0 kHz), let AudioQueue finish its smooth 1-slice gain ramp to 0.0 (~10 ms), then hold Music.app's
        // playhead so 0.00s of the incoming track intro is lost while the USB UAC2 endpoint & XO/I2S DPLL relock!
        let canHoldTransport = allowLiveMute
            && !Thread.isMainThread
            && isExternalDAC
            && needsRateSwitch
            && isTargetingDefaultOutput
            && !AudioEngineController.shared.isActivePipelineHook
            && !AudioEngineController.shared.isHardwareReconfigurationInFlight
            && !DLNADiscoveryManager.shared.hasActiveRenderer

        if !Thread.isMainThread {
            if canHoldTransport {
                if didApplySoftwareMute && !isTestEnv {
                    usleep(10_000)
                }
                let acquired = AudioEngineController.shared.acquireMusicTransportHoldForClockLockIfNeeded(
                    allowInTesting: isTestEnv && allowLiveMute,
                    forceRewindIntroIfNearStart: true,
                    maxIntroRewindPositionSeconds: 0.24,
                    existingMusicApp: musicApp
                )
                if acquired {
                    mutingGuardLock.withLock {
                        if mutingGuardGeneration == generation && isMutingGuardActiveInternal {
                            didAcquireTransportHoldForGuard = true
                        }
                    }
                }
            }

            // Drain CoreAudio AUHAL + AppleUSBAudioEngine isochronous ring buffers with pure digital zero (0x000000)
            // before flipping the hardware oscillator/relay, NEVER blocking @MainActor / Thread.isMainThread!
            let preDelaySec: Double
            if isTestEnv {
                preDelaySec = min(0.015, Double(durationMs) * 0.30 / 1000.0)
            } else if isExternalDAC && isCrossGrid {
                preDelaySec = max(0.032, min(0.055, Double(durationMs) * 0.35 / 1000.0))
            } else {
                preDelaySec = max(0.024, min(0.045, Double(durationMs) * 0.30 / 1000.0))
            }
            if preDelaySec > 0.001 {
                usleep(UInt32(preDelaySec * 1_000_000))
            }
        }

        return generation
    }

    internal func recordSuspendedPassiveTapForMutingGuard(generation: UInt64) {
        mutingGuardLock.withLock {
            if mutingGuardGeneration == generation && isMutingGuardActiveInternal {
                didSuspendPassiveTapForGuard = true
            }
        }
    }

    internal func scheduleMutingGuardPostSwitchRelease(
        deviceID: AudioDeviceID,
        durationMs: Int,
        targetRate: Double,
        generation: UInt64,
        isExternalDAC: Bool = false,
        isCrossGrid: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        let postDelaySec: Double
        if PlaybackRouter.shared.isTestingEnvironment {
            postDelaySec = min(0.035, Double(durationMs) * 0.70 / 1000.0)
        } else if isExternalDAC && isCrossGrid {
            // Dual-crystal USB DDCs (45.1584 <-> 49.152 MHz) + downstream I2S R-2R DPLLs require >= 85 ms settle on digital 0
            postDelaySec = max(0.085, Double(durationMs) * 0.75 / 1000.0)
        } else if isExternalDAC {
            postDelaySec = max(0.045, Double(durationMs) * 0.70 / 1000.0)
        } else {
            postDelaySec = max(0.025, Double(durationMs) * 0.70 / 1000.0)
        }

        mutingGuardLock.lock()
        guard mutingGuardGeneration == generation else {
            mutingGuardLock.unlock()
            completion?()
            return
        }
        unmuteWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else {
                completion?()
                return
            }
            self.releaseMutingGuard(targetRate: targetRate, expectedGeneration: generation)
            completion?()
        }
        unmuteWorkItem = item
        mutingGuardLock.unlock()

        mutingGuardQueue.asyncAfter(deadline: .now() + postDelaySec, execute: item)
    }

    internal static let persistedMutingGuardMutedUIDKey = "amr.coreaudio.muting_guard_hw_muted_uid"

    internal func isHardwareMuted(for deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        let candidates: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2]
        for element in candidates {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var val: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &val) == noErr, val != 0 {
                return true
            }
        }
        return false
    }

    public func forceReleaseMutingGuardForTermination() {
        guard !PlaybackRouter.shared.isTestingEnvironment && !AppStorageProvider.isRunningUnderXCTest else { return }
        let activeGen: UInt64? = mutingGuardLock.withLock {
            unmuteWorkItem?.cancel()
            unmuteWorkItem = nil
            return isMutingGuardActiveInternal ? mutingGuardGeneration : nil
        }
        if let gen = activeGen {
            releaseMutingGuard(targetRate: 0, expectedGeneration: gen)
        }
        if let defID = getDefaultOutputDeviceID(), defID != 0 {
            let defUID = stringProperty(objectID: defID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            let persistedUID = AppStorageProvider.shared.string(forKey: Self.persistedMutingGuardMutedUIDKey) ?? ""
            if (isExternalHardwareDAC(deviceID: defID) || (!persistedUID.isEmpty && persistedUID == defUID)),
               isHardwareMuted(for: defID) {
                _ = setHardwareMute(false, for: defID)
            }
        }
        AppStorageProvider.shared.removeObject(forKey: Self.persistedMutingGuardMutedUIDKey)
    }

    /// Cold-launch hardware DAC sanitizer:
    /// 1. Clears any residual UAC2 Feature Unit `kAudioDevicePropertyMute = 1` left by an asynchronous `coreaudiod`
    ///    `HALS_PlugInControl` re-assertion (`mute: 1.000000` ~24 ms after `releaseMutingGuard`) or interrupted shutdown.
    /// 2. When launching into `Bit-Perfect Passthrough`, restores any external DAC output stream orphaned in
    ///    `Non-Mixable Integer` (`0x4c`/`0x54`) or `> 192 kHz` NOS/DoP carrier mode back to mixable `Float32`.
    public func sanitizeDefaultOutputDeviceOnLaunch(startingDSPPipelineImmediately: Bool) {
        guard !PlaybackRouter.shared.isTestingEnvironment && !AppStorageProvider.isRunningUnderXCTest else { return }
        guard let defID = getDefaultOutputDeviceID(), defID != 0 else { return }
        let defUID = stringProperty(objectID: defID, selector: kAudioDevicePropertyDeviceUID) ?? ""
        let defName = stringProperty(objectID: defID, selector: kAudioObjectPropertyName) ?? ""
        guard !AMRHiResBridgeManager.isInternalBridgeDevice(uid: defUID, name: defName) else { return }

        let persistedMutedUID = AppStorageProvider.shared.string(forKey: Self.persistedMutingGuardMutedUIDKey) ?? ""
        let isExternal = isExternalHardwareDAC(deviceID: defID)
        if (isExternal || (!persistedMutedUID.isEmpty && persistedMutedUID == defUID)),
           isHardwareMuted(for: defID) {
            _ = setHardwareMute(false, for: defID)
            NSLog("[CoreAudioDeviceManager] 🔊 Cleared residual hardware mute on launch for '%@' (%u)", defName, defID)
        }
        AppStorageProvider.shared.removeObject(forKey: Self.persistedMutingGuardMutedUIDKey)

        guard !startingDSPPipelineImmediately else { return }

        let curNominal = doubleProperty(objectID: defID, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000.0
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(defID, &streamsAddr, 0, nil, &streamsSize) == noErr,
              streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) else {
            return
        }
        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streamIDs = [AudioStreamID](repeating: 0, count: streamCount)
        guard AudioObjectGetPropertyData(defID, &streamsAddr, 0, nil, &streamsSize, &streamIDs) == noErr else {
            return
        }

        var needsMixableRestore = (curNominal > 192_000.0)
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        for sID in streamIDs where sID != 0 {
            var physAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var virtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyVirtualFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var physFmt = AudioStreamBasicDescription()
            var pSz = asbdSize
            if AudioObjectGetPropertyData(sID, &physAddr, 0, nil, &pSz, &physFmt) == noErr,
               (physFmt.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0 {
                needsMixableRestore = true
            }
            var virtFmt = AudioStreamBasicDescription()
            var vSz = asbdSize
            if AudioObjectGetPropertyData(sID, &virtAddr, 0, nil, &vSz, &virtFmt) == noErr {
                if (virtFmt.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
                    || (virtFmt.mFormatFlags & kAudioFormatFlagIsFloat) == 0 {
                    needsMixableRestore = true
                }
            }
        }

        if needsMixableRestore {
            let safeRate = (curNominal >= 44_100.0 && curNominal <= 192_000.0)
                ? curNominal
                : (nearestSupportedSampleRate(48_000.0, deviceID: defID) ?? 48_000.0)
            _ = setStreamBitDepth(24, sampleRate: safeRate, deviceID: defID)
            if abs(curNominal - safeRate) >= 1.0 {
                _ = applyDeviceNominalSampleRate(safeRate, currentRate: curNominal, deviceID: defID)
            }
            NSLog(
                "[CoreAudioDeviceManager] 🔄 Restored orphaned Non-Mixable stream on launch for '%@' (%u) -> %.1f kHz Mixable",
                defName,
                defID,
                safeRate / 1000.0
            )
        }
    }

    internal func releaseMutingGuard(targetRate: Double, expectedGeneration: UInt64) {
        let isTestEnv = PlaybackRouter.shared.isTestingEnvironment
        mutingGuardLock.lock()
        guard mutingGuardGeneration == expectedGeneration, isMutingGuardActiveInternal else {
            mutingGuardLock.unlock()
            return
        }
        let allowLiveMute = !isTestEnv || allowLiveSoftwareMuteInTesting
        let mutedDev = hardwareMutedDeviceID
        let mutedElems = hardwareMutedElements
        hardwareMutedDeviceID = nil
        hardwareMutedElements = []
        let savedVol = preGuardAppVolume
        preGuardAppVolume = nil
        let wasDuckedAtEngage = preGuardWasDucked
        preGuardWasDucked = false
        let savedUnduckedVol = preGuardUnduckedVolume
        preGuardUnduckedVolume = nil
        let shouldResumePassiveTap = didSuspendPassiveTapForGuard
        didSuspendPassiveTapForGuard = false
        let settledBits = pendingGuardBitDepth
        pendingGuardBitDepth = nil
        let shouldReleaseTransportHold = didAcquireTransportHoldForGuard
        didAcquireTransportHoldForGuard = false
        isMutingGuardActiveInternal = false
        unmuteWorkItem = nil
        mutingGuardLock.unlock()

        // 1. Re-attach passive CATapDescription + AMR Tap Aggregate cleanly at the settled clock rate BEFORE unpausing Music.app
        if shouldResumePassiveTap {
            AudioProcessTapService.shared.resumePassiveTapAfterOutputRateSwitchSync(
                settledSampleRate: Int(targetRate.rounded()),
                settledBitDepth: settledBits,
                allowInTesting: isTestEnv && allowLiveMute
            )
        }

        if allowLiveMute {
            if !isTestEnv, let devID = mutedDev, devID != 0 {
                _ = setHardwareMute(false, for: devID, elementsOverride: mutedElems)
                if isHardwareMuted(for: devID) {
                    _ = setHardwareMute(false, for: devID)
                }
                // `AppleUSBAudioEngine` / `HALS_PlugInControl::SetPropertyData` can asynchronously re-apply its pre-switch
                // server-side control snapshot (`mute: 1.000000`) ~15–40 ms AFTER `AudioConverter` creation (`coreaudiod` log
                // `23:18:50.917 -> 23:18:50.941`). Re-verify at +60 ms and +180 ms so the USB DAC can never remain muted!
                for verifyDelay in [0.06, 0.18] {
                    mutingGuardQueue.asyncAfter(deadline: .now() + verifyDelay) { [weak self] in
                        guard let self = self else { return }
                        let canVerify = self.mutingGuardLock.withLock {
                            self.mutingGuardGeneration == expectedGeneration && !self.isMutingGuardActiveInternal
                        }
                        guard canVerify else { return }
                        if self.isHardwareMuted(for: devID) {
                            _ = self.setHardwareMute(false, for: devID)
                            NSLog("[CoreAudioDeviceManager] 🔊 Cleared server-side re-asserted UAC2 hardware mute on device %u", devID)
                        }
                        if verifyDelay >= 0.15 && !self.isHardwareMuted(for: devID) {
                            AppStorageProvider.shared.removeObject(forKey: Self.persistedMutingGuardMutedUIDKey)
                        }
                    }
                }
            }
            let isDLNAMuted = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isDLNAMuted }
            if !isDLNAMuted && savedVol != nil {
                let targetAppVol: Int
                if AudioDuckingController.shared.isDucked {
                    targetAppVol = wasDuckedAtEngage
                        ? (savedVol ?? AudioDuckingController.shared.currentDuckedVolume)
                        : AudioDuckingController.shared.currentDuckedVolume
                } else if PlaybackStateStore.shared.isVolumeLockedTo100 {
                    targetAppVol = 100
                } else if wasDuckedAtEngage {
                    let simVol = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.simulatedVolume }
                    targetAppVol = savedUnduckedVol ?? simVol
                } else {
                    let simVol = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.simulatedVolume }
                    targetAppVol = savedVol ?? simVol
                }
                mutingGuardLock.lock()
                if mutingGuardGeneration == expectedGeneration && !isMutingGuardActiveInternal {
                    pendingAsyncVolumeRestoreTarget = targetAppVol
                }
                mutingGuardLock.unlock()

                // Restore unity volume synchronously on mutingGuardQueue BEFORE releasing transport hold so the very
                // first resumed PCM sample plays at exact 100% Bit-Perfect unity while still zero-step!
                let shouldRestoreNow = self.mutingGuardLock.withLock {
                    self.mutingGuardGeneration == expectedGeneration && !self.isMutingGuardActiveInternal
                }
                if shouldRestoreNow {
                    let app = isTestEnv
                        ? MusicAppProvider.shared.getMusicApp()
                        : (MusicAppProvider.shared.createIsolatedMusicApp(timeoutTicks: 18) ?? MusicAppProvider.shared.getMusicApp())
                    app?.soundVolume = targetAppVol
                }
                self.mutingGuardLock.withLock {
                    if self.mutingGuardGeneration == expectedGeneration {
                        self.pendingAsyncVolumeRestoreTarget = nil
                    }
                }
            }

            if shouldReleaseTransportHold {
                let canReleaseHoldNow = self.mutingGuardLock.withLock {
                    self.mutingGuardGeneration == expectedGeneration && !self.isMutingGuardActiveInternal
                }
                if canReleaseHoldNow {
                    AudioEngineController.shared.releaseMusicTransportHoldAfterClockLockIfNeeded(
                        allowInTesting: isTestEnv && allowLiveMute
                    )
                }
            }
        }

        let stillInactive = mutingGuardLock.withLock {
            mutingGuardGeneration == expectedGeneration && !isMutingGuardActiveInternal
        }
        let isUserOrRendererMuted = PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isDLNAMuted })
            || DLNADiscoveryManager.shared.isRendererMuted
        if stillInactive && !isUserOrRendererMuted {
            AudioProcessTapService.shared.setMutingGuardZeroFill(false)
        }
    }

    @discardableResult
    internal func setHardwareMute(
        _ mute: Bool,
        for deviceID: AudioDeviceID,
        elementsOverride: [AudioObjectPropertyElement]? = nil
    ) -> Bool {
        if let explicit = elementsOverride, !explicit.isEmpty {
            var anyOk = false
            for element in explicit {
                var address = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyMute,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: element
                )
                var val: UInt32 = mute ? 1 : 0
                let size = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &val) == noErr {
                    anyOk = true
                }
            }
            return anyOk
        }
        return !applyHardwareMuteElements(mute, for: deviceID).isEmpty
    }

    internal func applyHardwareMuteElements(_ mute: Bool, for deviceID: AudioDeviceID) -> [AudioObjectPropertyElement] {
        guard deviceID != 0 else { return [] }
        let candidates: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2]
        var settableElements: [AudioObjectPropertyElement] = []
        for element in candidates {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            var isSettable: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &address),
               AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr,
               isSettable.boolValue {
                settableElements.append(element)
                if element == kAudioObjectPropertyElementMain {
                    break
                }
            }
        }
        guard !settableElements.isEmpty else { return [] }

        var applied: [AudioObjectPropertyElement] = []
        for element in settableElements {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            var val: UInt32 = mute ? 1 : 0
            let size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &val) == noErr {
                applied.append(element)
            }
        }
        return applied
    }

    internal func isExternalHardwareDAC(deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        let name = stringProperty(objectID: deviceID, selector: kAudioObjectPropertyName) ?? ""
        let uid = stringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? ""
        if name.contains("AMR Tap Aggregate")
            || uid.contains("AMR-Tap-Aggregate")
            || AMRHiResBridgeManager.isInternalBridgeDevice(uid: uid, name: name) {
            return false
        }
        guard let transport = uint32Property(objectID: deviceID, selector: kAudioDevicePropertyTransportType) else {
            return false
        }
        switch transport {
        case kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypePCI:
            return true
        default:
            return false
        }
    }

    internal func isDeviceActivelyRunningOutput(deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        if let running = uint32Property(objectID: deviceID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere),
           running != 0 {
            return true
        }
        return AudioProcessTapService.isMusicAppRunningAudioOutput()
    }

    internal func applyDeviceNominalSampleRate(
        _ targetRate: Double,
        currentRate: Double,
        deviceID: AudioDeviceID
    ) -> (changed: Bool, effectiveRate: Double) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var isSettable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &address),
              AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr,
              isSettable.boolValue else {
            return (false, currentRate > 0 ? currentRate : targetRate)
        }

        var rate = targetRate
        let size = UInt32(MemoryLayout<Double>.size)
        if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &rate) == noErr {
            return (true, targetRate)
        }

        // Fallback when high-res direct attempt (e.g. 192 kHz on 96 kHz max built-in speakers) is rejected by hardware
        let avail = availableSampleRates(deviceID: deviceID)
        let submultiples = [targetRate / 2.0, targetRate / 4.0]
        let fallbackCandidate = submultiples.first(where: { sub in avail.contains(where: { abs($0 - sub) < 1.0 }) })
            ?? avail.max()
        if let fb = fallbackCandidate {
            if abs(currentRate - fb) < 0.5 {
                return (false, currentRate)
            }
            var fbRate = fb
            if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &fbRate) == noErr {
                return (true, fb)
            }
        }
        return (false, currentRate > 0 ? currentRate : targetRate)
    }

    @discardableResult
    internal func waitForDeviceNominalRateCommit(
        deviceID: AudioDeviceID,
        expectedRate: Double,
        timeoutMs: Int
    ) -> Bool {
        guard deviceID != 0, expectedRate > 0 else { return false }
        if let cur = doubleProperty(objectID: deviceID, selector: kAudioDevicePropertyNominalSampleRate),
           abs(cur - expectedRate) < 1.0 {
            return true
        }
        guard !Thread.isMainThread, !PlaybackRouter.shared.isTestingEnvironment, timeoutMs > 0 else {
            return false
        }
        let stepUs: UInt32 = 2_000
        let maxSteps = max(1, (timeoutMs * 1_000) / Int(stepUs))
        for _ in 0..<maxSteps {
            usleep(stepUs)
            if let cur = doubleProperty(objectID: deviceID, selector: kAudioDevicePropertyNominalSampleRate),
               abs(cur - expectedRate) < 1.0 {
                return true
            }
        }
        return false
    }

    // MARK: - Stream Physical Format Bit-Depth

    internal static func availableMixableBitDepths(
        sampleRate: Double,
        availableFormats: [AudioStreamRangedDescription]
    ) -> [UInt32] {
        availableFormats
            .filter { desc in
                let f = desc.mFormat
                let isMixableLinearPCM = (f.mFormatID == kAudioFormatLinearPCM)
                    && ((f.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0)
                let rateOk = sampleRate >= (desc.mSampleRateRange.mMinimum - 0.5)
                    && sampleRate <= (desc.mSampleRateRange.mMaximum + 0.5)
                return isMixableLinearPCM && rateOk
            }
            .map { $0.mFormat.mBitsPerChannel }
    }

    internal static func selectMixablePhysicalASBD(
        targetBits: UInt32,
        sampleRate: Double,
        availableFormats: [AudioStreamRangedDescription]
    ) -> AudioStreamBasicDescription? {
        let mixableAtRate = availableFormats.filter { desc in
            let f = desc.mFormat
            let isMixableLinearPCM = (f.mFormatID == kAudioFormatLinearPCM)
                && ((f.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0)
            let rateOk = sampleRate >= (desc.mSampleRateRange.mMinimum - 0.5)
                && sampleRate <= (desc.mSampleRateRange.mMaximum + 0.5)
            return isMixableLinearPCM && rateOk
        }
        guard !mixableAtRate.isEmpty else { return nil }

        if let exact = mixableAtRate.first(where: { $0.mFormat.mBitsPerChannel == targetBits }) {
            var asbd = exact.mFormat
            asbd.mSampleRate = sampleRate
            return asbd
        }
        if let minWider = mixableAtRate
            .filter({ $0.mFormat.mBitsPerChannel >= targetBits })
            .min(by: { $0.mFormat.mBitsPerChannel < $1.mFormat.mBitsPerChannel }) {
            var asbd = minWider.mFormat
            asbd.mSampleRate = sampleRate
            return asbd
        }
        if let maxAvail = mixableAtRate.max(by: { $0.mFormat.mBitsPerChannel < $1.mFormat.mBitsPerChannel }) {
            var asbd = maxAvail.mFormat
            asbd.mSampleRate = sampleRate
            return asbd
        }
        return nil
    }

    internal static func streamAlreadySatisfiesBitDepth(
        currentBits: UInt32,
        targetBits: UInt32,
        availableBitsAtSampleRate: [UInt32],
        isCurrentFormatMixable: Bool = true
    ) -> Bool {
        guard isCurrentFormatMixable else { return false }
        if currentBits == targetBits {
            return true
        }
        // If the USB DDC/DAC only exposes wider bit-transparent containers at `sampleRate` (e.g. XMOS 32-bit-only I2S bridges
        // where `AvailablePhysicalFormats` has `[32]` and no `16`/`24` descriptor), `currentBits >= targetBits` is already optimal!
        if !availableBitsAtSampleRate.isEmpty && !availableBitsAtSampleRate.contains(targetBits) {
            if let minWider = availableBitsAtSampleRate.filter({ $0 >= targetBits }).min() {
                return currentBits == minWider
            }
            if let maxAvail = availableBitsAtSampleRate.max() {
                return currentBits == maxAvail
            }
        }
        return false
    }

    internal func isCurrentBitDepth(_ targetBits: UInt32, deviceID: AudioDeviceID, sampleRate: Double) -> Bool {
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddress, 0, nil, &streamsSize) == noErr, streamsSize > 0 else { return true }

        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streamIDs = [AudioStreamID](repeating: 0, count: streamCount)
        guard AudioObjectGetPropertyData(deviceID, &streamsAddress, 0, nil, &streamsSize, &streamIDs) == noErr else { return true }

        for sID in streamIDs {
            var physAddress = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var currentASBD = AudioStreamBasicDescription()
            var currentASBDSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioObjectGetPropertyData(sID, &physAddress, 0, nil, &currentASBDSize, &currentASBD) == noErr {
                let isMixable = (currentASBD.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                if isMixable && currentASBD.mBitsPerChannel == targetBits {
                    continue
                }
                var availAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var availSize: UInt32 = 0
                var availableBitsAtRate: [UInt32] = []
                if AudioObjectGetPropertyDataSize(sID, &availAddress, 0, nil, &availSize) == noErr, availSize > 0 {
                    let count = Int(availSize) / MemoryLayout<AudioStreamRangedDescription>.size
                    var ranged = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: count)
                    if AudioObjectGetPropertyData(sID, &availAddress, 0, nil, &availSize, &ranged) == noErr {
                        availableBitsAtRate = Self.availableMixableBitDepths(
                            sampleRate: sampleRate,
                            availableFormats: ranged
                        )
                    }
                }
                if !Self.streamAlreadySatisfiesBitDepth(
                    currentBits: currentASBD.mBitsPerChannel,
                    targetBits: targetBits,
                    availableBitsAtSampleRate: availableBitsAtRate,
                    isCurrentFormatMixable: isMixable
                ) {
                    return false
                }
            }
        }
        return true
    }

    @discardableResult
    internal func setStreamBitDepth(_ targetBits: UInt32, sampleRate: Double, deviceID: AudioDeviceID) -> Bool {
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddress, 0, nil, &streamsSize) == noErr, streamsSize > 0 else { return false }

        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streamIDs = [AudioStreamID](repeating: 0, count: streamCount)
        guard AudioObjectGetPropertyData(deviceID, &streamsAddress, 0, nil, &streamsSize, &streamIDs) == noErr else { return false }

        var anyChanged = false
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        for sID in streamIDs {
            var physAddress = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )

            var isSettable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(sID, &physAddress, &isSettable) == noErr, isSettable.boolValue else { continue }

            var currentASBD = AudioStreamBasicDescription()
            var currentASBDSize = asbdSize
            if AudioObjectGetPropertyData(sID, &physAddress, 0, nil, &currentASBDSize, &currentASBD) == noErr {
                let isCurrentMixable = (currentASBD.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                if isCurrentMixable && currentASBD.mBitsPerChannel == targetBits && abs(currentASBD.mSampleRate - sampleRate) < 0.5 {
                    ensureStreamVirtualFormatMixableFloat(streamID: sID, sampleRate: sampleRate)
                    anyChanged = true
                    continue // Already configured in mixable mode
                }
            }

            var availAddress = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var availSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(sID, &availAddress, 0, nil, &availSize) == noErr, availSize > 0 else { continue }

            let count = Int(availSize) / MemoryLayout<AudioStreamRangedDescription>.size
            var ranged = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: count)
            guard AudioObjectGetPropertyData(sID, &availAddress, 0, nil, &availSize, &ranged) == noErr else { continue }

            if var newASBD = Self.selectMixablePhysicalASBD(
                targetBits: targetBits,
                sampleRate: sampleRate,
                availableFormats: ranged
            ) {
                if AudioObjectSetPropertyData(sID, &physAddress, 0, nil, asbdSize, &newASBD) == noErr {
                    ensureStreamVirtualFormatMixableFloat(streamID: sID, sampleRate: sampleRate)
                    anyChanged = true
                }
            }
        }
        return anyChanged
    }

    private func ensureStreamVirtualFormatMixableFloat(streamID: AudioStreamID, sampleRate: Double) {
        guard streamID != 0 else { return }
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var virtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var curVirt = AudioStreamBasicDescription()
        var curVirtSz = asbdSize
        if AudioObjectGetPropertyData(streamID, &virtAddr, 0, nil, &curVirtSz, &curVirt) == noErr {
            let isMixableFloat = (curVirt.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                && (curVirt.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                && abs(curVirt.mSampleRate - sampleRate) <= 1.0
            if isMixableFloat {
                return
            }
        }
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(streamID, &virtAddr, &isSettable) == noErr, isSettable.boolValue else {
            return
        }
        var availVirtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailableVirtualFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var availVirtSz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(streamID, &availVirtAddr, 0, nil, &availVirtSz) == noErr,
              availVirtSz > 0 else {
            return
        }
        let vCount = Int(availVirtSz) / MemoryLayout<AudioStreamRangedDescription>.size
        var vRanged = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: vCount)
        guard AudioObjectGetPropertyData(streamID, &availVirtAddr, 0, nil, &availVirtSz, &vRanged) == noErr else {
            return
        }
        if let mixFloat = vRanged.first(where: { desc in
            let f = desc.mFormat
            let okFlags = (f.mFormatID == kAudioFormatLinearPCM)
                && ((f.mFormatFlags & kAudioFormatFlagIsFloat) != 0)
                && ((f.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0)
            let okRate = sampleRate >= (desc.mSampleRateRange.mMinimum - 1.0)
                && sampleRate <= (desc.mSampleRateRange.mMaximum + 1.0)
            return okFlags && okRate
        }) {
            var desiredVirt = mixFloat.mFormat
            desiredVirt.mSampleRate = sampleRate
            _ = AudioObjectSetPropertyData(streamID, &virtAddr, 0, nil, asbdSize, &desiredVirt)
        }
    }

    // MARK: - Hardware Volume

    public func outputVolume() -> Float? {
        guard let deviceID = getDefaultOutputDeviceID(),
              let (selector, elements) = volumeAddress(deviceID: deviceID) else {
            return nil
        }

        var values: [Float] = []
        for element in elements {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr {
                values.append(value)
            }
        }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Float(values.count)
    }

    @discardableResult
    public func setOutputVolume(_ volume: Float) -> Bool {
        guard let deviceID = getDefaultOutputDeviceID(),
              let (selector, elements) = volumeAddress(deviceID: deviceID) else {
            return false
        }

        let clamped = min(max(volume, 0.0), 1.0)
        var success = false
        for element in elements {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            var isSettable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr, isSettable.boolValue else {
                continue
            }
            var val = Float32(clamped)
            let size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &val) == noErr {
                success = true
            }
        }
        return success
    }

    internal func volumeAddress(deviceID: AudioDeviceID) -> (selector: AudioObjectPropertySelector, elements: [AudioObjectPropertyElement])? {
        let virtualMainVolume = AudioObjectPropertySelector(0x766D_7663) // 'vmvc'
        let candidates: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2]

        for selector in [kAudioDevicePropertyVolumeScalar, virtualMainVolume] {
            let present = candidates.filter { element in
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: element
                )
                return AudioObjectHasProperty(deviceID, &address)
            }
            if present.contains(kAudioObjectPropertyElementMain) {
                return (selector, [kAudioObjectPropertyElementMain])
            }
            if !present.isEmpty {
                return (selector, present)
            }
        }
        return nil
    }
}
