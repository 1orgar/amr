//
//  SDMLinkSessionClient.swift
//  AMRMac
//
//  High-precision POSIX & Mach Real-Time client for SDM-Link v1 / sdm-ctl v0.8.1+:
//  - 8 MiB Lock-Free SPSC AudioRing (6240 * 1344 = 8,386,560 B, mlock-pinned, 0 DSP mutex/network calls)
//  - ~1 ms Micro-Batching (1..8 UDP-ISO 1360 B datagrams/tick) on THREAD_TIME_CONSTRAINT_POLICY + mach_wait_until
//  - Sub-Nanosecond Mach Clock (fracCarryNs & fracCarryAbsTicks = 0.000 ppm drift + 15 ms maxLag anti-burst clamp)
//  - Smooth 20 Hz SACK PI-PLL Pacer (600‰ target, >= 880‰ -3.5% upper relief, strict NACK/SDMV flag filtering)
//  - DSCP EF (0xB8) + 2 MiB SO_SNDBUF + 1024-Slot Selective AckNACK ARQ + E2E "SDMV" Bit-Exact Proof & Mode B TCP Fallback.
//

import CAtomicPrimitives
import Darwin
import Foundation
import os

/// Параметры текущего аудиосегмента внутри `SDM-Link v1` сессии.
public struct SDMLinkStreamSpec: Sendable, Equatable {
    public var wireFormat: SDMLinkWireFormat
    public var channels: UInt16
    /// Частота фреймов ALSA (`DSD_BitRate / 32` для Native DSD; `44100..768000` для PCM / DoP).
    public var alsaSampleRateHz: UInt32
    public var isNativeDSD: Bool
    public var isDoP: Bool
    public var useCRC32: Bool
    public var useStreamCRC32: Bool
    public var clockHoldMs: UInt16
    public var streamName: String

    public init(
        wireFormat: SDMLinkWireFormat,
        channels: UInt16 = 2,
        alsaSampleRateHz: UInt32,
        isNativeDSD: Bool,
        isDoP: Bool = false,
        useCRC32: Bool = true,
        useStreamCRC32: Bool? = nil,
        clockHoldMs: UInt16 = SDMLinkConstants.defaultClockHoldMs,
        streamName: String
    ) {
        self.wireFormat = wireFormat
        self.channels = max(1, min(8, channels))
        self.alsaSampleRateHz = max(8_000, alsaSampleRateHz)
        self.isNativeDSD = isNativeDSD
        self.isDoP = isDoP
        self.useCRC32 = useCRC32
        self.useStreamCRC32 = useStreamCRC32 ?? useCRC32
        self.clockHoldMs = clockHoldMs
        self.streamName = streamName
    }

    public var bytesPerFrame: Int {
        wireFormat.bytesPerFrame(channels: Int(channels))
    }

    /// Проверяет совпадение аппаратных параметров ALSA (при совпадении `"SDMR"` выполняется True Gapless без закрытия ЦАП).
    public func hasIdenticalALSAHardwareFormat(to other: SDMLinkStreamSpec) -> Bool {
        wireFormat == other.wireFormat
            && channels == other.channels
            && alsaSampleRateHz == other.alsaSampleRateHz
            && isNativeDSD == other.isNativeDSD
            && isDoP == other.isDoP
    }
}

/// Живая телеметрия активной сессии `SDM-Link v1`.
public struct SDMLinkSessionTelemetry: Sendable, Equatable {
    public var isConnected: Bool
    public var isUDPIsoMode: Bool
    public var isClockHoldActive: Bool
    public var sessionID: UInt16
    public var serverUDPPort: UInt16
    public var wireFormat: SDMLinkWireFormat
    public var alsaSampleRateHz: UInt32
    public var sentPackets: UInt64
    public var retransmitCount: UInt64
    public var xrunCount: UInt64
    public var bufferFillPermille: UInt16
    public var lastReconfigWasGapless: Bool
    public var pacerAdjustmentPPM: Double
    public var isStreamCRCNegotiated: Bool
    public var lastStreamCRCVerified: Bool?
    public var lastSenderStreamCRC32: UInt32
    public var lastEndpointDMACRC32: UInt32
    public var verifiedSegmentsCount: UInt64
    public var underflowSilencePackets: UInt64

    public init(
        isConnected: Bool = false,
        isUDPIsoMode: Bool = true,
        isClockHoldActive: Bool = false,
        sessionID: UInt16 = 0,
        serverUDPPort: UInt16 = SDMLinkConstants.defaultUDPPort,
        wireFormat: SDMLinkWireFormat = .s32LE,
        alsaSampleRateHz: UInt32 = 44_100,
        sentPackets: UInt64 = 0,
        retransmitCount: UInt64 = 0,
        xrunCount: UInt64 = 0,
        bufferFillPermille: UInt16 = 0,
        lastReconfigWasGapless: Bool = false,
        pacerAdjustmentPPM: Double = 0.0,
        isStreamCRCNegotiated: Bool = false,
        lastStreamCRCVerified: Bool? = nil,
        lastSenderStreamCRC32: UInt32 = 0,
        lastEndpointDMACRC32: UInt32 = 0,
        verifiedSegmentsCount: UInt64 = 0,
        underflowSilencePackets: UInt64 = 0
    ) {
        self.isConnected = isConnected
        self.isUDPIsoMode = isUDPIsoMode
        self.isClockHoldActive = isClockHoldActive
        self.sessionID = sessionID
        self.serverUDPPort = serverUDPPort
        self.wireFormat = wireFormat
        self.alsaSampleRateHz = alsaSampleRateHz
        self.sentPackets = sentPackets
        self.retransmitCount = retransmitCount
        self.xrunCount = xrunCount
        self.bufferFillPermille = bufferFillPermille
        self.lastReconfigWasGapless = lastReconfigWasGapless
        self.pacerAdjustmentPPM = pacerAdjustmentPPM
        self.isStreamCRCNegotiated = isStreamCRCNegotiated
        self.lastStreamCRCVerified = lastStreamCRCVerified
        self.lastSenderStreamCRC32 = lastSenderStreamCRC32
        self.lastEndpointDMACRC32 = lastEndpointDMACRC32
        self.verifiedSegmentsCount = verifiedSegmentsCount
        self.underflowSilencePackets = underflowSilencePackets
    }
}

public enum SDMLinkClientError: Error, LocalizedError, Sendable {
    case disallowedEndpointHost(String)
    case connectionFailed(String)
    case handshakeRejected(UInt16)
    case invalidHandshakeAck
    case sessionClosed

    public var errorDescription: String? {
        switch self {
        case .disallowedEndpointHost(let h):
            return "Disallowed non-LAN SDM-Link endpoint host: \(h)"
        case .connectionFailed(let msg):
            return "SDM-Link connection failed: \(msg)"
        case .handshakeRejected(let status):
            return String(format: "SDM-Link session rejected by endpoint (status=0x%04X)", status)
        case .invalidHandshakeAck:
            return "Invalid SDM-Link SACK handshake packet"
        case .sessionClosed:
            return "SDM-Link session is closed"
        }
    }
}

// MARK: - Lock-Free 8 MiB SPSC Byte Ring Buffer & 1024-Slot UDP Retransmit History Ring

/// Lock-Free SPSC (Single-Producer / Single-Consumer) байтовый кольцевой буфер `AudioRing`
/// (`6240 * 1344 = 8,386,560 B` ≈ `8.00 MiB` ≈ `1.486 с` потока `DSD512`), развязывающий
/// блочный DSP-конвейер (`Sinc-M 262k + 7EC`) и Mach Real-Time UDP-пейсер без мьютексов и сетевых вызовов на потоке DSP.
public final class SDMLinkSPSCByteRingBuffer: @unchecked Sendable {
    public let capacityBytes: Int
    @usableFromInline internal let storageRaw: UnsafeMutableRawPointer
    @usableFromInline internal let buffer: UnsafeMutablePointer<UInt8>
    @usableFromInline internal let indicesPtr: UnsafeMutablePointer<SPSCCacheAlignedIndices>
    private var producerLock = os_unfair_lock_s()
    private var isLockedInRAM: Bool = false

    public init(capacityBytes: Int = SDMLinkConstants.audioRingCapacityBytes) {
        let alignedCap = max(SDMLinkConstants.defaultUDPPayloadBytes, (capacityBytes / 48) * 48)
        self.capacityBytes = alignedCap
        self.storageRaw = UnsafeMutableRawPointer.allocate(byteCount: alignedCap, alignment: 64)
        self.storageRaw.initializeMemory(as: UInt8.self, repeating: 0, count: alignedCap)
        self.buffer = self.storageRaw.bindMemory(to: UInt8.self, capacity: alignedCap)

        let idxRaw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<SPSCCacheAlignedIndices>.stride,
            alignment: 128
        )
        self.indicesPtr = idxRaw.initializeMemory(
            as: SPSCCacheAlignedIndices.self,
            repeating: SPSCCacheAlignedIndices(),
            count: 1
        )

        if mlock(self.storageRaw, alignedCap) == 0 {
            self.isLockedInRAM = true
        }
        _ = mlock(idxRaw, MemoryLayout<SPSCCacheAlignedIndices>.stride)
    }

    deinit {
        if isLockedInRAM {
            munlock(storageRaw, capacityBytes)
        }
        munlock(indicesPtr, MemoryLayout<SPSCCacheAlignedIndices>.stride)
        storageRaw.deallocate()
        UnsafeMutableRawPointer(indicesPtr).deallocate()
    }

    @inlinable
    public var availableToRead: Int {
        let w = amr_atomic_load_i64_acquire(indicesPtr.writeIndexAtomicPtr)
        let r = amr_atomic_load_i64_acquire(indicesPtr.readIndexAtomicPtr)
        return max(0, Int(w - r))
    }

    @inlinable
    public var availableToWrite: Int {
        let w = amr_atomic_load_i64_acquire(indicesPtr.writeIndexAtomicPtr)
        let r = amr_atomic_load_i64_acquire(indicesPtr.readIndexAtomicPtr)
        return max(0, capacityBytes - Int(w - r))
    }

    @inlinable
    public var fillPercentage: Double {
        Double(availableToRead) * 100.0 / Double(max(1, capacityBytes))
    }

    @inlinable
    public var underrunCount: UInt64 {
        amr_atomic_load_u64_relaxed(indicesPtr.underrunCountAtomicPtr)
    }

    /// Записывает целое число стерео-фреймов (кратно `frameAlignment`) без участия потребителя и без системных вызовов.
    @discardableResult
    public func writeBytes(_ source: UnsafePointer<UInt8>, count: Int, frameAlignment: Int) -> Int {
        guard count > 0 else { return 0 }
        let bpf = max(1, frameAlignment)
        let alignedRequest = (count / bpf) * bpf
        guard alignedRequest > 0 else { return 0 }

        os_unfair_lock_lock(&producerLock)
        let wPtr = indicesPtr.writeIndexAtomicPtr
        let rPtr = indicesPtr.readIndexAtomicPtr
        let w = amr_atomic_load_i64_relaxed(wPtr)
        let r = amr_atomic_load_i64_acquire(rPtr)

        let freeSpace = max(0, capacityBytes - Int(w - r))
        let toWrite = (min(alignedRequest, freeSpace) / bpf) * bpf
        guard toWrite > 0 else {
            os_unfair_lock_unlock(&producerLock)
            return 0
        }

        let startIdx = Int(w % Int64(capacityBytes))
        let firstPart = min(toWrite, capacityBytes - startIdx)
        memcpy(buffer.advanced(by: startIdx), source, firstPart)
        if toWrite > firstPart {
            memcpy(buffer, source.advanced(by: firstPart), toWrite - firstPart)
        }
        amr_atomic_store_i64_release(wPtr, w + Int64(toWrite))
        os_unfair_lock_unlock(&producerLock)
        return toWrite
    }

    @discardableResult
    public func writeData(_ data: Data, frameAlignment: Int) -> Int {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return writeBytes(ptr, count: raw.count, frameAlignment: frameAlignment)
        }
    }

    /// 100% Lock-Free чтение ровно `count` байт на Mach RT потоке `pacerThreadMain`.
    @inlinable
    public func readExact(into destination: UnsafeMutablePointer<UInt8>, count: Int) -> Bool {
        guard count > 0 && count <= capacityBytes else { return false }
        let rPtr = indicesPtr.readIndexAtomicPtr
        let wPtr = indicesPtr.writeIndexAtomicPtr
        let r = amr_atomic_load_i64_relaxed(rPtr)
        let w = amr_atomic_load_i64_acquire(wPtr)

        guard Int(w - r) >= count else {
            return false
        }

        let startIdx = Int(r % Int64(capacityBytes))
        let firstPart = min(count, capacityBytes - startIdx)
        memcpy(destination, buffer.advanced(by: startIdx), firstPart)
        if count > firstPart {
            memcpy(destination.advanced(by: firstPart), buffer, count - firstPart)
        }
        amr_atomic_store_i64_release(rPtr, r + Int64(count))
        return true
    }

    /// Сбрасывает накопленные байты со стороны потребителя (вызывается исключительно потоком-потребителем или под барьером).
    public func discardAllFromConsumer() {
        let w = amr_atomic_load_i64_acquire(indicesPtr.writeIndexAtomicPtr)
        amr_atomic_store_i64_release(indicesPtr.readIndexAtomicPtr, w)
    }

    /// Гарантирует кратность оставшихся байт новому размеру стерео-фрейма `frameAlignment` (вызывается под барьером).
    public func ensureConsumerAlignment(frameAlignment: Int) {
        let bpf = max(1, frameAlignment)
        let w = amr_atomic_load_i64_acquire(indicesPtr.writeIndexAtomicPtr)
        let r = amr_atomic_load_i64_relaxed(indicesPtr.readIndexAtomicPtr)
        let avail = max(0, Int(w - r))
        if (avail % bpf) != 0 {
            amr_atomic_store_i64_release(indicesPtr.readIndexAtomicPtr, w)
        }
    }

    /// Переносит преднакопленные фреймы из временного `staging` буфера в текущее кольцо (с опциональным потолком `maxAdoptedBytes`,
    /// чтобы при длительном рукопожатии не затапливать `4 MiB` `sdmRingPipe` приёмника устаревшим бэклогом, сохраняя первые ноты `0:00`).
    public func adoptBytesFromStagingConsumer(
        _ staging: SDMLinkSPSCByteRingBuffer,
        frameAlignment: Int,
        maxAdoptedBytes: Int? = nil
    ) {
        let bpf = max(1, frameAlignment)
        let rPtr = staging.indicesPtr.readIndexAtomicPtr
        let wPtr = staging.indicesPtr.writeIndexAtomicPtr
        let r = amr_atomic_load_i64_relaxed(rPtr)
        let w = amr_atomic_load_i64_acquire(wPtr)
        let totalAvail = (max(0, Int(w - r)) / bpf) * bpf
        guard totalAvail > 0 else { return }

        let toCopy: Int
        if let cap = maxAdoptedBytes, cap > 0, totalAvail > cap {
            toCopy = max(bpf, (cap / bpf) * bpf)
        } else {
            toCopy = totalAvail
        }

        let startIdx = Int(r % Int64(staging.capacityBytes))
        let firstPart = min(toCopy, staging.capacityBytes - startIdx)
        var totalMoved = writeBytes(staging.buffer.advanced(by: startIdx), count: firstPart, frameAlignment: bpf)
        if toCopy > firstPart && totalMoved == firstPart {
            totalMoved += writeBytes(staging.buffer, count: toCopy - firstPart, frameAlignment: bpf)
        }
        // Advance consumer past all staged bytes when capped so excess backlog never leaks later
        let consumed = (toCopy < totalAvail && totalMoved == toCopy) ? totalAvail : totalMoved
        amr_atomic_store_i64_release(rPtr, r + Int64(consumed))
    }
}

