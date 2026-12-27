//
//  AudioProcessTapService.swift
//  AMRMac
//
//  High-Resolution CoreAudio Process Tap Service for Apple Music
//  Captures real-time uncompressed PCM audio from Music.app (up to 24-bit / 192 kHz)
//  and feeds it to network streamers (BluOS / DLNA / UPnP) and local DSP pipelines.
//

import Foundation
import Accelerate
import CoreAudio
import AppKit
import os

public final class AudioProcessTapService: @unchecked Sendable {
    public static let shared = AudioProcessTapService()

    internal static let queueSpecificKey = DispatchSpecificKey<Void>()
    internal static let streamScratchTileFrames: Int = 4096
    internal static let rtConvertScratchFrames: Int = 8192
    internal static let streamFloatRingCapacityFrames: Int = 131_072
    internal static let tapControlSignalNonZeroDetected: UInt = 1 << 0
    internal static let tapControlSignalSuspendZeroedPassthrough: UInt = 1 << 1
    internal static let tapControlSignalRebindZeroedDSPTap: UInt = 1 << 2
    internal static let tapControlSignalFormatDriftDetected: UInt = 1 << 3
    internal static let tapControlSignalPostDecoderRelatch: UInt = 1 << 4
    internal static let passiveIdleSuspendTimeoutSec: Double = 45.0
    internal let queue = DispatchQueue(label: "org.ksholokhov.amr.audiotap", qos: .userInteractive)

    // CoreAudio objects
    internal var tapObjectID: AudioObjectID = 0
    internal var aggregateDeviceID: AudioObjectID = 0
    internal var ioProcID: AudioDeviceIOProcID?

    // Stream parameters (RT-safe spinlocks — never call Objective-C NSLock from CoreAudio IOProc)
    internal var formatSpinLock = os_unfair_lock_s()
    internal var _sampleRate: Int = 44100
    internal var _bitDepth: Int = 16

    public internal(set) var sampleRate: Int {
        get {
            os_unfair_lock_lock(&formatSpinLock)
            let v = _sampleRate
            os_unfair_lock_unlock(&formatSpinLock)
            return v
        }
        set {
            os_unfair_lock_lock(&formatSpinLock)
            _sampleRate = newValue
            os_unfair_lock_unlock(&formatSpinLock)
        }
    }
    public let channels: Int = 2
    public internal(set) var bitDepth: Int {
        get {
            os_unfair_lock_lock(&formatSpinLock)
            let v = _bitDepth
            os_unfair_lock_unlock(&formatSpinLock)
            return v
        }
        set {
            os_unfair_lock_lock(&formatSpinLock)
            _bitDepth = newValue
            os_unfair_lock_unlock(&formatSpinLock)
        }
    }
    public var bitsPerSample: Int { bitDepth }
    public var bytesPerFrame: Int { channels * (bitDepth / 8) }

    internal var _isCapturing: Bool = false
    internal var _isTapMuted: Bool = false
    internal var _isRealTapActiveFlag: Bool = false

    public internal(set) var isCapturing: Bool {
        get {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            let v = _isCapturing
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            return v
        }
        set {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            _isCapturing = newValue
            os_unfair_lock_unlock(&mutingGuardSpinLock)
        }
    }

    public var isRealTapActive: Bool {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let v = _isRealTapActiveFlag
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return v
    }

    internal var isTapMuted: Bool {
        get {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            let v = _isTapMuted
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            return v
        }
        set {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            _isTapMuted = newValue
            os_unfair_lock_unlock(&mutingGuardSpinLock)
        }
    }

    /// Lock-free / spinlock-safe check whether a real CoreAudio Process Tap is currently active and configured as `.muted`.
    public var isTapCurrentlyMuted: Bool {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let v = _isRealTapActiveFlag && _isTapMuted
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return v
    }

    @usableFromInline
    @inline(__always)
    internal func syncRealTapActiveFlag() {
        let active = (aggregateDeviceID != 0 && tapObjectID != 0)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        _isRealTapActiveFlag = active
        os_unfair_lock_unlock(&mutingGuardSpinLock)
    }

    internal var isPassiveAnalysisActive: Bool = false
    internal var isWLEDTapConsumerActive: Bool = false
    internal var isPassiveTapDeferredForOutputRateSwitch: Bool = false
    internal var passiveTapDeferUntilMono: Double = 0.0
    internal var isPassiveTapIdleSuspended: Bool = false
    internal var passivePausedSinceMono: Double? = nil
    internal var pendingDeferredTapRecoveryWorkItem: DispatchWorkItem? = nil
    internal var isMutingGuardZeroFill: Bool = false
    internal var transientCrossGridMuteDeadlineNs: UInt64 = 0
    internal var midTrackRelatchMuteDeadlineNs: UInt64 = 0
    internal var lastTapCaptureStartWallDate: Date = .distantPast
    internal var activeInputStreamASBD = AudioStreamBasicDescription()
    internal var hasActiveInputStreamASBD: Bool = false
    internal var isAwaitingPostDecoderTapRelatchFlag: Bool = false
    internal var relatchAwaitingLiveDecoderLogFlag: Bool = false
    internal var suppressPreDecoderAudioUntilRelatchFlag: Bool = false
    internal var suppressPreDecoderDeadlineNs: UInt64 = 0
    internal var hasObservedNonZeroPreRelatchInputFlag: Bool = false
    internal var _virtualHostClockSwitchedSinceLastLiveRelatch: Bool = false
    internal var _lastVirtualHostClockSwitchUptimeNs: UInt64 = 0
    internal var _lastTransportResumeUptimeNs: UInt64 = 0
    internal var mutingGuardSpinLock = os_unfair_lock_s()
    internal var streamScratchSpinLock = os_unfair_lock_s()
    internal let streamScratchL: UnsafeMutablePointer<Float>
    internal let streamScratchR: UnsafeMutablePointer<Float>
    internal let streamScratchPCMBytes: UnsafeMutablePointer<UInt8>
    internal let rtConvertScratchL: UnsafeMutablePointer<Float>
    internal let rtConvertScratchR: UnsafeMutablePointer<Float>

    internal let streamFloatRingBuffer: SPSCStereoFloatRingBuffer
    internal var streamDrainSignalSource: DispatchSourceUserDataAdd!
    internal var tapControlSignalSource: DispatchSourceUserDataOr!
    internal var ditherSeedL: UInt64 = 0x853C_49E6_748F_EA9B
    internal var ditherSeedR: UInt64 = 0xDA3E_39CB_94B9_5BDB
    internal var simulatedHostSupportedRatesForTesting: [Double]? = nil
    internal var postDecoderRelatchWorkItem: DispatchWorkItem? = nil
    internal var postDecoderFallbackPollWorkItem: DispatchWorkItem? = nil
    internal var postDecoderFallbackPollCount: Int = 0
    internal var postDecoderFallbackGraceUsed: Bool = false
    internal var tapFormatListenerBlock: AudioObjectPropertyListenerBlock? = nil
    internal var aggDeviceListenerBlock: AudioObjectPropertyListenerBlock? = nil
    internal var aggStreamListenerEntries: [(streamID: AudioStreamID, block: AudioObjectPropertyListenerBlock)] = []
    internal var configuredAggregateBufferFrameSize: UInt32 = 512
    internal var _isClockAnchoredActiveTap: Bool = false
    internal var activeClockAnchorDeviceUID: String = ""
    internal var hostOutputDeviceIDForListener: AudioObjectID = 0
    internal var hostOutputDeviceBufferListenerBlock: AudioObjectPropertyListenerBlock? = nil
    internal var midTrackPrebufferRelatchWorkItem: DispatchWorkItem? = nil
    internal var lastMidTrackRelatchSignature: String? = nil
    internal var sameTrackQueueRebuildWorkItem: DispatchWorkItem? = nil
    internal var lastLatchedAudioQueueRPSerial: Int? = nil
    internal var onDSPTapBoundForTesting: ((Int) -> Void)? = nil
    internal var onPostDecoderRelatchExecutedForTesting: ((Int) -> Void)? = nil
    internal var onMidTrackHitlessRelatchExecutedForTesting: ((Int, Int) -> Void)? = nil
    internal var onMidTrackPrebufferPassiveVerifiedForTesting: ((Int, Int) -> Void)? = nil
    internal var onSameTrackQueueRebuildRelatchForTesting: ((Int, Int?) -> Void)? = nil

    public internal(set) var isClockAnchoredActiveTap: Bool {
        get {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            let v = _isClockAnchoredActiveTap
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            return v
        }
        set {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            _isClockAnchoredActiveTap = newValue
            os_unfair_lock_unlock(&mutingGuardSpinLock)
        }
    }

    internal var isMidTrackRelatchInputMuted: Bool {
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        if midTrackRelatchMuteDeadlineNs != 0 && nowNs >= midTrackRelatchMuteDeadlineNs {
            midTrackRelatchMuteDeadlineNs = 0
        }
        let active = (midTrackRelatchMuteDeadlineNs != 0)
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return active
    }

    // Subscriber callbacks: (UUID, (Data) -> Void)
    internal var subscribers: [UUID: (Data) -> Void] = [:]
    internal var hasActiveSubscribersFlag: Bool = false

    // Audio buffering & silence generation
    internal var chunkAccumulator = Data()
    internal var targetChunkFrameCount: Int {
        // Target ~50ms of audio at current sample rate
        return max(512, sampleRate / 20)
    }
    internal var lastAudioReceivedTimeMono: Double = -1.0e9
    internal var lastNonZeroAudioTimeMono: Double = -1.0e9
    internal var lastTapCaptureStartMono: Double = -1.0e9
    internal var mutedZeroSignalAccumulatedSec: Double = 0.0
    internal var dspZeroSignalAccumulatedSec: Double = 0.0
    internal var zeroedDSPTapRebindCountForCurrentCycle: Int = 0
    internal var hasDeliveredNonZeroAudioForCurrentTapCycle: Bool = false
    internal var consecutiveSilentTapBlocks: Int = 0
    internal var silenceTimer: DispatchSourceTimer?
    internal var silenceTimerIsFast50ms: Bool = false
    internal var silenceTickCount: Int = 0
    internal var autoHealCount: Int = 0
    internal var rateConvergenceGeneration: UInt64 = 0
    internal var tappedProcessObjectIDs: Set<AudioObjectID> = []
    internal var silenceSpinLock = os_unfair_lock_s()
    internal var isTestingEnv: Bool { PlaybackRouter.shared.isTestingEnvironment || AppStorageProvider.isRunningUnderXCTest }

