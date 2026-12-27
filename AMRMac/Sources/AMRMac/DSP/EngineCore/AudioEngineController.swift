import Accelerate
import CAtomicPrimitives
import CoreAudio
import Darwin
import Foundation
import os

/// Главный оркестратор гибридного аудиодвижка реального времени (`PCM -> DSD256 DoP / HQ NOS PCM`).
///
/// Обеспечивает:
/// - Полную изоляцию управляющего контура (`Swift 6 actor`) от неблокирующего RT-конвейера (`pthread` + `THREAD_TIME_CONSTRAINT_POLICY`);
/// - Захват аудио из `AudioProcessTapService` (`CATapDescription`), виртуального `Loopback` или локальных файлов (`.wav/.flac/.alac/.dsf`);
/// - Эксклюзивный захват ЦАП/DDC (`Hog Mode` + `Integer Mode` в `HALDeviceManager`) и выдачу бит-точного потока `DoP` / `NOS PCM`.
public actor AudioEngineController {
    public static let shared = AudioEngineController()

    internal static let userDefaultsKey = "amr.dsp.engine_configuration.v2"
    internal static let legacyUserDefaultsKeyV1 = "amr.dsp.engine_configuration.v1"
    internal static let isTestingEnvironment: Bool = {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()

    /// Входной lock-free кольцевой буфер для приёма `Float32` стереокадров из `AudioProcessTapService` (`524 288` кадров = `5.46 с @ 96 кГц`, `2.73 с @ 192 кГц`).
    public nonisolated let captureRingBuffer = SPSCStereoFloatRingBuffer(capacityFrames: 524_288)

    /// Выходной lock-free кольцевой буфер упакованных 32-битных слов (`DoP` или `NOS PCM`) для `RealtimeIOProc` (`1 048 576` слов = 524 288 стереокадров).
    public nonisolated let outputRingBuffer = SPSCAtomicRingBuffer(capacityWords: 1_048_576)

    // Атомарный снимок состояния для неблокирующего чтения из AudioProcessTapService и PlayerStatusEngine
    internal nonisolated let stateLock = OSAllocatedUnfairLock<Void>()
    internal nonisolated(unsafe) var _cachedConfig: EngineConfiguration
    internal nonisolated(unsafe) var _stagedConfig: EngineConfiguration? = nil
    internal nonisolated(unsafe) var _stagedConfigGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _appliedStagedConfigGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _isDrainingStagedConfiguration: Bool = false
    internal nonisolated(unsafe) var _cachedTelemetry: EngineTelemetry = EngineTelemetry()
    internal nonisolated(unsafe) var _isPipelineActive: Bool = false
    internal nonisolated(unsafe) var _sourceSampleRateHz: Int = 44_100
    internal nonisolated(unsafe) var _sourceRateRequestGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _appliedSourceRateGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _hasPendingRateReconfigTask: Bool = false
    internal nonisolated(unsafe) var _isReconfiguringHardwareFlag: Bool = false
    internal nonisolated(unsafe) var _lastHardwareReconfigCompletedAt: Date = .distantPast
    internal nonisolated(unsafe) var _lastTransportResumeAt: Date = .distantPast
    internal nonisolated(unsafe) var _isHoldingTransportForHardwareClockLock: Bool = false
    internal nonisolated(unsafe) var _transportHoldAcquiredAt: Date = .distantPast
    internal nonisolated(unsafe) var _transportHoldGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _simulatedHALSwitchDelayMsForTesting: Int = 0
    internal nonisolated(unsafe) var _syncTapInTestingEnvironmentForTesting: Bool = false
    internal nonisolated(unsafe) var _reconfigurationHistoryForTesting: [Int] = []
    internal nonisolated(unsafe) var _activeRoute: SampleRateRouteDecision
    internal nonisolated(unsafe) var _liveParamGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _discontinuityFlushGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _tapMicroRelatchHoldBeginGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _tapMicroRelatchHoldDeadlineNs: UInt64 = 0
    internal nonisolated(unsafe) var _tapMicroRelatchGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _trackSwitchFadeOutGeneration: UInt64 = 0
    internal nonisolated(unsafe) var _trackSwitchMuteDeadlineNs: UInt64 = 0
    internal nonisolated(unsafe) var _isLocalFilePlaybackActive: Bool = false
    internal nonisolated(unsafe) var _isNetworkTransportActive: Bool = false
    internal nonisolated(unsafe) var _isStartingDSPPipelinePass: Bool = false
    internal nonisolated(unsafe) var _isPreBoundTapCaptureOpen: Bool = false
    internal nonisolated(unsafe) var _isRejectingTapInputDuringBridgeSwitch: Bool = false
    internal nonisolated(unsafe) var _pendingOutputDeviceID: AudioDeviceID = 0
    internal nonisolated(unsafe) var _activeOutputDeviceID: AudioDeviceID = 0
    internal nonisolated(unsafe) var _activeOutputDeviceUID: String = ""
    internal nonisolated(unsafe) var _activeOutputDeviceName: String = ""
    internal nonisolated(unsafe) var _pinnedAutoDeviceUID: String? = nil
    internal var isReconfiguringHardware: Bool = false
    internal var pendingHardwareDeviceCheck: Bool = false

    internal final class NetworkDSPStreamSubscriber: @unchecked Sendable {
        let format: NetworkDSPChunkFormat
        let onChunk: (@Sendable (Data) -> Void)?
        let onRawBytes: (@Sendable (UnsafePointer<UInt8>, Int) -> Void)?
        let isLockFreeRealtimeSafe: Bool
        let skipSyntheticIdleSilence: Bool
        var dsfAccumulator = DSFPlanarBlockAccumulator()
        var dsdU32Accumulator = DSDU32PlanarAccumulator()
        var dopPackerState = DoPPackerState()

        init(
            format: NetworkDSPChunkFormat,
            onChunk: (@Sendable (Data) -> Void)? = nil,
            onRawBytes: (@Sendable (UnsafePointer<UInt8>, Int) -> Void)? = nil,
            isLockFreeRealtimeSafe: Bool = false,
            skipSyntheticIdleSilence: Bool = false
        ) {
            self.format = format
            self.onChunk = onChunk
            self.onRawBytes = onRawBytes
            self.isLockFreeRealtimeSafe = isLockFreeRealtimeSafe
            self.skipSyntheticIdleSilence = skipSyntheticIdleSilence
        }

        func resetAccumulators() {
            dsfAccumulator.reset()
            dsdU32Accumulator.reset()
            dopPackerState.reset()
        }
    }
    internal nonisolated let networkStreamLock = NSLock()
    internal nonisolated(unsafe) var networkStreamSubscribers: [UUID: NetworkDSPStreamSubscriber] = [:]

    // Узлы конвейера обработки:
    // при запущенном pipelineThread исключительное право чтения/модификации принадлежит потоку realtimePipelineLoop;
    // actor модифицирует их ТОЛЬКО после полного завершения pipelineThread (stopWorkerThreadOnly()).
    internal nonisolated let halManager = HALDeviceManager()
    internal nonisolated let headroomISP: HeadroomISPProcessor
    internal nonisolated let amxOversampler: AccelerateAMXOversampler
    internal nonisolated let metalOversampler: MetalOverlapSaveOversampler
    internal nonisolated let sdmExecutor: ParallelStereoSDMExecutor
    internal nonisolated(unsafe) var nosZOHCompensator = NOSZOHCompensator()
    internal nonisolated let nosTruePeakLimiter = NOSTruePeakOversampledLimiter()
    internal nonisolated(unsafe) var nosQuantizerL: NOSPCMDitherQuantizer
    internal nonisolated(unsafe) var nosQuantizerR: NOSPCMDitherQuantizer
    internal nonisolated(unsafe) var dopPackerState = DoPPackerState()
    internal nonisolated(unsafe) var fadeEnvelope = CosineFadeEnvelope()
    internal nonisolated let loopbackSession: LoopbackAudioCaptureSession
    internal nonisolated let localFileSource = LocalAudioFileSource()

    // 16-отсчётный стерео буфер переноса остатка DSD/ASRC (предотвращает потерю `oversampledFrames % 16` отсчётов на границах тайлов)
    internal nonisolated(unsafe) let sdmCarryL: UnsafeMutablePointer<Double>
    internal nonisolated(unsafe) let sdmCarryR: UnsafeMutablePointer<Double>
    internal nonisolated(unsafe) var sdmCarryCount: Int = 0

    // Рабочий RT-поток конвейера (Node 1 -> Node 2 -> Node 3 -> Node 4)
    internal nonisolated(unsafe) var pipelineThread: pthread_t?
    internal nonisolated(unsafe) var _workerStartGeneration: UInt64 = 0
    internal nonisolated let workerStopLock = OSAllocatedUnfairLock<Void>()
    internal nonisolated(unsafe) var _pipelineShouldStop: Bool = false

    /// Атомарный флаг энергосберегающего тихого ожидания (`Silent Standby` при паузе/стопе после затухания хвоста FIR/IIR).
    @usableFromInline
    internal nonisolated(unsafe) let _isInSilentStandbyAtomic: UnsafeMutablePointer<UInt32>

    @usableFromInline
    internal nonisolated var isInSilentStandby: Bool {
        @inline(__always)
        get {
            amr_atomic_load_u32_acquire(_isInSilentStandbyAtomic) != 0
        }
    }

    @usableFromInline
    @inline(__always)
    internal nonisolated func setSilentStandby(_ active: Bool) {
        amr_atomic_store_u32_release(_isInSilentStandbyAtomic, active ? 1 : 0)
    }

    internal nonisolated var pipelineShouldStop: Bool {
        @inline(__always)
        get {
            workerStopLock.withLock { _pipelineShouldStop }
        }
        @inline(__always)
        set {
            workerStopLock.withLock { _pipelineShouldStop = newValue }
        }
    }

    private init() {
        let loadedConfig = Self.loadPersistedConfiguration()
        self._cachedConfig = loadedConfig
        self.headroomISP = HeadroomISPProcessor(
            headroomDB: loadedConfig.headroomDB,
            ispProtectionEnabled: loadedConfig.ispProtectionEnabled
        )
        self.amxOversampler = AccelerateAMXOversampler(
            phaseMode: loadedConfig.phaseMode,
            tapsPerPhase: Self.isTestingEnvironment ? 1024 : 8_192,
            maxInputFrames: 1024
        )
        self.metalOversampler = MetalOverlapSaveOversampler(
            phaseMode: loadedConfig.phaseMode,
            tapsPerPhase: Self.isTestingEnvironment ? 2048 : 32_768,
            maxInputFrames: 1024
        )
        self._activeRoute = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 44_100,
            configuration: loadedConfig
        )
        self.sdmExecutor = ParallelStereoSDMExecutor(
            profile: loadedConfig.profile,
            rate: loadedConfig.dsdRate,
            grid: .grid44k1,
            trellisOrder: loadedConfig.trellisOrder,
            isiRegularizerEnabled: loadedConfig.isiRegularizerEnabled
        )
        let initLadderBits = loadedConfig.nosDitherMode.preferredLadderBits
        self.nosQuantizerL = NOSPCMDitherQuantizer(
            mode: loadedConfig.nosDitherMode,
            targetBits: initLadderBits,
            sampleRateHz: 705_600,
            seed: 0x9E37_79B9_7F4A_7C15
        )
        self.nosQuantizerR = NOSPCMDitherQuantizer(
            mode: loadedConfig.nosDitherMode,
            targetBits: initLadderBits,
            sampleRateHz: 705_600,
            seed: 0xD1B5_4A32_D192_ED03
        )
        self.loopbackSession = LoopbackAudioCaptureSession(captureRingBuffer: captureRingBuffer)

        self.sdmCarryL = UnsafeMutablePointer<Double>.allocate(capacity: 16)
        self.sdmCarryR = UnsafeMutablePointer<Double>.allocate(capacity: 16)
        self.sdmCarryL.initialize(repeating: 0.0, count: 16)
        self.sdmCarryR.initialize(repeating: 0.0, count: 16)

        self._isInSilentStandbyAtomic = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        self._isInSilentStandbyAtomic.initialize(to: 0)
    }

    deinit {
        sdmCarryL.deallocate()
        sdmCarryR.deallocate()
        _isInSilentStandbyAtomic.deallocate()
    }

    // MARK: - Non-isolated Fast Snapshots for RT Tap & Status Engine

    @usableFromInline
    @inline(__always)
    internal nonisolated func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    /// Возвращает `true`, если DSP-движок активно обрабатывает поток (`sdmDoP` или `hqNOSPCM`) и захватывает аудио из Process Tap.
    public nonisolated var isActivePipelineHook: Bool {
        withStateLock {
            _isPipelineActive && (_cachedConfig.mode != .bitPerfectPassthrough) && !_isLocalFilePlaybackActive
        }
    }

    /// Возвращает `true`, если DSP-движок уже активен ИЛИ находится в фазе предпривязки `Process Tap` до реклока USB UAC2 PLL.
    public nonisolated var isActiveOrStartingDSPPipelineHook: Bool {
        withStateLock {
            (_isPipelineActive || _isStartingDSPPipelinePass)
                && (_cachedConfig.mode != .bitPerfectPassthrough)
                && !_isLocalFilePlaybackActive
        }
    }

    /// Возвращает `true`, когда входной буфер `captureRingBuffer` открыт для приёма `Float32`-кадров из `AudioProcessTapService`
    /// (включая окно предпривязки `Process Tap` на `AMRHiResBridge` во время реклока USB ЦАП, но блокируя кадры во время смены частоты моста).
    @usableFromInline
    internal nonisolated var isAcceptingProcessTapCapture: Bool {
        withStateLock {
            !_isRejectingTapInputDuringBridgeSwitch
                && (_isPipelineActive || _isPreBoundTapCaptureOpen)
                && (_cachedConfig.mode != .bitPerfectPassthrough)
                && !_isLocalFilePlaybackActive
        }
    }

    /// Возвращает `true`, если физическое выходное устройство захвачено в эксклюзивный `Hog Mode`
    /// (в этом случае `AudioProcessTapService` включает `.mutedWhenTapped`, чтобы системный микшер не дублировал звук).
    public nonisolated var isHoldingExclusiveHogMode: Bool {
        withStateLock {
            _cachedTelemetry.isHogModeActive && _isPipelineActive
        }
    }

    public nonisolated var activeHardwareOutputDeviceID: AudioDeviceID {
        withStateLock { _isPipelineActive ? _activeOutputDeviceID : 0 }
    }

    public nonisolated var activeOrPendingHardwareOutputDeviceID: AudioDeviceID {
        withStateLock {
            if _isPipelineActive && _activeOutputDeviceID != 0 {
                return _activeOutputDeviceID
            }
            if _isStartingDSPPipelinePass && !_isNetworkTransportActive && _pendingOutputDeviceID != 0 {
                return _pendingOutputDeviceID
            }
            return 0
        }
    }

    public nonisolated var currentSourceSampleRateHz: Int {
        withStateLock { _sourceSampleRateHz }
    }

    public nonisolated var isHardwareReconfigurationInFlight: Bool {
        withStateLock { _isReconfiguringHardwareFlag }
    }

    public nonisolated var hasPendingOrInFlightHardwareReconfiguration: Bool {
        withStateLock { _isReconfiguringHardwareFlag || _hasPendingRateReconfigTask }
    }

    public nonisolated var secondsSinceLastHardwareReconfigurationCompleted: TimeInterval {
        withStateLock { Date().timeIntervalSince(_lastHardwareReconfigCompletedAt) }
    }

    public nonisolated var secondsSinceLastTransportResumeOrClockRelock: TimeInterval {
        withStateLock {
            let now = Date()
            return min(
                now.timeIntervalSince(_lastHardwareReconfigCompletedAt),
                now.timeIntervalSince(_lastTransportResumeAt)
            )
        }
    }

    internal nonisolated func noteTransportResumeForTesting() {
        withStateLock { _lastTransportResumeAt = Date() }
    }

    internal nonisolated func resetHardwareReconfigTimestampForTesting() {
        withStateLock { _lastHardwareReconfigCompletedAt = .distantPast }
    }

    internal nonisolated func setHardwareReconfigurationInFlightForTesting(_ inFlight: Bool) {
        withStateLock {
            _isReconfiguringHardwareFlag = inFlight
            if !inFlight {
                _lastHardwareReconfigCompletedAt = Date()
            }
        }
    }

    /// Возвращает `true`, если `Music.app` кратковременно удерживается на паузе (`<= 4.0 с`) на время
    /// физического реклока USB UAC2 PLL (`!canKeepHALOpen`, например `768.0 <-> 705.6 кГц` в `HQ NOS PCM` / `Dual-Grid DoP`),
    /// чтобы не пропускать первую `~1 с` трека пока ЦАП перестраивает тактовый генератор.
    public nonisolated var isHoldingTransportForHardwareClockLock: Bool {
        withStateLock {
            guard _isHoldingTransportForHardwareClockLock else { return false }
            if Date().timeIntervalSince(_transportHoldAcquiredAt) >= 4.0 {
                _isHoldingTransportForHardwareClockLock = false
                return false
            }
            return true
        }
    }

    internal nonisolated func setHoldingTransportForHardwareClockLockForTesting(_ holding: Bool) {
        withStateLock {
            _isHoldingTransportForHardwareClockLock = holding
            _transportHoldAcquiredAt = holding ? Date() : .distantPast
            _transportHoldGeneration &+= 1
        }
    }

    internal nonisolated static func isWithinTrackStartIntroPreservationWindow(now: Date = Date()) -> Bool {
        if now.timeIntervalSince(BitPerfectLogMonitor.shared.lastResetTimestamp) < 5.5 {
            return true
        }
        let (pos, isStaging) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.lastKnownPosition,
                PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isActivelyStagingInBuffer
            )
        }
        if isStaging {
            return true
        }
        return pos >= 0.0 && pos < 3.0
    }

    /// Strict `0:00` track-boundary window (`< 2.2 s` after track reset or `pos < 1.8 s`) within which holding
    /// `Music.app` transport protects the incoming song's intro without ever pausing already-audible playback (e.g. at `+4.2 s`).
    internal nonisolated static func isWithinBoundaryTransportHoldWindow(now: Date = Date()) -> Bool {
        if now.timeIntervalSince(BitPerfectLogMonitor.shared.lastResetTimestamp) < 2.2 {
            return true
        }
        let (pos, isStaging) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.lastKnownPosition,
                PlaybackStateStore.shared.isStagingCloudTrack || PlaybackStateStore.shared.isActivelyStagingInBuffer
            )
        }
        if isStaging {
            return true
        }
        return pos >= 0.0 && pos < 1.8
    }

    internal nonisolated func clearCaptureRingBufferFromConsumerSafely() {
        if AudioProcessTapService.shared.isRealTapActive {
            _ = captureRingBuffer.discardAvailableForConsumer()
        } else {
            captureRingBuffer.reset()
        }
    }

    @discardableResult
    internal nonisolated func acquireMusicTransportHoldForClockLockIfNeeded(
        allowInTesting: Bool = false,
        forceRewindIntroIfNearStart: Bool = false,
        maxIntroRewindPositionSeconds: Double = 1.65,
        existingMusicApp: MusicApplicationProtocol? = nil
    ) -> Bool {
        guard allowInTesting || !Self.isTestingEnvironment else { return false }
        if withStateLock({ _isHoldingTransportForHardwareClockLock && Date().timeIntervalSince(_transportHoldAcquiredAt) < 4.0 }) {
            return true
        }
        guard !SystemMusicPlayerBridge.shared.isActivelyWaitingForPlayConfirmation else { return false }
        let (blockedByStore, lastUserSeekAt) = PlaybackStateStore.shared.withLock {
            // `QueueManager.completeNaturalForwardQueueAdvance` populates `activeOverlapTransition` with `initialPosition = 0.0`
            // on natural end-of-track transitions (`scheduledSmartTransitionStart == nil`) to mask trailing metadata polls.
            // Only treat `activeOverlapTransition` as blocking when an actual Smart Transition / AutoMix crossfade is scheduled!
            let isRealAutoMixCrossfade = (PlaybackStateStore.shared.activeOverlapTransition != nil)
                && (PlaybackStateStore.shared.scheduledSmartTransitionStart != nil)
            let blocked = PlaybackStateStore.shared.isUserPaused
                || PlaybackStateStore.shared.isStagingCloudTrack
                || PlaybackStateStore.shared.isActivelyStagingInBuffer
                || PlaybackStateStore.shared.isRadioPlayback
                || isRealAutoMixCrossfade
            return (blocked, PlaybackStateStore.shared.lastSeekCommandTime)
        }
        guard !blockedByStore else { return false }
        let app = existingMusicApp ?? (
            allowInTesting
                ? MusicAppProvider.shared.getMusicApp()
                : (MusicAppProvider.shared.createIsolatedMusicApp(timeoutTicks: 18) ?? MusicAppProvider.shared.getMusicApp())
        )
        guard let app,
              app.playerState == .playing else {
            return false
        }
        let now = Date()
        withStateLock {
            _isHoldingTransportForHardwareClockLock = true
            _transportHoldAcquiredAt = now
            _transportHoldGeneration &+= 1
        }
        app.pause()

        // На естественном переходе между треками на разных сетках (например `Prove 48.0 кГц -> Mad World 88.2 кГц`)
        // `Music.app` успевает отрендерить первые ~0.1–0.5 с предбуферизованного интро в старый буфер `AMRHiResBridge`
        // до прихода `playerInfo` и старта реклока ЦАП / `SDM-Link`, которые затем сбрасываются из буфера.
        // Перематываем поставленный на паузу трек в `0.00s`, чтобы после привязки новой сетки интро прозвучало с `0.000s` без среза!
        // При прямом выводе на локальный USB ЦАП (`Bit-Perfect Passthrough`) передаётся `maxIntroRewindPositionSeconds = 0.24`,
        // чтобы никогда не перематывать уже прозвучавший в колонках фрагмент (`> 0.24s`) и исключить слышимый повторный старт.
        var didRewindIntro = false
        var rewoundFromPos: Double = 0.0
        let sinceTrackReset = now.timeIntervalSince(BitPerfectLogMonitor.shared.lastResetTimestamp)
        let sinceUserSeek = now.timeIntervalSince(lastUserSeekAt)
        if maxIntroRewindPositionSeconds > 0.06
            && (forceRewindIntroIfNearStart || sinceTrackReset < 2.0)
            && sinceUserSeek > 2.5 {
            let capturedPos = app.playerPosition
            if capturedPos > 0.06 && capturedPos < maxIntroRewindPositionSeconds {
                app.playerPosition = 0.0
                if app.playerState == .playing {
                    app.pause()
                }
                PlaybackStateStore.shared.withLock {
                    PlaybackStateStore.shared.lastKnownPosition = 0.0
                }
                didRewindIntro = true
                rewoundFromPos = capturedPos
            }
        }

        // Даём `FigAudioQueue` в `Music.app` плавно свести PCM-огибающую в 0.0 (~25 мс) до того, как перенос
        // `DefaultOutputDevice` оборвёт изохронные USB UAC2 URB (`IOUSBHostPipe::abortGated`) на физическом ЦАП.
        if !allowInTesting && !Self.isTestingEnvironment && AudioProcessTapService.isMusicAppRunningAudioOutput() {
            usleep(25_000)
        }

        if didRewindIntro {
            NSLog(
                "[AudioEngineController] ⏸️ Holding & rewound Music.app transport (%.2fs -> 0.00s) across USB DAC clock relock so 0.00s of intro is lost",
                rewoundFromPos
            )
        } else {
            NSLog("[AudioEngineController] ⏸️ Holding Music.app transport across USB DAC clock relock so 0.00s of intro is lost")
        }
        return true
    }

    internal nonisolated func releaseMusicTransportHoldAfterClockLockIfNeeded(
        allowInTesting: Bool = false,
        verifyPassthroughAUHALOutput: Bool = false
    ) {
        guard withStateLock({ _isHoldingTransportForHardwareClockLock }) else { return }
        guard allowInTesting || !Self.isTestingEnvironment else {
            withStateLock {
                _isHoldingTransportForHardwareClockLock = false
                _transportHoldAcquiredAt = .distantPast
            }
            return
        }

        let isUserPausedNow = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused
        }
        if isUserPausedNow {
            withStateLock {
                _isHoldingTransportForHardwareClockLock = false
                _transportHoldAcquiredAt = .distantPast
            }
            return
        }

        let isTransientlyStaging = SystemMusicPlayerBridge.shared.isActivelyWaitingForPlayConfirmation
            || PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isStagingCloudTrack
                    || PlaybackStateStore.shared.isActivelyStagingInBuffer
            }
        if isTransientlyStaging {
            let holdAge = withStateLock { Date().timeIntervalSince(_transportHoldAcquiredAt) }
            if holdAge < 3.6 {
                let retryDelay = allowInTesting ? 0.04 : 0.12
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + retryDelay) {
                    AudioEngineController.shared.releaseMusicTransportHoldAfterClockLockIfNeeded(
                        allowInTesting: allowInTesting,
                        verifyPassthroughAUHALOutput: verifyPassthroughAUHALOutput
                    )
                }
                return
            }
        }

        // Ensure at least `36 ms` elapses between `app.pause()` and release so `Music.app`'s main runloop /
        // `MPMusicPlayerController` queue finishes settling into `.paused` before we query `playerState` and resume.
        // Without this floor, on `SDM-Link` `HQ NOS / Native DSD` (where `BitPerfectLogMonitor` pre-switched
        // `AudioEngineController` ~85 ms ahead of `playerInfo`), `SDMLinkTransportManager` reaches release in `< 1 ms`
        // while `app.playerState` still reports `.playing`, causing `pause()` to take effect 5–15 ms AFTER release!
        let minPauseSettleSeconds: TimeInterval = 0.036
        if !allowInTesting {
            let holdAge = withStateLock { Date().timeIntervalSince(_transportHoldAcquiredAt) }
            if holdAge >= 0.0 && holdAge < minPauseSettleSeconds {
                let remaining = minPauseSettleSeconds - holdAge
                if Thread.isMainThread {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + remaining) {
                        AudioEngineController.shared.releaseMusicTransportHoldAfterClockLockIfNeeded(
                            allowInTesting: false,
                            verifyPassthroughAUHALOutput: verifyPassthroughAUHALOutput
                        )
                    }
                    return
                } else {
                    usleep(useconds_t(max(1_000, Int((remaining * 1_000_000.0).rounded()))))
                    let pausedDuringSettle = PlaybackStateStore.shared.withLock {
                        PlaybackStateStore.shared.isUserPaused
                    }
                    if pausedDuringSettle {
                        withStateLock {
                            _isHoldingTransportForHardwareClockLock = false
                            _transportHoldAcquiredAt = .distantPast
                        }
                        return
                    }
                }
            }
        }

        let (wasHolding, releasedHoldGen) = withStateLock { () -> (Bool, UInt64) in
            let held = _isHoldingTransportForHardwareClockLock
            _isHoldingTransportForHardwareClockLock = false
            _transportHoldAcquiredAt = .distantPast
            if held {
                _lastTransportResumeAt = Date()
            }
            return (held, _transportHoldGeneration)
        }
        guard wasHolding else { return }

        if !allowInTesting
            && !isActivePipelineHook
            && !DLNADiscoveryManager.shared.hasActiveRenderer
            && !CoreAudioDeviceManager.shared.isMutingGuardActive,
           let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(),
           defID != 0 {
            _ = CoreAudioDeviceManager.shared.setHardwareMute(false, for: defID)
        }

        let app = allowInTesting
            ? MusicAppProvider.shared.getMusicApp()
            : (MusicAppProvider.shared.createIsolatedMusicApp(timeoutTicks: 45) ?? MusicAppProvider.shared.getMusicApp())
        if let app {
            let observedState = app.playerState
            if observedState == .paused {
                app.playpause()
                if !allowInTesting && app.playerState != .playing {
                    app.playOnce(false)
                }
                withStateLock { _lastTransportResumeAt = Date() }
                NSLog("[AudioEngineController] ▶️ Resumed Music.app transport after USB DAC clock relock & Process Tap bind")
                if isActivePipelineHook || DLNADiscoveryManager.shared.hasActiveRenderer {
                    AudioProcessTapService.shared.notifyMusicTransportResumedAfterClockLock(
                        allowInTesting: allowInTesting
                    )
                }
            } else if observedState == .stopped {
                app.playOnce(false)
                if !allowInTesting && app.playerState != .playing {
                    let resumeIdx: Int? = PlaybackStateStore.shared.withLock {
                        guard PlaybackStateStore.shared.isCustomQueuePlayback,
                              !PlaybackStateStore.shared.activeCustomQueue.isEmpty,
                              !PlaybackStateStore.shared.isUserPaused else {
                            return nil
                        }
                        return PlaybackStateStore.shared.activeCustomQueueIndex
                    }
                    if let idx = resumeIdx {
                        DispatchQueue.global(qos: .userInitiated).async {
                            _ = QueueManager.shared.playQueueIndexUnlocked(idx)
                        }
                    }
                }
                withStateLock { _lastTransportResumeAt = Date() }
                NSLog("[AudioEngineController] ▶️ Resumed Music.app transport from stopped state after clock relock & Process Tap bind")
                if isActivePipelineHook || DLNADiscoveryManager.shared.hasActiveRenderer {
                    AudioProcessTapService.shared.notifyMusicTransportResumedAfterClockLock(
                        allowInTesting: allowInTesting
                    )
                }
            } else {
                // `observedState == .playing` (queued `app.pause()` still settling on `Music.app` main thread)
                // or `rawValue == 0` (transient Apple Event timeout during HLS track transition):
                // enqueue idempotent `playOnce(false)` (`tell application "Music" to play`, never toggles to pause!)
                // directly behind `pause()` in `Music.app`'s Apple Event FIFO.
                app.playOnce(false)
                withStateLock { _lastTransportResumeAt = Date() }
                NSLog("[AudioEngineController] ▶️ Ensured Music.app transport playing after clock relock hold (state=0x%08X)", UInt32(bitPattern: Int32(observedState.rawValue)))
                if isActivePipelineHook || DLNADiscoveryManager.shared.hasActiveRenderer {
                    AudioProcessTapService.shared.notifyMusicTransportResumedAfterClockLock(
                        allowInTesting: allowInTesting
                    )
                }
            }
            if !allowInTesting {
                Self.scheduleHeldTransportResumeVerification(releasedHoldGeneration: releasedHoldGen)
            }
            if verifyPassthroughAUHALOutput && !allowInTesting {
                Self.schedulePassthroughAUHALOutputVerificationAfterRouteRestore()
            }
        } else if !allowInTesting {
            Self.scheduleHeldTransportResumeVerification(releasedHoldGeneration: releasedHoldGen)
        }
    }

    /// Post-release verification at `+90 ms` and `+260 ms` guaranteeing that a late-settling `app.pause()`
    /// or natural cloud-queue boundary transition never leaves `Music.app` stuck in `.paused` or `.stopped`.
    private nonisolated static func scheduleHeldTransportResumeVerification(releasedHoldGeneration: UInt64) {
        for delay in [0.09, 0.26] {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
                guard !Self.isTestingEnvironment else { return }
                let stillSameReleasedGen = AudioEngineController.shared.withStateLock {
                    !AudioEngineController.shared._isHoldingTransportForHardwareClockLock
                        && AudioEngineController.shared._transportHoldGeneration == releasedHoldGeneration
                }
                guard stillSameReleasedGen else { return }
                guard !SystemMusicPlayerBridge.shared.isActivelyWaitingForPlayConfirmation else { return }
                let (blocked, customIdx): (Bool, Int?) = PlaybackStateStore.shared.withLock {
                    let isBlocked = PlaybackStateStore.shared.isUserPaused
                        || PlaybackStateStore.shared.isStagingCloudTrack
                        || PlaybackStateStore.shared.isActivelyStagingInBuffer
                    let idx: Int? = (PlaybackStateStore.shared.isCustomQueuePlayback && !PlaybackStateStore.shared.activeCustomQueue.isEmpty)
                        ? PlaybackStateStore.shared.activeCustomQueueIndex
                        : nil
                    return (isBlocked, idx)
                }
                guard !blocked else { return }
                guard let app = MusicAppProvider.shared.createIsolatedMusicApp(timeoutTicks: 45) ?? MusicAppProvider.shared.getMusicApp() else {
                    return
                }
                let st = app.playerState
                guard st == .paused || st == .stopped else { return }
                if st == .paused {
                    app.playpause()
                    if app.playerState != .playing {
                        app.playOnce(false)
                    }
                } else {
                    app.playOnce(false)
                    if app.playerState != .playing, let idx = customIdx {
                        _ = QueueManager.shared.playQueueIndexUnlocked(idx)
                    }
                }
                AudioEngineController.shared.withStateLock {
                    AudioEngineController.shared._lastTransportResumeAt = Date()
                }
                NSLog("[AudioEngineController] ▶️ Post-hold watchdog resumed Music.app transport (was %@)", st == .paused ? "paused" : "stopped")
                if AudioEngineController.shared.isActivePipelineHook || DLNADiscoveryManager.shared.hasActiveRenderer {
                    AudioProcessTapService.shared.notifyMusicTransportResumedAfterClockLock(allowInTesting: false)
                }
                PlaybackStateStore.shared.invalidateStatusCache()
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
        }
    }

    private nonisolated static func schedulePassthroughAUHALOutputVerificationAfterRouteRestore() {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.22) {
            guard !Self.isTestingEnvironment else { return }
            guard !AudioEngineController.shared.isActivePipelineHook,
                  !AudioEngineController.shared.isHardwareReconfigurationInFlight,
                  !DLNADiscoveryManager.shared.hasActiveRenderer else {
                return
            }
            let blocked = PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused
                    || PlaybackStateStore.shared.isStagingCloudTrack
                    || PlaybackStateStore.shared.isActivelyStagingInBuffer
            }
            guard !blocked else { return }
            if !CoreAudioDeviceManager.shared.isMutingGuardActive,
               let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(),
               defID != 0 {
                _ = CoreAudioDeviceManager.shared.setHardwareMute(false, for: defID)
            }
            guard !AudioProcessTapService.isMusicAppRunningAudioOutput() else { return }
            guard let app = MusicAppProvider.shared.createIsolatedMusicApp(timeoutTicks: 18) ?? MusicAppProvider.shared.getMusicApp(),
                  app.playerState == .playing else {
                return
            }
            let pos = max(0.0, app.playerPosition)
            app.playerPosition = pos
            if app.playerState == .paused {
                app.playpause()
            }
            NSLog(
                "[AudioEngineController] 🔄 Re-anchored Music.app FigAudioQueue AUHAL at %.2fs onto restored Bit-Perfect DAC",
                pos
            )
        }
    }

    internal nonisolated func scheduleReleaseMusicTransportHoldAfterClockLockIfNeeded(
        verifyPassthroughAUHALOutput: Bool = false
    ) {
        guard withStateLock({ _isHoldingTransportForHardwareClockLock }) else { return }
        if Self.isTestingEnvironment {
            releaseMusicTransportHoldAfterClockLockIfNeeded(
                allowInTesting: true,
                verifyPassthroughAUHALOutput: verifyPassthroughAUHALOutput
            )
            return
        }
        AudioProcessTapService.shared.enqueueAfterPendingTapOperations {
            AudioEngineController.shared.releaseMusicTransportHoldAfterClockLockIfNeeded(
                verifyPassthroughAUHALOutput: verifyPassthroughAUHALOutput
            )
        }
    }

    internal nonisolated var isSyncTapEnabledForTesting: Bool {
        withStateLock { _syncTapInTestingEnvironmentForTesting }
    }

    public nonisolated var activeHardwareOutputDeviceInfo: (id: AudioDeviceID, uid: String, name: String)? {
        withStateLock {
            guard _isPipelineActive, !_isNetworkTransportActive, _activeOutputDeviceID != 0 else { return nil }
            return (_activeOutputDeviceID, _activeOutputDeviceUID, _activeOutputDeviceName)
        }
    }

    public nonisolated var isNetworkTransportActive: Bool {
        withStateLock { _isPipelineActive && _isNetworkTransportActive }
    }

    public nonisolated var networkSubscriberCount: Int {
        networkStreamLock.lock()
        defer { networkStreamLock.unlock() }
        return networkStreamSubscribers.count
    }

    /// Возвращает `true`, если все активные сетевые подписчики DSP являются lock-free SPSC кольцами (`SDMLinkSPSCByteRingBuffer`),
    /// что позволяет `realtimePipelineLoop` безопасно работать в `THREAD_TIME_CONSTRAINT_POLICY` без блокировок на сокетах.
    public nonisolated var hasOnlyLockFreeNetworkSubscribers: Bool {
        networkStreamLock.lock()
        defer { networkStreamLock.unlock() }
        guard !networkStreamSubscribers.isEmpty else { return true }
        return networkStreamSubscribers.values.allSatisfy(\.isLockFreeRealtimeSafe)
    }

    public nonisolated func addNetworkDSPStreamSubscriber(
        id: UUID,
        format: NetworkDSPChunkFormat,
        onChunk: @escaping @Sendable (Data) -> Void
    ) {
        networkStreamLock.lock()
        networkStreamSubscribers[id] = NetworkDSPStreamSubscriber(format: format, onChunk: onChunk)
        let total = networkStreamSubscribers.count
        networkStreamLock.unlock()
        NSLog("[AudioEngineController] 🌐 Added network DSP stream subscriber %@ (format=%@, total=%d)",
              id.uuidString, String(describing: format), total)
    }

    /// Регистрирует zero-allocation lock-free сетевого подписчика (`SDM-Link v1` `8 MiB` SPSC `AudioRing`),
    /// принимающего сырые указатели из предвыделенного RT-буфера без аллокаций `Data` и без системных вызовов `sendto()`.
    public nonisolated func addLockFreeNetworkDSPStreamSubscriber(
        id: UUID,
        format: NetworkDSPChunkFormat,
        skipSyntheticIdleSilence: Bool = true,
        onRawBytes: @escaping @Sendable (UnsafePointer<UInt8>, Int) -> Void
    ) {
        networkStreamLock.lock()
        networkStreamSubscribers[id] = NetworkDSPStreamSubscriber(
            format: format,
            onChunk: nil,
            onRawBytes: onRawBytes,
            isLockFreeRealtimeSafe: true,
            skipSyntheticIdleSilence: skipSyntheticIdleSilence
        )
        let total = networkStreamSubscribers.count
        networkStreamLock.unlock()
        NSLog("[AudioEngineController] ⚡ Added lock-free SPSC DSP stream subscriber %@ (format=%@, total=%d)",
              id.uuidString, String(describing: format), total)
    }

    public nonisolated func removeNetworkDSPStreamSubscriber(id: UUID) {
        networkStreamLock.lock()
        let removed = networkStreamSubscribers.removeValue(forKey: id)
        let rem = networkStreamSubscribers.count
        networkStreamLock.unlock()
        if removed != nil {
            NSLog("[AudioEngineController] 🔌 Removed network DSP stream subscriber %@ (remaining=%d)",
                  id.uuidString, rem)
        }
    }

    public nonisolated func currentConfigurationSnapshot() -> EngineConfiguration {
        withStateLock { _cachedConfig }
    }

    /// Возвращает самую свежую запрошенную UI конфигурацию (учитывая изменения, поставленные в очередь `stageConfigurationUpdate`
    /// во время активного ~600 мс реклока USB ЦАП), чтобы быстрые повторные клики в настройках не откатывали предыдущий выбор.
    public nonisolated func latestStagedOrCurrentConfigurationSnapshot() -> EngineConfiguration {
        withStateLock {
            if _appliedStagedConfigGeneration < _stagedConfigGeneration, let staged = _stagedConfig {
                return staged
            }
            return _cachedConfig
        }
    }

    /// Синхронно фиксирует новую конфигурацию DSP под `stateLock` строго в порядке действий пользователя на `@MainActor`,
    /// коалесцируя серии быстрых переключений (`Частота NOS` `176.4 -> 352.8 -> 705.6`) в единственный последовательный дренаж без гонок `Task`.
    public nonisolated func stageConfigurationUpdate(_ newConfig: EngineConfiguration) -> (shouldSpawnDrain: Bool, generation: UInt64) {
        withStateLock {
            _stagedConfig = newConfig
            _stagedConfigGeneration &+= 1
            if _isDrainingStagedConfiguration {
                return (false, _stagedConfigGeneration)
            }
            _isDrainingStagedConfiguration = true
            return (true, _stagedConfigGeneration)
        }
    }

    /// Запрашивает SPSC-безопасную очистку входного буфера захвата и плавный 12-мс fade-in
    /// непосредственно на рабочем потоке `realtimePipelineLoop` (при `Seek` или старте нового трека).
    public nonisolated func requestDiscontinuityFlush() {
        withStateLock {
            _trackSwitchMuteDeadlineNs = 0
            _tapMicroRelatchHoldDeadlineNs = 0
            _discontinuityFlushGeneration &+= 1
        }
    }

    /// Запускает упреждающий бесщелчковый `C¹`-косинусный увод в `0.0` и поддержание полной `150 мс` подушки `outputRingBuffer`
    /// через живую `262k`-tap `UPOLS` FIR-историю в момент начала перепривязки `Process Tap` посреди трека (`t = 0 мс`,
    /// за ~16 мс до вызова `aqmeio: set clock device (null)` в `Music.app`), полностью исключая попадание рваных
    /// буферов `HALS_MultiTap` в оверсэмплер и устраняя одиночный щелчок при gapless-предбуферизации другой сетки.
    public nonisolated func beginMidTrackTapMicroRelatchHold(maxHoldMs: Int = 260) {
        let clampedNs = UInt64(max(40, min(600, maxHoldMs))) * 1_000_000
        let deadline = DispatchTime.now().uptimeNanoseconds &+ clampedNs
        withStateLock {
            _tapMicroRelatchHoldBeginGeneration &+= 1
            if deadline > _tapMicroRelatchHoldDeadlineNs {
                _tapMicroRelatchHoldDeadlineNs = deadline
            }
        }
    }

    /// Запрашивает бесшовную склейку волны (`C¹`-гладкий косинусный выход из удержания или 128-отсчётный косинусный мост) при перепривязке `Process Tap`
    /// посреди звучащего трека (например, когда `Music.app` прикрепляет gapless-буфер следующего трека другой частоты к `AQMEIO_HAL`),
    /// сохраняя `262k`-tap `UPOLS` FDL историю, интеграторы `SDM-7` и `outputRingBuffer` на `705.6 / 768 кГц` ЦАП без паузы и щелчка.
    public nonisolated func requestHitlessTapMicroRelatchSplice() {
        withStateLock {
            _tapMicroRelatchHoldDeadlineNs = 0
            _tapMicroRelatchGeneration &+= 1
        }
    }

    /// Запрашивает плавный 6-мс косинусный fade-out текущего потока до `0.0` без ступенчатого сброса FIR-истории `UPOLS`
    /// в начале явного переключения трека (`Next` / `Prev` / выбор в очереди), удерживая тишину до `requestDiscontinuityFlush()`
    /// нового трека (или до страховочного таймаута `maxHoldMs`).
    public nonisolated func requestTrackSwitchFadeOutMute(maxHoldMs: Int = 750) {
        let clampedNs = UInt64(max(50, min(2_000, maxHoldMs))) * 1_000_000
        let deadline = DispatchTime.now().uptimeNanoseconds &+ clampedNs
        withStateLock {
            _trackSwitchFadeOutGeneration &+= 1
            if deadline > _trackSwitchMuteDeadlineNs {
                _trackSwitchMuteDeadlineNs = deadline
            }
        }
    }

    public nonisolated func latestTelemetrySnapshot() -> EngineTelemetry {
        let (snap, isNet) = withStateLock { (_cachedTelemetry, _isNetworkTransportActive) }
        var tel = snap
        if !isNet {
            tel.ringBufferFillPercent = outputRingBuffer.fillPercentage
            tel.underrunCount = outputRingBuffer.underrunCount
        } else if let sdmTel = SDMLinkTransportManager.shared.latestTelemetry() {
            tel.ringBufferFillPercent = Double(sdmTel.bufferFillPermille) / 10.0
            tel.underrunCount = sdmTel.xrunCount
        }
        return tel
    }

    /// Неблокирующая подача входных `Float32` кадров напрямую из `AudioProcessTapService` RT-коллбэка.
    @inlinable
    public nonisolated func feedPlanarFloat32FromTap(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frames: Int,
        peakAbs: Float = 1.0
    ) {
        guard isAcceptingProcessTapCapture else { return }
        if isInSilentStandby {
            if peakAbs <= 1.0e-8 {
                return
            }
            setSilentStandby(false)
        }
        _ = captureRingBuffer.writePlanar(left: left, right: right, frames: frames)
    }

    @inlinable
    public nonisolated func feedZeroFramesFromTap(frames: Int) {
        guard isAcceptingProcessTapCapture, frames > 0 else { return }
        if isInSilentStandby {
            return
        }
        _ = captureRingBuffer.writeZeros(frameCount: frames)
    }

    @inlinable
    public nonisolated func feedInterleavedFloat32FromTap(
        interleaved: UnsafePointer<Float>,
        frames: Int,
        channels: Int,
        peakAbs: Float = 1.0
    ) {
        guard isAcceptingProcessTapCapture else { return }
        if isInSilentStandby {
            if peakAbs <= 1.0e-8 {
                return
            }
            setSilentStandby(false)
        }
        _ = captureRingBuffer.writeInterleaved(interleaved, frames: frames, channels: channels)
    }

    // MARK: - Control Plane Configuration & Lifecycle

    internal nonisolated static func resolveLiveActiveTrackSampleRateHz(fallbackRateHz: Int) -> Int {
        guard !isTestingEnvironment else { return max(44_100, fallbackRateHz) }
        if let detected = BitPerfectLogMonitor.shared.currentDetectedSampleRate,
           detected >= 44_100.0,
           detected <= 192_000.0 {
            return Int(detected.rounded())
        }
        let tapRate = AudioProcessTapService.shared.sampleRate
        if tapRate >= 44_100 && tapRate <= 192_000 {
            return tapRate
        }
        if let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(), defID != 0 {
            let hwRate = HALDeviceManager.nominalSampleRate(deviceID: defID)
            if hwRate >= 44_100.0 && hwRate <= 192_000.0 {
                return Int(hwRate.rounded())
            }
        }
        return (fallbackRateHz >= 44_100 && fallbackRateHz <= 192_000) ? fallbackRateHz : 44_100
    }

    /// Последовательно дренирует все поставленные через `stageConfigurationUpdate` обновления конфигурации,
    /// автоматически пропуская промежуточные вытесненные состояния (`176.4 -> 352.8 -> 705.6` => прямой переход к `705.6`).
    public func drainStagedConfigurationUpdates() async {
        defer {
            withStateLock { _isDrainingStagedConfiguration = false }
        }
        while true {
            let nextItem: (cfg: EngineConfiguration, gen: UInt64)? = withStateLock {
                guard _appliedStagedConfigGeneration < _stagedConfigGeneration,
                      let cfg = _stagedConfig else {
                    _isDrainingStagedConfiguration = false
                    return nil
                }
                return (cfg, _stagedConfigGeneration)
            }
            guard let item = nextItem else { return }
            await applyConfigurationInternal(item.cfg, inputSampleRateHz: nil, syncStagedSnapshot: false)
            let finishedAll: Bool = withStateLock {
                if _appliedStagedConfigGeneration < item.gen {
                    _appliedStagedConfigGeneration = item.gen
                }
                if _appliedStagedConfigGeneration >= _stagedConfigGeneration {
                    _isDrainingStagedConfiguration = false
                    return true
                }
                return false
            }
            if finishedAll { return }
        }
    }

    public func updateConfiguration(_ newConfig: EngineConfiguration, inputSampleRateHz: Int? = nil) async {
        await applyConfigurationInternal(newConfig, inputSampleRateHz: inputSampleRateHz, syncStagedSnapshot: true)
    }

    private func applyConfigurationInternal(
        _ newConfig: EngineConfiguration,
        inputSampleRateHz: Int?,
        syncStagedSnapshot: Bool
    ) async {
        let prevConfig = currentConfigurationSnapshot()
        Self.persistConfiguration(newConfig)
        if syncStagedSnapshot {
            withStateLock {
                if !_isDrainingStagedConfiguration {
                    _stagedConfig = newConfig
                    _appliedStagedConfigGeneration = _stagedConfigGeneration
                }
            }
        }

        if prevConfig.targetDeviceUID != newConfig.targetDeviceUID {
            withStateLock { _pinnedAutoDeviceUID = nil }
        }

        if newConfig.mode == .bitPerfectPassthrough {
            // Do NOT overwrite `_cachedConfig` with `.bitPerfectPassthrough` before `stopPipeline()` detaches
            // `AudioProcessTapService` and releases `Hog Mode` on the USB DAC — otherwise background `PlayerStatusEngine`
            // polls observe `isActivePipelineHook == false` mid-teardown and recreate an unmuted `CATapDescription`
            // concurrently with `705.6/768 kHz -> 44.1/48 kHz` UAC2 PLL release & `DefaultOutputDevice` restoration!
            await stopPipeline(committingPassthroughConfig: newConfig)
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            if let dlna = DLNADiscoveryManager.shared.getActiveRenderer(), !dlna.isBluOS, (dlna.supportsNetworkDSPEngine || dlna.isSDMLink) {
                DLNADiscoveryManager.shared.refreshActiveRendererStreamForDSPChange()
            }
            return
        }

        let liveFallbackRate: Int? = {
            guard inputSampleRateHz == nil else { return nil }
            let (isActiveNow, isLocalNow, storedRate) = withStateLock {
                (_isPipelineActive, _isLocalFilePlaybackActive, _sourceSampleRateHz)
            }
            guard !isActiveNow && !isLocalNow else { return nil }
            return Self.resolveLiveActiveTrackSampleRateHz(fallbackRateHz: storedRate)
        }()

        let (currentInRate, wasActive) = withStateLock { () -> (Int, Bool) in
            _cachedConfig = newConfig
            if let overrideRate = inputSampleRateHz ?? liveFallbackRate, !_isLocalFilePlaybackActive {
                let clamped = max(44_100, overrideRate)
                if _sourceSampleRateHz != clamped {
                    _sourceSampleRateHz = clamped
                    _sourceRateRequestGeneration &+= 1
                }
            }
            return (_sourceSampleRateHz, _isPipelineActive)
        }
        RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()

        let needsHardwareRestart = !wasActive
            || prevConfig.mode != newConfig.mode
            || prevConfig.dsdRate != newConfig.dsdRate
            || prevConfig.maxNOSPCMRateHz != newConfig.maxNOSPCMRateHz
            || prevConfig.clockPolicy != newConfig.clockPolicy
            || prevConfig.oversamplerBackend != newConfig.oversamplerBackend
            || prevConfig.phaseMode != newConfig.phaseMode
            || prevConfig.hogModeEnabled != newConfig.hogModeEnabled
            || prevConfig.chunkDurationMs != newConfig.chunkDurationMs
            || prevConfig.targetDeviceUID != newConfig.targetDeviceUID

        if needsHardwareRestart {
            _ = await startOrReconfigurePipeline(inputSampleRateHz: currentInRate)
            if let dlna = DLNADiscoveryManager.shared.getActiveRenderer(), !dlna.isBluOS, (dlna.supportsNetworkDSPEngine || dlna.isSDMLink) {
                DLNADiscoveryManager.shared.refreshActiveRendererStreamForDSPChange()
            }
        } else {
            // Бесшовное применение live-параметров (профиль 7EC 5 мс, M=1..16, ISI, Headroom, ISP, LNS15/TPDF)
            // выполняется исключительно на самом рабочем потоке realtimePipelineLoop без гонок данных!
            withStateLock {
                _liveParamGeneration &+= 1
            }
            refreshTelemetrySnapshot()
            if prevConfig.nosDitherMode != newConfig.nosDitherMode
                || prevConfig.zohCompensationEnabled != newConfig.zohCompensationEnabled {
                let hwBits = halManager.negotiatedPhysicalFormat?.physicalWireBitDepth ?? 24
                let ladderBits = NOSPCMDitherQuantizer.resolveEffectiveLadderBits(
                    mode: newConfig.nosDitherMode,
                    negotiatedHardwareBits: hwBits
                )
                NSLog(
                    "[AudioEngineController] 🎛️ Live HQ NOS params applied: shaper=%@ (%d-bit ladder), zoh=%d",
                    newConfig.nosDitherMode.shortBadgeName,
                    ladderBits,
                    newConfig.zohCompensationEnabled ? 1 : 0
                )
            }
        }
    }

    /// Открывает локальный эталонный аудиофайл (`.wav`, `.flac`, `.alac`, `.aiff`, `.dsf`) для прямого воспроизведения (Mode C ТЗ).
    public func openLocalReferenceFile(url: URL) async throws {
        stopWorkerThreadOnly()
        setSilentStandby(false)
        try localFileSource.open(url: url)
        let fileRate = localFileSource.sampleRateHz
        withStateLock {
            _isLocalFilePlaybackActive = true
            _sourceSampleRateHz = fileRate
            _sourceRateRequestGeneration &+= 1
        }
        _ = await startOrReconfigurePipeline(inputSampleRateHz: fileRate)
    }

    public func closeLocalReferenceFile() async {
        stopWorkerThreadOnly()
        localFileSource.close()
        let inRate = withStateLock { () -> Int in
            _isLocalFilePlaybackActive = false
            _sourceRateRequestGeneration &+= 1
            return _sourceSampleRateHz
        }
        if currentConfigurationSnapshot().mode != .bitPerfectPassthrough {
            _ = await startOrReconfigurePipeline(inputSampleRateHz: inRate)
        }
    }

    /// Неблокирующая регистрация новой входной частоты дискретизации трека (`BitPerfectLogMonitor` / `CoreAudioDeviceManager` / `AudioProcessTapService`).
    /// Немедленно фиксирует актуальную целевую частоту под `stateLock` (не дожидаясь освобождения `actor` во время ~600 мс перестройки USB UAC2 PLL),
    /// коалесцируя быстрые переходы (`96.0 -> 88.2 кГц`) в единственный проход без пинг-понга `88.2 <-> 96.0 кГц`.
    public nonisolated func requestSourceSampleRateChange(_ newSampleRateHz: Double) {
        let rateInt = max(44_100, Int(newSampleRateHz.rounded()))
        let (shouldSpawnTask, needsEagerLocalClockHold): (Bool, Bool) = withStateLock {
            guard !_isLocalFilePlaybackActive else { return (false, false) }
            let rateChanged = (_sourceSampleRateHz != rateInt)
            _sourceSampleRateHz = rateInt
            guard _cachedConfig.mode != .bitPerfectPassthrough else { return (false, false) }
            if Self.isTestingEnvironment
                && !_isPipelineActive
                && _simulatedHALSwitchDelayMsForTesting <= 0
                && !_syncTapInTestingEnvironmentForTesting
                && ProcessInfo.processInfo.environment["AMR_LIVE_SMSL_VERIFY"] != "1" {
                return (false, false)
            }
            if rateChanged || !_isPipelineActive {
                _sourceRateRequestGeneration &+= 1
            }
            let needsApply = !_isPipelineActive
                || (_activeRoute.inputSampleRateHz != rateInt)
                || (_appliedSourceRateGeneration != _sourceRateRequestGeneration)
            var eagerHold = false
            if needsApply && _isPipelineActive && !_isNetworkTransportActive && _activeRoute.inputSampleRateHz != rateInt {
                let predicted = SampleRateRouter.resolveRoute(
                    inputSampleRateHz: rateInt,
                    configuration: _cachedConfig,
                    supportedDeviceSampleRates: []
                )
                if predicted.inputSampleRateHz != _activeRoute.inputSampleRateHz
                    || predicted.dopCarrierRateHz != _activeRoute.dopCarrierRateHz
                    || (predicted.effectiveMode == .sdmDoP) != (_activeRoute.effectiveMode == .sdmDoP) {
                    eagerHold = true
                }
            }
            guard needsApply, !_hasPendingRateReconfigTask else {
                return (false, eagerHold)
            }
            _hasPendingRateReconfigTask = true
            return (true, eagerHold)
        }
        if needsEagerLocalClockHold
            && !DLNADiscoveryManager.shared.hasActiveRenderer
            && Self.isWithinBoundaryTransportHoldWindow() {
            _ = acquireMusicTransportHoldForClockLockIfNeeded()
        }
        if shouldSpawnTask {
            Task {
                await self.drainPendingSourceSampleRateChanges()
            }
        }
    }

    /// Асинхронное уведомление о смене входной частоты дискретизации трека с гарантией схождения к самой свежей целевой частоте.
    public func notifySourceSampleRateChanged(_ newSampleRateHz: Double) async {
        let rateInt = max(44_100, Int(newSampleRateHz.rounded()))
        let shouldDrain: Bool = withStateLock {
            guard !_isLocalFilePlaybackActive else { return false }
            let rateChanged = (_sourceSampleRateHz != rateInt)
            _sourceSampleRateHz = rateInt
            guard _cachedConfig.mode != .bitPerfectPassthrough else { return false }
            if rateChanged || !_isPipelineActive {
                _sourceRateRequestGeneration &+= 1
            }
            return !_isPipelineActive
                || (_activeRoute.inputSampleRateHz != _sourceSampleRateHz)
                || (_appliedSourceRateGeneration != _sourceRateRequestGeneration)
        }
        guard shouldDrain else { return }
        await drainPendingSourceSampleRateChanges()
    }

    private func drainPendingSourceSampleRateChanges() async {
        defer {
            withStateLock { _hasPendingRateReconfigTask = false }
        }
        var passes = 0
        while passes < 4 {
            passes += 1
            let shouldRun: Bool = withStateLock {
                guard !_isLocalFilePlaybackActive, _cachedConfig.mode != .bitPerfectPassthrough else {
                    _hasPendingRateReconfigTask = false
                    return false
                }
                let needs = !_isPipelineActive
                    || (_activeRoute.inputSampleRateHz != _sourceSampleRateHz)
                    || (_appliedSourceRateGeneration != _sourceRateRequestGeneration)
                if !needs {
                    _hasPendingRateReconfigTask = false
                }
                return needs
            }
            guard shouldRun else { return }

            if DLNADiscoveryManager.shared.hasActiveRenderer {
                guard let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer(),
                      activeDLNA.supportsNetworkDSPEngine else {
                    return
                }
            }

            // Передаём `nil`, чтобы `startOrReconfigurePipeline` всегда считывал самую актуальную `_sourceSampleRateHz` под `stateLock`!
            let ok = await startOrReconfigurePipeline(inputSampleRateHz: nil)
            if !ok {
                return
            }

            let anyNewerPending = withStateLock {
                !_isLocalFilePlaybackActive
                    && (_appliedSourceRateGeneration != _sourceRateRequestGeneration || _activeRoute.inputSampleRateHz != _sourceSampleRateHz)
            }
            if !anyNewerPending {
                return
            }
        }
    }

    internal func beginHardwareReconfiguration() {
        isReconfiguringHardware = true
        withStateLock { _isReconfiguringHardwareFlag = true }
    }

    internal func finishHardwareReconfiguration() {
        isReconfiguringHardware = false
        let completedAt = Date()
        withStateLock {
            _isReconfiguringHardwareFlag = false
            _lastHardwareReconfigCompletedAt = completedAt
        }
        if pendingHardwareDeviceCheck {
            pendingHardwareDeviceCheck = false
            Task {
                await self.handleHardwareDeviceChange()
            }
        }
    }

    /// Обработчик уведомлений CoreAudio о смене системного устройства вывода или списка аудиоустройств.
    public func handleHardwareDeviceChange() async {
        if isReconfiguringHardware {
            pendingHardwareDeviceCheck = true
            return
        }
        let (cfg, wasActive, curDevID, isLocal, wasNet) = withStateLock {
            (_cachedConfig, _isPipelineActive, _activeOutputDeviceID, _isLocalFilePlaybackActive, _isNetworkTransportActive)
        }
        guard cfg.mode != .bitPerfectPassthrough, !isLocal else { return }
        if let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer() {
            if activeDLNA.supportsNetworkDSPEngine {
                if !wasActive || !wasNet || curDevID != 0 {
                    _ = await startOrReconfigurePipeline()
                }
            } else if wasActive {
                await suspendForDLNARouting()
            }
            return
        }

        if !DLNADiscoveryManager.shared.hasActiveRenderer && cfg.mode == .sdmDoP && cfg.dsdRate == .dsd512 {
            _ = DSPPresetManager.shared.resetToBitPerfectIfLeavingNetworkDSD512(controller: self)
            await stopPipeline(
                restartTapAfterStop: true,
                restorePreviousDeviceOutput: false,
                committingPassthroughConfig: currentConfigurationSnapshot()
            )
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            return
        }

        guard let desired = resolveTargetOutputDevice(cfg: cfg) else {
            if wasActive {
                let prevActiveUID = withStateLock { _activeOutputDeviceUID }
                let stillPluggedIn = CoreAudioDeviceManager.shared.getOutputDevices().contains(where: { $0.uid == prevActiveUID })
                NSLog("[AudioEngineController] 🔌 Целевой внешний ЦАП более не активен (stillPluggedIn=%d) — останавливаем DSP-вывод и возвращаем Passthrough", stillPluggedIn ? 1 : 0)
                await stopPipeline(restartTapAfterStop: true, restorePreviousDeviceOutput: !stillPluggedIn && !wasNet)
                RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            } else {
                AudioProcessTapService.shared.reconcileCaptureAfterRouteChange()
            }
            return
        }

        if wasActive && !wasNet && desired.id == curDevID && halManager.currentActiveDeviceID == curDevID {
            return
        }

        _ = await startOrReconfigurePipeline()
    }

    /// Освобождает локальный USB `Hog Mode` при выборе сетевого рендерера:
    /// - для `BluOS` и обычных PCM-стримеров (`<= 192 кГц`) приостанавливает DSP-движок;
    /// - для `UPnP Native DSD` эндпоинтов (`MPD + upmpdcli`, Volumio, MoOde) переключает DSP в сетевой режим (`DSD64..DSD512` / `HQ NOS PCM`).
    public func suspendForDLNARouting() async {
        let (cfg, wasActive, isLocal, wasNet, prevUID) = withStateLock {
            (_cachedConfig, _isPipelineActive, _isLocalFilePlaybackActive, _isNetworkTransportActive, _activeOutputDeviceUID)
        }
        if let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer(),
           activeDLNA.supportsNetworkDSPEngine,
           !isLocal,
           cfg.mode != .bitPerfectPassthrough {
            _ = await startOrReconfigurePipeline()
            return
        }

        guard wasActive else { return }
        beginHardwareReconfiguration()
        defer {
            finishHardwareReconfiguration()
            scheduleReleaseMusicTransportHoldAfterClockLockIfNeeded()
        }

        stopWorkerThreadOnly()
        setSilentStandby(false)
        resetSDMCarryOver()
        halManager.stopAndReleaseDevice()
        if !wasNet && !prevUID.hasPrefix("dlna:") {
            AMRHiResBridgeManager.shared.disengageFromHogDSP(
                preferredRestoreUID: prevUID,
                applySwitchToPreferredEvenIfNotOnBridge: false
            )
        }
        clearCaptureRingBufferFromConsumerSafely()
        outputRingBuffer.reset()
        networkStreamLock.withLock {
            for sub in networkStreamSubscribers.values {
                sub.resetAccumulators()
            }
        }

        withStateLock {
            _isPipelineActive = false
            _isNetworkTransportActive = false
            _isStartingDSPPipelinePass = false
            _isPreBoundTapCaptureOpen = false
            _isRejectingTapInputDuringBridgeSwitch = false
            _pendingOutputDeviceID = 0
            _activeOutputDeviceID = 0
            _activeOutputDeviceUID = ""
            _activeOutputDeviceName = ""
            _pinnedAutoDeviceUID = nil
            _appliedSourceRateGeneration = _sourceRateRequestGeneration
        }
        refreshTelemetrySnapshot()
        if !isLocal {
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
        }
        NSLog("[AudioEngineController] 🌐 Локальный HAL вывод приостановлен на время активного PCM DLNA рендерера.")
    }

    /// Вызывается при явном выборе локального CoreAudio-устройства пользователем в PWA или Настройках macOS.
    public func handleUserSelectedLocalDevice(id: AudioDeviceID) async {
        let cfg = currentConfigurationSnapshot()
        if !DLNADiscoveryManager.shared.hasActiveRenderer && cfg.mode == .sdmDoP && cfg.dsdRate == .dsd512 {
            _ = DSPPresetManager.shared.resetToBitPerfectIfLeavingNetworkDSD512(controller: self)
            await stopPipeline(
                restartTapAfterStop: true,
                restorePreviousDeviceOutput: false,
                committingPassthroughConfig: currentConfigurationSnapshot()
            )
            _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: id)
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            return
        }
        guard cfg.mode != .bitPerfectPassthrough else {
            _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: id)
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            return
        }

        let devices = CoreAudioDeviceManager.shared.getOutputDevices()
        guard let chosen = devices.first(where: { $0.id == id }) else { return }

        if !isDeviceEligible(chosen, for: cfg.mode) {
            await stopPipeline(restartTapAfterStop: true, restorePreviousDeviceOutput: false)
            _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: chosen.id)
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            return
        }

        var updatedCfg = cfg
        if updatedCfg.targetDeviceUID != nil {
            updatedCfg.targetDeviceUID = chosen.uid
            Self.persistConfiguration(updatedCfg)
        }
        withStateLock {
            _cachedConfig = updatedCfg
            _pinnedAutoDeviceUID = chosen.uid
        }
        _ = await startOrReconfigurePipeline()
    }

    /// Сериализует регистрацию нового HTTP UPnP подписчика строго после завершения любой активной перенастройки конвейера на акторе,
    /// исключая попадание хвоста предыдущей сетки частот (`44.1k <-> 48k/96k/192k`) в начало нового `.dff`/`.dsf`/`.wav` потока.
    public func ensureNetworkPipelineReady(
        inputSampleRateHz: Int,
        expectedOutputRateHz: Int? = nil
    ) async {
        let targetRate = max(44_100, inputSampleRateHz)
        let effectiveTargetRate = Self.isTestingEnvironment
            ? targetRate
            : AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: targetRate)
        let expectedRendererName = DLNADiscoveryManager.shared.getActiveRenderer()?.friendlyName
        let alreadyReady = withStateLock {
            let inputMatches = _isPipelineActive && _isNetworkTransportActive && _activeRoute.inputSampleRateHz == effectiveTargetRate
            let outMatches = (expectedOutputRateHz == nil) || (_activeRoute.targetModulatorRateHz == expectedOutputRateHz)
            let devMatches = (expectedRendererName == nil) || (_activeOutputDeviceName == expectedRendererName)
            return inputMatches && outMatches && devMatches
        }
        if !alreadyReady {
            _ = await startOrReconfigurePipeline(inputSampleRateHz: targetRate)
        }
    }

    /// Запускает или перенастраивает конвейер DSP и физический вывод `HALDeviceManager`.
    @discardableResult
    public func startOrReconfigurePipeline(inputSampleRateHz: Int? = nil) async -> Bool {
        let cfg = currentConfigurationSnapshot()
        guard cfg.mode != .bitPerfectPassthrough else {
            await stopPipeline()
            return true
        }
        let resolvedInputRateHz: Int? = {
            if let explicit = inputSampleRateHz { return explicit }
            let (isActiveNow, isLocalNow, storedRate) = withStateLock {
                (_isPipelineActive, _isLocalFilePlaybackActive, _sourceSampleRateHz)
            }
            guard !isActiveNow && !isLocalNow else { return nil }
            return Self.resolveLiveActiveTrackSampleRateHz(fallbackRateHz: storedRate)
        }()
        if !withStateLock({ _isLocalFilePlaybackActive }) && DLNADiscoveryManager.shared.hasActiveRenderer {
            guard let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer() else {
                await suspendForDLNARouting()
                return true
            }
            if !activeDLNA.supportsNetworkDSPEngine {
                await suspendForDLNARouting()
                return true
            }
            return await startOrReconfigureNetworkUPnPPipeline(renderer: activeDLNA, cfg: cfg, inputSampleRateHz: resolvedInputRateHz)
        }

        beginHardwareReconfiguration()
        defer {
            finishHardwareReconfiguration()
            scheduleReleaseMusicTransportHoldAfterClockLockIfNeeded()
        }

        for coalescePass in 1...4 {
            let outcome = configureLocalHALPipelinePass(
                cfg: cfg,
                explicitInputRate: (coalescePass == 1) ? resolvedInputRateHz : nil,
                allowCoalesceRetry: coalescePass < 4
            )
            switch outcome {
            case .activated:
                return true
            case .failed:
                return false
            case .supersededByNewerRate:
                continue
            }
        }
        return false
    }

    private enum PipelinePassOutcome {
        case activated
        case supersededByNewerRate
        case failed
    }

    private func configureLocalHALPipelinePass(
        cfg: EngineConfiguration,
        explicitInputRate: Int?,
        allowCoalesceRetry: Bool
    ) -> PipelinePassOutcome {
        let (requestedInRate, requestGen, isLocal, wasPipelineActive, prevActiveDevID, prevRoute, simDelayMs, syncTapInTest) = withStateLock {
            () -> (Int, UInt64, Bool, Bool, AudioDeviceID, SampleRateRouteDecision, Int, Bool) in
            if let explicit = explicitInputRate {
                let clamped = max(44_100, explicit)
                if _sourceSampleRateHz != clamped {
                    _sourceSampleRateHz = clamped
                    _sourceRateRequestGeneration &+= 1
                }
            }
            return (
                max(44_100, _sourceSampleRateHz),
                _sourceRateRequestGeneration,
                _isLocalFilePlaybackActive,
                _isPipelineActive,
                _activeOutputDeviceID,
                _activeRoute,
                _simulatedHALSwitchDelayMsForTesting,
                _syncTapInTestingEnvironmentForTesting
            )
        }

        guard let targetDevice = resolveTargetOutputDevice(cfg: cfg) else {
            NSLog("[AudioEngineController] ⚠️ Не найдено подходящее выходное аудиоустройство (DoP >= 176.4 кГц) для DSP движка")
            stopWorkerThreadOnly()
            resetSDMCarryOver()
            halManager.stopAndReleaseDevice()
            AMRHiResBridgeManager.shared.disengageFromHogDSP()
            withStateLock {
                _isPipelineActive = false
                _isNetworkTransportActive = false
                _isStartingDSPPipelinePass = false
                _isPreBoundTapCaptureOpen = false
                _isRejectingTapInputDuringBridgeSwitch = false
                _pendingOutputDeviceID = 0
                _activeOutputDeviceID = 0
                _activeOutputDeviceUID = ""
                _activeOutputDeviceName = ""
            }
            refreshTelemetrySnapshot()
            if !isLocal {
                AudioProcessTapService.shared.reconcileCaptureAfterRouteChange(afterDelaySeconds: 0.05)
                RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            }
            return .failed
        }
        let devID = targetDevice.id
        withStateLock {
            _isStartingDSPPipelinePass = !isLocal && (cfg.mode != .bitPerfectPassthrough)
            _pendingOutputDeviceID = devID
        }

        var inRate = requestedInRate
        if !isLocal {
            let effectiveTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(
                forRequestedRate: requestedInRate,
                explicitHoggedDeviceID: devID,
                explicitHoggedDeviceUID: targetDevice.uid,
                allowEngagingVirtualBridge: false
            )
            if effectiveTapRate >= 44_100 && effectiveTapRate != requestedInRate {
                NSLog(
                    "[AudioEngineController] ℹ️ Clamping DSP source rate %d -> %d Hz to match active host tap clock (install AMR Hi-Res Virtual Transport for 176.4/192 kHz 1:1 capture)",
                    requestedInRate,
                    effectiveTapRate
                )
                inRate = effectiveTapRate
                withStateLock {
                    if _sourceRateRequestGeneration == requestGen {
                        _sourceSampleRateHz = effectiveTapRate
                    }
                }
            }
        }

        let supportedRates = halManager.supportedSampleRates(deviceID: devID)
        let buildRouteForInputRate: (Int) -> SampleRateRouteDecision = { [localFileSource] rateHz in
            if isLocal && localFileSource.isNativeDSD {
                let dsdClock = localFileSource.sampleRateHz
                let is48k = (dsdClock % 48_000 == 0)
                let grid: BaseClockGrid = is48k ? .grid48k : .grid44k1
                let multRaw = max(64, dsdClock / grid.rawValue)
                let mult = DSDRateMultiplier(rawValue: multRaw) ?? .dsd64
                return SampleRateRouteDecision(
                    effectiveMode: .sdmDoP,
                    inputSampleRateHz: dsdClock,
                    baseGrid: grid,
                    dsdMultiplier: mult,
                    targetModulatorRateHz: dsdClock,
                    dopCarrierRateHz: dsdClock / 16,
                    usesASRC: false,
                    usesDXDBypass: true
                )
            }
            return SampleRateRouter.resolveRoute(
                inputSampleRateHz: rateHz,
                configuration: cfg,
                supportedDeviceSampleRates: supportedRates
            )
        }
        var route = buildRouteForInputRate(inRate)

        let existingFmt = halManager.currentNegotiatedFormat
        var canKeepHALOpen = (halManager.currentActiveDeviceID == devID)
            && (existingFmt?.sampleRateHz == route.dopCarrierRateHz)
            && ((existingFmt?.dsdMultiplier != nil) == (route.effectiveMode == .sdmDoP))
            && (existingFmt?.isHogModeLocked == cfg.hogModeEnabled)

        let isBoundaryHoldWindow = !isLocal && Self.isWithinBoundaryTransportHoldWindow()
        var isMigratingOffPhysicalDAC = false
        var needsBridgeSwitchOrRateChange = false
        var canPreserveExistingBridgeTap = false
        var bridgeSwitchStartNs: UInt64 = 0
        if !isLocal && !Self.isTestingEnvironment {
            let curDefID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
            let curDefRate = (curDefID != 0) ? HALDeviceManager.nominalSampleRate(deviceID: curDefID) : 0.0
            isMigratingOffPhysicalDAC = (curDefID == 0 || curDefID == devID)
            needsBridgeSwitchOrRateChange = (isMigratingOffPhysicalDAC || abs(curDefRate - Double(inRate)) >= 1.0)
            canPreserveExistingBridgeTap = wasPipelineActive
                && (prevActiveDevID == devID)
                && !needsBridgeSwitchOrRateChange
                && AudioProcessTapService.shared.isHealthyActiveMutedDSPTap(atSampleRate: inRate)
        }

        let shouldHoldTransportForReconfig = !wasPipelineActive
            || isMigratingOffPhysicalDAC
            || isBoundaryHoldWindow
        if !isLocal
            && !Self.isTestingEnvironment
            && shouldHoldTransportForReconfig
            && (needsBridgeSwitchOrRateChange || (!canKeepHALOpen && !canPreserveExistingBridgeTap)) {
            _ = acquireMusicTransportHoldForClockLockIfNeeded()
        }
        if !isLocal && !canPreserveExistingBridgeTap {
            withStateLock {
                _isRejectingTapInputDuringBridgeSwitch = true
                _isPreBoundTapCaptureOpen = false
            }
        }

        // Останавливаем рабочий поток ДО отсоединения Process Tap и блокирующего реклока AMRHiResBridge (~145 мс),
        // чтобы при `canKeepHALOpen == true` плавно увести остаток аудио в `0.0` (fade-out + разряд 7 интеграторов SDM)
        // и создать непрерывную подушку DoP/PCM без underrun и без ступенчатого щелчка!
        stopWorkerThreadOnly()
        if wasPipelineActive && canKeepHALOpen {
            let hitlessCushionMs = needsBridgeSwitchOrRateChange
                ? (shouldHoldTransportForReconfig ? 260 : 140)
                : 80
            bridgeHitlessTransitionTailAndCushion(
                prevRoute: prevRoute,
                cfg: cfg,
                isLocalNativeDSD: isLocal && localFileSource.isNativeDSD,
                minimumCushionMs: hitlessCushionMs
            )
        }

        if !isLocal && !Self.isTestingEnvironment {
            // Detach Process Tap / Aggregate ONLY when changing AMRHiResBridge nominal clock, switching physical DACs,
            // or engaging from Passthrough. On an in-place `DoP <-> NOS` switch at the same source rate (`canPreserveExistingBridgeTap`),
            // keep the already-locked `.muted` tap running undisturbed on `AMRHiResBridge` so `Music.app` never resets `FigAudioQueue`!
            if !canPreserveExistingBridgeTap
                && (!wasPipelineActive
                    || (prevActiveDevID != 0 && prevActiveDevID != devID)
                    || needsBridgeSwitchOrRateChange
                    || !canKeepHALOpen) {
                AudioProcessTapService.shared.suspendForHardwareTeardownSync()
            }
            bridgeSwitchStartNs = DispatchTime.now().uptimeNanoseconds
            _ = AMRHiResBridgeManager.shared.engageForHogDSP(
                hoggedDeviceID: devID,
                hoggedDeviceUID: targetDevice.uid,
                targetSampleRateHz: inRate
            )
            let postEngageTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(
                forRequestedRate: inRate,
                explicitHoggedDeviceID: devID,
                explicitHoggedDeviceUID: targetDevice.uid,
                allowEngagingVirtualBridge: false
            )
            if postEngageTapRate >= 44_100 && postEngageTapRate != inRate {
                inRate = postEngageTapRate
                withStateLock {
                    if _sourceRateRequestGeneration == requestGen {
                        _sourceSampleRateHz = postEngageTapRate
                    }
                }
                route = buildRouteForInputRate(inRate)
                canKeepHALOpen = (halManager.currentActiveDeviceID == devID)
                    && (existingFmt?.sampleRateHz == route.dopCarrierRateHz)
                    && ((existingFmt?.dsdMultiplier != nil) == (route.effectiveMode == .sdmDoP))
                    && (existingFmt?.isHogModeLocked == cfg.hogModeEnabled)
                if canPreserveExistingBridgeTap {
                    canPreserveExistingBridgeTap = false
                    AudioProcessTapService.shared.suspendForHardwareTeardownSync()
                }
                if !canKeepHALOpen && shouldHoldTransportForReconfig {
                    _ = acquireMusicTransportHoldForClockLockIfNeeded()
                }
            }
        }

        setSilentStandby(false)
        resetSDMCarryOver()
        clearCaptureRingBufferFromConsumerSafely()

        MasteringRestorationService.shared.dspEngineProcessor.resetState()
        RoomAcousticService.shared.dspEngineProcessor.resetState()
        LateNightDRCService.shared.dspEngineProcessor.resetState()
        headroomISP.headroomDB = cfg.headroomDB
        headroomISP.ispProtectionEnabled = cfg.ispProtectionEnabled
        headroomISP.reset()

        amxOversampler.phaseMode = cfg.phaseMode
        amxOversampler.reset()
        metalOversampler.phaseMode = cfg.phaseMode
        metalOversampler.reset()

        nosZOHCompensator.reset()
        nosTruePeakLimiter.updateSampleRate(route.targetModulatorRateHz)
        nosTruePeakLimiter.reset()
        nosQuantizerL.mode = cfg.nosDitherMode
        nosQuantizerR.mode = cfg.nosDitherMode
        nosQuantizerL.sampleRateHz = route.targetModulatorRateHz
        nosQuantizerR.sampleRateHz = route.targetModulatorRateHz
        nosQuantizerL.targetBits = cfg.nosDitherMode.preferredLadderBits
        nosQuantizerR.targetBits = cfg.nosDitherMode.preferredLadderBits
        nosQuantizerL.reset()
        nosQuantizerR.reset()

        sdmExecutor.updateConfiguration(
            profile: cfg.profile,
            rate: route.dsdMultiplier,
            grid: route.baseGrid,
            trellisOrder: cfg.trellisOrder,
            isiRegularizerEnabled: cfg.isiRegularizerEnabled,
            resetStates: true
        )

        // Pre-bind stream-scoped, clock-anchored `.muted` Process Tap onto `AMRHiResBridge` IMMEDIATELY after
        // `AMRHiResBridge` locks to `inRate` and BEFORE `halManager.startOutput` spends `600..950 ms` switching the
        // physical USB DAC UAC2 PLL (`705.6 <-> 768.0 kHz`).
        // This guarantees `Music.app`'s `AQMEIO_HAL` NEVER starts onto an un-tapped bridge during manual `Next`
        // (`Judgement 44.1 -> WINNER 96.0`), while `setSilentStandby(true)` filters idle zeros and buffers clean non-zero
        // intro samples from sample `0`.
        if !isLocal {
            setSilentStandby(!canPreserveExistingBridgeTap)
            withStateLock {
                _isRejectingTapInputDuringBridgeSwitch = false
                _isPreBoundTapCaptureOpen = true
            }
            if !Self.isTestingEnvironment {
                if needsBridgeSwitchOrRateChange && bridgeSwitchStartNs > 0 {
                    let elapsedUs = (DispatchTime.now().uptimeNanoseconds &- bridgeSwitchStartNs) / 1_000
                    if elapsedUs < 20_000 {
                        usleep(useconds_t(20_000 - elapsedUs))
                    }
                }
                RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
                BitPerfectLogMonitor.shared.start()
                AudioProcessTapService.shared.bindCaptureForActiveDSPEngineSync(sampleRate: inRate)
            } else if syncTapInTest {
                AudioProcessTapService.shared.bindCaptureForActiveDSPEngineSync(sampleRate: inRate)
            }
        }

        if canKeepHALOpen {
            // When `Music.app` transport was NOT paused (`!shouldHoldTransportForReconfig`), `AMRHiResBridge` and
            // `Process Tap` are already bound above and live audio arrives on the next ~10.7 ms tap quantum; keep a
            // ~50 ms post-bind cushion (safely above the 18 ms `minIdleFrames` floor across 10.7–21.3 ms tap callbacks)
            // instead of injecting 100–150 ms of extra mid-track silence.
            let targetCushionFrames = shouldHoldTransportForReconfig
                ? max(8_192, (route.dopCarrierRateHz * 3) / 20)
                : max(8_192, route.dopCarrierRateHz / 20)
            let currentFrames = outputRingBuffer.availableToRead / 2
            if currentFrames < targetCushionFrames {
                prefillOutputSilence(route: route, frames: targetCushionFrames - currentFrames)
            }
        } else {
            if halManager.currentActiveDeviceID != 0 && halManager.currentActiveDeviceID != devID {
                halManager.stopAndReleaseDevice()
            } else {
                halManager.stopIOProcPreservingHogMode(
                    preparingForPCMTransition: route.effectiveMode != .sdmDoP,
                    nextSampleRateHz: route.dopCarrierRateHz
                )
            }
            outputRingBuffer.reset()
            dopPackerState.reset()

            // 220-мс стартовая подушка цифровых нулей `0x00000000` на сверхвысоких частотах `HQ NOS PCM` (`>= 352.8 кГц`,
            // `150 мс` для остальных режимов/частот), чтобы ЦАП (`AK4493S` `ACKS` + soft-demute после `SET_INTERFACE(1, 1)`)
            // полностью завершил выход из mute на чистых нулях до прихода первого сэмпла трека.
            let prefillFrames: Int = (route.effectiveMode == .hqNOSPCM && route.dopCarrierRateHz >= 352_800)
                ? max(16_384, (route.dopCarrierRateHz * 11) / 50)
                : max(16_384, (route.dopCarrierRateHz * 3) / 20)
            prefillOutputSilence(route: route, frames: prefillFrames)

            var negotiated = halManager.startOutput(
                deviceID: devID,
                sampleRateHz: route.dopCarrierRateHz,
                isDoPMode: (route.effectiveMode == .sdmDoP),
                dsdMultiplier: (route.effectiveMode == .sdmDoP) ? route.dsdMultiplier : nil,
                enableHogMode: cfg.hogModeEnabled,
                ringBuffer: outputRingBuffer
            )

            if negotiated == nil && route.effectiveMode == .sdmDoP && !(isLocal && localFileSource.isNativeDSD) {
                let fallbackMultipliers: [DSDRateMultiplier] = [.dsd128, .dsd64].filter { $0.rawValue < route.dsdMultiplier.rawValue }
                for fallbackDSD in fallbackMultipliers {
                    var fallbackCfg = cfg
                    fallbackCfg.dsdRate = fallbackDSD
                    let fallbackRoute = SampleRateRouter.resolveRoute(
                        inputSampleRateHz: inRate,
                        configuration: fallbackCfg,
                        supportedDeviceSampleRates: supportedRates
                    )
                    guard fallbackRoute.effectiveMode == .sdmDoP else { continue }
                    outputRingBuffer.reset()
                    dopPackerState.reset()
                    prefillOutputSilence(route: fallbackRoute, frames: max(8_192, (fallbackRoute.dopCarrierRateHz * 3) / 20))
                    if let okFmt = halManager.startOutput(
                        deviceID: devID,
                        sampleRateHz: fallbackRoute.dopCarrierRateHz,
                        isDoPMode: true,
                        dsdMultiplier: fallbackRoute.dsdMultiplier,
                        enableHogMode: cfg.hogModeEnabled,
                        ringBuffer: outputRingBuffer
                    ) {
                        NSLog("[AudioEngineController] ⚠️ Автопонижение DoP несущей %d -> %d Гц (DSD%d)",
                              route.dopCarrierRateHz, fallbackRoute.dopCarrierRateHz, fallbackRoute.dsdMultiplier.rawValue)
                        route = fallbackRoute
                        sdmExecutor.updateConfiguration(
                            profile: cfg.profile,
                            rate: route.dsdMultiplier,
                            grid: route.baseGrid,
                            trellisOrder: cfg.trellisOrder,
                            isiRegularizerEnabled: cfg.isiRegularizerEnabled,
                            resetStates: true
                        )
                        negotiated = okFmt
                        break
                    }
                }
            } else if negotiated == nil && route.effectiveMode == .hqNOSPCM {
                let gridCandidates = (route.baseGrid == .grid48k)
                    ? [384_000, 192_000]
                    : [352_800, 176_400]
                for fallbackPCMHz in gridCandidates where fallbackPCMHz < route.dopCarrierRateHz {
                    if !supportedRates.isEmpty && !supportedRates.contains(where: { abs($0 - Double(fallbackPCMHz)) < 1.0 }) {
                        continue
                    }
                    let fallbackRoute = SampleRateRouteDecision(
                        effectiveMode: .hqNOSPCM,
                        inputSampleRateHz: route.inputSampleRateHz,
                        baseGrid: route.baseGrid,
                        dsdMultiplier: route.dsdMultiplier,
                        targetModulatorRateHz: fallbackPCMHz,
                        dopCarrierRateHz: fallbackPCMHz,
                        usesASRC: route.usesASRC,
                        usesDXDBypass: route.usesDXDBypass
                    )
                    outputRingBuffer.reset()
                    prefillOutputSilence(route: fallbackRoute, frames: max(8_192, (fallbackRoute.dopCarrierRateHz * 3) / 20))
                    if let okFmt = halManager.startOutput(
                        deviceID: devID,
                        sampleRateHz: fallbackRoute.dopCarrierRateHz,
                        isDoPMode: false,
                        dsdMultiplier: nil,
                        enableHogMode: cfg.hogModeEnabled,
                        ringBuffer: outputRingBuffer
                    ) {
                        NSLog("[AudioEngineController] ⚠️ Автопонижение HQ NOS PCM частоты %d -> %d Гц",
                              route.dopCarrierRateHz, fallbackRoute.dopCarrierRateHz)
                        route = fallbackRoute
                        nosTruePeakLimiter.updateSampleRate(fallbackRoute.targetModulatorRateHz)
                        nosTruePeakLimiter.reset()
                        nosQuantizerL.sampleRateHz = fallbackRoute.targetModulatorRateHz
                        nosQuantizerR.sampleRateHz = fallbackRoute.targetModulatorRateHz
                        nosQuantizerL.reset()
                        nosQuantizerR.reset()
                        negotiated = okFmt
                        break
                    }
                }
            }

            guard negotiated != nil else {
                NSLog("[AudioEngineController] ❌ Не удалось запустить HAL вывод на частоте %d Гц", route.dopCarrierRateHz)
                setSilentStandby(false)
                withStateLock {
                    _isPipelineActive = false
                    _isStartingDSPPipelinePass = false
                    _isPreBoundTapCaptureOpen = false
                    _isRejectingTapInputDuringBridgeSwitch = false
                    _pendingOutputDeviceID = 0
                    _activeOutputDeviceID = 0
                    _activeOutputDeviceUID = ""
                    _activeOutputDeviceName = ""
                }
                if !isLocal && !Self.isTestingEnvironment {
                    AudioProcessTapService.shared.suspendForHardwareTeardownSync()
                }
                halManager.stopAndReleaseDevice()
                if !isLocal {
                    AMRHiResBridgeManager.shared.disengageFromHogDSP()
                }
                refreshTelemetrySnapshot()
                if !isLocal {
                    AudioProcessTapService.shared.reconcileCaptureAfterRouteChange(afterDelaySeconds: 0.05)
                    RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
                }
                return .failed
            }
        }

        if simDelayMs > 0 {
            usleep(useconds_t(simDelayMs * 1_000))
        }

        let isTrackStartWindow = Self.isWithinTrackStartIntroPreservationWindow()
        let hasBufferedIntro = !isLocal && !canPreserveExistingBridgeTap && isTrackStartWindow && (captureRingBuffer.availableFramesToRead > 0)
        fadeEnvelope.triggerFadeIn(
            sampleRate: Double(inRate),
            durationMs: hasBufferedIntro ? 5.0 : (canKeepHALOpen ? 15.0 : 20.0)
        )

        let decision = withStateLock { () -> (superseded: Bool, startGen: UInt64, newerRate: Int) in
            _reconfigurationHistoryForTesting.append(inRate)
            if !isLocal
                && allowCoalesceRetry
                && _sourceRateRequestGeneration != requestGen
                && _sourceSampleRateHz != requestedInRate
                && _sourceSampleRateHz != inRate {
                _isPreBoundTapCaptureOpen = false
                _isRejectingTapInputDuringBridgeSwitch = true
                return (true, _liveParamGeneration, _sourceSampleRateHz)
            }
            _activeRoute = route
            _isPipelineActive = true
            _isNetworkTransportActive = false
            _isStartingDSPPipelinePass = false
            _isPreBoundTapCaptureOpen = false
            _isRejectingTapInputDuringBridgeSwitch = false
            _pendingOutputDeviceID = 0
            _activeOutputDeviceID = devID
            _activeOutputDeviceUID = targetDevice.uid
            _activeOutputDeviceName = targetDevice.name
            _appliedSourceRateGeneration = requestGen
            return (false, _liveParamGeneration, inRate)
        }

        if decision.superseded {
            NSLog(
                "[AudioEngineController] 🔄 Coalescing superseded HAL rate (%d Hz -> %d Hz arrived during DAC PLL lock)",
                inRate,
                decision.newerRate
            )
            return .supersededByNewerRate
        }

        if !isLocal {
            if canPreserveExistingBridgeTap {
                // При live-переключении `DoP <-> NOS` посреди одного трека (`canPreserveExistingBridgeTap == true`)
                // сбрасываем ~650 мс накопленного середины трека, чтобы не возникало отставания от UI playhead.
                clearCaptureRingBufferFromConsumerSafely()
            } else if !isTrackStartWindow {
                // При ручном переключении пресета/ЦАП посреди играющего трека (`>= 3.0 с`) подрезаем хвост до `<= 250 мс`.
                // На старте трека (`isTrackStartWindow == true`, например `Judgement -> WINNER`) сохраняем `100%` ненулевых
                // сэмплов интро от сэмпла `0`, накопленных в `captureRingBuffer` во время реклока USB ЦАП (`0.00 с` потери начала)!
                _ = captureRingBuffer.trimToLatestFramesForConsumer(maxFramesToKeep: max(4_096, inRate / 4))
            }
        }
        spawnWorkerThread(initialGeneration: decision.startGen)
        refreshTelemetrySnapshot()

        if route.effectiveMode == .hqNOSPCM {
            let hwBits = halManager.negotiatedPhysicalFormat?.physicalWireBitDepth ?? 24
            let ladderBits = NOSPCMDitherQuantizer.resolveEffectiveLadderBits(
                mode: cfg.nosDitherMode,
                negotiatedHardwareBits: hwBits
            )
            NSLog(
                "[AudioEngineController] 🚀 DSP Engine active: dev='%@' (%u), mode=%@, in=%dHz -> out=%dHz (shaper=%@, ladder=%d-bit, zoh=%d, hog=%d, int=%d, hitless=%d)",
                targetDevice.name,
                devID,
                route.effectiveMode.rawValue,
                inRate,
                route.targetModulatorRateHz,
                cfg.nosDitherMode.shortBadgeName,
                ladderBits,
                cfg.zohCompensationEnabled ? 1 : 0,
                halManager.isHogModeLocked ? 1 : 0,
                (halManager.negotiatedPhysicalFormat?.isIntegerMode ?? false) ? 1 : 0,
                canKeepHALOpen ? 1 : 0
            )
        } else {
            NSLog(
                "[AudioEngineController] 🚀 DSP Engine active: dev='%@' (%u), mode=%@, in=%dHz -> out=%dHz (DoP carrier=%dHz, profile=%@, trellis=M%d, hog=%d, int=%d, hitless=%d)",
                targetDevice.name,
                devID,
                route.effectiveMode.rawValue,
                inRate,
                route.targetModulatorRateHz,
                route.dopCarrierRateHz,
                cfg.profile.displayName,
                cfg.trellisOrder.rawValue,
                halManager.isHogModeLocked ? 1 : 0,
                (halManager.negotiatedPhysicalFormat?.isIntegerMode ?? false) ? 1 : 0,
                canKeepHALOpen ? 1 : 0
            )
        }
        return .activated
    }

    /// Запускает сетевой конвейер `UPnP Native DSD (.dff / .dsf, DSD64..DSD512)` или `UPnP HQ NOS PCM (176.4..768 кГц)`
    /// без захвата локального USB ЦАП в `Hog Mode`.
    private func startOrReconfigureNetworkUPnPPipeline(
        renderer: DiscoveredDLNARenderer,
        cfg: EngineConfiguration,
        inputSampleRateHz: Int?
    ) async -> Bool {
        beginHardwareReconfiguration()
        defer {
            finishHardwareReconfiguration()
            scheduleReleaseMusicTransportHoldAfterClockLockIfNeeded()
        }

        for coalescePass in 1...4 {
            let outcome = configureNetworkUPnPPipelinePass(
                renderer: renderer,
                cfg: cfg,
                explicitInputRate: (coalescePass == 1) ? inputSampleRateHz : nil,
                allowCoalesceRetry: coalescePass < 4
            )
            switch outcome {
            case .activated:
                return true
            case .failed:
                return false
            case .supersededByNewerRate:
                continue
            }
        }
        return false
    }

    private func configureNetworkUPnPPipelinePass(
        renderer: DiscoveredDLNARenderer,
        cfg: EngineConfiguration,
        explicitInputRate: Int?,
        allowCoalesceRetry: Bool
    ) -> PipelinePassOutcome {
        let (requestedInRate, requestGen, prevWasNet, prevUID, simDelayMs, syncTapInTest) = withStateLock {
            () -> (Int, UInt64, Bool, String, Int, Bool) in
            if let explicit = explicitInputRate {
                let clamped = max(44_100, explicit)
                if _sourceSampleRateHz != clamped {
                    _sourceSampleRateHz = clamped
                    _sourceRateRequestGeneration &+= 1
                }
            }
            _isStartingDSPPipelinePass = true
            _isRejectingTapInputDuringBridgeSwitch = true
            _isPreBoundTapCaptureOpen = false
            _pendingOutputDeviceID = 0
            return (
                max(44_100, _sourceSampleRateHz),
                _sourceRateRequestGeneration,
                _isNetworkTransportActive,
                _activeOutputDeviceUID,
                _simulatedHALSwitchDelayMsForTesting,
                _syncTapInTestingEnvironmentForTesting
            )
        }

        stopWorkerThreadOnly()
        setSilentStandby(false)
        resetSDMCarryOver()
        if !Self.isTestingEnvironment && !prevWasNet {
            AudioProcessTapService.shared.suspendForHardwareTeardownSync()
        }
        halManager.stopAndReleaseDevice()
        if !prevWasNet && !prevUID.isEmpty && !prevUID.hasPrefix("dlna:") {
            AMRHiResBridgeManager.shared.disengageFromHogDSP(
                preferredRestoreUID: prevUID,
                applySwitchToPreferredEvenIfNotOnBridge: false
            )
        }

        var inRate = requestedInRate
        if !Self.isTestingEnvironment {
            _ = AMRHiResBridgeManager.shared.engageForDLNAIfNeeded(targetSampleRateHz: requestedInRate)
        }
        let effectiveTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: requestedInRate)
        if effectiveTapRate >= 44_100 && effectiveTapRate != requestedInRate {
            inRate = effectiveTapRate
            withStateLock {
                if _sourceRateRequestGeneration == requestGen {
                    _sourceSampleRateHz = effectiveTapRate
                }
            }
        }

        let sdmInfo = renderer.isSDMLink ? renderer.sdmLink : nil
        let maxDSD = renderer.effectiveMaxDSDRate
        let maxDSDMult: DSDRateMultiplier? = {
            if maxDSD >= 512 { return .dsd512 }
            if maxDSD >= 256 { return .dsd256 }
            if maxDSD >= 128 { return .dsd128 }
            if maxDSD >= 64  { return .dsd64 }
            return nil
        }()
        var effectiveNetCfg = cfg
        if effectiveNetCfg.mode == .sdmDoP && maxDSD == 0 {
            effectiveNetCfg.mode = renderer.supportsHiResNOS ? .hqNOSPCM : .bitPerfectPassthrough
        }
        if effectiveNetCfg.mode == .hqNOSPCM && renderer.effectiveMaxPCMRateHz >= 44_100 {
            effectiveNetCfg.maxNOSPCMRateHz = min(effectiveNetCfg.maxNOSPCMRateHz, renderer.effectiveMaxPCMRateHz)
        }
        let route = SampleRateRouter.resolveRoute(
            inputSampleRateHz: inRate,
            configuration: effectiveNetCfg,
            supportedDeviceSampleRates: sdmInfo?.supportedPCMSampleRates ?? [],
            allowDSD512: maxDSD >= 512,
            isNativeDSDTransport: maxDSD > 0 && (sdmInfo?.supportsNative1BitDSD ?? renderer.supportsNativeDSD),
            maxNativeDSDMultiplier: maxDSDMult
        )

        clearCaptureRingBufferFromConsumerSafely()
        outputRingBuffer.reset()
        dopPackerState.reset()
        networkStreamLock.withLock {
            for sub in networkStreamSubscribers.values {
                sub.resetAccumulators()
            }
        }

        MasteringRestorationService.shared.dspEngineProcessor.resetState()
        RoomAcousticService.shared.dspEngineProcessor.resetState()
        LateNightDRCService.shared.dspEngineProcessor.resetState()
        headroomISP.headroomDB = cfg.headroomDB
        headroomISP.ispProtectionEnabled = cfg.ispProtectionEnabled
        headroomISP.reset()

        amxOversampler.phaseMode = cfg.phaseMode
        amxOversampler.reset()
        metalOversampler.phaseMode = cfg.phaseMode
        metalOversampler.reset()

        nosZOHCompensator.reset()
        nosTruePeakLimiter.updateSampleRate(route.targetModulatorRateHz)
        nosTruePeakLimiter.reset()
        nosQuantizerL.mode = cfg.nosDitherMode
        nosQuantizerR.mode = cfg.nosDitherMode
        nosQuantizerL.sampleRateHz = route.targetModulatorRateHz
        nosQuantizerR.sampleRateHz = route.targetModulatorRateHz
        nosQuantizerL.targetBits = cfg.nosDitherMode.preferredLadderBits
        nosQuantizerR.targetBits = cfg.nosDitherMode.preferredLadderBits
        nosQuantizerL.reset()
        nosQuantizerR.reset()

        sdmExecutor.updateConfiguration(
            profile: cfg.profile,
            rate: route.dsdMultiplier,
            grid: route.baseGrid,
            trellisOrder: cfg.trellisOrder,
            isiRegularizerEnabled: cfg.isiRegularizerEnabled,
            resetStates: true
        )

        // Pre-bind stream-scoped, clock-anchored `.muted` Process Tap onto `AMRHiResBridge` immediately after
        // `engageForDLNAIfNeeded` locks `AMRHiResBridge` to `inRate`, before network transport setup completes.
        setSilentStandby(true)
        withStateLock {
            _isRejectingTapInputDuringBridgeSwitch = false
            _isPreBoundTapCaptureOpen = true
        }
        if !Self.isTestingEnvironment {
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            BitPerfectLogMonitor.shared.start()
            AudioProcessTapService.shared.bindCaptureForActiveDSPEngineSync(sampleRate: inRate)
        } else if syncTapInTest {
            AudioProcessTapService.shared.bindCaptureForActiveDSPEngineSync(sampleRate: inRate)
        }

        if simDelayMs > 0 {
            usleep(useconds_t(simDelayMs * 1_000))
        }

        let isNetTrackStartWindow = Self.isWithinTrackStartIntroPreservationWindow()
        let hasNetBufferedIntro = isNetTrackStartWindow && (captureRingBuffer.availableFramesToRead > 0)
        fadeEnvelope.triggerFadeIn(sampleRate: Double(inRate), durationMs: hasNetBufferedIntro ? 5.0 : 15.0)

        let decision = withStateLock { () -> (superseded: Bool, startGen: UInt64, newerRate: Int) in
            _reconfigurationHistoryForTesting.append(inRate)
            if allowCoalesceRetry
                && _sourceRateRequestGeneration != requestGen
                && _sourceSampleRateHz != requestedInRate
                && _sourceSampleRateHz != inRate {
                _isPreBoundTapCaptureOpen = false
                _isRejectingTapInputDuringBridgeSwitch = true
                return (true, _liveParamGeneration, _sourceSampleRateHz)
            }
            _activeRoute = route
            _isPipelineActive = true
            _isNetworkTransportActive = true
            _isStartingDSPPipelinePass = false
            _isPreBoundTapCaptureOpen = false
            _isRejectingTapInputDuringBridgeSwitch = false
            _pendingOutputDeviceID = 0
            _activeOutputDeviceID = 0
            _activeOutputDeviceUID = "dlna:\(renderer.id)"
            _activeOutputDeviceName = renderer.friendlyName
            _appliedSourceRateGeneration = requestGen
            return (false, _liveParamGeneration, inRate)
        }

        if decision.superseded {
            NSLog(
                "[AudioEngineController] 🔄 Coalescing superseded UPnP DSP rate (%d Hz -> %d Hz arrived during pipeline setup)",
                inRate,
                decision.newerRate
            )
            return .supersededByNewerRate
        }

        if !isNetTrackStartWindow {
            _ = captureRingBuffer.trimToLatestFramesForConsumer(maxFramesToKeep: max(4_096, inRate / 4))
        }
        spawnWorkerThread(initialGeneration: decision.startGen)
        refreshTelemetrySnapshot()

        let profileLogLabel = (route.effectiveMode == .sdmDoP && route.dsdMultiplier == .dsd512)
            ? "\(cfg.profile.displayName) [Dynamic 7EC]"
            : cfg.profile.displayName
        NSLog(
            "[AudioEngineController] 🌐 UPnP Native DSP active: renderer='%@', mode=%@, in=%dHz -> out=%dHz (DSD%d / .%@, profile=%@, trellis=M%d)",
            renderer.friendlyName,
            route.effectiveMode.rawValue,
            inRate,
            route.targetModulatorRateHz,
            route.dsdMultiplier.rawValue,
            renderer.preferredDSDContainer.rawValue,
            profileLogLabel,
            cfg.trellisOrder.rawValue
        )
        return .activated
    }

    public func stopPipeline(
        restartTapAfterStop: Bool = true,
        restorePreviousDeviceOutput: Bool = true,
        committingPassthroughConfig: EngineConfiguration? = nil
    ) async {
        beginHardwareReconfiguration()

        let (prevUID, prevWasNet, lastSourceRateHz, wasPipelineActive, wasLocalFile) = withStateLock {
            (_activeOutputDeviceUID, _isNetworkTransportActive, _sourceSampleRateHz, _isPipelineActive, _isLocalFilePlaybackActive)
        }
        let fallbackSourceRate = Double(lastSourceRateHz)
        let isReturningLiveToLocalDAC = !Self.isTestingEnvironment
            && wasPipelineActive
            && !prevWasNet
            && !wasLocalFile
            && restorePreviousDeviceOutput
            && !DLNADiscoveryManager.shared.hasActiveRenderer
        let preferredRestoreRateHz: Double? = {
            guard !Self.isTestingEnvironment,
                  !prevWasNet,
                  restorePreviousDeviceOutput,
                  !DLNADiscoveryManager.shared.hasActiveRenderer else {
                return nil
            }
            let activeTrackRate = BitPerfectLogMonitor.shared.currentDetectedSampleRate
                ?? ((fallbackSourceRate >= 44_100.0 && fallbackSourceRate <= 192_000.0) ? fallbackSourceRate : nil)
            if BitPerfectLogMonitor.shared.isEnabled || AudioProcessTapService.isMusicAppRunningAudioOutput() {
                return activeTrackRate
            }
            return halManager.originalPreHogSampleRateHz ?? activeTrackRate
        }()
        let preferredRestoreBitDepth: Int? = {
            guard preferredRestoreRateHz != nil, BitPerfectLogMonitor.shared.isEnabled else {
                return nil
            }
            return BitPerfectLogMonitor.shared.currentDetectedBitDepth
        }()

        // Symmetric with `Bit-Perfect -> NOS/DoP`: hold `Music.app` transport BEFORE detaching `.muted` Process Tap,
        // stepping down 705.6/768 kHz Hog Mode, and migrating `DefaultOutputDevice` `AMRHiResBridge -> USB DAC`
        // so `FigAudioQueue` / `AUHAL` never collides mid-render with UAC2 `SET_INTERFACE` or `CATapDescription` creation!
        var didHoldTransportForTeardown = false
        if isReturningLiveToLocalDAC && restartTapAfterStop {
            didHoldTransportForTeardown = acquireMusicTransportHoldForClockLockIfNeeded()
        }

        // Detach Process Tap from Music.app FIRST while Music.app is still calmly routed to AMRHiResBridge,
        // so `coreaudiod` never migrates Music.app's AUHAL + CATapDescription concurrently with USB Hog Mode release.
        if !Self.isTestingEnvironment && wasPipelineActive && !prevWasNet && restartTapAfterStop {
            AudioProcessTapService.shared.suspendForHardwareTeardownSync()
        }

        stopWorkerThreadOnly()
        setSilentStandby(false)
        resetSDMCarryOver()
        loopbackSession.stop()
        localFileSource.close()
        halManager.stopAndReleaseDevice(
            preferredRestoreSampleRateHz: preferredRestoreRateHz,
            preferredRestoreBitDepth: preferredRestoreBitDepth
        )
        clearCaptureRingBufferFromConsumerSafely()
        outputRingBuffer.reset()
        networkStreamLock.withLock {
            for sub in networkStreamSubscribers.values {
                sub.resetAccumulators()
            }
        }

        withStateLock {
            if let passthroughCfg = committingPassthroughConfig {
                _cachedConfig = passthroughCfg
                if !_isDrainingStagedConfiguration {
                    _stagedConfig = passthroughCfg
                    _appliedStagedConfigGeneration = _stagedConfigGeneration
                }
            }
            _isLocalFilePlaybackActive = false
            _isPipelineActive = false
            _isNetworkTransportActive = false
            _isStartingDSPPipelinePass = false
            _isPreBoundTapCaptureOpen = false
            _isRejectingTapInputDuringBridgeSwitch = false
            _pendingOutputDeviceID = 0
            _activeOutputDeviceID = 0
            _activeOutputDeviceUID = ""
            _activeOutputDeviceName = ""
            _pinnedAutoDeviceUID = nil
            _appliedSourceRateGeneration = _sourceRateRequestGeneration
        }
        refreshTelemetrySnapshot()

        let safeRestoreUID = (!prevWasNet && !prevUID.hasPrefix("dlna:")) ? prevUID : ""
        if restorePreviousDeviceOutput && !safeRestoreUID.isEmpty {
            AMRHiResBridgeManager.shared.disengageFromHogDSP(
                preferredRestoreUID: safeRestoreUID,
                applySwitchToPreferredEvenIfNotOnBridge: true
            )
        } else if !DLNADiscoveryManager.shared.hasActiveRenderer {
            AMRHiResBridgeManager.shared.disengageFromHogDSP(
                preferredRestoreUID: nil,
                applySwitchToPreferredEvenIfNotOnBridge: false
            )
        }
        if isReturningLiveToLocalDAC {
            usleep(35_000)
        }
        if !Self.isTestingEnvironment && restorePreviousDeviceOutput && !DLNADiscoveryManager.shared.hasActiveRenderer {
            if BitPerfectLogMonitor.shared.isEnabled {
                let desiredRate = BitPerfectLogMonitor.shared.currentDetectedSampleRate ?? fallbackSourceRate
                let desiredBits = BitPerfectLogMonitor.shared.currentDetectedBitDepth
                if desiredRate >= 44_100.0 {
                    _ = CoreAudioDeviceManager.shared.setFormat(sampleRate: desiredRate, bitDepth: desiredBits)
                }
            } else if let targetRate = preferredRestoreRateHz,
                      let defID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID(),
                      defID != 0,
                      HALDeviceManager.nominalSampleRate(deviceID: defID) > 192_000.0 {
                _ = CoreAudioDeviceManager.shared.setSampleRate(min(192_000.0, targetRate), for: defID)
            }
        }

        finishHardwareReconfiguration()

        RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
        if restartTapAfterStop {
            let settleDelay: TimeInterval = (isReturningLiveToLocalDAC && !didHoldTransportForTeardown) ? 0.12 : 0.0
            AudioProcessTapService.shared.reconcileCaptureAfterRouteChange(afterDelaySeconds: settleDelay)
        }
        if didHoldTransportForTeardown || withStateLock({ _isHoldingTransportForHardwareClockLock }) {
            scheduleReleaseMusicTransportHoldAfterClockLockIfNeeded(
                verifyPassthroughAUHALOutput: isReturningLiveToLocalDAC
            )
        }
        NSLog("[AudioEngineController] ⏹️ DSP Engine stopped (returned to Bit-Perfect Passthrough).")
    }

    /// Полное восстановление HAL `IOProcID`, `Hog Mode`, `Process Tap` и `Local Passthrough Pre-DSP`
    /// после перезапуска системного демона `coreaudiod` (например, при установке/удалении `AMRHiResBridge.driver`),
    /// когда старые `AudioDeviceID` могут совпасть с новыми, но все дескрипторы `IOProcID`/`tapObjectID` мертвы.
    public func recoverAfterCoreAudioDaemonRestart() async {
        AMRHiResBridgeManager.shared.invalidateBridgeLookupCache()

        stopWorkerThreadOnly()
        setSilentStandby(false)
        resetSDMCarryOver()
        halManager.stopAndReleaseDevice()
        AudioProcessTapService.shared.forceInvalidateAndReconcileAfterDaemonRestart(reconcileImmediately: false)
        clearCaptureRingBufferFromConsumerSafely()
        outputRingBuffer.reset()

        let (cfg, fallbackRate, isLocal) = withStateLock { () -> (EngineConfiguration, Int, Bool) in
            _isPipelineActive = false
            _isStartingDSPPipelinePass = false
            _isPreBoundTapCaptureOpen = false
            _isRejectingTapInputDuringBridgeSwitch = false
            _pendingOutputDeviceID = 0
            return (_cachedConfig, _sourceSampleRateHz, _isLocalFilePlaybackActive)
        }
        refreshTelemetrySnapshot()

        let detectedTrackRate: Int = {
            if !isLocal, let det = BitPerfectLogMonitor.shared.currentDetectedSampleRate, det >= 44_100.0 {
                return Int(det.rounded())
            }
            return max(44_100, fallbackRate)
        }()

        let hasDLNA = DLNADiscoveryManager.shared.hasActiveRenderer
        let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer()
        let isBlockedDLNA = hasDLNA && (activeDLNA == nil || activeDLNA?.supportsNetworkDSPEngine != true)
        if cfg.mode != .bitPerfectPassthrough && !(isBlockedDLNA && !isLocal) {
            _ = await startOrReconfigurePipeline(inputSampleRateHz: detectedTrackRate)
            if let dlna = activeDLNA, !dlna.isBluOS, (dlna.supportsNetworkDSPEngine || dlna.isSDMLink), !isLocal {
                DLNADiscoveryManager.shared.refreshActiveRendererStreamForDSPChange()
            }
        } else {
            if RoomAcousticService.shared.isLocalPassthroughEQActive {
                RoomAcousticService.shared.notifyLocalOutputFormatChanged(forceRecreateUnit: true)
            } else {
                RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            }
            AudioProcessTapService.shared.reconcileCaptureAfterRouteChange()
        }

        WebSocketServer.shared.broadcastAudioDevices()
        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    /// Неблокирующая (`O(1)`, без ожидания `actor`) оценка сквозной акустической задержки конвейера
    /// между захватом `AudioProcessTapService` и физическим выходом ЦАП / сетевого стримера
    /// (входное кольцо + групповая задержка `Linear-Phase` FIR Stage-1/ASRC + выходная подушка `outputRingBuffer`).
    /// Используется `WLEDDDPController` для точной фазовой синхронизации световых вспышек со звуком из колонок.
    public nonisolated func estimatedDownstreamAudioLatencySeconds() -> Double {
        let (active, isNet, cfg, route, sourceRate) = withStateLock {
            (_isPipelineActive, _isNetworkTransportActive, _cachedConfig, _activeRoute, _sourceSampleRateHz)
        }
        guard active, cfg.mode != .bitPerfectPassthrough else { return 0.0 }

        let inRate = max(44_100, route.inputSampleRateHz > 0 ? route.inputSampleRateHz : sourceRate)
        let targetRate = max(inRate, route.targetModulatorRateHz)
        let captureSec = Double(captureRingBuffer.availableFramesToRead) / Double(inRate)

        var firGroupDelaySec: Double = 0.0
        if cfg.phaseMode == .linearPhase && targetRate > inRate {
            let isTarget44k1Grid = (targetRate % 44_100 == 0)
            let baseDXDRateHz = isTarget44k1Grid ? 352_800 : 384_000
            let stage1TargetRateHz = min(baseDXDRateHz, targetRate)
            let isInput44k1Grid = (inRate % 44_100 == 0)
            if inRate < stage1TargetRateHz {
                let exactFactor = (stage1TargetRateHz % inRate == 0) ? (stage1TargetRateHz / inRate) : 0
                let isPow2 = (exactFactor == 2 || exactFactor == 4 || exactFactor == 8)
                if isInput44k1Grid != isTarget44k1Grid || !isPow2 {
                    firGroupDelaySec = Double(AccelerateAMXOversampler.asrcTaps / 2) / Double(inRate)
                } else {
                    let tapsPerPhase = (cfg.oversamplerBackend == .metalOverlapSave)
                        ? metalOversampler.tapsPerPhase
                        : amxOversampler.tapsPerPhase
                    firGroupDelaySec = Double(tapsPerPhase / 2) / Double(inRate)
                }
            }
        }

        let outputCushionSec: Double
        if isNet {
            outputCushionSec = 0.0
        } else {
            let carrierRate = max(44_100, route.dopCarrierRateHz)
            let outStereoFrames = outputRingBuffer.availableToRead / 2
            outputCushionSec = Double(outStereoFrames) / Double(carrierRate)
        }

        return min(1.50, max(0.0, captureSec + firGroupDelaySec + outputCushionSec))
    }
}
