import Accelerate
import CAtomicPrimitives
import Darwin
import Foundation
import simd

/// Многоступенчатый оверсэмплер двойной точности (`IEEE-754 FP64`) на сопроцессоре Apple Silicon AMX (`Accelerate / vDSP`).
///
/// Архитектура каскадов (Узел 2 ТЗ):
/// - **Stage 1 (Polyphase FIR `vDSP_dotprD`)**: Подъём базовой частоты (`44.1..192 кГц`) до сетки `DXD (352.8 / 384 кГц)`
///   аподизирующим фильтром Кайзера ($\beta = 16.0$, подавление зеркальных копий `> 160 dB`). При входе `DXD` (`OSR < 32`)
///   автоматически активируется прямой обход Stage 1 (`DXD Bypass`). При несовпадении базовых сеток (`strictSACD44k1`)
///   выполняется табличный полифазный `FP64` ASRC без вызовов тригонометрии в реальном времени.
/// - **Stage 2A & 2B (Half-Band FIR 63 и 31 тап)**: Два каскада `x2` (`DXD -> 705.6/768 кГц -> 1.4112/1.536 МГц`),
///   у которых каждый чётный коэффициент равен нулю.
/// - **Stage 3 (5-Point Lagrange/Hermite Spline `x2..x16`)**: Безынерционная полиномиальная интерполяция
///   до финальной частоты `DSD64 / DSD128 / DSD256 / DSD512`.
public final class AccelerateAMXOversampler: OversamplerBackend, @unchecked Sendable {
    public let backendKind: OversamplerBackendKind = .accelerateAMX
    public var phaseMode: OversamplerPhaseMode {
        didSet {
            if phaseMode != oldValue {
                rebuildPolyphaseFilterBanks()
            }
        }
    }

    public let tapsPerPhase: Int
    internal let usesUPOLS: Bool

    // Сверхдлинные секционированные БПФ-движки Stage 1 (`UPOLS FP64` для `tapsPerPhase >= 1024`: 65 536 .. 262 144 тапа!)
    internal let upolsR2: PolyphaseFFTOverlapSaveEngine?
    internal let upolsR4: PolyphaseFFTOverlapSaveEngine?
    internal let upolsR8: PolyphaseFFTOverlapSaveEngine?

    // Плоские 64-байтно выровненные полифазные банки Stage 1 (для `tapsPerPhase < 1024`): 0 ARC / 0 COW в RT-цикле
    internal let directTapsAllocCount: Int
    internal let bankR2Ptr: UnsafeMutablePointer<Double>
    internal let bankR4Ptr: UnsafeMutablePointer<Double>
    internal let bankR8Ptr: UnsafeMutablePointer<Double>

    // Линии задержки Stage 1 (размер 2 * directTapsAllocCount для непрерывного скользящего окна без memmove на каждый отсчёт)
    internal let histStage1L: UnsafeMutablePointer<Double>
    internal let histStage1R: UnsafeMutablePointer<Double>
    internal var histStage1Pos: Int = 0

    // Stage 2A (DXD 352.8/384 кГц -> 705.6/768 кГц):
    // - Linear-Phase: симметричный Half-Band FIR 127 тапов (32 ненулевые пары, Kaiser β = 18.0, > 182 дБ подавления зеркал);
    // - Minimum-Phase: минимально-фазовый кепстральный полифазный 2x FIR 128 тапов (64 тапа/фаза, β = 18.0, 0.0% предзвона!).
    // Stage 2B (705.6/768 кГц -> 1.4112/1.536 МГц): симметричный Half-Band FIR 31 тап (8 ненулевых пар).
    internal static let stage2AMinTapsPerPhase: Int = 64
    internal let hb127WeightsPtr: UnsafeMutablePointer<Double>
    internal let stage2AMinPhaseBankPtr: UnsafeMutablePointer<Double>
    internal let hb31WeightsPtr: UnsafeMutablePointer<Double>

    internal let histHB127L: UnsafeMutablePointer<Double>
    internal let histHB127R: UnsafeMutablePointer<Double>
    internal var histHB127Pos: Int = 0

    internal let histStage2AMinL: UnsafeMutablePointer<Double>
    internal let histStage2AMinR: UnsafeMutablePointer<Double>
    internal var histStage2AMinPos: Int = 0

    internal let histHB31L: UnsafeMutablePointer<Double>
    internal let histHB31R: UnsafeMutablePointer<Double>
    internal var histHB31Pos: Int = 0

    // История 4 отсчётов для 5-точечного сплайна Лагранжа–Эрмита (Stage 3)
    internal var splineHistL: (Double, Double, Double, Double) = (0.0, 0.0, 0.0, 0.0)
    internal var splineHistR: (Double, Double, Double, Double) = (0.0, 0.0, 0.0, 0.0)