internal final class SDMLinkHistoryRing: @unchecked Sendable {
    internal static let slotCount = SDMLinkConstants.historyRingSlots // 1024 slots (~244 ms @ DSD512)
    internal static let slotStride = SDMLinkConstants.maxUDPPayloadBytes

    private var lock = os_unfair_lock_s()
    private let storageRaw: UnsafeMutableRawPointer
    private let buffer: UnsafeMutablePointer<UInt8>
    private let byteLength: Int
    private var isLockedInRAM: Bool = false
    private var seqTable = [UInt32](repeating: 0, count: slotCount)
    private var lenTable = [UInt16](repeating: 0, count: slotCount)
    private var validTable = [Bool](repeating: false, count: slotCount)

    init() {
        let len = Self.slotCount * Self.slotStride
        self.byteLength = len
        self.storageRaw = UnsafeMutableRawPointer.allocate(byteCount: len, alignment: 64)
        self.storageRaw.initializeMemory(as: UInt8.self, repeating: 0, count: len)
        self.buffer = self.storageRaw.bindMemory(to: UInt8.self, capacity: len)
        if mlock(self.storageRaw, len) == 0 {
            self.isLockedInRAM = true
        }
    }

    deinit {
        if isLockedInRAM {
            munlock(storageRaw, byteLength)
        }
        storageRaw.deallocate()
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        for i in 0..<Self.slotCount {
            seqTable[i] = 0
            lenTable[i] = 0
            validTable[i] = false
        }
        os_unfair_lock_unlock(&lock)
    }

    func store(seq: UInt32, payload: UnsafePointer<UInt8>, length: Int) {
        guard length > 0 && length <= Self.slotStride else { return }
        let idx = Int(seq) & (Self.slotCount - 1)
        os_unfair_lock_lock(&lock)
        seqTable[idx] = seq
        lenTable[idx] = UInt16(length)
        validTable[idx] = true
        memcpy(buffer.advanced(by: idx * Self.slotStride), payload, length)
        os_unfair_lock_unlock(&lock)
    }

    func copyIfPresent(seq: UInt32, into dst: UnsafeMutablePointer<UInt8>) -> Int? {
        let idx = Int(seq) & (Self.slotCount - 1)
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard validTable[idx] && seqTable[idx] == seq else { return nil }
        let len = Int(lenTable[idx])
        guard len > 0 && len <= Self.slotStride else { return nil }
        memcpy(dst, buffer.advanced(by: idx * Self.slotStride), len)
        return len
    }
}

// MARK: - SDM-Link v1 Session Client

public final class SDMLinkSessionClient: @unchecked Sendable {
    private static let maxTCPPayloadBytes: Int = 4096 * 32 // 131,072 B (8ch 32-bit max per Spec §3.1)
    private static let udpCircuitBreakerTimeoutNs: UInt64 = SDMLinkConstants.udpCircuitBreakerTimeoutNs // 3.0s RFC 8085 §3.1.10 MUST
    private static let pacerFlagTerminateOrClosed: UInt32 = 0x01
    private static let pacerFlagBarrierRequested: UInt32 = 0x02

    public let endpoint: SDMLinkEndpointInfo
    public let audioRing: SDMLinkSPSCByteRingBuffer
    public let enableLiveZeroDCUnderflowGuard: Bool
    public var onPeerDisconnected: (@Sendable () -> Void)?
    private let allowLoopbackForTesting: Bool
    private let effectiveUDPCircuitBreakerTimeoutNs: UInt64
    private let effectiveInitialPrefillMs: Int

    private var ctrlFD: Int32 = -1
    private var udpFD: Int32 = -1
    private var wakeupPipeReadFD: Int32 = -1
    private var wakeupPipeWriteFD: Int32 = -1

    private var mutex = pthread_mutex_t()
    private var cond = pthread_cond_t()

    // Lock-free atomic control flags for Mach RT `pacerThreadMain` & DSP `enqueueAudioBytes` (0 mutex locks on hot path)
    private let _pacerStateFlagsAtomic: UnsafeMutablePointer<UInt32>
    private let _drainRequestedAtomic: UnsafeMutablePointer<UInt32>
    private let _activeBytesPerFrameAtomic: UnsafeMutablePointer<UInt32>
    private let _clockHoldFlagAtomic: UnsafeMutablePointer<UInt32>

    private let historyRing = SDMLinkHistoryRing()

    private var pacerThread: pthread_t?
    private var ctrlReaderThread: pthread_t?
    private var threadsStarted = false
    private var shouldTerminate = false
    private var peerClosedLocked = false
    private var barrierOwnerActive = false
    private var barrierRequested = false
    private var pacerParked = false
    private var ctrlReaderParked = false

    private var activeSpec: SDMLinkStreamSpec
    private var isUDPIsoMode: Bool = true
    private var sessionID: UInt16 = 0
    private var serverUDPPort: UInt16 = SDMLinkConstants.defaultUDPPort
    private var currentSeq: UInt32 = 0
    private var segmentSentPackets: UInt64 = 0
    private var chunkPayloadBytes: Int = SDMLinkConstants.defaultUDPPayloadBytes
    private var periodFrames: UInt32 = 168
    private var nominalStepNs: Double = 238_095.238

    // Telemetry, PI-PLL pacer & E2E StreamCRC32 state (protected by telemetryLock)
    private var telemetryLock = os_unfair_lock_s()
    private var _bufferFillPermille: UInt16 = 600
    private var _piPacer = SDMLinkPIPacer()
    private var _xrunCount: UInt64 = 0
    private var _retransmitCount: UInt64 = 0
    private var _sentPackets: UInt64 = 0
    private var _lastReconfigWasGapless: Bool = false
    private var _isStreamCRCNegotiated: Bool = false
    private var _segmentStreamCRC32: UInt32 = 0
    private var _segmentStreamCRCTainted: Bool = false
    private var _lastStreamCRCVerified: Bool? = nil
    private var _lastSenderStreamCRC32: UInt32 = 0
    private var _lastEndpointDMACRC32: UInt32 = 0
    private var _verifiedSegmentsCount: UInt64 = 0
    private var _underflowSilencePackets: UInt64 = 0
    private var _peerClosedConnection: Bool = false
    private var _didNotifyPeerDisconnected: Bool = false
    private var _lastControlAckMonoNs: UInt64 = 0

    public init(
        endpoint: SDMLinkEndpointInfo,
        initialSpec: SDMLinkStreamSpec,
        adoptedAudioRing: SDMLinkSPSCByteRingBuffer? = nil,
        initialPrefillMsOverride: Int? = nil,
        allowLoopbackForTesting: Bool = false,
        udpCircuitBreakerTimeoutNsOverride: UInt64? = nil,
        enableLiveZeroDCUnderflowGuard: Bool = false
    ) throws {
        let normalizedHost = DLNADiscoveryManager.normalizeLiteralIP(endpoint.host) ?? ""
        let isLoopback = (normalizedHost == "127.0.0.1" || normalizedHost == "::1")
        guard !normalizedHost.isEmpty,
              (DLNADiscoveryManager.isAllowedLANHostIP(normalizedHost) || (allowLoopbackForTesting && isLoopback)) else {
            throw SDMLinkClientError.disallowedEndpointHost(endpoint.host)
        }

        var normalizedEndpoint = endpoint
        normalizedEndpoint.host = normalizedHost
        self.endpoint = normalizedEndpoint
        self.activeSpec = initialSpec
        self.audioRing = adoptedAudioRing ?? SDMLinkSPSCByteRingBuffer()
        self.enableLiveZeroDCUnderflowGuard = enableLiveZeroDCUnderflowGuard
        self.allowLoopbackForTesting = allowLoopbackForTesting
        self.effectiveUDPCircuitBreakerTimeoutNs = udpCircuitBreakerTimeoutNsOverride
            ?? (allowLoopbackForTesting ? 0 : Self.udpCircuitBreakerTimeoutNs)
        self.effectiveInitialPrefillMs = max(
            0,
            initialPrefillMsOverride ?? (allowLoopbackForTesting ? 0 : SDMLinkConstants.liveInitialPrefillMs)
        )

        self._pacerStateFlagsAtomic = .allocate(capacity: 1)
        self._pacerStateFlagsAtomic.initialize(to: 0)
        self._drainRequestedAtomic = .allocate(capacity: 1)
        self._drainRequestedAtomic.initialize(to: 0)
        self._activeBytesPerFrameAtomic = .allocate(capacity: 1)
        self._activeBytesPerFrameAtomic.initialize(to: UInt32(max(1, initialSpec.bytesPerFrame)))
        self._clockHoldFlagAtomic = .allocate(capacity: 1)
        self._clockHoldFlagAtomic.initialize(to: 0)

        pthread_mutex_init(&mutex, nil)
        pthread_cond_init(&cond, nil)

        var pipeFDs: [Int32] = [-1, -1]
        if pipe(&pipeFDs) == 0 {
            wakeupPipeReadFD = pipeFDs[0]
            wakeupPipeWriteFD = pipeFDs[1]
            let rFlags = fcntl(wakeupPipeReadFD, F_GETFL, 0)
            if rFlags >= 0 { _ = fcntl(wakeupPipeReadFD, F_SETFL, rFlags | O_NONBLOCK) }
            let wFlags = fcntl(wakeupPipeWriteFD, F_GETFL, 0)
            if wFlags >= 0 { _ = fcntl(wakeupPipeWriteFD, F_SETFL, wFlags | O_NONBLOCK) }
        }

        do {
            try connectAndHandshakeInitialSession()
            startWorkerThreads()
        } catch {
            // Phase-2 throwing init invokes `deinit` automatically: close sockets/pipe here,
            // leaving `pthread_cond_destroy`, `pthread_mutex_destroy`, and atomic pointer deallocation strictly to `deinit`.
            shouldTerminate = true
            amr_atomic_store_u32_release(_pacerStateFlagsAtomic, Self.pacerFlagTerminateOrClosed)
            closeSocketsOnly()
            cleanupWakeupPipe()
            throw error
        }
    }