    private init() {
        queue.setSpecific(key: Self.queueSpecificKey, value: ())
        streamScratchL = UnsafeMutablePointer<Float>.allocate(capacity: Self.streamScratchTileFrames)
        streamScratchR = UnsafeMutablePointer<Float>.allocate(capacity: Self.streamScratchTileFrames)
        streamScratchL.initialize(repeating: 0, count: Self.streamScratchTileFrames)
        streamScratchR.initialize(repeating: 0, count: Self.streamScratchTileFrames)

        let rtConvertBytes = Self.rtConvertScratchFrames * MemoryLayout<Float>.stride
        rtConvertScratchL = UnsafeMutablePointer<Float>.allocate(capacity: Self.rtConvertScratchFrames)
        rtConvertScratchR = UnsafeMutablePointer<Float>.allocate(capacity: Self.rtConvertScratchFrames)
        rtConvertScratchL.initialize(repeating: 0, count: Self.rtConvertScratchFrames)
        rtConvertScratchR.initialize(repeating: 0, count: Self.rtConvertScratchFrames)
        _ = mlock(rtConvertScratchL, rtConvertBytes)
        _ = mlock(rtConvertScratchR, rtConvertBytes)

        let maxTilePCMBytes = Self.streamScratchTileFrames * 6
        streamScratchPCMBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: maxTilePCMBytes)
        streamScratchPCMBytes.initialize(repeating: 0, count: maxTilePCMBytes)

        streamFloatRingBuffer = SPSCStereoFloatRingBuffer(minimumFrameCapacity: Self.streamFloatRingCapacityFrames)

        let drainSource = DispatchSource.makeUserDataAddSource(queue: queue)
        self.streamDrainSignalSource = drainSource
        drainSource.setEventHandler { [weak self] in
            self?.drainStreamPCMRingBufferOnQueue()
        }
        drainSource.resume()

