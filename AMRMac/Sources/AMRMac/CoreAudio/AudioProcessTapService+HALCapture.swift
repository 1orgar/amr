//
//  AudioProcessTapService+HALCapture.swift
//  AMRMac
//
//  CoreAudio CATapDescription & Private Aggregate Device Creation,
//  Process Object Discovery, and Sample Rate Convergence
//

import Foundation
import CoreAudio
import AppKit
import Darwin
import os

extension AudioProcessTapService {

    internal func readAggregateNominalRate() -> Double {
        guard !isTestingEnv, aggregateDeviceID != 0 else { return Double(sampleRate) }
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var actualRate: Float64 = 0
        var actualSize = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(aggregateDeviceID, &rateAddr, 0, nil, &actualSize, &actualRate) == noErr && actualRate > 0 {
            return actualRate
        }
        return 0
    }

    /// Reads the underlying `CATapDescription` stream format (`kAudioTapPropertyFormat`), which reflects the actual
    /// sample rate at which `coreaudiod` taps `Music.app` (detecting when `AMR Tap Aggregate` nominal rate was changed
    /// while the underlying `AudioTap` remained latched to a previous `44.1 / 88.2 kHz` grid).
    internal func readUnderlyingTapSampleRate() -> Double {
        guard !isTestingEnv else { return Double(sampleRate) }
        if #available(macOS 14.2, *), tapObjectID != 0 {
            var fmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var asbd = AudioStreamBasicDescription()
            var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioObjectGetPropertyData(tapObjectID, &fmtAddr, 0, nil, &sz, &asbd) == noErr,
               asbd.mSampleRate > 0 {
                return asbd.mSampleRate
            }
        }
        return 0
    }

    @discardableResult
    internal func applyAggregateNominalRateImmediate(_ targetRate: Int) -> OSStatus {
        guard !isTestingEnv, aggregateDeviceID != 0 else { return noErr }
        if let procID = ioProcID {
            AudioDeviceStop(aggregateDeviceID, procID)
        }
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var newRate: Float64 = Float64(targetRate)
        let rateSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectSetPropertyData(aggregateDeviceID, &rateAddr, 0, nil, rateSize, &newRate)
        configureOptimalTapBufferSize(aggregateDeviceID, sampleRate: targetRate)
        if let procID = ioProcID {
            AudioDeviceStart(aggregateDeviceID, procID)
        }
        return status
    }

    internal static func buildTapAggregateDeviceDictionary(
        aggregateUID: String,
        tapUID: String,
        clockDeviceUID: String?,
        enableDriftCompensation: Bool = false
    ) -> [String: Any] {
        let trimmedClockUID = clockDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var subTapDict: [String: Any] = [
            kAudioSubTapUIDKey: tapUID
        ]
        var aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AMR Tap Aggregate",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true
        ]
        if !trimmedClockUID.isEmpty {
            // When `tapUID` is stream-scoped to `trimmedClockUID` stream 0 AND `kAudioAggregateDeviceClockDeviceKey`
            // is that exact same `trimmedClockUID` (`enableDriftCompensation == false`), both run on the identical
            // Mach clock (`0.000 ppm` drift) — disabling `HALS_TapDriftCompensator` guarantees bit-exact Float32 capture.
            subTapDict[kAudioSubTapDriftCompensationKey] = enableDriftCompensation
            aggDict[kAudioAggregateDeviceClockDeviceKey] = trimmedClockUID
        }
        aggDict[kAudioAggregateDeviceTapListKey] = [subTapDict]
        return aggDict
    }

    internal struct TapClockAnchorHostInfo {
        let deviceID: AudioDeviceID
        let uid: String
        let nominalRateHz: Double
        let outputStreamCount: Int
        let bufferFrameSize: UInt32
    }

    internal func resolveTapClockAnchorHostDevice(
        desiredRateHz: Int,
        hostCapableRateHz: Int,
        shouldMute: Bool
    ) -> TapClockAnchorHostInfo? {
        guard !isTestingEnv else { return nil }
        let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
        guard defID != 0 else { return nil }

        let isLocalHogDSP = !DLNADiscoveryManager.shared.hasActiveRenderer
            && AudioEngineController.shared.isActiveOrStartingDSPPipelineHook
        let hoggedID = AudioEngineController.shared.activeOrPendingHardwareOutputDeviceID
        if isLocalHogDSP && hoggedID != 0 && defID == hoggedID {
            return nil
        }

        let uid = (CoreAudioDeviceManager.shared.stringProperty(objectID: defID, selector: kAudioDevicePropertyDeviceUID) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty, !uid.contains("AMR-Tap-Aggregate") else {
            return nil
        }

        var outStreamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var outStreamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(defID, &outStreamsAddr, 0, nil, &outStreamsSize) == noErr else {
            return nil
        }
        let outStreamCount = Int(outStreamsSize) / MemoryLayout<AudioStreamID>.size
        guard outStreamCount >= 1 else {
            return nil
        }

        let nominalRate = HALDeviceManager.nominalSampleRate(deviceID: defID)
        if shouldMute && nominalRate > 0 {
            let matchesDesired = abs(nominalRate - Double(desiredRateHz)) < 1.0
            let matchesCapable = abs(nominalRate - Double(hostCapableRateHz)) < 1.0
            if !matchesDesired && !matchesCapable {
                return nil
            }
        }

        return TapClockAnchorHostInfo(
            deviceID: defID,
            uid: uid,
            nominalRateHz: nominalRate,
            outputStreamCount: outStreamCount,
            bufferFrameSize: readDeviceBufferFrameSize(defID)
        )
    }

    internal static func resolveOptimalTapBufferFrameSize(
        sampleRate: Int,
        isDSPOrNetworkPipelineActive: Bool,
        isMutedTap: Bool,
        isWLEDActive: Bool,
        hostOutputBufferFrameSize: UInt32,
        isClockAnchoredToHost: Bool = false,
        supportedRange: ClosedRange<UInt32> = 64...4096
    ) -> UInt32 {
        let rateAlignedQuantum: UInt32 = {
            if sampleRate > 96_000 {
                return 2048
            } else if sampleRate > 48_000 {
                return 1024
            } else {
                return 512
            }
        }()
        let desiredFrames: UInt32
        if isClockAnchoredToHost {
            // When `AMR Tap Aggregate` is clock-anchored 1:1 to `AMRHiResBridge` (or `DefaultOutputDevice`)
            // via `kAudioAggregateDeviceClockDeviceKey`, maintain a ~10.7..11.6 ms DSP-tile-aligned quantum
            // (`512` @ 44.1/48 kHz, `1024` @ 88.2/96 kHz, `2048` @ 176.4/192 kHz — never squeezing 96/192 kHz down
            // to 5.33 / 2.67 ms), scaling up automatically if `AQMEIO_HAL` has expanded the host buffer to `4096`.
            desiredFrames = max(rateAlignedQuantum, hostOutputBufferFrameSize)
        } else if isDSPOrNetworkPipelineActive || isMutedTap || !isWLEDActive {
            desiredFrames = max(4096, hostOutputBufferFrameSize)
        } else {
            // Never shrink the tap aggregate below the host output device's active BufferFrameSize.
            desiredFrames = max(rateAlignedQuantum, hostOutputBufferFrameSize)
        }
        let low = min(supportedRange.lowerBound, supportedRange.upperBound)
        let high = max(supportedRange.lowerBound, supportedRange.upperBound)
        return min(max(desiredFrames, low), high)
    }

    internal func readDeviceBufferFrameSize(_ deviceID: AudioObjectID) -> UInt32 {
        guard !isTestingEnv, deviceID != 0 else { return 0 }
        for scope in [kAudioObjectPropertyScopeGlobal, kAudioDevicePropertyScopeOutput, kAudioDevicePropertyScopeInput] {
            var bufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            var frames: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectHasProperty(deviceID, &bufAddr),
               AudioObjectGetPropertyData(deviceID, &bufAddr, 0, nil, &size, &frames) == noErr,
               frames > 0 {
                return frames
            }
        }
        return 0
    }

    /// Configures a DSP-tile-aligned IOProc buffer frame size on the private tap aggregate device without
    /// redundant `AudioObjectSetPropertyData` mutations when the clock-anchored aggregate already matches the host quantum.
    internal func configureOptimalTapBufferSize(_ deviceID: AudioObjectID, sampleRate: Int) {
        guard !isTestingEnv, deviceID != 0 else { return }
        let hostDevID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
        let hostBufFrames: UInt32 = (hostDevID != 0 && hostDevID != deviceID)
            ? readDeviceBufferFrameSize(hostDevID)
            : 0
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let hasSubs = hasActiveSubscribersFlag
        let clockAnchored = _isClockAnchoredActiveTap
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        let isDSPOrNetwork = AudioEngineController.shared.isActiveOrStartingDSPPipelineHook
            || DLNADiscoveryManager.shared.hasActiveRenderer
            || RoomAcousticService.shared.isLocalPassthroughEQActive
            || hasSubs
        let currentAggFrames = readDeviceBufferFrameSize(deviceID)

        for scope in [kAudioObjectPropertyScopeGlobal, kAudioDevicePropertyScopeInput] {
            var minF: UInt32 = 64
            var maxF: UInt32 = 4096
            var rangeAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSizeRange,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            var range = AudioValueRange(mMinimum: 64, mMaximum: 4096)
            var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
            if AudioObjectGetPropertyData(deviceID, &rangeAddr, 0, nil, &rangeSize, &range) == noErr,
               range.mMaximum >= range.mMinimum, range.mMinimum > 0 {
                minF = UInt32(max(64.0, range.mMinimum.rounded(.up)))
                maxF = UInt32(max(Double(minF), range.mMaximum.rounded(.down)))
            }
            var targetFrames = Self.resolveOptimalTapBufferFrameSize(
                sampleRate: sampleRate,
                isDSPOrNetworkPipelineActive: isDSPOrNetwork,
                isMutedTap: self.isTapMuted,
                isWLEDActive: self.isWLEDTapConsumerActive,
                hostOutputBufferFrameSize: hostBufFrames,
                isClockAnchoredToHost: clockAnchored,
                supportedRange: minF...maxF
            )
            if currentAggFrames > 0 && currentAggFrames == targetFrames {
                self.configuredAggregateBufferFrameSize = currentAggFrames
                break
            }

            var bufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(deviceID, &bufAddr) {
                let bufSize = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectSetPropertyData(deviceID, &bufAddr, 0, nil, bufSize, &targetFrames) == noErr {
                    let committed = readDeviceBufferFrameSize(deviceID)
                    self.configuredAggregateBufferFrameSize = committed > 0 ? committed : targetFrames
                    break
                }
            }
        }
    }

    internal static func resolveBestHostClockRate(requestedRate: Int, availableRates: [Double]) -> Int {
        guard requestedRate > 0, !availableRates.isEmpty else { return requestedRate }
        let candidates = [
            Double(requestedRate),
            Double(requestedRate) / 2.0,
            Double(requestedRate) / 4.0,
            (requestedRate % 48_000 == 0) ? 48_000.0 : 44_100.0
        ]
        if let best = candidates.first(where: { cand in
            cand >= 44_100.0 && availableRates.contains(where: { abs($0 - cand) < 1.0 })
        }) {
            return Int(best.rounded())
        }
        if let maxSupported = availableRates.max(), maxSupported >= 44_100.0 {
            return Int(maxSupported.rounded())
        }
        return requestedRate
    }

    /// Resolves the actual sample rate at which `CATapDescription` / `AMR Tap Aggregate` can capture `Music.app`
    /// when the external DSP DAC is held in Hog Mode OR when streaming over `BluOS / DLNA` from a Mac whose local
    /// physical output caps at `<= 96 kHz`. If `AMR Hi-Res Virtual Transport` (`44.1 – 384 kHz`) or another `192 kHz`
    /// virtual host sink is installed, engages it automatically so `176.4 / 192 kHz` tracks are captured 1:1 with zero `÷2` or `192->96->192` resampling!
    public func resolveEffectiveTapSampleRate(
        forRequestedRate requestedRate: Int,
        explicitHoggedDeviceID: AudioDeviceID? = nil,
        explicitHoggedDeviceUID: String? = nil,
        allowEngagingVirtualBridge: Bool = false
    ) -> Int {
        guard requestedRate > 0 else { return requestedRate }
        if isTestingEnv {
            if let simBridge = AMRHiResBridgeManager.shared.findBestHiResVirtualHostDevice(
                excludingHoggedDeviceID: explicitHoggedDeviceID ?? 0
            ) {
                if Double(requestedRate) <= simBridge.maxRateHz + 1.0 {
                    return requestedRate
                }
            }
            if let simHostRates = simulatedHostSupportedRatesForTesting, !simHostRates.isEmpty {
                return Self.resolveBestHostClockRate(requestedRate: requestedRate, availableRates: simHostRates)
            }
            return requestedRate
        }

        let isDSPActive = (explicitHoggedDeviceID != nil && explicitHoggedDeviceID != 0)
            || AudioEngineController.shared.isActiveOrStartingDSPPipelineHook
        let isDLNAActive = DLNADiscoveryManager.shared.hasActiveRenderer

        if isDSPActive && !isDLNAActive {
            let dspInfo = AudioEngineController.shared.activeHardwareOutputDeviceInfo
            let dspDevID = explicitHoggedDeviceID ?? dspInfo?.id ?? AudioEngineController.shared.activeOrPendingHardwareOutputDeviceID
            let dspDevUID = explicitHoggedDeviceUID ?? dspInfo?.uid ?? ""
            var hostDevID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0

            let needsBridge = hostDevID == 0
                || hostDevID == dspDevID
                || !CoreAudioDeviceManager.shared.availableSampleRates(deviceID: hostDevID).contains(where: { abs($0 - Double(requestedRate)) < 1.0 })
            if needsBridge {
                if allowEngagingVirtualBridge {
                    if let engagedID = AMRHiResBridgeManager.shared.engageForHogDSP(
                        hoggedDeviceID: dspDevID,
                        hoggedDeviceUID: dspDevUID,
                        targetSampleRateHz: requestedRate
                    ), engagedID != 0 {
                        hostDevID = engagedID
                    }
                } else if let candidateBridge = AMRHiResBridgeManager.shared.findBestHiResVirtualHostDevice(excludingHoggedDeviceID: dspDevID) {
                    hostDevID = candidateBridge.id
                }
            }

            if hostDevID != 0, hostDevID != dspDevID {
                let avail = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: hostDevID)
                if !avail.isEmpty {
                    return Self.resolveBestHostClockRate(requestedRate: requestedRate, availableRates: avail)
                }
            }
        } else if isDLNAActive {
            var hostDevID: AudioDeviceID = 0
            if allowEngagingVirtualBridge {
                hostDevID = AMRHiResBridgeManager.shared.engageForDLNAIfNeeded(targetSampleRateHz: requestedRate)
                    ?? CoreAudioDeviceManager.shared.getDefaultOutputDeviceID()
                    ?? 0
            } else {
                let curDef = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
                if curDef != 0,
                   CoreAudioDeviceManager.shared.availableSampleRates(deviceID: curDef).contains(where: { abs($0 - Double(requestedRate)) <= 1.5 }) {
                    hostDevID = curDef
                } else if let candidateBridge = AMRHiResBridgeManager.shared.findBestHiResVirtualHostDevice(excludingHoggedDeviceID: 0) {
                    hostDevID = candidateBridge.id
                } else {
                    hostDevID = curDef
                }
            }
            if hostDevID == 0 {
                hostDevID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
            }
            if hostDevID != 0 {
                let avail = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: hostDevID)
                if !avail.isEmpty {
                    return Self.resolveBestHostClockRate(requestedRate: requestedRate, availableRates: avail)
                }
            }
        }
        return requestedRate
    }

    internal func resolveEffectiveConvergenceTargetRate(requestedRate: Int) -> Int {
        guard !isTestingEnv else { return requestedRate }
        if AudioEngineController.shared.isActiveOrStartingDSPPipelineHook || DLNADiscoveryManager.shared.hasActiveRenderer {
            return resolveEffectiveTapSampleRate(forRequestedRate: requestedRate)
        }
        // In local Passthrough / Pre-DSP mode, Music.app's AUHAL and the Process Tap always run at the Default Output Device's clock.
        if let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0 {
            let hwRate = HALDeviceManager.nominalSampleRate(deviceID: defID)
            if hwRate >= 44_100.0 {
                return Int(hwRate.rounded())
            }
        }
        return requestedRate
    }

    internal func shouldPropagateConvergedTapRateToEngine(
        effectiveTarget: Int,
        requestedRate: Int,
        notifyEngineOnRateChange: Bool
    ) -> Bool {
        guard AudioEngineController.shared.isActivePipelineHook else { return false }
        guard !AudioEngineController.shared.isHardwareReconfigurationInFlight else { return false }
        let hostCapableTarget = resolveEffectiveTapSampleRate(forRequestedRate: requestedRate)
        let hostForcedClamp = (effectiveTarget == hostCapableTarget && hostCapableTarget != requestedRate)
        guard notifyEngineOnRateChange || hostForcedClamp else { return false }
        guard AudioEngineController.shared.currentSourceSampleRateHz != effectiveTarget else { return false }
        if let lockedTrackRate = BitPerfectLogMonitor.shared.currentDetectedSampleRate,
           lockedTrackRate >= 44_100.0 {
            let expectedFromLocked = resolveEffectiveTapSampleRate(forRequestedRate: Int(lockedTrackRate.rounded()))
            if expectedFromLocked != effectiveTarget {
                return false
            }
        }
        return true
    }

    internal func scheduleAggregateRateConvergence(
        requestedRate: Int,
        generation: UInt64,
        notifyEngineOnRateChange: Bool = true
    ) {
        let retryDelaysSec: [Double] = [0.12, 0.26, 0.46]
        for (attemptIdx, delaySec) in retryDelaysSec.enumerated() {
            let isFinalAttempt = (attemptIdx == retryDelaysSec.count - 1)
            queue.asyncAfter(deadline: .now() + delaySec) { [weak self] in
                guard let self = self,
                      self.rateConvergenceGeneration == generation,
                      self.isRealTapActive,
                      self.aggregateDeviceID != 0 else {
                    return
                }
                let effectiveTarget = self.resolveEffectiveConvergenceTargetRate(requestedRate: requestedRate)
                let currentAgg = self.readAggregateNominalRate()
                let currentTap = self.readUnderlyingTapSampleRate()
                let aggMatches = (currentAgg > 0 && abs(currentAgg - Double(effectiveTarget)) < 1.0)
                let tapMatches = (currentTap <= 0 || abs(currentTap - Double(effectiveTarget)) < 1.0)
                if aggMatches && tapMatches {
                    // Both Aggregate device AND underlying CATapDescription converged 1:1!
                    let didAdjustTapRate = (self.sampleRate != effectiveTarget)
                    if didAdjustTapRate {
                        self.sampleRate = effectiveTarget
                    }
                    if RoomAcousticService.shared.isLocalPassthroughEQActive {
                        RoomAcousticService.shared.notifyLocalOutputFormatChanged(sampleRateHz: currentAgg)
                    }
                    if self.shouldPropagateConvergedTapRateToEngine(
                        effectiveTarget: effectiveTarget,
                        requestedRate: requestedRate,
                        notifyEngineOnRateChange: notifyEngineOnRateChange
                    ) {
                        AudioEngineController.shared.requestSourceSampleRateChange(Double(effectiveTarget))
                    }
                    if didAdjustTapRate && DLNADiscoveryManager.shared.hasActiveRenderer {
                        let curBits = self.bitDepth
                        DispatchQueue.global(qos: .userInitiated).async {
                            DLNADiscoveryManager.shared.handleTrackFormatChanged(sampleRate: effectiveTarget, bitDepth: curBits)
                        }
                    }
                    self.rateConvergenceGeneration &+= 1 // Cancel remaining retry steps
                    return
                }

                // If the underlying CATapDescription format (`kAudioTapPropertyFormat`) is mismatched (e.g. still 44.1/88.2 kHz
                // while Aggregate was set to 48.0 kHz), changing Aggregate NominalSampleRate alone cannot rebind the tap —
                // recreate Process Tap + Aggregate on the final step (or immediately once DefaultOutputDevice already matches)!
                let hostReadyForRebind: Bool = {
                    guard let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0 else { return false }
                    return abs(HALDeviceManager.nominalSampleRate(deviceID: defID) - Double(effectiveTarget)) < 1.0
                }()
                if !tapMatches && (hostReadyForRebind || isFinalAttempt) {
                    NSLog(
                        "[AudioProcessTapService] 🔄 Recreating Process Tap to align kAudioTapPropertyFormat (tap=%d Hz, agg=%d Hz -> target=%d Hz)",
                        Int(currentTap.rounded()),
                        Int(currentAgg.rounded()),
                        effectiveTarget
                    )
                    self.stopCaptureInternal()
                    self.sampleRate = effectiveTarget
                    self.startCaptureInternal()
                    return
                }

                if !isFinalAttempt {
                    _ = self.applyAggregateNominalRateImmediate(effectiveTarget)
                    let afterRetry = self.readAggregateNominalRate()
                    let tapAfterRetry = self.readUnderlyingTapSampleRate()
                    if afterRetry > 0
                        && abs(afterRetry - Double(effectiveTarget)) < 1.0
                        && (tapAfterRetry <= 0 || abs(tapAfterRetry - Double(effectiveTarget)) < 1.0) {
                        let didAdjustTapRate = (self.sampleRate != effectiveTarget)
                        self.sampleRate = effectiveTarget
                        if RoomAcousticService.shared.isLocalPassthroughEQActive {
                            RoomAcousticService.shared.notifyLocalOutputFormatChanged(sampleRateHz: afterRetry)
                            RoomAcousticService.shared.resetLocalPassthroughBufferForRateTransition(sampleRateHz: afterRetry)
                        }
                        if self.shouldPropagateConvergedTapRateToEngine(
                            effectiveTarget: effectiveTarget,
                            requestedRate: requestedRate,
                            notifyEngineOnRateChange: notifyEngineOnRateChange
                        ) {
                            AudioEngineController.shared.requestSourceSampleRateChange(Double(effectiveTarget))
                        }
                        if didAdjustTapRate && DLNADiscoveryManager.shared.hasActiveRenderer {
                            let curBits = self.bitDepth
                            DispatchQueue.global(qos: .userInitiated).async {
                                DLNADiscoveryManager.shared.handleTrackFormatChanged(sampleRate: effectiveTarget, bitDepth: curBits)
                            }
                        }
                        NSLog("[AudioProcessTapService] ✅ Aggregate & Tap sample rate converged to \(effectiveTarget) Hz (attempt \(attemptIdx + 1))")
                        self.rateConvergenceGeneration &+= 1
                    }
                } else {
                    // CATapDescription kept its previous mix format across async retries — recreate Process Tap + Aggregate (~13 ms)
                    // so it binds cleanly to Music.app's active output stream rate!
                    NSLog("[AudioProcessTapService] 🔄 Recreating Process Tap to lock nominal sample rate \(effectiveTarget) Hz (was agg=\(Int(currentAgg.rounded())) Hz, tap=\(Int(currentTap.rounded())) Hz)")
                    self.stopCaptureInternal()
                    self.sampleRate = effectiveTarget
                    self.startCaptureInternal()
                }
            }
        }
    }

    internal func applyFormatOnQueue(
        sampleRate: Int?,
        bitDepth: Int?,
        notifyEngineOnRateChange: Bool = true,
        originatedFromDSPEngine: Bool = false
    ) {
        var formatChanged = false
        if let b = bitDepth, (b == 16 || b == 20 || b == 24 || b == 32) {
            let effectiveDepth = (b == 16) ? 16 : 24
            if effectiveDepth != self.bitDepth {
                NSLog("[AudioProcessTapService] 🎛️ Switching tap bit depth to \(effectiveDepth)-bit (requested \(b)-bit, was \(self.bitDepth)-bit)")
                self.bitDepth = effectiveDepth
                formatChanged = true
            }
        }
        if let rawRate = sampleRate, rawRate > 0 {
            if originatedFromDSPEngine {
                let dspStillActiveOrStarting = AudioEngineController.shared.isActivePipelineHook
                    || AudioEngineController.shared.isHardwareReconfigurationInFlight
                let latestDesiredEngineRate = AudioEngineController.shared.currentSourceSampleRateHz
                if !dspStillActiveOrStarting || (latestDesiredEngineRate >= 44_100 && latestDesiredEngineRate != rawRate) {
                    NSLog(
                        "[AudioProcessTapService] 🛡 Ignored stale DSP->Tap rate sync (%d Hz) because newer target rate (%d Hz) is already pending",
                        rawRate,
                        latestDesiredEngineRate
                    )
                    if formatChanged {
                        self.clearStreamFloatRingFromConsumerSafely()
                        self.chunkAccumulator.removeAll()
                    }
                    return
                }
            }

            let r = self.resolveEffectiveTapSampleRate(forRequestedRate: rawRate, allowEngagingVirtualBridge: true)
            let aggCurrent = self.readAggregateNominalRate()
            let tapCurrent = self.readUnderlyingTapSampleRate()
            let aggMismatch = (!self.isTestingEnv && self.aggregateDeviceID != 0 && aggCurrent > 0 && abs(aggCurrent - Double(r)) >= 1.0)
            let tapMismatch = (!self.isTestingEnv && self.tapObjectID != 0 && tapCurrent > 0 && abs(tapCurrent - Double(r)) >= 1.0)
            let rateDidChange = (r != self.sampleRate)
            if rateDidChange || aggMismatch || tapMismatch {
                if rateDidChange {
                    NSLog("[AudioProcessTapService] 🎛️ Switching tap sample rate to \(r) Hz (requested \(rawRate) Hz, was \(self.sampleRate) Hz)")
                    self.sampleRate = r
                    self.midTrackPrebufferRelatchWorkItem?.cancel()
                    self.midTrackPrebufferRelatchWorkItem = nil
                    self.lastMidTrackRelatchSignature = nil
                    formatChanged = true
                    os_unfair_lock_lock(&self.silenceSpinLock)
                    self.zeroedDSPTapRebindCountForCurrentCycle = 0
                    self.dspZeroSignalAccumulatedSec = 0.0
                    os_unfair_lock_unlock(&self.silenceSpinLock)
                }

                // Если наш DSP-движок держит Hog Mode на внешнем ЦАП или активен BluOS / DLNA стриминг,
                // Music.app тактируется от системного DefaultOutputDevice (виртуального моста AMR Hi-Res или fallback-выхода).
                // Подстраиваем частоту этого устройства под сетку трека (44.1 – 384 кГц) и ждём её фактической фиксации в coreaudiod,
                // чтобы CATapDescription (`kAudioTapPropertyFormat`) никогда не оставался залочен на прошлой сетке 44.1 / 88.2 кГц!
                let isDSPActiveNow = AudioEngineController.shared.isActiveOrStartingDSPPipelineHook
                let isDLNAActiveNow = DLNADiscoveryManager.shared.hasActiveRenderer
                var hostRateDidChange = false
                if !self.isTestingEnv && (isDSPActiveNow || isDLNAActiveNow) {
                    let dspDevID = isDSPActiveNow ? AudioEngineController.shared.activeOrPendingHardwareOutputDeviceID : 0
                    if let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0, defID != dspDevID {
                        if AMRHiResBridgeManager.shared.setNominalSampleRateDirect(deviceID: defID, sampleRateHz: Double(r)) {
                            hostRateDidChange = true
                            // Give Music.app's AUHAL a clean quantum (~20 ms) to rebind to the new virtual host clock before recreating CATapDescription
                            usleep(20_000)
                        }
                    }
                    if self.shouldPropagateConvergedTapRateToEngine(
                        effectiveTarget: r,
                        requestedRate: rawRate,
                        notifyEngineOnRateChange: notifyEngineOnRateChange
                    ) {
                        AudioEngineController.shared.requestSourceSampleRateChange(Double(r))
                    }
                } else if self.isTestingEnv && self.shouldPropagateConvergedTapRateToEngine(
                    effectiveTarget: r,
                    requestedRate: rawRate,
                    notifyEngineOnRateChange: notifyEngineOnRateChange
                ) {
                    AudioEngineController.shared.requestSourceSampleRateChange(Double(r))
                }

                if !self.isTestingEnv && RoomAcousticService.shared.isLocalPassthroughEQActive {
                    RoomAcousticService.shared.notifyLocalOutputFormatChanged(sampleRateHz: Double(r))
                }

                if self.aggregateDeviceID != 0 {
                    // When DSP Hog Mode / DLNA is active and the virtual host clock changed (or kAudioTapPropertyFormat is still
                    // latched to a stale 44.1/88.2 kHz stream), recreate CATapDescription + Aggregate (~12 ms) rather than only
                    // changing Aggregate NominalSampleRate on top of a mismatched AudioTap!
                    if !self.isTestingEnv && (isDSPActiveNow || isDLNAActiveNow) && (rateDidChange || hostRateDidChange || tapMismatch) {
                        NSLog(
                            "[AudioProcessTapService] 🔄 Recreating Process Tap for 1:1 grid lock at %d Hz (prevTap=%d Hz, prevAgg=%d Hz)",
                            r,
                            Int(tapCurrent.rounded()),
                            Int(aggCurrent.rounded())
                        )
                        self.stopCaptureInternal()
                        self.sampleRate = r
                        self.startCaptureInternal(notifyEngineOnRateChange: notifyEngineOnRateChange)
                        if !AudioEngineController.shared.isHoldingTransportForHardwareClockLock {
                            self.clearTransientCrossGridBoundaryMute()
                        }
                    } else {
                        let status = self.applyAggregateNominalRateImmediate(r)
                        if status == noErr {
                            NSLog("[AudioProcessTapService] ✅ Aggregate device nominal sample rate requested: \(r) Hz")
                        } else {
                            NSLog("[AudioProcessTapService] ⚠️ Failed to set nominal sample rate on aggregate device: \(status)")
                        }
                        self.ensureAggregateInputStreamFloat32Format(self.aggregateDeviceID, sampleRate: Double(r))
                        let immediateActual = self.readAggregateNominalRate()
                        let immediateTap = self.readUnderlyingTapSampleRate()
                        self.rateConvergenceGeneration &+= 1
                        let convGen = self.rateConvergenceGeneration
                        if immediateActual > 0
                            && abs(immediateActual - Double(r)) < 1.0
                            && (immediateTap <= 0 || abs(immediateTap - Double(r)) < 1.0) {
                            if RoomAcousticService.shared.isLocalPassthroughEQActive {
                                RoomAcousticService.shared.resetLocalPassthroughBufferForRateTransition(sampleRateHz: immediateActual)
                            }
                            if self.shouldPropagateConvergedTapRateToEngine(
                                effectiveTarget: r,
                                requestedRate: rawRate,
                                notifyEngineOnRateChange: notifyEngineOnRateChange
                            ) {
                                AudioEngineController.shared.requestSourceSampleRateChange(Double(r))
                            }
                        } else {
                            // CoreAudio aggregate / Music.app AUHAL rate adaptation is asynchronous (~100-300 ms);
                            // NEVER overwrite `self.sampleRate` with the stale pre-commit readback — schedule convergence instead!
                            self.scheduleAggregateRateConvergence(
                                requestedRate: r,
                                generation: convGen,
                                notifyEngineOnRateChange: notifyEngineOnRateChange
                            )
                        }
                    }
                }
            } else if self.shouldPropagateConvergedTapRateToEngine(
                effectiveTarget: r,
                requestedRate: rawRate,
                notifyEngineOnRateChange: notifyEngineOnRateChange
            ) {
                AudioEngineController.shared.requestSourceSampleRateChange(Double(r))
            }
        }
        if formatChanged {
            self.clearStreamFloatRingFromConsumerSafely()
            self.chunkAccumulator.removeAll()
        }
    }

    internal static func discoverAppleMusicAudioObjectIDs() -> [AudioObjectID] {
        guard #available(macOS 14.2, *) else { return [] }
        let musicPid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first?.processIdentifier ?? -1
        let selfPid = ProcessInfo.processInfo.processIdentifier

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &processIDs) == noErr else {
            return []
        }

        var matched: [AudioObjectID] = []
        for objID in processIDs {
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var objPID: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            let gotPid = (AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &objPID) == noErr)

            if gotPid && objPID == musicPid && musicPid > 0 {
                matched.append(objID)
                continue
            }
            if gotPid && objPID == selfPid {
                continue
            }

            var bundleAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var bundleRef: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(objID, &bundleAddr, 0, nil, &bundleSize, &bundleRef) == noErr,
               let bStr = bundleRef?.takeRetainedValue() as String? {
                if bStr == "com.apple.Music" {
                    matched.append(objID)
                    continue
                }
            }

            if gotPid && objPID > 0 {
                var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                let len = proc_pidpath(objPID, &pathBuf, UInt32(pathBuf.count))
                if len > 0 {
                    let path = String(cString: pathBuf)
                    if path.hasSuffix("/Music.app/Contents/MacOS/Music") {
                        matched.append(objID)
                    }
                }
            }
        }
        return matched
    }

    /// Queries macOS CoreAudio HAL (`kAudioProcessPropertyIsRunningOutput`) in `< 0.1 ms`
    /// without AppleScript IPC to check whether `Music.app` is actively rendering audio frames.
    public static func isMusicAppRunningAudioOutput() -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        let targetObjIDs = discoverAppleMusicAudioObjectIDs()
        guard !targetObjIDs.isEmpty else { return false }
        for objID in targetObjIDs {
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var isRunning: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(objID, &runAddr, 0, nil, &runSize, &isRunning) == noErr, isRunning != 0 {
                return true
            }
        }
        return false
    }

    /// Гарантирует, что входной поток `AMR Tap Aggregate` отдаёт в `AudioDeviceIOProc`
    /// канонический 32-битный Native-Endian `Float32` (а не сырой целочисленный PCM при пересборке `CATapDescription`),
    /// дожидается фиксации `VirtualFormat` в `coreaudiod` и сохраняет фактический `AudioStreamBasicDescription` для RT-декодера.
    @discardableResult
    internal func ensureAggregateInputStreamFloat32Format(
        _ aggregateID: AudioObjectID,
        sampleRate: Double
    ) -> AudioStreamBasicDescription? {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &streamsAddr, 0, nil, &streamsSize) == noErr,
              streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) else {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            hasActiveInputStreamASBD = false
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            return nil
        }
        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streamIDs = [AudioStreamID](repeating: 0, count: streamCount)
        guard AudioObjectGetPropertyData(aggregateID, &streamsAddr, 0, nil, &streamsSize, &streamIDs) == noErr else {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            hasActiveInputStreamASBD = false
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            return nil
        }

        var resolvedPrimaryASBD: AudioStreamBasicDescription? = nil
        for sid in streamIDs where sid != 0 {
            var fmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyVirtualFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var curFmt = AudioStreamBasicDescription()
            var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioObjectGetPropertyData(sid, &fmtAddr, 0, nil, &fmtSize, &curFmt) == noErr else {
                continue
            }
            let isFloat32 = Self.isCanonicalNativeFloat32Stream(curFmt)
            if !isFloat32 || (sampleRate >= 44_100.0 && abs(curFmt.mSampleRate - sampleRate) >= 1.0) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(sid, &fmtAddr, &settable) == noErr, settable.boolValue {
                    let ch = max(1, curFmt.mChannelsPerFrame)
                    let nonInterleaved = (curFmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
                    var desired = AudioStreamBasicDescription(
                        mSampleRate: (sampleRate >= 44_100.0) ? sampleRate : curFmt.mSampleRate,
                        mFormatID: kAudioFormatLinearPCM,
                        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (nonInterleaved ? kAudioFormatFlagIsNonInterleaved : 0),
                        mBytesPerPacket: nonInterleaved ? 4 : (4 * ch),
                        mFramesPerPacket: 1,
                        mBytesPerFrame: nonInterleaved ? 4 : (4 * ch),
                        mChannelsPerFrame: ch,
                        mBitsPerChannel: 32,
                        mReserved: 0
                    )
                    if AudioObjectSetPropertyData(sid, &fmtAddr, 0, nil, fmtSize, &desired) == noErr {
                        for _ in 0..<10 {
                            var readBack = AudioStreamBasicDescription()
                            var rbSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                            if AudioObjectGetPropertyData(sid, &fmtAddr, 0, nil, &rbSize, &readBack) == noErr {
                                curFmt = readBack
                                let committedFloat = Self.isCanonicalNativeFloat32Stream(readBack)
                                let committedRate = (sampleRate < 44_100.0) || (abs(readBack.mSampleRate - sampleRate) < 1.0)
                                if committedFloat && committedRate {
                                    break
                                }
                            }
                            usleep(3_000)
                        }
                    }
                }
            }
            if resolvedPrimaryASBD == nil {
                resolvedPrimaryASBD = curFmt
            }
        }

        os_unfair_lock_lock(&mutingGuardSpinLock)
        if let primary = resolvedPrimaryASBD {
            activeInputStreamASBD = primary
            hasActiveInputStreamASBD = true
        } else {
            hasActiveInputStreamASBD = false
        }
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return resolvedPrimaryASBD
    }

    internal func installActiveTapPropertyListenersOnQueue(
        tapID: AudioObjectID,
        aggregateID: AudioObjectID
    ) {
        removeActiveTapPropertyListenersOnQueue()

        if #available(macOS 14.2, *), tapID != 0 {
            var tapFmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let tapBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleActiveTapFormatDriftOnQueue()
            }
            if AudioObjectAddPropertyListenerBlock(tapID, &tapFmtAddr, self.queue, tapBlock) == noErr {
                self.tapFormatListenerBlock = tapBlock
            }
        }

        if aggregateID != 0 {
            var rateAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            let aggBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleActiveTapFormatDriftOnQueue()
            }
            let r1 = AudioObjectAddPropertyListenerBlock(aggregateID, &rateAddr, self.queue, aggBlock)
            let r2 = AudioObjectAddPropertyListenerBlock(aggregateID, &streamsAddr, self.queue, aggBlock)
            if r1 == noErr || r2 == noErr {
                self.aggDeviceListenerBlock = aggBlock
            }

            var streamsSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(aggregateID, &streamsAddr, 0, nil, &streamsSize) == noErr,
               streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
                let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
                var streamIDs = [AudioStreamID](repeating: 0, count: count)
                if AudioObjectGetPropertyData(aggregateID, &streamsAddr, 0, nil, &streamsSize, &streamIDs) == noErr {
                    for sid in streamIDs where sid != 0 {
                        var vFmtAddr = AudioObjectPropertyAddress(
                            mSelector: kAudioStreamPropertyVirtualFormat,
                            mScope: kAudioObjectPropertyScopeGlobal,
                            mElement: kAudioObjectPropertyElementMain
                        )
                        var pFmtAddr = AudioObjectPropertyAddress(
                            mSelector: kAudioStreamPropertyPhysicalFormat,
                            mScope: kAudioObjectPropertyScopeGlobal,
                            mElement: kAudioObjectPropertyElementMain
                        )
                        let sBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                            guard let self = self else { return }
                            var fmtAddr = AudioObjectPropertyAddress(
                                mSelector: kAudioStreamPropertyVirtualFormat,
                                mScope: kAudioObjectPropertyScopeGlobal,
                                mElement: kAudioObjectPropertyElementMain
                            )
                            var curFmt = AudioStreamBasicDescription()
                            var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                            if AudioObjectGetPropertyData(sid, &fmtAddr, 0, nil, &fmtSize, &curFmt) == noErr {
                                os_unfair_lock_lock(&self.mutingGuardSpinLock)
                                self.activeInputStreamASBD = curFmt
                                self.hasActiveInputStreamASBD = true
                                os_unfair_lock_unlock(&self.mutingGuardSpinLock)
                            }
                            self.handleActiveTapFormatDriftOnQueue()
                        }
                        let s1 = AudioObjectAddPropertyListenerBlock(sid, &vFmtAddr, self.queue, sBlock)
                        let s2 = AudioObjectAddPropertyListenerBlock(sid, &pFmtAddr, self.queue, sBlock)
                        if s1 == noErr || s2 == noErr {
                            self.aggStreamListenerEntries.append((streamID: sid, block: sBlock))
                        }
                    }
                }
            }
        }

        let hostDevID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
        if hostDevID != 0 && hostDevID != aggregateID {
            var globalBufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var outBufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let hostBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self = self,
                      !self.isTestingEnv,
                      self.isRealTapActive,
                      !self.isClockAnchoredActiveTap,
                      self.aggregateDeviceID != 0 else {
                    return
                }
                let hostFrames = self.readDeviceBufferFrameSize(hostDevID)
                if hostFrames > self.configuredAggregateBufferFrameSize {
                    self.configureOptimalTapBufferSize(self.aggregateDeviceID, sampleRate: self.sampleRate)
                }
            }
            let h1 = AudioObjectAddPropertyListenerBlock(hostDevID, &globalBufAddr, self.queue, hostBlock)
            let h2 = AudioObjectAddPropertyListenerBlock(hostDevID, &outBufAddr, self.queue, hostBlock)
            if h1 == noErr || h2 == noErr {
                self.hostOutputDeviceIDForListener = hostDevID
                self.hostOutputDeviceBufferListenerBlock = hostBlock
            }
        }
    }

    internal func removeActiveTapPropertyListenersOnQueue() {
        if let hostBlock = hostOutputDeviceBufferListenerBlock, hostOutputDeviceIDForListener != 0 {
            var globalBufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var outBufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(hostOutputDeviceIDForListener, &globalBufAddr, self.queue, hostBlock)
            _ = AudioObjectRemovePropertyListenerBlock(hostOutputDeviceIDForListener, &outBufAddr, self.queue, hostBlock)
        }
        hostOutputDeviceBufferListenerBlock = nil
        hostOutputDeviceIDForListener = 0
        if #available(macOS 14.2, *), let tapBlock = tapFormatListenerBlock, tapObjectID != 0 {
            var tapFmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(tapObjectID, &tapFmtAddr, self.queue, tapBlock)
        }
        tapFormatListenerBlock = nil

        if let aggBlock = aggDeviceListenerBlock, aggregateDeviceID != 0 {
            var rateAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(aggregateDeviceID, &rateAddr, self.queue, aggBlock)
            _ = AudioObjectRemovePropertyListenerBlock(aggregateDeviceID, &streamsAddr, self.queue, aggBlock)
        }
        aggDeviceListenerBlock = nil

        if !aggStreamListenerEntries.isEmpty {
            var vFmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyVirtualFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pFmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            for entry in aggStreamListenerEntries where entry.streamID != 0 {
                _ = AudioObjectRemovePropertyListenerBlock(entry.streamID, &vFmtAddr, self.queue, entry.block)
                _ = AudioObjectRemovePropertyListenerBlock(entry.streamID, &pFmtAddr, self.queue, entry.block)
            }
            aggStreamListenerEntries.removeAll()
        }
    }

    internal func startCaptureInternal(
        notifyEngineOnRateChange: Bool = false,
        isPostDecoderRelatch: Bool = false
    ) {
        guard !isTestingEnv else { return }
        guard !isRealTapActive else { return }
        self.passivePausedSinceMono = nil

        guard #available(macOS 14.2, *) else {
            NSLog("[AudioProcessTapService] ⚠️ CoreAudio Process Tap requires macOS 14.2+. Running silence generator fallback.")
            startSilenceGenerator()
            isCapturing = true
            return
        }

        let targetObjectIDs = Self.discoverAppleMusicAudioObjectIDs()
        guard !targetObjectIDs.isEmpty else {
            NSLog("[AudioProcessTapService] ⚠️ Apple Music audio object not found in HAL list yet. Running silence generator fallback.")
            startSilenceGenerator()
            isCapturing = true
            return
        }

        self.tappedProcessObjectIDs = Set(targetObjectIDs)
        NSLog("[AudioProcessTapService] 🎯 Found CoreAudio process object IDs: \(targetObjectIDs)")
        let desiredStartRate = self.sampleRate
        let hostCapableRate = self.resolveEffectiveTapSampleRate(forRequestedRate: desiredStartRate)
        let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer
            || AudioEngineController.shared.isActiveOrStartingDSPPipelineHook
            || RoomAcousticService.shared.isLocalPassthroughEQActive
        self.isTapMuted = shouldMute

        let anchorHost = resolveTapClockAnchorHostDevice(
            desiredRateHz: desiredStartRate,
            hostCapableRateHz: hostCapableRate,
            shouldMute: shouldMute
        )

        var newTapID: AudioObjectID = 0
        var tapStatus: OSStatus = -1
        var usedStreamScopedTap = false
        if let anchor = anchorHost {
            let processIDNumbers = targetObjectIDs.map { NSNumber(value: $0) }
            let streamTapDesc = CATapDescription(
                __processes: processIDNumbers,
                andDeviceUID: anchor.uid,
                withStream: 0
            )
            streamTapDesc.name = "AMR Live Tap"
            streamTapDesc.isPrivate = true
            streamTapDesc.muteBehavior = shouldMute ? .muted : .unmuted
            tapStatus = AudioHardwareCreateProcessTap(streamTapDesc, &newTapID)
            if tapStatus == noErr && newTapID != 0 {
                usedStreamScopedTap = true
            } else {
                NSLog(
                    "[AudioProcessTapService] ⚠️ Stream-scoped Process Tap on '%@' stream 0 returned %d — falling back to stereoMixdownOfProcesses",
                    anchor.uid,
                    tapStatus
                )
                newTapID = 0
            }
        }
        if !usedStreamScopedTap {
            let tapDesc = CATapDescription(stereoMixdownOfProcesses: targetObjectIDs)
            tapDesc.name = "AMR Live Tap"
            tapDesc.isPrivate = true
            tapDesc.muteBehavior = shouldMute ? .muted : .unmuted
            tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        }
        guard tapStatus == noErr else {
            NSLog("[AudioProcessTapService] ❌ AudioHardwareCreateProcessTap failed with OSStatus \(tapStatus)")
            self.isTapMuted = false
            self.isClockAnchoredActiveTap = false
            self.activeClockAnchorDeviceUID = ""
            syncRealTapActiveFlag()
            startSilenceGenerator()
            isCapturing = true
            return
        }
        self.tapObjectID = newTapID
        NSLog(
            "[AudioProcessTapService] ✅ Process Tap created successfully (AudioObjectID: %u, streamScoped=%d, host='%@')",
            newTapID,
            usedStreamScopedTap ? 1 : 0,
            usedStreamScopedTap ? (anchorHost?.uid ?? "") : "global"
        )

        // Retrieve Tap UID
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var tapUIDRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let uidStatus = AudioObjectGetPropertyData(newTapID, &uidAddr, 0, nil, &uidSize, &tapUIDRef)
        guard uidStatus == noErr, let tapUID = tapUIDRef?.takeRetainedValue() as String? else {
            NSLog("[AudioProcessTapService] ❌ Failed to get tap UID: \(uidStatus)")
            AudioHardwareDestroyProcessTap(newTapID)
            self.tapObjectID = 0
            self.isTapMuted = false
            self.isClockAnchoredActiveTap = false
            self.activeClockAnchorDeviceUID = ""
            syncRealTapActiveFlag()
            return
        }

        // Create Private Aggregate Device (clock-anchored + drift-compensated to host output device when stream-scoped)
        let aggUID = "AMR-Tap-Aggregate-\(UUID().uuidString)"
        let preferredClockUID: String? = usedStreamScopedTap ? anchorHost?.uid : nil
        var newAggID: AudioObjectID = 0
        var aggStatus: OSStatus = -1
        var didAnchorClockToHost = false

        if let clockUID = preferredClockUID, !clockUID.isEmpty {
            let anchoredDict = Self.buildTapAggregateDeviceDictionary(
                aggregateUID: aggUID,
                tapUID: tapUID,
                clockDeviceUID: clockUID
            )
            aggStatus = AudioHardwareCreateAggregateDevice(anchoredDict as CFDictionary, &newAggID)
            if aggStatus == noErr && newAggID != 0 {
                didAnchorClockToHost = true
            } else {
                NSLog(
                    "[AudioProcessTapService] ⚠️ Clock-anchored Aggregate creation on '%@' returned %d — retrying tap-only aggregate",
                    clockUID,
                    aggStatus
                )
                newAggID = 0
            }
        }
        if !didAnchorClockToHost {
            let fallbackDict = Self.buildTapAggregateDeviceDictionary(
                aggregateUID: aggUID,
                tapUID: tapUID,
                clockDeviceUID: nil
            )
            aggStatus = AudioHardwareCreateAggregateDevice(fallbackDict as CFDictionary, &newAggID)
        }
        guard aggStatus == noErr else {
            NSLog("[AudioProcessTapService] ❌ AudioHardwareCreateAggregateDevice failed: \(aggStatus)")
            AudioHardwareDestroyProcessTap(newTapID)
            self.tapObjectID = 0
            self.isTapMuted = false
            self.isClockAnchoredActiveTap = false
            self.activeClockAnchorDeviceUID = ""
            syncRealTapActiveFlag()
            return
        }
        self.aggregateDeviceID = newAggID
        self.isClockAnchoredActiveTap = didAnchorClockToHost
        self.activeClockAnchorDeviceUID = didAnchorClockToHost ? (anchorHost?.uid ?? "") : ""
        syncRealTapActiveFlag()
        NSLog(
            "[AudioProcessTapService] ✅ Aggregate Device created (AudioObjectID: %u, clockAnchored=%d, clockDevice='%@')",
            newAggID,
            didAnchorClockToHost ? 1 : 0,
            self.activeClockAnchorDeviceUID
        )

        // Read Aggregate Nominal Sample Rate FIRST — skip `SetPropertyData` completely when clock-anchored aggregate
        // already inherited `desiredStartRate` (avoiding `HALS_MultiTap_Engine::UnregisterIOContext/RegisterIOContext` churn).
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var actualRate: Float64 = 0
        var initialRateSize = UInt32(MemoryLayout<Float64>.size)
        let hasInitialRate = (AudioObjectGetPropertyData(newAggID, &rateAddr, 0, nil, &initialRateSize, &actualRate) == noErr && actualRate > 0)
        let initialRounded = hasInitialRate ? Int(round(actualRate)) : 0
        let needsNominalRateMutation = !hasInitialRate
            || (initialRounded != desiredStartRate && initialRounded != hostCapableRate)

        if needsNominalRateMutation {
            var targetRate = Float64(desiredStartRate)
            let rateSize = UInt32(MemoryLayout<Float64>.size)
            let rateStatus = AudioObjectSetPropertyData(newAggID, &rateAddr, 0, nil, rateSize, &targetRate)
            if rateStatus == noErr {
                NSLog("[AudioProcessTapService] ✅ Aggregate device nominal sample rate set to \(desiredStartRate) Hz")
            } else {
                NSLog("[AudioProcessTapService] ⚠️ Failed to set aggregate nominal sample rate to \(desiredStartRate) Hz: \(rateStatus)")
            }

            for pollIdx in 0..<12 {
                var actualSize = UInt32(MemoryLayout<Float64>.size)
                if AudioObjectGetPropertyData(newAggID, &rateAddr, 0, nil, &actualSize, &actualRate) == noErr && actualRate > 0 {
                    let rounded = Int(round(actualRate))
                    if rounded == desiredStartRate || rounded == hostCapableRate {
                        break
                    }
                }
                if pollIdx < 11 {
                    usleep(4_000)
                }
            }
        }

        var observedAggRateHz = desiredStartRate
        if actualRate > 0 {
            let confirmedInt = Int(round(actualRate))
            observedAggRateHz = confirmedInt
            if confirmedInt == desiredStartRate || confirmedInt == hostCapableRate {
                self.sampleRate = confirmedInt
                if RoomAcousticService.shared.isLocalPassthroughEQActive {
                    RoomAcousticService.shared.notifyLocalOutputFormatChanged(sampleRateHz: actualRate)
                    RoomAcousticService.shared.resetLocalPassthroughBufferForRateTransition(sampleRateHz: actualRate)
                }
                if self.shouldPropagateConvergedTapRateToEngine(
                    effectiveTarget: confirmedInt,
                    requestedRate: desiredStartRate,
                    notifyEngineOnRateChange: notifyEngineOnRateChange
                ) {
                    AudioEngineController.shared.requestSourceSampleRateChange(Double(confirmedInt))
                }
            }
        }
        ensureAggregateInputStreamFloat32Format(newAggID, sampleRate: Double(self.sampleRate))
        configureOptimalTapBufferSize(newAggID, sampleRate: self.sampleRate)
        let underlyingTapHz = Int(readUnderlyingTapSampleRate().rounded())
        NSLog(
            "[AudioProcessTapService] 🎛️ Tap active rate: \(self.sampleRate) Hz (agg=\(observedAggRateHz) Hz, kAudioTapPropertyFormat=\(underlyingTapHz) Hz, buf=\(self.configuredAggregateBufferFrameSize)f, anchored=\(didAnchorClockToHost ? 1 : 0)), channels: \(self.channels), bits: \(self.bitsPerSample)"
        )
        if (underlyingTapHz > 0 && abs(underlyingTapHz - desiredStartRate) >= 1)
            || abs(observedAggRateHz - desiredStartRate) >= 1
            || abs(self.sampleRate - desiredStartRate) >= 1 {
            self.rateConvergenceGeneration &+= 1
            let convGen = self.rateConvergenceGeneration
            self.scheduleAggregateRateConvergence(
                requestedRate: desiredStartRate,
                generation: convGen,
                notifyEngineOnRateChange: false
            )
        }

        let isClockAnchoredAndRateLocked = didAnchorClockToHost
            && (underlyingTapHz <= 0 || abs(underlyingTapHz - self.sampleRate) < 1)
            && abs(observedAggRateHz - self.sampleRate) < 1

        let awaitingDecoder = BitPerfectLogMonitor.shared.isAwaitingLiveDecoderStartup
        let logStreamLive = BitPerfectLogMonitor.shared.isLiveLogStreamRunningOrSimulated
        let musicOutRunning = Self.isMusicAppRunningAudioOutput()
        let holdingTransport = AudioEngineController.shared.isHoldingTransportForHardwareClockLock
        let clockSwitched = self.hasVirtualHostClockSwitchedSinceLastLiveRelatch
        let armDecision = Self.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: isPostDecoderRelatch,
            shouldMute: shouldMute,
            awaitingDecoder: awaitingDecoder,
            virtualHostClockSwitchedSinceLastLiveRelatch: clockSwitched,
            isHoldingTransportForClockLock: holdingTransport,
            isClockAnchoredAndRateLocked: isClockAnchoredAndRateLocked
        )
        let needsRelatch = armDecision.needsRelatch
        let suppressPreDecoder = armDecision.suppressPreRelatchAudio
        self.postDecoderFallbackGraceUsed = false
        self.postDecoderFallbackPollCount = 0
        os_unfair_lock_lock(&self.mutingGuardSpinLock)
        self.isAwaitingPostDecoderTapRelatchFlag = needsRelatch
        self.relatchAwaitingLiveDecoderLogFlag = needsRelatch && awaitingDecoder && logStreamLive
        self.suppressPreDecoderAudioUntilRelatchFlag = suppressPreDecoder
        self.suppressPreDecoderDeadlineNs = 0
        self.hasObservedNonZeroPreRelatchInputFlag = false
        if isPostDecoderRelatch || (shouldMute && !needsRelatch) {
            self._virtualHostClockSwitchedSinceLastLiveRelatch = false
        }
        os_unfair_lock_unlock(&self.mutingGuardSpinLock)
        if needsRelatch {
            NSLog(
                "[AudioProcessTapService] ⏳ Armed post-decoder Process Tap relatch (awaitingDecoder=%d, clockSwitched=%d, holdingTransport=%d, logLive=%d, musicRunning=%d, suppressPreDecoder=%d)",
                awaitingDecoder ? 1 : 0,
                clockSwitched ? 1 : 0,
                holdingTransport ? 1 : 0,
                logStreamLive ? 1 : 0,
                musicOutRunning ? 1 : 0,
                suppressPreDecoder ? 1 : 0
            )
        }

        installActiveTapPropertyListenersOnQueue(tapID: newTapID, aggregateID: newAggID)

        // Setup IOProc Callback
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let ioCallback: AudioDeviceIOProc = { (_, _, inInputData, _, _, _, inClientData) -> OSStatus in
            guard let clientData = inClientData else { return noErr }
            let service = Unmanaged<AudioProcessTapService>.fromOpaque(clientData).takeUnretainedValue()
            service.processCoreAudioInput(inInputData: inInputData)
            return noErr
        }

        var newProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(newAggID, ioCallback, selfPtr, &newProcID)
        guard procStatus == noErr, let procID = newProcID else {
            NSLog("[AudioProcessTapService] ❌ AudioDeviceCreateIOProcID failed: \(procStatus)")
            removeActiveTapPropertyListenersOnQueue()
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            self.hasActiveInputStreamASBD = false
            self._isClockAnchoredActiveTap = false
            self.isAwaitingPostDecoderTapRelatchFlag = false
            self.relatchAwaitingLiveDecoderLogFlag = false
            self.suppressPreDecoderAudioUntilRelatchFlag = false
            self.suppressPreDecoderDeadlineNs = 0
            self.hasObservedNonZeroPreRelatchInputFlag = false
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
            self.activeClockAnchorDeviceUID = ""
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            self.aggregateDeviceID = 0
            self.tapObjectID = 0
            self.isTapMuted = false
            syncRealTapActiveFlag()
            return
        }
        self.ioProcID = procID

        let startStatus = AudioDeviceStart(newAggID, procID)
        if startStatus == noErr {
            self.isCapturing = true
            let startWallNow = Date()
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            self.lastTapCaptureStartWallDate = startWallNow
            self.midTrackRelatchMuteDeadlineNs = 0
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
            let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
            os_unfair_lock_lock(&self.silenceSpinLock)
            self.lastAudioReceivedTimeMono = nowMono
            self.lastNonZeroAudioTimeMono = nowMono
            self.lastTapCaptureStartMono = nowMono
            self.mutedZeroSignalAccumulatedSec = 0.0
            self.dspZeroSignalAccumulatedSec = 0.0
            self.hasDeliveredNonZeroAudioForCurrentTapCycle = false
            self.consecutiveSilentTapBlocks = 0
            os_unfair_lock_unlock(&self.silenceSpinLock)
            NSLog("[AudioProcessTapService] 🚀 Audio capture started successfully at \(self.sampleRate) Hz \(self.bitsPerSample)-bit")
        } else {
            NSLog("[AudioProcessTapService] ❌ AudioDeviceStart failed: \(startStatus)")
            removeActiveTapPropertyListenersOnQueue()
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            self.hasActiveInputStreamASBD = false
            self._isClockAnchoredActiveTap = false
            self.isAwaitingPostDecoderTapRelatchFlag = false
            self.relatchAwaitingLiveDecoderLogFlag = false
            self.suppressPreDecoderAudioUntilRelatchFlag = false
            self.suppressPreDecoderDeadlineNs = 0
            self.hasObservedNonZeroPreRelatchInputFlag = false
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
            self.activeClockAnchorDeviceUID = ""
            AudioDeviceDestroyIOProcID(newAggID, procID)
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            self.ioProcID = nil
            self.aggregateDeviceID = 0
            self.tapObjectID = 0
            self.isTapMuted = false
            syncRealTapActiveFlag()
            return
        }

        startSilenceGenerator()
    }

    internal func stopCaptureInternal() {
        rateConvergenceGeneration &+= 1
        passivePausedSinceMono = nil
        postDecoderRelatchWorkItem?.cancel()
        postDecoderRelatchWorkItem = nil
        postDecoderFallbackPollWorkItem?.cancel()
        postDecoderFallbackPollWorkItem = nil
        midTrackPrebufferRelatchWorkItem?.cancel()
        midTrackPrebufferRelatchWorkItem = nil
        sameTrackQueueRebuildWorkItem?.cancel()
        sameTrackQueueRebuildWorkItem = nil
        postDecoderFallbackPollCount = 0
        postDecoderFallbackGraceUsed = false
        guard isCapturing || isRealTapActive else {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            hasActiveInputStreamASBD = false
            _isClockAnchoredActiveTap = false
            midTrackRelatchMuteDeadlineNs = 0
            isAwaitingPostDecoderTapRelatchFlag = false
            relatchAwaitingLiveDecoderLogFlag = false
            suppressPreDecoderAudioUntilRelatchFlag = false
            suppressPreDecoderDeadlineNs = 0
            hasObservedNonZeroPreRelatchInputFlag = false
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            activeClockAnchorDeviceUID = ""
            return
        }
        stopSilenceGenerator()
        silenceTickCount = 0
        removeActiveTapPropertyListenersOnQueue()

        if let procID = ioProcID, aggregateDeviceID != 0 {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            self.ioProcID = nil
        }

        if aggregateDeviceID != 0 {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            self.aggregateDeviceID = 0
        }

        if #available(macOS 14.2, *) {
            if tapObjectID != 0 {
                AudioHardwareDestroyProcessTap(tapObjectID)
                self.tapObjectID = 0
            }
        }

        os_unfair_lock_lock(&mutingGuardSpinLock)
        self.hasActiveInputStreamASBD = false
        self._isClockAnchoredActiveTap = false
        self.midTrackRelatchMuteDeadlineNs = 0
        self.isAwaitingPostDecoderTapRelatchFlag = false
        self.relatchAwaitingLiveDecoderLogFlag = false
        self.suppressPreDecoderAudioUntilRelatchFlag = false
        self.suppressPreDecoderDeadlineNs = 0
        self.hasObservedNonZeroPreRelatchInputFlag = false
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        self.activeClockAnchorDeviceUID = ""

        self.isTapMuted = false
        self.tappedProcessObjectIDs.removeAll()
        os_unfair_lock_lock(&self.silenceSpinLock)
        self.consecutiveSilentTapBlocks = 0
        os_unfair_lock_unlock(&self.silenceSpinLock)
        syncRealTapActiveFlag()
        self.isCapturing = false
        self.streamFloatRingBuffer.reset()
        self.chunkAccumulator.removeAll()
        NSLog("[AudioProcessTapService] 🛑 Audio capture stopped and resources released.")
    }
}
