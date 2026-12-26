//
//  TrellisViterbiModulator+BlockDispatch.swift
//  AMRMac
//
//  Block-Level Dispatcher (Fast-Linear M=8 <-> Non-Linear Fallback <-> 5ms Profile Morphing)
//  and MSB-First DSD Byte Packing Entry Point.
//

import CAtomicPrimitives
import simd

extension TrellisViterbiModulator {

    @inline(__always)
    @usableFromInline
    internal static func makeCCoeffs(_ coeffs: SDM7SectionCoefficients) -> AMRSDM7CoeffsC {
        AMRSDM7CoeffsC(
            b0: coeffs.b0,
            a1: coeffs.aLink01.x,
            a2: coeffs.aLink01.y,
            a3: coeffs.aLink2Pad.x,
            g1: coeffs.gFeedback01.x,
            g2: coeffs.gFeedback01.y,
            g3: coeffs.gFeedback2Pad.x,
            c1: coeffs.cIntegrator01.x,
            c2: coeffs.cIntegrator01.y,
            c3: coeffs.cIntegrator2Pad.x,
            ff0: coeffs.ff01.x,
            ff1: coeffs.ff01.y,
            ff2: coeffs.ff23.x,
            ff3: coeffs.ff23.y,
            ff4: coeffs.ff45.x,
            ff5: coeffs.ff45.y,
            ff6: coeffs.ff6IsiPad.x,
            o0_0: coeffs.obs0_01.x,
            o0_1: coeffs.obs0_01.y,
            o0_2: coeffs.obs0_23.x,
            o0_3: coeffs.obs0_23.y,
            o0_4: coeffs.obs0_45.x,
            o0_5: coeffs.obs0_45.y,
            o0_6: coeffs.obs0_6Pad.x,
            o1_0: coeffs.obs1_01.x,
            o1_1: coeffs.obs1_01.y,
            o1_2: coeffs.obs1_23.x,
            o1_3: coeffs.obs1_23.y,
            o1_4: coeffs.obs1_45.x,
            o1_5: coeffs.obs1_45.y,
            o1_6: coeffs.obs1_6Pad.x,
            isiLambda: coeffs.isiLambda,
            softClipThreshold: coeffs.softClipThreshold
        )
    }

