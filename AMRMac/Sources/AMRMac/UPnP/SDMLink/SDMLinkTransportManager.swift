//
//  SDMLinkTransportManager.swift
//  AMRMac
//
//  Coordinates AMR's Bit-Perfect PCM (AudioProcessTapService) and 64-bit Hybrid DSP
//  (Native DSD64..DSD512 / DoP / HQ NOS PCM 768 kHz via AudioEngineController)
//  with SDMLinkSessionClient, including live In-Band "SDMR" format/rate switching,
//  True Gapless track continuation, instant Seek flush, and "SDMH" Clock-Hold pause.
//

import Foundation
import os

public final class SDMLinkTransportManager: @unchecked Sendable {
    public static let shared = SDMLinkTransportManager()

    private enum ActiveFeedSource: Equatable {
        case none
        case processTapPCM(sourceBits: Int, wireFormat: SDMLinkWireFormat)
        case dspEngine(chunkFormat: NetworkDSPChunkFormat)
    }

    /// Lock-protected zero-allocation sink target allowing atomic `stagingPrefillRing -> activeClient.audioRing`
    /// handoff without dropping in-flight DSP/PCM tiles or resetting `NetworkDSPStreamSubscriber` (`dopPackerState` / `dsdU32Accumulator`).
    private final class ActiveRingSinkBox: @unchecked Sendable {
        private var lock = os_unfair_lock_s()
        private weak var targetRing: SDMLinkSPSCByteRingBuffer?
        private weak var targetClient: SDMLinkSessionClient?
        private var frameAlignment: Int = 1
        private var isMuted: Bool = true

        @inline(__always)
        func writeRawBytes(_ ptr: UnsafePointer<UInt8>, count: Int) {
            guard count > 0 else { return }
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            guard !isMuted else { return }
            if let client = targetClient {
                client.enqueueAudioBytes(ptr, count: count)
            } else if let ring = targetRing {
                _ = ring.writeBytes(ptr, count: count, frameAlignment: frameAlignment)
            }
        }

        @inline(__always)
        func writeData(_ data: Data) {
            guard !data.isEmpty else { return }
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            guard !isMuted else { return }
            if let client = targetClient {
                client.enqueueAudioBytes(data)
            } else if let ring = targetRing {
                _ = ring.writeData(data, frameAlignment: frameAlignment)
            }
        }

        func parkMuted() {
            os_unfair_lock_lock(&lock)
            isMuted = true
            targetRing = nil
            targetClient = nil
            os_unfair_lock_unlock(&lock)
        }

        func bindTarget(
            ring: SDMLinkSPSCByteRingBuffer,
            frameAlignment: Int,
            client: SDMLinkSessionClient?
        ) {
            os_unfair_lock_lock(&lock)
            self.targetRing = ring
            self.targetClient = client
            self.frameAlignment = max(1, frameAlignment)
            self.isMuted = false
            os_unfair_lock_unlock(&lock)
        }

        func handoffAtomically(
            fromStaging staging: SDMLinkSPSCByteRingBuffer?,
            toClient client: SDMLinkSessionClient,
            frameAlignment: Int,
            maxAdoptedBytes: Int? = nil
        ) {
            let bpf = max(1, frameAlignment)
            os_unfair_lock_lock(&lock)
            if let staging, staging !== client.audioRing {
                client.audioRing.adoptBytesFromStagingConsumer(
                    staging,
                    frameAlignment: bpf,
                    maxAdoptedBytes: maxAdoptedBytes
                )
            }
            self.targetRing = client.audioRing
            self.targetClient = client
            self.frameAlignment = bpf
            self.isMuted = false
            os_unfair_lock_unlock(&lock)
        }
    }

    private let queue = DispatchQueue(label: "org.ksholokhov.amr.sdmlink.manager", qos: .userInitiated)
    private var stateSpinLock = os_unfair_lock_s()
    private let sinkBox = ActiveRingSinkBox()

    private var activeClient: SDMLinkSessionClient?
    private var stagingPrefillRing: SDMLinkSPSCByteRingBuffer?
    private var activeRendererID: String = ""
    private var activeFeedSource: ActiveFeedSource = .none
    private weak var attachedTargetRing: SDMLinkSPSCByteRingBuffer?
    private weak var attachedClockHoldClient: SDMLinkSessionClient?
    private var isPausedInClockHold: Bool = false
    private var isTransitionClockHold: Bool = false
    private var operationGeneration: UInt64 = 0
    private var clockHoldStartedAtMono: UInt64 = 0
    private var clockHoldTimer: DispatchSourceTimer?
    private var sessionActivatedAtMonoNs: UInt64 = 0
    private var lastAutoReconnectMonoNs: UInt64 = 0
    private var consecutiveAutoReconnectAttempts: Int = 0

    private let tapSubscriberID = UUID()
    private let dspSubscriberID = UUID()

    /// Максимальная длительность удержания клока на паузе (`60 с`), после которой отправляется штатный `EOS`.
    private static let maxClockHoldIdleNanoseconds: UInt64 = 60_000_000_000
    /// Предохранительный лимит удержания клока при буферизации облачного переключения трека (`20 с`).
    private static let maxTransitionClockHoldNanoseconds: UInt64 = 20_000_000_000

    private init() {}

    // MARK: - Thread-Safe Fast Status Queries

    public var hasActiveSession: Bool {
        os_unfair_lock_lock(&stateSpinLock)
        let client = activeClient
        let pausedHold = isPausedInClockHold
        os_unfair_lock_unlock(&stateSpinLock)
        guard let client else { return false }
        return !pausedHold && client.isHealthyAndConnected
    }

    public var isInTransitionClockHold: Bool {
        os_unfair_lock_lock(&stateSpinLock)
        let client = activeClient
        let transHold = isTransitionClockHold
        os_unfair_lock_unlock(&stateSpinLock)
        guard let client else { return false }
        return transHold && client.isHealthyAndConnected
    }

    public var hasConnectedOrHeldSession: Bool {
        os_unfair_lock_lock(&stateSpinLock)
        let client = activeClient
        os_unfair_lock_unlock(&stateSpinLock)
        return client?.isHealthyAndConnected == true
    }

    /// Lock-free запрос свободного места в активном или преднакачиваемом `8 MiB` SPSC `AudioRing`
    /// для естественного backpressure при декодировании локальных файлов на потоке `realtimePipelineLoop`.
    public var activeRingAvailableToWrite: Int {
        os_unfair_lock_lock(&stateSpinLock)
        let ring = stagingPrefillRing ?? activeClient?.audioRing
        os_unfair_lock_unlock(&stateSpinLock)
        return ring?.availableToWrite ?? SDMLinkConstants.audioRingCapacityBytes
    }

    public func latestTelemetry() -> SDMLinkSessionTelemetry? {
        os_unfair_lock_lock(&stateSpinLock)
        let client = activeClient
        os_unfair_lock_unlock(&stateSpinLock)
        guard let client, client.isHealthyAndConnected else { return nil }
        return client.telemetrySnapshot()
    }