    // Состояние дробной фазы для табличного полифазного ASRC (режим strictSACD44k1 при входе 48/96/192 кГц) и антиалиасинговой децимации
    internal var asrcPhase: Double = 0.0
    internal let asrcHistL: UnsafeMutablePointer<Double>
    internal let asrcHistR: UnsafeMutablePointer<Double>
    internal var asrcHistPos: Int = 0

    // Предвыделенная 64B-выровненная таблица антиалиасинговой 128-таповой децимации `(64 + 1) x 128` для случая `targetRateHz < inputRateHz`
    internal static let decimPhaseCount = 64
    internal static let decimTaps = 128
    internal let decimPolyphaseTable: UnsafeMutablePointer<Double>
    internal let decimHistL: UnsafeMutablePointer<Double>
    internal let decimHistR: UnsafeMutablePointer<Double>
    internal var decimHistPos: Int = 0
    internal var decimPhase: Double = 0.0
    internal var decimCachedInRateHz: Int = 0
    internal var decimCachedOutRateHz: Int = 0
    internal var lastProcessedInputRateHz: Int = 0
    internal var lastProcessedTargetRateHz: Int = 0

    // Предвычисленные 64B-выровненные таблицы полифазного FP64 ASRC (48/96/192 кГц -> 352.8 кГц SACD DXD):
    // (1024 + 1) фаз x 256 тапов Кайзера (beta = 16.0, cutoff = 0.950): 0.0000 дБ в 0 – 21.8 кГц, > 154 дБ подавления выше 23.8 кГц,
    // в двух фазовых вариантах — Linear-Phase и истинный кепстральный Minimum-Phase (0.0% предзвона)!
    internal static let asrcPhaseCount = 1024
    internal static let asrcTaps = 256
    internal static let asrcLinearPolyphaseTable: UnsafePointer<Double> = {
        let rows = asrcPhaseCount + 1
        let count = rows * asrcTaps
        let ptr = allocateAlignedDoubles(count: count)
        let center = (asrcTaps / 2) - 1
        let halfWidth = Double(asrcTaps / 2)
        let beta = 16.0
        let cutoff = 0.950
        let invI0 = 1.0 / besselI0(beta)

        for p in 0..<rows {
            let frac = Double(p) / Double(asrcPhaseCount)
            var wSum = 0.0
            let rowPtr = ptr.advanced(by: p * asrcTaps)
            for k in 0..<asrcTaps {
                let d = Double(k - center) - frac
                let w: Double
                if abs(d) < 1.0e-12 {
                    w = 1.0
                } else {
                    let arg = Double.pi * cutoff * d
                    let sinc = Foundation.sin(arg) / arg
                    let norm = min(1.0, abs(d) / halfWidth)
                    let win = besselI0(beta * Foundation.sqrt(max(0.0, 1.0 - norm * norm))) * invI0
                    w = sinc * win
                }
                rowPtr[k] = w
                wSum += w
            }
            let invW = (abs(wSum) > 1.0e-12) ? (1.0 / wSum) : 1.0
            for k in 0..<asrcTaps {
                rowPtr[k] *= invW
            }
        }
        return UnsafePointer(ptr)
    }()

    internal static let asrcMinPhasePolyphaseTable: UnsafePointer<Double> = {
        let rows = asrcPhaseCount + 1
        let count = rows * asrcTaps
        let ptr = allocateAlignedDoubles(count: count)

        let protoFactor = 64
        let totalProtoTaps = protoFactor * asrcTaps
        let protoCenter = Double(totalProtoTaps - 1) * 0.5
        let beta = 16.0
        let protoCutoff = 0.950 / Double(protoFactor)
        let dFactor = Double(protoFactor)
        let piCutoff = Double.pi * protoCutoff
        let invI0 = 1.0 / besselI0(beta)

        var protoLin = [Double](repeating: 0.0, count: totalProtoTaps)
        let halfCount = (totalProtoTaps + 1) / 2
        for n in 0..<halfCount {
            let x = Double(n) - protoCenter
            let sinc: Double
            if abs(x) < 1.0e-12 {
                sinc = protoCutoff * dFactor
            } else {
                sinc = Foundation.sin(piCutoff * x) / (Double.pi * x) * dFactor
            }
            let r = x / protoCenter
            let win = besselI0(beta * Foundation.sqrt(max(0.0, 1.0 - r * r))) * invI0
            let val = sinc * win
            protoLin[n] = val
            protoLin[totalProtoTaps - 1 - n] = val
        }

        let protoMin = convertToMinimumPhasePrototype(protoLin)
        @inline(__always)
        func sampleProto(_ idx: Int) -> Double {
            (idx >= 0 && idx < totalProtoTaps) ? protoMin[idx] : 0.0
        }

        for p in 0..<rows {
            let frac = Double(p) / Double(asrcPhaseCount)
            var wSum = 0.0
            let rowPtr = ptr.advanced(by: p * asrcTaps)
            for k in 0..<asrcTaps {
                let tau = Double(asrcTaps - 1 - k) + frac
                let u = tau * dFactor
                let i0 = Int(Foundation.floor(u))
                let t = u - Double(i0)
                let w = evalLagrange5(
                    ym2: sampleProto(i0 - 2),
                    ym1: sampleProto(i0 - 1),
                    y0: sampleProto(i0),
                    yp1: sampleProto(i0 + 1),
                    yp2: sampleProto(i0 + 2),
                    t: t
                )
                rowPtr[k] = w
                wSum += w
            }
            let invW = (abs(wSum) > 1.0e-12) ? (1.0 / wSum) : 1.0
            for k in 0..<asrcTaps {
                rowPtr[k] *= invW
            }
        }
        return UnsafePointer(ptr)
    }()

