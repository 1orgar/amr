//
//  AudioEngineController+DeviceRouting.swift
//  AMRMac
//
//  USB DAC Eligibility, Anti-Oscillation Pinning, Silence Pre-Fill, Telemetry & Configuration Persistence.
//

import Accelerate
import CoreAudio
import Darwin
import Foundation

extension AudioEngineController {

    // MARK: - Silence Pre-Fill & Device Eligibility

    internal func prefillOutputSilence(route: SampleRateRouteDecision, frames: Int) {
        let clampedFrames = min(frames, 262_144)
        guard clampedFrames > 0 else { return }
        let wordCount = clampedFrames * 2
        let temp = UnsafeMutablePointer<Int32>.allocate(capacity: wordCount)
        defer { temp.deallocate() }

        if route.effectiveMode == .sdmDoP {
            DoPPackerState.fillSilenceStereo32(
                state: &dopPackerState,
                interleavedOutput: temp,
                frameCount: clampedFrames
            )
        } else {
            memset(temp, 0, wordCount * MemoryLayout<Int32>.stride)
        }
        _ = outputRingBuffer.write(from: temp, wordCount: wordCount)
    }

    /// Бесшовно завершает текущий поток при `canKeepHALOpen == true` (`hitless=1`) ПЕРЕД блокирующей перенастройкой
    /// `AMRHiResBridge` (`~145 мс`) и пересозданием `Process Tap` (`~30 мс`):
    /// 1. Вычитывает остаток входного аудио из `captureRingBuffer` (`<= 6 мс`) с плавной косинусной огибающей `fade-out` (`1.0 -> 0.0`);
    /// 2. Прогоняет `~4 мс` нулевых отсчётов через активный FIR-оверсэмплер и 7-й порядок интеграторов `ParallelStereoSDMExecutor`
    ///    (или `NOSZOHCompensator` + `NOSPCMDitherQuantizer`), плавно разряжая интеграторы к нулевому DC без ступеньки/щелчка;
    /// 3. Дополняет `outputRingBuffer` непрерывной подушкой тишины DoP (`0x05/0xFA` + `0x69`) / PCM (`minimumCushionMs`),
    ///    исключая опустошение буфера (`underrun`) и сбой чередования маркеров DoP на всём интервале переключения.
    /// Вызывается СТРОГО после `stopWorkerThreadOnly()` при эксклюзивном владении узлами конвейера.
    internal func bridgeHitlessTransitionTailAndCushion(
        prevRoute: SampleRateRouteDecision,
        cfg: EngineConfiguration,
        isLocalNativeDSD: Bool = false,
        minimumCushionMs: Int = 260
    ) {
        if !isLocalNativeDSD && !isInSilentStandby && prevRoute.effectiveMode != .bitPerfectPassthrough {
            let prevInRate = max(44_100, prevRoute.inputSampleRateHz)
            let prevTargetRate = max(prevInRate, prevRoute.targetModulatorRateHz)
            let maxFadeFrames = max(128, min(1_024, (prevInRate * 6) / 1_000))
            let fadeFrames = min(maxFadeFrames, captureRingBuffer.availableFramesToRead)
            let ringDownFrames = max(128, min(512, (prevInRate * 4) / 1_000))
            let totalTailFrames = fadeFrames + ringDownFrames

            let chunkCap = 128
            let osRatioCeil = max(16, Int(ceil(Double(prevTargetRate) / Double(prevInRate))) + 8)
            let maxOversampled = chunkCap * osRatioCeil + 64

            let floatInL = UnsafeMutablePointer<Float>.allocate(capacity: chunkCap)
            let floatInR = UnsafeMutablePointer<Float>.allocate(capacity: chunkCap)
            let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: chunkCap)
            let oversampledBuf = AlignedPlanarDoubleBuffer(capacityFrames: maxOversampled)
            let sdmStagingBuf = AlignedPlanarDoubleBuffer(capacityFrames: maxOversampled + 32)
            let maxDSDBytes = (maxOversampled + 32) / 8 + 16
            let dsdBytesL = UnsafeMutablePointer<UInt8>.allocate(capacity: maxDSDBytes)
            let dsdBytesR = UnsafeMutablePointer<UInt8>.allocate(capacity: maxDSDBytes)
            let maxWords = (maxOversampled + 32) * 2 + 32
            let packedWordsOut = UnsafeMutablePointer<Int32>.allocate(capacity: maxWords)
            defer {
                floatInL.deallocate()
                floatInR.deallocate()
                dsdBytesL.deallocate()
                dsdBytesR.deallocate()
                packedWordsOut.deallocate()
            }

            let initialGainScale = min(max(fadeEnvelope.currentGain, 0.0), 1.0)
            let modeSafeCapGain = Self.computeModeSafeHeadroomCapGain(
                effectiveMode: prevRoute.effectiveMode,
                inputRateHz: prevInRate,
                targetRateHz: prevTargetRate,
                deClipMode: .off,
                zohEnabled: cfg.zohCompensationEnabled
            )
            let oversampler: OversamplerBackend = (cfg.oversamplerBackend == .metalOverlapSave)
                ? metalOversampler
                : amxOversampler

            var cursor = 0
            while cursor < totalTailFrames {
                let chunkFrames = min(chunkCap, totalTailFrames - cursor)
                var filled = 0
                if cursor < fadeFrames {
                    let wantLive = min(chunkFrames, fadeFrames - cursor)
                    let gotLive = captureRingBuffer.readPlanar(intoLeft: floatInL, intoRight: floatInR, maxFrames: wantLive)
                    if gotLive > 0 {
                        vDSP_vspdp(floatInL, 1, inBuf.left, 1, vDSP_Length(gotLive))
                        vDSP_vspdp(floatInR, 1, inBuf.right, 1, vDSP_Length(gotLive))
                        filled = gotLive
                    }
                }
                if filled < chunkFrames {
                    let zeroCount = chunkFrames - filled
                    memset(inBuf.left.advanced(by: filled), 0, zeroCount * MemoryLayout<Double>.stride)
                    memset(inBuf.right.advanced(by: filled), 0, zeroCount * MemoryLayout<Double>.stride)
                }

                if filled > 0 {
                    headroomISP.processPlanarDoubleInPlace(
                        left: inBuf.left,
                        right: inBuf.right,
                        frameCount: filled,
                        maxLinearGainCap: modeSafeCapGain,
                        applyPreISPStage: prevRoute.effectiveMode != .hqNOSPCM
                    )
                    for i in 0..<filled {
                        let fadeIdx = cursor + i
                        let phase = min(1.0, Double(fadeIdx + 1) / Double(max(1, fadeFrames)))
                        let g = 0.5 * (1.0 + cos(Double.pi * phase)) * initialGainScale
                        inBuf.left[i] *= g
                        inBuf.right[i] *= g
                    }
                }
                cursor += chunkFrames

                let oversampledFrames = oversampler.oversampleStereoBlock(
                    inputL: inBuf.left,
                    inputR: inBuf.right,
                    inputFrames: chunkFrames,
                    inputRateHz: prevInRate,
                    targetRateHz: prevTargetRate,
                    outputBuffer: oversampledBuf
                )
                guard oversampledFrames > 0 else { continue }

                if prevRoute.effectiveMode == .sdmDoP {
                    let prevCarry = sdmCarryCount
                    let srcLeft: UnsafePointer<Double>
                    let srcRight: UnsafePointer<Double>
                    let totalAvailable: Int
                    if prevCarry > 0 {
                        let safeFrames = min(oversampledFrames, sdmStagingBuf.capacityFrames - prevCarry)
                        memcpy(sdmStagingBuf.left, sdmCarryL, prevCarry * MemoryLayout<Double>.stride)
                        memcpy(sdmStagingBuf.right, sdmCarryR, prevCarry * MemoryLayout<Double>.stride)
                        memcpy(sdmStagingBuf.left.advanced(by: prevCarry), oversampledBuf.left, safeFrames * MemoryLayout<Double>.stride)
                        memcpy(sdmStagingBuf.right.advanced(by: prevCarry), oversampledBuf.right, safeFrames * MemoryLayout<Double>.stride)
                        srcLeft = UnsafePointer(sdmStagingBuf.left)
                        srcRight = UnsafePointer(sdmStagingBuf.right)
                        totalAvailable = prevCarry + safeFrames
                    } else {
                        srcLeft = UnsafePointer(oversampledBuf.left)
                        srcRight = UnsafePointer(oversampledBuf.right)
                        totalAvailable = oversampledFrames
                    }

                    let alignedSamples = totalAvailable & ~15
                    let remSamples = totalAvailable - alignedSamples
                    if alignedSamples > 0 {
                        let dopFrames = alignedSamples >> 4
                        if outputRingBuffer.availableToWrite >= dopFrames * 2 {
                            let lookL = (totalAvailable > alignedSamples) ? srcLeft[alignedSamples] : srcLeft[alignedSamples - 1]
                            let lookR = (totalAvailable > alignedSamples) ? srcRight[alignedSamples] : srcRight[alignedSamples - 1]
                            sdmExecutor.processStereoBlock(
                                leftSamples: srcLeft,
                                rightSamples: srcRight,
                                sampleCount: alignedSamples,
                                lookaheadL: lookL,
                                lookaheadR: lookR,
                                leftDSDOut: dsdBytesL,
                                rightDSDOut: dsdBytesR,
                                allowCallerTimeConstraint: false,
                                callerAlreadyPromoted: false
                            )
                            DoPPackerState.packStereoDSDBytesToDoP32(
                                state: &dopPackerState,
                                dsdLeftBytes: dsdBytesL,
                                dsdRightBytes: dsdBytesR,
                                dopFrameCount: dopFrames,
                                interleavedOutput: packedWordsOut
                            )
                            _ = outputRingBuffer.write(from: packedWordsOut, wordCount: dopFrames * 2)
                        }
                    }
                    if remSamples > 0 {
                        memcpy(sdmCarryL, srcLeft.advanced(by: alignedSamples), remSamples * MemoryLayout<Double>.stride)
                        memcpy(sdmCarryR, srcRight.advanced(by: alignedSamples), remSamples * MemoryLayout<Double>.stride)
                    }
                    sdmCarryCount = remSamples
                } else {
                    if cfg.zohCompensationEnabled {
                        nosZOHCompensator.processStereoInPlace(
                            left: oversampledBuf.left,
                            right: oversampledBuf.right,
                            frameCount: oversampledFrames,
                            phaseMode: cfg.phaseMode
                        )
                    }
                    if cfg.ispProtectionEnabled {
                        nosTruePeakLimiter.updateSampleRate(prevTargetRate)
                        nosTruePeakLimiter.processStereoInPlace(
                            left: oversampledBuf.left,
                            right: oversampledBuf.right,
                            frameCount: oversampledFrames
                        )
                    }
                    let rawHwBits = halManager.rtPhysicalWireBitDepth
                    let hwBits = rawHwBits >= 16 ? rawHwBits : 24
                    let ladderBits = NOSPCMDitherQuantizer.resolveEffectiveLadderBits(
                        mode: nosQuantizerL.mode,
                        negotiatedHardwareBits: hwBits
                    )
                    nosQuantizerL.targetBits = ladderBits
                    nosQuantizerR.targetBits = ladderBits
                    nosQuantizerL.sampleRateHz = prevTargetRate
                    nosQuantizerR.sampleRateHz = prevTargetRate
                    if outputRingBuffer.availableToWrite >= oversampledFrames * 2 {
                        NOSPCMDitherQuantizer.quantizeStereoBlock(
                            left: oversampledBuf.left,
                            right: oversampledBuf.right,
                            frameCount: oversampledFrames,
                            quantizerL: &nosQuantizerL,
                            quantizerR: &nosQuantizerR,
                            interleavedOut: packedWordsOut
                        )
                        _ = outputRingBuffer.write(from: packedWordsOut, wordCount: oversampledFrames * 2)
                    }
                }
            }

            // Дожимаем остаток `sdmCarryCount` (`1..15` отсчётов), дополненный нулями до 16 отсчётов (1 кадр DoP)
            if prevRoute.effectiveMode == .sdmDoP && sdmCarryCount > 0 && outputRingBuffer.availableToWrite >= 2 {
                memcpy(sdmStagingBuf.left, sdmCarryL, sdmCarryCount * MemoryLayout<Double>.stride)
                memcpy(sdmStagingBuf.right, sdmCarryR, sdmCarryCount * MemoryLayout<Double>.stride)
                let pad = 16 - sdmCarryCount
                memset(sdmStagingBuf.left.advanced(by: sdmCarryCount), 0, pad * MemoryLayout<Double>.stride)
                memset(sdmStagingBuf.right.advanced(by: sdmCarryCount), 0, pad * MemoryLayout<Double>.stride)
                sdmExecutor.processStereoBlock(
                    leftSamples: UnsafePointer(sdmStagingBuf.left),
                    rightSamples: UnsafePointer(sdmStagingBuf.right),
                    sampleCount: 16,
                    lookaheadL: 0.0,
                    lookaheadR: 0.0,
                    leftDSDOut: dsdBytesL,
                    rightDSDOut: dsdBytesR,
                    allowCallerTimeConstraint: false,
                    callerAlreadyPromoted: false
                )
                DoPPackerState.packStereoDSDBytesToDoP32(
                    state: &dopPackerState,
                    dsdLeftBytes: dsdBytesL,
                    dsdRightBytes: dsdBytesR,
                    dopFrameCount: 1,
                    interleavedOutput: packedWordsOut
                )
                _ = outputRingBuffer.write(from: packedWordsOut, wordCount: 2)
                sdmCarryCount = 0
            }
        }