    /// Lock-free (`O(1)`) оценка текущей буферной задержки `SDM-Link` (локальное кольцо `AudioRing` + джиттер-буфер `sdm-ctl`)
    /// для фазовой синхронизации `WLEDDDPController` со звуком сетевого стримера.
    public func estimatedAudioBufferLatencySeconds() -> Double {
        os_unfair_lock_lock(&stateSpinLock)
        let client = activeClient
        let pausedHold = isPausedInClockHold
        os_unfair_lock_unlock(&stateSpinLock)
        guard !pausedHold, let client, client.isHealthyAndConnected else { return 0.0 }
        let telem = client.telemetrySnapshot()
        guard telem.isConnected && !telem.isClockHoldActive else { return 0.0 }
        let bpf = max(1, telem.wireFormat.bytesPerFrame(channels: 2))
        let bytesPerSec = Double(max(8_000, telem.alsaSampleRateHz)) * Double(bpf)
        let localRingSec = Double(client.audioRing.availableToRead) / bytesPerSec
        let remoteBufferSec = telem.bufferFillPermille > 0
            ? (Double(min(1000, telem.bufferFillPermille)) / 1000.0) * 0.240
            : 0.110
        return min(1.0, max(0.0, localRingSec + remoteBufferSec))
    }

    // MARK: - Route & Stream Spec Resolution

    public static func resolveOutboundPlan(
        renderer: DiscoveredDLNARenderer,
        sdmInfo: SDMLinkEndpointInfo,
        inputSampleRateHz: Int,
        inputBitDepth: Int,
        dspConfig: EngineConfiguration,
        streamTitle: String
    ) -> (
        spec: SDMLinkStreamSpec,
        effectiveTapRateHz: Int,
        effectiveTapBitDepth: Int,
        dspChunkFormat: NetworkDSPChunkFormat?,
        targetModulatorOrPCMRateHz: Int
    ) {
        let clampedInRate = min(sdmInfo.maxPCMRateHz, max(44_100, inputSampleRateHz))
        let preDSPActive = AudioProcessTapService.isAnyStreamPreDSPEnabled || RoomAcousticService.shared.isTestSignalPlaying
        let cleanDepth = (inputBitDepth == 16 && !preDSPActive) ? 16 : 24
        let cleanTitle = streamTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "AMR SDM-Link Stream"
            : streamTitle

        if dspConfig.mode == .bitPerfectPassthrough {
            let wireFmt = sdmInfo.negotiatePCMWireFormat(sourceBitDepth: cleanDepth, isHQNOS: false)
            let spec = SDMLinkStreamSpec(
                wireFormat: wireFmt,
                channels: 2,
                alsaSampleRateHz: UInt32(clampedInRate),
                isNativeDSD: false,
                isDoP: false,
                useCRC32: true,
                clockHoldMs: sdmInfo.supportsClockHold ? SDMLinkConstants.defaultClockHoldMs : 0,
                streamName: cleanTitle
            )
            return (spec, clampedInRate, cleanDepth, nil, clampedInRate)
        }

        let maxDSD = sdmInfo.effectiveAMRMaxDSDRate
        let maxDSDMult: DSDRateMultiplier? = {
            if maxDSD >= 512 { return .dsd512 }
            if maxDSD >= 256 { return .dsd256 }
            if maxDSD >= 128 { return .dsd128 }
            if maxDSD >= 64  { return .dsd64 }
            return nil
        }()
        let supportsNative1Bit = sdmInfo.supportsNative1BitDSD

        var effectiveCfg = dspConfig
        if effectiveCfg.mode == .sdmDoP && maxDSD == 0 {
            // PCM-only DAC without DoP headroom (< 176.4 kHz): fall back to HQ NOS / Passthrough PCM
            effectiveCfg.mode = (sdmInfo.maxPCMRateHz >= 176_400) ? .hqNOSPCM : .bitPerfectPassthrough
        }

        let route = SampleRateRouter.resolveRoute(
            inputSampleRateHz: clampedInRate,
            configuration: effectiveCfg,
            supportedDeviceSampleRates: sdmInfo.supportedPCMSampleRates,
            allowDSD512: maxDSD >= 512,
            isNativeDSDTransport: supportsNative1Bit,
            maxNativeDSDMultiplier: maxDSDMult
        )

        if route.effectiveMode == .sdmDoP {
            if supportsNative1Bit, let dsdWire = sdmInfo.preferredNativeDSDWireFormat {
                let alsaContainerRate = UInt32(max(88_200, route.targetModulatorRateHz / 32))
                let chunkFmt: NetworkDSPChunkFormat = (dsdWire == .dsdU32LE) ? .dsdU32LE : .dsdU32BE
                let spec = SDMLinkStreamSpec(
                    wireFormat: dsdWire,
                    channels: 2,
                    alsaSampleRateHz: alsaContainerRate,
                    isNativeDSD: true,
                    isDoP: false,
                    useCRC32: true,
                    clockHoldMs: sdmInfo.supportsClockHold ? SDMLinkConstants.defaultClockHoldMs : 0,
                    streamName: cleanTitle
                )
                return (spec, clampedInRate, cleanDepth, chunkFmt, route.targetModulatorRateHz)
            } else {
                // DoP 0x05/0xFA inside S32_LE (`FlagDoP = 0x02`) for PCM-only DACs on SDM-Link
                let carrierRate = UInt32(max(176_400, min(sdmInfo.maxPCMRateHz, route.dopCarrierRateHz)))
                let spec = SDMLinkStreamSpec(
                    wireFormat: .s32LE,
                    channels: 2,
                    alsaSampleRateHz: carrierRate,
                    isNativeDSD: false,
                    isDoP: true,
                    useCRC32: true,
                    clockHoldMs: sdmInfo.supportsClockHold ? SDMLinkConstants.defaultClockHoldMs : 0,
                    streamName: cleanTitle
                )
                return (spec, clampedInRate, cleanDepth, .dopS32LE, route.targetModulatorRateHz)
            }
        } else if route.effectiveMode == .hqNOSPCM {
            let nosRate = max(44_100, min(sdmInfo.maxPCMRateHz, route.targetModulatorRateHz))
            let wireFmt = sdmInfo.negotiatePCMWireFormat(sourceBitDepth: 24, isHQNOS: true)
            let chunkFmt: NetworkDSPChunkFormat
            switch wireFmt {
            case .s32LE: chunkFmt = .pcm32LE
            case .s16LE: chunkFmt = .pcm16LE
            default:     chunkFmt = .pcm24LE
            }
            let spec = SDMLinkStreamSpec(
                wireFormat: wireFmt,
                channels: 2,
                alsaSampleRateHz: UInt32(nosRate),
                isNativeDSD: false,
                isDoP: false,
                useCRC32: true,
                clockHoldMs: sdmInfo.supportsClockHold ? SDMLinkConstants.defaultClockHoldMs : 0,
                streamName: cleanTitle
            )
            return (spec, clampedInRate, cleanDepth, chunkFmt, nosRate)
        } else {
            let wireFmt = sdmInfo.negotiatePCMWireFormat(sourceBitDepth: cleanDepth, isHQNOS: false)
            let spec = SDMLinkStreamSpec(
                wireFormat: wireFmt,
                channels: 2,
                alsaSampleRateHz: UInt32(clampedInRate),
                isNativeDSD: false,
                isDoP: false,
                useCRC32: true,
                clockHoldMs: sdmInfo.supportsClockHold ? SDMLinkConstants.defaultClockHoldMs : 0,
                streamName: cleanTitle
            )
            return (spec, clampedInRate, cleanDepth, nil, clampedInRate)
        }
    }