    // Промежуточные планарные буферы для каскадов DXD и 4x DXD (1.4112 / 1.536 МГц)
    internal let dxdScratch: AlignedPlanarDoubleBuffer
    internal let hb2xScratch: AlignedPlanarDoubleBuffer
    internal let hb4xScratch: AlignedPlanarDoubleBuffer

    internal static func allocateAlignedDoubles(count: Int) -> UnsafeMutablePointer<Double> {
        let alignedCount = max(8, (count + 7) & ~7)
        let byteCount = alignedCount * MemoryLayout<Double>.stride
        var raw: UnsafeMutableRawPointer?
        let rc = posix_memalign(&raw, 64, byteCount)
        guard rc == 0, let validRaw = raw else {
            fatalError("posix_memalign(64, \(byteCount)) failed with code \(rc)")
        }
        let ptr = validRaw.bindMemory(to: Double.self, capacity: alignedCount)
        ptr.initialize(repeating: 0.0, count: alignedCount)
        _ = mlock(validRaw, byteCount)
        return ptr
    }

    internal static func freeAlignedDoubles(_ ptr: UnsafeMutablePointer<Double>, count: Int) {
        let alignedCount = max(8, (count + 7) & ~7)
        let byteCount = alignedCount * MemoryLayout<Double>.stride
        _ = munlock(ptr, byteCount)
        free(ptr)
    }

    public init(
        phaseMode: OversamplerPhaseMode = .minimumPhase,
        tapsPerPhase: Int = 256,
        maxInputFrames: Int = 4096
    ) {
        let clampedTaps: Int
        if tapsPerPhase >= 1024 {
            let capped = min(tapsPerPhase, 32_768)
            clampedTaps = (capped + 511) & ~511
        } else {
            clampedTaps = max(64, tapsPerPhase)
        }
        let enableUPOLS = (clampedTaps >= 1024)
        let directAlloc = enableUPOLS ? 8 : clampedTaps

        self.phaseMode = phaseMode
        self.tapsPerPhase = clampedTaps
        self.usesUPOLS = enableUPOLS
        self.directTapsAllocCount = directAlloc

        if enableUPOLS {
            self.upolsR2 = PolyphaseFFTOverlapSaveEngine(factor: 2, tapsPerPhase: clampedTaps)
            self.upolsR4 = PolyphaseFFTOverlapSaveEngine(factor: 4, tapsPerPhase: clampedTaps)
            self.upolsR8 = PolyphaseFFTOverlapSaveEngine(factor: 8, tapsPerPhase: clampedTaps)
        } else {
            self.upolsR2 = nil
            self.upolsR4 = nil
            self.upolsR8 = nil
        }

        self.bankR2Ptr = Self.allocateAlignedDoubles(count: 2 * directAlloc)
        self.bankR4Ptr = Self.allocateAlignedDoubles(count: 4 * directAlloc)
        self.bankR8Ptr = Self.allocateAlignedDoubles(count: 8 * directAlloc)

        self.histStage1L = Self.allocateAlignedDoubles(count: directAlloc * 2)
        self.histStage1R = Self.allocateAlignedDoubles(count: directAlloc * 2)

        self.hb127WeightsPtr = Self.allocateAlignedDoubles(count: 32)
        self.stage2AMinPhaseBankPtr = Self.allocateAlignedDoubles(count: 2 * Self.stage2AMinTapsPerPhase)
        self.hb31WeightsPtr = Self.allocateAlignedDoubles(count: 8)
        let w127 = Self.synthesizeHalfBandBranchWeights(halfPairs: 32, beta: 18.0)
        let w31 = Self.synthesizeHalfBandBranchWeights(halfPairs: 8, beta: 15.0)
        for i in 0..<32 { self.hb127WeightsPtr[i] = w127[i] }
        for i in 0..<8 { self.hb31WeightsPtr[i] = w31[i] }

        let s2MinBank = Self.synthesizePolyphaseBank(
            factor: 2,
            tapsPerPhase: Self.stage2AMinTapsPerPhase,
            phaseMode: .minimumPhase,
            beta: 18.0,
            customNyquistCutoff: 0.70
        )
        for p in 0..<2 {
            for k in 0..<Self.stage2AMinTapsPerPhase {
                self.stage2AMinPhaseBankPtr[p * Self.stage2AMinTapsPerPhase + k] = s2MinBank[p][k]
            }
        }

        self.histHB127L = Self.allocateAlignedDoubles(count: 128)
        self.histHB127R = Self.allocateAlignedDoubles(count: 128)
        self.histStage2AMinL = Self.allocateAlignedDoubles(count: 2 * Self.stage2AMinTapsPerPhase)
        self.histStage2AMinR = Self.allocateAlignedDoubles(count: 2 * Self.stage2AMinTapsPerPhase)
        self.histHB31L = Self.allocateAlignedDoubles(count: 32)
        self.histHB31R = Self.allocateAlignedDoubles(count: 32)

        self.asrcHistL = Self.allocateAlignedDoubles(count: Self.asrcTaps * 2)
        self.asrcHistR = Self.allocateAlignedDoubles(count: Self.asrcTaps * 2)
        self.decimPolyphaseTable = Self.allocateAlignedDoubles(count: (Self.decimPhaseCount + 1) * Self.decimTaps)
        self.decimHistL = Self.allocateAlignedDoubles(count: Self.decimTaps * 2)
        self.decimHistR = Self.allocateAlignedDoubles(count: Self.decimTaps * 2)

        let maxDXDFrames = maxInputFrames * 16 + 64
        self.dxdScratch = AlignedPlanarDoubleBuffer(capacityFrames: maxDXDFrames)
        self.hb2xScratch = AlignedPlanarDoubleBuffer(capacityFrames: maxDXDFrames * 2)
        self.hb4xScratch = AlignedPlanarDoubleBuffer(capacityFrames: maxDXDFrames * 4)

        _ = Self.asrcLinearPolyphaseTable
        _ = Self.asrcMinPhasePolyphaseTable
        rebuildPolyphaseFilterBanks()
    }