    deinit {
        closeGracefully(sendEOS: false)
        pthread_cond_destroy(&cond)
        pthread_mutex_destroy(&mutex)
        _pacerStateFlagsAtomic.deallocate()
        _drainRequestedAtomic.deallocate()
        _activeBytesPerFrameAtomic.deallocate()
        _clockHoldFlagAtomic.deallocate()
    }

    @inline(__always)
    private func syncPacerStateFlagsLocked() {
        var flags: UInt32 = 0
        if shouldTerminate || peerClosedLocked {
            flags |= Self.pacerFlagTerminateOrClosed
        }
        if barrierRequested {
            flags |= Self.pacerFlagBarrierRequested
        }
        amr_atomic_store_u32_release(_pacerStateFlagsAtomic, flags)
    }

    public var currentSpec: SDMLinkStreamSpec {
        pthread_mutex_lock(&mutex)
        defer { pthread_mutex_unlock(&mutex) }
        return activeSpec
    }

    public var isHealthyAndConnected: Bool {
        os_unfair_lock_lock(&telemetryLock)
        let peerClosed = _peerClosedConnection
        os_unfair_lock_unlock(&telemetryLock)
        pthread_mutex_lock(&mutex)
        let open = (ctrlFD >= 0 && !shouldTerminate && !peerClosed)
        pthread_mutex_unlock(&mutex)
        return open
    }

    public func telemetrySnapshot() -> SDMLinkSessionTelemetry {
        os_unfair_lock_lock(&telemetryLock)
        let fill = _bufferFillPermille
        let adjPPM = _piPacer.adjustmentPPM
        let xruns = _xrunCount
        let retrans = _retransmitCount
        let sent = _sentPackets
        let gapless = _lastReconfigWasGapless
        let streamCRCNegotiated = _isStreamCRCNegotiated
        let streamCRCVerified = _lastStreamCRCVerified
        let senderStreamCRC = _lastSenderStreamCRC32
        let endpointDMACRC = _lastEndpointDMACRC32
        let verifiedSegs = _verifiedSegmentsCount
        let underflowPkts = _underflowSilencePackets
        let peerClosed = _peerClosedConnection
        os_unfair_lock_unlock(&telemetryLock)

        let held = (amr_atomic_load_u32_acquire(_clockHoldFlagAtomic) != 0)
        pthread_mutex_lock(&mutex)
        let connected = (ctrlFD >= 0 && !shouldTerminate && !peerClosed)
        let udpMode = isUDPIsoMode
        let sid = sessionID
        let uPort = serverUDPPort
        let spec = activeSpec
        pthread_mutex_unlock(&mutex)

        return SDMLinkSessionTelemetry(
            isConnected: connected,
            isUDPIsoMode: udpMode,
            isClockHoldActive: held,
            sessionID: sid,
            serverUDPPort: uPort,
            wireFormat: spec.wireFormat,
            alsaSampleRateHz: spec.alsaSampleRateHz,
            sentPackets: sent,
            retransmitCount: retrans,
            xrunCount: xruns,
            bufferFillPermille: fill,
            lastReconfigWasGapless: gapless,
            pacerAdjustmentPPM: adjPPM,
            isStreamCRCNegotiated: streamCRCNegotiated,
            lastStreamCRCVerified: streamCRCVerified,
            lastSenderStreamCRC32: senderStreamCRC,
            lastEndpointDMACRC32: endpointDMACRC,
            verifiedSegmentsCount: verifiedSegs,
            underflowSilencePackets: underflowPkts
        )
    }

    // MARK: - Lock-Free Audio Byte Enqueue & Seek Flush

