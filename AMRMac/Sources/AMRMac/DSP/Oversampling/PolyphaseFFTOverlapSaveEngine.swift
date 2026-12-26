//
//  PolyphaseFFTOverlapSaveEngine.swift
//  AMRMac
//
//  Zero-Latency Uniformly Partitioned Polyphase FP64 FFT Overlap-Save (UPOLS)
//  Stage 1 Oversampling Engine (65,536 to 262,144+ Taps in IEEE-754 Double).
//

import Accelerate
import CAtomicPrimitives
import Darwin
import Foundation

/// Сверхдлинный полифазный движок быстрой блочной свёртки `FP64` (`Uniformly Partitioned FFT Overlap-Save`, `UPOLS`)
/// на базе `vDSP_fft_zripD` и векторного C SIMD аккумулятора `amr_upols_accum_partitions_stereo_f64`.
///
/// Обеспечивает:
/// - Истинную длину КИХ-фильтра `65 536` тапов (`AMX FP64`, `P = 16` секций) и `262 144` тапа (`Sinc-M 262k`, `P = 64` секции)
///   при `8x` подъёме до `DXD` (`131 072` / `524 288` эффективных тапов на сетке `705.6 / 768 кГц`!);
/// - **Нулевую буферную задержку (`0` кадров ожидания)**: любой произвольный размер входного блока (`128`, `256`, `512`, `1024`)
///   немедленно возвращает `inputFrames * factor` отсчётов с точностью `~1e-14` относительно прямой свёртки;
/// - **0 аллокаций в реальном времени**: все спектры секций фильтра, кольцевая линия задержки `FDL` и рабочие буферы БПФ
///   выровнены по 64-байтным кэш-линиям (`posix_memalign`) и заблокированы в физической RAM (`mlock`).
internal final class PolyphaseFFTOverlapSaveEngine: @unchecked Sendable {
    internal static let blockSize: Int = 512
    internal static let fftSize: Int = 1024
    internal static let halfN: Int = 512
    internal static let log2N: vDSP_Length = 10

    internal let factor: Int
    internal let tapsPerPhase: Int
    internal let partitionCount: Int

    private let fftSetup: FFTSetupD

    // Спектры секций фильтра: [factor * partitionCount * halfN], предмасштабированные на 1 / (4 * N_fft)
    private let hRealPtr: UnsafeMutablePointer<Double>
    private let hImagPtr: UnsafeMutablePointer<Double>

    // Кольцевая линия задержки входных спектров (Frequency-Domain Delay Line, общая для всех `factor` полифазных ветвей!)
    private let fdlRealL: UnsafeMutablePointer<Double>
    private let fdlImagL: UnsafeMutablePointer<Double>
    private let fdlRealR: UnsafeMutablePointer<Double>
    private let fdlImagR: UnsafeMutablePointer<Double>
    private var fdlNextWrite: Int = 0

    // Буферы временной области для бесшовной работы как полными тайлами (512), так и дробными подблоками (< 512)
    private let prevBlockL: UnsafeMutablePointer<Double>
    private let prevBlockR: UnsafeMutablePointer<Double>
    private let curBlockL: UnsafeMutablePointer<Double>
    private let curBlockR: UnsafeMutablePointer<Double>
    private var subPos: Int = 0

    // Ленивый кэш вклада хвостовых секций j = 1..<P для неполных подблоков (< 512 кадров)
    private let tailCacheL: UnsafeMutablePointer<Double>
    private let tailCacheR: UnsafeMutablePointer<Double>
    private var isTailCacheValid: Bool = false

    // Рабочие скретч-буферы БПФ (mlock, 0 аллокаций в RT)
    private let timeScratchL: UnsafeMutablePointer<Double>
    private let timeScratchR: UnsafeMutablePointer<Double>
    private let specScratchRealL: UnsafeMutablePointer<Double>
    private let specScratchImagL: UnsafeMutablePointer<Double>
    private let specScratchRealR: UnsafeMutablePointer<Double>
    private let specScratchImagR: UnsafeMutablePointer<Double>
    private let headSpecRealL: UnsafeMutablePointer<Double>
    private let headSpecImagL: UnsafeMutablePointer<Double>
    private let headSpecRealR: UnsafeMutablePointer<Double>
    private let headSpecImagR: UnsafeMutablePointer<Double>

