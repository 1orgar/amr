import Accelerate
import Darwin
import Foundation

/// Выровненный по 64-байтной кэш-линии Apple Silicon (`posix_memalign` + `mlock`) планарный буфер `Double`
/// для детерминированной обработки аудио без аллокаций в реальном времени.
public final class AlignedPlanarDoubleBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    public let left: UnsafeMutablePointer<Double>
    public let right: UnsafeMutablePointer<Double>
    private let byteCount: Int

    public init(capacityFrames: Int) {
        let cap = max(64, (capacityFrames + 7) & ~7)
        self.capacityFrames = cap
        self.byteCount = cap * MemoryLayout<Double>.stride

        var rawL: UnsafeMutableRawPointer?
        var rawR: UnsafeMutableRawPointer?
        let rcL = posix_memalign(&rawL, 64, byteCount)
        let rcR = posix_memalign(&rawR, 64, byteCount)
        precondition(rcL == 0 && rcR == 0 && rawL != nil && rawR != nil, "posix_memalign(64) failed")

        self.left = rawL!.bindMemory(to: Double.self, capacity: cap)
        self.right = rawR!.bindMemory(to: Double.self, capacity: cap)
        self.left.initialize(repeating: 0.0, count: cap)
        self.right.initialize(repeating: 0.0, count: cap)

        _ = mlock(rawL!, byteCount)
        _ = mlock(rawR!, byteCount)
    }

    deinit {
        _ = munlock(left, byteCount)
        _ = munlock(right, byteCount)
        free(left)
        free(right)
    }

    @inlinable
    public func clear(frames: Int? = nil) {
        let count = min(capacityFrames, frames ?? capacityFrames)
        memset(left, 0, count * MemoryLayout<Double>.stride)
        memset(right, 0, count * MemoryLayout<Double>.stride)
    }
}

/// Узел 1 (Node 1): Входной нормализатор `Float32/Int -> Double (FP64)` с аттенюатором запаса по перегрузке
/// (`Headroom -2.0 ... -6.0 dB`, по умолчанию `-3.5 dB`) и 4-кратным интерполяционным детектором
/// межвыборочных пиков (`True Peak ISP Limiter`), предотвращающим перегрузку 7-порядкового SDM
/// на мастеринге с клиппингом `0 dBFS` (+1.5...+3.0 dB ISP).
public final class HeadroomISPProcessor: @unchecked Sendable {
    public var headroomDB: Double {
        didSet {
            let clamped = min(max(headroomDB, -12.0), 0.0)
            linearHeadroomGain = pow(10.0, clamped / 20.0)
        }
    }
    public var ispProtectionEnabled: Bool
    public private(set) var linearHeadroomGain: Double
    public private(set) var ispClipCount: UInt64 = 0

    // История последних 3 отсчётов для 4-точечной кубической оценки межвыборочного пика (ISP)
    private var histL: (Double, Double, Double) = (0.0, 0.0, 0.0)
    private var histR: (Double, Double, Double) = (0.0, 0.0, 0.0)
    private var envelopeGain: Double = 1.0

    // C¹ косинусный сглаживатель live-переключения Headroom (0 щелчков, 0 задержки на стартовом блоке)
    private var currentAppliedGain: Double = -1.0
    private var gainRampStart: Double = 1.0
    private var gainRampTarget: Double = 1.0
    private var gainRampPos: Int = 0
    private var gainRampLen: Int = 0
    private var hasProcessedFrames: Bool = false

    /// Порог срабатывания мягкого True Peak лимитера после применения headroom (`-0.5 dBFS` = `0.94406`).
    private let ispCeiling: Double = 0.9440608762859234

    public init(headroomDB: Double = -3.5, ispProtectionEnabled: Bool = true) {
        let clamped = min(max(headroomDB, -12.0), 0.0)
        self.headroomDB = clamped
        self.ispProtectionEnabled = ispProtectionEnabled
        self.linearHeadroomGain = pow(10.0, clamped / 20.0)
    }

