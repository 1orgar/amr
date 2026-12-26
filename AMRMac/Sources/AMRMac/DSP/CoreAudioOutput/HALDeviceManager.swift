//
//  HALDeviceManager.swift
//  AMRMac
//
//  Direct CoreAudio HAL Output Controller:
//  - Exclusive Hog Mode acquisition (kAudioDevicePropertyHogMode)
//  - Hardware Integer Mode negotiation (kAudioStreamPropertyAvailablePhysicalFormats / PhysicalFormat)
//  - Automatic DoP256 -> DoP128 -> DoP64 ceiling negotiation
//  - Zero-Click DSD Silence (0x69) pre-fill and Zero-ARC @convention(c) IOProc lifecycle
//

import Foundation
import CoreAudio
import AudioToolbox
import CAtomicPrimitives
import Darwin

private let usbSilentZeroPrimerIOProc: AudioDeviceIOProc = { (
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus in
    let buffers = UnsafeMutableAudioBufferListPointer(outOutputData)
    for idx in 0..<buffers.count {
        if let ptr = buffers[idx].mData, buffers[idx].mDataByteSize > 0 {
            memset(ptr, 0, Int(buffers[idx].mDataByteSize))
        }
    }
    if let raw = inClientData {
        let tickPtr = raw.assumingMemoryBound(to: UInt64.self)
        _ = amr_atomic_inc_u64_relaxed(tickPtr)
    }
    return noErr
}

/// Описание согласованного аппаратного формата выходного потока CoreAudio HAL.
public struct NegotiatedHALOutputFormat: Sendable, Equatable {
    public let deviceID: AudioDeviceID
    public let streamID: AudioStreamID
    public let sampleRateHz: Int
    public let bitDepth: Int
    public let physicalWireBitDepth: Int
    public let physicalFormat: HALPhysicalStreamFormat
    public let isIntegerMode: Bool
    public let isHogModeLocked: Bool
    public let dsdMultiplier: DSDRateMultiplier?
    public var bitsPerChannel: Int { bitDepth }

    public init(
        deviceID: AudioDeviceID,
        streamID: AudioStreamID,
        sampleRateHz: Int,
        bitDepth: Int,
        physicalWireBitDepth: Int? = nil,
        physicalFormat: HALPhysicalStreamFormat,
        isIntegerMode: Bool,
        isHogModeLocked: Bool,
        dsdMultiplier: DSDRateMultiplier?
    ) {
        self.deviceID = deviceID
        self.streamID = streamID
        self.sampleRateHz = sampleRateHz
        self.bitDepth = bitDepth
        self.physicalWireBitDepth = physicalWireBitDepth ?? bitDepth
        self.physicalFormat = physicalFormat
        self.isIntegerMode = isIntegerMode
        self.isHogModeLocked = isHogModeLocked
        self.dsdMultiplier = dsdMultiplier
    }
}

/// Низкоуровневый менеджер вывода CoreAudio HAL (без AVAudioEngine и AudioQueue).
public final class HALDeviceManager: @unchecked Sendable {
    /// Отвязывает внутренний обработчик IPC-сообщений CoreAudio HAL (`HALC_IOContext_PauseIO` / `ResumeIO`)
    /// от `CFRunLoopGetMain()`, предотвращая 7.3-секундный дедлок `AudioDeviceStart -> OSStatus 35 (EAGAIN)`
    /// при переключении частот 352.8 / 705.6 кГц на USB UAC2 ЦАП/DDC (XMOS XU316 / SMSL PO100 PRO).
    private static let detachedHALRunLoopOnce: Void = {
        var runLoopAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyRunLoop,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nullRunLoop: CFRunLoop? = nil
        let status = withUnsafePointer(to: &nullRunLoop) { ptr in
            AudioObjectSetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &runLoopAddr,
                0,
                nil,
                UInt32(MemoryLayout<CFRunLoop?>.size),
                ptr
            )
        }
        NSLog("[HALDeviceManager] 🧵 Detached CoreAudio HAL runloop from main thread (OSStatus: %d)", status)
    }()

    public static func ensureDetachedHALRunLoop() {
        _ = detachedHALRunLoopOnce
    }

    internal struct StoppedUSBStreamContext: Equatable {
        let deviceID: AudioDeviceID
        let sampleRateHz: Int
        let wasDoP: Bool
    }

    internal let lock = NSLock()
    internal var activeDeviceID: AudioDeviceID = 0
    internal var activeStreamID: AudioStreamID = 0
    internal var ioProcID: AudioDeviceIOProcID?
    internal var pendingDoPToPCMUSBBasePrimerDeviceID: AudioDeviceID = 0
    internal var lastStoppedUSBContext: StoppedUSBStreamContext? = nil
    internal var isHoggedByUsStorage: Bool = false {
        didSet { syncRealtimeAtomicSnapshot() }
    }
    internal var savedOutputVolumes: [(element: UInt32, scalar: Float32)] = []
    internal var savedOriginalSampleRate: Float64?
    internal var savedOriginalPhysicalFormat: AudioStreamBasicDescription?
    internal var savedOriginalVirtualFormat: AudioStreamBasicDescription?
    internal var retainedRingBuffer: SPSCAtomicRingBuffer?
    internal var ioContextPtr: UnsafeMutablePointer<RealtimeIOContext>
    internal var negotiatedFormatStorage: NegotiatedHALOutputFormat? {
        didSet { syncRealtimeAtomicSnapshot() }
    }
    /// Lock-free packed atomic snapshot (`bit 0 = isHogged`, `bit 1 = isIntegerMode`, `bits 8..15 = physicalWireBitDepth`)
    /// so `THREAD_TIME_CONSTRAINT_POLICY` DSP worker threads never contend on `NSLock`.
    @usableFromInline
    internal let rtAtomicSnapshotPtr: UnsafeMutablePointer<UInt32>

    private func syncRealtimeAtomicSnapshot() {
        let hogBit: UInt32 = isHoggedByUsStorage ? 1 : 0
        let intBit: UInt32 = (negotiatedFormatStorage?.isIntegerMode == true) ? 2 : 0
        let depthBits = UInt32(max(0, min(64, negotiatedFormatStorage?.physicalWireBitDepth ?? 24))) << 8
        amr_atomic_store_u32_release(rtAtomicSnapshotPtr, hogBit | intBit | depthBits)
    }

    @inlinable
    public var rtPhysicalWireBitDepth: Int {
        let packed = amr_atomic_load_u32_acquire(rtAtomicSnapshotPtr)
        let d = Int((packed >> 8) & 0xFF)
        return d > 0 ? d : 24
    }

    @inlinable
    public var rtIsHogModeLocked: Bool {
        (amr_atomic_load_u32_acquire(rtAtomicSnapshotPtr) & 1) != 0
    }

    @inlinable
    public var rtIsIntegerMode: Bool {
        (amr_atomic_load_u32_acquire(rtAtomicSnapshotPtr) & 2) != 0
    }

    public var currentNegotiatedFormat: NegotiatedHALOutputFormat? {
        lock.lock()
        defer { lock.unlock() }
        return negotiatedFormatStorage
    }

    public var negotiatedPhysicalFormat: NegotiatedHALOutputFormat? {
        currentNegotiatedFormat
    }

    public var isHogModeLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isHoggedByUsStorage
    }

    public var currentActiveDeviceID: AudioDeviceID {
        lock.lock()
        defer { lock.unlock() }
        return activeDeviceID
    }

    public var originalPreHogSampleRateHz: Double? {
        lock.lock()
        defer { lock.unlock() }
        return savedOriginalSampleRate
    }

    public init() {
        Self.ensureDetachedHALRunLoop()
        let snapPtr = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        snapPtr.initialize(to: UInt32(24 << 8))
        self.rtAtomicSnapshotPtr = snapPtr
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<RealtimeIOContext>.stride,
            alignment: 64
        )
        self.ioContextPtr = raw.initializeMemory(as: RealtimeIOContext.self, repeating: RealtimeIOContext(), count: 1)
        _ = mlock(raw, MemoryLayout<RealtimeIOContext>.stride)
    }

    deinit {
        stopAndReleaseDevice()
        ioContextPtr.pointee.deallocateScratch()
        munlock(ioContextPtr, MemoryLayout<RealtimeIOContext>.stride)
        UnsafeMutableRawPointer(ioContextPtr).deallocate()
        rtAtomicSnapshotPtr.deinitialize(count: 1)
        rtAtomicSnapshotPtr.deallocate()
    }

    // MARK: - Hog Mode Lifecycle (Thread-Safe)

    /// Захватывает `kAudioDevicePropertyHogMode` для текущего процесса (`getpid()`).
    @discardableResult
    public func acquireHogMode(for deviceID: AudioDeviceID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return acquireHogModeLocked(for: deviceID)
    }

    /// Освобождает `kAudioDevicePropertyHogMode` (`pid_t = -1`).
    public func releaseHogMode(for deviceID: AudioDeviceID) {
        lock.lock()
        defer { lock.unlock() }
        releaseHogModeLocked(for: deviceID)
    }

    @discardableResult
    internal func acquireHogModeLocked(for deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }

        var currentHogPID: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        let myPID = getpid()
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &currentHogPID) == noErr {
            if currentHogPID == myPID {
                isHoggedByUsStorage = true
                return true
            }
        }

        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr, isSettable.boolValue else {
            return false
        }

        var targetPID: pid_t = myPID
        let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &targetPID)
        if status == noErr {
            isHoggedByUsStorage = true
            NSLog("[HALDeviceManager] 🔒 Acquired Exclusive Hog Mode on device %u (PID: %d)", deviceID, myPID)
            return true
        }
        NSLog("[HALDeviceManager] ⚠️ Could not acquire Hog Mode on device %u (OSStatus: %d)", deviceID, status)
        return false
    }

    internal func releaseHogModeLocked(for deviceID: AudioDeviceID) {
        guard deviceID != 0, isHoggedByUsStorage else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var releasePID: pid_t = -1
        let size = UInt32(MemoryLayout<pid_t>.size)
        _ = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &releasePID)
        isHoggedByUsStorage = false
        NSLog("[HALDeviceManager] 🔓 Released Hog Mode on device %u", deviceID)
    }

    // MARK: - External Client Detach & UAC2 Pipe Quiescence

    internal struct ExternalClientQuiescenceOutcome: Equatable {
        public let sawActiveExternalIO: Bool
        public let reachedSustainedIdle: Bool
        public let totalPolls: Int
        public let appliedPostStopUAC2DrainMs: Int
    }

    public static func isDeviceCurrentlyRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &runAddr) else { return false }
        var isRunning: UInt32 = 0
        var u32Sz = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &runAddr, 0, nil, &u32Sz, &isRunning) == noErr else {
            return false
        }
        return isRunning != 0
    }

    /// Детерминированный автомат ожидания полного отсоединения внешних клиентов (`Music.app`, `CADefaultDeviceAggregate`)
    /// и сброса USB UAC2 изохронного пайпа (`AltSetting = 0`) перед захватом `Hog Mode` и сменой `PhysicalFormat`.
    ///
    /// - Требует `requiredConsecutiveIdlePolls` (`>= 3`) подряд выборок `isDeviceRunning() == false`, чтобы не выйти
    ///   преждевременно в микропаузе между остановкой нескольких `IOContext` (`coreaudiod`).
    /// - Если устройство было активно (`sawActiveExternalIO == true` или `assumedInitiallyActive == true`), выдерживает
    ///   пост-стоп дренаж `postStopUAC2DrainMs` (`90 мс`) на полную деактивацию `CADefaultDeviceAggregate` (`~66 мс`) и
    ///   сброс FIFO `usb_buffer -> decouple` в XMOS XU208/XU316 после `IOUSBHostPipe::abortGated`.
    /// - Если устройство изначально простаивало (`sawActiveExternalIO == false`), `appliedPostStopUAC2DrainMs == 0`.
    internal static func evaluateExternalClientQuiescence(
        maxWaitMs: Int,
        pollIntervalMs: Int = 8,
        requiredConsecutiveIdlePolls: Int = 3,
        postStopUAC2DrainMs: Int = 90,
        assumedInitiallyActive: Bool = false,
        isDeviceRunning: () -> Bool,
        sleepMs: (Int) -> Void
    ) -> ExternalClientQuiescenceOutcome {
        let stepMs = max(1, pollIntervalMs)
        let neededIdle = max(1, requiredConsecutiveIdlePolls)
        let maxPolls = max(neededIdle, (max(stepMs, maxWaitMs) + stepMs - 1) / stepMs)

        var sawActive = assumedInitiallyActive
        var consecutiveIdle = 0
        var polls = 0

        for idx in 0..<maxPolls {
            polls += 1
            if isDeviceRunning() {
                sawActive = true
                consecutiveIdle = 0
            } else {
                consecutiveIdle += 1
                if consecutiveIdle >= neededIdle {
                    break
                }
            }
            if idx + 1 < maxPolls {
                sleepMs(stepMs)
            }
        }

        let sustainedIdle = (consecutiveIdle >= neededIdle)
        guard sawActive, postStopUAC2DrainMs > 0 else {
            return ExternalClientQuiescenceOutcome(
                sawActiveExternalIO: sawActive,
                reachedSustainedIdle: sustainedIdle,
                totalPolls: polls,
                appliedPostStopUAC2DrainMs: 0
            )
        }

        let sliceMs = min(10, postStopUAC2DrainMs)
        var remainingDrainMs = postStopUAC2DrainMs
        let maxExtraWakeSlices = 4
        var extraSlicesUsed = 0
        var drainedMs = 0

        while remainingDrainMs > 0 {
            let thisSleep = min(sliceMs, remainingDrainMs)
            sleepMs(thisSleep)
            drainedMs += thisSleep
            remainingDrainMs -= thisSleep

            polls += 1
            if isDeviceRunning() && extraSlicesUsed < maxExtraWakeSlices {
                extraSlicesUsed += 1
                remainingDrainMs += sliceMs
            }
        }

        return ExternalClientQuiescenceOutcome(
            sawActiveExternalIO: true,
            reachedSustainedIdle: !isDeviceRunning(),
            totalPolls: polls,
            appliedPostStopUAC2DrainMs: drainedMs
        )
    }

    public static func waitForExternalClientsAndUAC2Quiescence(
        deviceID: AudioDeviceID,
        wasMovedFromDefaultOutput: Bool = false,
        assumedInitiallyActive: Bool = false,
        maxWaitMs: Int = 360
    ) {
        guard deviceID != 0 else { return }
        var hogAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var hogPID: pid_t = -1
        var pidSz = UInt32(MemoryLayout<pid_t>.size)
        if AudioObjectHasProperty(deviceID, &hogAddr),
           AudioObjectGetPropertyData(deviceID, &hogAddr, 0, nil, &pidSz, &hogPID) == noErr,
           hogPID == getpid() {
            return
        }

        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &runAddr) else {
            if wasMovedFromDefaultOutput || assumedInitiallyActive {
                usleep(90_000)
            }
            return
        }

        let initiallyActive = assumedInitiallyActive
            || (wasMovedFromDefaultOutput && AudioProcessTapService.isMusicAppRunningAudioOutput())
        let outcome = evaluateExternalClientQuiescence(
            maxWaitMs: maxWaitMs,
            pollIntervalMs: 8,
            requiredConsecutiveIdlePolls: 3,
            postStopUAC2DrainMs: 90,
            assumedInitiallyActive: initiallyActive,
            isDeviceRunning: { isDeviceCurrentlyRunningSomewhere(deviceID) },
            sleepMs: { ms in
                if ms > 0 {
                    usleep(useconds_t(ms * 1_000))
                }
            }
        )
        if outcome.sawActiveExternalIO {
            NSLog(
                "[HALDeviceManager] 🛡 UAC2 DAC %u quiescent after live handoff (idle=%d, polls=%d, uac2Drain=%dms)",
                deviceID,
                outcome.reachedSustainedIdle ? 1 : 0,
                outcome.totalPolls,
                outcome.appliedPostStopUAC2DrainMs
            )
        }
    }

    // MARK: - Start / Stop Real-Time IOProc

    /// Запускает вывод из `ringBuffer` в `deviceID` с защитой от щелчков (`Zero-Click Mute`)
    /// и полным откатом микшируемого формата и `Hog Mode` при ошибке старта CoreAudio.
    @discardableResult
    public func startOutput(
        deviceID: AudioDeviceID,
        sampleRateHz: Int,
        isDoPMode: Bool,
        dsdMultiplier: DSDRateMultiplier?,
        enableHogMode: Bool,
        ringBuffer: SPSCAtomicRingBuffer
    ) -> NegotiatedHALOutputFormat? {
        lock.lock()
        defer { lock.unlock() }

        guard deviceID != 0 else {
            stopAndReleaseDeviceLocked()
            return nil
        }

        guard Self.isEligibleExternalDACDevice(deviceID) else {
            NSLog("[HALDeviceManager] ⛔️ Отклонён запуск DSP/DoP на неподдерживаемом транспорте устройства %u (разрешены только внешние USB/Thunderbolt ЦАП)", deviceID)
            stopAndReleaseDeviceLocked()
            return nil
        }

        // Если меняем частоту/режим на ТОМ ЖЕ устройстве, останавливаем только IOProc без сброса Hog Mode и микшера,
        // чтобы macOS не дёргала системный аудиовыход (Динамики <-> SMSL) между переключениями частот!
        if activeDeviceID != 0 && activeDeviceID != deviceID {
            stopAndReleaseDeviceLocked()
        } else {
            stopIOProcOnlyLocked(
                preparingForPCMTransition: !isDoPMode,
                nextSampleRateHz: sampleRateHz
            )
            if !enableHogMode && isHoggedByUsStorage {
                restoreMixableFormatAndControlsBeforeReleaseLocked(deviceID: deviceID, streamID: activeStreamID)
                releaseHogModeLocked(for: deviceID)
            }
        }

        // Если устройство впервые захватывается нашим движком (не под нашим Hog Mode), гарантируем полное
        // отсоединение внешних клиентов (`Music.app`, `CADefaultDeviceAggregate`) и дренаж USB UAC2 пайпа до Hog Mode.
        if activeDeviceID != deviceID && !isHoggedByUsStorage {
            Self.waitForExternalClientsAndUAC2Quiescence(
                deviceID: deviceID,
                wasMovedFromDefaultOutput: false,
                assumedInitiallyActive: false,
                maxWaitMs: 360
            )
        }

        let preStream = getOutputStreams(for: deviceID).first ?? 0
        let preStartPhysicalFormat = (preStream != 0)
            ? currentStreamFormat(for: preStream, selector: kAudioStreamPropertyPhysicalFormat)
            : nil

        // Сохраняем исходный микшируемый формат и частоту устройства ДО захвата Hog Mode / Non-Mixable переключения,
        // чтобы при сбое AudioDeviceCreateIOProcID / AudioDeviceStart гарантированно вернуть управление Music.app и macOS.
        if savedOriginalSampleRate == nil || activeDeviceID != deviceID {
            savedOriginalSampleRate = Self.nominalSampleRate(deviceID: deviceID)
            if preStream != 0 {
                savedOriginalPhysicalFormat = preStartPhysicalFormat
                savedOriginalVirtualFormat = currentStreamFormat(for: preStream, selector: kAudioStreamPropertyVirtualFormat)
            } else {
                savedOriginalPhysicalFormat = nil
                savedOriginalVirtualFormat = nil
            }
        }

        let hogLocked = enableHogMode ? acquireHogModeLocked(for: deviceID) : false
        let preferNonMixable = hogLocked || isDoPMode
        let hasPendingDoPToPCMPrimer = (pendingDoPToPCMUSBBasePrimerDeviceID == deviceID)
        pendingDoPToPCMUSBBasePrimerDeviceID = 0
        let stoppedCtx = (lastStoppedUSBContext?.deviceID == deviceID) ? lastStoppedUSBContext : nil
        lastStoppedUSBContext = nil
        let isUSB = Self.isUSBDevice(deviceID)
        var didRunUSBPrimer = false
        if Self.shouldRunUSBBaseRateIOPrimer(
            isUSBDevice: isUSB,
            targetSampleRateHz: sampleRateHz,
            targetIsDoP: isDoPMode,
            preferNonMixable: preferNonMixable,
            hasPendingDoPToPCMPrimer: hasPendingDoPToPCMPrimer,
            priorStoppedRateHz: stoppedCtx?.sampleRateHz ?? 0,
            priorStoppedWasDoP: stoppedCtx?.wasDoP ?? false,
            currentPhysicalASBD: preStartPhysicalFormat
        ) {
            didRunUSBPrimer = performUSBDoPToPCMBaseRateIOPrimerLocked(
                deviceID: deviceID,
                targetSampleRateHz: sampleRateHz,
                preferNonMixable: preferNonMixable,
                priorWasDoP: hasPendingDoPToPCMPrimer || (stoppedCtx?.wasDoP ?? false),
                ioProc: usbSilentZeroPrimerIOProc
            )
        }
        let negotiatedStream = configurePhysicalFormatWithWireDepth(
            deviceID: deviceID,
            targetSampleRateHz: sampleRateHz,
            preferNonMixable: preferNonMixable,
            skipIntermediateStaging: didRunUSBPrimer
        )
        let streamID = negotiatedStream.streamID
        var physFormat = negotiatedStream.format
        var bitDepth = negotiatedStream.bitDepth
        let physWireBits = negotiatedStream.physicalWireBitDepth
        var isInteger = negotiatedStream.isInteger
        if isDoPMode {
            guard isInteger && bitDepth >= 24 else {
                NSLog(
                    "[HALDeviceManager] ⛔️ Отказ запуска DSD DoP на устройстве %u: поток не переключился в бит-прозрачный Integer >= 24-bit (bitDepth=%d, integer=%d)",
                    deviceID,
                    bitDepth,
                    isInteger ? 1 : 0
                )
                rollbackFailedStartLocked(deviceID: deviceID, streamID: streamID)
                return nil
            }
        }
        if isDoPMode || hogLocked {
            ensureBitTransparentHardwareControlsForDoPLocked(deviceID: deviceID)
        }
        // Повторная фиксация BufferFrameSize (4096 @ 705.6/768 кГц) строго после стабилизации PhysicalFormat/VirtualFormat и диапазона BufferFrameSizeRange
        configureHardwareBufferFrameSize(deviceID: deviceID, sampleRateHz: sampleRateHz)

        // Если вызывающий код (AudioEngineController) ещё не предзаполнил кольцевой буфер,
        // предзаполняем его нейтральной DSD-тишиной (0x69) на ~40 мс перед стартом IOProc.
        if ringBuffer.availableToRead == 0 {
            var prefillState = DoPPackerState()
            let prefillFrames = min(ringBuffer.capacity / 8, max(4096, sampleRateHz / 25))
            if prefillFrames > 0 {
                let tempCount = prefillFrames * 2
                let tempBuf = UnsafeMutablePointer<Int32>.allocate(capacity: tempCount)
                defer { tempBuf.deallocate() }
                if isDoPMode {
                    prefillState.fillSilenceS32(into: tempBuf, stereoFrameCount: prefillFrames)
                } else {
                    memset(tempBuf, 0, tempCount * MemoryLayout<Int32>.stride)
                }
                _ = ringBuffer.write(from: tempBuf, count: tempCount)
            }
        }

        // Удерживаем strong reference на ringBuffer в HALDeviceManager, а в RT-контекст передаём чистую C-структуру без ARC!
        self.retainedRingBuffer = ringBuffer
        ioContextPtr.pointee.ringView = ringBuffer.rawView
        ioContextPtr.pointee.ringBufferPtr = Unmanaged.passUnretained(ringBuffer).toOpaque()
        ioContextPtr.pointee.isDoPModeFlag = isDoPMode ? 1 : 0
        ioContextPtr.pointee.physicalFormatRaw = physFormat.rawValue
        ioContextPtr.pointee.fallbackDoPState = DoPPackerState(altMarker: false)
        ioContextPtr.pointee.lastRenderedPCML = 0
        ioContextPtr.pointee.lastRenderedPCMR = 0
        ioContextPtr.pointee.negotiatedSampleRateHz = UInt32(max(44_100, sampleRateHz))
        amr_atomic_store_u64_relaxed(ioContextPtr.callbackTickCountAtomicPtr, 0)
        amr_atomic_store_u32_release(ioContextPtr.transitionOverrideAtomicPtr, HALTransitionOverrideMode.normal.rawValue)

        var newProcID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcID(
            deviceID,
            realtimeHALAudioIOProc,
            ioContextPtr,
            &newProcID
        )
        guard createStatus == noErr, let procID = newProcID else {
            NSLog("[HALDeviceManager] ❌ AudioDeviceCreateIOProcID failed with status %d", createStatus)
            rollbackFailedStartLocked(deviceID: deviceID, streamID: streamID)
            return nil
        }

        // Отключаем лишние системные потоки для нашего IOProc (kAudioDevicePropertyIOProcStreamUsage)
        let outputStreams = getOutputStreams(for: deviceID)
        if !outputStreams.isEmpty {
            let usageSize = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + (max(0, outputStreams.count - 1) * MemoryLayout<UInt32>.size)
            let usageRaw = UnsafeMutableRawPointer.allocate(byteCount: usageSize, alignment: 8)
            defer { usageRaw.deallocate() }
            memset(usageRaw, 0, usageSize)
            let usagePtr = usageRaw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            usagePtr.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)
            usagePtr.pointee.mNumberStreams = UInt32(outputStreams.count)
            withUnsafeMutablePointer(to: &usagePtr.pointee.mStreamIsOn) { firstStreamPtr in
                firstStreamPtr[0] = 1
            }
            var usageAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyIOProcStreamUsage,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectSetPropertyData(deviceID, &usageAddr, 0, nil, UInt32(usageSize), usageRaw)
        }

        // Финальная верификация `VirtualFormat` строго ПОСЛЕ `AudioDeviceCreateIOProcID` и ДО `AudioDeviceStart`:
        // гарантирует отсутствие расхождения частоты или тихого отката упаковки (`SignedInt32LE 0x4c -> Float32 0x09 / 24-bit`) при регистрации IOProc.
        if streamID != 0,
           let postVirt = currentStreamFormat(for: streamID, selector: kAudioStreamPropertyVirtualFormat) {
            if postVirt.mSampleRate > 0 && abs(postVirt.mSampleRate - Double(sampleRateHz)) > 2.0 {
                NSLog(
                    "[HALDeviceManager] ❌ Stream %u VirtualFormat rate drifted before AudioDeviceStart (expected %d Hz, actual %.1f Hz) — aborting start",
                    streamID,
                    sampleRateHz,
                    postVirt.mSampleRate
                )
                AudioDeviceDestroyIOProcID(deviceID, procID)
                rollbackFailedStartLocked(deviceID: deviceID, streamID: streamID)
                return nil
            }
            let postMapped = Self.mapASBDToHALStreamFormat(postVirt)
            if isDoPMode && (!postMapped.isInteger || postMapped.bitDepth < 24) {
                NSLog(
                    "[HALDeviceManager] ❌ Stream %u VirtualFormat reverted to non-integer before DoP AudioDeviceStart (flags=0x%x, bits=%u)",
                    streamID,
                    postVirt.mFormatFlags,
                    postVirt.mBitsPerChannel
                )
                AudioDeviceDestroyIOProcID(deviceID, procID)
                rollbackFailedStartLocked(deviceID: deviceID, streamID: streamID)
                return nil
            }
            if postMapped.format != physFormat || postMapped.bitDepth != bitDepth || postMapped.isInteger != isInteger {
                NSLog(
                    "[HALDeviceManager] 🔄 Re-synced IOProc packing format after IOProc attach on stream %u: %u -> %u (%d-bit, integer=%d, virtFlags=0x%x)",
                    streamID,
                    physFormat.rawValue,
                    postMapped.format.rawValue,
                    postMapped.bitDepth,
                    postMapped.isInteger ? 1 : 0,
                    postVirt.mFormatFlags
                )
                physFormat = postMapped.format
                bitDepth = postMapped.bitDepth
                isInteger = postMapped.isInteger
                ioContextPtr.pointee.physicalFormatRaw = postMapped.format.rawValue
            }
        }

        var startStatus = AudioDeviceStart(deviceID, procID)
        if startStatus == 35 {
            // Если USB UAC2 контроллер завершал перестройку изохронного пайпа (EAGAIN), даём 80 мс и повторяем старт один раз
            usleep(80_000)
            startStatus = AudioDeviceStart(deviceID, procID)
        }
        guard startStatus == noErr else {
            NSLog("[HALDeviceManager] ❌ AudioDeviceStart failed with status %d on device %u (%d Hz)", startStatus, deviceID, sampleRateHz)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            rollbackFailedStartLocked(deviceID: deviceID, streamID: streamID)
            return nil
        }

        self.activeDeviceID = deviceID
        self.activeStreamID = streamID
        self.ioProcID = procID

        let negotiated = NegotiatedHALOutputFormat(
            deviceID: deviceID,
            streamID: streamID,
            sampleRateHz: sampleRateHz,
            bitDepth: bitDepth,
            physicalWireBitDepth: physWireBits,
            physicalFormat: physFormat,
            isIntegerMode: isInteger,
            isHogModeLocked: hogLocked,
            dsdMultiplier: dsdMultiplier
        )
        self.negotiatedFormatStorage = negotiated
        NSLog("[HALDeviceManager] 🚀 Started HAL output on device %u at %d Hz (%d-bit, integer=%d, hog=%d, DoP=%d)",
              deviceID, sampleRateHz, bitDepth, isInteger ? 1 : 0, hogLocked ? 1 : 0, isDoPMode ? 1 : 0)
        return negotiated
    }

    @discardableResult
    public func startOutput(
        deviceID: AudioDeviceID,
        targetSampleRate: Double,
        isDoPMode: Bool,
        ringBuffer: SPSCAtomicRingBuffer
    ) -> Bool {
        let ok = startOutput(
            deviceID: deviceID,
            sampleRateHz: max(44_100, Int(targetSampleRate.rounded())),
            isDoPMode: isDoPMode,
            dsdMultiplier: nil,
            enableHogMode: true,
            ringBuffer: ringBuffer
        ) != nil
        if !ok {
            stopAndReleaseDevice()
        }
        return ok
    }

    /// Останавливает только активный `IOProc`, сохраняя захваченный `Hog Mode` и устройство для бесшовного переключения частоты/режима.
    public func stopIOProcPreservingHogMode(
        preparingForPCMTransition: Bool = false,
        nextSampleRateHz: Int = 0
    ) {
        lock.lock()
        defer { lock.unlock() }
        stopIOProcOnlyLocked(
            preparingForPCMTransition: preparingForPCMTransition,
            nextSampleRateHz: nextSampleRateHz
        )
    }

    /// Перед остановкой активного `DoP` (`0x05/0xFA`) потока и переключением в `PCM` (`HQ NOS PCM` или `Passthrough`)
    /// выполняет двухфазный in-band сброс аппаратной защёлки `DSD_MODE_DOP -> DSD_MODE_OFF` на текущем стабильном кварце ЦАП:
    /// 1) `~24 мс` (`>= 4` коллбэка) нейтральной DSD-тишины `0x69` (`0.000 V DC`) с непрерывными маркерами `0x05/0xFA`;
    /// 2) `~85 мс` (`>= 14` коллбэков, `~57 344+` стерео-фреймов @ `705.6 кГц`) чистых 32-битных PCM-нулей (`0x00000000`, `MSB = 0x00`),
    ///    полностью перекрывающих `~36–38 мс` изохронную очередь `usbaudiod` (`lockDelayMS 24 ms + 8 ms transfer blocks`) и
    ///    гарантированно доставляющих `>= 45–50 мс` живых `0x00000000` кадров по шине USB -> XMOS -> I2S в ЦАП (`AK4493S`/ESS/R2R)
    ///    до вызова `AudioDeviceStop` и смены сетки `352.8/705.6 -> 768.0 кГц`.
    private func performInBandDoPToPCMUnlatchLocked(priorRateHz: Int) {
        let tickPtr = ioContextPtr.callbackTickCountAtomicPtr
        let overridePtr = ioContextPtr.transitionOverrideAtomicPtr

        // Фаза 1: нейтральная DSD-тишина 0x69 (0.000 V DC) для разряда аналогового DSD-фильтра ЦАП без щелчка
        let settleStartTick = amr_atomic_load_u64_relaxed(tickPtr)
        amr_atomic_store_u32_release(overridePtr, HALTransitionOverrideMode.dopZeroDCSettle.rawValue)
        var settleWaitedUs: Int = 0
        while settleWaitedUs < 48_000 {
            usleep(2_000)
            settleWaitedUs += 2_000
            let curTick = amr_atomic_load_u64_relaxed(tickPtr)
            let delta = curTick &- settleStartTick
            if settleWaitedUs >= 24_000 && delta >= 4 {
                break
            }
            if settleWaitedUs >= 10_000 && delta == 0 {
                // Устройство уже не вызывает IOProc (например, физически отключено) — не блокируемся
                break
            }
        }

        // Фаза 2: чистые PCM-нули 0x00000000 (MSB = 0x00 вместо 0x05/0xFA) на стабильном клоке с полным прохождением буфера usbaudiod
        let unlatchStartTick = amr_atomic_load_u64_relaxed(tickPtr)
        amr_atomic_store_u32_release(overridePtr, HALTransitionOverrideMode.pcmZeroUnlatch.rawValue)
        var unlatchWaitedUs: Int = 0
        while unlatchWaitedUs < 135_000 {
            usleep(2_000)
            unlatchWaitedUs += 2_000
            let curTick = amr_atomic_load_u64_relaxed(tickPtr)
            let delta = curTick &- unlatchStartTick
            if unlatchWaitedUs >= 85_000 && delta >= 14 {
                break
            }
            if unlatchWaitedUs >= 12_000 && delta == 0 {
                break
            }
        }
        let flushedCallbacks = amr_atomic_load_u64_relaxed(tickPtr) &- unlatchStartTick
        NSLog(
            "[HALDeviceManager] 🔄 Clean DoP->PCM hardware unlatch flushed (%llu PCM-zero callbacks @ %d Hz) on device %u",
            flushedCallbacks,
            priorRateHz,
            activeDeviceID
        )
    }

    /// Перед остановкой высокочастотного (`>= 176.4 кГц`) PCM `IOProc` (`HQ NOS PCM` `705.6 <-> 768.0 кГц`) и сменой кварца ЦАП
    /// выполняет C1-гладкий увод последнего сэмпла в `0x00000000` (512 фреймов smoothstep) и прокачивает `>= 5` полных
    /// нулевых коллбэков (`delta >= 6`, `~36–40 мс` @ `4096` фреймов), полностью перекрывая `lockDelayMS 24 + 8 ms` очередь `usbaudiod`
    /// и гарантированно обнуляя DMA/I2S буферы XMOS XU208/XU316 до `IOUSBHostPipe::abortGated` без щелчка.
    private func performInBandPCMZeroFlushBeforeRateSwitchLocked(priorRateHz: Int) {
        let tickPtr = ioContextPtr.callbackTickCountAtomicPtr
        let overridePtr = ioContextPtr.transitionOverrideAtomicPtr
        let flushStartTick = amr_atomic_load_u64_relaxed(tickPtr)
        amr_atomic_store_u32_release(overridePtr, HALTransitionOverrideMode.pcmZeroUnlatch.rawValue)
        var waitedUs: Int = 0
        while waitedUs < 68_000 {
            usleep(2_000)
            waitedUs += 2_000
            let curTick = amr_atomic_load_u64_relaxed(tickPtr)
            let delta = curTick &- flushStartTick
            if waitedUs >= 36_000 && delta >= 6 {
                break
            }
            if waitedUs >= 12_000 && delta == 0 {
                break
            }
        }
    }

    internal func stopIOProcOnlyLocked(
        preparingForPCMTransition: Bool = false,
        nextSampleRateHz: Int = 0
    ) {
        let wasDoP = (ioContextPtr.pointee.isDoPModeFlag != 0)
        let priorRateHz = negotiatedFormatStorage?.sampleRateHz ?? 0
        let stoppedDeviceID = activeDeviceID
        var didStopLiveProc = false

        if let procID = ioProcID, activeDeviceID != 0 {
            if wasDoP && preparingForPCMTransition {
                performInBandDoPToPCMUnlatchLocked(priorRateHz: priorRateHz)
            } else if !wasDoP && priorRateHz > 0 && priorRateHz != nextSampleRateHz && max(priorRateHz, nextSampleRateHz) >= 176_400 {
                performInBandPCMZeroFlushBeforeRateSwitchLocked(priorRateHz: priorRateHz)
            }
            AudioDeviceStop(activeDeviceID, procID)
            AudioDeviceDestroyIOProcID(activeDeviceID, procID)
            ioProcID = nil
            didStopLiveProc = true
        }
        amr_atomic_store_u32_release(ioContextPtr.transitionOverrideAtomicPtr, HALTransitionOverrideMode.normal.rawValue)
        ioContextPtr.pointee.isDoPModeFlag = 0
        ioContextPtr.pointee.lastRenderedPCML = 0
        ioContextPtr.pointee.lastRenderedPCMR = 0
        ioContextPtr.pointee.ringView = nil
        ioContextPtr.pointee.ringBufferPtr = nil
        retainedRingBuffer = nil
        negotiatedFormatStorage = nil

        if didStopLiveProc {
            if stoppedDeviceID != 0 {
                lastStoppedUSBContext = StoppedUSBStreamContext(
                    deviceID: stoppedDeviceID,
                    sampleRateHz: priorRateHz,
                    wasDoP: wasDoP
                )
            }
            if wasDoP && preparingForPCMTransition && stoppedDeviceID != 0 {
                pendingDoPToPCMUSBBasePrimerDeviceID = stoppedDeviceID
            }
            let isHighRateCrossClockSwitch = priorRateHz > 0
                && nextSampleRateHz > 0
                && priorRateHz != nextSampleRateHz
                && max(priorRateHz, nextSampleRateHz) >= 176_400
            if (wasDoP && preparingForPCMTransition) || isHighRateCrossClockSwitch {
                // Подтверждаем фактическую остановку `kAudioDevicePropertyDeviceIsRunningSomewhere == 0` и даём `usbaudiod`
                // завершить `performStopIO` (abort `endpoint 0x01` + async explicit-feedback `endpoint 0x81`)
                // до переключения кварцевого генератора `45.1584 <-> 49.1520 МГц` (`705.6 <-> 768.0 кГц`, `BCLK = MCLK`).
                if stoppedDeviceID != 0 {
                    for _ in 0..<12 {
                        if !Self.isDeviceCurrentlyRunningSomewhere(stoppedDeviceID) {
                            break
                        }
                        usleep(8_000)
                    }
                }
                if max(priorRateHz, nextSampleRateHz) >= 352_800 {
                    usleep(95_000)
                } else {
                    usleep(55_000)
                }
            }
        }
    }

    internal func rollbackFailedStartLocked(deviceID: AudioDeviceID, streamID: AudioStreamID) {
        pendingDoPToPCMUSBBasePrimerDeviceID = 0
        lastStoppedUSBContext = nil
        amr_atomic_store_u32_release(ioContextPtr.transitionOverrideAtomicPtr, HALTransitionOverrideMode.normal.rawValue)
        ioContextPtr.pointee.isDoPModeFlag = 0
        ioContextPtr.pointee.ringView = nil
        ioContextPtr.pointee.ringBufferPtr = nil
        retainedRingBuffer = nil
        negotiatedFormatStorage = nil
        restoreMixableFormatAndControlsBeforeReleaseLocked(
            deviceID: deviceID,
            streamID: streamID,
            restoreOriginalSampleRate: true
        )
        releaseHogModeLocked(for: deviceID)
        activeDeviceID = 0
        activeStreamID = 0
        savedOriginalSampleRate = nil
        savedOriginalPhysicalFormat = nil
        savedOriginalVirtualFormat = nil
    }

    /// Бесщелчковая остановка вывода и освобождение `Hog Mode`.
    public func stopAndReleaseDevice(
        preferredRestoreSampleRateHz: Double? = nil,
        preferredRestoreBitDepth: Int? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        stopAndReleaseDeviceLocked(
            preferredRestoreSampleRateHz: preferredRestoreSampleRateHz,
            preferredRestoreBitDepth: preferredRestoreBitDepth
        )
    }

    internal func stopAndReleaseDeviceLocked(
        preferredRestoreSampleRateHz: Double? = nil,
        preferredRestoreBitDepth: Int? = nil
    ) {
        let priorNegotiatedRateHz = negotiatedFormatStorage?.sampleRateHz ?? 0
        stopIOProcOnlyLocked(
            preparingForPCMTransition: true,
            nextSampleRateHz: Int((preferredRestoreSampleRateHz ?? 48_000.0).rounded())
        )
        pendingDoPToPCMUSBBasePrimerDeviceID = 0
        lastStoppedUSBContext = nil
        if activeDeviceID != 0 {
            let wasHogged = isHoggedByUsStorage
            restoreMixableFormatAndControlsBeforeReleaseLocked(
                deviceID: activeDeviceID,
                streamID: activeStreamID,
                restoreOriginalSampleRate: false,
                preferredRestoreSampleRateHz: preferredRestoreSampleRateHz,
                preferredRestoreBitDepth: preferredRestoreBitDepth
            )
            releaseHogModeLocked(for: activeDeviceID)
            if wasHogged {
                // Allow coreaudiod HALS_Device::CanBeDefaultDevice() & AppleUSBAudioEngine UAC2 PLL to settle
                // (especially when stepping down from 352.8..768 kHz DoP/NOS) before DefaultOutputDevice switches back
                let settleUs: useconds_t = (priorNegotiatedRateHz > 192_000) ? 55_000 : 30_000
                usleep(settleUs)
            }
            activeDeviceID = 0
            activeStreamID = 0
        }
        savedOriginalSampleRate = nil
        savedOriginalPhysicalFormat = nil
        savedOriginalVirtualFormat = nil
    }
}