    deinit {
        Self.freeAlignedDoubles(bankR2Ptr, count: 2 * directTapsAllocCount)
        Self.freeAlignedDoubles(bankR4Ptr, count: 4 * directTapsAllocCount)
        Self.freeAlignedDoubles(bankR8Ptr, count: 8 * directTapsAllocCount)
        Self.freeAlignedDoubles(histStage1L, count: directTapsAllocCount * 2)
        Self.freeAlignedDoubles(histStage1R, count: directTapsAllocCount * 2)
        Self.freeAlignedDoubles(hb127WeightsPtr, count: 32)
        Self.freeAlignedDoubles(stage2AMinPhaseBankPtr, count: 2 * Self.stage2AMinTapsPerPhase)
        Self.freeAlignedDoubles(hb31WeightsPtr, count: 8)
        Self.freeAlignedDoubles(histHB127L, count: 128)
        Self.freeAlignedDoubles(histHB127R, count: 128)
        Self.freeAlignedDoubles(histStage2AMinL, count: 2 * Self.stage2AMinTapsPerPhase)
        Self.freeAlignedDoubles(histStage2AMinR, count: 2 * Self.stage2AMinTapsPerPhase)
        Self.freeAlignedDoubles(histHB31L, count: 32)
        Self.freeAlignedDoubles(histHB31R, count: 32)
        Self.freeAlignedDoubles(asrcHistL, count: Self.asrcTaps * 2)
        Self.freeAlignedDoubles(asrcHistR, count: Self.asrcTaps * 2)
        Self.freeAlignedDoubles(decimPolyphaseTable, count: (Self.decimPhaseCount + 1) * Self.decimTaps)
        Self.freeAlignedDoubles(decimHistL, count: Self.decimTaps * 2)
        Self.freeAlignedDoubles(decimHistR, count: Self.decimTaps * 2)
    }