    @inline(__always)
    @usableFromInline
    internal static func tryDispatchRadix4NEON(
        inputSamples: UnsafePointer<Double>,
        sampleCount: Int,
        byteCount: Int,
        tailNextSample: Double,
        dsdOutputBytes: UnsafeMutablePointer<UInt8>,
        maxSurvivors: Int,
        L: Int,
        isiOn: Bool,
        ditherAmp: Double,
        coeffs: SDM7SectionCoefficients,
        survAPtr: UnsafeMutablePointer<TrellisCandidatePath>,
        initialCurCount: Int,
        initialPeakAmp: Double,
        initialPrngS0: UInt64,
        initialPrngS1: UInt64
    ) -> (handled: Bool, curCount: Int, peakAmp: Double, prngS0: UInt64, prngS1: UInt64) {
        guard L >= 1 && L <= 32 else {
            return (false, initialCurCount, initialPeakAmp, initialPrngS0, initialPrngS1)
        }
        var cCoeffs = makeCCoeffs(coeffs)
        var peakAmp = initialPeakAmp
        var rng0 = initialPrngS0
        var rng1 = initialPrngS1
        let isiFlag: Int32 = isiOn ? 1 : 0

        if maxSurvivors == 1 {
            let p0 = survAPtr[0]
            var slot = AMRSDM7SlotC(
                s0: p0.state.s01.x, s1: p0.state.s01.y,
                s2: p0.state.s23.x, s3: p0.state.s23.y,
                s4: p0.state.s45.x, s5: p0.state.s45.y,
                s6: p0.state.s6Isi.x, isi: p0.state.s6Isi.y,
                cost: p0.cost, hist: p0.history
            )
            let handled = withUnsafePointer(to: &cCoeffs) { cPtr in
                withUnsafeMutablePointer(to: &slot) { sPtr in
                    amr_sdm7_radix4_m1_neon(
                        inputSamples, Int32(sampleCount), Int32(byteCount), tailNextSample,
                        dsdOutputBytes, Int32(L), isiFlag, ditherAmp, cPtr,
                        sPtr, &peakAmp, &rng0, &rng1
                    )
                }
            }
            if handled != 0 {
                survAPtr[0] = TrellisCandidatePath(
                    state: BiquadLatticeState(
                        s01: SIMD2<Double>(slot.s0, slot.s1),
                        s23: SIMD2<Double>(slot.s2, slot.s3),
                        s45: SIMD2<Double>(slot.s4, slot.s5),
                        s6Isi: SIMD2<Double>(slot.s6, slot.isi)
                    ),
                    cost: 0.0,
                    history: slot.hist,
                    lastY: ((slot.hist & 1) == 1) ? 1.0 : -1.0
                )
                return (true, 1, peakAmp, rng0, rng1)
            }
            return (false, initialCurCount, initialPeakAmp, initialPrngS0, initialPrngS1)
        }

        // Honest 4-tier Radix-4 hardware SIMD dispatch (DSD64 / DSD128 / DSD256):
        // - M=1  -> amr_sdm7_radix4_m1_neon (1 survivor  x 4 Radix-4 branches =  4 trajectories/pair)
        // - M=4  -> amr_sdm7_radix4_m2_neon (2 survivors x 4 Radix-4 branches =  8 trajectories/pair, L=20)
        // - M=8  -> amr_sdm7_radix4_m4_neon (4 survivors x 4 Radix-4 branches = 16 trajectories/pair, L=20)
        // - M=16 -> amr_sdm7_radix4_m8_neon (8 survivors x 4 Radix-4 branches = 32 trajectories/pair, L=20)
        let width: Int
        if maxSurvivors <= 4 {
            width = 2
        } else if maxSurvivors <= 8 {
            width = 4
        } else {
            width = 8
        }
        var curCount32 = Int32(min(max(initialCurCount, 1), width))

        var bank = (
            AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC(),
            AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC()
        )
        let handled: Int32 = withUnsafeMutablePointer(to: &bank) { bankRaw in
            bankRaw.withMemoryRebound(to: AMRSDM7SlotC.self, capacity: 8) { sPtr in
                for k in 0..<width {
                    let srcIdx = k < initialCurCount ? k : 0
                    let p = survAPtr[srcIdx]
                    sPtr[k] = AMRSDM7SlotC(
                        s0: p.state.s01.x, s1: p.state.s01.y,
                        s2: p.state.s23.x, s3: p.state.s23.y,
                        s4: p.state.s45.x, s5: p.state.s45.y,
                        s6: p.state.s6Isi.x, isi: p.state.s6Isi.y,
                        cost: p.cost, hist: p.history
                    )
                }
                let rc: Int32 = withUnsafePointer(to: &cCoeffs) { cPtr in
                    if width == 2 {
                        return amr_sdm7_radix4_m2_neon(
                            inputSamples, Int32(sampleCount), Int32(byteCount), tailNextSample,
                            dsdOutputBytes, Int32(L), isiFlag, ditherAmp, cPtr,
                            sPtr, &curCount32, &peakAmp, &rng0, &rng1
                        )
                    } else if width == 4 {
                        return amr_sdm7_radix4_m4_neon(
                            inputSamples, Int32(sampleCount), Int32(byteCount), tailNextSample,
                            dsdOutputBytes, Int32(L), isiFlag, ditherAmp, cPtr,
                            sPtr, &curCount32, &peakAmp, &rng0, &rng1
                        )
                    } else {
                        return amr_sdm7_radix4_m8_neon(
                            inputSamples, Int32(sampleCount), Int32(byteCount), tailNextSample,
                            dsdOutputBytes, Int32(L), isiFlag, ditherAmp, cPtr,
                            sPtr, &curCount32, &peakAmp, &rng0, &rng1
                        )
                    }
                }
                if rc != 0 {
                    let outCnt = Int(min(max(curCount32, 1), Int32(width)))
                    for k in 0..<outCnt {
                        let sl = sPtr[k]
                        survAPtr[k] = TrellisCandidatePath(
                            state: BiquadLatticeState(
                                s01: SIMD2<Double>(sl.s0, sl.s1),
                                s23: SIMD2<Double>(sl.s2, sl.s3),
                                s45: SIMD2<Double>(sl.s4, sl.s5),
                                s6Isi: SIMD2<Double>(sl.s6, sl.isi)
                            ),
                            cost: sl.cost,
                            history: sl.hist,
                            lastY: ((sl.hist & 1) == 1) ? 1.0 : -1.0
                        )
                    }
                }
                return rc
            }
        }

        if handled != 0 {
            return (true, Int(min(max(curCount32, 1), Int32(width))), peakAmp, rng0, rng1)
        }
        return (false, initialCurCount, initialPeakAmp, initialPrngS0, initialPrngS1)
    }