    // MARK: - Playback Lifecycle, Online Reconfig ("SDMR"), Seek & Clock-Hold ("SDMH")

    public func startOrReconfigurePlayback(
        renderer: DiscoveredDLNARenderer,
        inputSampleRateHz: Int,
        inputBitDepth: Int,
        streamTitle: String,
        isGaplessTrackContinuation: Bool = false,
        flushForSeek: Bool = false,
        forceReconfig: Bool = false,
        allowLoopbackForTesting: Bool = false,
        isAutoReconnectAttempt: Bool = false,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        guard (renderer.isSDMLink || allowLoopbackForTesting), let sdmInfo = renderer.sdmLink else {
            completion?(false, "Renderer does not have SDM-Link enabled")
            return
        }

        if PlaybackRouter.shared.isTestingEnvironment && !allowLoopbackForTesting {
            completion?(true, "test")
            return
        }

        let reqGen: UInt64 = {
            os_unfair_lock_lock(&stateSpinLock)
            operationGeneration &+= 1
            let g = operationGeneration
            os_unfair_lock_unlock(&stateSpinLock)
            return g
        }()

        let dspCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let plan = Self.resolveOutboundPlan(
            renderer: renderer,
            sdmInfo: sdmInfo,
            inputSampleRateHz: inputSampleRateHz,
            inputBitDepth: inputBitDepth,
            dspConfig: dspCfg,
            streamTitle: streamTitle
        )

        Task { [weak self] in
            if let self {
                let isCurrent: Bool = {
                    os_unfair_lock_lock(&self.stateSpinLock)
                    let ok = (self.operationGeneration == reqGen)
                    os_unfair_lock_unlock(&self.stateSpinLock)
                    return ok
                }()
                guard isCurrent else {
                    completion?(false, "superseded")
                    return
                }
            }
            let actualTapRate = PlaybackRouter.shared.isTestingEnvironment
                ? plan.effectiveTapRateHz
                : AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: plan.effectiveTapRateHz)

            let finalPlan = (actualTapRate == plan.effectiveTapRateHz)
                ? plan
                : Self.resolveOutboundPlan(
                    renderer: renderer,
                    sdmInfo: sdmInfo,
                    inputSampleRateHz: actualTapRate,
                    inputBitDepth: inputBitDepth,
                    dspConfig: dspCfg,
                    streamTitle: streamTitle
                )

            let desiredFeed: ActiveFeedSource = {
                if let dspFmt = finalPlan.dspChunkFormat {
                    return .dspEngine(chunkFormat: dspFmt)
                }
                return .processTapPCM(sourceBits: finalPlan.effectiveTapBitDepth, wireFormat: finalPlan.spec.wireFormat)
            }()

            // Park/mute the old sink and warm-hold the endpoint's DAC PLL via `"SDMH"` BEFORE reconfiguring
            // `AudioEngineController` / `AudioProcessTapService` so old-stride subscribers never parse new-format chunks
            // and NanoPi's ALSA buffer never drains during DSP worker respawn.
            var preflightWillKeepLiveStreamFlowing = false
            if let self, !allowLoopbackForTesting && !PlaybackRouter.shared.isTestingEnvironment {
                let preflightStillCurrent: Bool = self.queue.sync {
                    os_unfair_lock_lock(&self.stateSpinLock)
                    let ok = (self.operationGeneration == reqGen)
                    let wasInTransitionHold = self.isTransitionClockHold
                    os_unfair_lock_unlock(&self.stateSpinLock)
                    guard ok else { return false }

                    let willKeepLiveStreamFlowing: Bool = {
                        guard let existing = self.activeClient,
                              existing.isHealthyAndConnected,
                              existing.endpoint.host == sdmInfo.host,
                              existing.endpoint.tcpPort == sdmInfo.tcpPort,
                              existing.currentSpec.hasIdenticalALSAHardwareFormat(to: finalPlan.spec),
                              self.activeFeedSource == desiredFeed else {
                            return false
                        }
                        return isGaplessTrackContinuation || (!flushForSeek && !forceReconfig && !wasInTransitionHold && existing.currentSpec == finalPlan.spec)
                    }()
                    preflightWillKeepLiveStreamFlowing = willKeepLiveStreamFlowing

                    if !willKeepLiveStreamFlowing {
                        self.sinkBox.parkMuted()
                        if self.activeFeedSource != .none && self.activeFeedSource != desiredFeed {
                            self.detachAudioSubscribersOnQueue()
                        }
                        if let existing = self.activeClient,
                           existing.isHealthyAndConnected,
                           existing.endpoint.host == sdmInfo.host,
                           existing.endpoint.tcpPort == sdmInfo.tcpPort {
                            let sameHW = existing.currentSpec.hasIdenticalALSAHardwareFormat(to: finalPlan.spec)
                            if sameHW {
                                if flushForSeek {
                                    // Do NOT send `"SDMH"` on seek: on `sdm-ctl`, explicit hold pumps `25 ms` of silence every `10 ms`
                                    // up to `700‰` ALSA fill, stuffing the `4 MiB` `sdmRingPipe` with ~680 ms of dead post-seek silence!
                                    existing.flushBufferedAudio()
                                } else if !existing.telemetrySnapshot().isClockHoldActive {
                                    if existing.endpoint.supportsClockHold {
                                        _ = existing.sendClockHold(flushLocalFIFO: false)
                                    }
                                }
                            } else if flushForSeek || !isGaplessTrackContinuation {
                                // Cross-rate / cross-format switch (`705.6 <-> 768.0 kHz` or `PCM <-> DSD`):
                                // Do NOT send `"SDMH"` (which stuffs `sdmRingPipe` to `700‰` = `2.8 MiB` with old-rate silence
                                // that NanoPi then spends `700–1200 ms` draining before `"SDMR"` can switch ALSA clocks!).
                                existing.flushBufferedAudio()
                            }
                        }
                    }
                    return true
                }
                guard preflightStillCurrent else {
                    completion?(false, "superseded")
                    return
                }
            }

            if finalPlan.dspChunkFormat != nil {
                await AudioEngineController.shared.ensureNetworkPipelineReady(
                    inputSampleRateHz: finalPlan.effectiveTapRateHz,
                    expectedOutputRateHz: finalPlan.targetModulatorOrPCMRateHz
                )
            } else if !allowLoopbackForTesting && !PlaybackRouter.shared.isTestingEnvironment {
                let flushTapBeforeStaging = !preflightWillKeepLiveStreamFlowing
                    && (!isGaplessTrackContinuation || flushForSeek || AudioEngineController.shared.isHoldingTransportForHardwareClockLock)
                _ = AudioProcessTapService.shared.prepareCaptureForNetworkStreamSync(
                    sampleRate: finalPlan.effectiveTapRateHz,
                    bitDepth: finalPlan.effectiveTapBitDepth,
                    flushDiscontinuity: flushTapBeforeStaging
                )
            } else {
                AudioProcessTapService.shared.setFormat(
                    sampleRate: finalPlan.effectiveTapRateHz,
                    bitDepth: finalPlan.effectiveTapBitDepth
                )
            }

            guard let self else {
                completion?(false, "Released")
                return
            }

            // Pre-accumulate ~110–120 ms of ready DSP/PCM frames in an 8 MiB lock-free staging ring BEFORE
            // sending TCP SessionHeader / non-gapless "SDMR" so NanoPi's ALSA reader never sees a 488 ms cold-start stall.
            var prefilledStagingRing: SDMLinkSPSCByteRingBuffer? = nil
            var didRequestDiscontinuityFlushOnStaging = false
            if !allowLoopbackForTesting && !PlaybackRouter.shared.isTestingEnvironment {
                let staged: (ring: SDMLinkSPSCByteRingBuffer, targetBytes: Int)? = self.queue.sync {
                    os_unfair_lock_lock(&self.stateSpinLock)
                    let ok = (self.operationGeneration == reqGen)
                    let wasInTransitionHold = self.isTransitionClockHold
                    os_unfair_lock_unlock(&self.stateSpinLock)
                    guard ok else { return nil }

                    if let existing = self.activeClient,
                       existing.isHealthyAndConnected,
                       existing.endpoint.host == sdmInfo.host,
                       existing.endpoint.tcpPort == sdmInfo.tcpPort,
                       existing.currentSpec.hasIdenticalALSAHardwareFormat(to: finalPlan.spec),
                       (isGaplessTrackContinuation || (!flushForSeek && !forceReconfig && !wasInTransitionHold && existing.currentSpec == finalPlan.spec)) {
                        return nil
                    }

                    // Keep the endpoint's DAC PLL warm-locked via `"SDMH"` Clock-Hold (`0x69` DSD / `0x00` PCM)
                    // ONLY when ALSA hardware parameters match (`sameHW == true`); on cross-rate switches (`705.6 <-> 768.0 kHz`),
                    // avoid stuffing `2.8 MiB` of old-rate Clock-Hold silence ahead of `"SDMR"`.
                    if let existing = self.activeClient,
                       existing.isHealthyAndConnected,
                       existing.endpoint.host == sdmInfo.host,
                       existing.endpoint.tcpPort == sdmInfo.tcpPort {
                        let sameHW = existing.currentSpec.hasIdenticalALSAHardwareFormat(to: finalPlan.spec)
                        if sameHW {
                            if flushForSeek {
                                existing.flushBufferedAudio()
                            } else if !existing.telemetrySnapshot().isClockHoldActive {
                                if existing.endpoint.supportsClockHold {
                                    _ = existing.sendClockHold(flushLocalFIFO: false)
                                }
                            }
                        } else if flushForSeek || !isGaplessTrackContinuation {
                            existing.flushBufferedAudio()
                        }
                    }

                    if (!isGaplessTrackContinuation || flushForSeek), finalPlan.dspChunkFormat != nil {
                        AudioProcessTapService.shared.flushStreamBuffersForDiscontinuity()
                        AudioEngineController.shared.requestDiscontinuityFlush()
                        didRequestDiscontinuityFlushOnStaging = true
                    }

                    let ring = SDMLinkSPSCByteRingBuffer()
                    os_unfair_lock_lock(&self.stateSpinLock)
                    self.stagingPrefillRing = ring
                    os_unfair_lock_unlock(&self.stateSpinLock)

                    self.attachAudioSubscriberToRingOnQueue(
                        desiredFeed,
                        ring: ring,
                        frameAlignment: finalPlan.spec.bytesPerFrame,
                        clientForClockHold: nil
                    )

                    let bpf = max(1, finalPlan.spec.bytesPerFrame)
                    let chunkBytes = max(bpf, (sdmInfo.udpPayloadBytes / bpf) * bpf)
                    let bytesPerSec = Int64(finalPlan.spec.alsaSampleRateHz) * Int64(bpf)
                    let rawTarget = Int((bytesPerSec * Int64(SDMLinkConstants.liveInitialPrefillMs)) / 1_000)
                    let alignedTarget = max(chunkBytes, ((rawTarget + chunkBytes - 1) / chunkBytes) * chunkBytes)
                    return (ring, alignedTarget)
                }

                // Clear any cross-grid boundary mute and release Music.app transport hold NOW that the new-rate
                // Process Tap / DSP pipeline is live and `stagingPrefillRing` is attached to capture from sample `0` (`0.000s`)!
                let stillCurrentAfterStagingAttach: Bool = {
                    os_unfair_lock_lock(&self.stateSpinLock)
                    let ok = (self.operationGeneration == reqGen)
                    os_unfair_lock_unlock(&self.stateSpinLock)
                    return ok
                }()
                if stillCurrentAfterStagingAttach {
                    AudioProcessTapService.shared.clearTransientCrossGridBoundaryMute()
                    if AudioEngineController.shared.isHoldingTransportForHardwareClockLock {
                        DLNADiscoveryManager.shared.releaseUPnPTransportHoldIfNeeded()
                    }
                }

                if let staged {
                    prefilledStagingRing = staged.ring
                    let prefillDeadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &+ 260_000_000 // up to 260 ms fast prefill; Zero-DC continuity guard bridges slower cloud starts
                    while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < prefillDeadlineNs {
                        let stillCurrent: Bool = {
                            os_unfair_lock_lock(&self.stateSpinLock)
                            let ok = (self.operationGeneration == reqGen)
                            os_unfair_lock_unlock(&self.stateSpinLock)
                            return ok
                        }()
                        if !stillCurrent || staged.ring.availableToRead >= staged.targetBytes {
                            break
                        }
                        try? await Task.sleep(nanoseconds: 4_000_000)
                    }
                }
            }
            if flushForSeek && finalPlan.dspChunkFormat != nil && !didRequestDiscontinuityFlushOnStaging {
                AudioEngineController.shared.requestDiscontinuityFlush()
            }

            self.queue.async { [weak self] in
                guard let self else {
                    completion?(false, "Released")
                    return
                }
                let stillCurrent: Bool = {
                    os_unfair_lock_lock(&self.stateSpinLock)
                    let ok = (self.operationGeneration == reqGen)
                    if let prefilledStagingRing, self.stagingPrefillRing === prefilledStagingRing {
                        self.stagingPrefillRing = nil
                    }
                    os_unfair_lock_unlock(&self.stateSpinLock)
                    return ok
                }()
                guard stillCurrent else {
                    if let prefilledStagingRing, self.attachedTargetRing === prefilledStagingRing {
                        self.detachAudioSubscribersOnQueue()
                    }
                    completion?(false, "superseded")
                    return
                }
                if !isAutoReconnectAttempt {
                    self.consecutiveAutoReconnectAttempts = 0
                }
                let result = self.applySessionOnQueue(
                    rendererID: renderer.id,
                    sdmInfo: sdmInfo,
                    plan: finalPlan,
                    isGaplessTrackContinuation: isGaplessTrackContinuation,
                    flushForSeek: flushForSeek,
                    forceReconfig: forceReconfig,
                    allowLoopbackForTesting: allowLoopbackForTesting,
                    prefilledStagingRing: prefilledStagingRing,
                    requestGeneration: reqGen
                )
                completion?(result.ok, result.message)
            }
        }
    }

    /// Мгновенно отсекает хвост уходящего трека и переводит приёмник в `"SDMH"` Clock-Hold (`0x69` DSD / `0x00` PCM)
    /// на время остановки и буферизации нового трека в `Music.app`, предотвращая просадку ALSA-буфера в `0‰` / XRUN
    /// и сохраняя захват PLL ЦАПа на одном постоянном TCP-соединении `:49153`.
    public func holdForTrackTransitionIfActive() {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return }
        let shouldHold: Bool = {
            os_unfair_lock_lock(&stateSpinLock)
            let hasLive = (activeClient != nil && !isPausedInClockHold)
            if hasLive {
                operationGeneration &+= 1
                isTransitionClockHold = true
            }
            os_unfair_lock_unlock(&stateSpinLock)
            return hasLive
        }()
        guard shouldHold else { return }

        queue.async { [weak self] in
            guard let self else { return }
            let stillTransitioning: Bool = {
                os_unfair_lock_lock(&self.stateSpinLock)
                let t = self.isTransitionClockHold && !self.isPausedInClockHold
                os_unfair_lock_unlock(&self.stateSpinLock)
                return t
            }()
            guard stillTransitioning else { return }

            self.sinkBox.parkMuted()
            self.detachAudioSubscribersOnQueue()
            os_unfair_lock_lock(&self.stateSpinLock)
            self.stagingPrefillRing = nil
            os_unfair_lock_unlock(&self.stateSpinLock)
            AudioProcessTapService.shared.flushStreamBuffersForDiscontinuity()

            guard let client = self.activeClient, client.isHealthyAndConnected else {
                os_unfair_lock_lock(&self.stateSpinLock)
                self.isTransitionClockHold = false
                os_unfair_lock_unlock(&self.stateSpinLock)
                self.cancelClockHoldTimerOnQueue()
                return
            }

            if client.endpoint.supportsClockHold {
                if client.sendClockHold(flushLocalFIFO: true) {
                    self.clockHoldStartedAtMono = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    self.startClockHoldKeepAliveTimerOnQueue()
                } else {
                    self.teardownSessionOnQueue(sendEOS: false)
                }
            } else {
                client.flushBufferedAudio()
                self.clockHoldStartedAtMono = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                self.startClockHoldKeepAliveTimerOnQueue()
            }
        }
    }

    public func pauseWithClockHold(completion: ((Bool, String) -> Void)? = nil) {
        let hasClient: Bool = {
            os_unfair_lock_lock(&stateSpinLock)
            let exists = (activeClient != nil)
            if exists || !PlaybackRouter.shared.isTestingEnvironment {
                operationGeneration &+= 1
                isTransitionClockHold = false
            }
            os_unfair_lock_unlock(&stateSpinLock)
            return exists
        }()
        if PlaybackRouter.shared.isTestingEnvironment && !hasClient {
            completion?(true, "test")
            return
        }
        queue.async { [weak self] in
            guard let self else {
                completion?(false, "Released")
                return
            }
            self.sinkBox.parkMuted()
            self.detachAudioSubscribersOnQueue()
            guard let client = self.activeClient, client.isHealthyAndConnected else {
                self.cancelClockHoldTimerOnQueue()
                completion?(true, "no-active-session")
                return
            }

            if client.endpoint.supportsClockHold && client.sendClockHold(flushLocalFIFO: true) {
                os_unfair_lock_lock(&self.stateSpinLock)
                self.isPausedInClockHold = true
                self.isTransitionClockHold = false
                os_unfair_lock_unlock(&self.stateSpinLock)
                self.clockHoldStartedAtMono = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                self.startClockHoldKeepAliveTimerOnQueue()
                NSLog("[SDMLink] ⏸️ Clock-Hold ('SDMH') engaged on %@:%u (holding DAC PLL locked)",
                      client.endpoint.host, client.endpoint.tcpPort)
                completion?(true, "clock-hold")
            } else {
                self.teardownSessionOnQueue(sendEOS: true)
                completion?(true, "stopped")
            }
        }
    }

    public func flushForSeekIfActive() {
        queue.async { [weak self] in
            guard let self, let client = self.activeClient, client.isHealthyAndConnected else { return }
            // Flush local `AudioRing` + `ProcessTap` + `AudioEngineController` buffers immediately WITHOUT sending `"SDMH"`:
            // on `sdm-ctl`, `"SDMH"` (`isExplicitHold = true`, `maxFill = 700‰`) injects `25 ms` of silence every `10 ms` into
            // the `4 MiB` `sdmRingPipe`, adding ~650–800 ms of dead post-seek silence on `HQ NOS 705.6/768 kHz`. Without `"SDMH"`,
            // AMR's `SubNsClock` zero-DC underflow guard (and `sdm-ctl`'s `150‰` auto-hold) maintains DAC PLL lock at `1.0x` with 0 ms bloat!
            client.flushBufferedAudio()
            AudioProcessTapService.shared.flushStreamBuffersForDiscontinuity()
            AudioEngineController.shared.requestDiscontinuityFlush()
        }
    }

    public func stopSession(sendEOS: Bool = true, completion: ((Bool, String) -> Void)? = nil) {
        let hasClient: Bool = {
            os_unfair_lock_lock(&stateSpinLock)
            operationGeneration &+= 1
            let exists = (activeClient != nil)
            os_unfair_lock_unlock(&stateSpinLock)
            return exists
        }()
        if PlaybackRouter.shared.isTestingEnvironment && !hasClient {
            completion?(true, "test")
            return
        }
        queue.async { [weak self] in
            self?.teardownSessionOnQueue(sendEOS: sendEOS)
            completion?(true, "stopped")
        }
    }

    // MARK: - Serialized Session State Machine (`queue`)

    private func applySessionOnQueue(
        rendererID: String,
        sdmInfo: SDMLinkEndpointInfo,
        plan: (
            spec: SDMLinkStreamSpec,
            effectiveTapRateHz: Int,
            effectiveTapBitDepth: Int,
            dspChunkFormat: NetworkDSPChunkFormat?,
            targetModulatorOrPCMRateHz: Int
        ),
        isGaplessTrackContinuation: Bool,
        flushForSeek: Bool,
        forceReconfig: Bool,
        allowLoopbackForTesting: Bool,
        prefilledStagingRing: SDMLinkSPSCByteRingBuffer? = nil,
        requestGeneration: UInt64 = 0
    ) -> (ok: Bool, message: String) {
        cancelClockHoldTimerOnQueue()

        let targetSpec = plan.spec
        let targetBpf = max(1, targetSpec.bytesPerFrame)
        let targetChunkBytes = max(targetBpf, (sdmInfo.udpPayloadBytes / targetBpf) * targetBpf)
        let targetBytesPerSec = Int64(targetSpec.alsaSampleRateHz) * Int64(targetBpf)
        let maxAdoptedBytes = max(targetChunkBytes * 4, Int((targetBytesPerSec * 220) / 1_000))
        let desiredFeed: ActiveFeedSource = {
            if let dspFmt = plan.dspChunkFormat {
                return .dspEngine(chunkFormat: dspFmt)
            }
            return .processTapPCM(sourceBits: plan.effectiveTapBitDepth, wireFormat: targetSpec.wireFormat)
        }()

        // 1. Reuse existing connected session via In-Band "SDMR" (or no-op if format & track are identical)
        if let existing = activeClient,
           existing.isHealthyAndConnected,
           existing.endpoint.host == sdmInfo.host,
           existing.endpoint.tcpPort == sdmInfo.tcpPort {

            let (wasHeld, wasTransitionHeld): (Bool, Bool) = {
                os_unfair_lock_lock(&stateSpinLock)
                let h = isPausedInClockHold
                let t = isTransitionClockHold
                isPausedInClockHold = false
                isTransitionClockHold = false
                os_unfair_lock_unlock(&stateSpinLock)
                return (h, t)
            }()

            if existing.currentSpec == targetSpec && !forceReconfig && !wasTransitionHeld && !(flushForSeek && sdmInfo.supportsInBandReconfig) {
                if flushForSeek {
                    existing.flushBufferedAudio()
                }
                sinkBox.handoffAtomically(
                    fromStaging: prefilledStagingRing,
                    toClient: existing,
                    frameAlignment: targetSpec.bytesPerFrame,
                    maxAdoptedBytes: maxAdoptedBytes
                )
                attachAudioSubscriberOnQueue(desiredFeed, client: existing)
                if wasHeld {
                    NSLog("[SDMLink] ▶️ Instant resume from Clock-Hold on %@:%u (%@, %u Hz ALSA)",
                          sdmInfo.host, sdmInfo.tcpPort, targetSpec.wireFormat.tokenName, targetSpec.alsaSampleRateHz)
                }
                return (true, "active")
            }

            let sameHW = existing.currentSpec.hasIdenticalALSAHardwareFormat(to: targetSpec)
            let isSameTrackHardwareChange = !sameHW
                && !existing.currentSpec.streamName.isEmpty
                && existing.currentSpec.streamName == targetSpec.streamName

            if sdmInfo.supportsInBandReconfig && !isSameTrackHardwareChange {
                // Detach old producer before changing frame format unless staging ring already rebound the new format
                if (!sameHW || !isGaplessTrackContinuation) && prefilledStagingRing == nil {
                    sinkBox.parkMuted()
                    if activeFeedSource != desiredFeed {
                        detachAudioSubscribersOnQueue()
                    }
                }
                let localSinkBox = self.sinkBox
                do {
                    let gapless = try existing.reconfigureInBand(
                        newSpec: targetSpec,
                        drainBufferedAudioFirst: isGaplessTrackContinuation && sameHW,
                        adoptedPrefillStagingRing: prefilledStagingRing,
                        onAdoptStagingUnderWorkerBarrier: {
                            localSinkBox.handoffAtomically(
                                fromStaging: prefilledStagingRing,
                                toClient: existing,
                                frameAlignment: targetSpec.bytesPerFrame,
                                maxAdoptedBytes: maxAdoptedBytes
                            )
                        },
                        shouldAbortWait: requestGeneration == 0 ? nil : { [weak self] in
                            guard let self else { return true }
                            os_unfair_lock_lock(&self.stateSpinLock)
                            let superseded = (self.operationGeneration != requestGeneration)
                            os_unfair_lock_unlock(&self.stateSpinLock)
                            return superseded
                        }
                    )
                    attachAudioSubscriberOnQueue(desiredFeed, client: existing)
                    NSLog(
                        "[SDMLink] 🔄 In-Band 'SDMR' applied on %@:%u -> fmt=%@, alsaRate=%u Hz, gapless=%d, title='%@'",
                        sdmInfo.host,
                        sdmInfo.tcpPort,
                        targetSpec.wireFormat.tokenName,
                        targetSpec.alsaSampleRateHz,
                        gapless ? 1 : 0,
                        targetSpec.streamName
                    )
                    return (true, gapless ? "gapless" : "reconfigured")
                } catch {
                    NSLog("[SDMLink] ⚠️ In-Band 'SDMR' failed (%@) — reconnecting fresh session", error.localizedDescription)
                    teardownSessionOnQueue(sendEOS: false, preserveStagingRing: prefilledStagingRing)
                }
            } else if isSameTrackHardwareChange {
                // Same-track ALSA rate/format switch (live DSP multiplier switch `DSD64 <-> DSD128 <-> DSD256 <-> DSD512`,
                // `HQ NOS` rate switch, or mid-track HLS ABR rate switch `768 <-> 705.6 kHz`):
                // tear down the previous TCP session immediately without EOS (cutting stale buffered rate audio) and allow
                // a brief LAN settle before opening a clean fresh TCP+UDP session, bypassing `sdm-ctl`'s `reusablePipeReader.Close()`
                // race on same-track `SDMR` that otherwise drops TCP 6–77 ms later and aborts the UAC2 primer mid-open.
                teardownSessionOnQueue(sendEOS: false, preserveStagingRing: prefilledStagingRing)
                if !allowLoopbackForTesting && !PlaybackRouter.shared.isTestingEnvironment {
                    usleep(18_000)
                }
            } else {
                teardownSessionOnQueue(sendEOS: true, preserveStagingRing: prefilledStagingRing)
            }
        } else if activeClient != nil {
            teardownSessionOnQueue(sendEOS: true, preserveStagingRing: prefilledStagingRing)
        }

        // 2. Open fresh TCP+UDP session (with automatic S16/S24 -> S32_LE ALSA hw: fallback if rejected)
        var effectiveSpec = targetSpec
        var effectiveFeed = desiredFeed
        var activeAdoptedStagingRing = prefilledStagingRing
        let enableZeroDCGuard = !allowLoopbackForTesting
        let openedClient: SDMLinkSessionClient
        do {
            openedClient = try SDMLinkSessionClient(
                endpoint: sdmInfo,
                initialSpec: effectiveSpec,
                adoptedAudioRing: nil,
                allowLoopbackForTesting: allowLoopbackForTesting,
                enableLiveZeroDCUnderflowGuard: enableZeroDCGuard
            )
        } catch SDMLinkClientError.handshakeRejected where !effectiveSpec.isNativeDSD && effectiveSpec.wireFormat != .s32LE && sdmInfo.supportedWireFormats.contains(.s32LE) {
            if activeAdoptedStagingRing != nil {
                detachAudioSubscribersOnQueue()
                activeAdoptedStagingRing = nil
            }
            effectiveSpec.wireFormat = .s32LE
            if case .processTapPCM(let srcBits, _) = effectiveFeed {
                effectiveFeed = .processTapPCM(sourceBits: srcBits, wireFormat: .s32LE)
            } else if case .dspEngine(let fmt) = effectiveFeed, (fmt == .pcm24LE || fmt == .pcm16LE) {
                effectiveFeed = .dspEngine(chunkFormat: .pcm32LE)
            }
            do {
                openedClient = try SDMLinkSessionClient(
                    endpoint: sdmInfo,
                    initialSpec: effectiveSpec,
                    adoptedAudioRing: nil,
                    allowLoopbackForTesting: allowLoopbackForTesting,
                    enableLiveZeroDCUnderflowGuard: enableZeroDCGuard
                )
            } catch {
                NSLog("[SDMLink] ❌ Failed opening S32_LE fallback session to %@:%u: %@",
                      sdmInfo.host, sdmInfo.tcpPort, error.localizedDescription)
                return (false, error.localizedDescription)
            }
        } catch {
            if prefilledStagingRing != nil {
                detachAudioSubscribersOnQueue()
            }
            NSLog("[SDMLink] ❌ Failed opening SDM-Link session to %@:%u: %@",
                  sdmInfo.host, sdmInfo.tcpPort, error.localizedDescription)
            return (false, error.localizedDescription)
        }

        let capturedRendererID = rendererID
        let allowAutoRecover = !allowLoopbackForTesting
        openedClient.onPeerDisconnected = { [weak self, weak openedClient] in
            self?.queue.async { [weak self, weak openedClient] in
                guard let self, let openedClient else { return }
                let (matchesCurrent, wasPausedHold): (Bool, Bool) = {
                    os_unfair_lock_lock(&self.stateSpinLock)
                    let m = (self.activeClient === openedClient)
                    let p = self.isPausedInClockHold
                    os_unfair_lock_unlock(&self.stateSpinLock)
                    return (m, p)
                }()
                if matchesCurrent {
                    let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    let sessionAgeNs = (self.sessionActivatedAtMonoNs > 0) ? (nowNs &- self.sessionActivatedAtMonoNs) : 0
                    if sessionAgeNs > 8_000_000_000 {
                        self.consecutiveAutoReconnectAttempts = 0
                    }
                    NSLog("[SDMLink] 🔌 Peer disconnected mid-session on %@:%u — detaching audio producers",
                          openedClient.endpoint.host, openedClient.endpoint.tcpPort)
                    self.teardownSessionOnQueue(sendEOS: false)

                    guard allowAutoRecover,
                          !wasPausedHold,
                          !PlaybackRouter.shared.isTestingEnvironment,
                          !DLNADiscoveryManager.shared.isRendererPausedOrStopped,
                          let activeRenderer = DLNADiscoveryManager.shared.getActiveRenderer(),
                          activeRenderer.id == capturedRendererID,
                          activeRenderer.isSDMLink else {
                        return
                    }
                    let sinceLastRetryNs = (self.lastAutoReconnectMonoNs > 0) ? (nowNs &- self.lastAutoReconnectMonoNs) : UInt64.max
                    if sinceLastRetryNs > 15_000_000_000 {
                        self.consecutiveAutoReconnectAttempts = 0
                    }
                    guard self.consecutiveAutoReconnectAttempts < 2 else {
                        NSLog("[SDMLink] ⚠️ Suppressing further auto-reconnect attempts on %@:%u after %d rapid drops",
                              openedClient.endpoint.host, openedClient.endpoint.tcpPort, self.consecutiveAutoReconnectAttempts)
                        return
                    }
                    self.consecutiveAutoReconnectAttempts += 1
                    self.lastAutoReconnectMonoNs = nowNs
                    let attempt = self.consecutiveAutoReconnectAttempts
                    self.queue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self else { return }
                        guard !self.hasConnectedOrHeldSession,
                              !DLNADiscoveryManager.shared.isRendererPausedOrStopped,
                              let curRenderer = DLNADiscoveryManager.shared.getActiveRenderer(),
                              curRenderer.id == capturedRendererID,
                              curRenderer.isSDMLink else {
                            return
                        }
                        let status = MusicBridge.shared.getPlayerStatus()
                        let isPink = RoomAcousticService.shared.isTestSignalPlaying
                        guard status.isPlaying || isPink else { return }
                        let tapFmt = AudioProcessTapService.shared.currentFormatSync()
                        let title: String = {
                            if isPink {
                                return AMRLocalization.tr("AMR — Reference Pink Noise (Room EQ)", "AMR — Тестовый розовый шум (АЧХ)")
                            }
                            guard let t = status.track else { return "Apple Music" }
                            return t.artist.isEmpty ? t.name : "\(t.artist) - \(t.name)"
                        }()
                        NSLog("[SDMLink] 🔄 Auto-reconnecting active playback session to %@:%u (attempt %d/2, title='%@')",
                              openedClient.endpoint.host, openedClient.endpoint.tcpPort, attempt, title)
                        self.startOrReconfigurePlayback(
                            renderer: curRenderer,
                            inputSampleRateHz: max(44_100, tapFmt.sampleRate),
                            inputBitDepth: tapFmt.bitDepth,
                            streamTitle: title,
                            isGaplessTrackContinuation: false,
                            flushForSeek: true,
                            isAutoReconnectAttempt: true
                        )
                    }
                }
            }
        }

        os_unfair_lock_lock(&stateSpinLock)
        self.activeClient = openedClient
        self.activeRendererID = rendererID
        self.isPausedInClockHold = false
        self.isTransitionClockHold = false
        os_unfair_lock_unlock(&stateSpinLock)
        self.sessionActivatedAtMonoNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        let effBpf = max(1, effectiveSpec.bytesPerFrame)
        let effChunkBytes = max(effBpf, (sdmInfo.udpPayloadBytes / effBpf) * effBpf)
        let effBytesPerSec = Int64(effectiveSpec.alsaSampleRateHz) * Int64(effBpf)
        let effMaxAdoptedBytes = max(effChunkBytes * 4, Int((effBytesPerSec * 220) / 1_000))
        sinkBox.handoffAtomically(
            fromStaging: activeAdoptedStagingRing,
            toClient: openedClient,
            frameAlignment: effectiveSpec.bytesPerFrame,
            maxAdoptedBytes: effMaxAdoptedBytes
        )
        attachAudioSubscriberOnQueue(effectiveFeed, client: openedClient)
        let tel = openedClient.telemetrySnapshot()
        NSLog(
            "[SDMLink] 🚀 Session active -> %@:%u (%@, sid=0x%04X, fmt=%@, alsaRate=%u Hz, prefill=%d B, title='%@')",
            sdmInfo.host,
            sdmInfo.tcpPort,
            tel.isUDPIsoMode ? "Mode A UDP-ISO 1360B" : "Mode B Pure TCP",
            tel.sessionID,
            effectiveSpec.wireFormat.tokenName,
            effectiveSpec.alsaSampleRateHz,
            openedClient.audioRing.availableToRead,
            effectiveSpec.streamName
        )
        return (true, tel.isUDPIsoMode ? "udp-iso" : "tcp")
    }

    private func attachAudioSubscriberOnQueue(_ desired: ActiveFeedSource, client: SDMLinkSessionClient) {
        attachAudioSubscriberToRingOnQueue(
            desired,
            ring: client.audioRing,
            frameAlignment: client.currentSpec.bytesPerFrame,
            clientForClockHold: client
        )
    }

    private func attachAudioSubscriberToRingOnQueue(
        _ desired: ActiveFeedSource,
        ring: SDMLinkSPSCByteRingBuffer,
        frameAlignment: Int,
        clientForClockHold: SDMLinkSessionClient?
    ) {
        let bpf = max(1, frameAlignment)
        // Preserve active subscriber (`dopPackerState` `0x05`/`0xFA` alternation & `dsdU32Accumulator`) in-place
        // whenever `desired` feed format is unchanged — retargeting atomically through `sinkBox` with 0 dropped tiles!
        if activeFeedSource == desired && desired != .none {
            attachedTargetRing = ring
            attachedClockHoldClient = clientForClockHold
            sinkBox.bindTarget(ring: ring, frameAlignment: bpf, client: clientForClockHold)
            return
        }
        detachAudioSubscribersOnQueue()
        activeFeedSource = desired
        attachedTargetRing = ring
        attachedClockHoldClient = clientForClockHold
        if desired == .none {
            sinkBox.parkMuted()
            return
        }
        sinkBox.bindTarget(ring: ring, frameAlignment: bpf, client: clientForClockHold)
        let localSinkBox = self.sinkBox

        switch desired {
        case .none:
            break

        case .processTapPCM(let sourceBits, let wireFormat):
            AudioProcessTapService.shared.addSubscriber(id: tapSubscriberID) { pcmChunk in
                guard !pcmChunk.isEmpty else { return }
                let transformed: Data
                if sourceBits <= 16 {
                    switch wireFormat {
                    case .s16LE:
                        transformed = pcmChunk
                    case .s32LE:
                        transformed = SDMLinkPCMPacker.widenS16LEToS32LE(pcmChunk)
                    case .s24_3LE:
                        transformed = SDMLinkPCMPacker.widenS16LEToS24_3LE(pcmChunk)
                    case .dsdU32BE, .dsdU32LE:
                        return
                    }
                } else {
                    switch wireFormat {
                    case .s24_3LE:
                        transformed = pcmChunk
                    case .s32LE:
                        transformed = SDMLinkPCMPacker.widenS24_3LEToS32LE(pcmChunk)
                    case .s16LE:
                        transformed = SDMLinkPCMPacker.narrowS24_3LEToS16LE(pcmChunk)
                    case .dsdU32BE, .dsdU32LE:
                        return
                    }
                }
                localSinkBox.writeData(transformed)
            }

        case .dspEngine(let chunkFormat):
            // Zero-allocation lock-free path from `realtimePipelineLoop` (`Sinc-M 262k + 7EC`) directly into 8 MiB `SDMLinkSPSCByteRingBuffer`!
            AudioEngineController.shared.addLockFreeNetworkDSPStreamSubscriber(
                id: dspSubscriberID,
                format: chunkFormat,
                skipSyntheticIdleSilence: true
            ) { rawPtr, byteCount in
                localSinkBox.writeRawBytes(rawPtr, count: byteCount)
            }
        }
    }

    private func detachAudioSubscribersOnQueue() {
        sinkBox.parkMuted()
        switch activeFeedSource {
        case .none:
            break
        case .processTapPCM:
            AudioProcessTapService.shared.removeSubscriber(id: tapSubscriberID)
        case .dspEngine:
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: dspSubscriberID)
        }
        activeFeedSource = .none
        attachedTargetRing = nil
        attachedClockHoldClient = nil
    }

    private func startClockHoldKeepAliveTimerOnQueue() {
        cancelClockHoldTimerOnQueue()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            os_unfair_lock_lock(&self.stateSpinLock)
            let pausedHeld = self.isPausedInClockHold
            let transHeld = self.isTransitionClockHold
            let stillHeld = pausedHeld || transHeld
            let client = self.activeClient
            os_unfair_lock_unlock(&self.stateSpinLock)

            guard stillHeld, let client, client.isHealthyAndConnected else {
                self.cancelClockHoldTimerOnQueue()
                return
            }

            let elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- self.clockHoldStartedAtMono
            let limitNs = pausedHeld ? Self.maxClockHoldIdleNanoseconds : Self.maxTransitionClockHoldNanoseconds
            if elapsedNs >= limitNs {
                NSLog("[SDMLink] 💤 Clock-Hold idle limit exceeded (%@) — sending graceful EOS", pausedHeld ? "60s pause" : "20s transition")
                self.teardownSessionOnQueue(sendEOS: true)
                return
            }
            if client.endpoint.supportsClockHold && !client.sendClockHold(flushLocalFIFO: false) {
                self.teardownSessionOnQueue(sendEOS: false)
            }
        }
        timer.resume()
        clockHoldTimer = timer
    }

    private func cancelClockHoldTimerOnQueue() {
        clockHoldTimer?.cancel()
        clockHoldTimer = nil
    }

    private func teardownSessionOnQueue(
        sendEOS: Bool,
        preserveStagingRing: SDMLinkSPSCByteRingBuffer? = nil
    ) {
        cancelClockHoldTimerOnQueue()
        if let preserveStagingRing, attachedTargetRing === preserveStagingRing {
            // Keep prefill subscriber bound to the new format's staging ring while closing the old client
        } else {
            detachAudioSubscribersOnQueue()
            os_unfair_lock_lock(&stateSpinLock)
            stagingPrefillRing = nil
            os_unfair_lock_unlock(&stateSpinLock)
        }

        os_unfair_lock_lock(&stateSpinLock)
        let client = activeClient
        activeClient = nil
        activeRendererID = ""
        isPausedInClockHold = false
        isTransitionClockHold = false
        os_unfair_lock_unlock(&stateSpinLock)

        client?.closeGracefully(sendEOS: sendEOS)
    }
}