        let controlSource = DispatchSource.makeUserDataOrSource(queue: queue)
        self.tapControlSignalSource = controlSource
        controlSource.setEventHandler { [weak self] in
            guard let self = self else { return }
            let flags = self.tapControlSignalSource.data
            if (flags & Self.tapControlSignalNonZeroDetected) != 0 {
                RoomAcousticService.shared.notifyNonZeroTapSignalDetected()
            }
            if (flags & Self.tapControlSignalSuspendZeroedPassthrough) != 0 {
                RoomAcousticService.shared.suspendLocalPassthroughDueToZeroedTap()
            }
            if (flags & Self.tapControlSignalRebindZeroedDSPTap) != 0 {
                self.rebindZeroedDSPTapOnQueueIfNeeded()
            }
            if (flags & Self.tapControlSignalFormatDriftDetected) != 0 {
                self.handleActiveTapFormatDriftOnQueue()
            }
            if (flags & Self.tapControlSignalPostDecoderRelatch) != 0 {
                self.handlePostDecoderTapRelatchSignalOnQueue()
            }
        }
        controlSource.resume()
    }

    deinit {
        tapControlSignalSource?.cancel()
        streamDrainSignalSource?.cancel()
        runSyncOnQueue {
            stopCaptureInternal()
        }
        let rtConvertBytes = Self.rtConvertScratchFrames * MemoryLayout<Float>.stride
        _ = munlock(rtConvertScratchL, rtConvertBytes)
        _ = munlock(rtConvertScratchR, rtConvertBytes)
        rtConvertScratchL.deinitialize(count: Self.rtConvertScratchFrames)
        rtConvertScratchL.deallocate()
        rtConvertScratchR.deinitialize(count: Self.rtConvertScratchFrames)
        rtConvertScratchR.deallocate()
        streamScratchL.deinitialize(count: Self.streamScratchTileFrames)
        streamScratchL.deallocate()
        streamScratchR.deinitialize(count: Self.streamScratchTileFrames)
        streamScratchR.deallocate()
        let maxTilePCMBytes = Self.streamScratchTileFrames * 6
        streamScratchPCMBytes.deinitialize(count: maxTilePCMBytes)
        streamScratchPCMBytes.deallocate()
    }

    @inline(__always)
    internal func clearStreamFloatRingFromConsumerSafely() {
        if isRealTapActive {
            os_unfair_lock_lock(&streamScratchSpinLock)
            _ = streamFloatRingBuffer.discardAvailableForConsumer()
            os_unfair_lock_unlock(&streamScratchSpinLock)
        } else {
            os_unfair_lock_lock(&streamScratchSpinLock)
            streamFloatRingBuffer.reset()
            os_unfair_lock_unlock(&streamScratchSpinLock)
        }
    }

    @inline(__always)
    internal func runSyncOnQueue<T>(_ block: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.queueSpecificKey) != nil {
            return block()
        }
        return queue.sync(execute: block)
    }

    // MARK: - Subscriber Management

    public func addSubscriber(id: UUID, onAudioChunk: @escaping (Data) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.subscribers[id] = onAudioChunk
            self.isPassiveTapIdleSuspended = false
            self.passivePausedSinceMono = nil
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            self.hasActiveSubscribersFlag = !self.subscribers.isEmpty
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
            NSLog("[AudioProcessTapService] 🎧 Added stream subscriber \(id). Total active: \(self.subscribers.count)")
            if !self.isRealTapActive {
                self.startCaptureInternal()
            } else if self.silenceTimer != nil && !self.silenceTimerIsFast50ms {
                self.startSilenceGenerator()
            }
        }
    }

    public func removeSubscriber(id: UUID) {
        queue.async { [weak self] in
            self?.removeSubscriberOnQueue(id: id)
        }
    }

    public func removeSubscriberSync(id: UUID) {
        runSyncOnQueue {
            self.removeSubscriberOnQueue(id: id)
        }
    }

    private func removeSubscriberOnQueue(id: UUID) {
        guard subscribers.removeValue(forKey: id) != nil else { return }
        os_unfair_lock_lock(&mutingGuardSpinLock)
        hasActiveSubscribersFlag = !subscribers.isEmpty
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        if subscribers.isEmpty && silenceTimer != nil && silenceTimerIsFast50ms && !RoomAcousticService.shared.isTestSignalPlaying {
            startSilenceGenerator()
        }
        NSLog("[AudioProcessTapService] 🔌 Removed stream subscriber \(id). Remaining: \(subscribers.count)")
        if subscribers.isEmpty && !isWLEDTapConsumerActive && !isPassiveAnalysisActive && !AudioEngineController.shared.isActivePipelineHook && !RoomAcousticService.shared.isLocalPassthroughEQActive {
            // Keep capture running for a 3-second grace period in case streamer re-requests
            queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                if self.subscribers.isEmpty && !self.isWLEDTapConsumerActive && !self.isPassiveAnalysisActive && !AudioEngineController.shared.isActivePipelineHook && !RoomAcousticService.shared.isLocalPassthroughEQActive && self.isCapturing {
                    NSLog("[AudioProcessTapService] No subscribers remaining. Stopping tap capture.")
                    self.stopCaptureInternal()
                }
            }
        }
    }

    public func setWLEDRealTimeTapConsumerActive(_ active: Bool) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isWLEDTapConsumerActive = active
            if active {
                self.isPassiveTapIdleSuspended = false
                self.passivePausedSinceMono = nil
                if !self.isRealTapActive && !self.isTestingEnv {
                    self.startCaptureInternal()
                }
            } else if self.subscribers.isEmpty && !self.isPassiveAnalysisActive && !AudioEngineController.shared.isActivePipelineHook && !RoomAcousticService.shared.isLocalPassthroughEQActive && self.isCapturing {
                self.stopCaptureInternal()
            }
        }
    }

    public var hasSubscribers: Bool {
        return runSyncOnQueue { !subscribers.isEmpty }
    }

    public var subscriberCount: Int {
        return runSyncOnQueue { subscribers.count }
    }

    /// Discards any buffered pre-seek / outgoing-track PCM frames in `streamFloatRingBuffer` and `chunkAccumulator`
    /// exclusively on `queue` (preserving single-consumer SPSC ownership under `streamScratchSpinLock`).
    public func flushStreamBuffersForDiscontinuity() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.flushStreamBuffersOnQueue()
        }
    }

    internal func flushStreamBuffersOnQueue() {
        os_unfair_lock_lock(&self.streamScratchSpinLock)
        _ = self.streamFloatRingBuffer.discardAvailableForConsumer()
        if !self.chunkAccumulator.isEmpty {
            self.chunkAccumulator.removeAll(keepingCapacity: true)
        }
        os_unfair_lock_unlock(&self.streamScratchSpinLock)
    }

    /// Atomically applies `(sampleRate, bitDepth)` to the host virtual/local clock & `CATapDescription` aggregate device,
    /// ensures capture is running, and optionally flushes pre-transition/pre-rewind ring frames synchronously on `queue`
    /// BEFORE `SDMLinkTransportManager` attaches `stagingPrefillRing` or releases `Music.app` transport hold.
    @discardableResult
    public func prepareCaptureForNetworkStreamSync(
        sampleRate: Int,
        bitDepth: Int,
        flushDiscontinuity: Bool
    ) -> (sampleRate: Int, bitDepth: Int) {
        return runSyncOnQueue {
            self.applyFormatOnQueue(
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                notifyEngineOnRateChange: true,
                originatedFromDSPEngine: false
            )
            if !self.isTestingEnv {
                self.isPassiveTapIdleSuspended = false
                self.passivePausedSinceMono = nil
                self.pendingDeferredTapRecoveryWorkItem?.cancel()
                self.pendingDeferredTapRecoveryWorkItem = nil
                let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer
                    || AudioEngineController.shared.isActivePipelineHook
                    || RoomAcousticService.shared.isLocalPassthroughEQActive
                if self.isRealTapActive && self.isTapMuted != shouldMute {
                    self.stopCaptureInternal()
                }
                if !self.isRealTapActive {
                    self.startCaptureInternal()
                }
            }
            if flushDiscontinuity {
                self.flushStreamBuffersOnQueue()
            }
            if !AudioEngineController.shared.isHoldingTransportForHardwareClockLock {
                self.clearTransientCrossGridBoundaryMute()
            }
            return (self.sampleRate, self.bitDepth)
        }
    }

    // MARK: - Capture Control

    public func setMutingGuardZeroFill(_ active: Bool) {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        isMutingGuardZeroFill = active
        os_unfair_lock_unlock(&mutingGuardSpinLock)
    }

    /// Arms a bounded pre-EOF / cross-grid track-boundary zero-fill mute (`<= maxDurationSeconds`, default `1.6s`)
    /// so `Music.app`'s FairPlay HLS gapless Segment 0 cannot leak ~0.5s of the incoming track in the outgoing track's clock grid
    /// (on USB DAC `HQ NOS PCM` / `DoP` or UPnP `/stream/live.wav`) before `resetTrackState` & transport hold/rewind run.
    public func armTransientCrossGridBoundaryMute(maxDurationSeconds: TimeInterval = 1.6) {
        let clampedNs = UInt64(max(0.05, min(3.0, maxDurationSeconds)) * 1_000_000_000.0)
        let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &+ clampedNs
        os_unfair_lock_lock(&mutingGuardSpinLock)
        if deadline > transientCrossGridMuteDeadlineNs {
            transientCrossGridMuteDeadlineNs = deadline
        }
        os_unfair_lock_unlock(&mutingGuardSpinLock)
    }

    public func clearTransientCrossGridBoundaryMute() {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        transientCrossGridMuteDeadlineNs = 0
        os_unfair_lock_unlock(&mutingGuardSpinLock)
    }

    public var isZeroFillingForMutingGuard: Bool {
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        if transientCrossGridMuteDeadlineNs != 0 && nowNs >= transientCrossGridMuteDeadlineNs {
            transientCrossGridMuteDeadlineNs = 0
        }
        let v = isMutingGuardZeroFill || (transientCrossGridMuteDeadlineNs != 0 && nowNs < transientCrossGridMuteDeadlineNs)
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return v
    }

    internal func scheduleDeferredTapRecoveryOnQueue(delay: TimeInterval = 0.22) {
        pendingDeferredTapRecoveryWorkItem?.cancel()
        let safeDelay = max(0.05, min(2.0, delay))
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingDeferredTapRecoveryWorkItem = nil
            guard !self.isTestingEnv else { return }
            if AudioEngineController.shared.isHardwareReconfigurationInFlight {
                self.scheduleDeferredTapRecoveryOnQueue(delay: 0.20)
                return
            }
            let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer
                || AudioEngineController.shared.isActivePipelineHook
                || RoomAcousticService.shared.isLocalPassthroughEQActive
            if !shouldMute && self.isPassiveTapDeferredOnQueue() {
                let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
                let rem = max(0.08, self.passiveTapDeferUntilMono - nowMono + 0.03)
                self.scheduleDeferredTapRecoveryOnQueue(delay: rem)
                return
            }
            let hasActiveNonPassiveConsumer = !self.subscribers.isEmpty
                || self.isWLEDTapConsumerActive
                || DLNADiscoveryManager.shared.hasActiveRenderer
                || AudioEngineController.shared.isActivePipelineHook
                || RoomAcousticService.shared.isLocalPassthroughEQActive
            let needsTap = hasActiveNonPassiveConsumer || (self.isPassiveAnalysisActive && !self.isPassiveTapIdleSuspended)
            guard needsTap else { return }
            if !shouldMute && !DLNADiscoveryManager.shared.hasActiveRenderer && !AudioEngineController.shared.isActivePipelineHook,
               let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0 {
                let hwRate = HALDeviceManager.nominalSampleRate(deviceID: defID)
                if hwRate >= 44_100.0 && !self.isRealTapActive {
                    self.sampleRate = Int(hwRate.rounded())
                }
            }
            if self.isRealTapActive && self.isTapMuted != shouldMute {
                self.stopCaptureInternal()
            }
            if !self.isRealTapActive {
                self.startCaptureInternal()
            }
        }
        pendingDeferredTapRecoveryWorkItem = item
        queue.asyncAfter(deadline: .now() + safeDelay, execute: item)
    }

    public func setPassiveAnalysisEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isPassiveAnalysisActive = enabled
            if !enabled {
                self.isPassiveTapIdleSuspended = false
                self.passivePausedSinceMono = nil
            }
            if !enabled && self.subscribers.isEmpty && !self.isWLEDTapConsumerActive && !AudioEngineController.shared.isActivePipelineHook && !RoomAcousticService.shared.isLocalPassthroughEQActive && self.isCapturing {
                NSLog("[AudioProcessTapService] 🛑 Spectral analyzer disabled and no subscribers remaining. Stopping passive tap.")
                self.stopCaptureInternal()
            }
        }
    }

    public func ensurePassiveAnalysisTapActive(sampleRate: Int, bitDepth: Int) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isPassiveAnalysisActive = true
            self.isPassiveTapIdleSuspended = false
            self.passivePausedSinceMono = nil

            var resolvedRate = sampleRate
            if !self.isTestingEnv && !DLNADiscoveryManager.shared.hasActiveRenderer && !AudioEngineController.shared.isActivePipelineHook,
               let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0 {
                let hwRate = HALDeviceManager.nominalSampleRate(deviceID: defID)
                if hwRate >= 44_100.0 {
                    resolvedRate = Int(hwRate.rounded())
                }
            }

            var formatChanged = false
            // Only seed initial sample rate when tap is not yet running (or in headless tests);
            // live sample-rate transitions are driven authoritatively via `setFormat(...)`.
            if resolvedRate > 0 && resolvedRate != self.sampleRate && (self.isTestingEnv || !self.isRealTapActive) {
                self.sampleRate = resolvedRate
                formatChanged = true
            }
            if (bitDepth == 16 || bitDepth == 20 || bitDepth == 24 || bitDepth == 32) && (self.isTestingEnv || !self.isRealTapActive) {
                let effectiveDepth = (bitDepth == 16) ? 16 : 24
                if effectiveDepth != self.bitDepth {
                    self.bitDepth = effectiveDepth
                    formatChanged = true
                }
            }
            if formatChanged {
                self.chunkAccumulator.removeAll()
            }
            guard !self.isTestingEnv else { return }
            if AudioEngineController.shared.isHardwareReconfigurationInFlight {
                self.scheduleDeferredTapRecoveryOnQueue(delay: 0.22)
                return
            }
            let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer || AudioEngineController.shared.isActivePipelineHook || RoomAcousticService.shared.isLocalPassthroughEQActive
            if !shouldMute && self.isPassiveTapDeferredOnQueue() {
                let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
                self.scheduleDeferredTapRecoveryOnQueue(delay: max(0.10, self.passiveTapDeferUntilMono - nowMono + 0.03))
                return
            }
            self.pendingDeferredTapRecoveryWorkItem?.cancel()
            self.pendingDeferredTapRecoveryWorkItem = nil
            if self.isRealTapActive && self.isTapMuted != shouldMute {
                NSLog("[AudioProcessTapService] 🔄 Recreating Process Tap to update muteBehavior (muted: \(shouldMute))")
                self.stopCaptureInternal()
            }
            if !self.isRealTapActive {
                self.startCaptureInternal()
            }
        }
    }

    public func startCapture() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isPassiveTapIdleSuspended = false
            self.passivePausedSinceMono = nil
            if !self.isTestingEnv && AudioEngineController.shared.isHardwareReconfigurationInFlight {
                self.scheduleDeferredTapRecoveryOnQueue(delay: 0.20)
                return
            }
            let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer || AudioEngineController.shared.isActivePipelineHook || RoomAcousticService.shared.isLocalPassthroughEQActive
            if !shouldMute && self.isPassiveTapDeferredOnQueue() {
                let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
                self.scheduleDeferredTapRecoveryOnQueue(delay: max(0.10, self.passiveTapDeferUntilMono - nowMono + 0.03))
                return
            }
            self.pendingDeferredTapRecoveryWorkItem?.cancel()
            self.pendingDeferredTapRecoveryWorkItem = nil
            if self.isRealTapActive && self.isTapMuted != shouldMute {
                self.stopCaptureInternal()
            }
            self.startCaptureInternal()
        }
    }

    public func stopCapture() {
        queue.async { [weak self] in
            self?.pendingDeferredTapRecoveryWorkItem?.cancel()
            self?.pendingDeferredTapRecoveryWorkItem = nil
            self?.isPassiveTapIdleSuspended = false
            self?.passivePausedSinceMono = nil
            self?.isPassiveTapDeferredForOutputRateSwitch = false
            self?.passiveTapDeferUntilMono = 0.0
            self?.stopCaptureInternal()
        }
    }

    internal func isPassiveTapDeferredOnQueue() -> Bool {
        guard isPassiveTapDeferredForOutputRateSwitch else { return false }
        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        if nowMono < passiveTapDeferUntilMono {
            return true
        }
        isPassiveTapDeferredForOutputRateSwitch = false
        passiveTapDeferUntilMono = 0.0
        return false
    }

    internal var isPassiveTapCurrentlyDeferredForTesting: Bool {
        var val = false
        runSyncOnQueue {
            val = self.isPassiveTapDeferredOnQueue()
        }
        return val
    }

    /// Synchronously detaches any active **unmuted passive** `CATapDescription` + `AMR Tap Aggregate` before
    /// `CoreAudioDeviceManager.setFormat` flips the physical DAC clock in `Bit-Perfect Passthrough` mode,
    /// preventing secondary `AMR Tap Aggregate` rate mutations or `120 ms` mid-intro `CATapDescription` recreations.
    @discardableResult
    public func suspendPassiveTapForOutputRateSwitchSync(
        targetSampleRate: Int,
        targetBitDepth: Int? = nil,
        allowInTesting: Bool = false
    ) -> Bool {
        guard allowInTesting || !isTestingEnv else { return false }
        var didSuspendOrDefer = false
        runSyncOnQueue {
            let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer
                || AudioEngineController.shared.isActivePipelineHook
                || RoomAcousticService.shared.isLocalPassthroughEQActive
            guard !shouldMute && !self.isTapMuted else { return }

            let hasPassiveConsumer = self.isPassiveAnalysisActive
                || self.isWLEDTapConsumerActive
                || !self.subscribers.isEmpty
                || self.isCapturing
                || self.isRealTapActive
                || self.isPassiveTapDeferredForOutputRateSwitch
            guard hasPassiveConsumer else { return }

            if targetSampleRate >= 44_100 && self.sampleRate != targetSampleRate {
                self.sampleRate = targetSampleRate
            }
            if let b = targetBitDepth, (b == 16 || b == 20 || b == 24 || b == 32) {
                let effectiveDepth = (b == 16) ? 16 : 24
                if self.bitDepth != effectiveDepth {
                    self.bitDepth = effectiveDepth
                }
            }
            self.rateConvergenceGeneration &+= 1
            if self.isCapturing || self.isRealTapActive {
                self.stopCaptureInternal()
            }
            let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
            self.isPassiveTapDeferredForOutputRateSwitch = true
            self.passiveTapDeferUntilMono = nowMono + 0.85
            didSuspendOrDefer = true
        }
        return didSuspendOrDefer
    }

    /// Re-attaches passive `CATapDescription` + `AMR Tap Aggregate` cleanly at the settled output rate once the DAC PLL/XO has locked.
    public func resumePassiveTapAfterOutputRateSwitchSync(
        settledSampleRate: Int? = nil,
        settledBitDepth: Int? = nil,
        allowInTesting: Bool = false
    ) {
        guard allowInTesting || !isTestingEnv else { return }
        runSyncOnQueue {
            let wasDeferred = self.isPassiveTapDeferredForOutputRateSwitch
            self.isPassiveTapDeferredForOutputRateSwitch = false
            self.passiveTapDeferUntilMono = 0.0
            guard wasDeferred else { return }

            if let b = settledBitDepth, (b == 16 || b == 20 || b == 24 || b == 32) {
                self.bitDepth = (b == 16) ? 16 : 24
            }
            var targetRate = settledSampleRate ?? self.sampleRate
            if !self.isTestingEnv,
               !DLNADiscoveryManager.shared.hasActiveRenderer,
               !AudioEngineController.shared.isActivePipelineHook,
               let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(),
               defID != 0 {
                let hwRate = HALDeviceManager.nominalSampleRate(deviceID: defID)
                if hwRate >= 44_100.0 {
                    targetRate = Int(hwRate.rounded())
                }
            }
            if targetRate >= 44_100 {
                self.sampleRate = targetRate
            }

            self.clearTransientCrossGridBoundaryMute()
            guard !self.isTestingEnv else { return }
            guard !AudioEngineController.shared.isHardwareReconfigurationInFlight else {
                self.scheduleDeferredTapRecoveryOnQueue(delay: 0.22)
                return
            }
            let hasConsumer = self.isWLEDTapConsumerActive
                || !self.subscribers.isEmpty
                || (self.isPassiveAnalysisActive && !self.isPassiveTapIdleSuspended)
            if hasConsumer && !self.isRealTapActive {
                self.startCaptureInternal()
            }
        }
    }

    /// Synchronously detaches any active `CATapDescription` / `AMR Tap Aggregate` from `Music.app` before
    /// `AudioEngineController.stopPipeline()` releases `705.6/768 kHz` USB DAC Hog Mode and switches macOS
    /// `DefaultOutputDevice` back to the physical DAC, preventing concurrent `coreaudiod` / `Music.app` AUHAL stalls.
    public func suspendForHardwareTeardownSync() {
        guard !isTestingEnv else { return }
        runSyncOnQueue {
            self.rateConvergenceGeneration &+= 1
            if self.isCapturing || self.isRealTapActive {
                self.stopCaptureInternal()
            }
        }
    }

    /// Returns `true` if a live, `.muted` `CATapDescription` + `AMR Tap Aggregate` is already active and locked 1:1
    /// to `targetRate` on the virtual bridge, allowing in-place `DoP <-> NOS` physical USB DAC switches to preserve
    /// the running capture tap without tearing down `Music.app`'s `FigAudioQueue`.
    internal func isHealthyActiveMutedDSPTap(atSampleRate targetRate: Int) -> Bool {
        guard !isTestingEnv, targetRate >= 44_100 else { return false }
        var healthy = false
        runSyncOnQueue {
            guard self.isRealTapActive,
                  self.isCapturing,
                  self.isTapMuted,
                  self.sampleRate == targetRate,
                  self.aggregateDeviceID != 0,
                  self.tapObjectID != 0 else {
                healthy = false
                return
            }
            let aggRate = self.readAggregateNominalRate()
            let tapRate = self.readUnderlyingTapSampleRate()
            let aggOk = (aggRate <= 0) || (abs(aggRate - Double(targetRate)) < 1.0)
            let tapOk = (tapRate <= 0) || (abs(tapRate - Double(targetRate)) < 1.0)
            healthy = aggOk && tapOk
        }
        return healthy
    }

    /// Synchronously binds (or verifies) a stream-scoped, clock-anchored `.muted` `CATapDescription` + `AMR Tap Aggregate`
    /// onto `AMRHiResBridge` right after `AMRHiResBridge` locks to `targetRate` and BEFORE `halManager.startOutput` spends
    /// `600..950 ms` locking the physical USB DAC UAC2 PLL, ensuring `Music.app`'s `AQMEIO_HAL` starts onto an already-tapped
    /// virtual bridge with zero mid-stream hot-attach race.
    public func bindCaptureForActiveDSPEngineSync(sampleRate targetRate: Int) {
        guard targetRate >= 44_100 else { return }
        runSyncOnQueue {
            self.bindCaptureForActiveDSPEngineOnQueue(sampleRate: targetRate)
        }
    }

    /// Asynchronously binds (or verifies) a clean `1:1` `CATapDescription` + `Aggregate Device` for the active DSP engine
    /// without firing any reverse `notifySourceSampleRateChanged` feedback into `AudioEngineController`.
    public func bindCaptureForActiveDSPEngine(sampleRate targetRate: Int) {
        guard targetRate >= 44_100 else { return }
        queue.async { [weak self] in
            self?.bindCaptureForActiveDSPEngineOnQueue(sampleRate: targetRate)
        }
    }

    private func bindCaptureForActiveDSPEngineOnQueue(sampleRate targetRate: Int) {
        let dspStillActiveOrStarting = AudioEngineController.shared.isActiveOrStartingDSPPipelineHook
            || AudioEngineController.shared.isHardwareReconfigurationInFlight
        let latestDesiredEngineRate = AudioEngineController.shared.currentSourceSampleRateHz
        if !dspStillActiveOrStarting || (latestDesiredEngineRate >= 44_100 && latestDesiredEngineRate != targetRate) {
            NSLog(
                "[AudioProcessTapService] 🛡 Ignored stale DSP->Tap bind (%d Hz) because newer target rate (%d Hz) is already pending",
                targetRate,
                latestDesiredEngineRate
            )
            return
        }
        self.isPassiveTapIdleSuspended = false
        self.passivePausedSinceMono = nil
        os_unfair_lock_lock(&self.silenceSpinLock)
        self.zeroedDSPTapRebindCountForCurrentCycle = 0
        self.dspZeroSignalAccumulatedSec = 0.0
        self.hasDeliveredNonZeroAudioForCurrentTapCycle = false
        os_unfair_lock_unlock(&self.silenceSpinLock)

        let rateDidChange = (self.sampleRate != targetRate)
        if rateDidChange {
            NSLog("[AudioProcessTapService] 🎛️ Switching tap sample rate to %d Hz (DSP pipeline lock, was %d Hz)", targetRate, self.sampleRate)
            self.sampleRate = targetRate
            self.clearStreamFloatRingFromConsumerSafely()
            self.chunkAccumulator.removeAll()
        }
        self.onDSPTapBoundForTesting?(targetRate)
        guard !self.isTestingEnv else { return }

        let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer
            || AudioEngineController.shared.isActiveOrStartingDSPPipelineHook
            || RoomAcousticService.shared.isLocalPassthroughEQActive
        let aggCurrent = self.readAggregateNominalRate()
        let tapCurrent = self.readUnderlyingTapSampleRate()
        let aggMismatch = (self.aggregateDeviceID != 0 && aggCurrent > 0 && abs(aggCurrent - Double(targetRate)) >= 1.0)
        let tapMismatch = (self.tapObjectID != 0 && tapCurrent > 0 && abs(tapCurrent - Double(targetRate)) >= 1.0)
        let muteMismatch = (self.isRealTapActive && self.isTapMuted != shouldMute)

        if self.isRealTapActive && (rateDidChange || aggMismatch || tapMismatch || muteMismatch) {
            NSLog(
                "[AudioProcessTapService] 🔄 Recreating Process Tap for 1:1 DSP grid lock at %d Hz (prevTap=%d Hz, prevAgg=%d Hz)",
                targetRate,
                Int(tapCurrent.rounded()),
                Int(aggCurrent.rounded())
            )
            self.stopCaptureInternal()
            self.sampleRate = targetRate
        }
        if !self.isRealTapActive {
            self.startCaptureInternal(notifyEngineOnRateChange: false)
        }
        self.clearTransientCrossGridBoundaryMute()
    }

    internal func enqueueAfterPendingTapOperations(_ block: @escaping @Sendable () -> Void) {
        queue.async(execute: block)
    }

    internal func isTrackTransitionOrAwaitingDecoderInFlight() -> Bool {
        if BitPerfectLogMonitor.shared.isAwaitingLiveDecoderStartup
            || AudioEngineController.shared.isHoldingTransportForHardwareClockLock {
            return true
        }
        return PlaybackStateStore.shared.withLock {
            let awaitingCloudStart = !PlaybackStateStore.shared.currentTrackPlaybackConfirmed
                && Date().timeIntervalSince(PlaybackStateStore.shared.lastCloudPlayTime ?? .distantPast) < 2.8
            return PlaybackStateStore.shared.isUserPaused
                || PlaybackStateStore.shared.isTransitioningTrack
                || PlaybackStateStore.shared.isStagingCloudTrack
                || PlaybackStateStore.shared.isActivelyStagingInBuffer
                || awaitingCloudStart
        }
    }

    internal func isClockAnchoredAndRateMatchedToTarget(_ targetRate: Int) -> Bool {
        guard isClockAnchoredActiveTap else { return false }
        guard !isTestingEnv else { return true }
        let aggHz = readAggregateNominalRate()
        let tapHz = readUnderlyingTapSampleRate()
        let aggMatched = (aggHz <= 0) || (abs(aggHz - Double(targetRate)) < 1.0)
        let tapMatched = (tapHz <= 0) || (abs(tapHz - Double(targetRate)) < 1.0)
        return aggMatched && tapMatched
    }

    internal func canEvaluateZeroedDSPTapRebind(nowMono: Double) -> Bool {
        guard !isClockAnchoredAndRateMatchedToTarget(self.sampleRate) else { return false }
        guard !isTrackTransitionOrAwaitingDecoderInFlight() else { return false }
        os_unfair_lock_lock(&silenceSpinLock)
        let eligible = !hasDeliveredNonZeroAudioForCurrentTapCycle
            && (nowMono - lastTapCaptureStartMono) <= 12.0
            && zeroedDSPTapRebindCountForCurrentCycle < 2
        os_unfair_lock_unlock(&silenceSpinLock)
        return eligible
    }

    internal func rebindZeroedDSPTapOnQueueIfNeeded() {
        guard !isTestingEnv else { return }
        guard !AudioEngineController.shared.isHardwareReconfigurationInFlight else { return }
        guard isRealTapActive else { return }
        if isClockAnchoredAndRateMatchedToTarget(self.sampleRate) {
            os_unfair_lock_lock(&silenceSpinLock)
            dspZeroSignalAccumulatedSec = 0.0
            os_unfair_lock_unlock(&silenceSpinLock)
            return
        }
        let hasMutedDSPRoute = isTapMuted && (AudioEngineController.shared.isActivePipelineHook || DLNADiscoveryManager.shared.hasActiveRenderer)
        let hasPassiveFFTRoute = !isTapMuted && isPassiveAnalysisActive && SpectralIntegrityAnalyzer.shared.isPlaying && !isPassiveTapDeferredOnQueue()
        guard hasMutedDSPRoute || hasPassiveFFTRoute else { return }
        guard !isTrackTransitionOrAwaitingDecoderInFlight() else {
            os_unfair_lock_lock(&silenceSpinLock)
            dspZeroSignalAccumulatedSec = 0.0
            os_unfair_lock_unlock(&silenceSpinLock)
            return
        }
        guard Self.isMusicAppRunningAudioOutput() else { return }

        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        var attemptNum = 0
        os_unfair_lock_lock(&silenceSpinLock)
        if !hasDeliveredNonZeroAudioForCurrentTapCycle
            && (nowMono - lastTapCaptureStartMono) <= 12.0
            && zeroedDSPTapRebindCountForCurrentCycle < 2 {
            zeroedDSPTapRebindCountForCurrentCycle += 1
            attemptNum = zeroedDSPTapRebindCountForCurrentCycle
            dspZeroSignalAccumulatedSec = 0.0
        }
        os_unfair_lock_unlock(&silenceSpinLock)
        guard attemptNum > 0 else { return }

        let targetRate = self.sampleRate
        NSLog(
            "[AudioProcessTapService] 🔄 Detected zeroed Process Tap after cross-grid clock switch while Music.app is playing — rebinding CATapDescription at %d Hz (attempt %d/2)...",
            targetRate,
            attemptNum
        )
        stopCaptureInternal()
        self.sampleRate = targetRate
        startCaptureInternal(notifyEngineOnRateChange: false, isPostDecoderRelatch: true)
        AudioEngineController.shared.requestDiscontinuityFlush()
    }

    public struct PostDecoderRelatchArmDecision: Equatable, Sendable {
        public let needsRelatch: Bool
        public let suppressPreRelatchAudio: Bool

        public init(needsRelatch: Bool, suppressPreRelatchAudio: Bool) {
            self.needsRelatch = needsRelatch
            self.suppressPreRelatchAudio = suppressPreRelatchAudio
        }
    }

    /// Evaluates whether a newly created `CATapDescription` + `AMR Tap Aggregate` must arm post-decoder / post-resume relatch
    /// and pre-relatch audio suppression.
    /// - When `isClockAnchoredAndRateLocked == true` (stream-scoped `CATapDescription(__processes:andDeviceUID:withStream: 0)`
    ///   with `kAudioAggregateDeviceClockDeviceKey` & `kAudioSubTapDriftCompensationKey` already locked 1:1 to `AMRHiResBridge`
    ///   at `desiredStartRate`), `coreaudiod` binds directly to the host device's output stream `0` mix buffer with zero clock-domain
    ///   drift, so destructive post-decoder live tap teardown MUST NOT arm.
    /// - Only when `isClockAnchoredAndRateLocked == false` (fallback global mixdown tap or initial rate mismatch) does the fallback
    ///   post-decoder relatch arm across clock switches / transport holds.
    public static func evaluatePostDecoderRelatchArmDecision(
        isPostDecoderRelatch: Bool,
        shouldMute: Bool,
        awaitingDecoder: Bool,
        virtualHostClockSwitchedSinceLastLiveRelatch: Bool,
        isHoldingTransportForClockLock: Bool,
        isClockAnchoredAndRateLocked: Bool = false
    ) -> PostDecoderRelatchArmDecision {
        guard !isClockAnchoredAndRateLocked else {
            return PostDecoderRelatchArmDecision(
                needsRelatch: false,
                suppressPreRelatchAudio: false
            )
        }
        let needsRelatch = !isPostDecoderRelatch
            && shouldMute
            && (awaitingDecoder || virtualHostClockSwitchedSinceLastLiveRelatch || isHoldingTransportForClockLock)
        return PostDecoderRelatchArmDecision(
            needsRelatch: needsRelatch,
            suppressPreRelatchAudio: needsRelatch
        )
    }

    internal var hasVirtualHostClockSwitchedSinceLastLiveRelatch: Bool {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let v = _virtualHostClockSwitchedSinceLastLiveRelatch
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return v
    }

    public func noteVirtualHostClockSwitched(toSampleRateHz targetRateHz: Int) {
        guard targetRateHz >= 44_100 else { return }
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        _virtualHostClockSwitchedSinceLastLiveRelatch = true
        _lastVirtualHostClockSwitchUptimeNs = nowNs
        os_unfair_lock_unlock(&mutingGuardSpinLock)
    }

    public func clearVirtualHostClockSwitchedFlag() {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        _virtualHostClockSwitchedSinceLastLiveRelatch = false
        os_unfair_lock_unlock(&mutingGuardSpinLock)
    }

    /// Called immediately after `AudioEngineController.releaseMusicTransportHoldAfterClockLockIfNeeded` resumes `Music.app`
    /// (`app.playpause()`). Guarantees post-resume `CATapDescription` relatch onto the live `Music.app` `AUHAL` even when
    /// `ACCPEDecoderWrapper` had already logged during the preceding USB DAC clock relock window.
    public func notifyMusicTransportResumedAfterClockLock(allowInTesting: Bool = false) {
        guard allowInTesting || !isTestingEnv else { return }
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        _lastTransportResumeUptimeNs = nowNs
        let awaitingRelatch = isAwaitingPostDecoderTapRelatchFlag
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        guard awaitingRelatch else { return }

        queue.async { [weak self] in
            guard let self = self else { return }
            self.postDecoderFallbackPollCount = 0
            if allowInTesting {
                self.handlePostDecoderTapRelatchSignalOnQueue(allowInTesting: true)
            } else {
                self.postDecoderFallbackPollWorkItem?.cancel()
                let pollItem = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.postDecoderFallbackPollWorkItem = nil
                    self.handlePostDecoderTapRelatchSignalOnQueue(allowInTesting: false)
                }
                self.postDecoderFallbackPollWorkItem = pollItem
                self.queue.asyncAfter(deadline: .now() + 0.045, execute: pollItem)
            }
        }
    }

    internal func armPostDecoderTapRelatchForTesting(
        awaitingLiveDecoder: Bool,
        suppressPreRelatchAudio: Bool? = nil,
        suppressDurationSec: TimeInterval = 1.8
    ) {
        let shouldSuppress = suppressPreRelatchAudio ?? awaitingLiveDecoder
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let deadlineNs = (shouldSuppress && suppressDurationSec > 0)
            ? (nowNs &+ UInt64(max(0.05, suppressDurationSec) * 1_000_000_000.0))
            : 0
        os_unfair_lock_lock(&mutingGuardSpinLock)
        isAwaitingPostDecoderTapRelatchFlag = true
        relatchAwaitingLiveDecoderLogFlag = awaitingLiveDecoder
        suppressPreDecoderAudioUntilRelatchFlag = shouldSuppress
        suppressPreDecoderDeadlineNs = deadlineNs
        hasObservedNonZeroPreRelatchInputFlag = false
        os_unfair_lock_unlock(&mutingGuardSpinLock)
    }

    internal var isAwaitingPostDecoderTapRelatchForTesting: Bool {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let v = isAwaitingPostDecoderTapRelatchFlag
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return v
    }

    internal var isSuppressingPreDecoderAudioForTesting: Bool {
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        if suppressPreDecoderDeadlineNs != 0 && nowNs >= suppressPreDecoderDeadlineNs {
            suppressPreDecoderAudioUntilRelatchFlag = false
            suppressPreDecoderDeadlineNs = 0
        }
        let v = suppressPreDecoderAudioUntilRelatchFlag
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        return v
    }

    /// Called when `BitPerfectLogMonitor` confirms `Music.app`'s live `GenericDecoder` (`ACCPEDecoderWrapper`)
    /// or `FigPlaybackReport` / `subaq_performStartupSync` for the active track.
    /// If `CATapDescription` + `AMR Tap Aggregate` was created earlier (during `PreInspectedTrackFormat` before `Music.app`
    /// built its new `AUHAL` at the switched `AMRHiResBridge` clock), re-latches the Process Tap cleanly onto the live `AUHAL`
    /// and flushes `AudioEngineController`, eliminating `HALS_Tap` sub-tap shared-memory ring desync noise (`HQ NOS PCM` / `UPnP NOS`).
    public func notifyLiveTrackDecoderConfirmed(
        sampleRateHz confirmedRateHz: Int,
        allowInTesting: Bool = false
    ) {
        guard confirmedRateHz >= 44_100 else { return }
        guard allowInTesting || !isTestingEnv else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            self.relatchAwaitingLiveDecoderLogFlag = false
            let awaitingRelatch = self.isAwaitingPostDecoderTapRelatchFlag
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)

            let resolvedRequestedHz: Int = {
                if let held = BitPerfectLogMonitor.shared.activeHeldMidTrackHostSampleRateHz,
                   BitPerfectLogMonitor.canHoldHigherSameFamilyHostClockAcrossMidTrackFallback(
                       activeHostRateHz: held,
                       fallbackRateHz: confirmedRateHz
                   ) {
                    return held
                }
                return confirmedRateHz
            }()
            let effectiveTarget = self.resolveEffectiveTapSampleRate(forRequestedRate: resolvedRequestedHz)
            var formatMismatch = false
            if allowInTesting && abs(Double(self.sampleRate) - Double(effectiveTarget)) >= 1.0 {
                formatMismatch = true
            } else if !self.isTestingEnv && self.isRealTapActive && self.isTapMuted {
                let aggRate = self.readAggregateNominalRate()
                let tapRate = self.readUnderlyingTapSampleRate()
                formatMismatch = abs(Double(self.sampleRate) - Double(effectiveTarget)) >= 1.0
                    || (aggRate > 0 && abs(aggRate - Double(effectiveTarget)) >= 1.0)
                    || (tapRate > 0 && abs(tapRate - Double(effectiveTarget)) >= 1.0)
            }

            guard awaitingRelatch || formatMismatch else { return }
            self.postDecoderRelatchWorkItem?.cancel()
            let settleSec: TimeInterval = allowInTesting ? 0.0 : 0.040
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.postDecoderRelatchWorkItem = nil
                self.performPostDecoderTapRelatchOnQueue(
                    confirmedRateHz: resolvedRequestedHz,
                    allowInTesting: allowInTesting
                )
            }
            self.postDecoderRelatchWorkItem = item
            if settleSec <= 0.0 {
                item.perform()
            } else {
                self.queue.asyncAfter(deadline: .now() + settleSec, execute: item)
            }
        }
    }

    internal func handlePostDecoderTapRelatchSignalOnQueue(allowInTesting: Bool = false) {
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        if suppressPreDecoderDeadlineNs != 0 && nowNs >= suppressPreDecoderDeadlineNs {
            suppressPreDecoderAudioUntilRelatchFlag = false
            suppressPreDecoderDeadlineNs = 0
        }
        let awaitingRelatch = isAwaitingPostDecoderTapRelatchFlag
        let awaitingDecoderLog = relatchAwaitingLiveDecoderLogFlag
        let stillSuppressingPreDecoder = suppressPreDecoderAudioUntilRelatchFlag
        let observedNonZero = hasObservedNonZeroPreRelatchInputFlag
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        guard awaitingRelatch else { return }
        guard postDecoderRelatchWorkItem == nil else { return }

        let effectiveAllowTesting = allowInTesting || isTestingEnv
        // If `Tap` was created BEFORE `GenericDecoder` (`relatchAwaitingLiveDecoderLogFlag == true`), do NOT burn
        // the relatch early on pre-decoder audio while `BitPerfectLogMonitor` is still waiting for `ACCPEDecoderWrapper`
        // (unless the 1.8s pre-decoder suppression deadline has expired!).
        let stillAwaitingLiveDecoderLog = awaitingDecoderLog
            && stillSuppressingPreDecoder
            && (effectiveAllowTesting || BitPerfectLogMonitor.shared.isAwaitingLiveDecoderStartup)
        // NOTE: Do NOT check `PlaybackStateStore.isTransitioningTrack` here because `isTransitioningTrack` remains `true`
        // for `2.5 seconds` after any manual skip (`Date().timeIntervalSince(lastSkipTime) < 2.5`), which would stall relatch!
        let transportHeldOrStaging: Bool = {
            if !effectiveAllowTesting && (
                AudioEngineController.shared.isHoldingTransportForHardwareClockLock
                || AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration
            ) {
                return true
            }
            return PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused
                    || PlaybackStateStore.shared.isStagingCloudTrack
                    || PlaybackStateStore.shared.isActivelyStagingInBuffer
            }
        }()

        let needsOneShotLogGrace = !effectiveAllowTesting
            && BitPerfectLogMonitor.shared.isAwaitingLiveDecoderStartup
            && !postDecoderFallbackGraceUsed
        let musicRunningNow = effectiveAllowTesting || observedNonZero || Self.isMusicAppRunningAudioOutput()

        if stillAwaitingLiveDecoderLog || transportHeldOrStaging || needsOneShotLogGrace || !musicRunningNow {
            if needsOneShotLogGrace && !stillAwaitingLiveDecoderLog && !transportHeldOrStaging && musicRunningNow {
                postDecoderFallbackGraceUsed = true
            }
            // If waiting specifically for `notifyLiveTrackDecoderConfirmed` in unit testing, or if Music.app is genuinely
            // paused/idle after ~1.1s of fast polling, stop timer polling while keeping `isAwaitingPostDecoderTapRelatchFlag` armed.
            let isUserPausedNow = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused }
            if (effectiveAllowTesting && stillAwaitingLiveDecoderLog)
                || isUserPausedNow
                || (!transportHeldOrStaging && !musicRunningNow && postDecoderFallbackPollCount >= 24) {
                postDecoderFallbackPollCount = 0
                return
            }
            guard postDecoderFallbackPollWorkItem == nil else { return }
            postDecoderFallbackPollCount += 1
            let pollDelaySec: TimeInterval = (stillAwaitingLiveDecoderLog || needsOneShotLogGrace) ? 0.10 : 0.045
            let pollItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.postDecoderFallbackPollWorkItem = nil
                self.handlePostDecoderTapRelatchSignalOnQueue(allowInTesting: allowInTesting)
            }
            postDecoderFallbackPollWorkItem = pollItem
            queue.asyncAfter(deadline: .now() + pollDelaySec, execute: pollItem)
            return
        }

        postDecoderFallbackPollWorkItem?.cancel()
        postDecoderFallbackPollWorkItem = nil
        postDecoderFallbackPollCount = 0
        postDecoderFallbackGraceUsed = false
        performPostDecoderTapRelatchOnQueue(
            confirmedRateHz: self.sampleRate,
            allowInTesting: effectiveAllowTesting
        )
    }

    internal func performPostDecoderTapRelatchOnQueue(
        confirmedRateHz: Int,
        allowInTesting: Bool = false,
        retryAttempt: Int = 0
    ) {
        postDecoderRelatchWorkItem?.cancel()
        postDecoderRelatchWorkItem = nil
        postDecoderFallbackPollWorkItem?.cancel()
        postDecoderFallbackPollWorkItem = nil
        postDecoderFallbackPollCount = 0
        postDecoderFallbackGraceUsed = false

        if isTestingEnv && allowInTesting {
            let effectiveRate = resolveEffectiveTapSampleRate(forRequestedRate: confirmedRateHz)
            os_unfair_lock_lock(&mutingGuardSpinLock)
            let wasArmed = isAwaitingPostDecoderTapRelatchFlag
            isAwaitingPostDecoderTapRelatchFlag = false
            relatchAwaitingLiveDecoderLogFlag = false
            suppressPreDecoderAudioUntilRelatchFlag = false
            suppressPreDecoderDeadlineNs = 0
            hasObservedNonZeroPreRelatchInputFlag = false
            _virtualHostClockSwitchedSinceLastLiveRelatch = false
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            if wasArmed || self.sampleRate != effectiveRate {
                os_unfair_lock_lock(&mutingGuardSpinLock)
                lastTapCaptureStartWallDate = Date()
                os_unfair_lock_unlock(&mutingGuardSpinLock)
                self.sampleRate = effectiveRate
                AudioEngineController.shared.requestDiscontinuityFlush()
                onPostDecoderRelatchExecutedForTesting?(effectiveRate)
            }
            return
        }

        guard !isTestingEnv else { return }
        guard isRealTapActive, isTapMuted else {
            os_unfair_lock_lock(&mutingGuardSpinLock)
            isAwaitingPostDecoderTapRelatchFlag = false
            relatchAwaitingLiveDecoderLogFlag = false
            suppressPreDecoderAudioUntilRelatchFlag = false
            suppressPreDecoderDeadlineNs = 0
            hasObservedNonZeroPreRelatchInputFlag = false
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            return
        }

        let (isUserPausedNow, isStagingNow) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isActivelyStagingInBuffer
            )
        }
        if isUserPausedNow {
            // Keep `isAwaitingPostDecoderTapRelatchFlag` armed until the user actually resumes playback.
            return
        }

        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let observedNonZero = hasObservedNonZeroPreRelatchInputFlag
        let clockSwitchNs = _lastVirtualHostClockSwitchUptimeNs
        let transportResumeNs = _lastTransportResumeUptimeNs
        os_unfair_lock_unlock(&mutingGuardSpinLock)

        let minAfterClockSwitchNs: UInt64 = 110_000_000
        let minAfterResumeNs: UInt64 = 45_000_000
        var remainingSettleNs: UInt64 = 0
        if clockSwitchNs != 0 && nowNs < clockSwitchNs &+ minAfterClockSwitchNs {
            remainingSettleNs = max(remainingSettleNs, (clockSwitchNs &+ minAfterClockSwitchNs) - nowNs)
        }
        if transportResumeNs != 0 && nowNs < transportResumeNs &+ minAfterResumeNs {
            remainingSettleNs = max(remainingSettleNs, (transportResumeNs &+ minAfterResumeNs) - nowNs)
        }

        let hwOrTransportBusy = AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration
            || AudioEngineController.shared.isHoldingTransportForHardwareClockLock
            || isStagingNow
        let musicActivelyRendering = observedNonZero || Self.isMusicAppRunningAudioOutput()

        if hwOrTransportBusy || !musicActivelyRendering || remainingSettleNs > 0 {
            if !hwOrTransportBusy && !musicActivelyRendering && retryAttempt >= 24 {
                // Music.app has not started `AUHAL` output yet (e.g. paused/stopped or slow CDN fetch):
                // stop polling and keep `isAwaitingPostDecoderTapRelatchFlag` armed so the first IOProc block / decoder confirm fires it.
                return
            }
            let delaySec = max(0.045, Double(remainingSettleNs) * 1.0e-9)
            let retryItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.postDecoderRelatchWorkItem = nil
                self.performPostDecoderTapRelatchOnQueue(
                    confirmedRateHz: confirmedRateHz,
                    allowInTesting: false,
                    retryAttempt: retryAttempt + 1
                )
            }
            postDecoderRelatchWorkItem = retryItem
            queue.asyncAfter(deadline: .now() + delaySec, execute: retryItem)
            return
        }

        let effectiveTarget = resolveEffectiveTapSampleRate(forRequestedRate: confirmedRateHz)
        NSLog(
            "[AudioProcessTapService] 🔄 Re-latching Process Tap onto live Music.app AUHAL decoder at %d Hz",
            effectiveTarget
        )
        AudioEngineController.shared.requestTrackSwitchFadeOutMute(maxHoldMs: 90)
        stopCaptureInternal()
        self.sampleRate = effectiveTarget
        startCaptureInternal(notifyEngineOnRateChange: false, isPostDecoderRelatch: true)
        AudioEngineController.shared.requestDiscontinuityFlush()
        os_unfair_lock_lock(&streamScratchSpinLock)
        _ = streamFloatRingBuffer.discardAvailableForConsumer()
        chunkAccumulator.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(&streamScratchSpinLock)
    }

    /// Clears pending mid-track cross-rate prebuffer micro-relatch timers, same-track queue rebuild timers,
    /// and per-track deduplication state whenever the active track resets or `clearPendingNextTrackFormat` runs.
    public func resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: Bool = false) {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        midTrackRelatchMuteDeadlineNs = 0
        lastMidTrackRelatchSignature = nil
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        let block = { [weak self] in
            guard let self = self else { return }
            self.midTrackPrebufferRelatchWorkItem?.cancel()
            self.midTrackPrebufferRelatchWorkItem = nil
            self.sameTrackQueueRebuildWorkItem?.cancel()
            self.sameTrackQueueRebuildWorkItem = nil
            self.lastLatchedAudioQueueRPSerial = nil
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            self.midTrackRelatchMuteDeadlineNs = 0
            self.lastMidTrackRelatchSignature = nil
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
        }
        if synchronizeOnQueueForTesting {
            runSyncOnQueue(block)
        } else {
            queue.async(execute: block)
        }
    }

    private static func evaluateMidTrackRelatchEligibility() -> (isBlocked: Bool, isImminentTrackEnd: Bool) {
        PlaybackStateStore.shared.withLock {
            let blocked = PlaybackStateStore.shared.isUserPaused
                || PlaybackStateStore.shared.isStagingCloudTrack
                || PlaybackStateStore.shared.isActivelyStagingInBuffer
            var imminentEnd = false
            if let cached = PlaybackStateStore.shared.lastPlayerStatusCache,
               cached.status.duration > 5.0 {
                let age = max(0.0, Date().timeIntervalSince(cached.timestamp))
                let interpPos = max(PlaybackStateStore.shared.lastKnownPosition, cached.status.position + age)
                if (cached.status.duration - interpPos) <= 4.5 {
                    imminentEnd = true
                }
            }
            return (blocked, imminentEnd)
        }
    }

    private func clearMidTrackRelatchHoldIfArmed() {
        var wasMuted = false
        os_unfair_lock_lock(&mutingGuardSpinLock)
        if midTrackRelatchMuteDeadlineNs != 0 {
            midTrackRelatchMuteDeadlineNs = 0
            wasMuted = true
        }
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        if wasMuted {
            AudioEngineController.shared.requestHitlessTapMicroRelatchSplice()
        }
    }

    /// Triggered when `BitPerfectLogMonitor` isolates a cross-rate next-track gapless prebuffer (`[Strict Format Lock]`)
    /// mid-playback while `Music.app` continues playing the current locked track (e.g. `Prove` `48.0 kHz` prebuffering
    /// `Mad World` `88.2 kHz` at `1:43` and `3:32`).
    /// Because `AMR Tap Aggregate` is stream-scoped (`withStream: 0`) and clock-anchored (`kAudioAggregateDeviceClockDeviceKey`)
    /// to `AMRHiResBridge`, mid-track gapless prebuffering MUST NEVER mute input, dip `UPOLS` gain, or tear down `Process Tap`
    /// (preserving `v3.0.1` 100% continuous waveform integrity); it only performs a passive post-settle drift check on `queue`.
    public func notifyMidTrackCrossRatePrebufferAttached(
        trackKey: String?,
        activeTrackRateHz: Int,
        prebufferedRateHz: Int,
        settleDelaySeconds: TimeInterval = 0.06,
        allowInTesting: Bool = false
    ) {
        guard activeTrackRateHz >= 44_100,
              prebufferedRateHz >= 44_100,
              abs(activeTrackRateHz - prebufferedRateHz) >= 100 else {
            return
        }
        guard allowInTesting || !isTestingEnv else { return }
        let (isBlocked, isImminentEnd) = Self.evaluateMidTrackRelatchEligibility()
        guard !isBlocked, !isImminentEnd else { return }
        if !allowInTesting && (
            AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration
            || AudioEngineController.shared.isHoldingTransportForHardwareClockLock
        ) {
            return
        }

        let normalizedKey = (trackKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let signature = "\(normalizedKey)|\(activeTrackRateHz)->\(prebufferedRateHz)"

        os_unfair_lock_lock(&mutingGuardSpinLock)
        let alreadyDone = (lastMidTrackRelatchSignature == signature)
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        guard !alreadyDone else { return }

        queue.async { [weak self] in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            let sigDone = (self.lastMidTrackRelatchSignature == signature)
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
            guard !sigDone else { return }
            self.midTrackPrebufferRelatchWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.midTrackPrebufferRelatchWorkItem = nil
                self.verifyPassiveMidTrackPrebufferHealthOnQueue(
                    expectedTrackKey: normalizedKey,
                    activeTrackRateHz: activeTrackRateHz,
                    prebufferedRateHz: prebufferedRateHz,
                    signature: signature,
                    allowInTesting: allowInTesting
                )
            }
            self.midTrackPrebufferRelatchWorkItem = item
            if settleDelaySeconds <= 0.0 {
                item.perform()
            } else {
                self.queue.asyncAfter(deadline: .now() + settleDelaySeconds, execute: item)
            }
        }
    }

    internal func verifyPassiveMidTrackPrebufferHealthOnQueue(
        expectedTrackKey: String,
        activeTrackRateHz: Int,
        prebufferedRateHz: Int,
        signature: String,
        allowInTesting: Bool
    ) {
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let alreadyDone = (lastMidTrackRelatchSignature == signature)
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        guard !alreadyDone else { return }

        guard let lockedRate = BitPerfectLogMonitor.shared.currentDetectedSampleRate,
              abs(lockedRate - Double(activeTrackRateHz)) < 100.0 else {
            return
        }
        if !expectedTrackKey.isEmpty,
           let curKey = BitPerfectLogMonitor.shared.currentLockedTrackKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !curKey.isEmpty,
           curKey != expectedTrackKey {
            return
        }

        let (isPausedOrStaging, isImminentTrackEnd) = Self.evaluateMidTrackRelatchEligibility()
        guard !isPausedOrStaging, !isImminentTrackEnd else { return }

        if !allowInTesting && (
            AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration
            || AudioEngineController.shared.isHoldingTransportForHardwareClockLock
        ) {
            return
        }

        os_unfair_lock_lock(&mutingGuardSpinLock)
        lastMidTrackRelatchSignature = signature
        midTrackRelatchMuteDeadlineNs = 0
        os_unfair_lock_unlock(&mutingGuardSpinLock)

        if isTestingEnv && allowInTesting {
            onMidTrackPrebufferPassiveVerifiedForTesting?(activeTrackRateHz, prebufferedRateHz)
            return
        }

        guard !isTestingEnv, isRealTapActive, aggregateDeviceID != 0 else { return }
        // Passive verification only: NEVER tear down a healthy clock-anchored tap mid-song;
        // `handleActiveTapFormatDriftOnQueue` is a pure no-op unless actual sample-rate or stream-format drift occurred.
        handleActiveTapFormatDriftOnQueue()
    }

    /// Triggered when `Music.app` tears down its initial startup `FigAudioQueue` (`RP/LA.158`) and builds a replacement
    /// same-rate `FigAudioQueue` (`RP/LA.159`).
    /// - When `_isClockAnchoredActiveTap == true` (stream-scoped + clock-anchored to `AMRHiResBridge` stream `0`),
    ///   rebuilding `FigAudioQueue` instances into stream `0` never alters the host stream's clock domain or tap attachment,
    ///   so zero audio suppression and zero live tap teardown are needed.
    /// - Fallback suppression + relatch runs only when `_isClockAnchoredActiveTap == false`.
    public func notifySameTrackStartupQueueRebuilding(
        sampleRateHz: Int,
        rpSerial: Int?,
        queueBuiltAt: Date,
        fallbackDelaySeconds: TimeInterval = 0.12,
        allowInTesting: Bool = false
    ) {
        guard sampleRateHz >= 44_100 else { return }
        guard allowInTesting || !isTestingEnv else { return }

        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        if _isClockAnchoredActiveTap {
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            return
        }
        let tapEligible = allowInTesting || (_isRealTapActiveFlag && _isTapMuted)
        let shouldSuppress = tapEligible
            && !isAwaitingPostDecoderTapRelatchFlag
            && queueBuiltAt > lastTapCaptureStartWallDate
        if shouldSuppress {
            suppressPreDecoderAudioUntilRelatchFlag = true
            let ceiling = nowNs &+ UInt64(max(0.22, fallbackDelaySeconds + 0.14) * 1_000_000_000)
            if ceiling > suppressPreDecoderDeadlineNs {
                suppressPreDecoderDeadlineNs = ceiling
            }
        }
        os_unfair_lock_unlock(&mutingGuardSpinLock)
        guard shouldSuppress else { return }

        queue.async { [weak self] in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            let awaitingInitial = self.isAwaitingPostDecoderTapRelatchFlag
            let tapStart = self.lastTapCaptureStartWallDate
            let clockAnchored = self._isClockAnchoredActiveTap
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
            guard !clockAnchored, !awaitingInitial, queueBuiltAt > tapStart else { return }
            if let rp = rpSerial, let latched = self.lastLatchedAudioQueueRPSerial, rp <= latched {
                return
            }

            self.sameTrackQueueRebuildWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.sameTrackQueueRebuildWorkItem = nil
                self.performSameTrackQueueRebuildRelatchOnQueue(
                    sampleRateHz: sampleRateHz,
                    rpSerial: rpSerial,
                    queueBuiltAt: queueBuiltAt,
                    allowInTesting: allowInTesting
                )
            }
            self.sameTrackQueueRebuildWorkItem = item
            if fallbackDelaySeconds <= 0.0 {
                item.perform()
            } else {
                self.queue.asyncAfter(deadline: .now() + fallbackDelaySeconds, execute: item)
            }
        }
    }

    /// Triggered when `subaq_performStartupSync` (`mFlags 0x7, mHostTime > 0`, ~17 ms AFTER `AQMEIO_HAL AudioDeviceStart`)
    /// confirms active audible `FigAudioQueue` render startup at the locked sample rate.
    public func notifySameTrackAudioQueueStartupSynced(
        sampleRateHz: Int,
        rpSerial: Int?,
        queueBuiltAt: Date?,
        allowInTesting: Bool = false
    ) {
        guard sampleRateHz >= 44_100 else { return }
        guard allowInTesting || !isTestingEnv else { return }

        queue.async { [weak self] in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            let awaitingInitial = self.isAwaitingPostDecoderTapRelatchFlag
            let tapStart = self.lastTapCaptureStartWallDate
            let clockAnchored = self._isClockAnchoredActiveTap
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)

            if awaitingInitial {
                if let rp = rpSerial {
                    self.lastLatchedAudioQueueRPSerial = max(self.lastLatchedAudioQueueRPSerial ?? rp, rp)
                }
                self.postDecoderRelatchWorkItem?.cancel()
                let settleSec: TimeInterval = allowInTesting ? 0.0 : 0.020
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.postDecoderRelatchWorkItem = nil
                    let targetHz = BitPerfectLogMonitor.shared.activeHeldMidTrackHostSampleRateHz.flatMap { held in
                        BitPerfectLogMonitor.canHoldHigherSameFamilyHostClockAcrossMidTrackFallback(
                            activeHostRateHz: held,
                            fallbackRateHz: sampleRateHz
                        ) ? held : nil
                    } ?? sampleRateHz
                    self.performPostDecoderTapRelatchOnQueue(
                        confirmedRateHz: targetHz,
                        allowInTesting: allowInTesting
                    )
                }
                self.postDecoderRelatchWorkItem = item
                if settleSec <= 0.0 {
                    item.perform()
                } else {
                    self.queue.asyncAfter(deadline: .now() + settleSec, execute: item)
                }
                return
            }

            if clockAnchored {
                if let rp = rpSerial {
                    self.lastLatchedAudioQueueRPSerial = max(self.lastLatchedAudioQueueRPSerial ?? rp, rp)
                }
                if !self.isTestingEnv {
                    self.handleActiveTapFormatDriftOnQueue()
                }
                return
            }

            guard let builtAt = queueBuiltAt, builtAt > tapStart else { return }
            if let rp = rpSerial, let latched = self.lastLatchedAudioQueueRPSerial, rp <= latched {
                return
            }
            self.sameTrackQueueRebuildWorkItem?.cancel()
            self.sameTrackQueueRebuildWorkItem = nil
            self.performSameTrackQueueRebuildRelatchOnQueue(
                sampleRateHz: sampleRateHz,
                rpSerial: rpSerial,
                queueBuiltAt: builtAt,
                allowInTesting: allowInTesting
            )
        }
    }

    internal func performSameTrackQueueRebuildRelatchOnQueue(
        sampleRateHz: Int,
        rpSerial: Int?,
        queueBuiltAt: Date,
        allowInTesting: Bool
    ) {
        let clearEarlySuppression = { [weak self] in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            if !self.isAwaitingPostDecoderTapRelatchFlag {
                self.suppressPreDecoderAudioUntilRelatchFlag = false
                self.suppressPreDecoderDeadlineNs = 0
            }
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
        }

        os_unfair_lock_lock(&mutingGuardSpinLock)
        let awaitingInitial = isAwaitingPostDecoderTapRelatchFlag
        let tapStart = lastTapCaptureStartWallDate
        let hasStreamSubs = hasActiveSubscribersFlag
        let clockAnchored = _isClockAnchoredActiveTap
        os_unfair_lock_unlock(&mutingGuardSpinLock)

        guard !clockAnchored, !awaitingInitial, queueBuiltAt > tapStart else {
            clearEarlySuppression()
            return
        }
        if let rp = rpSerial, let latched = lastLatchedAudioQueueRPSerial, rp <= latched {
            clearEarlySuppression()
            return
        }
        if let lockedRate = BitPerfectLogMonitor.shared.currentDetectedSampleRate,
           abs(lockedRate - Double(sampleRateHz)) > 100.0 {
            clearEarlySuppression()
            return
        }
        let isPausedOrStaging = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused
                || PlaybackStateStore.shared.isStagingCloudTrack
                || PlaybackStateStore.shared.isActivelyStagingInBuffer
        }
        if isPausedOrStaging {
            clearEarlySuppression()
            return
        }
        if !allowInTesting && (
            AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration
            || AudioEngineController.shared.isHoldingTransportForHardwareClockLock
        ) {
            clearEarlySuppression()
            return
        }

        let effectiveTarget = resolveEffectiveTapSampleRate(forRequestedRate: sampleRateHz)
        if isTestingEnv && allowInTesting {
            if let rp = rpSerial {
                lastLatchedAudioQueueRPSerial = max(lastLatchedAudioQueueRPSerial ?? rp, rp)
            }
            os_unfair_lock_lock(&mutingGuardSpinLock)
            lastTapCaptureStartWallDate = Date()
            suppressPreDecoderAudioUntilRelatchFlag = false
            suppressPreDecoderDeadlineNs = 0
            os_unfair_lock_unlock(&mutingGuardSpinLock)
            self.sampleRate = effectiveTarget
            AudioEngineController.shared.requestDiscontinuityFlush()
            onSameTrackQueueRebuildRelatchForTesting?(effectiveTarget, rpSerial)
            return
        }

        guard !isTestingEnv, isRealTapActive, isTapMuted else {
            clearEarlySuppression()
            return
        }

        if let rp = rpSerial {
            lastLatchedAudioQueueRPSerial = max(lastLatchedAudioQueueRPSerial ?? rp, rp)
        }
        let savedLatchedRP = lastLatchedAudioQueueRPSerial
        let isStartupWindow = Date().timeIntervalSince(BitPerfectLogMonitor.shared.lastResetTimestamp) < 6.0
        NSLog(
            "[AudioProcessTapService] 🔄 Same-track FigAudioQueue rebuild detected (RP=%d, %d Hz, startup=%d) — re-latching Process Tap onto new AQMEIO_HAL session",
            rpSerial ?? -1,
            effectiveTarget,
            isStartupWindow ? 1 : 0
        )
        if isStartupWindow {
            AudioEngineController.shared.requestTrackSwitchFadeOutMute(maxHoldMs: 85)
        } else {
            AudioEngineController.shared.beginMidTrackTapMicroRelatchHold(maxHoldMs: 150)
        }
        if hasStreamSubs {
            drainStreamPCMRingBufferOnQueue()
        }
        stopCaptureInternal()
        lastLatchedAudioQueueRPSerial = savedLatchedRP
        self.sampleRate = effectiveTarget
        startCaptureInternal(notifyEngineOnRateChange: false, isPostDecoderRelatch: true)
        if isStartupWindow {
            AudioEngineController.shared.requestDiscontinuityFlush()
            os_unfair_lock_lock(&streamScratchSpinLock)
            _ = streamFloatRingBuffer.discardAvailableForConsumer()
            chunkAccumulator.removeAll(keepingCapacity: true)
            os_unfair_lock_unlock(&streamScratchSpinLock)
        } else {
            AudioEngineController.shared.requestHitlessTapMicroRelatchSplice()
        }
    }

    internal func handleActiveTapFormatDriftOnQueue() {
        guard !isTestingEnv, isRealTapActive, aggregateDeviceID != 0 else { return }
        guard !AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration else { return }
        let targetRate = self.sampleRate
        let resolvedASBD = ensureAggregateInputStreamFloat32Format(aggregateDeviceID, sampleRate: Double(targetRate))
        let tapHz = readUnderlyingTapSampleRate()
        let aggHz = readAggregateNominalRate()
        let stillNonFloat = resolvedASBD.map { !Self.isCanonicalNativeFloat32Stream($0) } ?? false
        let rateDrifted = (tapHz > 0 && abs(tapHz - Double(targetRate)) >= 1.0)
            || (aggHz > 0 && abs(aggHz - Double(targetRate)) >= 1.0)
            || (resolvedASBD.map { $0.mSampleRate > 0 && abs($0.mSampleRate - Double(targetRate)) >= 1.0 } ?? false)
        guard stillNonFloat || rateDrifted else { return }

        NSLog(
            "[AudioProcessTapService] 🔄 Detected live stream/tap format drift (agg=%d Hz, tap=%d Hz, nonFloat=%d -> target=%d Hz) — recreating Process Tap",
            Int(aggHz.rounded()),
            Int(tapHz.rounded()),
            stillNonFloat ? 1 : 0,
            targetRate
        )
        stopCaptureInternal()
        self.sampleRate = targetRate
        startCaptureInternal(notifyEngineOnRateChange: false, isPostDecoderRelatch: true)
        AudioEngineController.shared.requestDiscontinuityFlush()
    }

    /// Forces full teardown of any stale Process Tap / Aggregate handles invalidated by a `coreaudiod` daemon restart,
    /// optionally reconciling capture immediately afterwards.
    public func forceInvalidateAndReconcileAfterDaemonRestart(reconcileImmediately: Bool = true) {
        runSyncOnQueue {
            if self.isCapturing || self.isRealTapActive {
                NSLog("[AudioProcessTapService] 🔄 Invalidating stale Process Tap / Aggregate handles after coreaudiod restart")
                self.stopCaptureInternal()
            }
        }
        if reconcileImmediately {
            reconcileCaptureAfterRouteChange()
        }
    }

    /// Reconciles Process Tap state on `queue` after a route transition (e.g. DLNA disconnect or DSP teardown):
    /// - Stops capture if no active consumers remain (`subscribers`, `isPassiveAnalysisActive`, `DLNADiscoveryManager`, `AudioEngineController`, `RoomAcousticService`).
    /// - Otherwise ensures capture is running and recreates the tap if `muteBehavior` changed (e.g. `.muted` -> `.unmuted`).
    public func reconcileCaptureAfterRouteChange(afterDelaySeconds: TimeInterval = 0) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            if !self.isTestingEnv && AudioEngineController.shared.hasPendingOrInFlightHardwareReconfiguration {
                self.scheduleDeferredTapRecoveryOnQueue(delay: 0.22)
                return
            }
            let hasActiveNonPassiveConsumer = !self.subscribers.isEmpty
                || self.isWLEDTapConsumerActive
                || DLNADiscoveryManager.shared.hasActiveRenderer
                || AudioEngineController.shared.isActivePipelineHook
                || RoomAcousticService.shared.isLocalPassthroughEQActive
            let needsTap = hasActiveNonPassiveConsumer || self.isPassiveAnalysisActive
            if !needsTap {
                if self.isCapturing || self.isRealTapActive {
                    self.stopCaptureInternal()
                }
                return
            }
            if !hasActiveNonPassiveConsumer && self.isPassiveTapIdleSuspended && !SpectralIntegrityAnalyzer.shared.isPlaying {
                if self.isCapturing || self.isRealTapActive {
                    self.stopCaptureInternal()
                }
                return
            }
            self.isPassiveTapIdleSuspended = false
            self.passivePausedSinceMono = nil
            let shouldMute = DLNADiscoveryManager.shared.hasActiveRenderer
                || AudioEngineController.shared.isActivePipelineHook
                || RoomAcousticService.shared.isLocalPassthroughEQActive
            if self.isRealTapActive && self.isTapMuted != shouldMute {
                NSLog("[AudioProcessTapService] 🔄 Recreating Process Tap on route change to update muteBehavior (muted: \(shouldMute))")
                self.stopCaptureInternal()
            }
            if !self.isRealTapActive {
                self.startCaptureInternal()
            }
        }
        if afterDelaySeconds > 0 {
            queue.asyncAfter(deadline: .now() + afterDelaySeconds, execute: block)
        } else {
            queue.async(execute: block)
        }
    }

    public func setFormat(
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        notifyEngineOnRateChange: Bool = true,
        originatedFromDSPEngine: Bool = false
    ) {
        queue.async { [weak self] in
            self?.applyFormatOnQueue(
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                notifyEngineOnRateChange: notifyEngineOnRateChange,
                originatedFromDSPEngine: originatedFromDSPEngine
            )
        }
    }

    @discardableResult
    public func setFormatSync(
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        notifyEngineOnRateChange: Bool = true,
        originatedFromDSPEngine: Bool = false
    ) -> (sampleRate: Int, bitDepth: Int) {
        return runSyncOnQueue {
            self.applyFormatOnQueue(
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                notifyEngineOnRateChange: notifyEngineOnRateChange,
                originatedFromDSPEngine: originatedFromDSPEngine
            )
            return (self.sampleRate, self.bitDepth)
        }
    }

    public func currentFormatSync() -> (sampleRate: Int, bitDepth: Int) {
        return runSyncOnQueue {
            (self.sampleRate, self.bitDepth)
        }
    }

    public func setSampleRate(_ rate: Int) {
        setFormat(sampleRate: rate)
    }

    public func setBitDepth(_ depth: Int) {
        setFormat(bitDepth: depth)
    }

    // MARK: - WAV Header Helper

    /// Unbounded RF64/BluOS streaming sentinel (`0xFFFF_FFFF`) for standard `/stream/live.wav` (`16/24-bit` `<= 192 kHz`).
    public static let unboundedWAVDataLength: UInt32 = 0xFFFF_FFFF

    /// Frame-aligned streaming WAV payload size (`4,294,967,232` bytes: exact multiple of `24` bytes = LCM of `16/24/32-bit` stereo frames,
    /// and `<= UInt32.max - 36` so `RIFF` chunk size `dataLength + 36` never overflows or shifts `24-bit` `S24_3LE` byte alignment in `MPD`/`libsndfile`/`FFmpeg` on `705.6/768 kHz` `HQ NOS PCM`).
    public static let frameAlignedStreamingWAVDataLength: UInt32 = 0xFFFF_FFC0

    public func makeWAVHeader(sampleRate: Int? = nil, bitDepth: Int? = nil, dataLength: UInt32 = 0x7FFF_FFB0) -> Data {
        let rawRate = sampleRate ?? self.sampleRate
        let effectiveRate = max(8_000, min(768_000, rawRate))
        let rawBd = bitDepth ?? self.bitDepth
        let bd: UInt16 = (rawBd == 24 || rawBd == 20 || rawBd == 32) ? 24 : 16
        let effectiveBits = Int(bd)
        let effectiveBytesPerFrame = channels * (effectiveBits / 8)
        let isUnboundedSentinel = (dataLength == Self.unboundedWAVDataLength)
        let alignedDataLen: UInt32
        let rawChunkSize: UInt32
        if isUnboundedSentinel {
            alignedDataLen = Self.unboundedWAVDataLength
            rawChunkSize = UInt32.max
        } else {
            let frameAlign = UInt32(max(1, effectiveBytesPerFrame))
            let maxSafeDataLen = ((UInt32.max - 36) / frameAlign) * frameAlign
            let clampedLen = min(dataLength, maxSafeDataLen)
            alignedDataLen = (clampedLen >= 0x7FFF_0000)
                ? ((clampedLen / frameAlign) * frameAlign)
                : clampedLen
            rawChunkSize = alignedDataLen + 36
        }
        var header = Data()
        header.reserveCapacity(44)
        header.append(contentsOf: "RIFF".utf8)
        var chunkSize = rawChunkSize.littleEndian
        header.append(Data(bytes: &chunkSize, count: 4))
        header.append(contentsOf: "WAVEfmt ".utf8)
        var subchunk1Size = UInt32(16).littleEndian
        header.append(Data(bytes: &subchunk1Size, count: 4))
        var audioFormat = UInt16(1).littleEndian // Linear PCM
        header.append(Data(bytes: &audioFormat, count: 2))
        var numChannels = UInt16(channels).littleEndian
        header.append(Data(bytes: &numChannels, count: 2))
        var sRate = UInt32(effectiveRate).littleEndian
        header.append(Data(bytes: &sRate, count: 4))
        var byteRate = UInt32(effectiveRate * effectiveBytesPerFrame).littleEndian
        header.append(Data(bytes: &byteRate, count: 4))
        var blockAlign = UInt16(effectiveBytesPerFrame).littleEndian
        header.append(Data(bytes: &blockAlign, count: 2))
        var bits = bd.littleEndian
        header.append(Data(bytes: &bits, count: 2))
        header.append(contentsOf: "data".utf8)
        var dSize = alignedDataLen.littleEndian
        header.append(Data(bytes: &dSize, count: 4))
        return header
    }
}