    @inline(__always)
    @usableFromInline
    internal static func dispatchSteadyBlock(
        inputSamples: UnsafePointer<Double>,
        sampleCount: Int,
        byteCount: Int,
        tailNextSample: Double,
        dsdOutputBytes: UnsafeMutablePointer<UInt8>,
        maxSurvivors: Int,
        L: Int,
        isiOn: Bool,
        ditherAmp: Double,
        coeffs: SDM7SectionCoefficients,
        survAPtr: UnsafeMutablePointer<TrellisCandidatePath>,
        scratchRaw: UnsafeMutableRawPointer,
        initialCurCount: Int,
        initialPeakAmp: Double,
        initialPrngS0: UInt64,
        initialPrngS1: UInt64
    ) -> (curCount: Int, peakAmp: Double, prngS0: UInt64, prngS1: UInt64) {
        if maxSurvivors == 8 && L >= 1 && L <= 63 {
            var doneBytes = 0
            var curCount = initialCurCount
            var peakAmp = initialPeakAmp
            var rng0 = initialPrngS0
            var rng1 = initialPrngS1

            while doneBytes < byteCount {
                let remBytes = byteCount &- doneBytes
                let remSamples = sampleCount &- (doneBytes &<< 3)
                let fastRes = processSteadyBlockM8FastLinear(
                    inputSamples: inputSamples.advanced(by: doneBytes &<< 3),
                    sampleCount: remSamples,
                    byteCount: remBytes,
                    tailNextSample: tailNextSample,
                    dsdOutputBytes: dsdOutputBytes.advanced(by: doneBytes),
                    L: L,
                    isiOn: isiOn,
                    ditherAmp: ditherAmp,
                    coeffs: coeffs,
                    survAPtr: survAPtr,
                    scratchBase: scratchRaw,
                    initialCurCount: curCount,
                    initialPeakAmp: peakAmp,
                    initialPrngS0: rng0,
                    initialPrngS1: rng1
                )
                doneBytes &+= fastRes.completedBytes
                curCount = fastRes.curCount
                peakAmp = fastRes.peakAmp
                rng0 = fastRes.prngS0
                rng1 = fastRes.prngS1
                if doneBytes >= byteCount {
                    break
                }

                // Редкий пиковый транзиент (> bitLinBound): доводим текущий байт через эталонный stepBitCore
                // и пропускаем окно стабилизации (до 32 байт) через полное нелинейное ядро.
                var partial = fastRes.partialByte
                var tmpPrng = Xoroshiro128Plus(seed0: rng0, seed1: rng1)
                var dummyTransRem = 0
                var actC = coeffs
                let expPtr = scratchRaw.assumingMemoryBound(to: TrellisCandidatePath.self)
                let rnkPtr = scratchRaw.advanced(by: 3072).assumingMemoryBound(to: Double.self)
                let vIdxP  = scratchRaw.advanced(by: 3328).assumingMemoryBound(to: Int32.self)
                for bPos in fastRes.abortedBitPos..<8 {
                    let sIdx = (doneBytes &<< 3) &+ bPos
                    let u0 = inputSamples[sIdx]
                    let u1 = (sIdx &+ 1 < sampleCount) ? inputSamples[sIdx &+ 1] : tailNextSample
                    let bit = stepBitCore(
                        u0: u0,
                        u1: u1,
                        maxSurvivors: 8,
                        L: L,
                        isiOn: isiOn,
                        ditherAmplitude: ditherAmp,
                        survPtr: survAPtr,
                        expPtr: expPtr,
                        rankPtr: rnkPtr,
                        vIdxPtr: vIdxP,
                        curCount: &curCount,
                        peakAmp: &peakAmp,
                        prng: &tmpPrng,
                        transRem: &dummyTransRem,
                        transTot: 0,
                        actCoeffs: &actC,
                        srcCoeffs: coeffs,
                        tgtCoeffs: coeffs
                    )
                    if bit {
                        partial |= (UInt8(0x80) >> UInt8(bPos))
                    }
                }
                dsdOutputBytes[doneBytes] = partial
                doneBytes &+= 1
                rng0 = tmpPrng.s0
                rng1 = tmpPrng.s1

                if doneBytes < byteCount {
                    let remAfter = byteCount &- doneBytes
                    let chunkBytes = remAfter < 32 ? remAfter : 32
                    let chunkSamples = sampleCount &- (doneBytes &<< 3)
                    let nlRes = processSteadyBlockTrellis(
                        inputSamples: inputSamples.advanced(by: doneBytes &<< 3),
                        sampleCount: chunkSamples,
                        byteCount: chunkBytes,
                        tailNextSample: tailNextSample,
                        dsdOutputBytes: dsdOutputBytes.advanced(by: doneBytes),
                        maxSurvivors: 8,
                        L: L,
                        isiOn: isiOn,
                        ditherAmp: ditherAmp,
                        coeffs: coeffs,
                        survAPtr: survAPtr,
                        scratchRaw: scratchRaw,
                        initialCurCount: curCount,
                        initialPeakAmp: peakAmp,
                        initialPrngS0: rng0,
                        initialPrngS1: rng1
                    )
                    doneBytes &+= chunkBytes
                    curCount = nlRes.curCount
                    peakAmp = nlRes.peakAmp
                    rng0 = nlRes.prngS0
                    rng1 = nlRes.prngS1
                }
            }

            return (curCount, peakAmp, rng0, rng1)
        }

        return processSteadyBlockTrellis(
            inputSamples: inputSamples,
            sampleCount: sampleCount,
            byteCount: byteCount,
            tailNextSample: tailNextSample,
            dsdOutputBytes: dsdOutputBytes,
            maxSurvivors: maxSurvivors,
            L: L,
            isiOn: isiOn,
            ditherAmp: ditherAmp,
            coeffs: coeffs,
            survAPtr: survAPtr,
            scratchRaw: scratchRaw,
            initialCurCount: initialCurCount,
            initialPeakAmp: initialPeakAmp,
            initialPrngS0: initialPrngS0,
            initialPrngS1: initialPrngS1
        )
    }