        let targetCushionFrames = max(8_192, (prevRoute.dopCarrierRateHz * max(50, minimumCushionMs)) / 1_000)
        let currentFrames = outputRingBuffer.availableToRead / 2
        if currentFrames < targetCushionFrames {
            prefillOutputSilence(route: prevRoute, frames: targetCushionFrames - currentFrames)
        }
    }

    internal func supportsDoPCarrier(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0, HALDeviceManager.isEligibleExternalDACDevice(deviceID) else { return false }
        let rates = halManager.supportedSampleRates(deviceID: deviceID)
        return rates.contains(where: { $0 >= 176_399.0 })
    }

    public nonisolated func isDeviceEligible(_ device: AudioOutputDevice, for mode: DSPEngineMode) -> Bool {
        switch mode {
        case .bitPerfectPassthrough:
            return true
        case .hqNOSPCM:
            return device.supportsNOS
        case .sdmDoP:
            return device.supportsDSDDoP
        }
    }

    public struct USBDACAvailabilitySummary: Sendable, Equatable {
        public let hasEligibleUSBDAC: Bool
        public let supportsNOS: Bool
        public let supportsDSDDoP: Bool
        public let maxDSDRate: Int
        public let activeTransportType: String
        public let eligibleDeviceName: String?
        public let unselectedConnectedDACName: String?

        public init(
            hasEligibleUSBDAC: Bool,
            supportsNOS: Bool,
            supportsDSDDoP: Bool,
            maxDSDRate: Int,
            activeTransportType: String,
            eligibleDeviceName: String?,
            unselectedConnectedDACName: String? = nil
        ) {
            self.hasEligibleUSBDAC = hasEligibleUSBDAC
            self.supportsNOS = supportsNOS
            self.supportsDSDDoP = supportsDSDDoP
            self.maxDSDRate = maxDSDRate
            self.activeTransportType = activeTransportType
            self.eligibleDeviceName = eligibleDeviceName
            self.unselectedConnectedDACName = unselectedConnectedDACName
        }

        public func isModeSupported(_ mode: DSPEngineMode, dsdRate: DSDRateMultiplier? = nil) -> Bool {
            switch mode {
            case .bitPerfectPassthrough:
                return true
            case .hqNOSPCM:
                return supportsNOS
            case .sdmDoP:
                guard supportsDSDDoP else { return false }
                if let reqRate = dsdRate {
                    // DSD512 (22.58 / 24.58 МГц) разрешён ТОЛЬКО на сетевых UPnP Native DSD рендерерах (maxDSDRate >= 512);
                    // для локальных USB ЦАП (DoP <= 768 кГц, maxDSDRate <= 256) DSD512 строго заблокирован.
                    if reqRate.rawValue > 256 {
                        return maxDSDRate >= reqRate.rawValue
                    }
                    return maxDSDRate >= reqRate.rawValue || maxDSDRate >= 64
                }
                return true
            }
        }
    }

    /// Pure deterministic evaluator for whether DSD (DoP) / HQ NOS PCM modes & presets should be unlocked.
    /// When `targetDeviceUID` is `nil` (follow macOS Default Output), presets unlock ONLY if the currently selected
    /// Default Output device itself is an eligible external USB/Thunderbolt DAC (or is currently held in Hog Mode by AMR),
    /// NEVER merely because an unselected USB DAC was powered on while built-in speakers / AirPods remain Default Output.
    public nonisolated static func evaluateUSBDACAvailability(
        devices: [AudioOutputDevice],
        defaultDevice: AudioOutputDevice?,
        targetDeviceUID: String? = nil,
        activeHoggedDeviceUID: String? = nil,
        pinnedAutoDeviceUID: String? = nil
    ) -> USBDACAvailabilitySummary {
        let filtered = devices.filter {
            !$0.name.contains("AMR Tap Aggregate") && !$0.uid.contains("AMR-Tap-Aggregate")
        }
        let defDev = filtered.first(where: { $0.isDefault }) ?? defaultDevice
        let activeTransport = defDev?.transportType ?? "unknown"
        let firstConnectedEligibleDAC = filtered.first(where: { $0.supportsNOS || $0.supportsDSDDoP })

        if let uid = targetDeviceUID, !uid.isEmpty {
            if let target = filtered.first(where: { $0.uid == uid }) {
                let eligible = target.supportsNOS || target.supportsDSDDoP
                return USBDACAvailabilitySummary(
                    hasEligibleUSBDAC: eligible,
                    supportsNOS: target.supportsNOS,
                    supportsDSDDoP: target.supportsDSDDoP,
                    maxDSDRate: min(256, target.maxDSDRate),
                    activeTransportType: target.transportType,
                    eligibleDeviceName: eligible ? target.name : nil,
                    unselectedConnectedDACName: eligible ? nil : firstConnectedEligibleDAC?.name
                )
            }
            return USBDACAvailabilitySummary(
                hasEligibleUSBDAC: false,
                supportsNOS: false,
                supportsDSDDoP: false,
                maxDSDRate: 0,
                activeTransportType: activeTransport,
                eligibleDeviceName: nil,
                unselectedConnectedDACName: firstConnectedEligibleDAC?.name
            )
        }

        let selectedOrHoggedUSB: AudioOutputDevice? = {
            if let def = defDev, (def.supportsNOS || def.supportsDSDDoP) {
                return def
            }
            if let hogUID = activeHoggedDeviceUID, !hogUID.isEmpty,
               let hogDev = filtered.first(where: { $0.uid == hogUID && ($0.supportsNOS || $0.supportsDSDDoP) }) {
                return hogDev
            }
            if let pinned = pinnedAutoDeviceUID, !pinned.isEmpty,
               let pinnedDev = filtered.first(where: { $0.uid == pinned && ($0.supportsNOS || $0.supportsDSDDoP) }) {
                return pinnedDev
            }
            return nil
        }()

        if let usb = selectedOrHoggedUSB {
            return USBDACAvailabilitySummary(
                hasEligibleUSBDAC: true,
                supportsNOS: usb.supportsNOS,
                supportsDSDDoP: usb.supportsDSDDoP,
                maxDSDRate: min(256, usb.maxDSDRate),
                activeTransportType: usb.transportType,
                eligibleDeviceName: usb.name,
                unselectedConnectedDACName: nil
            )
        }

        return USBDACAvailabilitySummary(
            hasEligibleUSBDAC: false,
            supportsNOS: false,
            supportsDSDDoP: false,
            maxDSDRate: 0,
            activeTransportType: activeTransport,
            eligibleDeviceName: nil,
            unselectedConnectedDACName: firstConnectedEligibleDAC?.name
        )
    }

    public nonisolated func currentUSBDACAvailability(targetDeviceUID: String? = nil) -> USBDACAvailabilitySummary {
        let devices = CoreAudioDeviceManager.shared.getOutputDevices()
        let defDev = devices.first(where: { $0.isDefault }) ?? CoreAudioDeviceManager.shared.getDefaultOutputDevice()
        let (activeHogUID, rawPinnedUID) = withStateLock { () -> (String?, String?) in
            let hog = (_isPipelineActive && !_isNetworkTransportActive && !_activeOutputDeviceUID.isEmpty) ? _activeOutputDeviceUID : nil
            return (hog, _pinnedAutoDeviceUID)
        }
        let pinnedUID: String? = {
            if let rawPinnedUID, !rawPinnedUID.isEmpty {
                return rawPinnedUID
            }
            if !Self.isTestingEnvironment && AMRHiResBridgeManager.shared.isVirtualBridgeCurrentlyDefaultOutput {
                let saved = AMRHiResBridgeManager.shared.savedPreBridgeOutputUID
                return saved.isEmpty ? nil : saved
            }
            return nil
        }()
        return Self.evaluateUSBDACAvailability(
            devices: devices,
            defaultDevice: defDev,
            targetDeviceUID: targetDeviceUID,
            activeHoggedDeviceUID: activeHogUID,
            pinnedAutoDeviceUID: pinnedUID
        )
    }

    /// Единая оценка доступности режимов `DSD (DoP / UPnP Native DSD)` и `HQ NOS PCM` для текущего активного выхода:
    /// - Если выбран UPnP DMR с поддержкой Native DSD (`upmpdcli + MPD`, Volumio, MoOde): разблокирует `DSD64 .. DSD512` (`maxDSDRate = 512`) и `HQ NOS PCM`;
    /// - Если выбран `BluOS` или обычный PCM-стример DLNA (`<= 192 кГц`): строго блокирует `DSD` и `HQ NOS` (`maxDSDRate = 0`);
    /// - Если активен локальный вывод macOS CoreAudio: возвращает `currentUSBDACAvailability` с жёстким потолком `DSD256 DoP` (`maxDSDRate <= 256`).
    public nonisolated func currentOutputDSPAvailability(targetDeviceUID: String? = nil) -> USBDACAvailabilitySummary {
        if DLNADiscoveryManager.shared.hasActiveRenderer {
            guard let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer() else {
                return USBDACAvailabilitySummary(
                    hasEligibleUSBDAC: false,
                    supportsNOS: false,
                    supportsDSDDoP: false,
                    maxDSDRate: 0,
                    activeTransportType: "dlna_pending",
                    eligibleDeviceName: nil,
                    unselectedConnectedDACName: nil
                )
            }
            if activeDLNA.supportsNetworkDSPEngine {
                let maxDSD = activeDLNA.effectiveMaxDSDRate
                return USBDACAvailabilitySummary(
                    hasEligibleUSBDAC: true,
                    supportsNOS: activeDLNA.supportsHiResNOS,
                    supportsDSDDoP: maxDSD >= 64,
                    maxDSDRate: maxDSD,
                    activeTransportType: "upnp_native_dsd",
                    eligibleDeviceName: activeDLNA.friendlyName,
                    unselectedConnectedDACName: nil
                )
            }
            return USBDACAvailabilitySummary(
                hasEligibleUSBDAC: false,
                supportsNOS: false,
                supportsDSDDoP: false,
                maxDSDRate: 0,
                activeTransportType: activeDLNA.isBluOS ? "bluos" : "dlna",
                eligibleDeviceName: nil,
                unselectedConnectedDACName: nil
            )
        }
        return currentUSBDACAvailability(targetDeviceUID: targetDeviceUID)
    }

    internal func resolveTargetOutputDevice(cfg: EngineConfiguration) -> (id: AudioDeviceID, uid: String, name: String)? {
        let devices = CoreAudioDeviceManager.shared.getOutputDevices().filter {
            !$0.name.contains("AMR Tap Aggregate") && !$0.uid.contains("AMR-Tap-Aggregate")
        }

        if let uid = cfg.targetDeviceUID, !uid.isEmpty {
            guard let chosen = devices.first(where: { $0.uid == uid }),
                  isDeviceEligible(chosen, for: cfg.mode) else {
                return nil
            }
            return (chosen.id, chosen.uid, chosen.name)
        }

        let defDev = devices.first(where: { $0.isDefault }) ?? CoreAudioDeviceManager.shared.getDefaultOutputDevice()
        let (rawPinnedUID, wasPipelineActive) = withStateLock { (_pinnedAutoDeviceUID, _isPipelineActive) }
        let pinnedUID: String? = {
            if let rawPinnedUID, !rawPinnedUID.isEmpty {
                return rawPinnedUID
            }
            if !Self.isTestingEnvironment && AMRHiResBridgeManager.shared.isVirtualBridgeCurrentlyDefaultOutput {
                let saved = AMRHiResBridgeManager.shared.savedPreBridgeOutputUID
                return saved.isEmpty ? nil : saved
            }
            return nil
        }()

        // 1. Если текущее системное устройство по умолчанию — валидный внешний USB ЦАП с поддержкой выбранного режима, закрепляем его
        if let def = defDev, !def.name.contains("AMR Tap Aggregate"), isDeviceEligible(def, for: cfg.mode) {
            withStateLock { _pinnedAutoDeviceUID = def.uid }
            return (def.id, def.uid, def.name)
        }

        // 2. Если macOS переключила DefaultOutputDevice на виртуальный мост AMR Hi-Res (или эвакуировала на динамики из-за нашего активного Hog Mode),
        // удерживаем закреплённый внешний USB ЦАП, но ТОЛЬКО если пользователь сам не переключил системный выход в macOS на другое устройство (например, AirPods / динамики).
        if let pinned = pinnedUID,
           let stillConnected = devices.first(where: { $0.uid == pinned }),
           isDeviceEligible(stillConnected, for: cfg.mode) {
            if rawPinnedUID == nil {
                withStateLock { _pinnedAutoDeviceUID = stillConnected.uid }
            }
            if !Self.isTestingEnvironment && wasPipelineActive {
                let engagedBridgeUID = AMRHiResBridgeManager.shared.activeEngagedBridgeUID
                if !engagedBridgeUID.isEmpty,
                   let rawDefID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(),
                   rawDefID != 0 {
                    let rawDefUID = CoreAudioDeviceManager.shared.stringProperty(
                        objectID: rawDefID,
                        selector: kAudioDevicePropertyDeviceUID
                    ) ?? ""
                    if !rawDefUID.isEmpty
                        && rawDefUID != engagedBridgeUID
                        && rawDefUID != pinned
                        && !rawDefUID.contains("AMR-Tap-Aggregate") {
                        NSLog("[AudioEngineController] 🔀 Системный выход переключён пользователем на '%@' — освобождаем Hog Mode на USB ЦАП '%@'", rawDefUID, stillConnected.name)
                        withStateLock { _pinnedAutoDeviceUID = nil }
                        return nil
                    }
                }
            }
            return (stillConnected.id, stillConnected.uid, stillConnected.name)
        }

        return nil
    }

    // MARK: - Telemetry & Persistence

    internal func refreshTelemetrySnapshot() {
        let hogLocked = halManager.isHogModeLocked
        let intMode = (halManager.negotiatedPhysicalFormat?.isIntegerMode ?? false)
        let hwBits = halManager.negotiatedPhysicalFormat?.physicalWireBitDepth ?? 24
        let clips = headroomISP.ispClipCount &+ nosTruePeakLimiter.ispClipCount
        let underruns = outputRingBuffer.underrunCount
        let fillPct = outputRingBuffer.fillPercentage
        let liveEffOrder = sdmExecutor.effectiveTrellisOrder
        let liveActiveBranches = sdmExecutor.activeBranchCount
        let liveGovernorActive = sdmExecutor.isAdaptiveTrellisGovernorActive
        let hasNetDoPSubscriber = networkStreamLock.withLock {
            networkStreamSubscribers.values.contains(where: { $0.format == .dopS32LE })
        }

        withStateLock {
            let route = _activeRoute
            let active = _isPipelineActive
            let isNet = _isNetworkTransportActive
            let cfg = _cachedConfig
            let isSDM = active && (route.effectiveMode == .sdmDoP)
            let effOrder: TrellisOrder = isSDM ? liveEffOrder : cfg.trellisOrder
            _cachedTelemetry.isRunning = active
            _cachedTelemetry.activeMode = active ? route.effectiveMode : .bitPerfectPassthrough
            _cachedTelemetry.inputSampleRateHz = route.inputSampleRateHz
            _cachedTelemetry.outputSampleRateHz = active ? route.targetModulatorRateHz : route.inputSampleRateHz
            _cachedTelemetry.dopCarrierRateHz = active
                ? ((isNet && !hasNetDoPSubscriber) ? route.targetModulatorRateHz : route.dopCarrierRateHz)
                : route.inputSampleRateHz
            _cachedTelemetry.activeClockGrid = route.baseGrid
            _cachedTelemetry.isHogModeActive = active && !isNet && hogLocked
            _cachedTelemetry.isIntegerModeActive = active && (isNet || intMode)
            let sdmTel = isNet ? SDMLinkTransportManager.shared.latestTelemetry() : nil
            _cachedTelemetry.ispClipCount = clips
            _cachedTelemetry.underrunCount = isNet ? (sdmTel?.xrunCount ?? 0) : underruns
            _cachedTelemetry.ringBufferFillPercent = isNet
                ? (sdmTel != nil ? (Double(sdmTel!.bufferFillPermille) / 10.0) : (active ? 100.0 : 0.0))
                : fillPct
            _cachedTelemetry.outputDeviceName = active ? _activeOutputDeviceName : ""
            _cachedTelemetry.activeTrellisOrder = effOrder.rawValue
            _cachedTelemetry.activeTrellisBranches = isSDM ? liveActiveBranches : cfg.trellisOrder.radix4BranchCount
            _cachedTelemetry.configuredTrellisBranches = cfg.trellisOrder.radix4BranchCount
            _cachedTelemetry.isTrellisGovernorActive = isSDM && liveGovernorActive
            _cachedTelemetry.activeNOSTargetBits = NOSPCMDitherQuantizer.resolveEffectiveLadderBits(
                mode: cfg.nosDitherMode,
                negotiatedHardwareBits: isNet ? 24 : hwBits
            )
            if !active {
                _cachedTelemetry.processingLoadPercent = 0.0
            }
        }
    }

    internal static func loadPersistedConfiguration() -> EngineConfiguration {
        if isTestingEnvironment {
            return EngineConfiguration()
        }
        let dualGridRestoreMigrationKey = "amr.dsp.restored_dual_grid_dop_v4"
        let didRestoreDualGrid = AppStorageProvider.shared.bool(forKey: dualGridRestoreMigrationKey)
        if !didRestoreDualGrid {
            AppStorageProvider.shared.set(true, forKey: dualGridRestoreMigrationKey)
        }
        let hqNosHeadroomMigrationKey = "amr.dsp.migrated_hq_nos_headroom_v1"
        let didMigrateHQNOSHeadroom = AppStorageProvider.shared.bool(forKey: hqNosHeadroomMigrationKey)
        if !didMigrateHQNOSHeadroom {
            AppStorageProvider.shared.set(true, forKey: hqNosHeadroomMigrationKey)
        }
        if let data = AppStorageProvider.shared.data(forKey: userDefaultsKey),
           var decoded = try? JSONDecoder().decode(EngineConfiguration.self, from: data) {
            var didMutatePersisted = false
            if let rawStr = String(data: data, encoding: .utf8),
               rawStr.contains("hybrid48kPCM") || rawStr.contains("hybrid_48k_pcm") {
                // Persist migration from removed hybrid48kPCM option to pure-DSD adaptiveDualGrid
                didMutatePersisted = true
            }
            if !didRestoreDualGrid {
                let selectedPresetID = AppStorageProvider.shared.string(forKey: "amr.dsp.active_preset_id.v1") ?? ""
                let shouldUseDualGrid = (selectedPresetID == "builtin_dsd256_super_metal")
                    || (selectedPresetID == "builtin_dsd128_transient")
                if shouldUseDualGrid && decoded.clockPolicy == .strictSACD44k1 {
                    decoded.clockPolicy = .adaptiveDualGrid
                    didMutatePersisted = true
                }
            }
            if !didMigrateHQNOSHeadroom {
                let selectedPresetID = AppStorageProvider.shared.string(forKey: "amr.dsp.active_preset_id.v1") ?? ""
                let isBuiltInHQNOS = (selectedPresetID == "builtin_hq_nos_r2r")
                    || (selectedPresetID == "builtin_hq_nos_r2r20_minphase")
                if decoded.mode == .hqNOSPCM && (isBuiltInHQNOS || abs(decoded.headroomDB - (-3.0)) < 0.05) {
                    decoded.headroomDB = -0.5
                    didMutatePersisted = true
                }
            }
            let hasPersistedActiveDLNA = !(AppStorageProvider.shared.string(forKey: DLNADiscoveryManager.activeRendererDefaultsKey) ?? "").isEmpty
            if !hasPersistedActiveDLNA && decoded.mode == .sdmDoP && decoded.dsdRate == .dsd512 {
                var passthroughCfg = EngineConfiguration(mode: .bitPerfectPassthrough)
                passthroughCfg.targetDeviceUID = decoded.targetDeviceUID
                decoded = passthroughCfg
                AppStorageProvider.shared.set("builtin_passthrough", forKey: "amr.dsp.active_preset_id.v1")
                didMutatePersisted = true
            }
            if didMutatePersisted {
                persistConfiguration(decoded)
            }
            return decoded
        }
        if let legacyData = AppStorageProvider.shared.data(forKey: legacyUserDefaultsKeyV1),
           let legacyDecoded = try? JSONDecoder().decode(EngineConfiguration.self, from: legacyData) {
            persistConfiguration(legacyDecoded)
            return legacyDecoded
        }
        return EngineConfiguration()
    }

    internal static func persistConfiguration(_ config: EngineConfiguration) {
        guard !isTestingEnvironment else { return }
        if let encoded = try? JSONEncoder().encode(config) {
            AppStorageProvider.shared.set(encoded, forKey: userDefaultsKey)
        }
    }
}