    public func reset() {
        upolsR2?.reset()
        upolsR4?.reset()
        upolsR8?.reset()

        memset(histStage1L, 0, directTapsAllocCount * 2 * MemoryLayout<Double>.stride)
        memset(histStage1R, 0, directTapsAllocCount * 2 * MemoryLayout<Double>.stride)
        histStage1Pos = 0

        memset(histHB127L, 0, 128 * MemoryLayout<Double>.stride)
        memset(histHB127R, 0, 128 * MemoryLayout<Double>.stride)
        histHB127Pos = 0

        memset(histStage2AMinL, 0, 2 * Self.stage2AMinTapsPerPhase * MemoryLayout<Double>.stride)
        memset(histStage2AMinR, 0, 2 * Self.stage2AMinTapsPerPhase * MemoryLayout<Double>.stride)
        histStage2AMinPos = 0

        memset(histHB31L, 0, 32 * MemoryLayout<Double>.stride)
        memset(histHB31R, 0, 32 * MemoryLayout<Double>.stride)
        histHB31Pos = 0

        splineHistL = (0.0, 0.0, 0.0, 0.0)
        splineHistR = (0.0, 0.0, 0.0, 0.0)

        asrcPhase = 0.0
        memset(asrcHistL, 0, Self.asrcTaps * 2 * MemoryLayout<Double>.stride)
        memset(asrcHistR, 0, Self.asrcTaps * 2 * MemoryLayout<Double>.stride)
        asrcHistPos = 0

        decimPhase = 0.0
        memset(decimHistL, 0, Self.decimTaps * 2 * MemoryLayout<Double>.stride)
        memset(decimHistR, 0, Self.decimTaps * 2 * MemoryLayout<Double>.stride)
        decimHistPos = 0
        lastProcessedInputRateHz = 0
        lastProcessedTargetRateHz = 0
    }

    // MARK: - Stage 1 History Sync (GPU <-> CPU Fallback Continuity)

    /// Импортирует последние `min(count, tapsPerPhase - 1)` входных отсчётов (`oldest -> newest`) из `df64` истории GPU в кольцо Stage 1 CPU.
    internal func importStage1HistoryFromDF64(
        histL: UnsafePointer<SIMD2<Float>>,
        histR: UnsafePointer<SIMD2<Float>>,
        count: Int,
        inputRateHz: Int = 0,
        targetRateHz: Int = 0
    ) {
        if inputRateHz > 0 {
            lastProcessedInputRateHz = inputRateHz
        }
        if targetRateHz > 0 {
            lastProcessedTargetRateHz = targetRateHz
        }
        guard !usesUPOLS else { return }
        let taps = tapsPerPhase
        memset(histStage1L, 0, taps * 2 * MemoryLayout<Double>.stride)
        memset(histStage1R, 0, taps * 2 * MemoryLayout<Double>.stride)
        histStage1Pos = 0

        let copyCount = min(max(0, count), taps - 1)
        guard copyCount > 0 else { return }
        let srcStart = count - copyCount
        let dstStart = taps - copyCount
        for k in 0..<copyCount {
            let vL = Double(histL[srcStart + k].x) + Double(histL[srcStart + k].y)
            let vR = Double(histR[srcStart + k].x) + Double(histR[srcStart + k].y)
            histStage1L[dstStart + k] = vL
            histStage1L[taps + dstStart + k] = vL
            histStage1R[dstStart + k] = vR
            histStage1R[taps + dstStart + k] = vR
        }
    }

    /// Экспортирует последние `min(dstCount, tapsPerPhase - 1)` входных отсчётов Stage 1 CPU в хвост `df64` истории GPU.
    internal func exportStage1HistoryToDF64(
        dstHistL: UnsafeMutablePointer<SIMD2<Float>>,
        dstHistR: UnsafeMutablePointer<SIMD2<Float>>,
        dstCount: Int
    ) {
        guard dstCount > 0 else { return }
        memset(dstHistL, 0, dstCount * MemoryLayout<SIMD2<Float>>.stride)
        memset(dstHistR, 0, dstCount * MemoryLayout<SIMD2<Float>>.stride)
        guard !usesUPOLS else { return }

        let avail = tapsPerPhase - 1
        let copyCount = min(dstCount, avail)
        guard copyCount > 0 else { return }
        let srcBaseL = histStage1L.advanced(by: histStage1Pos + 1 + (avail - copyCount))
        let srcBaseR = histStage1R.advanced(by: histStage1Pos + 1 + (avail - copyCount))
        let dstOffset = dstCount - copyCount
        for k in 0..<copyCount {
            let xL = srcBaseL[k]
            let hiL = Float(xL)
            dstHistL[dstOffset + k] = SIMD2<Float>(hiL, Float(xL - Double(hiL)))

            let xR = srcBaseR[k]
            let hiR = Float(xR)
            dstHistR[dstOffset + k] = SIMD2<Float>(hiR, Float(xR - Double(hiR)))
        }
    }

    // MARK: - Stage Execution