    public func reset() {
        histL = (0.0, 0.0, 0.0)
        histR = (0.0, 0.0, 0.0)
        envelopeGain = 1.0
        currentAppliedGain = -1.0
        gainRampPos = 0
        gainRampLen = 0
        hasProcessedFrames = false
    }

    @inline(__always)
    private func applySmoothedHeadroomGain(
        left: UnsafeMutablePointer<Double>,
        right: UnsafeMutablePointer<Double>,
        frameCount: Int,
        targetGain: Double
    ) {
        if !hasProcessedFrames || currentAppliedGain < 0.0 {
            hasProcessedFrames = true
            currentAppliedGain = targetGain
            gainRampStart = targetGain
            gainRampTarget = targetGain
            gainRampPos = 0
            gainRampLen = 0
        } else if abs(targetGain - gainRampTarget) > 1.0e-12 {
            gainRampStart = currentAppliedGain
            gainRampTarget = targetGain
            gainRampPos = 0
            gainRampLen = 512
        }

        if gainRampLen == 0 {
            var gain = currentAppliedGain
            let n = vDSP_Length(frameCount)
            vDSP_vsmulD(left, 1, &gain, left, 1, n)
            vDSP_vsmulD(right, 1, &gain, right, 1, n)
            return
        }

        let startG = gainRampStart
        let deltaG = gainRampTarget - startG
        let total = gainRampLen
        let invTotalPi = Double.pi / Double(total)
        var pos = gainRampPos
        var curG = currentAppliedGain

        for i in 0..<frameCount {
            if pos < total {
                pos &+= 1
                if pos >= total {
                    curG = gainRampTarget
                } else {
                    let w = 0.5 * (1.0 - cos(Double(pos) * invTotalPi))
                    curG = startG + deltaG * w
                }
            }
            left[i] *= curG
            right[i] *= curG
        }

        currentAppliedGain = curG
        if pos >= total {
            gainRampPos = 0
            gainRampLen = 0
        } else {
            gainRampPos = pos
        }
    }

    public func resetClipCounter() {
        ispClipCount = 0
    }

    // Точные диадические веса базиса Кэтмулла–Рома в точках t = [0.00, 0.25, 0.50, 0.75] (знаменатель 128 = 2^7, 0 ошибок округления IEEE-754)
    @usableFromInline
    internal static let ispBasisW0 = SIMD4<Double>(0.0, -9.0 / 128.0, -1.0 / 16.0, -3.0 / 128.0)
    @usableFromInline
    internal static let ispBasisW1 = SIMD4<Double>(1.0, 111.0 / 128.0, 9.0 / 16.0, 29.0 / 128.0)
    @usableFromInline
    internal static let ispBasisW2 = SIMD4<Double>(0.0, 29.0 / 128.0, 9.0 / 16.0, 111.0 / 128.0)
    @usableFromInline
    internal static let ispBasisW3 = SIMD4<Double>(0.0, -3.0 / 128.0, -1.0 / 16.0, -9.0 / 128.0)

    /// Оценивает максимальный 4-кратный межвыборочный пик (ISP) на интервале `[x1, x2]` по 4 опорным точкам `x0, x1, x2, x3`
    /// методом кубического сплайна Кэтмулла–Рома за 4 аппаратных SIMD4 FMA-инструкции (`t = 0.00, 0.25, 0.50, 0.75`).
    @inlinable
    internal static func estimateTruePeak4x(x0: Double, x1: Double, x2: Double, x3: Double) -> Double {
        var acc = ispBasisW0 * x0
        acc.addProduct(ispBasisW1, SIMD4<Double>(repeating: x1))
        acc.addProduct(ispBasisW2, SIMD4<Double>(repeating: x2))
        acc.addProduct(ispBasisW3, SIMD4<Double>(repeating: x3))
        let absVec = SIMD4<Double>(abs(acc.x), abs(acc.y), abs(acc.z), abs(acc.w))
        let m01 = max(absVec.x, absVec.y)
        let m23 = max(absVec.z, absVec.w)
        return max(abs(x2), max(m01, m23))
    }