    public func enqueueAudioBytes(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            enqueueAudioBytes(ptr, count: raw.count)
        }
    }

    /// Неблокирующая запись готовых аудиофреймов в `8 MiB` SPSC `AudioRing` (0 сетевых вызовов, 0 `pthread_mutex_lock`!).
    public func enqueueAudioBytes(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard count > 0 else { return }
        guard (amr_atomic_load_u32_acquire(_pacerStateFlagsAtomic) & Self.pacerFlagTerminateOrClosed) == 0 else {
            return
        }
        let bpf = Int(max(1, amr_atomic_load_u32_acquire(_activeBytesPerFrameAtomic)))
        let written = audioRing.writeBytes(bytes, count: count, frameAlignment: bpf)
        if written > 0 && amr_atomic_load_u32_acquire(_clockHoldFlagAtomic) != 0 {
            amr_atomic_store_u32_release(_clockHoldFlagAtomic, 0)
        }
    }

    /// Мгновенно сбрасывает непереданный локальный `AudioRing` (например, при `Seek`), соблюдая строгое SPSC-владение `readIndex`.
    public func flushBufferedAudio() {
        if (try? acquireWorkerBarrier()) != nil {
            audioRing.discardAllFromConsumer()
            releaseWorkerBarrier()
            return
        }
        pthread_mutex_lock(&mutex)
        let safeToDiscard = !threadsStarted || pacerParked
        pthread_mutex_unlock(&mutex)
        if safeToDiscard {
            audioRing.discardAllFromConsumer()
        }
    }

    // MARK: - In-Band Online Reconfiguration ("SDMR") & Clock-Hold ("SDMH")

    /// Бесшовно переключает трек (`AckGapless`) или меняет частоту/формат (`PCM <-> DSD`, `44.1k <-> 96k/192k/DSD512`)
    /// внутри текущего TCP/UDP соединения командой `"SDMR"` (`0x53444D52`).
    @discardableResult
    public func reconfigureInBand(
        newSpec: SDMLinkStreamSpec,
        drainBufferedAudioFirst: Bool = false,
        adoptedPrefillStagingRing: SDMLinkSPSCByteRingBuffer? = nil,
        onAdoptStagingUnderWorkerBarrier: (() -> Void)? = nil,
        shouldAbortWait: (() -> Bool)? = nil
    ) throws -> Bool {
        if drainBufferedAudioFirst {
            amr_atomic_store_u32_release(_drainRequestedAtomic, 1)
        }
        defer {
            if drainBufferedAudioFirst {
                amr_atomic_store_u32_release(_drainRequestedAtomic, 0)
            }
        }
        if drainBufferedAudioFirst {
            waitForFIFOToDrainBelowChunk(maxWaitMs: 65, manageDrainFlag: false, shouldAbortWait: shouldAbortWait)
        }

        try acquireWorkerBarrier()
        defer { releaseWorkerBarrier() }

        pthread_mutex_lock(&mutex)
        guard ctrlFD >= 0 && !shouldTerminate && !peerClosedLocked else {
            pthread_mutex_unlock(&mutex)
            throw SDMLinkClientError.sessionClosed
        }

        // Flush any remaining sub-chunk bytes from previous format so frame stride never mixes
        if !drainBufferedAudioFirst || !activeSpec.hasIdenticalALSAHardwareFormat(to: newSpec) {
            audioRing.discardAllFromConsumer()
        } else {
            audioRing.ensureConsumerAlignment(frameAlignment: newSpec.bytesPerFrame)
        }

        let cfd = ctrlFD
        let ufd = udpFD
        let curUseCRC = activeSpec.useCRC32
        let oldSessionID = sessionID
        let oldLastSeq = currentSeq
        let curUDPMode = isUDPIsoMode
        let expectedUPort: UInt16 = (serverUDPPort > 0) ? serverUDPPort : endpoint.udpPort
        pthread_mutex_unlock(&mutex)

        drainPendingNonBlockingControlAcks(ctrlFD: cfd, udpFD: ufd, sessionID: oldSessionID, useCRC32: curUseCRC)

        if drainBufferedAudioFirst {
            _ = verifySegmentUnderBarrierIfEligible(
                ctrlFD: cfd,
                udpFD: ufd,
                sessionID: oldSessionID,
                useCRC32: curUseCRC,
                lastSentSeq: oldLastSeq,
                timeoutMs: 250
            )
        }

        let reconfigCtrl = SDMLinkPacketHeader.control(seq: oldLastSeq &+ 1, command: .reconfig).encode()
        let (segHeader, reqPayloadBytes) = makeSegmentHeader(spec: newSpec, requestUDPIso: curUDPMode)
        var combinedPayload = Data()
        combinedPayload.reserveCapacity(reconfigCtrl.count + segHeader.count)
        combinedPayload.append(reconfigCtrl)
        combinedPayload.append(segHeader)

        guard Self.writeAll(fd: cfd, data: combinedPayload) else {
            markPeerClosed()
            throw SDMLinkClientError.connectionFailed("Failed to send SDMR in-band reconfig header")
        }

        let handshakeAck = try readHandshakeAckSkippingInFlightAcks(
            ctrlFD: cfd,
            udpFD: ufd,
            previousSessionID: oldSessionID,
            expectedUDPPort: expectedUPort,
            useCRC32: curUseCRC,
            expectUDPIso: curUDPMode
        )
        if handshakeAck.statusFlags.contains(.rejected) {
            throw SDMLinkClientError.handshakeRejected(handshakeAck.statusFlags.rawValue)
        }

        try applyNegotiatedSegment(
            spec: newSpec,
            ack: handshakeAck,
            requestedPayloadBytes: reqPayloadBytes,
            lockMutex: true
        )
        if let adoptBarrierHook = onAdoptStagingUnderWorkerBarrier {
            adoptBarrierHook()
        } else if let staging = adoptedPrefillStagingRing {
            audioRing.adoptBytesFromStagingConsumer(staging, frameAlignment: newSpec.bytesPerFrame)
        }
        return handshakeAck.statusFlags.contains(.gapless)
    }

    /// Выполняет сквозную сверку побитовой точности (`"SDMV"`, Spec §11.5) текущего сегмента с ALSA DMA буфером приёмника.
    @discardableResult
    public func verifyCurrentSegmentStreamCRC(
        drainBufferedAudioFirst: Bool = true,
        timeoutMs: Int32 = 350
    ) -> (verified: Bool, senderCRC32: UInt32, endpointDMACRC32: UInt32)? {
        if drainBufferedAudioFirst {
            amr_atomic_store_u32_release(_drainRequestedAtomic, 1)
        }
        defer {
            if drainBufferedAudioFirst {
                amr_atomic_store_u32_release(_drainRequestedAtomic, 0)
            }
        }
        if drainBufferedAudioFirst {
            waitForFIFOToDrainBelowChunk(maxWaitMs: 220, manageDrainFlag: false)
        }
        guard (try? acquireWorkerBarrier()) != nil else { return nil }
        defer { releaseWorkerBarrier() }

        pthread_mutex_lock(&mutex)
        guard ctrlFD >= 0 && !shouldTerminate && !peerClosedLocked else {
            pthread_mutex_unlock(&mutex)
            return nil
        }
        let cfd = ctrlFD
        let ufd = udpFD
        let sid = sessionID
        let useCRC = activeSpec.useCRC32
        let lastSeq = currentSeq
        pthread_mutex_unlock(&mutex)

        drainPendingNonBlockingControlAcks(ctrlFD: cfd, udpFD: ufd, sessionID: sid, useCRC32: useCRC)
        return verifySegmentUnderBarrierIfEligible(
            ctrlFD: cfd,
            udpFD: ufd,
            sessionID: sid,
            useCRC32: useCRC,
            lastSentSeq: lastSeq,
            timeoutMs: timeoutMs
        )
    }

    private func verifySegmentUnderBarrierIfEligible(
        ctrlFD: Int32,
        udpFD: Int32,
        sessionID: UInt16,
        useCRC32: Bool,
        lastSentSeq: UInt32,
        timeoutMs: Int32
    ) -> (verified: Bool, senderCRC32: UInt32, endpointDMACRC32: UInt32)? {
        guard ctrlFD >= 0 && lastSentSeq > 0 else { return nil }

        let (eligible, expectedCRC): (Bool, UInt32) = {
            os_unfair_lock_lock(&telemetryLock)
            let ok = _isStreamCRCNegotiated && !_segmentStreamCRCTainted
            let crc = _segmentStreamCRC32
            if ok {
                // Consume current segment proof once so consecutive calls before new audio don't double-verify a zeroed receiver accumulator
                _segmentStreamCRCTainted = true
                _lastSenderStreamCRC32 = crc
            }
            os_unfair_lock_unlock(&telemetryLock)
            return (ok, crc)
        }()
        guard eligible else { return nil }

        let verifyPkt = SDMLinkPacketHeader.encodeVerify(seq: lastSentSeq &+ 1, streamCRC32: expectedCRC)
        guard Self.writeAll(fd: ctrlFD, data: verifyPkt) else {
            markPeerClosed()
            return nil
        }

        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: SDMLinkConstants.udpHeaderBytes + SDMLinkConstants.maxUDPPayloadBytes)
        defer { scratch.deallocate() }

        let deadlineMs = Self.monotonicMillis() + Int64(max(30, timeoutMs))
        for _ in 0..<128 {
            let remMs = Int32(max(0, deadlineMs - Self.monotonicMillis()))
            if remMs <= 0 { break }
            var pfd = pollfd(fd: ctrlFD, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remMs)
            if pr <= 0 { break }
            if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 && (pfd.revents & Int16(POLLIN)) == 0 {
                markPeerClosed()
                return nil
            }
            guard (pfd.revents & Int16(POLLIN)) != 0 else { continue }
            guard let ack = Self.readExactAck(fd: ctrlFD, timeoutMs: 200) else {
                markPeerClosed()
                return nil
            }
            processRuntimeAck(ack, udpFD: udpFD, sessionID: sessionID, useCRC32: useCRC32, retransmitScratch: scratch)
            if ack.statusFlags.contains(.verified) {
                let matched = (ack.bufferFillPermille == 1)
                if matched {
                    NSLog("[SDMLink] ✅ End-to-End Bit-Perfect ALSA DMA CRC32 verified (0x%08X) on %@:%u",
                          ack.ackSeq, endpoint.host, endpoint.tcpPort)
                } else {
                    NSLog("[SDMLink] ⚠️ End-to-End ALSA DMA CRC32 mismatch on %@:%u (sender=0x%08X endpoint=0x%08X)",
                          endpoint.host, endpoint.tcpPort, expectedCRC, ack.ackSeq)
                }
                return (matched, expectedCRC, ack.ackSeq)
            }
        }
        return nil
    }

    /// Отправляет In-Band команду `"SDMH"` (`0x53444D48`) для удержания PLL ЦАПа clickless-тишиной (`0x69` DSD / `0x00` PCM).
    @discardableResult
    public func sendClockHold(flushLocalFIFO: Bool = false) -> Bool {
        guard endpoint.supportsClockHold else { return false }
        guard (try? acquireWorkerBarrier()) != nil else { return false }
        defer { releaseWorkerBarrier() }

        if flushLocalFIFO {
            audioRing.discardAllFromConsumer()
        }

        pthread_mutex_lock(&mutex)
        guard ctrlFD >= 0 && !shouldTerminate && !peerClosedLocked else {
            pthread_mutex_unlock(&mutex)
            return false
        }
        let cfd = ctrlFD
        let ufd = udpFD
        let sid = sessionID
        let useCRC = activeSpec.useCRC32
        let nextSeq = currentSeq &+ 1
        pthread_mutex_unlock(&mutex)

        drainPendingNonBlockingControlAcks(ctrlFD: cfd, udpFD: ufd, sessionID: sid, useCRC32: useCRC)

        let pkt = SDMLinkPacketHeader.control(seq: nextSeq, command: .clockHold).encode()
        let ok = Self.writeAll(fd: cfd, data: pkt)
        if ok {
            amr_atomic_store_u32_release(_clockHoldFlagAtomic, 1)
            os_unfair_lock_lock(&telemetryLock)
            _lastControlAckMonoNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            // Receiver injects zero-DC silence into ALSA DMA during SDMH hold, so skip E2E StreamCRC32 on this paused segment
            _segmentStreamCRCTainted = true
            os_unfair_lock_unlock(&telemetryLock)
        } else {
            markPeerClosed()
        }
        return ok
    }

    // MARK: - Graceful EOS Teardown (with Automatic Tail Drain & "SDMV" Bit-Exact Verification)

    public func closeGracefully(sendEOS: Bool = true) {
        if sendEOS {
            amr_atomic_store_u32_release(_drainRequestedAtomic, 1)
        }
        defer {
            if sendEOS {
                amr_atomic_store_u32_release(_drainRequestedAtomic, 0)
            }
        }
        if sendEOS {
            let canDrainTail: Bool = {
                pthread_mutex_lock(&mutex)
                let ok = threadsStarted && !shouldTerminate && !peerClosedLocked && ctrlFD >= 0
                pthread_mutex_unlock(&mutex)
                return ok
            }()
            if canDrainTail {
                waitForFIFOToDrainBelowChunk(maxWaitMs: 200, manageDrainFlag: false)
            }
        }

        pthread_mutex_lock(&mutex)
        if shouldTerminate && !threadsStarted && ctrlFD < 0 && !barrierOwnerActive {
            pthread_mutex_unlock(&mutex)
            return
        }
        shouldTerminate = true
        syncPacerStateFlagsLocked()
        while barrierOwnerActive {
            pthread_cond_wait(&cond, &mutex)
        }
        barrierRequested = false
        syncPacerStateFlagsLocked()
        let pt = pacerThread
        let ct = ctrlReaderThread
        pacerThread = nil
        ctrlReaderThread = nil
        pthread_cond_broadcast(&cond)
        pthread_mutex_unlock(&mutex)

        wakeControlReaderPipe()

        if let pt {
            pthread_join(pt, nil)
        }
        if let ct {
            pthread_join(ct, nil)
        }

        pthread_mutex_lock(&mutex)
        if pacerThread == nil && ctrlReaderThread == nil {
            threadsStarted = false
        }
        let cfd = ctrlFD
        let ufd = udpFD
        let udpMode = isUDPIsoMode
        let sid = sessionID
        let finalSentSeq = currentSeq
        let eosSeq = finalSentSeq &+ 1
        let useCRC = activeSpec.useCRC32
        let peerWasClosed = peerClosedLocked
        ctrlFD = -1
        udpFD = -1
        pthread_mutex_unlock(&mutex)

        if sendEOS && cfd >= 0 && !peerWasClosed {
            drainPendingNonBlockingControlAcks(ctrlFD: cfd, udpFD: ufd, sessionID: sid, useCRC32: useCRC)
            _ = verifySegmentUnderBarrierIfEligible(
                ctrlFD: cfd,
                udpFD: ufd,
                sessionID: sid,
                useCRC32: useCRC,
                lastSentSeq: finalSentSeq,
                timeoutMs: 180
            )

            if udpMode && ufd >= 0 {
                var udpEOS = [UInt8](repeating: 0, count: SDMLinkConstants.udpHeaderBytes)
                let hdr = SDMLinkUDPPacketHeader(sessionID: sid, seq: eosSeq, payloadLen: 0, flags: .eos, crc32: 0)
                udpEOS.withUnsafeMutableBufferPointer { ptr in
                    if let base = ptr.baseAddress { hdr.write(into: base) }
                }
                _ = udpEOS.withUnsafeBufferPointer { ptr in
                    Darwin.send(ufd, ptr.baseAddress!, ptr.count, 0)
                }
            }
            let tcpEOS = SDMLinkPacketHeader.control(seq: eosSeq, command: .eos).encode()
            _ = Self.writeAll(fd: cfd, data: tcpEOS)

            // Wait up to 220 ms for server tail drain & TCP close
            var pfd = pollfd(fd: cfd, events: Int16(POLLIN), revents: 0)
            let deadlineMs = Self.monotonicMillis() + 220
            var scratch = [UInt8](repeating: 0, count: 64)
            while true {
                let rem = Int32(max(0, deadlineMs - Self.monotonicMillis()))
                if rem <= 0 { break }
                let pr = Darwin.poll(&pfd, 1, rem)
                if pr <= 0 { break }
                let n = Darwin.recv(cfd, &scratch, scratch.count, 0)
                if n <= 0 { break }
            }
        }

        if ufd >= 0 { Darwin.close(ufd) }
        if cfd >= 0 { Darwin.close(cfd) }
        cleanupWakeupPipe()
    }

    // MARK: - Connection & Handshake Setup

    private func connectAndHandshakeInitialSession() throws {
        let wantUDP = endpoint.supportsUDPIso
        do {
            try openControlAndNegotiate(requestUDPIso: wantUDP)
        } catch where wantUDP && endpoint.supportsTCP {
            if case SDMLinkClientError.handshakeRejected(let code) = error {
                NSLog("[SDMLink] ⚠️ UDP-ISO rejected (0x%04X) on %@:%u — falling back to Mode B Pure TCP", code, endpoint.host, endpoint.tcpPort)
            } else {
                NSLog("[SDMLink] ⚠️ UDP-ISO setup failed (%@) on %@:%u — falling back to Mode B Pure TCP", error.localizedDescription, endpoint.host, endpoint.tcpPort)
            }
            closeSocketsOnly()
            try openControlAndNegotiate(requestUDPIso: false)
        }
    }

    private func openControlAndNegotiate(requestUDPIso: Bool) throws {
        let cfd = try Self.connectTCPWithTimeout(host: endpoint.host, port: endpoint.tcpPort, timeoutMs: 3_000)
        self.ctrlFD = cfd

        let (hdrData, reqPayloadBytes) = makeSegmentHeader(spec: activeSpec, requestUDPIso: requestUDPIso)
        guard Self.writeAll(fd: cfd, data: hdrData) else {
            throw SDMLinkClientError.connectionFailed("Failed writing SessionHeader")
        }

        guard let ack = Self.readExactAck(fd: cfd, timeoutMs: 4_000) else {
            throw SDMLinkClientError.invalidHandshakeAck
        }
        if ack.statusFlags.contains(.rejected) {
            throw SDMLinkClientError.handshakeRejected(ack.statusFlags.rawValue)
        }

        try applyNegotiatedSegment(spec: activeSpec, ack: ack, requestedPayloadBytes: reqPayloadBytes, lockMutex: false)
    }

    private func makeSegmentHeader(spec: SDMLinkStreamSpec, requestUDPIso: Bool) -> (Data, Int) {
        let bpf = max(1, spec.bytesPerFrame)
        let payloadBytes: Int
        let period: UInt32

        if requestUDPIso {
            let baseMTUChunk = endpoint.udpPayloadBytes
            let frames = max(1, baseMTUChunk / bpf)
            payloadBytes = frames * bpf
            period = UInt32(frames)
        } else {
            // Mode B Pure TCP: ~10 ms block aligned to 168 frames
            let approx10msFrames = max(168, Int(spec.alsaSampleRateHz) / 100)
            let alignedFrames = min(4096, max(168, (approx10msFrames / 24) * 24))
            payloadBytes = alignedFrames * bpf
            period = UInt32(alignedFrames)
        }

        var flags: SDMLinkSessionFlags = []
        if spec.isNativeDSD { flags.insert(.dsd) }
        if spec.isDoP { flags.insert(.dop) }
        if spec.useCRC32 {
            flags.insert(.crc32)
            if spec.useStreamCRC32 {
                flags.insert(.streamCRC)
            }
        }
        if requestUDPIso { flags.insert(.udpIso) }
        if endpoint.supportsClockHold && spec.clockHoldMs > 0 {
            flags.insert(.clockHold)
        }

        let header = SDMLinkSessionHeader(
            version: SDMLinkConstants.protocolVersion,
            flags: flags,
            format: spec.wireFormat,
            channels: spec.channels,
            sampleRate: spec.alsaSampleRateHz,
            periodFrames: period,
            clockHoldMs: (endpoint.supportsClockHold ? spec.clockHoldMs : 0),
            streamName: spec.streamName
        )
        return (header.encode(), payloadBytes)
    }

    private func applyNegotiatedSegment(
        spec: SDMLinkStreamSpec,
        ack: SDMLinkAckPacket,
        requestedPayloadBytes: Int,
        lockMutex: Bool
    ) throws {
        let negotiatedUDP = ack.statusFlags.contains(.udpIso)
        let sid = negotiatedUDP ? ack.handshakeSessionID : 0
        let uPort = negotiatedUDP ? (ack.handshakeUDPPort > 0 ? ack.handshakeUDPPort : endpoint.udpPort) : 0
        if negotiatedUDP {
            guard sid != 0 && uPort != 0 else {
                throw SDMLinkClientError.invalidHandshakeAck
            }
        }

        let currentUFD: Int32
        let currentUPort: UInt16
        if lockMutex {
            pthread_mutex_lock(&mutex)
            currentUFD = self.udpFD
            currentUPort = self.serverUDPPort
            pthread_mutex_unlock(&mutex)
        } else {
            currentUFD = self.udpFD
            currentUPort = self.serverUDPPort
        }

        var newUDPFD: Int32? = nil
        if negotiatedUDP && (currentUFD < 0 || currentUPort != uPort) {
            newUDPFD = try Self.connectUDP(host: endpoint.host, port: uPort)
        }

        if lockMutex {
            pthread_mutex_lock(&mutex)
        }
        self.activeSpec = spec
        self.isUDPIsoMode = negotiatedUDP
        self.currentSeq = 0
        self.segmentSentPackets = 0
        self.historyRing.clear()

        let bpf = max(1, spec.bytesPerFrame)
        amr_atomic_store_u32_release(_activeBytesPerFrameAtomic, UInt32(bpf))
        amr_atomic_store_u32_release(_clockHoldFlagAtomic, 0)
        amr_atomic_store_u32_release(_drainRequestedAtomic, 0)

        var oldFDToClose: Int32 = -1
        if negotiatedUDP {
            self.sessionID = sid
            if let opened = newUDPFD {
                oldFDToClose = self.udpFD
                self.udpFD = opened
                self.serverUDPPort = uPort
            }
            let frames = max(1, endpoint.udpPayloadBytes / bpf)
            self.chunkPayloadBytes = frames * bpf
            self.periodFrames = UInt32(frames)
        } else {
            oldFDToClose = self.udpFD
            self.udpFD = -1
            self.sessionID = 0
            let frames = min(4096, max(1, requestedPayloadBytes / bpf))
            self.chunkPayloadBytes = min(Self.maxTCPPayloadBytes, frames * bpf)
            self.periodFrames = UInt32(frames)
        }

        self.nominalStepNs = (Double(self.periodFrames) * 1.0e9) / Double(max(1, spec.alsaSampleRateHz))
        if lockMutex {
            pthread_mutex_unlock(&mutex)
        }
        if oldFDToClose >= 0 {
            Darwin.close(oldFDToClose)
        }

        os_unfair_lock_lock(&telemetryLock)
        _bufferFillPermille = (ack.bufferFillPermille > 0 && ack.bufferFillPermille <= 1000) ? ack.bufferFillPermille : 600
        _piPacer.reset()
        _isStreamCRCNegotiated = spec.useCRC32 && spec.useStreamCRC32 && ack.statusFlags.contains(.streamCRC)
        _segmentStreamCRC32 = 0
        _segmentStreamCRCTainted = false
        _lastReconfigWasGapless = ack.statusFlags.contains(.gapless)
        _lastControlAckMonoNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_unlock(&telemetryLock)
    }

    // MARK: - Worker Threads (Mach RT Micro-Batch Pacer + Control SACK/NACK Reader)

    private struct PacerSegmentContext {
        let udpMode: Bool
        let needBytes: Int
        let spec: SDMLinkStreamSpec
        let sid: UInt16
        let ufd: Int32
        let cfd: Int32
        let segPeriodFrames: UInt32
        let batchCap: Int
        let prefillTargetBytes: Int
        let softFloorBytes: Int
        let isStreamCRCNegotiated: Bool
        let initialStreamCRC32: UInt32
    }

    private func capturePacerSegmentContextLocked() -> PacerSegmentContext {
        let udpMode = isUDPIsoMode
        let maxChunkCap = udpMode ? SDMLinkConstants.maxUDPPayloadBytes : Self.maxTCPPayloadBytes
        let needBytes = max(1, min(chunkPayloadBytes, maxChunkCap))
        let spec = activeSpec
        let sid = sessionID
        let ufd = udpFD
        let cfd = ctrlFD
        let pFrames = max(1, periodFrames)
        let batchCap = udpMode
            ? SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: spec.alsaSampleRateHz, framesPerPacket: pFrames)
            : 1

        os_unfair_lock_lock(&telemetryLock)
        let streamCRCOn = _isStreamCRCNegotiated
        let curStreamCRC = _segmentStreamCRC32
        let wasGaplessReconfig = _lastReconfigWasGapless
        os_unfair_lock_unlock(&telemetryLock)

        let prefillTargetBytes: Int
        let softFloorBytes: Int
        if effectiveInitialPrefillMs > 0 {
            let bytesPerSec = Int64(spec.alsaSampleRateHz) * Int64(max(1, spec.bytesPerFrame))
            let rawFullPrefill = Int((bytesPerSec * Int64(effectiveInitialPrefillMs)) / 1_000)
            // When ALSA hardware remained open via True Gapless "SDMR" (`AckGapless`) and the ring wasn't externally
            // pre-staged, NanoPi already holds ~600‰ (~168 ms) of audio — use a 12 ms micro-cushion (< 25 ms read-wait target).
            let effectivePrefillMs = (wasGaplessReconfig && audioRing.availableToRead < rawFullPrefill)
                ? min(effectiveInitialPrefillMs, 12)
                : effectiveInitialPrefillMs
            let rawPrefill = Int((bytesPerSec * Int64(effectivePrefillMs)) / 1_000)
            let prefillChunks = max(1, (rawPrefill + needBytes - 1) / needBytes)
            prefillTargetBytes = min(audioRing.capacityBytes / 2, prefillChunks * needBytes)
            softFloorBytes = max(needBytes, Int((bytesPerSec * 18) / 1_000))
        } else {
            prefillTargetBytes = needBytes
            softFloorBytes = 0
        }

        return PacerSegmentContext(
            udpMode: udpMode,
            needBytes: needBytes,
            spec: spec,
            sid: sid,
            ufd: ufd,
            cfd: cfd,
            segPeriodFrames: pFrames,
            batchCap: batchCap,
            prefillTargetBytes: prefillTargetBytes,
            softFloorBytes: softFloorBytes,
            isStreamCRCNegotiated: streamCRCOn,
            initialStreamCRC32: curStreamCRC
        )
    }

    private func startWorkerThreads() {
        threadsStarted = true
        let rawSelf = Unmanaged.passUnretained(self).toOpaque()

        var pacerAttr = pthread_attr_t()
        pthread_attr_init(&pacerAttr)
        pthread_attr_set_qos_class_np(&pacerAttr, QOS_CLASS_USER_INTERACTIVE, 0)
        var pt: pthread_t?
        if pthread_create(&pt, &pacerAttr, { ctx -> UnsafeMutableRawPointer? in
            Unmanaged<SDMLinkSessionClient>.fromOpaque(ctx).takeUnretainedValue().pacerThreadMain()
            return nil
        }, rawSelf) == 0 {
            pacerThread = pt
        }
        pthread_attr_destroy(&pacerAttr)

        var ctrlAttr = pthread_attr_t()
        pthread_attr_init(&ctrlAttr)
        pthread_attr_set_qos_class_np(&ctrlAttr, QOS_CLASS_USER_INTERACTIVE, 0)
        var ct: pthread_t?
        if pthread_create(&ct, &ctrlAttr, { ctx -> UnsafeMutableRawPointer? in
            Unmanaged<SDMLinkSessionClient>.fromOpaque(ctx).takeUnretainedValue().controlReaderThreadMain()
            return nil
        }, rawSelf) == 0 {
            ctrlReaderThread = ct
        }
        pthread_attr_destroy(&ctrlAttr)
    }

    private func acquireWorkerBarrier() throws {
        pthread_mutex_lock(&mutex)
        while barrierOwnerActive && !shouldTerminate && !peerClosedLocked {
            pthread_cond_wait(&cond, &mutex)
        }
        guard !shouldTerminate && !peerClosedLocked && ctrlFD >= 0 else {
            pthread_mutex_unlock(&mutex)
            throw SDMLinkClientError.sessionClosed
        }
        barrierOwnerActive = true
        barrierRequested = true
        syncPacerStateFlagsLocked()
        pthread_cond_broadcast(&cond)
        wakeControlReaderPipe()

        while !shouldTerminate && !peerClosedLocked && (!pacerParked || !ctrlReaderParked) {
            pthread_cond_wait(&cond, &mutex)
        }
        if shouldTerminate || peerClosedLocked || ctrlFD < 0 {
            barrierRequested = false
            barrierOwnerActive = false
            syncPacerStateFlagsLocked()
            pthread_cond_broadcast(&cond)
            pthread_mutex_unlock(&mutex)
            throw SDMLinkClientError.sessionClosed
        }
        pthread_mutex_unlock(&mutex)
    }

    private func releaseWorkerBarrier() {
        pthread_mutex_lock(&mutex)
        barrierRequested = false
        barrierOwnerActive = false
        syncPacerStateFlagsLocked()
        pthread_cond_broadcast(&cond)
        pthread_mutex_unlock(&mutex)
    }

    private func waitForFIFOToDrainBelowChunk(
        maxWaitMs: Int64,
        manageDrainFlag: Bool = true,
        shouldAbortWait: (() -> Bool)? = nil
    ) {
        if manageDrainFlag {
            amr_atomic_store_u32_release(_drainRequestedAtomic, 1)
        }
        defer {
            if manageDrainFlag {
                amr_atomic_store_u32_release(_drainRequestedAtomic, 0)
            }
        }

        pthread_mutex_lock(&mutex)
        let target = max(1, chunkPayloadBytes)
        pthread_mutex_unlock(&mutex)

        let deadline = Self.monotonicMillis() + maxWaitMs
        while Self.monotonicMillis() < deadline {
            if (amr_atomic_load_u32_acquire(_pacerStateFlagsAtomic) & Self.pacerFlagTerminateOrClosed) != 0 {
                break
            }
            if shouldAbortWait?() == true {
                break
            }
            if audioRing.availableToRead < target {
                break
            }
            usleep(1_000)
        }
    }

    /// Гибридное ожидание до `targetAbsTicks` (`mach_absolute_time()`) с точностью `< 5–10 мкс`:
    /// ядро XNU усыпляет RT-поток в `mach_wait_until(target - 120 µs)`, а последние `120 мкс` докручиваются `sched_yield()` без мьютексов.
    @inline(__always)
    private func waitUntilPrecision(targetAbsTicks: UInt64, spinMarginAbsTicks: UInt64) {
        let now = mach_absolute_time()
        if targetAbsTicks <= now {
            return
        }
        if (targetAbsTicks &- now) > spinMarginAbsTicks {
            if amr_atomic_load_u32_acquire(_pacerStateFlagsAtomic) != 0 {
                return
            }
            _ = mach_wait_until(targetAbsTicks &- spinMarginAbsTicks)
        }
        while mach_absolute_time() < targetAbsTicks {
            if amr_atomic_load_u32_acquire(_pacerStateFlagsAtomic) != 0 {
                return
            }
            sched_yield()
        }
    }

    @inline(__always)
    private func waitRelativeIdleTicks(_ absDelta: UInt64) {
        guard absDelta > 0 else { return }
        if amr_atomic_load_u32_acquire(_pacerStateFlagsAtomic) != 0 {
            return
        }
        _ = mach_wait_until(mach_absolute_time() &+ absDelta)
    }

    private func pacerThreadMain() {
        pthread_setname_np("com.amr.sdmlink.MachRTPacer")
        // Продвигаем UDP/TCP пейсер в Mach Real-Time (`period = 1.0 ms`, `computation = 150 µs`, `constraint = 500 µs`, `preemptible = TRUE`)
        let promotedToMachRT = MachRealtimeThreadPolicy.promoteCurrentThread(
            periodMs: 1.0,
            computationMs: 0.15,
            constraintMs: 0.50
        )

        let wireScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: SDMLinkConstants.udpHeaderBytes + SDMLinkConstants.maxUDPPayloadBytes + 64)
        let tcpChunkScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: SDMLinkConstants.tcpPacketHeaderBytes + Self.maxTCPPayloadBytes + 64)

        pthread_mutex_lock(&mutex)
        var seg = capturePacerSegmentContextLocked()
        var localSeq = currentSeq
        var localSegPackets = segmentSentPackets
        pthread_mutex_unlock(&mutex)

        var localStreamCRC = seg.initialStreamCRC32
        var subNsClock = SDMLinkSubNsClock()
        let idleWait1msAbs = subNsClock.nsToAbs(1_000_000)
        let idleWait750usAbs = subNsClock.nsToAbs(750_000)

        var isPrefillGateOpen = (audioRing.availableToRead >= seg.prefillTargetBytes) || (seg.prefillTargetBytes <= seg.needBytes)
        var firstBufferedByteMonoNs: UInt64 = 0
        var emptySinceMonoNs: UInt64 = 0
        var lastDoPMarkerWasFA: Bool = true

        defer {
            pthread_mutex_lock(&mutex)
            currentSeq = localSeq
            segmentSentPackets = localSegPackets
            pthread_mutex_unlock(&mutex)
            if promotedToMachRT {
                _ = MachRealtimeThreadPolicy.demoteToInteractiveStandardPolicy()
            }
            wireScratch.deallocate()
            tcpChunkScratch.deallocate()
        }

        while true {
            // 1. Lock-free barrier / termination check (1 atomic load-acquire, 0 mutex locks on steady ~1 ms send loop!)
            if amr_atomic_load_u32_acquire(_pacerStateFlagsAtomic) != 0 {
                pthread_mutex_lock(&mutex)
                currentSeq = localSeq
                segmentSentPackets = localSegPackets
                if shouldTerminate || peerClosedLocked {
                    pthread_mutex_unlock(&mutex)
                    break
                }
                if barrierRequested {
                    pacerParked = true
                    pthread_cond_broadcast(&cond)
                    while barrierRequested && !shouldTerminate && !peerClosedLocked {
                        pthread_cond_wait(&cond, &mutex)
                    }
                    pacerParked = false
                }
                if shouldTerminate || peerClosedLocked {
                    pthread_mutex_unlock(&mutex)
                    break
                }
                seg = capturePacerSegmentContextLocked()
                localSeq = currentSeq
                localSegPackets = segmentSentPackets
                pthread_mutex_unlock(&mutex)

                localStreamCRC = seg.initialStreamCRC32
                subNsClock.reset()
                isPrefillGateOpen = (audioRing.availableToRead >= seg.prefillTargetBytes) || (seg.prefillTargetBytes <= seg.needBytes)
                firstBufferedByteMonoNs = 0
                emptySinceMonoNs = 0
                continue
            }

            let avail = audioRing.availableToRead

            // 2. Startup / post-underrun prefill cushion gate (`80–120 ms`, or immediate drain on EOS / short clip)
            if !isPrefillGateOpen {
                let drainNow = (amr_atomic_load_u32_acquire(_drainRequestedAtomic) != 0)
                if avail >= seg.prefillTargetBytes || (avail >= seg.needBytes && drainNow) {
                    isPrefillGateOpen = true
                    firstBufferedByteMonoNs = 0
                    emptySinceMonoNs = 0
                    subNsClock.reset()
                } else {
                    if avail >= seg.needBytes {
                        let nowMono = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        if firstBufferedByteMonoNs == 0 {
                            firstBufferedByteMonoNs = nowMono
                        } else if (nowMono &- firstBufferedByteMonoNs) >= UInt64(effectiveInitialPrefillMs + 45) * 1_000_000 {
                            isPrefillGateOpen = true
                            firstBufferedByteMonoNs = 0
                            emptySinceMonoNs = 0
                            subNsClock.reset()
                        }
                    }
                    if !isPrefillGateOpen {
                        waitRelativeIdleTicks(idleWait1msAbs)
                        continue
                    }
                }
            }

            // 3. Empty-ring handling, Live Zero-DC Underflow Continuity Bridge & RFC 8085 idle circuit-breaker check
            if avail < seg.needBytes {
                let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                if seg.udpMode && effectiveUDPCircuitBreakerTimeoutNs > 0 && localSegPackets > 0 {
                    os_unfair_lock_lock(&telemetryLock)
                    let lastAckNs = _lastControlAckMonoNs
                    os_unfair_lock_unlock(&telemetryLock)
                    if lastAckNs > 0 && (nowNs &- lastAckNs) > effectiveUDPCircuitBreakerTimeoutNs {
                        NSLog("[SDMLink] 🛡️ RFC 8085 UDP circuit breaker tripped on %@:%u (no TCP SACK for >%.1fs)",
                              endpoint.host, endpoint.tcpPort, Double(effectiveUDPCircuitBreakerTimeoutNs) * 1.0e-9)
                        pthread_mutex_lock(&mutex)
                        currentSeq = localSeq
                        segmentSentPackets = localSegPackets
                        pthread_mutex_unlock(&mutex)
                        markPeerClosed()
                        break
                    }
                }
                if emptySinceMonoNs == 0 {
                    emptySinceMonoNs = nowNs
                }
                let drainNow = (amr_atomic_load_u32_acquire(_drainRequestedAtomic) != 0)
                let clockHeldNow = (amr_atomic_load_u32_acquire(_clockHoldFlagAtomic) != 0)
                let emptyElapsedNs = nowNs &- emptySinceMonoNs

                if enableLiveZeroDCUnderflowGuard
                    && localSegPackets > 0
                    && !drainNow
                    && !clockHeldNow {
                    let (receiverFillPermille, rawAdjPPM): (UInt16, Double) = {
                        os_unfair_lock_lock(&telemetryLock)
                        let f = _bufferFillPermille
                        let adj = _piPacer.adjustmentPPM
                        os_unfair_lock_unlock(&telemetryLock)
                        return (f, adj)
                    }()
                    let minGraceNs: UInt64 = (receiverFillPermille > 0 && receiverFillPermille < 240) ? 6_000_000 : 14_000_000
                    if emptyElapsedNs >= minGraceNs {
                        // Bridge transient producer gap (FairPlay HLS segment handoff, cross-grid CATapDescription rebind,
                        // or natural track transition while `FlagStreamCRC` disables receiver-side auto-hold) with SubNsClock-paced
                        // zero-DC silence (`0x69` Native DSD / alternating `0x05·0xFA + 0x6969` DoP / `0x00` PCM) folded into
                        // `historyRing` + `localStreamCRC`, keeping NanoPi ALSA MMAP (`160 ms`) completely immune to `EPIPE` XRUN
                        // and keeping `isPrefillGateOpen == true` so real audio resumes in <0.25 ms!
                        let silenceAdjPPM = (receiverFillPermille < 260) ? max(0.0, min(15_000.0, rawAdjPPM)) : min(0.0, rawAdjPPM)
                        if seg.udpMode {
                            guard seg.ufd >= 0 && seg.sid != 0 else {
                                pthread_mutex_lock(&mutex)
                                currentSeq = localSeq
                                segmentSentPackets = localSegPackets
                                pthread_mutex_unlock(&mutex)
                                markPeerClosed()
                                break
                            }
                            let dstPayload = wireScratch.advanced(by: SDMLinkConstants.udpHeaderBytes)
                            let totalDatagramLen = SDMLinkConstants.udpHeaderBytes + seg.needBytes
                            var sentSilence = 0
                            for _ in 0..<seg.batchCap {
                                if audioRing.availableToRead >= seg.needBytes {
                                    break
                                }
                                Self.fillClicklessZeroDCSilence(
                                    into: dstPayload,
                                    byteCount: seg.needBytes,
                                    spec: seg.spec,
                                    lastDoPMarkerWasFA: &lastDoPMarkerWasFA
                                )
                                localSeq &+= 1
                                localSegPackets &+= 1
                                let crc: UInt32 = seg.spec.useCRC32 ? SDMLinkCRC32.compute(dstPayload, count: seg.needBytes) : 0
                                historyRing.store(seq: localSeq, payload: dstPayload, length: seg.needBytes)
                                let hdr = SDMLinkUDPPacketHeader(
                                    sessionID: seg.sid,
                                    seq: localSeq,
                                    payloadLen: UInt16(seg.needBytes),
                                    flags: [],
                                    crc32: crc
                                )
                                hdr.write(into: wireScratch)
                                _ = Darwin.send(seg.ufd, wireScratch, totalDatagramLen, 0)
                                if seg.isStreamCRCNegotiated {
                                    localStreamCRC = SDMLinkCRC32.update(localStreamCRC, dstPayload, count: seg.needBytes)
                                }
                                sentSilence += 1
                            }
                            if sentSilence > 0 {
                                os_unfair_lock_lock(&telemetryLock)
                                _sentPackets &+= UInt64(sentSilence)
                                _underflowSilencePackets &+= UInt64(sentSilence)
                                if seg.isStreamCRCNegotiated {
                                    _segmentStreamCRC32 = localStreamCRC
                                    _lastSenderStreamCRC32 = localStreamCRC
                                }
                                os_unfair_lock_unlock(&telemetryLock)

                                let framesSent = UInt32(sentSilence) &* seg.segPeriodFrames
                                let targetAbs = subNsClock.advance(
                                    framesSent: framesSent,
                                    sampleRate: seg.spec.alsaSampleRateHz,
                                    adjPPM: silenceAdjPPM
                                )
                                waitUntilPrecision(targetAbsTicks: targetAbs, spinMarginAbsTicks: subNsClock.spinMarginAbsTicks)
                                continue
                            }
                        } else {
                            guard seg.cfd >= 0 else {
                                pthread_mutex_lock(&mutex)
                                currentSeq = localSeq
                                segmentSentPackets = localSegPackets
                                pthread_mutex_unlock(&mutex)
                                markPeerClosed()
                                break
                            }
                            let dstPayload = tcpChunkScratch.advanced(by: SDMLinkConstants.tcpPacketHeaderBytes)
                            Self.fillClicklessZeroDCSilence(
                                into: dstPayload,
                                byteCount: seg.needBytes,
                                spec: seg.spec,
                                lastDoPMarkerWasFA: &lastDoPMarkerWasFA
                            )
                            localSeq &+= 1
                            localSegPackets &+= 1
                            let crc: UInt32 = seg.spec.useCRC32 ? SDMLinkCRC32.compute(dstPayload, count: seg.needBytes) : 0
                            let pktHdr = SDMLinkPacketHeader(seq: localSeq, payloadLen: UInt32(seg.needBytes), crc32OrCommand: crc)
                            pktHdr.write(into: tcpChunkScratch)
                            let totalLen = SDMLinkConstants.tcpPacketHeaderBytes + seg.needBytes
                            if !Self.writeAllRaw(fd: seg.cfd, ptr: tcpChunkScratch, count: totalLen) {
                                pthread_mutex_lock(&mutex)
                                currentSeq = localSeq
                                segmentSentPackets = localSegPackets
                                pthread_mutex_unlock(&mutex)
                                markPeerClosed()
                                break
                            }
                            if seg.isStreamCRCNegotiated {
                                localStreamCRC = SDMLinkCRC32.update(localStreamCRC, dstPayload, count: seg.needBytes)
                            }
                            os_unfair_lock_lock(&telemetryLock)
                            _sentPackets &+= 1
                            _underflowSilencePackets &+= 1
                            if seg.isStreamCRCNegotiated {
                                _segmentStreamCRC32 = localStreamCRC
                                _lastSenderStreamCRC32 = localStreamCRC
                            }
                            os_unfair_lock_unlock(&telemetryLock)

                            let targetAbs = subNsClock.advance(
                                framesSent: seg.segPeriodFrames,
                                sampleRate: seg.spec.alsaSampleRateHz,
                                adjPPM: silenceAdjPPM
                            )
                            waitUntilPrecision(targetAbsTicks: targetAbs, spinMarginAbsTicks: subNsClock.spinMarginAbsTicks)
                            continue
                        }
                    }
                    waitRelativeIdleTicks(idleWait750usAbs)
                    continue
                }

                if emptyElapsedNs > 45_000_000 {
                    subNsClock.reset()
                    if seg.prefillTargetBytes > seg.needBytes && !drainNow {
                        isPrefillGateOpen = false
                        firstBufferedByteMonoNs = 0
                    }
                }
                waitRelativeIdleTicks(idleWait750usAbs)
                continue
            }

            emptySinceMonoNs = 0

            // 4. Isochronous Micro-Batched Transmission (Mode A UDP-ISO `1..8` datagrams/tick or Mode B Pure TCP)
            if seg.udpMode {
                guard seg.ufd >= 0 && seg.sid != 0 else {
                    pthread_mutex_lock(&mutex)
                    currentSeq = localSeq
                    segmentSentPackets = localSegPackets
                    pthread_mutex_unlock(&mutex)
                    markPeerClosed()
                    break
                }

                let dstPayload = wireScratch.advanced(by: SDMLinkConstants.udpHeaderBytes)
                let totalDatagramLen = SDMLinkConstants.udpHeaderBytes + seg.needBytes
                var sentInBatch = 0

                for _ in 0..<seg.batchCap {
                    guard audioRing.readExact(into: dstPayload, count: seg.needBytes) else {
                        break
                    }
                    if seg.spec.isDoP && seg.needBytes >= 4 {
                        lastDoPMarkerWasFA = (dstPayload[seg.needBytes - 1] == 0xFA)
                    }
                    localSeq &+= 1
                    localSegPackets &+= 1
                    let crc: UInt32 = seg.spec.useCRC32 ? SDMLinkCRC32.compute(dstPayload, count: seg.needBytes) : 0
                    historyRing.store(seq: localSeq, payload: dstPayload, length: seg.needBytes)
                    let hdr = SDMLinkUDPPacketHeader(
                        sessionID: seg.sid,
                        seq: localSeq,
                        payloadLen: UInt16(seg.needBytes),
                        flags: [],
                        crc32: crc
                    )
                    hdr.write(into: wireScratch)
                    let sent = Darwin.send(seg.ufd, wireScratch, totalDatagramLen, 0)
                    if sent < 0 && errno != EAGAIN && errno != EINTR {
                        // Transient UDP send error — 1024-slot Selective AckNACK ARQ recovers if needed
                    }
                    if seg.isStreamCRCNegotiated {
                        localStreamCRC = SDMLinkCRC32.update(localStreamCRC, dstPayload, count: seg.needBytes)
                    }
                    sentInBatch += 1
                }

                guard sentInBatch > 0 else { continue }

                let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                os_unfair_lock_lock(&telemetryLock)
                _sentPackets &+= UInt64(sentInBatch)
                if seg.isStreamCRCNegotiated {
                    _segmentStreamCRC32 = localStreamCRC
                    _lastSenderStreamCRC32 = localStreamCRC
                }
                let lastAckNs = _lastControlAckMonoNs
                let rawAdjPPM = _piPacer.adjustmentPPM
                os_unfair_lock_unlock(&telemetryLock)

                // RFC 8085 §3.1.10 MANDATORY UDP circuit breaker (Spec §11.2: 3.0 s without TCP 20 Hz SACK beacons)
                if effectiveUDPCircuitBreakerTimeoutNs > 0
                    && localSegPackets > 1
                    && lastAckNs > 0
                    && (nowNs &- lastAckNs) > effectiveUDPCircuitBreakerTimeoutNs {
                    NSLog("[SDMLink] 🛡️ RFC 8085 UDP circuit breaker tripped on %@:%u (no TCP SACK for >%.1fs)",
                          endpoint.host, endpoint.tcpPort, Double(effectiveUDPCircuitBreakerTimeoutNs) * 1.0e-9)
                    pthread_mutex_lock(&mutex)
                    currentSeq = localSeq
                    segmentSentPackets = localSegPackets
                    pthread_mutex_unlock(&mutex)
                    markPeerClosed()
                    break
                }

                // Live CoreAudio soft-floor: prevent local Mac AudioRing exhaustion during multi-hour continuous radio
                var effectiveAdjPPM = rawAdjPPM
                if seg.softFloorBytes > 0
                    && amr_atomic_load_u32_acquire(_drainRequestedAtomic) == 0
                    && audioRing.availableToRead < seg.softFloorBytes
                    && effectiveAdjPPM > 0.0 {
                    effectiveAdjPPM = 0.0
                }

                let framesSent = UInt32(sentInBatch) &* seg.segPeriodFrames
                let targetAbs = subNsClock.advance(
                    framesSent: framesSent,
                    sampleRate: seg.spec.alsaSampleRateHz,
                    adjPPM: effectiveAdjPPM
                )
                waitUntilPrecision(targetAbsTicks: targetAbs, spinMarginAbsTicks: subNsClock.spinMarginAbsTicks)
            } else {
                // Mode B Pure TCP fallback: pop lock-free from AudioRing, send 12 B PacketHeader + Payload, pace via SubNsClock
                guard seg.cfd >= 0 else {
                    pthread_mutex_lock(&mutex)
                    currentSeq = localSeq
                    segmentSentPackets = localSegPackets
                    pthread_mutex_unlock(&mutex)
                    markPeerClosed()
                    break
                }
                let dstPayload = tcpChunkScratch.advanced(by: SDMLinkConstants.tcpPacketHeaderBytes)
                guard audioRing.readExact(into: dstPayload, count: seg.needBytes) else {
                    continue
                }
                if seg.spec.isDoP && seg.needBytes >= 4 {
                    lastDoPMarkerWasFA = (dstPayload[seg.needBytes - 1] == 0xFA)
                }
                localSeq &+= 1
                localSegPackets &+= 1
                let crc: UInt32 = seg.spec.useCRC32 ? SDMLinkCRC32.compute(dstPayload, count: seg.needBytes) : 0
                let pktHdr = SDMLinkPacketHeader(seq: localSeq, payloadLen: UInt32(seg.needBytes), crc32OrCommand: crc)
                pktHdr.write(into: tcpChunkScratch)
                let totalLen = SDMLinkConstants.tcpPacketHeaderBytes + seg.needBytes
                if !Self.writeAllRaw(fd: seg.cfd, ptr: tcpChunkScratch, count: totalLen) {
                    pthread_mutex_lock(&mutex)
                    currentSeq = localSeq
                    segmentSentPackets = localSegPackets
                    pthread_mutex_unlock(&mutex)
                    markPeerClosed()
                    break
                }
                if seg.isStreamCRCNegotiated {
                    localStreamCRC = SDMLinkCRC32.update(localStreamCRC, dstPayload, count: seg.needBytes)
                }

                os_unfair_lock_lock(&telemetryLock)
                _sentPackets &+= 1
                if seg.isStreamCRCNegotiated {
                    _segmentStreamCRC32 = localStreamCRC
                    _lastSenderStreamCRC32 = localStreamCRC
                }
                let rawAdjPPM = _piPacer.adjustmentPPM
                os_unfair_lock_unlock(&telemetryLock)

                var effectiveAdjPPM = rawAdjPPM
                if seg.softFloorBytes > 0
                    && amr_atomic_load_u32_acquire(_drainRequestedAtomic) == 0
                    && audioRing.availableToRead < seg.softFloorBytes
                    && effectiveAdjPPM > 0.0 {
                    effectiveAdjPPM = 0.0
                }

                let targetAbs = subNsClock.advance(
                    framesSent: seg.segPeriodFrames,
                    sampleRate: seg.spec.alsaSampleRateHz,
                    adjPPM: effectiveAdjPPM
                )
                waitUntilPrecision(targetAbsTicks: targetAbs, spinMarginAbsTicks: subNsClock.spinMarginAbsTicks)
            }
        }
    }

    /// Генерирует clickless-тишину с нулевой постоянной составляющей (`0.000 В DC`), идентичную `sdm-ctl`:
    /// - Native DSD (`DSD_U32_BE/LE`): `0x69` (`01101001b`, ровно 50% единиц);
    /// - DoP (`S32_LE`): чередующиеся маркеры `0x05696900` / `0xFA696900` без сбоя чётности `0x05 <-> 0xFA`;
    /// - PCM (`S16/S24/S32`): `0x00`.
    internal static func fillClicklessZeroDCSilence(
        into dst: UnsafeMutablePointer<UInt8>,
        byteCount: Int,
        spec: SDMLinkStreamSpec,
        lastDoPMarkerWasFA: inout Bool
    ) {
        guard byteCount > 0 else { return }
        if spec.isNativeDSD {
            memset(dst, 0x69, byteCount)
            return
        }
        if spec.isDoP && spec.wireFormat == .s32LE {
            let ch = max(1, Int(spec.channels))
            let frameBytes = ch * 4
            if frameBytes > 0 && (byteCount % frameBytes) == 0 {
                let frames = byteCount / frameBytes
                var off = 0
                for _ in 0..<frames {
                    let marker: UInt8 = lastDoPMarkerWasFA ? 0x05 : 0xFA
                    lastDoPMarkerWasFA.toggle()
                    for _ in 0..<ch {
                        dst[off] = 0x00
                        dst[off + 1] = 0x69
                        dst[off + 2] = 0x69
                        dst[off + 3] = marker
                        off += 4
                    }
                }
                return
            }
        }
        memset(dst, 0x00, byteCount)
    }

    private func controlReaderThreadMain() {
        pthread_setname_np("com.amr.sdmlink.CtrlSACK")
        let retransmitScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: SDMLinkConstants.udpHeaderBytes + SDMLinkConstants.maxUDPPayloadBytes)
        defer { retransmitScratch.deallocate() }

        while true {
            pthread_mutex_lock(&mutex)
            if shouldTerminate || peerClosedLocked {
                pthread_mutex_unlock(&mutex)
                break
            }
            if barrierRequested {
                ctrlReaderParked = true
                pthread_cond_broadcast(&cond)
                while barrierRequested && !shouldTerminate && !peerClosedLocked {
                    pthread_cond_wait(&cond, &mutex)
                }
                ctrlReaderParked = false
                if shouldTerminate || peerClosedLocked {
                    pthread_mutex_unlock(&mutex)
                    break
                }
            }
            let cfd = ctrlFD
            let ufd = udpFD
            let sid = sessionID
            let useCRC = activeSpec.useCRC32
            let wakeFD = wakeupPipeReadFD
            pthread_mutex_unlock(&mutex)

            guard cfd >= 0 else {
                usleep(10_000)
                continue
            }

            var pfds: [pollfd] = [pollfd(fd: cfd, events: Int16(POLLIN), revents: 0)]
            if wakeFD >= 0 {
                pfds.append(pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0))
            }

            let pr = pfds.withUnsafeMutableBufferPointer { buf in
                Darwin.poll(buf.baseAddress!, nfds_t(buf.count), 40)
            }
            if pr <= 0 { continue }

            if pfds.count > 1 && (pfds[1].revents & Int16(POLLIN)) != 0 {
                drainWakeupPipe()
                continue
            }

            if (pfds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 && (pfds[0].revents & Int16(POLLIN)) == 0 {
                markPeerClosed()
                break
            }

            guard (pfds[0].revents & Int16(POLLIN)) != 0 else { continue }
            guard let ack = Self.readExactAck(fd: cfd, timeoutMs: 300) else {
                markPeerClosed()
                break
            }
            processRuntimeAck(
                ack,
                udpFD: ufd,
                sessionID: sid,
                useCRC32: useCRC,
                retransmitScratch: retransmitScratch
            )
        }
    }

    private func processRuntimeAck(
        _ ack: SDMLinkAckPacket,
        udpFD: Int32,
        sessionID: UInt16,
        useCRC32: Bool,
        retransmitScratch: UnsafeMutablePointer<UInt8>
    ) {
        let nowMonoNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if ack.statusFlags.contains(.verified) {
            // Response to `"SDMV"` (`AckVerified 0x0080`): `ackSeq` = ALSA DMA CRC32, `bufferFillPermille` = 1 if bit-exact match (not ALSA fill!)
            let matched = (ack.bufferFillPermille == 1)
            os_unfair_lock_lock(&telemetryLock)
            _lastControlAckMonoNs = nowMonoNs
            _lastEndpointDMACRC32 = ack.ackSeq
            _lastStreamCRCVerified = matched
            if matched {
                _verifiedSegmentsCount &+= 1
            }
            os_unfair_lock_unlock(&telemetryLock)
            return
        }
        if ack.statusFlags.contains(.nack) {
            os_unfair_lock_lock(&telemetryLock)
            _lastControlAckMonoNs = nowMonoNs
            os_unfair_lock_unlock(&telemetryLock)
            guard udpFD >= 0 else { return }
            let firstMissing = ack.ackSeq
            let count = UInt32(min(64, max(1, Int(ack.bufferFillPermille))))
            let payloadDst = retransmitScratch.advanced(by: SDMLinkConstants.udpHeaderBytes)
            var retransmittedHere: UInt64 = 0

            for offset in 0..<count {
                let targetSeq = firstMissing &+ offset
                if let len = historyRing.copyIfPresent(seq: targetSeq, into: payloadDst) {
                    let crc: UInt32 = useCRC32 ? SDMLinkCRC32.compute(payloadDst, count: len) : 0
                    let hdr = SDMLinkUDPPacketHeader(
                        sessionID: sessionID,
                        seq: targetSeq,
                        payloadLen: UInt16(len),
                        flags: .retransmit,
                        crc32: crc
                    )
                    hdr.write(into: retransmitScratch)
                    _ = Darwin.send(udpFD, retransmitScratch, SDMLinkConstants.udpHeaderBytes + len, 0)
                    retransmittedHere &+= 1
                }
            }
            if retransmittedHere > 0 {
                os_unfair_lock_lock(&telemetryLock)
                _retransmitCount &+= retransmittedHere
                os_unfair_lock_unlock(&telemetryLock)
            }
        } else {
            let isXrun = ack.statusFlags.contains(.xrun)
            let isClockHeld = (amr_atomic_load_u32_acquire(_clockHoldFlagAtomic) != 0)
            os_unfair_lock_lock(&telemetryLock)
            _lastControlAckMonoNs = nowMonoNs
            if isXrun {
                _xrunCount &+= 1
            }
            // Mode B Pure TCP `"SDMH"` Clock-Hold ACKs carry `bufferFillPermille == 0` (`server.go:634`);
            // preserve live buffer fill and PI-PLL state while held unless an XRUN flag is present.
            if !(isClockHeld && ack.bufferFillPermille == 0 && !isXrun) {
                if ack.bufferFillPermille <= 1_000 {
                    _bufferFillPermille = ack.bufferFillPermille
                }
                _piPacer.onSackBeacon(
                    fillPermille: ack.bufferFillPermille,
                    statusFlags: ack.statusFlags,
                    nowMonoNs: nowMonoNs
                )
            }
            os_unfair_lock_unlock(&telemetryLock)
        }
    }

    private func drainPendingNonBlockingControlAcks(
        ctrlFD: Int32,
        udpFD: Int32,
        sessionID: UInt16,
        useCRC32: Bool
    ) {
        guard ctrlFD >= 0 else { return }
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: SDMLinkConstants.udpHeaderBytes + SDMLinkConstants.maxUDPPayloadBytes)
        defer { scratch.deallocate() }
        var pfd = pollfd(fd: ctrlFD, events: Int16(POLLIN), revents: 0)
        var guardTrips = 0
        while guardTrips < 64 && Darwin.poll(&pfd, 1, 0) > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
            guardTrips += 1
            guard let ack = Self.readExactAck(fd: ctrlFD, timeoutMs: 50) else { break }
            processRuntimeAck(
                ack,
                udpFD: udpFD,
                sessionID: sessionID,
                useCRC32: useCRC32,
                retransmitScratch: scratch
            )
        }
    }

    private func readHandshakeAckSkippingInFlightAcks(
        ctrlFD: Int32,
        udpFD: Int32,
        previousSessionID: UInt16,
        expectedUDPPort: UInt16 = 0,
        useCRC32: Bool,
        expectUDPIso: Bool
    ) throws -> SDMLinkAckPacket {
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: SDMLinkConstants.udpHeaderBytes + SDMLinkConstants.maxUDPPayloadBytes)
        defer { scratch.deallocate() }

        let deadlineMs = Self.monotonicMillis() + 4_000
        for _ in 0..<8_192 {
            let remMs = Int32(max(10, deadlineMs - Self.monotonicMillis()))
            if Self.monotonicMillis() >= deadlineMs {
                break
            }
            guard let ack = Self.readExactAck(fd: ctrlFD, timeoutMs: remMs) else {
                markPeerClosed()
                throw SDMLinkClientError.invalidHandshakeAck
            }
            if ack.statusFlags.contains(.rejected) {
                return ack
            }
            if ack.statusFlags.contains(.nack) || ack.statusFlags.contains(.verified) {
                processRuntimeAck(ack, udpFD: udpFD, sessionID: previousSessionID, useCRC32: useCRC32, retransmitScratch: scratch)
                continue
            }
            if ack.statusFlags.contains(.gapless) {
                return ack
            }
            if expectUDPIso {
                guard ack.statusFlags.contains(.udpIso) else {
                    processRuntimeAck(ack, udpFD: udpFD, sessionID: previousSessionID, useCRC32: useCRC32, retransmitScratch: scratch)
                    continue
                }
                let candSID = ack.handshakeSessionID
                let candPort = ack.handshakeUDPPort
                // Per sdm-ctl v0.6.0+ (`server.go:627-631`), a UDP-ISO Handshake SACK assigns a fresh non-zero SessionID,
                // the endpoint's bound UDP listener port, and `bufferFillPermille == 0` (preventing collision with 20 Hz beacons even when `ackSeq > 65535`).
                let isValidFreshHandshake = (candSID != 0)
                    && (candPort != 0)
                    && (expectedUDPPort == 0 || candPort == expectedUDPPort)
                    && (candSID != previousSessionID)
                    && (ack.bufferFillPermille == 0)
                if !isValidFreshHandshake {
                    processRuntimeAck(ack, udpFD: udpFD, sessionID: previousSessionID, useCRC32: useCRC32, retransmitScratch: scratch)
                    continue
                }
                return ack
            } else {
                // Mode B Pure TCP (`server.go:485`): a TCP Handshake SACK always has `ackSeq == 0`,
                // whereas all in-flight data-block SACKs and `"SDMH"` Clock-Hold ACKs have `ackSeq >= 1`.
                if ack.ackSeq != 0 {
                    processRuntimeAck(ack, udpFD: udpFD, sessionID: previousSessionID, useCRC32: useCRC32, retransmitScratch: scratch)
                    continue
                }
                return ack
            }
        }
        throw SDMLinkClientError.invalidHandshakeAck
    }

    private func markPeerClosed() {
        var callbackToFire: (@Sendable () -> Void)? = nil
        os_unfair_lock_lock(&telemetryLock)
        _peerClosedConnection = true
        let shouldFire = !_didNotifyPeerDisconnected
        _didNotifyPeerDisconnected = true
        os_unfair_lock_unlock(&telemetryLock)

        pthread_mutex_lock(&mutex)
        peerClosedLocked = true
        syncPacerStateFlagsLocked()
        if shouldFire && !shouldTerminate {
            callbackToFire = onPeerDisconnected
        }
        pthread_cond_broadcast(&cond)
        pthread_mutex_unlock(&mutex)

        wakeControlReaderPipe()
        callbackToFire?()
    }

    private func wakeControlReaderPipe() {
        guard wakeupPipeWriteFD >= 0 else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(wakeupPipeWriteFD, &byte, 1)
    }

    private func drainWakeupPipe() {
        guard wakeupPipeReadFD >= 0 else { return }
        var tmp = [UInt8](repeating: 0, count: 32)
        while Darwin.read(wakeupPipeReadFD, &tmp, tmp.count) > 0 {}
    }

    private func cleanupWakeupPipe() {
        if wakeupPipeReadFD >= 0 {
            Darwin.close(wakeupPipeReadFD)
            wakeupPipeReadFD = -1
        }
        if wakeupPipeWriteFD >= 0 {
            Darwin.close(wakeupPipeWriteFD)
            wakeupPipeWriteFD = -1
        }
    }

    private func closeSocketsOnly() {
        if udpFD >= 0 { Darwin.close(udpFD); udpFD = -1 }
        if ctrlFD >= 0 { Darwin.close(ctrlFD); ctrlFD = -1 }
    }

    private func cleanupDescriptorsAndSyncPrimitives(destroyMutex: Bool) {
        closeSocketsOnly()
        cleanupWakeupPipe()
        if destroyMutex {
            pthread_cond_destroy(&cond)
            pthread_mutex_destroy(&mutex)
        }
    }

    // MARK: - Low-Level POSIX Socket Helpers (IPv4 & IPv6, SO_NOSIGPIPE, TCP_NODELAY)

    internal static func monotonicMillis() -> Int64 {
        Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000)
    }

    internal static func connectTCPWithTimeout(host: String, port: UInt16, timeoutMs: Int32) throws -> Int32 {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                throw SDMLinkClientError.connectionFailed("socket(AF_INET) errno=\(errno)")
            }
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            sa.sin_port = port.bigEndian
            sa.sin_addr = addr4
            do {
                try finishNonBlockingConnect(fd: fd, sockaddrPtr: &sa, socklen: socklen_t(MemoryLayout<sockaddr_in>.size), timeoutMs: timeoutMs)
                configureConnectedTCPSocket(fd, addressFamily: AF_INET)
                return fd
            } catch {
                Darwin.close(fd)
                throw error
            }
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                throw SDMLinkClientError.connectionFailed("socket(AF_INET6) errno=\(errno)")
            }
            var sa6 = sockaddr_in6()
            sa6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sa6.sin6_family = sa_family_t(AF_INET6)
            sa6.sin6_port = port.bigEndian
            sa6.sin6_addr = addr6
            do {
                try finishNonBlockingConnect(fd: fd, sockaddrPtr: &sa6, socklen: socklen_t(MemoryLayout<sockaddr_in6>.size), timeoutMs: timeoutMs)
                configureConnectedTCPSocket(fd, addressFamily: AF_INET6)
                return fd
            } catch {
                Darwin.close(fd)
                throw error
            }
        }

        throw SDMLinkClientError.connectionFailed("Invalid IP literal: \(host)")
    }

    private static func finishNonBlockingConnect<T>(
        fd: Int32,
        sockaddrPtr: inout T,
        socklen: socklen_t,
        timeoutMs: Int32
    ) throws {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let origFlags = fcntl(fd, F_GETFL, 0)
        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        }

        let rc = withUnsafePointer(to: &sockaddrPtr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen)
            }
        }
        if rc < 0 {
            if errno != EINPROGRESS {
                throw SDMLinkClientError.connectionFailed("connect errno=\(errno)")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, timeoutMs)
            if pr <= 0 {
                throw SDMLinkClientError.connectionFailed(pr == 0 ? "connect timeout" : "poll errno=\(errno)")
            }
            var sockErr: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &errLen)
            if sockErr != 0 {
                throw SDMLinkClientError.connectionFailed("SO_ERROR=\(sockErr)")
            }
        }

        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK)
        }
    }

    /// Маркирует TCP и UDP аудиосокеты `DSCP EF` (`IP_TOS / IPV6_TCLASS = 0xB8`, RFC 3246 / Spec §11.6)
    /// и Darwin `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VO` (строгий приоритет WMM AC_VO / L2-L3 свитчей и меж-VLAN роутеров).
    internal static func applyAudioSocketQoS(_ fd: Int32, addressFamily: Int32) {
        guard fd >= 0 else { return }
        var netSvcType: Int32 = Int32(NET_SERVICE_TYPE_VO)
        _ = setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &netSvcType, socklen_t(MemoryLayout<Int32>.size))

        var dscpEF: Int32 = SDMLinkConstants.dscpExpeditedForwardingTOS // 0xB8 (46 << 2)
        if addressFamily == AF_INET {
            _ = setsockopt(fd, IPPROTO_IP, IP_TOS, &dscpEF, socklen_t(MemoryLayout<Int32>.size))
        } else if addressFamily == AF_INET6 {
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &dscpEF, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    internal func queriedSocketTOSForTesting() -> (tcpTOS: Int32?, udpTOS: Int32?) {
        pthread_mutex_lock(&mutex)
        let cfd = ctrlFD
        let ufd = udpFD
        pthread_mutex_unlock(&mutex)

        func readTOS(_ fd: Int32) -> Int32? {
            guard fd >= 0 else { return nil }
            var val: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, IPPROTO_IP, IP_TOS, &val, &len) == 0 {
                return val & 0xFF
            }
            if getsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &val, &len) == 0 {
                return val & 0xFF
            }
            return nil
        }
        return (readTOS(cfd), readTOS(ufd))
    }

    internal func queriedUDPSendBufferBytesForTesting() -> Int32? {
        pthread_mutex_lock(&mutex)
        let ufd = udpFD
        pthread_mutex_unlock(&mutex)
        guard ufd >= 0 else { return nil }
        var val: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(ufd, SOL_SOCKET, SO_SNDBUF, &val, &len) == 0 else { return nil }
        return val
    }

    private static func configureConnectedTCPSocket(_ fd: Int32, addressFamily: Int32) {
        var nodelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        var sndTimeout = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
        applyAudioSocketQoS(fd, addressFamily: addressFamily)
    }

    internal static func connectUDP(host: String, port: UInt16) throws -> Int32 {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                throw SDMLinkClientError.connectionFailed("UDP socket errno=\(errno)")
            }
            var nosigpipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
            let sndBufCandidates: [Int32] = [SDMLinkConstants.udpSocketSendBufferBytes, 1_048_576, 524_288]
            for candidate in sndBufCandidates {
                var sndBuf = candidate
                if setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                    break
                }
            }
            applyAudioSocketQoS(fd, addressFamily: AF_INET)

            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            sa.sin_port = port.bigEndian
            sa.sin_addr = addr4
            let rc = withUnsafePointer(to: &sa) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc < 0 {
                Darwin.close(fd)
                throw SDMLinkClientError.connectionFailed("UDP connect errno=\(errno)")
            }
            return fd
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let fd = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                throw SDMLinkClientError.connectionFailed("UDP6 socket errno=\(errno)")
            }
            var nosigpipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
            var sndBuf: Int32 = SDMLinkConstants.udpSocketSendBufferBytes // 2 MiB
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
            applyAudioSocketQoS(fd, addressFamily: AF_INET6)

            var sa6 = sockaddr_in6()
            sa6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sa6.sin6_family = sa_family_t(AF_INET6)
            sa6.sin6_port = port.bigEndian
            sa6.sin6_addr = addr6
            let rc = withUnsafePointer(to: &sa6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if rc < 0 {
                Darwin.close(fd)
                throw SDMLinkClientError.connectionFailed("UDP6 connect errno=\(errno)")
            }
            return fd
        }

        throw SDMLinkClientError.connectionFailed("Invalid UDP IP: \(host)")
    }

    internal static func writeAll(fd: Int32, data: Data) -> Bool {
        guard fd >= 0 else { return false }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            return writeAllRaw(fd: fd, ptr: ptr, count: raw.count)
        }
    }

    internal static func writeAllRaw(fd: Int32, ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        guard fd >= 0 else { return false }
        var sentTotal = 0
        while sentTotal < count {
            let n = Darwin.send(fd, ptr.advanced(by: sentTotal), count - sentTotal, 0)
            if n > 0 {
                sentTotal += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    internal static func readExactAck(fd: Int32, timeoutMs: Int32) -> SDMLinkAckPacket? {
        guard fd >= 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: SDMLinkConstants.ackPacketBytes)
        var got = 0
        let deadline = monotonicMillis() + Int64(max(10, timeoutMs))

        while got < SDMLinkConstants.ackPacketBytes {
            let remMs = Int32(max(1, deadline - monotonicMillis()))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remMs)
            if pr <= 0 { return nil }
            let n = buf.withUnsafeMutableBufferPointer { ptr in
                Darwin.recv(fd, ptr.baseAddress!.advanced(by: got), SDMLinkConstants.ackPacketBytes - got, 0)
            }
            if n > 0 {
                got += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return buf.withUnsafeBufferPointer { ptr in
            SDMLinkAckPacket.decode(from: ptr.baseAddress!, count: ptr.count)
        }
    }
}
