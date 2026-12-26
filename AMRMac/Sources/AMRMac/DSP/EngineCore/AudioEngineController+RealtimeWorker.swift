//
//  AudioEngineController+RealtimeWorker.swift
//  AMRMac
//
//  Real-Time Pipeline Coordinator Thread (Node 0 -> Node 1 -> Node 2 -> Node 3 -> Node 4):
//  - Mach THREAD_TIME_CONSTRAINT_POLICY promotion (strict computation < constraint <= period)
//  - Lossless 16-sample DSD/ASRC carry-over buffer (zero sample drop on non-multiple-of-16 ASRC blocks)
//  - TOCTOU-free Mastering Restoration & Headroom ISP coordination
//

import Accelerate
import CAtomicPrimitives
import CoreAudio
import Darwin
import Foundation

extension AudioEngineController {

    internal nonisolated func resetSDMCarryOver() {
        sdmCarryCount = 0
        memset(sdmCarryL, 0, 16 * MemoryLayout<Double>.stride)
        memset(sdmCarryR, 0, 16 * MemoryLayout<Double>.stride)
    }

    /// Сверхбыстрая SIMD-санитизация захваченного стерео-тайла (`~80 нс` на 512 сэмплов в штатном режиме без ветвлений):
    /// `vDSP_sve` (`FADD`) гарантированно обнаруживает любой `NaN` / `±Inf` (в отличие от ARM64 `FMAXNM` в `vDSP_maxmgv`),
    /// а `vDSP_maxmgv` отлавливает неинициализированные / целочисленно-переинтерпретированные выбросы `|x| > 8.0`.
    /// Исключает отравление `65k`/`262k`-tap FFT `FDL` в `UPOLS` (`HQ NOS PCM`) и IIR-биквадов `RoomEQ`.
    @inline(__always)
    public nonisolated static func sanitizeCapturedFloat32TileInPlace(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        let n = vDSP_Length(frameCount)
        var sumL: Float = 0.0
        var sumR: Float = 0.0
        var peakL: Float = 0.0
        var peakR: Float = 0.0
        vDSP_sve(left, 1, &sumL, n)
        vDSP_sve(right, 1, &sumR, n)
        vDSP_maxmgv(left, 1, &peakL, n)
        vDSP_maxmgv(right, 1, &peakR, n)
        if !sumL.isFinite || !peakL.isFinite || peakL > 8.0 {
            for i in 0..<frameCount {
                let v = left[i]
                if !v.isFinite || abs(v) > 8.0 {
                    left[i] = 0.0
                }
            }
        }
        if !sumR.isFinite || !peakR.isFinite || peakR > 8.0 {
            for i in 0..<frameCount {
                let v = right[i]
                if !v.isFinite || abs(v) > 8.0 {
                    right[i] = 0.0
                }
            }
        }
    }

    /// Быстрая `FP64` SIMD-проверка планарного стерео-тайла (`vDSP_sveD` + `vDSP_maxmgvD`, `~60 нс` на 512 сэмплов)
    /// между каскадами `Pre-DSP -> UPOLS Oversampler -> ZOH/LNS15`. Возвращает `true`, если был обнаружен и обнулён
    /// хотя бы один `NaN` / `±Inf` / аномальный выброс `|x| > maxAbs` (сигнал к немедленному сбросу истории фильтра).
    @discardableResult
    @inline(__always)
    public nonisolated static func sanitizePlanarDoubleTileInPlace(
        left: UnsafeMutablePointer<Double>,
        right: UnsafeMutablePointer<Double>,
        frameCount: Int,
        maxAbs: Double = 8.0
    ) -> Bool {
        guard frameCount > 0 else { return false }
        let n = vDSP_Length(frameCount)
        var sumL: Double = 0.0
        var sumR: Double = 0.0
        var peakL: Double = 0.0
        var peakR: Double = 0.0
        vDSP_sveD(left, 1, &sumL, n)
        vDSP_sveD(right, 1, &sumR, n)
        vDSP_maxmgvD(left, 1, &peakL, n)
        vDSP_maxmgvD(right, 1, &peakR, n)
        var scrubbed = false
        if !sumL.isFinite || !peakL.isFinite || peakL > maxAbs {
            scrubbed = true
            for i in 0..<frameCount {
                let v = left[i]
                if !v.isFinite || abs(v) > maxAbs {
                    left[i] = 0.0
                }
            }
        }
        if !sumR.isFinite || !peakR.isFinite || peakR > maxAbs {
            scrubbed = true
            for i in 0..<frameCount {
                let v = right[i]
                if !v.isFinite || abs(v) > maxAbs {
                    right[i] = 0.0
                }
            }
        }
        return scrubbed
    }