    /// Конвертирует входной планарный блок `Float32` в 64-байтно выровненный `Double` с применением
    /// запаса по перегрузке (`Headroom`) и защиты от межвыборочных пиков (`True Peak ISP`).
    public func processPlanarFloat32ToDouble(
        inputL: UnsafePointer<Float>,
        inputR: UnsafePointer<Float>,
        outputL: UnsafeMutablePointer<Double>,
        outputR: UnsafeMutablePointer<Double>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }

        // 1. Векторная конвертация Float32 -> Double через vDSP + C¹-гладкое масштабирование на linearHeadroomGain
        vDSP_vspdp(inputL, 1, outputL, 1, vDSP_Length(frameCount))
        vDSP_vspdp(inputR, 1, outputR, 1, vDSP_Length(frameCount))
        applySmoothedHeadroomGain(left: outputL, right: outputR, frameCount: frameCount, targetGain: linearHeadroomGain)

        // 2. Детекция межвыборочных пиков (True Peak 4x) с постоянной 2-отсчётной линией предпросмотра (look-ahead):
        // линия задержки (l0, l1, l2) тактируется непрерывно даже при live-отключении `ispProtectionEnabled`,
        // исключая фазовый скачок в 2 отсчёта и щелчок при переключении тумблера ISP налету.
        var (l0, l1, l2) = histL
        var (r0, r1, r2) = histR
        var env = envelopeGain
        let releaseCoeff = 0.9995 // Плавное восстановление усиления (~45 мс)
        let ispActive = ispProtectionEnabled
        var clippedInBlock = false

        for i in 0..<frameCount {
            let l3 = outputL[i]
            let r3 = outputR[i]

            if ispActive {
                let tpL = max(Self.estimateTruePeak4x(x0: l0, x1: l1, x2: l2, x3: l3), abs(l3))
                let tpR = max(Self.estimateTruePeak4x(x0: r0, x1: r1, x2: r2, x3: r3), abs(r3))
                let peak = max(tpL, tpR)

                if peak * env > ispCeiling {
                    env = ispCeiling / max(peak, 1.0e-12)
                    clippedInBlock = true
                } else if env < 1.0 {
                    env = min(1.0, env * releaseCoeff + (1.0 - releaseCoeff))
                }
            } else if env < 1.0 {
                env = min(1.0, env * releaseCoeff + (1.0 - releaseCoeff))
            }

            outputL[i] = (env < 0.999999) ? (l1 * env) : l1
            outputR[i] = (env < 0.999999) ? (r1 * env) : r1

            l0 = l1; l1 = l2; l2 = l3
            r0 = r1; r1 = r2; r2 = r3
        }