    public func oversampleStereoBlock(
        inputL: UnsafePointer<Double>,
        inputR: UnsafePointer<Double>,
        inputFrames: Int,
        inputRateHz: Int,
        targetRateHz: Int,
        outputBuffer: AlignedPlanarDoubleBuffer
    ) -> Int {
        guard inputFrames > 0 && inputRateHz > 0 && targetRateHz > 0 else { return 0 }

        if (lastProcessedInputRateHz != 0 && lastProcessedInputRateHz != inputRateHz)
            || (lastProcessedTargetRateHz != 0 && lastProcessedTargetRateHz != targetRateHz) {
            reset()
        }
        lastProcessedInputRateHz = inputRateHz
        lastProcessedTargetRateHz = targetRateHz

        // 0a. Прямая побитово-прозрачная передача 1:1 при равенстве частот (например, 176.4/192/352.8/705.6 кГц -> ЦАП с той же частотой)
        if targetRateHz == inputRateHz {
            let frames = min(inputFrames, outputBuffer.capacityFrames)
            memcpy(outputBuffer.left, inputL, frames * MemoryLayout<Double>.stride)
            memcpy(outputBuffer.right, inputR, frames * MemoryLayout<Double>.stride)
            return frames
        }

        // 0b. Антиалиасинговая полифазная децимация FP64 при воспроизведении локального файла (например, DXD 352.8 кГц) на ЦАП с потолком 176.4/192 кГц
        if targetRateHz < inputRateHz {
            return decimateArbitraryStereoBlock(
                inputL: inputL,
                inputR: inputR,
                inputFrames: inputFrames,
                inputRateHz: inputRateHz,
                targetRateHz: targetRateHz,
                outL: outputBuffer.left,
                outR: outputBuffer.right,
                maxOutFrames: outputBuffer.capacityFrames
            )
        }

        // Определяем целевую сетку (44.1k vs 48k) и потолок первого каскада Stage 1 (`min(352.8/384k, targetRateHz)`),
        // чтобы на ЦАП с потолком 176.4/192 кГц в режиме HQ NOS PCM выполнялся точный 4x/2x подъём без удвоения числа кадров!
        let isTarget44k1Grid = (targetRateHz % 44_100 == 0)
        let baseDXDRateHz = isTarget44k1Grid ? 352_800 : 384_000
        let stage1TargetRateHz = min(baseDXDRateHz, targetRateHz)
        let isInput44k1Grid = (inputRateHz % 44_100 == 0)

        // 1. Stage 1: прямой DXD Bypass, если вход уже на сетке `>= stage1TargetRateHz`
        if inputRateHz >= stage1TargetRateHz && isInput44k1Grid == isTarget44k1Grid {
            let clampedDXD = min(inputFrames, dxdScratch.capacityFrames)
            return oversampleFromDXD(
                dxdL: inputL,
                dxdR: inputR,
                dxdFrames: clampedDXD,
                dxdRateHz: inputRateHz,
                targetRateHz: targetRateHz,
                outputBuffer: outputBuffer
            )
        }

        let exactStage1Factor = (stage1TargetRateHz % inputRateHz == 0) ? (stage1TargetRateHz / inputRateHz) : 0
        let isPowerOf2Stage1 = (exactStage1Factor == 2 || exactStage1Factor == 4 || exactStage1Factor == 8)

        let dxdFrames: Int
        if stage1TargetRateHz < inputRateHz {
            // Антиалиасинговый переход вниз на базовую сетку DXD (например, DXD 384 кГц -> 352.8 кГц в режиме strictSACD44k1 перед 32x подъёмом в DSD256)
            dxdFrames = decimateArbitraryStereoBlock(
                inputL: inputL,
                inputR: inputR,
                inputFrames: inputFrames,
                inputRateHz: inputRateHz,
                targetRateHz: stage1TargetRateHz,
                outL: dxdScratch.left,
                outR: dxdScratch.right,
                maxOutFrames: dxdScratch.capacityFrames
            )
        } else if isInput44k1Grid != isTarget44k1Grid || !isPowerOf2Stage1 {
            // Несовпадение сеток (например, strictSACD44k1 на треке 48/96/192 кГц) -> 256-таповый полифазный FP64 ASRC (Linear / Min-Phase)
            dxdFrames = resampleArbitraryToDXD(
                inputL: inputL,
                inputR: inputR,
                inputFrames: inputFrames,
                inputRateHz: inputRateHz,
                dxdRateHz: stage1TargetRateHz,
                outL: dxdScratch.left,
                outR: dxdScratch.right,
                maxOutFrames: dxdScratch.capacityFrames
            )
        } else {
            let clampedIn = min(inputFrames, dxdScratch.capacityFrames / exactStage1Factor)
            dxdFrames = runPolyphaseStage1(
                inputL: inputL,
                inputR: inputR,
                inputFrames: clampedIn,
                factor: exactStage1Factor,
                outL: dxdScratch.left,
                outR: dxdScratch.right
            )
        }

        return oversampleFromDXD(
            dxdL: dxdScratch.left,
            dxdR: dxdScratch.right,
            dxdFrames: dxdFrames,
            dxdRateHz: stage1TargetRateHz,
            targetRateHz: targetRateHz,
            outputBuffer: outputBuffer
        )
    }