    internal nonisolated func dispatchNetworkDSDPlanarBytes(
        leftMSB: UnsafePointer<UInt8>,
        rightMSB: UnsafePointer<UInt8>,
        byteCountPerChannel: Int,
        scratch: UnsafeMutablePointer<UInt8>,
        includeSilenceSkippedSubscribers: Bool = true
    ) {
        guard byteCountPerChannel > 0 else { return }
        networkStreamLock.lock()
        guard !networkStreamSubscribers.isEmpty else {
            networkStreamLock.unlock()
            return
        }
        var dffCallbacks: [@Sendable (Data) -> Void] = []
        var dffRawCallbacks: [@Sendable (UnsafePointer<UInt8>, Int) -> Void] = []
        var customDeliveries: [(@Sendable (Data) -> Void, Data)] = []
        var rawDataDeliveries: [(@Sendable (UnsafePointer<UInt8>, Int) -> Void, Data)] = []
        var rawScratchDeliveries: [(@Sendable (UnsafePointer<UInt8>, Int) -> Void, UnsafePointer<UInt8>, Int)] = []
        var scratchOffset = 0

        for sub in networkStreamSubscribers.values {
            if !includeSilenceSkippedSubscribers && sub.skipSyntheticIdleSilence {
                continue
            }
            switch sub.format {
            case .dsdiff:
                if let rawCB = sub.onRawBytes {
                    dffRawCallbacks.append(rawCB)
                }
                if let chunkCB = sub.onChunk {
                    dffCallbacks.append(chunkCB)
                }
            case .dsf:
                let payload = sub.dsfAccumulator.appendPlanarMSBBytes(
                    leftMSB: leftMSB,
                    rightMSB: rightMSB,
                    byteCountPerChannel: byteCountPerChannel
                )
                if !payload.isEmpty {
                    if let rawCB = sub.onRawBytes {
                        rawDataDeliveries.append((rawCB, payload))
                    }
                    if let chunkCB = sub.onChunk {
                        customDeliveries.append((chunkCB, payload))
                    }
                }
            case .dsdU32BE, .dsdU32LE:
                let isLE = (sub.format == .dsdU32LE)
                if let rawCB = sub.onRawBytes, sub.onChunk == nil {
                    let dst = scratch.advanced(by: scratchOffset)
                    let written = sub.dsdU32Accumulator.appendPlanarMSBBytes(
                        leftMSB: leftMSB,
                        rightMSB: rightMSB,
                        byteCountPerChannel: byteCountPerChannel,
                        littleEndianWords: isLE,
                        into: dst
                    )
                    if written > 0 {
                        rawScratchDeliveries.append((rawCB, UnsafePointer(dst), written))
                        scratchOffset += (written + 15) & ~15
                    }
                } else {
                    let payload = sub.dsdU32Accumulator.appendPlanarMSBBytes(
                        leftMSB: leftMSB,
                        rightMSB: rightMSB,
                        byteCountPerChannel: byteCountPerChannel,
                        littleEndianWords: isLE
                    )
                    if !payload.isEmpty {
                        if let rawCB = sub.onRawBytes {
                            rawDataDeliveries.append((rawCB, payload))
                        }
                        if let chunkCB = sub.onChunk {
                            customDeliveries.append((chunkCB, payload))
                        }
                    }
                }
            case .dopS32LE:
                let dopFrames = byteCountPerChannel / 2
                if dopFrames > 0 {
                    let byteLen = dopFrames * 8
                    if let rawCB = sub.onRawBytes, sub.onChunk == nil {
                        let dst = scratch.advanced(by: scratchOffset)
                        dst.withMemoryRebound(to: Int32.self, capacity: dopFrames * 2) { s32Scratch in
                            sub.dopPackerState.packPlanarBytesToInterleavedS32(
                                leftBytes: leftMSB,
                                rightBytes: rightMSB,
                                stereoFrameCount: dopFrames,
                                into: s32Scratch
                            )
                        }
                        rawScratchDeliveries.append((rawCB, UnsafePointer(dst), byteLen))
                        scratchOffset += (byteLen + 15) & ~15
                    } else {
                        let dst = scratch.advanced(by: scratchOffset)
                        let payload: Data = dst.withMemoryRebound(to: Int32.self, capacity: dopFrames * 2) { s32Scratch in
                            sub.dopPackerState.packPlanarBytesToInterleavedS32(
                                leftBytes: leftMSB,
                                rightBytes: rightMSB,
                                stereoFrameCount: dopFrames,
                                into: s32Scratch
                            )
                            return Data(bytes: s32Scratch, count: byteLen)
                        }
                        if let rawCB = sub.onRawBytes {
                            rawDataDeliveries.append((rawCB, payload))
                        }
                        if let chunkCB = sub.onChunk {
                            customDeliveries.append((chunkCB, payload))
                        }
                    }
                }
            case .pcm16LE, .pcm24LE, .pcm32LE:
                break
            }
        }
        networkStreamLock.unlock()

        for (rawCB, ptr, byteLen) in rawScratchDeliveries {
            rawCB(ptr, byteLen)
        }

        if !dffCallbacks.isEmpty || !dffRawCallbacks.isEmpty {
            NetworkDSDStreamFormatter.interleaveStereoDSDIFFBytes(
                leftMSB: leftMSB,
                rightMSB: rightMSB,
                byteCountPerChannel: byteCountPerChannel,
                into: scratch
            )
            let totalLen = byteCountPerChannel * 2
            for rawCB in dffRawCallbacks {
                rawCB(UnsafePointer(scratch), totalLen)
            }
            if !dffCallbacks.isEmpty {
                let dffData = Data(bytes: scratch, count: totalLen)
                for cb in dffCallbacks {
                    cb(dffData)
                }
            }
        }

        for (rawCB, payload) in rawDataDeliveries {
            payload.withUnsafeBytes { raw in
                if let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    rawCB(ptr, raw.count)
                }
            }
        }
        for (cb, payload) in customDeliveries {
            cb(payload)
        }
    }

    internal nonisolated func dispatchNetworkNOSPCM24Words(
        words: UnsafePointer<Int32>,
        frameCount: Int,
        scratch: UnsafeMutablePointer<UInt8>
    ) {
        guard frameCount > 0 else { return }
        networkStreamLock.lock()
        guard !networkStreamSubscribers.isEmpty else {
            networkStreamLock.unlock()
            return
        }
        var pcm16Callbacks: [@Sendable (Data) -> Void] = []
        var pcm16RawCallbacks: [@Sendable (UnsafePointer<UInt8>, Int) -> Void] = []
        var pcm24Callbacks: [@Sendable (Data) -> Void] = []
        var pcm24RawCallbacks: [@Sendable (UnsafePointer<UInt8>, Int) -> Void] = []
        var pcm32Callbacks: [@Sendable (Data) -> Void] = []
        var pcm32RawCallbacks: [@Sendable (UnsafePointer<UInt8>, Int) -> Void] = []

        for sub in networkStreamSubscribers.values {
            switch sub.format {
            case .pcm16LE:
                if let rawCB = sub.onRawBytes { pcm16RawCallbacks.append(rawCB) }
                if let chunkCB = sub.onChunk { pcm16Callbacks.append(chunkCB) }
            case .pcm24LE:
                if let rawCB = sub.onRawBytes { pcm24RawCallbacks.append(rawCB) }
                if let chunkCB = sub.onChunk { pcm24Callbacks.append(chunkCB) }
            case .pcm32LE:
                if let rawCB = sub.onRawBytes { pcm32RawCallbacks.append(rawCB) }
                if let chunkCB = sub.onChunk { pcm32Callbacks.append(chunkCB) }
            default:
                break
            }
        }
        networkStreamLock.unlock()

        if !pcm16Callbacks.isEmpty || !pcm16RawCallbacks.isEmpty {
            SDMLinkPCMPacker.packS32LEToS16LE(
                words: words,
                wordCount: frameCount * 2,
                into: scratch
            )
            let byteLen = frameCount * 4
            for rawCB in pcm16RawCallbacks {
                rawCB(UnsafePointer(scratch), byteLen)
            }
            if !pcm16Callbacks.isEmpty {
                let pcm16Data = Data(bytes: scratch, count: byteLen)
                for cb in pcm16Callbacks {
                    cb(pcm16Data)
                }
            }
        }
        if !pcm24Callbacks.isEmpty || !pcm24RawCallbacks.isEmpty {
            NetworkDSDStreamFormatter.packS32LEToS24LE(
                words: words,
                wordCount: frameCount * 2,
                into: scratch
            )
            let byteLen = frameCount * 6
            for rawCB in pcm24RawCallbacks {
                rawCB(UnsafePointer(scratch), byteLen)
            }
            if !pcm24Callbacks.isEmpty {
                let pcm24Data = Data(bytes: scratch, count: byteLen)
                for cb in pcm24Callbacks {
                    cb(pcm24Data)
                }
            }
        }
        if !pcm32Callbacks.isEmpty || !pcm32RawCallbacks.isEmpty {
            let byteLen = frameCount * 8
            let wordsBytePtr = UnsafeRawPointer(words).assumingMemoryBound(to: UInt8.self)
            for rawCB in pcm32RawCallbacks {
                rawCB(wordsBytePtr, byteLen)
            }
            if !pcm32Callbacks.isEmpty {
                let pcm32Data = Data(bytes: words, count: byteLen)
                for cb in pcm32Callbacks {
                    cb(pcm32Data)
                }
            }
        }
    }

    /// Вычисляет размер `10–15 мс` переходного моста `0x69` (`01101001b`, строго `50%` плотность единиц = `0.000 В DC`)
    /// в байтах на канал, кратный `672` байтам/канал (`168` стерео-фреймов `DSD_U32` = `1344 B` UDP-датаграммы = `336` DoP-фреймов),
    /// чтобы при сбросе интеграторов SDM-7 на стыке треков или частот не возникало ни скачка постоянной составляющей в ФНЧ ЦАПа,
    /// ни остаточных `1..3` байт в `DSDU32PlanarAccumulator`.
    internal nonisolated static func computeZeroDCDSDBridgeBytesPerChannel(
        modulatorRateHz: Int,
        durationMs: Double = 12.0,
        maxBytesPerChannel: Int
    ) -> Int {
        guard modulatorRateHz > 0 && maxBytesPerChannel >= 4 else { return 0 }
        let bytesPerSecPerCh = Double(modulatorRateHz) / 8.0
        let rawBytes = Int(((bytesPerSecPerCh * max(1.0, durationMs)) / 1_000.0).rounded())
        let packetQuantumBytesPerCh = 672 // 672 B/ch * 2 ch = 1,344 B (168 stereo DSD_U32 frames)
        if maxBytesPerChannel >= packetQuantumBytesPerCh {
            let maxQuanta = maxBytesPerChannel / packetQuantumBytesPerCh
            let targetQuanta = max(1, min(maxQuanta, (rawBytes + packetQuantumBytesPerCh / 2) / packetQuantumBytesPerCh))
            return targetQuanta * packetQuantumBytesPerCh
        }
        return (min(maxBytesPerChannel, max(4, rawBytes)) / 4) * 4
    }

    /// Вставляет `10–15 мс` нейтральной DSD-тишины `0x69` (`0.000 В DC`) в сетевые потоки `UPnP .dff/.dsf` и `SDM-Link`
    /// на стыке сброса интеграторов дельта-сигма модулятора SDM-7 (Пункт 6.2 ТЗ).
    internal nonisolated func dispatchNetworkDSDZeroDCTransitionBridge(
        modulatorRateHz: Int,
        dsdScratchL: UnsafeMutablePointer<UInt8>,
        dsdScratchR: UnsafeMutablePointer<UInt8>,
        maxDSDBytesPerChannel: Int,
        outScratch: UnsafeMutablePointer<UInt8>,
        durationMs: Double = 12.0
    ) {
        let totalBytesPerCh = Self.computeZeroDCDSDBridgeBytesPerChannel(
            modulatorRateHz: modulatorRateHz,
            durationMs: durationMs,
            maxBytesPerChannel: max(4, maxDSDBytesPerChannel * 4)
        )
        guard totalBytesPerCh > 0 else { return }
        let safeTileCap = max(4, (maxDSDBytesPerChannel / 672) * 672)
        var remaining = totalBytesPerCh
        while remaining > 0 {
            let chunk = min(remaining, safeTileCap > 0 ? safeTileCap : maxDSDBytesPerChannel)
            guard chunk > 0 else { break }
            memset(dsdScratchL, Int32(NetworkDSDStreamFormatter.dsdSilenceByteMSB), chunk)
            memset(dsdScratchR, Int32(NetworkDSDStreamFormatter.dsdSilenceByteMSB), chunk)
            dispatchNetworkDSDPlanarBytes(
                leftMSB: dsdScratchL,
                rightMSB: dsdScratchR,
                byteCountPerChannel: chunk,
                scratch: outScratch,
                includeSilenceSkippedSubscribers: true
            )
            remaining -= chunk
        }
    }

    internal nonisolated func dispatchNetworkSilenceTile(
        route: SampleRateRouteDecision,
        inputFrames: Int,
        dsdScratchL: UnsafeMutablePointer<UInt8>,
        dsdScratchR: UnsafeMutablePointer<UInt8>,
        maxDSDBytesPerChannel: Int,
        outScratch: UnsafeMutablePointer<UInt8>
    ) {
        let hasEligibleSubscribers = networkStreamLock.withLock {
            networkStreamSubscribers.values.contains(where: { !$0.skipSyntheticIdleSilence })
        }
        guard hasEligibleSubscribers else { return }

        let osRatio = Double(route.targetModulatorRateHz) / Double(max(1, route.inputSampleRateHz))
        if route.effectiveMode == .sdmDoP {
            let dsdSamples = max(16, Int((Double(inputFrames) * osRatio).rounded())) & ~15
            let bytesPerCh = min(maxDSDBytesPerChannel, max(2, dsdSamples >> 3))
            memset(dsdScratchL, Int32(NetworkDSDStreamFormatter.dsdSilenceByteMSB), bytesPerCh)
            memset(dsdScratchR, Int32(NetworkDSDStreamFormatter.dsdSilenceByteMSB), bytesPerCh)
            dispatchNetworkDSDPlanarBytes(
                leftMSB: dsdScratchL,
                rightMSB: dsdScratchR,
                byteCountPerChannel: bytesPerCh,
                scratch: outScratch,
                includeSilenceSkippedSubscribers: false
            )
        } else {
            networkStreamLock.lock()
            var pcm24Callbacks: [@Sendable (Data) -> Void] = []
            var pcm32Callbacks: [@Sendable (Data) -> Void] = []
            for sub in networkStreamSubscribers.values where !sub.skipSyntheticIdleSilence {
                if sub.format == .pcm24LE, let cb = sub.onChunk {
                    pcm24Callbacks.append(cb)
                } else if sub.format == .pcm32LE, let cb = sub.onChunk {
                    pcm32Callbacks.append(cb)
                }
            }
            networkStreamLock.unlock()
            guard !pcm24Callbacks.isEmpty || !pcm32Callbacks.isEmpty else { return }
            let pcmFrames = max(16, Int((Double(inputFrames) * osRatio).rounded()))
            if !pcm24Callbacks.isEmpty {
                let zero24 = Data(repeating: 0, count: pcmFrames * 6)
                for cb in pcm24Callbacks { cb(zero24) }
            }
            if !pcm32Callbacks.isEmpty {
                let zero32 = Data(repeating: 0, count: pcmFrames * 8)
                for cb in pcm32Callbacks { cb(zero32) }
            }
        }
    }

    /// Вычисляет верхний безопасный потолок линейного коэффициента усиления `HeadroomISPProcessor` с учётом:
    /// - режима мастеринговой реставрации `MasteringDeClipMode` (`-3.6` / `-4.5 дБ`);
    /// - порога устойчивости 7-порядкового 1-битного модулятора `SDM7` (`<= -2.0 дБ` в режиме `.sdmDoP`);
    /// - фактического подъёма ВЧ `ZOH sinc⁻¹` в звуковой полосе `0 – 20 кГц` при оверсэмплинге `HQ NOS PCM`
    ///   (`+0.012 дБ` на `8x/16x` `352.8..768 кГц` -> потолок `-0.05 дБ`, без ложного занижения громкости до `-1.1 дБ`,
    ///   которое требуется только для нефильтрованного прохода `1:1` без оверсэмплинга).
    @usableFromInline
    internal static func computeModeSafeHeadroomCapGain(
        effectiveMode: DSPEngineMode,
        inputRateHz: Int,
        targetRateHz: Int,
        deClipMode: MasteringDeClipMode,
        zohEnabled: Bool
    ) -> Double {
        let deClipCapGain: Double = (deClipMode == .studio)
            ? 0.5956621435290105 // -4.5 dB
            : ((deClipMode == .off) ? 1.0 : 0.6606934480075959) // -3.6 dB

        switch effectiveMode {
        case .bitPerfectPassthrough:
            return deClipCapGain
        case .sdmDoP:
            // Жёсткий барьер устойчивости интеграторов 7-го порядка 1-битного SDM (не выше -2.0 дБ даже при ручном JSON)
            return min(deClipCapGain, 0.7943282347242815)
        case .hqNOSPCM:
            guard zohEnabled else {
                // Запас -0.02 дБ (0.99770) удерживает чистый сигнал <= 0.0 dBFS при Headroom = 0.0 дБ строго ниже
                // порога post-oversampler True Peak лимитера (-0.01 dBFS = 0.99885), исключая ложные срабатывания.
                return min(deClipCapGain, 0.9977000638225533)
            }
            let safeInRate = max(1, inputRateHz)
            let osFactor = targetRateHz / safeInRate
            let zohCap: Double
            if targetRateHz <= safeInRate || osFactor <= 1 {
                // Прямой проход 1:1 (например, вход уже 705.6/768 кГц без кирпичного ФНЧ оверсэмплера): защита от одиночной ступеньки c0 = 1.1082
                zohCap = 0.8810488735547721 // -1.10 dB
            } else if osFactor >= 8 {
                // 8x / 16x оверсэмплинг (44.1..96 -> 352.8..768 кГц): подъём sinc⁻¹ на 20 кГц <= +0.046 дБ (+0.0115 дБ @ 705.6/768 кГц)
                zohCap = 0.9942600739529567 // -0.05 dB
            } else if osFactor >= 4 {
                // 4x оверсэмплинг (176.4/192 -> 705.6/768 кГц или 44.1/48 -> 176.4/192 кГц): подъём sinc⁻¹ на 20 кГц <= +0.184 дБ
                zohCap = 0.9749896377173874 // -0.22 dB
            } else {
                // 2x оверсэмплинг (352.8/384 -> 705.6/768 кГц)
                zohCap = 0.9440608762859234 // -0.50 dB
            }
            return min(deClipCapGain, zohCap)
        }
    }

    internal static func computeMachTimeConstraintParams(chunkDurationMs: Int) -> (periodMs: Double, computationMs: Double, constraintMs: Double) {
        let quantumMs = min(max(Double(chunkDurationMs), 5.0), 12.0)
        let constraintMs = quantumMs * 0.90
        let computationMs = min(quantumMs * 0.60, constraintMs - 0.5)
        return (quantumMs, computationMs, constraintMs)
    }

    internal func spawnWorkerThread(initialGeneration: UInt64) {
        pipelineShouldStop = false
        _workerStartGeneration = initialGeneration
        var attr = pthread_attr_t()
        pthread_attr_init(&attr)
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0)

        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()
        var thread: pthread_t?
        let rc = pthread_create(
            &thread,
            &attr,
            { rawCtx -> UnsafeMutableRawPointer? in
                let controller = Unmanaged<AudioEngineController>.fromOpaque(rawCtx).takeUnretainedValue()
                controller.realtimePipelineLoop()
                return nil
            },
            unmanagedSelf
        )
        pthread_attr_destroy(&attr)
        if rc == 0 {
            pipelineThread = thread
        }
    }

    internal func stopWorkerThreadOnly() {
        pipelineShouldStop = true
        if let thread = pipelineThread {
            pthread_join(thread, nil)
            pipelineThread = nil
        }
    }

    internal nonisolated func realtimePipelineLoop() {
        pthread_setname_np("com.amr.dsp.PipelineCoordinator")

        // Pre-warm x86_64/Rosetta SIMD ISA cache before entering Mach time-constraint policy
        _ = amr_sdm7_active_simd_isa()

        let (initialCfg, initialIsNet) = withStateLock { (_cachedConfig, _isNetworkTransportActive) }
        let usesBlockingMetalGPU = { [unowned self] (c: EngineConfiguration) -> Bool in
            (c.oversamplerBackend == .metalOverlapSave) && !self.metalOversampler.usesDirectUPOLSEngine
        }
        var isTimeConstraintPromoted = false
        if !usesBlockingMetalGPU(initialCfg) && (!initialIsNet || hasOnlyLockFreeNetworkSubscribers) {
            let tc = Self.computeMachTimeConstraintParams(chunkDurationMs: initialCfg.chunkDurationMs)
            isTimeConstraintPromoted = MachRealtimeThreadPolicy.promoteCurrentThread(
                periodMs: tc.periodMs,
                computationMs: tc.computationMs,
                constraintMs: tc.constraintMs
            )
        } else {
            _ = MachRealtimeThreadPolicy.demoteToInteractiveStandardPolicy()
        }

        // Обработка выполняется кэш-локальными тайлами по 512 входных кадров (помещаются в L2 кэш Apple Silicon)
        let tileFrames = 512
        let floatInL = UnsafeMutablePointer<Float>.allocate(capacity: tileFrames)
        let floatInR = UnsafeMutablePointer<Float>.allocate(capacity: tileFrames)
        floatInL.initialize(repeating: 0.0, count: tileFrames)
        floatInR.initialize(repeating: 0.0, count: tileFrames)
        let node1Buf = AlignedPlanarDoubleBuffer(capacityFrames: tileFrames)

        // Максимальный коэффициент оверсэмплинга для 512 входных кадров при DSD512 (x512) = 262 144 кадра
        let maxOversampledFrames = tileFrames * 512 + 64
        let oversampledBuf = AlignedPlanarDoubleBuffer(capacityFrames: maxOversampledFrames)
        // Выровненный буфер склейки [carry (0..15) | oversampledFrames] при дробном ASRC
        let sdmStagingBuf = AlignedPlanarDoubleBuffer(capacityFrames: maxOversampledFrames + 32)

        let maxDSDBytesPerChannel = (maxOversampledFrames + 32) / 8 + 16
        let dsdBytesL = UnsafeMutablePointer<UInt8>.allocate(capacity: maxDSDBytesPerChannel)
        let dsdBytesR = UnsafeMutablePointer<UInt8>.allocate(capacity: maxDSDBytesPerChannel)
        dsdBytesL.initialize(repeating: NetworkDSDStreamFormatter.dsdSilenceByteMSB, count: maxDSDBytesPerChannel)
        dsdBytesR.initialize(repeating: NetworkDSDStreamFormatter.dsdSilenceByteMSB, count: maxDSDBytesPerChannel)

        let maxPackedWords = (maxOversampledFrames + 32) * 2 + 32
        let packedWordsOut = UnsafeMutablePointer<Int32>.allocate(capacity: maxPackedWords)
        packedWordsOut.initialize(repeating: 0, count: maxPackedWords)
        let maxNetworkScratchBytes = (maxOversampledFrames + 64) * 6
        let networkByteScratchRaw = UnsafeMutableRawPointer.allocate(byteCount: maxNetworkScratchBytes, alignment: 16)
        networkByteScratchRaw.initializeMemory(as: UInt8.self, repeating: 0, count: maxNetworkScratchBytes)
        let networkByteScratch = networkByteScratchRaw.bindMemory(to: UInt8.self, capacity: maxNetworkScratchBytes)

        defer {
            setSilentStandby(false)
            floatInL.deallocate()
            floatInR.deallocate()
            dsdBytesL.deallocate()
            dsdBytesR.deallocate()
            packedWordsOut.deallocate()
            networkByteScratchRaw.deallocate()
        }

        var appliedGen = _workerStartGeneration
        var appliedFlushGen: UInt64 = withStateLock { _discontinuityFlushGeneration }
        var appliedMicroRelatchHoldBeginGen: UInt64 = withStateLock { _tapMicroRelatchHoldBeginGeneration }
        var appliedMicroRelatchGen: UInt64 = withStateLock { _tapMicroRelatchGeneration }
        var appliedFadeOutGen: UInt64 = withStateLock { _trackSwitchFadeOutGeneration }
        var activeFadeOutMuteDeadlineNs: UInt64 = 0
        var activeMicroRelatchHoldDeadlineNs: UInt64 = 0
        var pendingMicroRelatchWaveBridge: Bool = false
        var lastOversamplerInputL: Double = 0.0
        var lastOversamplerInputR: Double = 0.0
        let initialRoute = withStateLock { _activeRoute }
        var appliedProfile = initialCfg.profile
        var appliedTrellis = initialCfg.trellisOrder
        var appliedIsi = initialCfg.isiRegularizerEnabled
        var appliedDSDMultiplier = initialRoute.dsdMultiplier
        var appliedBaseGrid = initialRoute.baseGrid
        var appliedZohEnabled = initialCfg.zohCompensationEnabled
        var appliedIspEnabled = initialCfg.ispProtectionEnabled
        var lastLoggedEffectiveTrellis = sdmExecutor.effectiveTrellisOrder
        var lastEffectiveMode: DSPEngineMode = initialRoute.effectiveMode
        var lastInputRateHz: Int = initialRoute.inputSampleRateHz
        var lastTargetRateHz: Int = initialRoute.targetModulatorRateHz
        var silentInputFramesRun: Int = 0
        var localSilentStandby: Bool = false
        var pendingZeroDCDSDBridge: Bool = (initialRoute.effectiveMode == .sdmDoP)
            && (!initialIsNet || hasOnlyLockFreeNetworkSubscribers)
        var lastNetworkAudioClockNs: UInt64 = DispatchTime.now().uptimeNanoseconds
        var nextNetTestNoiseClockNs: UInt64 = 0
        var lastFastLoadPct: Double = 0.0
        setSilentStandby(false)

        while !pipelineShouldStop {
            let (cfg, route, curGen, flushGen, microRelatchHoldBeginGen, microRelatchHoldDeadlineNs, microRelatchGen, fadeOutGen, fadeOutDeadlineNs, isLocal, isNet) = withStateLock {
                (
                    _cachedConfig,
                    _activeRoute,
                    _liveParamGeneration,
                    _discontinuityFlushGeneration,
                    _tapMicroRelatchHoldBeginGeneration,
                    _tapMicroRelatchHoldDeadlineNs,
                    _tapMicroRelatchGeneration,
                    _trackSwitchFadeOutGeneration,
                    _trackSwitchMuteDeadlineNs,
                    _isLocalFilePlaybackActive,
                    _isNetworkTransportActive
                )
            }

            if flushGen != appliedFlushGen {
                appliedFlushGen = flushGen
                appliedMicroRelatchHoldBeginGen = microRelatchHoldBeginGen
                appliedMicroRelatchGen = microRelatchGen
                appliedFadeOutGen = fadeOutGen
                activeFadeOutMuteDeadlineNs = 0
                activeMicroRelatchHoldDeadlineNs = 0
                pendingMicroRelatchWaveBridge = false
                lastOversamplerInputL = 0.0
                lastOversamplerInputR = 0.0
                _ = captureRingBuffer.discardAvailableForConsumer()
                resetSDMCarryOver()
                MasteringRestorationService.shared.dspEngineProcessor.resetState()
                RoomAcousticService.shared.dspEngineProcessor.resetState()
                LateNightDRCService.shared.dspEngineProcessor.resetState()
                headroomISP.reset()
                amxOversampler.reset()
                metalOversampler.reset()
                nosZOHCompensator.reset()
                nosTruePeakLimiter.updateSampleRate(route.targetModulatorRateHz)
                nosTruePeakLimiter.reset()
                nosQuantizerL.sampleRateHz = route.targetModulatorRateHz
                nosQuantizerR.sampleRateHz = route.targetModulatorRateHz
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
                appliedProfile = cfg.profile
                appliedTrellis = cfg.trellisOrder
                appliedIsi = cfg.isiRegularizerEnabled
                appliedDSDMultiplier = route.dsdMultiplier
                appliedBaseGrid = route.baseGrid
                lastEffectiveMode = route.effectiveMode
                lastInputRateHz = route.inputSampleRateHz
                lastTargetRateHz = route.targetModulatorRateHz
                lastLoggedEffectiveTrellis = sdmExecutor.effectiveTrellisOrder
                networkStreamLock.withLock {
                    for sub in networkStreamSubscribers.values {
                        sub.resetAccumulators()
                    }
                }
                pendingZeroDCDSDBridge = (route.effectiveMode == .sdmDoP)
                silentInputFramesRun = 0
                if localSilentStandby {
                    localSilentStandby = false
                    setSilentStandby(false)
                }
                fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 12.0)
            } else if microRelatchGen != appliedMicroRelatchGen {
                appliedMicroRelatchGen = microRelatchGen
                appliedMicroRelatchHoldBeginGen = microRelatchHoldBeginGen
                activeMicroRelatchHoldDeadlineNs = 0
                _ = captureRingBuffer.discardAvailableForConsumer()
                if !localSilentStandby {
                    if fadeEnvelope.currentGain <= 0.05 {
                        pendingMicroRelatchWaveBridge = false
                        fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 14.0)
                    } else {
                        pendingMicroRelatchWaveBridge = true
                    }
                }
            } else if microRelatchHoldBeginGen != appliedMicroRelatchHoldBeginGen {
                appliedMicroRelatchHoldBeginGen = microRelatchHoldBeginGen
                activeMicroRelatchHoldDeadlineNs = microRelatchHoldDeadlineNs
                if !localSilentStandby && activeMicroRelatchHoldDeadlineNs != 0 {
                    fadeEnvelope.startRamp(to: 0.0, sampleRateHz: route.inputSampleRateHz, durationMs: 8.0)
                }
            } else if activeMicroRelatchHoldDeadlineNs != 0 && DispatchTime.now().uptimeNanoseconds >= activeMicroRelatchHoldDeadlineNs {
                activeMicroRelatchHoldDeadlineNs = 0
                fadeEnvelope.startRamp(to: 1.0, sampleRateHz: route.inputSampleRateHz, durationMs: 14.0)
            } else if fadeOutGen != appliedFadeOutGen {
                appliedFadeOutGen = fadeOutGen
                activeFadeOutMuteDeadlineNs = fadeOutDeadlineNs
                // Плавный 6-мс косинусный fade-out текущего сигнала до 0.0 через живую FIR-историю UPOLS/ZOH
                // без ступенчатого сброса 65k/262k тапов посреди звучащей волны уходящего трека!
                fadeEnvelope.startRamp(to: 0.0, sampleRateHz: route.inputSampleRateHz, durationMs: 6.0)
            } else if activeFadeOutMuteDeadlineNs != 0 && DispatchTime.now().uptimeNanoseconds >= activeFadeOutMuteDeadlineNs {
                activeFadeOutMuteDeadlineNs = 0
                fadeEnvelope.startRamp(to: 1.0, sampleRateHz: route.inputSampleRateHz, durationMs: 12.0)
            }

            if route.effectiveMode != lastEffectiveMode
                || route.inputSampleRateHz != lastInputRateHz
                || route.targetModulatorRateHz != lastTargetRateHz {
                activeMicroRelatchHoldDeadlineNs = 0
                pendingMicroRelatchWaveBridge = false
                lastOversamplerInputL = 0.0
                lastOversamplerInputR = 0.0
                resetSDMCarryOver()
                MasteringRestorationService.shared.dspEngineProcessor.resetState()
                RoomAcousticService.shared.dspEngineProcessor.resetState()
                LateNightDRCService.shared.dspEngineProcessor.resetState()
                headroomISP.reset()
                amxOversampler.reset()
                metalOversampler.reset()
                nosZOHCompensator.reset()
                nosTruePeakLimiter.updateSampleRate(route.targetModulatorRateHz)
                nosTruePeakLimiter.reset()
                nosQuantizerL.sampleRateHz = route.targetModulatorRateHz
                nosQuantizerR.sampleRateHz = route.targetModulatorRateHz
                nosQuantizerL.reset()
                nosQuantizerR.reset()
                pendingZeroDCDSDBridge = (route.effectiveMode == .sdmDoP)
                fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 12.0)
                lastEffectiveMode = route.effectiveMode
                lastInputRateHz = route.inputSampleRateHz
                lastTargetRateHz = route.targetModulatorRateHz
                silentInputFramesRun = 0
                if localSilentStandby {
                    localSilentStandby = false
                    setSilentStandby(false)
                }
                if route.effectiveMode == .sdmDoP && (!isNet || hasOnlyLockFreeNetworkSubscribers) {
                    pendingZeroDCDSDBridge = true
                }
                fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 12.0)
            }

            // Потокобезопасное применение live-изменений конфигурации строго на рабочем потоке (0 data races!)
            if curGen != appliedGen {
                appliedGen = curGen
                headroomISP.headroomDB = cfg.headroomDB
                headroomISP.ispProtectionEnabled = cfg.ispProtectionEnabled
                appliedIspEnabled = cfg.ispProtectionEnabled
                nosQuantizerL.mode = cfg.nosDitherMode
                nosQuantizerR.mode = cfg.nosDitherMode
                appliedZohEnabled = cfg.zohCompensationEnabled

                let wantsTimeConstraint = !usesBlockingMetalGPU(cfg)
                    && !localSilentStandby
                    && (!isNet || hasOnlyLockFreeNetworkSubscribers)
                if wantsTimeConstraint && !isTimeConstraintPromoted {
                    let dynTC = Self.computeMachTimeConstraintParams(chunkDurationMs: cfg.chunkDurationMs)
                    isTimeConstraintPromoted = MachRealtimeThreadPolicy.promoteCurrentThread(
                        periodMs: dynTC.periodMs,
                        computationMs: dynTC.computationMs,
                        constraintMs: dynTC.constraintMs
                    )
                } else if !wantsTimeConstraint && isTimeConstraintPromoted {
                    isTimeConstraintPromoted = false
                    _ = MachRealtimeThreadPolicy.demoteToInteractiveStandardPolicy()
                }

                if cfg.profile != appliedProfile
                    || cfg.trellisOrder != appliedTrellis
                    || cfg.isiRegularizerEnabled != appliedIsi
                    || route.dsdMultiplier != appliedDSDMultiplier
                    || route.baseGrid != appliedBaseGrid {
                    let rateOrGridChanged = (route.dsdMultiplier != appliedDSDMultiplier) || (route.baseGrid != appliedBaseGrid)
                    appliedProfile = cfg.profile
                    appliedTrellis = cfg.trellisOrder
                    appliedIsi = cfg.isiRegularizerEnabled
                    appliedDSDMultiplier = route.dsdMultiplier
                    appliedBaseGrid = route.baseGrid
                    sdmExecutor.updateConfiguration(
                        profile: cfg.profile,
                        rate: route.dsdMultiplier,
                        grid: route.baseGrid,
                        trellisOrder: cfg.trellisOrder,
                        isiRegularizerEnabled: cfg.isiRegularizerEnabled,
                        resetStates: localSilentStandby || rateOrGridChanged
                    )
                    if rateOrGridChanged && route.effectiveMode == .sdmDoP && !localSilentStandby {
                        if isNet {
                            networkStreamLock.withLock {
                                for sub in networkStreamSubscribers.values {
                                    sub.resetAccumulators()
                                }
                            }
                        }
                        pendingZeroDCDSDBridge = true
                        fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 12.0)
                    }
                    lastLoggedEffectiveTrellis = sdmExecutor.effectiveTrellisOrder
                }
            }

            // Если выходной кольцевой буфер локального HAL заполнен более чем на 75%, ждём 2 мс (или 8 мс в режиме тихого ожидания)
            if !isNet && outputRingBuffer.availableToRead > (outputRingBuffer.capacityWords * 3) / 4 {
                usleep(localSilentStandby ? 8000 : 2000)
                continue
            }

            // Mode C -> SDM-Link: естественный backpressure по свободному месту в 8 MiB SPSC AudioRing (Пункт 1 ТЗ)
            if isNet && isLocal && SDMLinkTransportManager.shared.activeRingAvailableToWrite < (SDMLinkConstants.audioRingCapacityBytes / 4) {
                usleep(localSilentStandby ? 8000 : 2000)
                continue
            }

            // Mode C: Прямая передача нативного потока .dsf -> DoP без PCM-децимации
            if isLocal && localFileSource.isNativeDSD {
                if localSilentStandby {
                    localSilentStandby = false
                    silentInputFramesRun = 0
                    setSilentStandby(false)
                }
                let writtenFrames = localFileSource.readNextDSFDoPWords(
                    into: outputRingBuffer,
                    dopPackerState: &dopPackerState,
                    maxDoPFrames: 4096
                )
                if writtenFrames == 0 {
                    usleep(2000)
                }
                continue
            }

            // Mode C: Подкачка локального PCM-файла (WAV/FLAC/ALAC/AIFF) во входное кольцо
            if isLocal && captureRingBuffer.availableFramesToWrite >= 4096 {
                _ = localFileSource.readNextPCMChunk(into: captureRingBuffer, maxFrames: 2048)
            }

            let isTestNoise = RoomAcousticService.shared.isTestSignalPlaying
            if (isTestNoise || isLocal) && localSilentStandby {
                localSilentStandby = false
                silentInputFramesRun = 0
                setSilentStandby(false)
                if !usesBlockingMetalGPU(cfg) && (!isNet || hasOnlyLockFreeNetworkSubscribers) && !isTimeConstraintPromoted {
                    let dynTC = Self.computeMachTimeConstraintParams(chunkDurationMs: cfg.chunkDurationMs)
                    isTimeConstraintPromoted = MachRealtimeThreadPolicy.promoteCurrentThread(
                        periodMs: dynTC.periodMs,
                        computationMs: dynTC.computationMs,
                        constraintMs: dynTC.constraintMs
                    )
                }
            }

            let availableIn: Int
            if isTestNoise {
                if isNet {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let tileDurNs = UInt64(max(1_000_000, (Int64(tileFrames) * 1_000_000_000) / Int64(max(44_100, route.inputSampleRateHz))))
                    if nextNetTestNoiseClockNs == 0 || nowNs > nextNetTestNoiseClockNs &+ 250_000_000 {
                        nextNetTestNoiseClockNs = nowNs
                    }
                    if nowNs < nextNetTestNoiseClockNs {
                        usleep(1500)
                        continue
                    }
                    let dueTiles = min(4, max(1, Int((nowNs &- nextNetTestNoiseClockNs) / tileDurNs) + 1))
                    nextNetTestNoiseClockNs &+= UInt64(dueTiles) * tileDurNs
                    availableIn = dueTiles * tileFrames
                } else {
                    availableIn = max(tileFrames, (route.inputSampleRateHz * cfg.chunkDurationMs) / 1000)
                }
            } else {
                nextNetTestNoiseClockNs = 0
                availableIn = captureRingBuffer.availableFramesToRead
            }
            var synthesizingMicroRelatchHoldTile = false
            if availableIn < tileFrames && !isTestNoise && !isLocal && !localSilentStandby && activeMicroRelatchHoldDeadlineNs != 0 {
                if isNet {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let tileDurNs = UInt64(max(1_000_000, (Int64(tileFrames) * 1_000_000_000) / Int64(max(44_100, route.inputSampleRateHz))))
                    let hasLiveNetClient = (networkSubscriberCount > 0 && !DLNADiscoveryManager.shared.isRendererPausedOrStopped)
                    if hasLiveNetClient && (nowNs &- lastNetworkAudioClockNs) >= tileDurNs {
                        synthesizingMicroRelatchHoldTile = true
                    }
                } else {
                    let targetHoldWords = min(
                        (outputRingBuffer.capacityWords * 3) / 4,
                        max(32_768, ((route.dopCarrierRateHz * 150) / 1_000) * 2)
                    )
                    if outputRingBuffer.availableToRead < targetHoldWords {
                        synthesizingMicroRelatchHoldTile = true
                    }
                }
            }
            if availableIn < tileFrames && !synthesizingMicroRelatchHoldTile {
                if isNet {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let tileDurNs = UInt64(max(1_000_000, (Int64(tileFrames) * 1_000_000_000) / Int64(max(44_100, route.inputSampleRateHz))))
                    let idleGuardNs: UInt64 = 165_000_000 // 165 ms (safely above 92.9 ms 4096-frame tap interval at 44.1 kHz)
                    let hasLiveNetClient = (networkSubscriberCount > 0 && !DLNADiscoveryManager.shared.isRendererPausedOrStopped)
                    if hasLiveNetClient {
                        let elapsedIdleNs = nowNs &- lastNetworkAudioClockNs
                        if elapsedIdleNs >= max(idleGuardNs, tileDurNs) {
                            let overdueNs = elapsedIdleNs >= idleGuardNs ? (elapsedIdleNs &- idleGuardNs) : 0
                            let dueTiles = min(8, max(1, Int(overdueNs / tileDurNs) + 1))
                            for _ in 0..<dueTiles {
                                dispatchNetworkSilenceTile(
                                    route: route,
                                    inputFrames: tileFrames,
                                    dsdScratchL: dsdBytesL,
                                    dsdScratchR: dsdBytesR,
                                    maxDSDBytesPerChannel: maxDSDBytesPerChannel,
                                    outScratch: networkByteScratch
                                )
                            }
                            let stepped = lastNetworkAudioClockNs &+ UInt64(dueTiles) * tileDurNs
                            let minAllowed = nowNs &- idleGuardNs
                            lastNetworkAudioClockNs = max(stepped, minAllowed)
                        }
                    } else {
                        lastNetworkAudioClockNs = nowNs
                    }
                    if localSilentStandby {
                        let isNetDoPCarrier = networkStreamLock.withLock {
                            networkStreamSubscribers.values.contains(where: { $0.format == .dopS32LE })
                        }
                        withStateLock {
                            _cachedTelemetry.isRunning = true
                            _cachedTelemetry.activeMode = route.effectiveMode
                            _cachedTelemetry.inputSampleRateHz = route.inputSampleRateHz
                            _cachedTelemetry.outputSampleRateHz = route.targetModulatorRateHz
                            _cachedTelemetry.dopCarrierRateHz = isNetDoPCarrier ? route.dopCarrierRateHz : route.targetModulatorRateHz
                            _cachedTelemetry.activeClockGrid = route.baseGrid
                            _cachedTelemetry.isHogModeActive = false
                            _cachedTelemetry.isIntegerModeActive = true
                            _cachedTelemetry.underrunCount = 0
                            _cachedTelemetry.ringBufferFillPercent = 100.0
                            _cachedTelemetry.processingLoadPercent = 0.0
                        }
                        lastFastLoadPct = 0.0
                    }
                    usleep(localSilentStandby ? (hasLiveNetClient ? 4000 : 8000) : 1500)
                    continue
                }

                if localSilentStandby {
                    // Энергосберегающий режим при паузе/стопе: ~0% CPU и 0% GPU при сохранении тактового захвата ЦАП (0 щелчков реле!)
                    let standbyMinWords = max(16_384, (route.dopCarrierRateHz / 22) * 2)
                    if outputRingBuffer.availableToRead < standbyMinWords {
                        let silenceFrames = min(32_768, max(4096, route.dopCarrierRateHz / 45))
                        if route.effectiveMode == .sdmDoP {
                            DoPPackerState.fillSilenceStereo32(
                                state: &dopPackerState,
                                interleavedOutput: packedWordsOut,
                                frameCount: silenceFrames
                            )
                        } else {
                            memset(packedWordsOut, 0, silenceFrames * 2 * MemoryLayout<Int32>.stride)
                        }
                        _ = outputRingBuffer.write(from: packedWordsOut, wordCount: silenceFrames * 2)
                    }
                    let hogActive = halManager.isHogModeLocked
                    let intActive = (halManager.negotiatedPhysicalFormat?.isIntegerMode ?? false)
                    let underruns = outputRingBuffer.underrunCount
                    let fillPct = outputRingBuffer.fillPercentage
                    withStateLock {
                        _cachedTelemetry.isRunning = true
                        _cachedTelemetry.activeMode = route.effectiveMode
                        _cachedTelemetry.inputSampleRateHz = route.inputSampleRateHz
                        _cachedTelemetry.outputSampleRateHz = route.targetModulatorRateHz
                        _cachedTelemetry.dopCarrierRateHz = route.dopCarrierRateHz
                        _cachedTelemetry.activeClockGrid = route.baseGrid
                        _cachedTelemetry.isHogModeActive = hogActive
                        _cachedTelemetry.isIntegerModeActive = intActive
                        _cachedTelemetry.underrunCount = underruns
                        _cachedTelemetry.ringBufferFillPercent = fillPct
                        _cachedTelemetry.processingLoadPercent = 0.0
                    }
                    usleep(8000)
                    continue
                }

                let minIdleFrames = max(1_536, (route.dopCarrierRateHz * 9) / 500) // ~18 ms emergency floor (below 57..65 ms trough of 150 ms cushion across 4096-frame tap callbacks)
                if outputRingBuffer.availableToRead < minIdleFrames * 2 {
                    let silenceFrames = min(32_768, max(1_536, route.dopCarrierRateHz / 50))
                    if route.effectiveMode == .sdmDoP {
                        DoPPackerState.fillSilenceStereo32(
                            state: &dopPackerState,
                            interleavedOutput: packedWordsOut,
                            frameCount: silenceFrames
                        )
                    } else {
                        memset(packedWordsOut, 0, silenceFrames * 2 * MemoryLayout<Int32>.stride)
                    }
                    _ = outputRingBuffer.write(from: packedWordsOut, wordCount: silenceFrames * 2)
                    fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 6.0)
                }
                usleep(1000)
                continue
            }

            if isNet {
                lastNetworkAudioClockNs = DispatchTime.now().uptimeNanoseconds
            }

            if pendingZeroDCDSDBridge {
                pendingZeroDCDSDBridge = false
                if route.effectiveMode == .sdmDoP {
                    if isNet {
                        if networkSubscriberCount > 0 && !DLNADiscoveryManager.shared.isRendererPausedOrStopped {
                            dispatchNetworkDSDZeroDCTransitionBridge(
                                modulatorRateHz: route.targetModulatorRateHz,
                                dsdScratchL: dsdBytesL,
                                dsdScratchR: dsdBytesR,
                                maxDSDBytesPerChannel: maxDSDBytesPerChannel,
                                outScratch: networkByteScratch,
                                durationMs: 12.0
                            )
                        }
                    } else {
                        let bridgeDoPFrames = min(maxPackedWords / 2, max(168, (route.dopCarrierRateHz * 12) / 1_000))
                        if outputRingBuffer.availableToWrite >= bridgeDoPFrames * 2 {
                            DoPPackerState.fillSilenceStereo32(
                                state: &dopPackerState,
                                interleavedOutput: packedWordsOut,
                                frameCount: bridgeDoPFrames
                            )
                            _ = outputRingBuffer.write(from: packedWordsOut, wordCount: bridgeDoPFrames * 2)
                        }
                    }
                }
                fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 12.0)
            }

            let osRatio = Double(route.targetModulatorRateHz) / Double(max(1, route.inputSampleRateHz))
            let estOversampled = max(16, Int(ceil(Double(tileFrames) * osRatio)) + 32)
            let tileOutFrames = (route.effectiveMode == .sdmDoP)
                ? max(16, (estOversampled + 16) / 16)
                : estOversampled
            let tileNeededWords = min(maxPackedWords, tileOutFrames * 2 + 128)
            if !isNet && outputRingBuffer.availableToWrite < tileNeededWords {
                usleep(1000)
                continue
            }

            let targetBatchFrames = max(tileFrames, (route.inputSampleRateHz * cfg.chunkDurationMs) / 1000)
            let maxTilesInBatch = max(1, min(availableIn, targetBatchFrames) / tileFrames)

            let batchStartNs = DispatchTime.now().uptimeNanoseconds
            var totalProcessedInFrames = 0

            for _ in 0..<maxTilesInBatch {
                if pipelineShouldStop || (!isNet && outputRingBuffer.availableToWrite < tileNeededWords) {
                    break
                }
                let readFrames: Int
                var partialHoldCleanFrames = 0
                if isTestNoise {
                    _ = captureRingBuffer.readPlanar(intoLeft: floatInL, intoRight: floatInR, maxFrames: tileFrames)
                    RoomAcousticService.shared.fillPinkNoiseStereoFloat32(left: floatInL, right: floatInR, frameCount: tileFrames)
                    readFrames = tileFrames
                } else if synthesizingMicroRelatchHoldTile {
                    let partialRead = captureRingBuffer.readPlanar(intoLeft: floatInL, intoRight: floatInR, maxFrames: tileFrames)
                    partialHoldCleanFrames = partialRead
                    if partialRead < tileFrames {
                        memset(floatInL.advanced(by: partialRead), 0, (tileFrames - partialRead) * MemoryLayout<Float>.stride)
                        memset(floatInR.advanced(by: partialRead), 0, (tileFrames - partialRead) * MemoryLayout<Float>.stride)
                    }
                    readFrames = tileFrames
                } else {
                    readFrames = captureRingBuffer.readPlanar(intoLeft: floatInL, intoRight: floatInR, maxFrames: tileFrames)
                }
                guard readFrames > 0 else { break }
                amr_sdmp_push_planar_f32(1, UInt32(route.inputSampleRateHz), floatInL, floatInR, Int32(readFrames))
                let tileStartNs = DispatchTime.now().uptimeNanoseconds
                var didStepTrellisOnTile = false
                totalProcessedInFrames &+= readFrames

                if !isTestNoise && !isLocal && !synthesizingMicroRelatchHoldTile {
                    var peakL: Float = 0.0
                    var peakR: Float = 0.0
                    vDSP_maxmgv(floatInL, 1, &peakL, vDSP_Length(readFrames))
                    vDSP_maxmgv(floatInR, 1, &peakR, vDSP_Length(readFrames))
                    if max(peakL, peakR) > 1.0e-8 {
                        silentInputFramesRun = 0
                        if localSilentStandby {
                            localSilentStandby = false
                            setSilentStandby(false)
                            if !usesBlockingMetalGPU(cfg) && (!isNet || hasOnlyLockFreeNetworkSubscribers) && !isTimeConstraintPromoted {
                                let dynTC = Self.computeMachTimeConstraintParams(chunkDurationMs: cfg.chunkDurationMs)
                                isTimeConstraintPromoted = MachRealtimeThreadPolicy.promoteCurrentThread(
                                    periodMs: dynTC.periodMs,
                                    computationMs: dynTC.computationMs,
                                    constraintMs: dynTC.constraintMs
                                )
                            }
                            if isNet && route.effectiveMode == .sdmDoP && networkSubscriberCount > 0 && !DLNADiscoveryManager.shared.isRendererPausedOrStopped {
                                dispatchNetworkDSDZeroDCTransitionBridge(
                                    modulatorRateHz: route.targetModulatorRateHz,
                                    dsdScratchL: dsdBytesL,
                                    dsdScratchR: dsdBytesR,
                                    maxDSDBytesPerChannel: maxDSDBytesPerChannel,
                                    outScratch: networkByteScratch,
                                    durationMs: 12.0
                                )
                            }
                            fadeEnvelope.triggerFadeIn(sampleRate: Double(route.inputSampleRateHz), durationMs: 12.0)
                        }
                    } else {
                        silentInputFramesRun &+= readFrames
                        let ringOutRequiredFrames = max(16_384, route.inputSampleRateHz / 3)
                        if silentInputFramesRun >= ringOutRequiredFrames {
                            if !localSilentStandby {
                                pendingMicroRelatchWaveBridge = false
                                lastOversamplerInputL = 0.0
                                lastOversamplerInputR = 0.0
                                MasteringRestorationService.shared.dspEngineProcessor.resetState()
                                RoomAcousticService.shared.dspEngineProcessor.resetState()
                                LateNightDRCService.shared.dspEngineProcessor.resetState()
                                headroomISP.reset()
                                amxOversampler.reset()
                                metalOversampler.reset()
                                nosZOHCompensator.reset()
                                nosTruePeakLimiter.reset()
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
                                lastLoggedEffectiveTrellis = sdmExecutor.effectiveTrellisOrder
                                resetSDMCarryOver()
                                if isTimeConstraintPromoted {
                                    isTimeConstraintPromoted = false
                                    _ = MachRealtimeThreadPolicy.demoteToInteractiveStandardPolicy()
                                }
                                localSilentStandby = true
                                setSilentStandby(true)
                            }
                            if isNet {
                                lastFastLoadPct = 0.0
                                if networkSubscriberCount > 0 && !DLNADiscoveryManager.shared.isRendererPausedOrStopped {
                                    dispatchNetworkSilenceTile(
                                        route: route,
                                        inputFrames: readFrames,
                                        dsdScratchL: dsdBytesL,
                                        dsdScratchR: dsdBytesR,
                                        maxDSDBytesPerChannel: maxDSDBytesPerChannel,
                                        outScratch: networkByteScratch
                                    )
                                }
                                continue
                            }
                            lastFastLoadPct = 0.0
                            let silentOversampled = max(16, Int((Double(readFrames) * osRatio).rounded()))
                            let silentOutFrames = (route.effectiveMode == .sdmDoP)
                                ? max(16, silentOversampled / 16)
                                : silentOversampled
                            let clampedSilentFrames = min(maxPackedWords / 2, silentOutFrames)
                            if route.effectiveMode == .sdmDoP {
                                DoPPackerState.fillSilenceStereo32(
                                    state: &dopPackerState,
                                    interleavedOutput: packedWordsOut,
                                    frameCount: clampedSilentFrames
                                )
                            } else {
                                memset(packedWordsOut, 0, clampedSilentFrames * 2 * MemoryLayout<Int32>.stride)
                            }
                            _ = outputRingBuffer.write(from: packedWordsOut, wordCount: clampedSilentFrames * 2)
                            continue
                        }
                    }
                } else {
                    silentInputFramesRun = 0
                }

                // Узел 0: Защита от `NaN` / `±Inf` / неинициализированных float-выбросов (`> 8.0`) перед `UPOLS` (`65k`/`262k`-tap FFT FDL) и IIR-биквадами
                Self.sanitizeCapturedFloat32TileInPlace(
                    left: floatInL,
                    right: floatInR,
                    frameCount: readFrames
                )

                // Узел 0b: Векторная конвертация Float32 -> Double (FP64) + мастеринговая реставрация без TOCTOU по deClipMode
                vDSP_vspdp(floatInL, 1, node1Buf.left, 1, vDSP_Length(readFrames))
                vDSP_vspdp(floatInR, 1, node1Buf.right, 1, vDSP_Length(readFrames))

                let deClipModeApplied: MasteringDeClipMode
                if !isTestNoise {
                    deClipModeApplied = MasteringRestorationService.shared.processDSPPlanarDoubleIfEnabled(
                        left: node1Buf.left,
                        right: node1Buf.right,
                        frameCount: readFrames,
                        sampleRate: Double(route.inputSampleRateHz)
                    )
                } else {
                    deClipModeApplied = .off
                }

                // Узел 1: Запас по перегрузке (Headroom) из фактически применённого под блокировкой deClipModeApplied + 4x True Peak ISP
                let modeSafeCapGain = Self.computeModeSafeHeadroomCapGain(
                    effectiveMode: route.effectiveMode,
                    inputRateHz: route.inputSampleRateHz,
                    targetRateHz: route.targetModulatorRateHz,
                    deClipMode: deClipModeApplied,
                    zohEnabled: appliedZohEnabled
                )
                headroomISP.processPlanarDoubleInPlace(
                    left: node1Buf.left,
                    right: node1Buf.right,
                    frameCount: readFrames,
                    maxLinearGainCap: modeSafeCapGain,
                    applyPreISPStage: route.effectiveMode != .hqNOSPCM
                )

                // Узел 1b: 64-битная параметрическая коррекция АЧХ комнаты (Room EQ Minimum-Phase Biquads)
                RoomAcousticService.shared.processPlanarDoubleIfEnabled(
                    left: node1Buf.left,
                    right: node1Buf.right,
                    frameCount: readFrames,
                    sampleRate: route.inputSampleRateHz
                )

                // Узел 1c: 64-битный ночной контроль динамики (Late-Night DRC)
                if !isTestNoise {
                    LateNightDRCService.shared.processPlanarDoubleIfEnabled(
                        left: node1Buf.left,
                        right: node1Buf.right,
                        frameCount: readFrames,
                        sampleRate: Double(route.inputSampleRateHz)
                    )
                }

                // Применяем 15-мс косинусный кроссфейд при старте/смене частоты
                for i in 0..<readFrames {
                    let g = fadeEnvelope.nextGain()
                    if g < 0.999999 {
                        node1Buf.left[i] *= g
                        node1Buf.right[i] *= g
                    }
                }

                // Узел 2: Многоступенчатый оверсэмплинг (Accelerate AMX FP64 или Metal Overlap-Save df64 с гистерезисной защитой от GPU-просадок)
                let captureFillPct = (Double(captureRingBuffer.availableFramesToRead) / Double(max(1, captureRingBuffer.frameCapacity))) * 100.0
                let captureBacklogPenalty: Double = isNet ? max(0.0, captureFillPct - 25.0) : 0.0
                let effectiveCushionPct: Double = isNet
                    ? max(10.0, min(100.0, 100.0 - lastFastLoadPct * 0.80 - captureBacklogPenalty))
                    : outputRingBuffer.fillPercentage
                let oversampler: OversamplerBackend
                if cfg.oversamplerBackend == .metalOverlapSave {
                    metalOversampler.updateRingBufferFillPressure(fillPercentage: effectiveCushionPct)
                    oversampler = metalOversampler
                } else {
                    oversampler = amxOversampler
                }

                // Защита входной шины UPOLS/FIR от нестабильности/NaN предшествующих IIR-каскадов
                _ = Self.sanitizePlanarDoubleTileInPlace(
                    left: node1Buf.left,
                    right: node1Buf.right,
                    frameCount: readFrames,
                    maxAbs: 8.0
                )

                // При бесшовной перепривязке Process Tap посреди трека (`requestHitlessTapMicroRelatchSplice`)
                // сшиваем последний поданный в `UPOLS` отсчёт с новой волной C¹-гладким 128-отсчётным косинусным мостом
                // без обнуления `262k`-tap FDL истории и без щелчка/провала громкости.
                if synthesizingMicroRelatchHoldTile && readFrames > 0 {
                    // C¹-гладкое косинусное затухание хвоста до 0.0 в живую FIR-историю UPOLS без единого ступенчатого скачка
                    // и с сохранением полной 150-мс подушки outputRingBuffer на время пересоздания Process Tap (~45-60 мс).
                    if partialHoldCleanFrames > 0 {
                        let decaySamples = partialHoldCleanFrames
                        let invN = Double.pi / Double(decaySamples + 1)
                        for i in 0..<decaySamples {
                            let decay = 0.5 * (1.0 + cos(Double(i + 1) * invN))
                            node1Buf.left[i] *= decay
                            node1Buf.right[i] *= decay
                        }
                        if decaySamples < readFrames {
                            memset(node1Buf.left.advanced(by: decaySamples), 0, (readFrames - decaySamples) * MemoryLayout<Double>.stride)
                            memset(node1Buf.right.advanced(by: decaySamples), 0, (readFrames - decaySamples) * MemoryLayout<Double>.stride)
                        }
                    } else {
                        memset(node1Buf.left, 0, readFrames * MemoryLayout<Double>.stride)
                        memset(node1Buf.right, 0, readFrames * MemoryLayout<Double>.stride)
                        if abs(lastOversamplerInputL) > 1.0e-9 || abs(lastOversamplerInputR) > 1.0e-9 {
                            let decaySamples = min(readFrames, 128)
                            let invN = Double.pi / Double(decaySamples + 1)
                            for i in 0..<decaySamples {
                                let decay = 0.5 * (1.0 + cos(Double(i + 1) * invN))
                                node1Buf.left[i] = lastOversamplerInputL * decay
                                node1Buf.right[i] = lastOversamplerInputR * decay
                            }
                        }
                    }
                    fadeEnvelope.currentGain = 0.0
                    fadeEnvelope.targetGain = 0.0
                    fadeEnvelope.totalSamples = 0
                    fadeEnvelope.elapsedSamples = 0
                } else if pendingMicroRelatchWaveBridge && readFrames > 0 {
                    pendingMicroRelatchWaveBridge = false
                    let bridgeSamples = min(readFrames, 128)
                    let invN = Double.pi / Double(bridgeSamples + 1)
                    for i in 0..<bridgeSamples {
                        let w = 0.5 * (1.0 - cos(Double(i + 1) * invN))
                        let oneMinusW = 1.0 - w
                        node1Buf.left[i] = oneMinusW * lastOversamplerInputL + w * node1Buf.left[i]
                        node1Buf.right[i] = oneMinusW * lastOversamplerInputR + w * node1Buf.right[i]
                    }
                }
                if readFrames > 0 {
                    lastOversamplerInputL = node1Buf.left[readFrames - 1]
                    lastOversamplerInputR = node1Buf.right[readFrames - 1]
                }

                let oversampledFrames = oversampler.oversampleStereoBlock(
                    inputL: node1Buf.left,
                    inputR: node1Buf.right,
                    inputFrames: readFrames,
                    inputRateHz: route.inputSampleRateHz,
                    targetRateHz: route.targetModulatorRateHz,
                    outputBuffer: oversampledBuf
                )
                guard oversampledFrames > 0 else { continue }
                if Self.sanitizePlanarDoubleTileInPlace(
                    left: oversampledBuf.left,
                    right: oversampledBuf.right,
                    frameCount: oversampledFrames,
                    maxAbs: 8.0
                ) {
                    // Самовосстановление: при обнаружении любого повреждения в FDL/FIR немедленно сбрасываем состояния оверсэмплера и NOS
                    oversampler.reset()
                    nosZOHCompensator.reset()
                    nosTruePeakLimiter.reset()
                    nosQuantizerL.reset()
                    nosQuantizerR.reset()
                    memset(oversampledBuf.left, 0, oversampledFrames * MemoryLayout<Double>.stride)
                    memset(oversampledBuf.right, 0, oversampledFrames * MemoryLayout<Double>.stride)
                }

                if route.effectiveMode == .sdmDoP {
                    // Узел 3: Беспотерьная склейка с остатком предыдущего блока (`carryCount: 0..15`) для кратности 16 битам DoP / байтам DSD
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
                        // Точный lookahead следующего реального отсчёта при наличии хвоста `remSamples > 0`
                        let lookL = (totalAvailable > alignedSamples) ? srcLeft[alignedSamples] : srcLeft[alignedSamples - 1]
                        let lookR = (totalAvailable > alignedSamples) ? srcRight[alignedSamples] : srcRight[alignedSamples - 1]

                        let prevTrellisOrder = sdmExecutor.effectiveTrellisOrder
                        sdmExecutor.updateRingBufferFillPressure(
                            fillPercentage: effectiveCushionPct,
                            recentLoadPercent: lastFastLoadPct
                        )
                        didStepTrellisOnTile = (sdmExecutor.effectiveTrellisOrder != prevTrellisOrder)
                        sdmExecutor.processStereoBlock(
                            leftSamples: srcLeft,
                            rightSamples: srcRight,
                            sampleCount: alignedSamples,
                            lookaheadL: lookL,
                            lookaheadR: lookR,
                            leftDSDOut: dsdBytesL,
                            rightDSDOut: dsdBytesR,
                            allowCallerTimeConstraint: !usesBlockingMetalGPU(cfg),
                            callerAlreadyPromoted: isTimeConstraintPromoted
                        )

                        if isNet {
                            // Узел 4 (UPnP Native DSD): Прямая отправка чистого 1-битного потока DSD64..DSD512 (.dff / .dsf) без обёртки DoP!
                            dispatchNetworkDSDPlanarBytes(
                                leftMSB: dsdBytesL,
                                rightMSB: dsdBytesR,
                                byteCountPerChannel: alignedSamples >> 3,
                                scratch: networkByteScratch
                            )
                        } else {
                            // Узел 4 (Локальный USB ЦАП): Бит-точная упаковка DoP (маркеры 0x05 / 0xFA + 16 бит DSD MSB-first в S32_LE)
                            let dopFrames = alignedSamples >> 4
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
                    // Режим HQ NOS PCM (176.4 .. 768 кГц): ZOH sinc⁻¹ предыскажение ступеньки + Gerzon–Craven LNS15 / NS9 (20-bit R2R / 24-bit Reference)
                    nosZOHCompensator.processStereoInPlace(
                        left: oversampledBuf.left,
                        right: oversampledBuf.right,
                        frameCount: oversampledFrames,
                        phaseMode: cfg.phaseMode,
                        enabled: appliedZohEnabled
                    )
                    nosTruePeakLimiter.updateSampleRate(route.targetModulatorRateHz)
                    nosTruePeakLimiter.processStereoInPlace(
                        left: oversampledBuf.left,
                        right: oversampledBuf.right,
                        frameCount: oversampledFrames,
                        enabled: appliedIspEnabled
                    )
                    amr_sdmp_push_planar_f64(2, UInt32(route.targetModulatorRateHz), oversampledBuf.left, oversampledBuf.right, Int32(oversampledFrames))
                    let hwBits = isNet ? 24 : halManager.rtPhysicalWireBitDepth
                    let ladderBits = NOSPCMDitherQuantizer.resolveEffectiveLadderBits(
                        mode: nosQuantizerL.mode,
                        negotiatedHardwareBits: hwBits
                    )
                    nosQuantizerL.targetBits = ladderBits
                    nosQuantizerR.targetBits = ladderBits
                    nosQuantizerL.sampleRateHz = route.targetModulatorRateHz
                    nosQuantizerR.sampleRateHz = route.targetModulatorRateHz
                    NOSPCMDitherQuantizer.quantizeStereoBlock(
                        left: oversampledBuf.left,
                        right: oversampledBuf.right,
                        frameCount: oversampledFrames,
                        quantizerL: &nosQuantizerL,
                        quantizerR: &nosQuantizerR,
                        interleavedOut: packedWordsOut
                    )
                    if isNet {
                        dispatchNetworkNOSPCM24Words(
                            words: packedWordsOut,
                            frameCount: oversampledFrames,
                            scratch: networkByteScratch
                        )
                    } else {
                        _ = outputRingBuffer.write(from: packedWordsOut, wordCount: oversampledFrames * 2)
                    }
                }

                let tileElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- tileStartNs) * 1.0e-6
                let tileBudgetMs = (Double(readFrames) / Double(max(1, route.inputSampleRateHz))) * 1000.0
                let tileLoadPct = (tileElapsedMs / max(0.05, tileBudgetMs)) * 100.0
                if localSilentStandby {
                    lastFastLoadPct = 0.0
                } else if didStepTrellisOnTile {
                    lastFastLoadPct = tileLoadPct
                } else {
                    lastFastLoadPct = 0.5 * lastFastLoadPct + 0.5 * tileLoadPct
                }
            }

            guard totalProcessedInFrames > 0 else { continue }

            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- batchStartNs) * 1.0e-6
            let batchBudgetMs = (Double(totalProcessedInFrames) / Double(max(1, route.inputSampleRateHz))) * 1000.0
            let rawLoadPercent = (elapsedMs / max(0.05, batchBudgetMs)) * 100.0
            if localSilentStandby {
                lastFastLoadPct = 0.0
            }
            let cpuPercent = min(100.0, rawLoadPercent)
            let hogActive = !isNet && halManager.rtIsHogModeLocked
            let intActive = isNet || halManager.rtIsIntegerMode
            let peakState = sdmExecutor.maxObservedIntegratorPeak
            let clips = headroomISP.ispClipCount &+ nosTruePeakLimiter.ispClipCount
            let underruns: UInt64 = isNet ? 0 : outputRingBuffer.underrunCount
            let fillPct: Double = isNet ? 100.0 : outputRingBuffer.fillPercentage
            let effTrellis = sdmExecutor.effectiveTrellisOrder
            let activeBranches = sdmExecutor.activeBranchCount
            let cfgBranches = sdmExecutor.configuredBranchCount
            let govActive = sdmExecutor.isAdaptiveTrellisGovernorActive
            let activeNosBits = nosQuantizerL.targetBits

            let isNetDoPCarrier = isNet && networkStreamLock.withLock {
                networkStreamSubscribers.values.contains(where: { $0.format == .dopS32LE })
            }
            withStateLock {
                _cachedTelemetry.isRunning = true
                _cachedTelemetry.activeMode = route.effectiveMode
                _cachedTelemetry.inputSampleRateHz = route.inputSampleRateHz
                _cachedTelemetry.outputSampleRateHz = route.targetModulatorRateHz
                _cachedTelemetry.dopCarrierRateHz = (isNet && !isNetDoPCarrier) ? route.targetModulatorRateHz : route.dopCarrierRateHz
                _cachedTelemetry.activeClockGrid = route.baseGrid
                _cachedTelemetry.isHogModeActive = hogActive
                _cachedTelemetry.isIntegerModeActive = intActive
                _cachedTelemetry.maxIntegratorState = peakState
                _cachedTelemetry.ispClipCount = clips
                _cachedTelemetry.underrunCount = underruns
                _cachedTelemetry.ringBufferFillPercent = fillPct
                _cachedTelemetry.activeTrellisOrder = effTrellis.rawValue
                _cachedTelemetry.activeTrellisBranches = activeBranches
                _cachedTelemetry.configuredTrellisBranches = cfgBranches
                _cachedTelemetry.isTrellisGovernorActive = govActive
                _cachedTelemetry.activeNOSTargetBits = activeNosBits
                _cachedTelemetry.processingLoadPercent = localSilentStandby
                    ? 0.0
                    : (0.85 * _cachedTelemetry.processingLoadPercent + 0.15 * cpuPercent)
            }

            if route.effectiveMode == .sdmDoP && effTrellis != lastLoggedEffectiveTrellis {
                let prevOrder = lastLoggedEffectiveTrellis
                lastLoggedEffectiveTrellis = effTrellis
                if effTrellis.rawValue < prevOrder.rawValue {
                    NSLog(
                        "[AudioEngineController] 🛡️ Adaptive Trellis Governor: %d -> %d ветвей (M%d -> M%d на DSD%d, нагрузка=%.1f%%, цель=%d ветвей)",
                        prevOrder.radix4BranchCount,
                        effTrellis.radix4BranchCount,
                        prevOrder.rawValue,
                        effTrellis.rawValue,
                        route.dsdMultiplier.rawValue,
                        rawLoadPercent,
                        cfgBranches
                    )
                } else {
                    NSLog(
                        "[AudioEngineController] 🛡️ Adaptive Trellis Governor: восстановлено %d/%d ветвей (M%d -> M%d на DSD%d, нагрузка=%.1f%%)",
                        effTrellis.radix4BranchCount,
                        cfgBranches,
                        prevOrder.rawValue,
                        effTrellis.rawValue,
                        route.dsdMultiplier.rawValue,
                        rawLoadPercent
                    )
                }
            }
        }
    }
}