        if clippedInBlock {
            ispClipCount &+= 1
        }
        histL = (l0, l1, l2)
        histR = (r0, r1, r2)
        envelopeGain = env
    }

    /// Применяет `Headroom` и (при `applyPreISPStage == true`, для `1-bit SDM7`) предварительную `True Peak 4x ISP` защиту
    /// поверх уже сконвертированного `FP64` буфера. Для ветки `HQ NOS PCM` `applyPreISPStage` отключается, так как
    /// весь тракт фильтрации (`Room EQ`, `64k/262k Sinc`, `ZOH sinc⁻¹`) работает в линейном `FP64` без клиппинга,
    /// а точное `16x..64x` подавление истинных межсэмпловых пиков выполняется после оверсэмплера в `NOSTruePeakOversampledLimiter`.
    public func processPlanarDoubleInPlace(
        left: UnsafeMutablePointer<Double>,
        right: UnsafeMutablePointer<Double>,
        frameCount: Int,
        maxLinearGainCap: Double = 1.0,
        applyPreISPStage: Bool = true
    ) {
        guard frameCount > 0 else { return }
        let n = vDSP_Length(frameCount)
        var sumL: Double = 0.0
        var sumR: Double = 0.0
        var peakInL: Double = 0.0
        var peakInR: Double = 0.0
        vDSP_sveD(left, 1, &sumL, n)
        vDSP_sveD(right, 1, &sumR, n)
        vDSP_maxmgvD(left, 1, &peakInL, n)
        vDSP_maxmgvD(right, 1, &peakInR, n)
        if !sumL.isFinite || !peakInL.isFinite || peakInL > 8.0 {
            for i in 0..<frameCount {
                let v = left[i]
                if !v.isFinite || abs(v) > 8.0 {
                    left[i] = 0.0
                }
            }
        }
        if !sumR.isFinite || !peakInR.isFinite || peakInR > 8.0 {
            for i in 0..<frameCount {
                let v = right[i]
                if !v.isFinite || abs(v) > 8.0 {
                    right[i] = 0.0
                }
            }
        }

        let targetGain = min(linearHeadroomGain, maxLinearGainCap)
        applySmoothedHeadroomGain(left: left, right: right, frameCount: frameCount, targetGain: targetGain)

        guard applyPreISPStage else { return }

        var (l0, l1, l2) = histL
        var (r0, r1, r2) = histR
        var env = envelopeGain
        let releaseCoeff = 0.9995
        let ispActive = ispProtectionEnabled
        var clippedInBlock = false

        for i in 0..<frameCount {
            let l3 = left[i]
            let r3 = right[i]

            if ispActive {
                let tpL = max(Self.estimateTruePeak4x(x0: l0, x1: l1, x2: l2, x3: l3), abs(l3))
                let tpR = max(Self.estimateTruePeak4x(x0: r0, x1: r1, x2: r2, x3: r3), abs(r3))
                let peak = max(tpL, tpR)

                if peak * env > ispCeiling {
                    env = ispCeiling / max(peak, 1.0e-12)
                    clippedInBlock = true
                } else if env < 1.0 {
                    env = min(1.0, env * releaseCoeff + (1.0 - releaseCoeff))
                }
            } else if env < 1.0 {
                env = min(1.0, env * releaseCoeff + (1.0 - releaseCoeff))
            }

            left[i] = (env < 0.999999) ? (l1 * env) : l1
            right[i] = (env < 0.999999) ? (r1 * env) : r1

            l0 = l1; l1 = l2; l2 = l3
            r0 = r1; r1 = r2; r2 = r3
        }

        if clippedInBlock {
            ispClipCount &+= 1
        }
        histL = (l0, l1, l2)
        histR = (r0, r1, r2)
        envelopeGain = env
    }
}

/// Единый интерфейс гибридного оверсэмплера (`Accelerate AMX FP64` и `Metal Overlap-Save GPU`).
public protocol OversamplerBackend: AnyObject, Sendable {
    var backendKind: OversamplerBackendKind { get }
    var phaseMode: OversamplerPhaseMode { get set }

    /// Сбрасывает линии задержки всех каскадов фильтрации.
    func reset()

    /// Выполняет многоступенчатый оверсэмплинг стереоблока `Double` с входной частоты `inputRateHz`
    /// до целевой частоты DSD (`targetRateHz`, кратность 64/128/256/512) или `HQ NOS PCM` (`352.8..768 kHz`).
    ///
    /// - Returns: Количество сгенерированных выходных кадров в `outputBuffer`.
    func oversampleStereoBlock(
        inputL: UnsafePointer<Double>,
        inputR: UnsafePointer<Double>,
        inputFrames: Int,
        inputRateHz: Int,
        targetRateHz: Int,
        outputBuffer: AlignedPlanarDoubleBuffer
    ) -> Int
}