    /// Выполняет каскады Stage 2A (Half-Band 127 Linear-Phase / 128-tap Minimum-Phase) + Stage 2B (Half-Band 31)
    /// + Stage 3 (5-Point Lagrange/Hermite) напрямую из готового планарного буфера сетки DXD (`352.8 / 384 кГц`).
    @usableFromInline
    internal func oversampleFromDXD(
        dxdL: UnsafePointer<Double>,
        dxdR: UnsafePointer<Double>,
        dxdFrames: Int,
        dxdRateHz: Int,
        targetRateHz: Int,
        outputBuffer: AlignedPlanarDoubleBuffer
    ) -> Int {
        guard dxdFrames > 0 else { return 0 }

        // Если целевая частота равна DXD (352.8 / 384 кГц для HQ NOS PCM), копируем и возвращаем
        if targetRateHz <= dxdRateHz {
            let frames = min(dxdFrames, outputBuffer.capacityFrames)
            memcpy(outputBuffer.left, dxdL, frames * MemoryLayout<Double>.stride)
            memcpy(outputBuffer.right, dxdR, frames * MemoryLayout<Double>.stride)
            return frames
        }

        // 2. Stage 2A (x2 -> 705.6 / 768 кГц):
        //    - Minimum-Phase: 128-tap (64 тапа/фаза) кепстральный 2x полифазный фильтр (0.0% предзвона, > 184 дБ);
        //    - Linear-Phase:  127-tap (32 ненулевые пары) симметричный Half-Band FIR (Kaiser β = 18.0, > 182 дБ).
        let rate2x = dxdRateHz * 2
        if targetRateHz <= rate2x {
            let clamped = min(dxdFrames, outputBuffer.capacityFrames / 2)
            if phaseMode == .minimumPhase {
                return runMinPhaseStage2A(
                    inL: dxdL,
                    inR: dxdR,
                    inFrames: clamped,
                    outL: outputBuffer.left,
                    outR: outputBuffer.right
                )
            } else {
                return runHalfBand127Stage(
                    inL: dxdL,
                    inR: dxdR,
                    inFrames: clamped,
                    outL: outputBuffer.left,
                    outR: outputBuffer.right
                )
            }
        }

        let clampedDXD = min(dxdFrames, hb2xScratch.capacityFrames / 2)
        let frames2x: Int
        if phaseMode == .minimumPhase {
            frames2x = runMinPhaseStage2A(
                inL: dxdL,
                inR: dxdR,
                inFrames: clampedDXD,
                outL: hb2xScratch.left,
                outR: hb2xScratch.right
            )
        } else {
            frames2x = runHalfBand127Stage(
                inL: dxdL,
                inR: dxdR,
                inFrames: clampedDXD,
                outL: hb2xScratch.left,
                outR: hb2xScratch.right
            )
        }

        // 3. Stage 2B: симметричный Half-Band FIR 31 тап (x2 -> 1.4112 / 1.536 МГц)
        let rate4x = dxdRateHz * 4
        if targetRateHz <= rate4x {
            let clamped2x = min(frames2x, outputBuffer.capacityFrames / 2)
            return runHalfBand31Stage(
                inL: hb2xScratch.left,
                inR: hb2xScratch.right,
                inFrames: clamped2x,
                outL: outputBuffer.left,
                outR: outputBuffer.right
            )
        }

        let clamped2x = min(frames2x, hb4xScratch.capacityFrames / 2)
        let frames4x = runHalfBand31Stage(
            inL: hb2xScratch.left,
            inR: hb2xScratch.right,
            inFrames: clamped2x,
            outL: hb4xScratch.left,
            outR: hb4xScratch.right
        )

        // 4. Stage 3: 5-точечный полиномиальный сплайн Лагранжа–Эрмита (x2 для DSD64, x4 для DSD128, x8 для DSD256)
        let splineFactor = max(1, targetRateHz / rate4x)
        return runLagrange5SplineStage(
            inL: hb4xScratch.left,
            inR: hb4xScratch.right,
            inFrames: frames4x,
            factor: splineFactor,
            outL: outputBuffer.left,
            outR: outputBuffer.right,
            maxOutFrames: outputBuffer.capacityFrames
        )
    }

    // MARK: - Stage 1 Polyphase FIR (UPOLS FP64 FFT Overlap-Save 64k..262k / Direct AMX `vDSP_dotprD`)