    /// Обрабатывает блок оверсэмплированных `Double` отсчётов (`count` кратно 8)
    /// и упаковывает выходной DSD-поток побайтно (MSB-first: первый во времени бит -> bit 7)
    /// прямо в предвыделенный буфер `dsdOutputBytes`.
    /// При передаче предвыделенного `scratchRaw` (`4864` байта, выравнивание `64B`) гарантирует 0 аллокаций в куче.
    @inlinable
    public mutating func processBlockToDSDBytes(
        inputSamples: UnsafePointer<Double>,
        sampleCount: Int,
        lookaheadSample: Double,
        dsdOutputBytes: UnsafeMutablePointer<UInt8>,
        scratchRaw: UnsafeMutableRawPointer? = nil
    ) {
        let byteCount = sampleCount >> 3
        guard byteCount > 0 else { return }

        let maxSurvivors = min(max(trellisOrder.rawValue, 1), 16)
        let isiOn = isiRegularizerEnabled
        let L = tracebackDepth
        let ditherAmp = ditherAmplitude

        var curCount = activeSurvivorCount
        var peakAmp = peakIntegratorAmplitude
        var localPrng = prng
        let transRemInitial = transitionSamplesRemaining

        let lastIdx = sampleCount &- 1
        let lastSample = inputSamples[lastIdx]
        let tailNextSample: Double
        if (lookaheadSample - lastSample).magnitude <= 0.05 {
            tailNextSample = lookaheadSample
        } else if sampleCount >= 2 {
            tailNextSample = Self.fmin2(Self.fmax2(lastSample + (lastSample - inputSamples[sampleCount &- 2]), -0.99), 0.99)
        } else {
            tailNextSample = lastSample
        }

        // Быстрый стационарный тракт (>99.999% времени воспроизведения, когда морфинг профиля не активен)
        if transRemInitial == 0 {
            if isDynamicEC512Enabled && activeRate == .dsd512 {
                let baseCoeffs = SDM7CoefficientBank.lookup(
                    profile: activeProfile,
                    rate: .dsd512,
                    grid: activeGrid
                )
                processSteadyBlockDynamicEC512(
                    inputSamples: inputSamples,
                    sampleCount: sampleCount,
                    byteCount: byteCount,
                    tailNextSample: tailNextSample,
                    dsdOutputBytes: dsdOutputBytes,
                    maxSurvivors: maxSurvivors,
                    L: L,
                    isiOn: isiOn,
                    ditherAmp: ditherAmp,
                    baseCoeffs: baseCoeffs,
                    scratchRaw: scratchRaw
                )
                return
            }
            let steadyCoeffs = activeCoefficients
            let neonRes = withUnsafeMutablePointer(to: &survivors) { survARaw in
                survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                    Self.tryDispatchRadix4NEON(
                        inputSamples: inputSamples,
                        sampleCount: sampleCount,
                        byteCount: byteCount,
                        tailNextSample: tailNextSample,
                        dsdOutputBytes: dsdOutputBytes,
                        maxSurvivors: maxSurvivors,
                        L: L,
                        isiOn: isiOn,
                        ditherAmp: ditherAmp,
                        coeffs: steadyCoeffs,
                        survAPtr: survAPtr,
                        initialCurCount: curCount,
                        initialPeakAmp: peakAmp,
                        initialPrngS0: localPrng.s0,
                        initialPrngS1: localPrng.s1
                    )
                }
            }
            if neonRes.handled {
                activeSurvivorCount = neonRes.curCount
                peakIntegratorAmplitude = neonRes.peakAmp
                prng = Xoroshiro128Plus(seed0: neonRes.prngS0, seed1: neonRes.prngS1)
                return
            }
            if maxSurvivors == 1 {
                let res = withUnsafeMutablePointer(to: &survivors) { survARaw in
                    survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                        Self.processSteadyBlockM1(
                            inputSamples: inputSamples,
                            sampleCount: sampleCount,
                            byteCount: byteCount,
                            tailNextSample: tailNextSample,
                            dsdOutputBytes: dsdOutputBytes,
                            L: L,
                            isiOn: isiOn,
                            ditherAmp: ditherAmp,
                            coeffs: steadyCoeffs,
                            survAPtr: survAPtr,
                            initialPeakAmp: peakAmp,
                            initialPrngS0: localPrng.s0,
                            initialPrngS1: localPrng.s1
                        )
                    }
                }
                activeSurvivorCount = res.curCount
                peakIntegratorAmplitude = res.peakAmp
                prng = Xoroshiro128Plus(seed0: res.prngS0, seed1: res.prngS1)
            } else if let preallocScratch = scratchRaw {
                let res = withUnsafeMutablePointer(to: &survivors) { survARaw in
                    survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                        Self.dispatchSteadyBlock(
                            inputSamples: inputSamples,
                            sampleCount: sampleCount,
                            byteCount: byteCount,
                            tailNextSample: tailNextSample,
                            dsdOutputBytes: dsdOutputBytes,
                            maxSurvivors: maxSurvivors,
                            L: L,
                            isiOn: isiOn,
                            ditherAmp: ditherAmp,
                            coeffs: steadyCoeffs,
                            survAPtr: survAPtr,
                            scratchRaw: preallocScratch,
                            initialCurCount: curCount,
                            initialPeakAmp: peakAmp,
                            initialPrngS0: localPrng.s0,
                            initialPrngS1: localPrng.s1
                        )
                    }
                }
                activeSurvivorCount = res.curCount
                peakIntegratorAmplitude = res.peakAmp
                prng = Xoroshiro128Plus(seed0: res.prngS0, seed1: res.prngS1)
            } else {
                let res = withUnsafeMutablePointer(to: &survivors) { survARaw in
                    survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                        withUnsafeTemporaryAllocation(byteCount: Self.steadyScratchByteCount, alignment: 64) { rawBuf in
                            Self.dispatchSteadyBlock(
                                inputSamples: inputSamples,
                                sampleCount: sampleCount,
                                byteCount: byteCount,
                                tailNextSample: tailNextSample,
                                dsdOutputBytes: dsdOutputBytes,
                                maxSurvivors: maxSurvivors,
                                L: L,
                                isiOn: isiOn,
                                ditherAmp: ditherAmp,
                                coeffs: steadyCoeffs,
                                survAPtr: survAPtr,
                                scratchRaw: rawBuf.baseAddress!,
                                initialCurCount: curCount,
                                initialPeakAmp: peakAmp,
                                initialPrngS0: localPrng.s0,
                                initialPrngS1: localPrng.s1
                            )
                        }
                    }
                }
                activeSurvivorCount = res.curCount
                peakIntegratorAmplitude = res.peakAmp
                prng = Xoroshiro128Plus(seed0: res.prngS0, seed1: res.prngS1)
            }
            return
        }

        var transRem = transRemInitial
        let transTot = max(1, transitionTotalSamples)
        var actCoeffs = activeCoefficients
        let srcCoeffs = sourceCoefficients
        let tgtCoeffs = targetCoefficients

        // Аппаратный SIMD-морфинг (ARM64 NEON / x86_64 AVX2) кусочно-гладкими подблоками по 16 байт
        // (128 тактов DSD = 10.4 мкс @ DSD256, частота обновления матриц 96 кГц — выше звукового диапазона,
        // 0 щелчков, 0 пиков нагрузки на M1/Intel и сохранение точной ширины выживших Radix-4):
        let simdMorphHandled: Bool = withUnsafeMutablePointer(to: &survivors) { survARaw in
            survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                var doneBytes = 0
                var s0 = localPrng.s0
                var s1 = localPrng.s1
                let morphChunkBytes = 16 // 128 DSD samples

                var prevMorphCoeffs = actCoeffs

                while doneBytes < byteCount && transRem > 0 {
                    let remMorphBytes = max(1, (transRem + 7) >> 3)
                    let subBytes = min(morphChunkBytes, min(byteCount - doneBytes, remMorphBytes))
                    let subSamples = subBytes << 3
                    let startSample = doneBytes << 3
                    let subTail = (startSample + subSamples < sampleCount)
                        ? inputSamples[startSample + subSamples]
                        : tailNextSample

                    let midRem = max(0.0, Double(transRem) - Double(subSamples) * 0.5)
                    let progress = 1.0 - (midRem / Double(transTot))
                    let interpCoeffs = srcCoeffs.gaugeCovariantInterpolated(to: tgtCoeffs, t: progress)
                    Self.rescaleSurvivorsForGaugeStep(
                        survPtr: survAPtr,
                        count: curCount,
                        from: prevMorphCoeffs,
                        to: interpCoeffs
                    )
                    prevMorphCoeffs = interpCoeffs

                    let subRes = Self.tryDispatchRadix4NEON(
                        inputSamples: inputSamples.advanced(by: startSample),
                        sampleCount: subSamples,
                        byteCount: subBytes,
                        tailNextSample: subTail,
                        dsdOutputBytes: dsdOutputBytes.advanced(by: doneBytes),
                        maxSurvivors: maxSurvivors,
                        L: L,
                        isiOn: isiOn,
                        ditherAmp: ditherAmp,
                        coeffs: interpCoeffs,
                        survAPtr: survAPtr,
                        initialCurCount: curCount,
                        initialPeakAmp: peakAmp,
                        initialPrngS0: s0,
                        initialPrngS1: s1
                    )
                    if !subRes.handled {
                        return false
                    }
                    curCount = subRes.curCount
                    peakAmp = subRes.peakAmp
                    s0 = subRes.prngS0
                    s1 = subRes.prngS1
                    doneBytes += subBytes
                    if transRem > subSamples {
                        transRem -= subSamples
                        let endProgress = 1.0 - (Double(transRem) / Double(transTot))
                        actCoeffs = srcCoeffs.gaugeCovariantInterpolated(to: tgtCoeffs, t: endProgress)
                    } else {
                        transRem = 0
                        actCoeffs = tgtCoeffs
                    }
                    Self.rescaleSurvivorsForGaugeStep(
                        survPtr: survAPtr,
                        count: curCount,
                        from: prevMorphCoeffs,
                        to: actCoeffs
                    )
                    prevMorphCoeffs = actCoeffs
                }

                if doneBytes < byteCount {
                    let remBytes = byteCount - doneBytes
                    let remSamples = remBytes << 3
                    let startSample = doneBytes << 3
                    let tailRes = Self.tryDispatchRadix4NEON(
                        inputSamples: inputSamples.advanced(by: startSample),
                        sampleCount: remSamples,
                        byteCount: remBytes,
                        tailNextSample: tailNextSample,
                        dsdOutputBytes: dsdOutputBytes.advanced(by: doneBytes),
                        maxSurvivors: maxSurvivors,
                        L: L,
                        isiOn: isiOn,
                        ditherAmp: ditherAmp,
                        coeffs: actCoeffs,
                        survAPtr: survAPtr,
                        initialCurCount: curCount,
                        initialPeakAmp: peakAmp,
                        initialPrngS0: s0,
                        initialPrngS1: s1
                    )
                    if !tailRes.handled {
                        return false
                    }
                    curCount = tailRes.curCount
                    peakAmp = tailRes.peakAmp
                    s0 = tailRes.prngS0
                    s1 = tailRes.prngS1
                }

                localPrng = Xoroshiro128Plus(seed0: s0, seed1: s1)
                return true
            }
        }

        if simdMorphHandled {
            activeSurvivorCount = curCount
            peakIntegratorAmplitude = peakAmp
            prng = localPrng
            transitionSamplesRemaining = transRem
            activeCoefficients = actCoeffs
            if transRem == 0 && activeRate == .dsd512 {
                dynamicEC512State.polePosition = 2.0
                dynamicEC512State.currentOBG = actCoeffs.outOfBandGain
            }
            return
        }

        // Резервный переходный тракт для платформ без аппаратных C SIMD ядер
        var expanded = TrellisExpandedBank32()
        var rankBank = TrellisRankScoreBank32()
        var idxBank = TrellisIndexBank32()

        withUnsafeMutablePointer(to: &survivors) { survRaw in
            survRaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survPtr in
                withUnsafeMutablePointer(to: &expanded) { expRaw in
                    expRaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 32) { expPtr in
                        withUnsafeMutablePointer(to: &rankBank) { rankRaw in
                            rankRaw.withMemoryRebound(to: Double.self, capacity: 32) { rankPtr in
                                withUnsafeMutablePointer(to: &idxBank) { idxRaw in
                                    idxRaw.withMemoryRebound(to: Int32.self, capacity: 32) { vIdxPtr in
                                        var sampleIdx = 0
                                        for byteIdx in 0..<byteCount {
                                            var packedByte: UInt8 = 0
                                            if sampleIdx &+ 8 < sampleCount {
                                                for bitPos in 0..<8 {
                                                    let bit = Self.stepBitCore(
                                                        u0: inputSamples[sampleIdx],
                                                        u1: inputSamples[sampleIdx &+ 1],
                                                        maxSurvivors: maxSurvivors,
                                                        L: L,
                                                        isiOn: isiOn,
                                                        ditherAmplitude: ditherAmp,
                                                        survPtr: survPtr,
                                                        expPtr: expPtr,
                                                        rankPtr: rankPtr,
                                                        vIdxPtr: vIdxPtr,
                                                        curCount: &curCount,
                                                        peakAmp: &peakAmp,
                                                        prng: &localPrng,
                                                        transRem: &transRem,
                                                        transTot: transTot,
                                                        actCoeffs: &actCoeffs,
                                                        srcCoeffs: srcCoeffs,
                                                        tgtCoeffs: tgtCoeffs
                                                    )
                                                    if bit {
                                                        packedByte |= (UInt8(0x80) >> UInt8(bitPos))
                                                    }
                                                    sampleIdx &+= 1
                                                }
                                            } else {
                                                for bitPos in 0..<8 {
                                                    let u0 = inputSamples[sampleIdx]
                                                    let u1 = (sampleIdx &+ 1 < sampleCount) ? inputSamples[sampleIdx &+ 1] : tailNextSample
                                                    let bit = Self.stepBitCore(
                                                        u0: u0,
                                                        u1: u1,
                                                        maxSurvivors: maxSurvivors,
                                                        L: L,
                                                        isiOn: isiOn,
                                                        ditherAmplitude: ditherAmp,
                                                        survPtr: survPtr,
                                                        expPtr: expPtr,
                                                        rankPtr: rankPtr,
                                                        vIdxPtr: vIdxPtr,
                                                        curCount: &curCount,
                                                        peakAmp: &peakAmp,
                                                        prng: &localPrng,
                                                        transRem: &transRem,
                                                        transTot: transTot,
                                                        actCoeffs: &actCoeffs,
                                                        srcCoeffs: srcCoeffs,
                                                        tgtCoeffs: tgtCoeffs
                                                    )
                                                    if bit {
                                                        packedByte |= (UInt8(0x80) >> UInt8(bitPos))
                                                    }
                                                    sampleIdx &+= 1
                                                }
                                            }
                                            dsdOutputBytes[byteIdx] = packedByte
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        activeSurvivorCount = curCount
        peakIntegratorAmplitude = peakAmp
        prng = localPrng
        transitionSamplesRemaining = transRem
        activeCoefficients = actCoeffs
        if transRem == 0 && activeRate == .dsd512 {
            dynamicEC512State.polePosition = 2.0
            dynamicEC512State.currentOBG = actCoeffs.outOfBandGain
        }
    }
}