    internal init(factor: Int, tapsPerPhase: Int) {
        precondition(factor >= 2 && tapsPerPhase >= Self.blockSize && (tapsPerPhase % Self.blockSize == 0))
        self.factor = factor
        self.tapsPerPhase = tapsPerPhase
        let parts = tapsPerPhase / Self.blockSize
        self.partitionCount = parts

        guard let setup = vDSP_create_fftsetupD(Self.log2N, FFTRadix(kFFTRadix2)) else {
            fatalError("vDSP_create_fftsetupD(\(Self.log2N)) failed in PolyphaseFFTOverlapSaveEngine")
        }
        self.fftSetup = setup

        let hCount = factor * parts * Self.halfN
        self.hRealPtr = AccelerateAMXOversampler.allocateAlignedDoubles(count: hCount)
        self.hImagPtr = AccelerateAMXOversampler.allocateAlignedDoubles(count: hCount)

        let fdlCount = parts * Self.halfN
        self.fdlRealL = AccelerateAMXOversampler.allocateAlignedDoubles(count: fdlCount)
        self.fdlImagL = AccelerateAMXOversampler.allocateAlignedDoubles(count: fdlCount)
        self.fdlRealR = AccelerateAMXOversampler.allocateAlignedDoubles(count: fdlCount)
        self.fdlImagR = AccelerateAMXOversampler.allocateAlignedDoubles(count: fdlCount)

        self.prevBlockL = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.blockSize)
        self.prevBlockR = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.blockSize)
        self.curBlockL = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.blockSize)
        self.curBlockR = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.blockSize)

        let tailCount = factor * Self.blockSize
        self.tailCacheL = AccelerateAMXOversampler.allocateAlignedDoubles(count: tailCount)
        self.tailCacheR = AccelerateAMXOversampler.allocateAlignedDoubles(count: tailCount)

        self.timeScratchL = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.fftSize)
        self.timeScratchR = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.fftSize)
        self.specScratchRealL = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
        self.specScratchImagL = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
        self.specScratchRealR = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
        self.specScratchImagR = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
        self.headSpecRealL = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
        self.headSpecImagL = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
        self.headSpecRealR = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
        self.headSpecImagR = AccelerateAMXOversampler.allocateAlignedDoubles(count: Self.halfN)
    }

    deinit {
        let hCount = factor * partitionCount * Self.halfN
        let fdlCount = partitionCount * Self.halfN
        let tailCount = factor * Self.blockSize

        AccelerateAMXOversampler.freeAlignedDoubles(hRealPtr, count: hCount)
        AccelerateAMXOversampler.freeAlignedDoubles(hImagPtr, count: hCount)
        AccelerateAMXOversampler.freeAlignedDoubles(fdlRealL, count: fdlCount)
        AccelerateAMXOversampler.freeAlignedDoubles(fdlImagL, count: fdlCount)
        AccelerateAMXOversampler.freeAlignedDoubles(fdlRealR, count: fdlCount)
        AccelerateAMXOversampler.freeAlignedDoubles(fdlImagR, count: fdlCount)

        AccelerateAMXOversampler.freeAlignedDoubles(prevBlockL, count: Self.blockSize)
        AccelerateAMXOversampler.freeAlignedDoubles(prevBlockR, count: Self.blockSize)
        AccelerateAMXOversampler.freeAlignedDoubles(curBlockL, count: Self.blockSize)
        AccelerateAMXOversampler.freeAlignedDoubles(curBlockR, count: Self.blockSize)
        AccelerateAMXOversampler.freeAlignedDoubles(tailCacheL, count: tailCount)
        AccelerateAMXOversampler.freeAlignedDoubles(tailCacheR, count: tailCount)

        AccelerateAMXOversampler.freeAlignedDoubles(timeScratchL, count: Self.fftSize)
        AccelerateAMXOversampler.freeAlignedDoubles(timeScratchR, count: Self.fftSize)
        AccelerateAMXOversampler.freeAlignedDoubles(specScratchRealL, count: Self.halfN)
        AccelerateAMXOversampler.freeAlignedDoubles(specScratchImagL, count: Self.halfN)
        AccelerateAMXOversampler.freeAlignedDoubles(specScratchRealR, count: Self.halfN)
        AccelerateAMXOversampler.freeAlignedDoubles(specScratchImagR, count: Self.halfN)
        AccelerateAMXOversampler.freeAlignedDoubles(headSpecRealL, count: Self.halfN)
        AccelerateAMXOversampler.freeAlignedDoubles(headSpecImagL, count: Self.halfN)
        AccelerateAMXOversampler.freeAlignedDoubles(headSpecRealR, count: Self.halfN)
        AccelerateAMXOversampler.freeAlignedDoubles(headSpecImagR, count: Self.halfN)

        vDSP_destroy_fftsetupD(fftSetup)
    }

    internal func reset() {
        let fdlBytes = partitionCount * Self.halfN * MemoryLayout<Double>.stride
        memset(fdlRealL, 0, fdlBytes)
        memset(fdlImagL, 0, fdlBytes)
        memset(fdlRealR, 0, fdlBytes)
        memset(fdlImagR, 0, fdlBytes)
        fdlNextWrite = 0

        let blkBytes = Self.blockSize * MemoryLayout<Double>.stride
        memset(prevBlockL, 0, blkBytes)
        memset(prevBlockR, 0, blkBytes)
        memset(curBlockL, 0, blkBytes)
        memset(curBlockR, 0, blkBytes)
        subPos = 0

        let tailBytes = factor * Self.blockSize * MemoryLayout<Double>.stride
        memset(tailCacheL, 0, tailBytes)
        memset(tailCacheR, 0, tailBytes)
        isTailCacheValid = false
    }

    /// Преобразует полифазный банк `phases[0..<factor][0..<tapsPerPhase]` (в обратном порядке `oldest -> newest` для `vDSP_dotprD`)
    /// в секционированные спектры `H_{p, j}` с предмасштабированием `1 / (4 * N_fft)`.
    internal func loadPolyphaseBank(_ phases: [[Double]]) {
        precondition(phases.count == factor)
        let B = Self.blockSize
        let H = Self.halfN
        var invScale = 1.0 / (4.0 * Double(Self.fftSize))

        for p in 0..<factor {
            let phaseArr = phases[p]
            precondition(phaseArr.count == tapsPerPhase)
            for j in 0..<partitionCount {
                memset(timeScratchL, 0, Self.fftSize * MemoryLayout<Double>.stride)
                let baseK = j * B
                for m in 0..<B {
                    // В `phases[p]` индекс `tapsPerPhase - 1 - k` соответствует каузальному отсчёту импульсной характеристики `h_p[k]`
                    timeScratchL[m] = phaseArr[tapsPerPhase - 1 - (baseK + m)]
                }

                let dstOffset = (p * partitionCount + j) * H
                let dstRe = hRealPtr.advanced(by: dstOffset)
                let dstIm = hImagPtr.advanced(by: dstOffset)
                var split = DSPDoubleSplitComplex(realp: dstRe, imagp: dstIm)

                timeScratchL.withMemoryRebound(to: DSPDoubleComplex.self, capacity: H) { cPtr in
                    vDSP_ctozD(cPtr, 2, &split, 1, vDSP_Length(H))
                }
                vDSP_fft_zripD(fftSetup, &split, 1, Self.log2N, FFTDirection(kFFTDirection_Forward))
                vDSP_vsmulD(dstRe, 1, &invScale, dstRe, 1, vDSP_Length(H))
                vDSP_vsmulD(dstIm, 1, &invScale, dstIm, 1, vDSP_Length(H))
            }
        }
    }

    @inline(__always)
    private func forwardFFT1024(
        timeIn: UnsafePointer<Double>,
        outReal: UnsafeMutablePointer<Double>,
        outImag: UnsafeMutablePointer<Double>
    ) {
        let H = Self.halfN
        var split = DSPDoubleSplitComplex(realp: outReal, imagp: outImag)
        timeIn.withMemoryRebound(to: DSPDoubleComplex.self, capacity: H) { cPtr in
            vDSP_ctozD(cPtr, 2, &split, 1, vDSP_Length(H))
        }
        vDSP_fft_zripD(fftSetup, &split, 1, Self.log2N, FFTDirection(kFFTDirection_Forward))
    }

    @inline(__always)
    private func inverseFFT1024(
        inOutReal: UnsafeMutablePointer<Double>,
        inOutImag: UnsafeMutablePointer<Double>,
        timeOut: UnsafeMutablePointer<Double>
    ) {
        let H = Self.halfN
        var split = DSPDoubleSplitComplex(realp: inOutReal, imagp: inOutImag)
        vDSP_fft_zripD(fftSetup, &split, 1, Self.log2N, FFTDirection(kFFTDirection_Inverse))
        timeOut.withMemoryRebound(to: DSPDoubleComplex.self, capacity: H) { cPtr in
            vDSP_ztocD(&split, 1, cPtr, 2, vDSP_Length(H))
        }
    }

    /// Выполняет секционированную полифазную свёртку с нулевой задержкой для произвольного числа кадров `inputFrames`.
    internal func processStereo(
        inputL: UnsafePointer<Double>,
        inputR: UnsafePointer<Double>,
        inputFrames: Int,
        outL: UnsafeMutablePointer<Double>,
        outR: UnsafeMutablePointer<Double>
    ) -> Int {
        guard inputFrames > 0 else { return 0 }
        let B = Self.blockSize
        let H = Self.halfN
        let R = factor
        let P = partitionCount
        let doubleStride = MemoryLayout<Double>.stride

        var inOffset = 0
        var outFrameOffset = 0
        var remaining = inputFrames

        while remaining > 0 {
            if subPos == 0 && remaining >= B {
                // Быстрый однопроходный путь для штатных RT-тайлов по 512 (или 1024) кадров:
                // 1 прямое БПФ на канал + параллельное накопление всех P секций + R обратных БПФ на канал.
                memcpy(timeScratchL, prevBlockL, B * doubleStride)
                memcpy(timeScratchL.advanced(by: B), inputL.advanced(by: inOffset), B * doubleStride)
                memcpy(timeScratchR, prevBlockR, B * doubleStride)
                memcpy(timeScratchR.advanced(by: B), inputR.advanced(by: inOffset), B * doubleStride)

                let head = fdlNextWrite
                let fdlOffset = head * H
                forwardFFT1024(
                    timeIn: timeScratchL,
                    outReal: fdlRealL.advanced(by: fdlOffset),
                    outImag: fdlImagL.advanced(by: fdlOffset)
                )
                forwardFFT1024(
                    timeIn: timeScratchR,
                    outReal: fdlRealR.advanced(by: fdlOffset),
                    outImag: fdlImagR.advanced(by: fdlOffset)
                )

                fdlNextWrite = (head + 1 == P) ? 0 : (head + 1)
                memcpy(prevBlockL, inputL.advanced(by: inOffset), B * doubleStride)
                memcpy(prevBlockR, inputR.advanced(by: inOffset), B * doubleStride)
                isTailCacheValid = false

                for p in 0..<R {
                    let phaseHOffset = p * P * H
                    amr_upols_accum_partitions_stereo_f64(
                        fdlRealL,
                        fdlImagL,
                        fdlRealR,
                        fdlImagR,
                        hRealPtr.advanced(by: phaseHOffset),
                        hImagPtr.advanced(by: phaseHOffset),
                        specScratchRealL,
                        specScratchImagL,
                        specScratchRealR,
                        specScratchImagR,
                        Int32(H),
                        Int32(P),
                        0,
                        Int32(P),
                        Int32(head)
                    )

                    inverseFFT1024(inOutReal: specScratchRealL, inOutImag: specScratchImagL, timeOut: timeScratchL)
                    inverseFFT1024(inOutReal: specScratchRealR, inOutImag: specScratchImagR, timeOut: timeScratchR)

                    let validL = timeScratchL.advanced(by: B)
                    let validR = timeScratchR.advanced(by: B)
                    amr_upols_scatter_phase_stereo_f64(
                        validL,
                        validR,
                        outL,
                        outR,
                        Int32(outFrameOffset * R + p),
                        Int32(R),
                        Int32(B)
                    )
                }

                inOffset += B
                outFrameOffset += B
                remaining -= B
            } else {
                // Путь с нулевой задержкой для произвольных дробных размеров блока (< 512 кадров):
                // 1) При первом обращении внутри неполного блока предвычисляем вклад хвостовых секций j = 1..<P
                if !isTailCacheValid {
                    if P > 1 {
                        for p in 0..<R {
                            let phaseHOffset = p * P * H
                            amr_upols_accum_partitions_stereo_f64(
                                fdlRealL,
                                fdlImagL,
                                fdlRealR,
                                fdlImagR,
                                hRealPtr.advanced(by: phaseHOffset),
                                hImagPtr.advanced(by: phaseHOffset),
                                specScratchRealL,
                                specScratchImagL,
                                specScratchRealR,
                                specScratchImagR,
                                Int32(H),
                                Int32(P),
                                1,
                                Int32(P),
                                Int32(fdlNextWrite)
                            )
                            inverseFFT1024(inOutReal: specScratchRealL, inOutImag: specScratchImagL, timeOut: timeScratchL)
                            inverseFFT1024(inOutReal: specScratchRealR, inOutImag: specScratchImagR, timeOut: timeScratchR)
                            memcpy(tailCacheL.advanced(by: p * B), timeScratchL.advanced(by: B), B * doubleStride)
                            memcpy(tailCacheR.advanced(by: p * B), timeScratchR.advanced(by: B), B * doubleStride)
                        }
                    } else {
                        memset(tailCacheL, 0, R * B * doubleStride)
                        memset(tailCacheR, 0, R * B * doubleStride)
                    }
                    isTailCacheValid = true
                }

                let step = min(remaining, B - subPos)
                memcpy(curBlockL.advanced(by: subPos), inputL.advanced(by: inOffset), step * doubleStride)
                memcpy(curBlockR.advanced(by: subPos), inputR.advanced(by: inOffset), step * doubleStride)

                // 2) Формируем локальное окно 1024 для головной секции j = 0:
                //    [prevBlock[subPos..<512] | curBlock[0..<subPos] | curBlock[subPos..<subPos+step] | нули]
                let prevTailCount = B - subPos
                memcpy(timeScratchL, prevBlockL.advanced(by: subPos), prevTailCount * doubleStride)
                memcpy(timeScratchR, prevBlockR.advanced(by: subPos), prevTailCount * doubleStride)
                if subPos > 0 {
                    memcpy(timeScratchL.advanced(by: prevTailCount), curBlockL, subPos * doubleStride)
                    memcpy(timeScratchR.advanced(by: prevTailCount), curBlockR, subPos * doubleStride)
                }
                memcpy(timeScratchL.advanced(by: B), curBlockL.advanced(by: subPos), step * doubleStride)
                memcpy(timeScratchR.advanced(by: B), curBlockR.advanced(by: subPos), step * doubleStride)
                if step < B {
                    memset(timeScratchL.advanced(by: B + step), 0, (B - step) * doubleStride)
                    memset(timeScratchR.advanced(by: B + step), 0, (B - step) * doubleStride)
                }

                forwardFFT1024(timeIn: timeScratchL, outReal: headSpecRealL, outImag: headSpecImagL)
                forwardFFT1024(timeIn: timeScratchR, outReal: headSpecRealR, outImag: headSpecImagR)

                for p in 0..<R {
                    let phaseH0Offset = p * P * H
                    amr_upols_accum_partitions_stereo_f64(
                        headSpecRealL,
                        headSpecImagL,
                        headSpecRealR,
                        headSpecImagR,
                        hRealPtr.advanced(by: phaseH0Offset),
                        hImagPtr.advanced(by: phaseH0Offset),
                        specScratchRealL,
                        specScratchImagL,
                        specScratchRealR,
                        specScratchImagR,
                        Int32(H),
                        1,
                        0,
                        1,
                        0
                    )
                    inverseFFT1024(inOutReal: specScratchRealL, inOutImag: specScratchImagL, timeOut: timeScratchL)
                    inverseFFT1024(inOutReal: specScratchRealR, inOutImag: specScratchImagR, timeOut: timeScratchR)

                    let headValidL = timeScratchL.advanced(by: B)
                    let headValidR = timeScratchR.advanced(by: B)
                    let tailBaseL = tailCacheL.advanced(by: p * B + subPos)
                    let tailBaseR = tailCacheR.advanced(by: p * B + subPos)
                    var dstIdx = outFrameOffset * R + p
                    for i in 0..<step {
                        outL[dstIdx] = tailBaseL[i] + headValidL[i]
                        outR[dstIdx] = tailBaseR[i] + headValidR[i]
                        dstIdx &+= R
                    }
                }

                subPos += step
                inOffset += step
                outFrameOffset += step
                remaining -= step

                // 3) Как только накоплено ровно 512 отсчётов текущего блока, фиксируем его спектр в FDL!
                if subPos == B {
                    memcpy(timeScratchL, prevBlockL, B * doubleStride)
                    memcpy(timeScratchL.advanced(by: B), curBlockL, B * doubleStride)
                    memcpy(timeScratchR, prevBlockR, B * doubleStride)
                    memcpy(timeScratchR.advanced(by: B), curBlockR, B * doubleStride)

                    let head = fdlNextWrite
                    let fdlOffset = head * H
                    forwardFFT1024(
                        timeIn: timeScratchL,
                        outReal: fdlRealL.advanced(by: fdlOffset),
                        outImag: fdlImagL.advanced(by: fdlOffset)
                    )
                    forwardFFT1024(
                        timeIn: timeScratchR,
                        outReal: fdlRealR.advanced(by: fdlOffset),
                        outImag: fdlImagR.advanced(by: fdlOffset)
                    )
                    fdlNextWrite = (head + 1 == P) ? 0 : (head + 1)
                    memcpy(prevBlockL, curBlockL, B * doubleStride)
                    memcpy(prevBlockR, curBlockR, B * doubleStride)
                    subPos = 0
                    isTailCacheValid = false
                }
            }
        }

        return outFrameOffset * R
    }
}