    internal func runPolyphaseStage1(
        inputL: UnsafePointer<Double>,
        inputR: UnsafePointer<Double>,
        inputFrames: Int,
        factor: Int,
        outL: UnsafeMutablePointer<Double>,
        outR: UnsafeMutablePointer<Double>
    ) -> Int {
        if factor <= 1 {
            memcpy(outL, inputL, inputFrames * MemoryLayout<Double>.stride)
            memcpy(outR, inputR, inputFrames * MemoryLayout<Double>.stride)
            return inputFrames
        }

        if usesUPOLS {
            let engine: PolyphaseFFTOverlapSaveEngine?
            switch factor {
            case 2:  engine = upolsR2
            case 4:  engine = upolsR4
            default: engine = upolsR8
            }
            if let engine {
                return engine.processStereo(
                    inputL: inputL,
                    inputR: inputR,
                    inputFrames: inputFrames,
                    outL: outL,
                    outR: outR
                )
            }
        }

        let bankBase: UnsafePointer<Double>
        let actualFactor: Int
        switch factor {
        case 2:
            bankBase = UnsafePointer(bankR2Ptr)
            actualFactor = 2
        case 4:
            bankBase = UnsafePointer(bankR4Ptr)
            actualFactor = 4
        default:
            bankBase = UnsafePointer(bankR8Ptr)
            actualFactor = 8
        }
        let taps = tapsPerPhase
        let vLen = vDSP_Length(taps)

        let ptrL = histStage1L
        let ptrR = histStage1R
        var pos = histStage1Pos
        var outIdx = 0

        for i in 0..<inputFrames {
            let xL = inputL[i]
            let xR = inputR[i]

            // Двойная зеркальная запись в кольцевое окно [0..<2*taps] позволяет вызывать vDSP_dotprD
            // по непрерывному срезу памяти `ptr + pos + 1` без копирования истории!
            ptrL[pos] = xL
            ptrL[pos &+ taps] = xL
            ptrR[pos] = xR
            ptrR[pos &+ taps] = xR

            let winL = ptrL.advanced(by: pos &+ 1)
            let winR = ptrR.advanced(by: pos &+ 1)

            for p in 0..<actualFactor {
                let phasePtr = bankBase.advanced(by: p &* taps)
                var sumL = 0.0
                var sumR = 0.0
                vDSP_dotprD(winL, 1, phasePtr, 1, &sumL, vLen)
                vDSP_dotprD(winR, 1, phasePtr, 1, &sumR, vLen)
                outL[outIdx] = sumL
                outR[outIdx] = sumR
                outIdx &+= 1
            }

            pos &+= 1
            if pos >= taps {
                pos = 0
            }
        }

        histStage1Pos = pos
        return outIdx
    }

    // MARK: - Stage 2A (127-Tap Half-Band Linear-Phase & 128-Tap Zero-Pre-Ring Min-Phase) + Stage 2B (31-Tap Half-Band)

    @usableFromInline
    @inline(__always)
    internal func runHalfBand127Stage(
        inL: UnsafePointer<Double>,
        inR: UnsafePointer<Double>,
        inFrames: Int,
        outL: UnsafeMutablePointer<Double>,
        outR: UnsafeMutablePointer<Double>
    ) -> Int {
        var pos32 = Int32(histHB127Pos)
        let produced = amr_halfband_sym_interp2x_stereo_f64(
            inL,
            inR,
            Int32(inFrames),
            hb127WeightsPtr,
            32,
            histHB127L,
            histHB127R,
            &pos32,
            outL,
            outR
        )
        histHB127Pos = Int(pos32)
        return Int(produced)
    }

    @usableFromInline
    @inline(__always)
    internal func runMinPhaseStage2A(
        inL: UnsafePointer<Double>,
        inR: UnsafePointer<Double>,
        inFrames: Int,
        outL: UnsafeMutablePointer<Double>,
        outR: UnsafeMutablePointer<Double>
    ) -> Int {
        var pos32 = Int32(histStage2AMinPos)
        let produced = amr_minphase_stage2a_interp2x_stereo_f64(
            inL,
            inR,
            Int32(inFrames),
            stage2AMinPhaseBankPtr,
            histStage2AMinL,
            histStage2AMinR,
            &pos32,
            outL,
            outR
        )
        histStage2AMinPos = Int(pos32)
        return Int(produced)
    }

    @usableFromInline
    @inline(__always)
    internal func runHalfBand31Stage(
        inL: UnsafePointer<Double>,
        inR: UnsafePointer<Double>,
        inFrames: Int,
        outL: UnsafeMutablePointer<Double>,
        outR: UnsafeMutablePointer<Double>
    ) -> Int {
        var pos32 = Int32(histHB31Pos)
        let produced = amr_halfband_sym_interp2x_stereo_f64(
            inL,
            inR,
            Int32(inFrames),
            hb31WeightsPtr,
            8,
            histHB31L,
            histHB31R,
            &pos32,
            outL,
            outR
        )
        histHB31Pos = Int(pos32)
        return Int(produced)
    }
}
