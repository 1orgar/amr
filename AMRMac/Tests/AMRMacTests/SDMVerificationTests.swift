import XCTest
import Foundation
import Accelerate
import CAtomicPrimitives
import CoreAudio
@testable import AMRMac

final class SDMVerificationTests: XCTestCase {

    // MARK: - 1. DoP v1.1 Bit-Exact Packing, Alternating Markers & Underrun Continuity

    func testDoPBitExactPackingAndAlternatingMarkers() {
        var packer = DoPFramePacker()
        let frameCount = 64
        let byteCount = frameCount * 2

        var dsdLeft = [UInt8](repeating: 0, count: byteCount)
        var dsdRight = [UInt8](repeating: 0, count: byteCount)
        for i in 0..<byteCount {
            dsdLeft[i] = UInt8((i * 73 + 19) & 0xFF)
            dsdRight[i] = UInt8((i * 41 + 0x5A) & 0xFF)
        }

        var outPCM = [Int32](repeating: 0, count: frameCount * 2)
        dsdLeft.withUnsafeBufferPointer { lPtr in
            dsdRight.withUnsafeBufferPointer { rPtr in
                outPCM.withUnsafeMutableBufferPointer { outPtr in
                    packer.packS32LE(
                        dsdLeftBytes: lPtr.baseAddress!,
                        dsdRightBytes: rPtr.baseAddress!,
                        dopFrameCount: frameCount,
                        outputInterleaved32: outPtr.baseAddress!
                    )
                }
            }
        }

        // Verify marker alternation (0x05 -> 0xFA -> 0x05 ...) and zeroed LSB [7:0]
        for f in 0..<frameCount {
            let expectedMarker: UInt32 = (f % 2 == 0) ? 0x05 : 0xFA
            let wordL = UInt32(bitPattern: outPCM[f * 2])
            let wordR = UInt32(bitPattern: outPCM[f * 2 + 1])

            XCTAssertEqual((wordL >> 24) & 0xFF, expectedMarker, "Left DoP marker mismatch at frame \(f)")
            XCTAssertEqual((wordR >> 24) & 0xFF, expectedMarker, "Right DoP marker mismatch at frame \(f)")
            XCTAssertEqual(wordL & 0xFF, 0, "Left DoP padding LSB must be 0x00 at frame \(f)")
            XCTAssertEqual(wordR & 0xFF, 0, "Right DoP padding LSB must be 0x00 at frame \(f)")
        }

        // Verify 100% lossless round-trip extraction
        var unpackedL = [UInt8](repeating: 0, count: byteCount)
        var unpackedR = [UInt8](repeating: 0, count: byteCount)
        let markersValid = outPCM.withUnsafeBufferPointer { inPtr in
            unpackedL.withUnsafeMutableBufferPointer { ulPtr in
                unpackedR.withUnsafeMutableBufferPointer { urPtr in
                    DoPFramePacker.unpackS32LE(
                        interleaved32: inPtr.baseAddress!,
                        dopFrameCount: frameCount,
                        outLeftBytes: ulPtr.baseAddress!,
                        outRightBytes: urPtr.baseAddress!
                    )
                }
            }
        }
        XCTAssertTrue(markersValid, "DoP unpack validator should confirm valid alternating markers")
        XCTAssertEqual(unpackedL, dsdLeft, "Unpacked Left DSD bitstream must be bit-identical to input")
        XCTAssertEqual(unpackedR, dsdRight, "Unpacked Right DSD bitstream must be bit-identical to input")

        // Verify neutral DSD silence (0x69 = 0b01101001, zero DC offset)
        var silencePCM = [Int32](repeating: 0, count: 16)
        silencePCM.withUnsafeMutableBufferPointer { ptr in
            packer.fillNeutralDSDSilenceS32LE(dopFrameCount: 8, outputInterleaved32: ptr.baseAddress!)
        }
        for f in 0..<8 {
            let wordL = UInt32(bitPattern: silencePCM[f * 2])
            let payload16 = (wordL >> 8) & 0xFFFF
            XCTAssertEqual(payload16, 0x6969, "Neutral DSD silence payload must be 0x6969")
            XCTAssertEqual(payload16.nonzeroBitCount, 8, "Neutral DSD silence must have exact 50% ones density")
        }

        // Verify monotonic 0x05 <-> 0xFA marker continuity across ring underruns and odd callback frame counts
        let ring = SPSCAtomicRingBuffer(capacityWords: 512)
        var ioDoPState = DoPPackerState()
        var emittedFrames: [Int32] = []

        // Push 11 frames starting at 0x05, read 17 frames (6 silence tail frames), then push 9 frames from a reset producer!
        let callbackSizes = [17, 13, 31, 8, 25]
        for (step, cbFrames) in callbackSizes.enumerated() {
            if step % 2 == 0 {
                // Deliberately reset producer DoPPackerState to simulate resync / fresh prefill with opposite phase
                var freshProducer = DoPPackerState()
                let pushFrames = 11
                let srcBytes = [UInt8](repeating: 0x96, count: pushFrames * 2)
                var tmpWords = [Int32](repeating: 0, count: pushFrames * 2)
                srcBytes.withUnsafeBufferPointer { bPtr in
                    tmpWords.withUnsafeMutableBufferPointer { wPtr in
                        DoPPackerState.packStereoDSDBytesToDoP32(
                            state: &freshProducer,
                            dsdLeftBytes: bPtr.baseAddress!,
                            dsdRightBytes: bPtr.baseAddress!,
                            dopFrameCount: pushFrames,
                            interleavedOutput: wPtr.baseAddress!
                        )
                    }
                }
                _ = tmpWords.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: pushFrames * 2) }
            }

            var cbOut = [Int32](repeating: 0, count: cbFrames * 2)
            cbOut.withUnsafeMutableBufferPointer { outPtr in
                fillAndStampInterleavedS32FromRing(
                    ring: ring,
                    dstInt32: outPtr.baseAddress!,
                    stereoFrames: cbFrames,
                    isDoP: true,
                    dopState: &ioDoPState
                )
            }
            emittedFrames.append(contentsOf: cbOut)
        }

        let totalEmittedStereoFrames = emittedFrames.count / 2
        for f in 0..<totalEmittedStereoFrames {
            let expected: UInt32 = (f % 2 == 0) ? 0x05 : 0xFA
            let mL = (UInt32(bitPattern: emittedFrames[f * 2]) >> 24) & 0xFF
            let mR = (UInt32(bitPattern: emittedFrames[f * 2 + 1]) >> 24) & 0xFF
            XCTAssertEqual(mL, expected, "IOProc DoP Left marker broke continuity at frame \(f)")
            XCTAssertEqual(mR, expected, "IOProc DoP Right marker broke continuity at frame \(f)")
        }
    }

    // MARK: - 2. 7EC Modulator Closed-Loop Spectral SNR (>152 dB), THD (<-155 dBc) & -1.5 dBFS Stability

    /// Computes in-band (20 Hz .. 20 kHz) SNR and THD (harmonics 2..9) using a periodic 4-term Blackman-Harris FFT.
    private func measureClosedLoopSpectrum(
        bits: [Double],
        fsDSD: Double,
        log2N: Int
    ) -> (snrDB: Double, thdDB: Double) {
        let nFFT = 1 << log2N
        precondition(bits.count >= nFFT)
        let offset = bits.count - nFFT

        var re = [Double](repeating: 0.0, count: nFFT)
        var im = [Double](repeating: 0.0, count: nFFT)

        // Periodic Schreier C^7 (sin^8(pi * n / N), Hann^4) high-order SDM window:
        // exact w[0] == 0.0 in IEEE-754 binary64 and -54 dB/oct sidelobe decay (> +42 dB/oct 7th-order NTF rise)
        let piOverN = Double.pi / Double(nFFT)
        for n in 0..<nFFT {
            let s = sin(piOverN * Double(n))
            let s2 = s * s
            let s4 = s2 * s2
            let w = s4 * s4
            re[n] = bits[offset + n] * w
        }

        guard let setup = vDSP_create_fftsetupD(vDSP_Length(log2N), FFTRadix(kFFTRadix2)) else {
            return (0.0, 0.0)
        }
        defer { vDSP_destroy_fftsetupD(setup) }

        re.withUnsafeMutableBufferPointer { reBuf in
            im.withUnsafeMutableBufferPointer { imBuf in
                var split = DSPDoubleSplitComplex(realp: reBuf.baseAddress!, imagp: imBuf.baseAddress!)
                vDSP_fft_zipD(setup, &split, 1, vDSP_Length(log2N), FFTDirection(FFT_FORWARD))
            }
        }

        let df = fsDSD / Double(nFFT)
        let minBin = max(5, Int((20.0 / df).rounded(.up)))
        let maxBin = Int((20_000.0 / df).rounded(.down))

        // Locate fundamental bin inside 20 Hz .. 20 kHz
        var fundBin = minBin
        var maxPow = 0.0
        for k in minBin...maxBin {
            let p = re[k] * re[k] + im[k] * im[k]
            if p > maxPow {
                maxPow = p
                fundBin = k
            }
        }

        let sigLo = max(minBin, fundBin - 7)
        let sigHi = min(maxBin, fundBin + 7)
        var sigPow = 0.0
        for k in sigLo...sigHi {
            sigPow += re[k] * re[k] + im[k] * im[k]
        }

        var harmPow = 0.0
        var harmBins = Set<Int>()
        for h in 2...9 {
            let hc = fundBin * h
            if hc <= maxBin {
                for b in max(minBin, hc - 5)...min(maxBin, hc + 5) {
                    harmPow += re[b] * re[b] + im[b] * im[b]
                    harmBins.insert(b)
                }
            }
        }

        var noisePow = 0.0
        for k in minBin...maxBin {
            if k >= sigLo && k <= sigHi { continue }
            noisePow += re[k] * re[k] + im[k] * im[k]
        }

        let snrDB = 10.0 * log10(max(sigPow, 1.0e-30) / max(noisePow, 1.0e-30))
        let thdDB = 10.0 * log10(max(harmPow, 1.0e-30) / max(sigPow, 1.0e-30))
        _ = harmBins
        return (snrDB, thdDB)
    }

    func testSDM7StabilityAndSNRAcrossProfiles() {
        let profiles: [SDM7Profile] = [.transient, .balanced, .superWide]
        let grids: [BaseClockGrid] = [.grid44k1, .grid48k]

        // 2a. Closed-loop DSD256 spectral verification at -3.5 dBFS (131072-pt FFT + 4096 warmup)
        let log2N = 17
        let nFFT = 1 << log2N // 131_072
        let warmup = 4096
        let totalSpecSamples = warmup + nFFT
        let totalSpecDoPFrames = totalSpecSamples / 16
        let fsDSD44 = Double(BaseClockGrid.grid44k1.rawValue * 256)
        let coherentFreqHz = 16.0 * fsDSD44 / Double(nFFT) // ~1378.125 Hz coherent bin
        let amp35 = pow(10.0, -3.5 / 20.0)

        var specInput = [Double](repeating: 0.0, count: totalSpecSamples)
        let phaseInc = 2.0 * Double.pi * coherentFreqHz / fsDSD44
        for n in 0..<totalSpecSamples {
            specInput[n] = amp35 * sin(phaseInc * Double(n))
        }

        for profile in profiles {
            let order: TrellisOrder = (profile == .superWide) ? .m16 : .m8
            var modulator = TrellisViterbiModulator(
                profile: profile,
                rate: .dsd256,
                grid: .grid44k1,
                trellisOrder: order,
                tracebackDepth: 8,
                isiRegularizerEnabled: true,
                ditherAmplitude: 1.0e-7,
                channelSeed: 0x123456789ABCDEF0
            )

            var specBytes = [UInt8](repeating: 0, count: totalSpecDoPFrames * 2)
            specInput.withUnsafeBufferPointer { inPtr in
                specBytes.withUnsafeMutableBufferPointer { outPtr in
                    modulator.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: totalSpecSamples,
                        lookaheadSample: 0.0,
                        dsdOutputBytes: outPtr.baseAddress!
                    )
                }
            }

            var bits = [Double](repeating: 0.0, count: totalSpecSamples)
            for bIdx in 0..<specBytes.count {
                let byte = specBytes[bIdx]
                let base = bIdx &<< 3
                bits[base + 0] = ((byte & 0x80) != 0) ? 1.0 : -1.0
                bits[base + 1] = ((byte & 0x40) != 0) ? 1.0 : -1.0
                bits[base + 2] = ((byte & 0x20) != 0) ? 1.0 : -1.0
                bits[base + 3] = ((byte & 0x10) != 0) ? 1.0 : -1.0
                bits[base + 4] = ((byte & 0x08) != 0) ? 1.0 : -1.0
                bits[base + 5] = ((byte & 0x04) != 0) ? 1.0 : -1.0
                bits[base + 6] = ((byte & 0x02) != 0) ? 1.0 : -1.0
                bits[base + 7] = ((byte & 0x01) != 0) ? 1.0 : -1.0
            }

            let metrics = measureClosedLoopSpectrum(bits: bits, fsDSD: fsDSD44, log2N: log2N)
            XCTAssertGreaterThanOrEqual(
                metrics.snrDB,
                152.0,
                "Closed-loop DSD256 SNR must exceed 152 dB for \(profile.displayName) (got \(String(format: "%.2f", metrics.snrDB)) dB)"
            )
            XCTAssertLessThanOrEqual(
                metrics.thdDB,
                -155.0,
                "Closed-loop DSD256 THD must be <= -155 dBc for \(profile.displayName) (got \(String(format: "%.2f", metrics.thdDB)) dBc)"
            )
        }

        // 2b. Extreme -1.5 dBFS (0.8414 FS) overload stability across both clock grids and all profiles
        for grid in grids {
            let fsDSD = Double(grid.rawValue * 256)
            let numSamples = 16384
            let dopFrames = numSamples / 16
            let fBin = 7.0
            let freqHz = fBin * fsDSD / Double(numSamples)

            for profile in profiles {
                var modulator = TrellisViterbiModulator(
                    profile: profile,
                    rate: .dsd256,
                    grid: grid,
                    trellisOrder: .m8,
                    tracebackDepth: 8,
                    isiRegularizerEnabled: true,
                    ditherAmplitude: 0.0,
                    channelSeed: 0x123456789ABCDEF0
                )

                let amp = pow(10.0, -1.5 / 20.0)
                var input = [Double](repeating: 0.0, count: numSamples)
                for n in 0..<numSamples {
                    input[n] = amp * sin(2.0 * Double.pi * freqHz * Double(n) / fsDSD)
                }

                var dsdBytes = [UInt8](repeating: 0, count: dopFrames * 2)
                input.withUnsafeBufferPointer { inPtr in
                    dsdBytes.withUnsafeMutableBufferPointer { outPtr in
                        modulator.processBlockToDSDBytes(
                            inputSamples: inPtr.baseAddress!,
                            sampleCount: numSamples,
                            lookaheadSample: 0.0,
                            dsdOutputBytes: outPtr.baseAddress!
                        )
                    }
                }

                let peakState = modulator.consumePeakIntegratorAmplitude()
                XCTAssertFalse(peakState.isNaN, "Modulator state must not be NaN (\(profile.displayName))")
                XCTAssertFalse(peakState.isInfinite, "Modulator state must not be Infinite (\(profile.displayName))")
                XCTAssertLessThanOrEqual(
                    peakState,
                    1.38,
                    "Modulator resonator states must stay strictly bounded <= 1.38 at -1.5 dBFS (\(profile.displayName))"
                )

                var bits = [Double](repeating: 0.0, count: numSamples)
                for bIdx in 0..<dsdBytes.count {
                    let byte = dsdBytes[bIdx]
                    for bit in 0..<8 {
                        let isOne = ((byte >> (7 - bit)) & 1) == 1
                        bits[bIdx * 8 + bit] = isOne ? 1.0 : -1.0
                    }
                }

                let twoPiOverN = 2.0 * Double.pi / Double(numSamples)
                var reSig = 0.0
                var imSig = 0.0
                for n in 0..<numSamples {
                    let angle = twoPiOverN * fBin * Double(n)
                    reSig += bits[n] * cos(angle)
                    imSig += bits[n] * sin(angle)
                }
                let recoveredAmp = 2.0 * sqrt(reSig * reSig + imSig * imSig) / Double(numSamples)
                XCTAssertEqual(
                    recoveredAmp,
                    amp,
                    accuracy: 0.02,
                    "Recovered 1-bit fundamental amplitude must match input -1.5 dBFS sine (\(profile.displayName), \(grid))"
                )
            }
        }
    }

    // MARK: - 3. Idle-Tone Prevention & Zero-Distortion ISI Regularizer

    func testIdleToneAndISIRegularizer() {
        let numSamples = 16384
        let dopFrames = numSamples / 16
        let dcInput = [Double](repeating: pow(10.0, -90.0 / 20.0), count: numSamples)
        var dsdBytes = [UInt8](repeating: 0, count: dopFrames * 2)

        var mod = TrellisViterbiModulator(
            profile: .balanced,
            rate: .dsd256,
            grid: .grid44k1,
            trellisOrder: .m8,
            tracebackDepth: 8,
            isiRegularizerEnabled: true,
            ditherAmplitude: 1.5e-5,
            channelSeed: 0xCAFEBABE12345678
        )

        dcInput.withUnsafeBufferPointer { inPtr in
            dsdBytes.withUnsafeMutableBufferPointer { outPtr in
                mod.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: numSamples,
                    lookaheadSample: 0.0,
                    dsdOutputBytes: outPtr.baseAddress!
                )
            }
        }

        var onesCount = 0
        var transitions = 0
        var prevBit: UInt8 = (dsdBytes[0] >> 7) & 1
        for byte in dsdBytes {
            onesCount += byte.nonzeroBitCount
            for bitPos in 0..<8 {
                let curBit = (byte >> (7 - bitPos)) & 1
                if curBit != prevBit {
                    transitions += 1
                }
                prevBit = curBit
            }
        }

        let onesRatio = Double(onesCount) / Double(numSamples)
        let transitionDensity = Double(transitions) / Double(numSamples)

        XCTAssertEqual(onesRatio, 0.50, accuracy: 0.015, "DSD silence ones density must be ~50%")
        XCTAssertGreaterThan(transitionDensity, 0.35, "Transition density must remain healthy without DC lock-up")
        XCTAssertLessThan(transitionDensity, 0.68, "Transition density must be regularized against high-frequency limit cycles")
    }

    // MARK: - 4. Oversampler Passband, Minimum-Phase Cepstrum, Half-Band Phase Order, SampleRateRouter & NOS PCM

    func testOversamplerPassbandAndDXDBypass() {
        // 4a. SampleRateRouter ClockGridPolicy & ТЗ §2.2.2 low-OSR rule verification
        var cfg = EngineConfiguration()
        cfg.mode = .sdmDoP
        cfg.dsdRate = .dsd256
        cfg.clockPolicy = .adaptiveDualGrid

        let plan44 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 44_100,
            configuration: cfg,
            supportedDeviceSampleRates: [44100, 48000, 176400, 352800, 705600, 768000]
        )
        XCTAssertEqual(plan44.effectiveMode, .sdmDoP)
        XCTAssertEqual(plan44.baseGrid, .grid44k1)
        XCTAssertEqual(plan44.dsdMultiplier, .dsd256)
        XCTAssertEqual(plan44.dopCarrierRateHz, 705_600)
        XCTAssertEqual(plan44.targetModulatorRateHz / plan44.inputSampleRateHz, 256)
        XCTAssertFalse(plan44.usesASRC)

        // Local CoreAudio DoP (allowDSD512 = false) under .adaptiveDualGrid strictly locks to SACD 44.1k (705.6 kHz DoP via FP64 ASRC),
        // while Network UPnP Native DSD (allowDSD512 = true) runs synchronous 48k Dual-Grid (12.288 MHz, 0 ASRC).
        let plan96LocalDoP = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 96_000,
            configuration: cfg,
            supportedDeviceSampleRates: [44100, 48000, 176400, 352800, 705600, 768000],
            allowDSD512: false
        )
        XCTAssertEqual(plan96LocalDoP.effectiveMode, .sdmDoP)
        XCTAssertEqual(plan96LocalDoP.baseGrid, .grid44k1)
        XCTAssertEqual(plan96LocalDoP.dopCarrierRateHz, 705_600)
        XCTAssertEqual(plan96LocalDoP.targetModulatorRateHz, 11_289_600)
        XCTAssertTrue(plan96LocalDoP.usesASRC)

        let plan96UPnPNative = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 96_000,
            configuration: cfg,
            supportedDeviceSampleRates: [],
            allowDSD512: true
        )
        XCTAssertEqual(plan96UPnPNative.effectiveMode, .sdmDoP)
        XCTAssertEqual(plan96UPnPNative.baseGrid, .grid48k)
        XCTAssertEqual(plan96UPnPNative.dopCarrierRateHz, 768_000)
        XCTAssertEqual(plan96UPnPNative.targetModulatorRateHz / plan96UPnPNative.inputSampleRateHz, 128)
        XCTAssertFalse(plan96UPnPNative.usesASRC)

        // DXD 352.8 kHz -> DSD256 has OSR = 32 >= 32: stays in SDM DoP with Stage-1 DXD FIR bypass
        let planDXD352 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 352_800,
            configuration: cfg,
            supportedDeviceSampleRates: [44100, 352800, 705600]
        )
        XCTAssertEqual(planDXD352.effectiveMode, .sdmDoP)
        XCTAssertTrue(planDXD352.usesDXDBypass, "352.8 kHz -> DSD256 (OSR=32) should bypass Stage-1 DXD FIR")

        // ТЗ §2.2.2: 705.6 kHz -> DSD256 has OSR = 16 < 32: must auto-bypass to HQ NOS PCM!
        let planDXD705 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 705_600,
            configuration: cfg,
            supportedDeviceSampleRates: [44100, 352800, 705600]
        )
        XCTAssertEqual(planDXD705.effectiveMode, .hqNOSPCM, "OSR = 16 < 32 must automatically switch to HQ NOS PCM per ТЗ §2.2.2")
        XCTAssertTrue(planDXD705.usesDXDBypass)

        cfg.clockPolicy = .strictSACD44k1
        let planStrict = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 96_000,
            configuration: cfg,
            supportedDeviceSampleRates: [44100, 352800, 705600]
        )
        XCTAssertEqual(planStrict.baseGrid, .grid44k1)
        XCTAssertEqual(planStrict.dopCarrierRateHz, 705_600)
        XCTAssertTrue(planStrict.usesASRC)

        // 4b. AccelerateAMXOversampler passband flatness (1 kHz & 18 kHz) in BOTH Linear & Minimum Phase + Half-Band continuity
        let inFrames = 128
        for phaseMode in [OversamplerPhaseMode.linearPhase, OversamplerPhaseMode.minimumPhase] {
            let oversampler = AccelerateAMXOversampler(
                phaseMode: phaseMode,
                tapsPerPhase: 128,
                maxInputFrames: 256
            )
            // Test full 256x cascade (Stage 1 Polyphase 16x + Stage 2 HB63 2x + Stage 3 HB31 x3 8x)
            let outFrames256 = inFrames * 256
            let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: outFrames256 + 1024)

            for testFreqHz in [1_000.0, 18_000.0] {
                oversampler.reset()
                var inL = [Double](repeating: 0.0, count: inFrames)
                var inR = [Double](repeating: 0.0, count: inFrames)
                var producedFrames = 0

                for block in 0..<8 {
                    for i in 0..<inFrames {
                        let sampleIndex = block * inFrames + i
                        let phase = 2.0 * Double.pi * testFreqHz * Double(sampleIndex) / 44_100.0
                        inL[i] = 0.668 * sin(phase)
                        inR[i] = 0.668 * cos(phase)
                    }
                    inL.withUnsafeBufferPointer { il in
                        inR.withUnsafeBufferPointer { ir in
                            producedFrames = oversampler.oversampleStereoBlock(
                                inputL: il.baseAddress!,
                                inputR: ir.baseAddress!,
                                inputFrames: inFrames,
                                inputRateHz: 44_100,
                                targetRateHz: 44_100 * 256,
                                outputBuffer: outBuf
                            )
                        }
                    }
                }

                XCTAssertEqual(producedFrames, outFrames256)
                var peakOutL = 0.0
                var maxAdjacentStep = 0.0
                for i in 0..<producedFrames {
                    let v = abs(outBuf.left[i])
                    if v > peakOutL { peakOutL = v }
                    if i > 0 {
                        let step = abs(outBuf.left[i] - outBuf.left[i - 1])
                        if step > maxAdjacentStep { maxAdjacentStep = step }
                    }
                }

                XCTAssertEqual(
                    peakOutL,
                    0.668,
                    accuracy: 0.015,
                    "Oversampler (\(phaseMode.rawValue)) passband gain at \(Int(testFreqHz)) Hz must be unity (0.0 dB)"
                )
                // Theoretical max adjacent step for 18 kHz sine at 11.2896 MHz is 0.668 * 2*pi*18000/11289600 = 0.0067.
                // Reversed Half-Band phases would cause ~2x..3x alternating sample jumps!
                let theoreticalStep = 0.668 * 2.0 * Double.pi * testFreqHz / Double(44_100 * 256)
                XCTAssertLessThanOrEqual(
                    maxAdjacentStep,
                    theoreticalStep * 1.15,
                    "Half-Band causal phase order must produce smooth interpolation without Fs/2 sample reversal (\(phaseMode.rawValue), \(Int(testFreqHz)) Hz)"
                )
            }
        }

        // 4c. Cross-grid Kaiser Polyphase ASRC (48 kHz -> 705.6 kHz) continuity & unity gain
        let asrcOversampler = AccelerateAMXOversampler(phaseMode: .linearPhase, tapsPerPhase: 128, maxInputFrames: 256)
        let asrcBuf = AlignedPlanarDoubleBuffer(capacityFrames: 8192)
        var totalIn = 0
        var totalOut = 0
        var asrcPeak = 0.0
        for block in 0..<20 {
            var inL = [Double](repeating: 0.0, count: 160) // 160 frames @ 48 kHz -> exact 2352 frames @ 705.6 kHz
            var inR = [Double](repeating: 0.0, count: 160)
            for i in 0..<160 {
                let ph = 2.0 * Double.pi * 1_000.0 * Double(block * 160 + i) / 48_000.0
                inL[i] = 0.5 * sin(ph)
                inR[i] = 0.5 * cos(ph)
            }
            let outCount = inL.withUnsafeBufferPointer { il in
                inR.withUnsafeBufferPointer { ir in
                    asrcOversampler.oversampleStereoBlock(
                        inputL: il.baseAddress!,
                        inputR: ir.baseAddress!,
                        inputFrames: 160,
                        inputRateHz: 48_000,
                        targetRateHz: 705_600,
                        outputBuffer: asrcBuf
                    )
                }
            }
            totalIn += 160
            totalOut += outCount
            if block >= 6 {
                for i in 0..<outCount {
                    asrcPeak = max(asrcPeak, abs(asrcBuf.left[i]))
                }
            }
        }
        let expectedRatio = 705_600.0 / 48_000.0
        XCTAssertEqual(Double(totalOut) / Double(totalIn), expectedRatio, accuracy: 0.02, "ASRC output/input frame ratio must match 705.6/48.0")
        XCTAssertEqual(asrcPeak, 0.5, accuracy: 0.015, "Kaiser polyphase ASRC passband gain must be unity")

        // 4d. NOSPCMDitherQuantizer (LNS15) verification
        var inL = [Double](repeating: 0.0, count: inFrames)
        var inR = [Double](repeating: 0.0, count: inFrames)
        for i in 0..<inFrames {
            let ph = 2.0 * Double.pi * 1000.0 * Double(i) / 44_100.0
            inL[i] = 0.668 * sin(ph)
            inR[i] = 0.668 * cos(ph)
        }
        var quantizerL = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 24)
        var quantizerR = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 24)
        var pcmOut = [Int32](repeating: 0, count: inFrames * 2)
        inL.withUnsafeBufferPointer { il in
            inR.withUnsafeBufferPointer { ir in
                pcmOut.withUnsafeMutableBufferPointer { outPtr in
                    NOSPCMDitherQuantizer.quantizeStereoBlock(
                        left: il.baseAddress!,
                        right: ir.baseAddress!,
                        frameCount: inFrames,
                        quantizerL: &quantizerL,
                        quantizerR: &quantizerR,
                        interleavedOut: outPtr.baseAddress!
                    )
                }
            }
        }
        let maxQuantized = pcmOut.map { abs(Double($0)) }.max() ?? 0.0
        XCTAssertGreaterThan(maxQuantized, Double(Int32.max) * 0.60, "LNS15 quantizer should scale to 24-bit MSB-aligned Int32")
    }

    // MARK: - 5. HeadroomISPProcessor 2-Sample Lookahead Protection Against +3 dB Inter-Sample Peaks

    func testHeadroomISPProcessorLookaheadProtection() {
        let isp = HeadroomISPProcessor(headroomDB: 0.0, ispProtectionEnabled: true)
        let frameCount = 64
        // Classic Fs/4 +3.01 dB inter-sample peak sequence: [+0.85, +0.85, -0.85, -0.85] -> true peak ~ 1.202 (> 0.9441 ceiling)
        var inL = [Float](repeating: 0.0, count: frameCount)
        var inR = [Float](repeating: 0.0, count: frameCount)
        for i in 8..<frameCount {
            let sign: Float = (((i - 8) / 2) % 2 == 0) ? 1.0 : -1.0
            inL[i] = 0.85 * sign
            inR[i] = 0.85 * sign
        }

        var outL = [Double](repeating: 0.0, count: frameCount)
        var outR = [Double](repeating: 0.0, count: frameCount)
        inL.withUnsafeBufferPointer { il in
            inR.withUnsafeBufferPointer { ir in
                outL.withUnsafeMutableBufferPointer { ol in
                    outR.withUnsafeMutableBufferPointer { orp in
                        isp.processPlanarFloat32ToDouble(
                            inputL: il.baseAddress!,
                            inputR: ir.baseAddress!,
                            outputL: ol.baseAddress!,
                            outputR: orp.baseAddress!,
                            frameCount: frameCount
                        )
                    }
                }
            }
        }

        XCTAssertGreaterThan(isp.ispClipCount, 0, "ISP detector should trigger on +3 dB Fs/4 inter-sample peaks")
        var maxTruePeakOut = 0.0
        for i in 3..<frameCount {
            let tp = HeadroomISPProcessor.estimateTruePeak4x(
                x0: outL[i - 3],
                x1: outL[i - 2],
                x2: outL[i - 1],
                x3: outL[i]
            )
            maxTruePeakOut = max(maxTruePeakOut, tp)
        }
        XCTAssertLessThanOrEqual(
            maxTruePeakOut,
            0.955,
            "2-sample lookahead ISP limiter must attenuate BEFORE the inter-sample peak exits (max TP = \(maxTruePeakOut))"
        )
    }

    // MARK: - 6. Mode C Sony .dsf Native 1-Bit File -> LSB-to-MSB Reversal -> DoP Streaming

    func testModeCLocalDSFStreamingToDoP() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("amr_test_\(UUID().uuidString).dsf")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let blockSizePerCh = 64 // 32 DoP frames per block
        let dataBytesTotal = blockSizePerCh * 2
        var dsfData = Data(count: 92 + dataBytesTotal)

        // Build valid 92-byte Sony DSF header ('DSD ' + 'fmt ' + 'data')
        dsfData.replaceSubrange(0..<4, with: Data("DSD ".utf8))
        dsfData.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt64(28).littleEndian, toByteOffset: 4, as: UInt64.self)
            raw.storeBytes(of: UInt64(92 + dataBytesTotal).littleEndian, toByteOffset: 12, as: UInt64.self)
            raw.storeBytes(of: UInt64(0).littleEndian, toByteOffset: 20, as: UInt64.self)
        }
        dsfData.replaceSubrange(28..<32, with: Data("fmt ".utf8))
        dsfData.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt64(52).littleEndian, toByteOffset: 32, as: UInt64.self)
            raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 40, as: UInt32.self) // format version 1
            raw.storeBytes(of: UInt32(0).littleEndian, toByteOffset: 44, as: UInt32.self) // DSD raw
            raw.storeBytes(of: UInt32(2).littleEndian, toByteOffset: 48, as: UInt32.self) // stereo
            raw.storeBytes(of: UInt32(2).littleEndian, toByteOffset: 52, as: UInt32.self) // 2 ch
            raw.storeBytes(of: UInt32(11_289_600).littleEndian, toByteOffset: 56, as: UInt32.self) // DSD256
            raw.storeBytes(of: UInt32(1).littleEndian, toByteOffset: 60, as: UInt32.self) // 1-bit LSB-first
            raw.storeBytes(of: UInt64(blockSizePerCh * 8).littleEndian, toByteOffset: 64, as: UInt64.self)
            raw.storeBytes(of: UInt32(blockSizePerCh).littleEndian, toByteOffset: 68, as: UInt32.self)
            raw.storeBytes(of: UInt32(0).littleEndian, toByteOffset: 72, as: UInt32.self)
        }
        dsfData.replaceSubrange(80..<84, with: Data("data".utf8))
        dsfData.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt64(12 + dataBytesTotal).littleEndian, toByteOffset: 84, as: UInt64.self)
        }

        // Known LSB-first bytes: 0x01 (0b00000001) -> MSB-first 0x80; 0xB2 (0b10110010) -> MSB-first 0x4D (0b01001101)
        for i in 0..<blockSizePerCh {
            dsfData[92 + i] = (i % 2 == 0) ? 0x01 : 0xB2
            dsfData[92 + blockSizePerCh + i] = 0x96 // 0b10010110 -> reversed 0b01101001 = 0x69!
        }
        try dsfData.write(to: tempURL)

        let source = LocalAudioFileSource()
        try source.open(url: tempURL)
        XCTAssertTrue(source.isNativeDSD)
        XCTAssertEqual(source.sampleRateHz, 11_289_600)

        let ring = SPSCAtomicRingBuffer(capacityWords: 256)
        var dopState = DoPPackerState()
        let framesWritten = source.readNextDSFDoPWords(into: ring, dopPackerState: &dopState, maxDoPFrames: 64)
        XCTAssertEqual(framesWritten, blockSizePerCh / 2)

        var packedWords = [Int32](repeating: 0, count: framesWritten * 2)
        let wordsRead = packedWords.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: framesWritten * 2) }
        XCTAssertEqual(wordsRead, framesWritten * 2)

        var unpackedL = [UInt8](repeating: 0, count: blockSizePerCh)
        var unpackedR = [UInt8](repeating: 0, count: blockSizePerCh)
        let validMarkers = packedWords.withUnsafeBufferPointer { inPtr in
            unpackedL.withUnsafeMutableBufferPointer { ul in
                unpackedR.withUnsafeMutableBufferPointer { ur in
                    DoPFramePacker.unpackS32LE(
                        interleaved32: inPtr.baseAddress!,
                        dopFrameCount: framesWritten,
                        outLeftBytes: ul.baseAddress!,
                        outRightBytes: ur.baseAddress!
                    )
                }
            }
        }
        XCTAssertTrue(validMarkers)
        for i in 0..<blockSizePerCh {
            XCTAssertEqual(unpackedL[i], (i % 2 == 0) ? 0x80 : 0x4D, "Left DSF byte \(i) must be bit-reversed from LSB-first to MSB-first")
            XCTAssertEqual(unpackedR[i], 0x69, "Right DSF byte \(i) 0x96 reversed must equal 0x69")
        }
    }

    // MARK: - 7. Metal GPU df64 Double-Float Precision vs AMX FP64 Reference

    func testMetalDF64OversamplerPrecisionMatchesCPUFP64() {
        let tapsPerPhase = 256
        let blockFrames = 256
        let totalBlocks = 6
        let inRate = 44_100
        let dxdRate = 352_800 // 8x Stage 1 GPU polyphase df64 kernel

        let cpuRef = AccelerateAMXOversampler(
            phaseMode: .linearPhase,
            tapsPerPhase: tapsPerPhase,
            maxInputFrames: blockFrames
        )
        let gpuMetal = MetalOverlapSaveOversampler(
            phaseMode: .linearPhase,
            tapsPerPhase: tapsPerPhase,
            maxInputFrames: blockFrames
        )

        let cpuOut = AlignedPlanarDoubleBuffer(capacityFrames: blockFrames * 8 + 64)
        let gpuOut = AlignedPlanarDoubleBuffer(capacityFrames: blockFrames * 8 + 64)

        let amp = pow(10.0, -3.5 / 20.0)
        var maxAbsDiff = 0.0
        var sigEnergy = 0.0
        var errEnergy = 0.0

        for blk in 0..<totalBlocks {
            var inL = [Double](repeating: 0.0, count: blockFrames)
            var inR = [Double](repeating: 0.0, count: blockFrames)
            for i in 0..<blockFrames {
                let n = Double(blk * blockFrames + i)
                inL[i] = amp * sin(2.0 * Double.pi * 997.0 * n / Double(inRate))
                inR[i] = amp * cos(2.0 * Double.pi * 3125.0 * n / Double(inRate))
            }

            let cCount = inL.withUnsafeBufferPointer { lPtr in
                inR.withUnsafeBufferPointer { rPtr in
                    cpuRef.oversampleStereoBlock(
                        inputL: lPtr.baseAddress!,
                        inputR: rPtr.baseAddress!,
                        inputFrames: blockFrames,
                        inputRateHz: inRate,
                        targetRateHz: dxdRate,
                        outputBuffer: cpuOut
                    )
                }
            }
            let gCount = inL.withUnsafeBufferPointer { lPtr in
                inR.withUnsafeBufferPointer { rPtr in
                    gpuMetal.oversampleStereoBlock(
                        inputL: lPtr.baseAddress!,
                        inputR: rPtr.baseAddress!,
                        inputFrames: blockFrames,
                        inputRateHz: inRate,
                        targetRateHz: dxdRate,
                        outputBuffer: gpuOut
                    )
                }
            }
            XCTAssertEqual(cCount, blockFrames * 8)
            XCTAssertEqual(gCount, blockFrames * 8)

            // Skip filter warmup transient in blocks 0..1
            if blk >= 2 {
                for k in 0..<cCount {
                    let dl = cpuOut.left[k] - gpuOut.left[k]
                    let dr = cpuOut.right[k] - gpuOut.right[k]
                    maxAbsDiff = max(maxAbsDiff, max(abs(dl), abs(dr)))
                    sigEnergy += cpuOut.left[k] * cpuOut.left[k] + cpuOut.right[k] * cpuOut.right[k]
                    errEnergy += dl * dl + dr * dr
                }
            }
        }

        let sqnrDB = 10.0 * log10(sigEnergy / max(errEnergy, 1.0e-36))
        // Plain Float32 fast-math achieves only ~135-140 dB max (or ~125 dB over 256-tap accumulation);
        // true Dekker-Knuth df64 (~48-bit mantissa) achieves > 250 dB SQNR against IEEE-754 FP64!
        XCTAssertGreaterThan(
            sqnrDB,
            200.0,
            "Metal df64 polyphase FIR must preserve true ~48-bit Dekker-Knuth precision (>200 dB SQNR vs FP64, got \(String(format: "%.2f", sqnrDB)) dB, maxDiff=\(maxAbsDiff))"
        )
    }

    // MARK: - 9. XMOS UAC2 DoP Non-Mixable Integer Mapping, Default SACD Grid & v2.5.0 Regressions

    func testDefaultClockPolicyAndHALStreamFormatMappingAndPersonalStationExtraction() {
        // 9a. Default EngineConfiguration and all local CoreAudio DoP presets (DSD64 / DSD128 / DSD256) use .strictSACD44k1
        // per the DoP v1.1 open standard (176.4 / 352.8 / 705.6 kHz SACD 44.1k carriers), preventing -8.125% speed/pitch
        // shifts on XMOS DDC -> I²S -> R2R/1-bit DACs (e.g. Singxer -> LAiV Harmony DAC 2) on 48 / 96 / 192 kHz tracks,
        // while UPnP Native DSD512 keeps .adaptiveDualGrid and manual .adaptiveDualGrid remains selectable.
        var defaultCfg = EngineConfiguration(mode: .sdmDoP, dsdRate: .dsd256)
        XCTAssertEqual(defaultCfg.clockPolicy, .strictSACD44k1)

        let builtInMap = Dictionary(uniqueKeysWithValues: DSPPresetManager.builtInPresets.map { ($0.id, $0) })
        XCTAssertEqual(builtInMap["builtin_dsd256_sacd"]?.configuration.clockPolicy, .strictSACD44k1)
        XCTAssertEqual(builtInMap["builtin_dsd256_super_metal"]?.configuration.clockPolicy, .adaptiveDualGrid)
        XCTAssertEqual(builtInMap["builtin_dsd128_transient"]?.configuration.clockPolicy, .adaptiveDualGrid)
        XCTAssertEqual(builtInMap["builtin_dsd64_spdif"]?.configuration.clockPolicy, .strictSACD44k1)
        XCTAssertEqual(builtInMap["builtin_dsd512_upnp_naa"]?.configuration.clockPolicy, .adaptiveDualGrid)

        let dualGridDACRates: [Double] = [44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000]
        let route96_256 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 96_000,
            configuration: defaultCfg,
            supportedDeviceSampleRates: dualGridDACRates
        )
        XCTAssertEqual(route96_256.effectiveMode, .sdmDoP)
        XCTAssertEqual(route96_256.baseGrid, .grid44k1)
        XCTAssertEqual(route96_256.dopCarrierRateHz, 705_600)
        XCTAssertTrue(route96_256.usesASRC)

        defaultCfg.dsdRate = .dsd128
        let route48_128 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 48_000,
            configuration: defaultCfg,
            supportedDeviceSampleRates: dualGridDACRates
        )
        XCTAssertEqual(route48_128.baseGrid, .grid44k1)
        XCTAssertEqual(route48_128.dopCarrierRateHz, 352_800)
        XCTAssertTrue(route48_128.usesASRC)

        // Verify .adaptiveDualGrid keeps local USB DoP strictly on SACD 44.1k (705.6 kHz), while UPnP Native DSD and explicit .forceDualGridDoP use 48k DSD grid
        defaultCfg.dsdRate = .dsd256
        defaultCfg.clockPolicy = .adaptiveDualGrid
        let route192_256_localDoP = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 192_000,
            configuration: defaultCfg,
            supportedDeviceSampleRates: dualGridDACRates,
            allowDSD512: false
        )
        XCTAssertEqual(route192_256_localDoP.effectiveMode, .sdmDoP)
        XCTAssertEqual(route192_256_localDoP.baseGrid, .grid44k1)
        XCTAssertEqual(route192_256_localDoP.targetModulatorRateHz, 11_289_600)
        XCTAssertEqual(route192_256_localDoP.dopCarrierRateHz, 705_600)
        XCTAssertTrue(route192_256_localDoP.usesASRC)

        defaultCfg.clockPolicy = .forceDualGridDoP
        let route192_256_native = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 192_000,
            configuration: defaultCfg,
            supportedDeviceSampleRates: dualGridDACRates
        )
        XCTAssertEqual(route192_256_native.effectiveMode, .sdmDoP)
        XCTAssertEqual(route192_256_native.baseGrid, .grid48k)
        XCTAssertEqual(route192_256_native.targetModulatorRateHz, 12_288_000)
        XCTAssertEqual(route192_256_native.dopCarrierRateHz, 768_000)
        XCTAssertFalse(route192_256_native.usesASRC, "192 kHz -> DSD256 in explicit forceDualGridDoP must run 64x integer synchronous 48k grid")

        // Verify 256-tap FP64 Cross-Grid ASRC (48 kHz -> DSD256 11.2896 MHz) unity treble flatness at 20 kHz & exact 235.2x speed ratio
        for phaseMode in [OversamplerPhaseMode.linearPhase, OversamplerPhaseMode.minimumPhase] {
            let oversampler = AccelerateAMXOversampler(phaseMode: phaseMode, tapsPerPhase: 128, maxInputFrames: 512)
            let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: 160 * 256 + 1024)
            var totalIn = 0
            var totalOut = 0
            var peak20kHz = 0.0
            for blk in 0..<12 {
                var inL = [Double](repeating: 0.0, count: 160)
                var inR = [Double](repeating: 0.0, count: 160)
                for i in 0..<160 {
                    let ph = 2.0 * Double.pi * 20_000.0 * Double(blk * 160 + i) / 48_000.0
                    inL[i] = 0.5 * sin(ph)
                    inR[i] = 0.5 * cos(ph)
                }
                let produced = inL.withUnsafeBufferPointer { il in
                    inR.withUnsafeBufferPointer { ir in
                        oversampler.oversampleStereoBlock(
                            inputL: il.baseAddress!,
                            inputR: ir.baseAddress!,
                            inputFrames: 160,
                            inputRateHz: 48_000,
                            targetRateHz: 11_289_600,
                            outputBuffer: outBuf
                        )
                    }
                }
                if blk >= 6 {
                    totalIn += 160
                    totalOut += produced
                    for k in 0..<produced {
                        peak20kHz = max(peak20kHz, abs(outBuf.left[k]))
                    }
                }
            }
            XCTAssertEqual(Double(totalOut) / Double(totalIn), 11_289_600.0 / 48_000.0, accuracy: 0.01, "48k -> DSD256 SACD ratio must equal exact 235.2x")
            XCTAssertEqual(peak20kHz, 0.5, accuracy: 0.008, "256-tap FP64 ASRC (\(phaseMode.rawValue)) must keep 20 kHz flat within ±0.14 dB (got \(peak20kHz))")
        }

        // 9b. HALDeviceManager ASBD -> HALPhysicalStreamFormat mapping for SMSL 0x4c (Non-Mixable 32-bit Int) vs 0x9 (Float32)
        let nonMixable32 = AudioStreamBasicDescription(
            mSampleRate: 705_600,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsNonMixable | kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let mappedNM32 = HALDeviceManager.mapASBDToHALStreamFormat(nonMixable32)
        XCTAssertEqual(mappedNM32.format, .signedInt32LE)
        XCTAssertEqual(mappedNM32.bitDepth, 32)
        XCTAssertTrue(mappedNM32.isInteger)

        let floatVirt = AudioStreamBasicDescription(
            mSampleRate: 705_600,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let mappedFloat = HALDeviceManager.mapASBDToHALStreamFormat(floatVirt)
        XCTAssertEqual(mappedFloat.format, .float32LE)
        XCTAssertFalse(mappedFloat.isInteger)

        // 9c. MusicKitManager.extractStations user-named personal station ("Admin’s Station" / "Станция Admin")
        let mockRecJSON = """
        {
          "data": [
            {
              "id": "group-stations",
              "attributes": { "title": { "stringForDisplay": "Станции для вас" } },
              "relationships": {
                "contents": {
                  "data": [
                    {
                      "id": "ra.987654321",
                      "type": "stations",
                      "attributes": { "name": "Admin’s Station" }
                    },
                    {
                      "id": "ra.q-discovery-1",
                      "type": "stations",
                      "attributes": { "name": "Станция открытий" }
                    }
                  ]
                }
              }
            }
          ]
        }
        """.data(using: .utf8)!
        let groups = MusicKitManager.parsePersonalRecommendations(data: mockRecJSON)
        let extracted = MusicKitManager.extractStations(from: groups)
        XCTAssertEqual(extracted.personal?.id, "ra.987654321")
        XCTAssertEqual(extracted.personal?.name, "Admin’s Station")
        XCTAssertEqual(extracted.discovery?.id, "ra.q-discovery-1")
    }

    // MARK: - 10. Live Physical Hardware Verification on SMSL PO100 PRO (Opt-in via AMR_LIVE_SMSL_VERIFY=1)

    func testLiveSMSLPO100ProHardwareDoP64_128_256() async throws {
        guard ProcessInfo.processInfo.environment["AMR_LIVE_SMSL_VERIFY"] == "1" else {
            return
        }

        let outputDevices = CoreAudioDeviceManager.shared.getOutputDevices()
        guard let smsl = outputDevices.first(where: { $0.name.uppercased().contains("SMSL") }) else {
            XCTFail("SMSL PO100 PRO ('SMSL USB AUDIO') is not connected via USB!")
            return
        }

        print("\n=== [LIVE HARDWARE TEST] Found physical DAC: '\(smsl.name)' (id=\(smsl.id), uid=\(smsl.uid)) ===")

        let halProbe = HALDeviceManager()
        let streams = halProbe.getOutputStreams(for: smsl.id)
        guard let primaryStream = streams.first else {
            XCTFail("No output stream on SMSL device \(smsl.id)")
            return
        }

        // Helper to feed continuous 1 kHz -60 dBFS stereo sine into captureRingBuffer while verifying CoreAudio registers
        let feedSineForDuration: (Int, Double) async throws -> Void = { inRateHz, durationSec in
            let framesPerTick = 2048
            let totalFrames = Int(Double(inRateHz) * durationSec)
            var sentFrames = 0
            var phase = 0.0
            let phaseInc = 2.0 * Double.pi * 997.0 / Double(inRateHz)
            var left = [Float](repeating: 0, count: framesPerTick)
            var right = [Float](repeating: 0, count: framesPerTick)

            let maxBufferedFrames = max(8192, inRateHz / 4)
            while sentFrames < totalFrames {
                if AudioEngineController.shared.captureRingBuffer.availableFramesToRead < maxBufferedFrames,
                   AudioEngineController.shared.captureRingBuffer.availableFramesToWrite >= framesPerTick * 2 {
                    for i in 0..<framesPerTick {
                        let s = Float(0.001 * sin(phase))
                        left[i] = s
                        right[i] = s
                        phase += phaseInc
                        if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
                    }
                    _ = left.withUnsafeBufferPointer { lPtr in
                        right.withUnsafeBufferPointer { rPtr in
                            AudioEngineController.shared.captureRingBuffer.writePlanar(
                                left: lPtr.baseAddress!,
                                right: rPtr.baseAddress!,
                                frames: framesPerTick
                            )
                        }
                    }
                    sentFrames += framesPerTick
                } else {
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
            }
        }

        let readHogPID: (AudioDeviceID) -> pid_t = { devID in
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyHogMode,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = -1
            var sz = UInt32(MemoryLayout<pid_t>.size)
            _ = AudioObjectGetPropertyData(devID, &addr, 0, nil, &sz, &pid)
            return pid
        }

        let testCases: [(dsd: DSDRateMultiplier, expectedCarrierHz: Double, inputRates: [Int])] = [
            (.dsd64, 176_400.0, [44_100]),
            (.dsd128, 352_800.0, [44_100, 48_000, 96_000]),
            (.dsd256, 705_600.0, [44_100, 96_000])
        ]

        do {
            for tc in testCases {
                let cfg = EngineConfiguration(
                    mode: .sdmDoP,
                    profile: .balanced,
                    dsdRate: tc.dsd,
                    clockPolicy: .strictSACD44k1,
                    oversamplerBackend: .accelerateAMX,
                    phaseMode: .minimumPhase,
                    trellisOrder: .m8,
                    isiRegularizerEnabled: true,
                    headroomDB: -3.5,
                    ispProtectionEnabled: true,
                    hogModeEnabled: true,
                    targetDeviceUID: nil // Test AUTO selection & anti-oscillation against BuiltInSpeakerDevice!
                )
                await AudioEngineController.shared.updateConfiguration(cfg, inputSampleRateHz: tc.inputRates.first)

                for (rateIdx, inRate) in tc.inputRates.enumerated() {
                    if rateIdx > 0 {
                        await AudioEngineController.shared.notifySourceSampleRateChanged(Double(inRate))
                    }
                    try await feedSineForDuration(inRate, 0.85)

                    let nominalHz = HALDeviceManager.nominalSampleRate(deviceID: smsl.id)
                    let hogPID = readHogPID(smsl.id)
                    let curPhys = halProbe.currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat)
                    let curVirt = halProbe.currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyVirtualFormat)
                    let tel = AudioEngineController.shared.latestTelemetrySnapshot()
                    let activeDevID = AudioEngineController.shared.activeHardwareOutputDeviceID

                    print(String(
                        format: "[LIVE SMSL CHECK] DSD%d (in=%dHz): activeDev=%u, nominal=%.0fHz, hogPID=%d (myPID=%d), physFlags=0x%x (%u-bit), virtFlags=0x%x (%u-bit), intMode=%d, underruns=%llu, cpu=%.1f%%, fill=%.1f%%",
                        tc.dsd.rawValue,
                        inRate,
                        activeDevID,
                        nominalHz,
                        hogPID,
                        getpid(),
                        curPhys?.mFormatFlags ?? 0,
                        curPhys?.mBitsPerChannel ?? 0,
                        curVirt?.mFormatFlags ?? 0,
                        curVirt?.mBitsPerChannel ?? 0,
                        tel.isIntegerModeActive ? 1 : 0,
                        tel.underrunCount,
                        tel.processingLoadPercent,
                        tel.ringBufferFillPercent
                    ))

                    XCTAssertEqual(activeDevID, smsl.id, "Active output device MUST stay pinned to SMSL PO100 PRO without oscillating to Built-in Speakers!")
                    XCTAssertEqual(nominalHz, tc.expectedCarrierHz, accuracy: 1.0, "SMSL NominalSampleRate must lock to \(tc.expectedCarrierHz) Hz")
                    XCTAssertEqual(hogPID, getpid(), "SMSL must remain exclusively hogged by our PID")
                    XCTAssertNotNil(curVirt)
                    if let v = curVirt {
                        XCTAssertNotEqual(v.mFormatFlags & kAudioFormatFlagIsNonMixable, 0, "VirtualFormat MUST be Non-Mixable (0x4c) so CoreAudio Float32 mixer is bypassed!")
                        XCTAssertNotEqual(v.mFormatFlags & kAudioFormatFlagIsSignedInteger, 0, "VirtualFormat MUST be Signed Integer!")
                        XCTAssertEqual(v.mFormatFlags & kAudioFormatFlagIsFloat, 0, "VirtualFormat MUST NOT be Float32!")
                    }
                    XCTAssertTrue(tel.isRunning)
                    XCTAssertTrue(tel.isHogModeActive)
                    XCTAssertTrue(tel.isIntegerModeActive)
                    XCTAssertEqual(tel.underrunCount, 0, "Zero ring-buffer underruns allowed during live DSD\(tc.dsd.rawValue) streaming!")
                }
            }
        } catch {
            await AudioEngineController.shared.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
            throw error
        }

        // Cleanly return to Bit-Perfect Passthrough and verify Hog Mode & Mixable Float32 are restored
        await AudioEngineController.shared.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
        let releasedHogPID = readHogPID(smsl.id)
        let restoredVirt = halProbe.currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyVirtualFormat)
        print(String(
            format: "[LIVE SMSL RELEASE] hogPID=%d, restoredVirtFlags=0x%x",
            releasedHogPID,
            restoredVirt?.mFormatFlags ?? 0
        ))
        XCTAssertNotEqual(releasedHogPID, getpid(), "Hog Mode must be cleanly released on passthrough stop")
    }

    // MARK: - 8. DSP Preset Manager Built-In & Custom CRUD Verification

    func testDSPPresetManagerBuiltInAndCustomCRUD() async {
        let mgr = DSPPresetManager.shared
        let initialCustomIDs = mgr.customPresets().map(\.id)
        defer {
            for p in mgr.customPresets() where !initialCustomIDs.contains(p.id) {
                mgr.deleteCustomPreset(id: p.id)
            }
        }

        // 1. Verify all 8 built-in presets (including UPnP Native DSD512) exist and cannot be deleted
        let builtIns = DSPPresetManager.builtInPresets
        XCTAssertEqual(builtIns.count, 8)
        XCTAssertTrue(builtIns.contains(where: { $0.id == "builtin_dsd512_upnp_naa" && $0.configuration.dsdRate == .dsd512 }))
        XCTAssertFalse(mgr.deleteCustomPreset(id: "builtin_dsd256_sacd"))
        XCTAssertFalse(mgr.deleteCustomPreset(id: "builtin_dsd512_upnp_naa"))
        XCTAssertFalse(mgr.deleteCustomPreset(id: "builtin_hq_nos_r2r20_minphase"))

        // 2. Verify hardware targetDeviceUID does not break preset matching and is preserved across applyPreset
        var pinnedCfg = EngineConfiguration(mode: .bitPerfectPassthrough)
        pinnedCfg.targetDeviceUID = "TEST-DAC-UID-999"
        await AudioEngineController.shared.updateConfiguration(pinnedCfg)

        let applied = await mgr.applyPreset(id: "builtin_hq_nos_r2r")
        XCTAssertNotNil(applied)
        let snapAfterApply = AudioEngineController.shared.currentConfigurationSnapshot()
        XCTAssertEqual(snapAfterApply.mode, .hqNOSPCM)
        XCTAssertEqual(snapAfterApply.nosDitherMode, .lns15)
        XCTAssertEqual(snapAfterApply.targetDeviceUID, "TEST-DAC-UID-999")
        XCTAssertEqual(mgr.matchingPreset(for: snapAfterApply)?.id, "builtin_hq_nos_r2r")

        // 3. Create, update, rename, and delete a custom preset
        var customCfg = EngineConfiguration(
            mode: .sdmDoP,
            profile: .superWide,
            dsdRate: .dsd128,
            clockPolicy: .adaptiveDualGrid,
            oversamplerBackend: .accelerateAMX,
            phaseMode: .minimumPhase,
            trellisOrder: .m16,
            isiRegularizerEnabled: true,
            headroomDB: -3.8
        )
        let saved = mgr.saveCustomPreset(name: "Мой R2R/DSD тест", configuration: customCfg)
        XCTAssertFalse(saved.isBuiltIn)
        XCTAssertNil(saved.configuration.targetDeviceUID)
        XCTAssertEqual(mgr.matchingPreset(for: customCfg)?.id, saved.id)

        // Manual tweak diverges from saved preset -> buildTelemetryPresetInfo reports unsaved_custom
        customCfg.headroomDB = -5.0
        let unsavedInfo = mgr.buildTelemetryPresetInfo(for: customCfg)
        XCTAssertEqual(unsavedInfo.activeID, DSPPresetManager.unsavedCustomPresetID)

        // Update existing custom preset with tweaked configuration
        let updated = mgr.saveCustomPreset(
            name: "Мой R2R/DSD тест",
            configuration: customCfg,
            updatingPresetID: saved.id
        )
        XCTAssertEqual(updated.id, saved.id)
        XCTAssertEqual(mgr.matchingPreset(for: customCfg)?.id, saved.id)

        // Rename & delete
        let renamed = mgr.renameCustomPreset(id: saved.id, newName: "Ночной DSD128")
        XCTAssertEqual(renamed?.name, "Ночной DSD128")
        XCTAssertTrue(mgr.deleteCustomPreset(id: saved.id))
        XCTAssertNil(mgr.preset(withID: saved.id))

        // Restore controller to passthrough
        await AudioEngineController.shared.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
    }

    // MARK: - 11. DSD256 Real-Time Apple M1 Budget & TV Mode Repeat-One Generation Guard

    func testDSD256RealtimeTileBudgetAndRepeatOneGenerationGuard() {
        // 11a. Verify stereo DSD256 512-frame tile (131,072 DSD bits/ch, 11.61 ms real-time budget)
        // runs well under 5.0 ms even for SuperWide M=16 (leaving >50% headroom on Apple M1 8GB).
        let tileSamples = 512 * 256
        let amp = pow(10.0, -3.5 / 20.0)
        var inL = [Double](repeating: 0.0, count: tileSamples)
        var inR = [Double](repeating: 0.0, count: tileSamples)
        for i in 0..<tileSamples {
            let ph = 2.0 * Double.pi * 1000.0 * Double(i) / 11_289_600.0
            inL[i] = amp * sin(ph)
            inR[i] = amp * cos(ph)
        }
        var outL = [UInt8](repeating: 0, count: tileSamples / 8)
        var outR = [UInt8](repeating: 0, count: tileSamples / 8)

        for (profile, order) in [
            (SDM7Profile.transient, TrellisOrder.m1),
            (SDM7Profile.balanced, TrellisOrder.m4),
            (SDM7Profile.balanced, TrellisOrder.m8),
            (SDM7Profile.superWide, TrellisOrder.m16)
        ] {
            let exec = ParallelStereoSDMExecutor(
                profile: profile,
                rate: .dsd256,
                grid: .grid44k1,
                trellisOrder: order,
                isiRegularizerEnabled: true
            )
            defer { exec.shutdown() }

            // Warmup 1 tile
            inL.withUnsafeBufferPointer { lp in
                inR.withUnsafeBufferPointer { rp in
                    outL.withUnsafeMutableBufferPointer { ol in
                        outR.withUnsafeMutableBufferPointer { orp in
                            exec.processStereoBlock(
                                leftSamples: lp.baseAddress!,
                                rightSamples: rp.baseAddress!,
                                sampleCount: tileSamples,
                                leftDSDOut: ol.baseAddress!,
                                rightDSDOut: orp.baseAddress!
                            )
                        }
                    }
                }
            }

            var minMs = Double.greatestFiniteMagnitude
            let isCI = (ProcessInfo.processInfo.environment["CI"] != nil)
            let runs = isCI ? 16 : 8
            for _ in 0..<runs {
                inL.withUnsafeBufferPointer { lp in
                    inR.withUnsafeBufferPointer { rp in
                        outL.withUnsafeMutableBufferPointer { ol in
                            outR.withUnsafeMutableBufferPointer { orp in
                                exec.processStereoBlock(
                                    leftSamples: lp.baseAddress!,
                                    rightSamples: rp.baseAddress!,
                                    sampleCount: tileSamples,
                                    leftDSDOut: ol.baseAddress!,
                                    rightDSDOut: orp.baseAddress!
                                )
                            }
                        }
                    }
                }
                minMs = min(minMs, exec.lastBlockComputeTimeMs)
            }
            print(String(
                format: "[BENCH DSD256 TILE 512f @ 11.29MHz (budget 11.61ms / 10.67ms @ 12.29MHz)] %@ | %@ -> min=%.3f ms (%.1f%% RT)",
                profile.displayName,
                order.displayName,
                minMs,
                (minMs / 11.61) * 100.0
            ))
            #if DEBUG
            // On virtualized 3-vCPU GitHub Actions Tart VMs under `swift test --parallel` (-Onone Debug),
            // 2-thread stereo M=16 (32-branch, L=20) shares vCPUs with 3 concurrent xctest workers (~12.1 ms vs 6.9 ms bare-metal).
            let maxAllowedMs = isCI ? ((order == .m16) ? 24.0 : 15.0) : 11.6
            #else
            let maxAllowedMs = (order == .m16) ? 7.5 : 5.5
            #endif
            XCTAssertLessThan(
                minMs,
                maxAllowedMs,
                "Stereo DSD256 512-frame tile (\(profile.displayName), \(order.displayName)) must stay < \(maxAllowedMs) ms (got \(String(format: "%.3f", minMs)) ms)"
            )
            XCTAssertLessThanOrEqual(exec.maxObservedIntegratorPeak, 1.38)
            XCTAssertEqual(exec.modulatorL.tracebackDepth, 20, "Default Trellis Viterbi traceback window L must be 20 DSD clocks")
        }

        // 11a-gov. Verify zero-click Apple M1 ring-cushion governor (M=16 <-> M=8 hysteresis + 3-dip latch):
        let govExec = ParallelStereoSDMExecutor(
            profile: .superWide,
            rate: .dsd256,
            grid: .grid48k,
            trellisOrder: .m16,
            isiRegularizerEnabled: true
        )
        defer { govExec.shutdown() }
        XCTAssertFalse(govExec.isAdaptiveTrellisGovernorActive)
        XCTAssertEqual(govExec.modulatorL.trellisOrder, .m16)
        XCTAssertEqual(govExec.modulatorR.trellisOrder, .m16)

        // Above 35%: stays at M=16 (32 branches)
        govExec.updateRingBufferFillPressure(fillPercentage: 48.0)
        XCTAssertFalse(govExec.isAdaptiveTrellisGovernorActive)
        XCTAssertEqual(govExec.modulatorL.trellisOrder, .m16)

        // Dip #1 (< 35%) -> seamless step-down to M=8 (16 branches, L=20), recovery (>= 62%) -> back to M=16
        XCTAssertEqual(TrellisOrder.m1.radix4BranchCount, 4)
        XCTAssertEqual(TrellisOrder.m4.radix4BranchCount, 8)
        XCTAssertEqual(TrellisOrder.m8.radix4BranchCount, 16)
        XCTAssertEqual(TrellisOrder.m16.radix4BranchCount, 32)
        XCTAssertEqual(govExec.activeBranchCount, 32)
        XCTAssertEqual(govExec.configuredBranchCount, 32)

        govExec.updateRingBufferFillPressure(fillPercentage: 31.0)
        XCTAssertTrue(govExec.isAdaptiveTrellisGovernorActive)
        XCTAssertEqual(govExec.modulatorL.trellisOrder, .m8)
        XCTAssertEqual(govExec.modulatorR.trellisOrder, .m8)
        XCTAssertEqual(govExec.activeBranchCount, 16)
        XCTAssertEqual(govExec.configuredBranchCount, 32)
        govExec.updateRingBufferFillPressure(fillPercentage: 55.0) // hysteresis band: stays M=8
        XCTAssertTrue(govExec.isAdaptiveTrellisGovernorActive)
        govExec.updateRingBufferFillPressure(fillPercentage: 65.0) // >= 62%: restores M=16
        XCTAssertFalse(govExec.isAdaptiveTrellisGovernorActive)
        XCTAssertEqual(govExec.modulatorL.trellisOrder, .m16)
        XCTAssertEqual(govExec.activeBranchCount, 32)

        // Dip #2 & recovery
        govExec.updateRingBufferFillPressure(fillPercentage: 28.0)
        XCTAssertTrue(govExec.isAdaptiveTrellisGovernorActive)
        govExec.updateRingBufferFillPressure(fillPercentage: 70.0)
        XCTAssertFalse(govExec.isAdaptiveTrellisGovernorActive)

        // Dip #3 latches smoothly at M=8 to eliminate CPU sawtooth on base M1 until next configuration reset
        govExec.updateRingBufferFillPressure(fillPercentage: 25.0)
        XCTAssertTrue(govExec.isAdaptiveTrellisGovernorActive)
        govExec.updateRingBufferFillPressure(fillPercentage: 85.0)
        XCTAssertTrue(govExec.isAdaptiveTrellisGovernorActive)
        XCTAssertEqual(govExec.modulatorL.trellisOrder, .m8)
        XCTAssertEqual(govExec.activeBranchCount, 16)

        // Reconfiguration resets latch back to M=16
        govExec.updateConfiguration(
            profile: .superWide,
            rate: .dsd256,
            grid: .grid44k1,
            trellisOrder: .m16,
            isiRegularizerEnabled: true,
            resetStates: true
        )
        XCTAssertFalse(govExec.isAdaptiveTrellisGovernorActive)
        XCTAssertEqual(govExec.modulatorL.trellisOrder, .m16)
        XCTAssertEqual(govExec.activeBranchCount, 32)

        // Verify PWA Signal Path telemetry payloads expose live branch counts:
        let dspDict = WebSocketServer.buildDSPSettingsDictionary()
        XCTAssertNotNil(dspDict["trellis_branches"] as? Int)
        XCTAssertNotNil(dspDict["configured_trellis_branches"] as? Int)
        XCTAssertNotNil(dspDict["trellis_governor_active"] as? Bool)
        let sampleStatus = PlayerStatus(
            dspMode: "sdm_dop",
            dspTrellisOrder: 8,
            dspTrellisBranches: 16,
            dspConfiguredTrellisBranches: 32,
            dspTrellisGovernorActive: true
        )
        if let encodedStatus = try? JSONEncoder().encode(sampleStatus),
           let jsonObj = (try? JSONSerialization.jsonObject(with: encodedStatus)) as? [String: Any] {
            XCTAssertEqual(jsonObj["dsp_trellis_order"] as? Int, 8)
            XCTAssertEqual(jsonObj["dsp_trellis_branches"] as? Int, 16)
            XCTAssertEqual(jsonObj["dsp_configured_trellis_branches"] as? Int, 32)
            XCTAssertEqual(jsonObj["dsp_trellis_governor_active"] as? Bool, true)
        } else {
            XCTFail("Failed to encode PlayerStatus live Trellis branch telemetry")
        }

        // 11b. Verify rapid TV Mode Repeat-One cycling (off -> all -> one) monotonically advances repeatCommandGeneration and pins 'one'.
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.repeatMode = "off"
        }
        let g0 = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.repeatCommandGeneration }
        XCTAssertTrue(PlaybackTransportController.shared.setRepeat(mode: "all"))
        let g1 = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.repeatCommandGeneration }
        XCTAssertTrue(PlaybackTransportController.shared.setRepeat(mode: "one"))
        let (g2, finalMode) = PlaybackStateStore.shared.withLock {
            (PlaybackStateStore.shared.repeatCommandGeneration, PlaybackStateStore.shared.repeatMode)
        }
        XCTAssertEqual(g1, g0 &+ 1)
        XCTAssertEqual(g2, g1 &+ 1)
        XCTAssertEqual(finalMode, "one")

        _ = PlaybackTransportController.shared.setRepeat(mode: "off")
    }

    // MARK: - 12. Silent Standby Zero-CPU/Zero-GPU Gate, Instant Wakeup & DoP Marker Continuity

    func testSilentStandbyZeroLossWakeupAndDoPMarkerContinuity() {
        let controller = AudioEngineController.shared
        let savedState = controller.withStateLock {
            (controller._isPipelineActive, controller._cachedConfig, controller._isLocalFilePlaybackActive)
        }
        defer {
            controller.setSilentStandby(false)
            controller.captureRingBuffer.reset()
            controller.withStateLock {
                controller._isPipelineActive = savedState.0
                controller._cachedConfig = savedState.1
                controller._isLocalFilePlaybackActive = savedState.2
            }
        }

        controller.captureRingBuffer.reset()
        controller.withStateLock {
            controller._isPipelineActive = true
            controller._isLocalFilePlaybackActive = false
            controller._cachedConfig = EngineConfiguration(mode: .hqNOSPCM)
        }

        // Enter simulated Silent Standby
        controller.setSilentStandby(true)
        XCTAssertTrue(controller.isInSilentStandby)

        // 1. Pure-zero blocks from Process Tap must be dropped in O(1) without waking captureRingBuffer
        let zeros = [Float](repeating: 0.0, count: 512)
        zeros.withUnsafeBufferPointer { zp in
            controller.feedPlanarFloat32FromTap(left: zp.baseAddress!, right: zp.baseAddress!, frames: 512, peakAbs: 0.0)
        }
        XCTAssertEqual(controller.captureRingBuffer.availableFramesToRead, 0)
        XCTAssertTrue(controller.isInSilentStandby)

        // 2. First non-zero audio block must immediately clear Silent Standby and preserve sample 0 without drop
        var signalL = [Float](repeating: 0.0, count: 512)
        var signalR = [Float](repeating: 0.0, count: 512)
        signalL[0] = 0.25
        signalR[0] = -0.25
        signalL[511] = 0.50
        signalR[511] = -0.50
        signalL.withUnsafeBufferPointer { lp in
            signalR.withUnsafeBufferPointer { rp in
                controller.feedPlanarFloat32FromTap(left: lp.baseAddress!, right: rp.baseAddress!, frames: 512, peakAbs: 0.50)
            }
        }
        XCTAssertFalse(controller.isInSilentStandby, "Non-zero block must clear Silent Standby immediately")
        XCTAssertEqual(controller.captureRingBuffer.availableFramesToRead, 512, "Zero samples may be dropped on wakeup")

        var readL = [Float](repeating: 0.0, count: 512)
        var readR = [Float](repeating: 0.0, count: 512)
        let gotFrames = readL.withUnsafeMutableBufferPointer { ol in
            readR.withUnsafeMutableBufferPointer { orp in
                controller.captureRingBuffer.readPlanar(intoLeft: ol.baseAddress!, intoRight: orp.baseAddress!, maxFrames: 512)
            }
        }
        XCTAssertEqual(gotFrames, 512)
        XCTAssertEqual(readL[0], 0.25, accuracy: 1e-6)
        XCTAssertEqual(readR[0], -0.25, accuracy: 1e-6)
        XCTAssertEqual(readL[511], 0.50, accuracy: 1e-6)
        XCTAssertEqual(readR[511], -0.50, accuracy: 1e-6)

        // 3. Verify unbroken DoP 0x05 / 0xFA marker alternation across Active -> Silent Standby -> Active transitions
        var dopState = DoPPackerState()
        let activeDSD = [UInt8](repeating: 0x96, count: 66) // 33 odd frames (flips marker parity!)
        var wordsA = [Int32](repeating: 0, count: 66)
        var wordsSilence = [Int32](repeating: 0, count: 70) // 35 odd standby frames
        var wordsB = [Int32](repeating: 0, count: 66)

        activeDSD.withUnsafeBufferPointer { src in
            wordsA.withUnsafeMutableBufferPointer { out in
                DoPPackerState.packStereoDSDBytesToDoP32(
                    state: &dopState,
                    dsdLeftBytes: src.baseAddress!,
                    dsdRightBytes: src.baseAddress!,
                    dopFrameCount: 33,
                    interleavedOutput: out.baseAddress!
                )
            }
            wordsSilence.withUnsafeMutableBufferPointer { out in
                DoPPackerState.fillSilenceStereo32(
                    state: &dopState,
                    interleavedOutput: out.baseAddress!,
                    frameCount: 35
                )
            }
            wordsB.withUnsafeMutableBufferPointer { out in
                DoPPackerState.packStereoDSDBytesToDoP32(
                    state: &dopState,
                    dsdLeftBytes: src.baseAddress!,
                    dsdRightBytes: src.baseAddress!,
                    dopFrameCount: 33,
                    interleavedOutput: out.baseAddress!
                )
            }
        }

        let stream = wordsA + wordsSilence + wordsB
        let totalDoPFrames = stream.count / 2
        for f in 0..<totalDoPFrames {
            let expectedMarker: UInt32 = (f % 2 == 0) ? 0x05 : 0xFA
            let mL = UInt32(bitPattern: stream[f * 2]) >> 24
            let mR = UInt32(bitPattern: stream[f * 2 + 1]) >> 24
            XCTAssertEqual(mL, expectedMarker, "Broken DoP marker L at frame \(f)")
            XCTAssertEqual(mR, expectedMarker, "Broken DoP marker R at frame \(f)")
        }
    }

    // MARK: - 13. Cross-Architecture C Radix-4 SIMD Verification (ARM64 NEON + Intel x86_64 AVX2/FMA & SSE4.2)

    func testCrossArchSIMDModulatorISADispatchAndSNR() {
        defer { amr_sdm7_x86_force_isa_for_testing(0) }
        amr_sdm7_x86_force_isa_for_testing(0)

        let autoISA = amr_sdm7_active_simd_isa()
        #if arch(arm64)
        XCTAssertEqual(autoISA, 1, "ARM64 must dispatch to NEON Radix-4 C kernels")
        let isaLevelsToTest: [Int32] = [0]
        #elseif arch(x86_64)
        XCTAssertGreaterThanOrEqual(autoISA, 2, "x86_64 must dispatch to SSE4.2 (2) or AVX2+FMA (3) Radix-4 C kernels")
        amr_sdm7_x86_force_isa_for_testing(3)
        let maxSupportedISA = amr_sdm7_active_simd_isa()
        amr_sdm7_x86_force_isa_for_testing(0)
        let isaLevelsToTest: [Int32] = (maxSupportedISA >= 3) ? [2, 3] : [2]
        #else
        let isaLevelsToTest: [Int32] = [0]
        #endif

        let log2N = 17
        let nFFT = 1 << log2N // 131_072
        let warmup = 4096
        let totalSamples = warmup + nFFT
        let fsDSD = Double(BaseClockGrid.grid44k1.rawValue * 256)
        let coherentFreqHz = 16.0 * fsDSD / Double(nFFT)
        let amp = pow(10.0, -3.5 / 20.0)

        var input = [Double](repeating: 0.0, count: totalSamples)
        let phaseInc = 2.0 * Double.pi * coherentFreqHz / fsDSD
        for n in 0..<totalSamples {
            input[n] = amp * sin(phaseInc * Double(n))
        }

        // Also prepare a hot -0.5 dBFS transient burst to exercise soft-ceiling & overload lanes
        var hotBurst = [Double](repeating: 0.0, count: 8192)
        let hotAmp = pow(10.0, -0.5 / 20.0)
        for n in 0..<hotBurst.count {
            hotBurst[n] = hotAmp * sin(2.0 * Double.pi * 3500.0 * Double(n) / fsDSD)
        }

        let configs: [(SDM7Profile, TrellisOrder)] = [
            (.transient, .m1),      // M=1 kernel (amr_sdm7_radix4_m1_* ->  4 Radix-4 trajectories)
            (.balanced, .m4),       // M=2 kernel (amr_sdm7_radix4_m2_* ->  8 Radix-4 trajectories, L=20)
            (.balanced, .m8),       // M=4 kernel (amr_sdm7_radix4_m4_* -> 16 Radix-4 trajectories, L=20)
            (.superWide, .m16)      // M=8 kernel (amr_sdm7_radix4_m8_* -> 32 Radix-4 trajectories, L=20)
        ]

        for level in isaLevelsToTest {
            amr_sdm7_x86_force_isa_for_testing(level)
            if level > 0 {
                XCTAssertEqual(amr_sdm7_active_simd_isa(), level)
            }

            for (profile, order) in configs {
                var mod = TrellisViterbiModulator(
                    profile: profile,
                    rate: .dsd256,
                    grid: .grid44k1,
                    trellisOrder: order,
                    tracebackDepth: 20,
                    isiRegularizerEnabled: true,
                    ditherAmplitude: 1.0e-7,
                    channelSeed: 0x0DDC0FFEE1234567
                )
                var outBytes = [UInt8](repeating: 0, count: totalSamples / 8)
                input.withUnsafeBufferPointer { inPtr in
                    outBytes.withUnsafeMutableBufferPointer { outPtr in
                        mod.processBlockToDSDBytes(
                            inputSamples: inPtr.baseAddress!,
                            sampleCount: totalSamples,
                            lookaheadSample: 0.0,
                            dsdOutputBytes: outPtr.baseAddress!
                        )
                    }
                }

                var bits = [Double](repeating: 0.0, count: totalSamples)
                for bIdx in 0..<outBytes.count {
                    let byte = outBytes[bIdx]
                    let base = bIdx &<< 3
                    for bit in 0..<8 {
                        bits[base + bit] = ((byte & (0x80 >> bit)) != 0) ? 1.0 : -1.0
                    }
                }

                let spec = measureClosedLoopSpectrum(bits: bits, fsDSD: fsDSD, log2N: log2N)
                print(String(
                    format: "[SDM7 FFT L=20] %@ | %@ -> SNR=%.2f dB, THD=%.2f dBc",
                    profile.displayName,
                    order.displayName,
                    spec.snrDB,
                    spec.thdDB
                ))
                XCTAssertGreaterThan(
                    spec.snrDB,
                    152.0,
                    "ISA=\(amr_sdm7_active_simd_isa()) (\(profile.displayName), \(order.displayName)) SNR must exceed 152 dB (got \(String(format: "%.1f", spec.snrDB)) dB)"
                )
                XCTAssertLessThan(
                    spec.thdDB,
                    -155.0,
                    "ISA=\(amr_sdm7_active_simd_isa()) (\(profile.displayName), \(order.displayName)) THD must be below -155 dBc (got \(String(format: "%.1f", spec.thdDB)) dBc)"
                )

                var hotOut = [UInt8](repeating: 0, count: hotBurst.count / 8)
                hotBurst.withUnsafeBufferPointer { inPtr in
                    hotOut.withUnsafeMutableBufferPointer { outPtr in
                        mod.processBlockToDSDBytes(
                            inputSamples: inPtr.baseAddress!,
                            sampleCount: hotBurst.count,
                            lookaheadSample: 0.0,
                            dsdOutputBytes: outPtr.baseAddress!
                        )
                    }
                }
                XCTAssertLessThanOrEqual(
                    mod.peakIntegratorAmplitude,
                    1.38,
                    "ISA=\(amr_sdm7_active_simd_isa()) (\(profile.displayName), \(order.displayName)) overload peak must stay bounded <= 1.38"
                )
            }
        }
    }

    // MARK: - Item 6: Zero-ASRC Adaptive Dual-Grid on Partial-48k DACs, SIMD4 Catmull-Rom ISP & Metal Cushion Hysteresis

    func testAdaptiveDualGridZeroASRCOnPartial48kDACSIMD4TruePeakAndMetalCushionHysteresis() {
        // 6a. USB DAC supporting DSD256 @ 705.6k (44.1k grid) and DSD128 @ 384k (48k grid) WITHOUT 768k:
        //     under explicit .forceDualGridDoP, 96 kHz tracks stay on synchronous .grid48k (DSD128 @ 384 kHz, usesASRC = false),
        //     whereas under default .adaptiveDualGrid over USB DoP they safely use SACD 44.1k (DSD256 @ 705.6 kHz, usesASRC = true).
        var cfg = EngineConfiguration(mode: .sdmDoP, dsdRate: .dsd256)
        cfg.clockPolicy = .forceDualGridDoP
        let partial48kDACRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600]

        let route96 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 96_000,
            configuration: cfg,
            supportedDeviceSampleRates: partial48kDACRates
        )
        XCTAssertEqual(route96.effectiveMode, .sdmDoP)
        XCTAssertEqual(route96.baseGrid, .grid48k)
        XCTAssertEqual(route96.dsdMultiplier, .dsd128)
        XCTAssertEqual(route96.dopCarrierRateHz, 384_000)
        XCTAssertFalse(route96.usesASRC, "Partial-48k DAC supporting 384 kHz DoP under forceDualGridDoP must run synchronous 48k DSD128 without fractional ASRC")

        let route88 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 88_200,
            configuration: cfg,
            supportedDeviceSampleRates: partial48kDACRates
        )
        XCTAssertEqual(route88.baseGrid, .grid44k1)
        XCTAssertEqual(route88.dsdMultiplier, .dsd256)
        XCTAssertEqual(route88.dopCarrierRateHz, 705_600)
        XCTAssertFalse(route88.usesASRC)

        // 6b. SIMD4 Catmull-Rom True Peak 4x exactness against reference scalar polynomial (< 1e-14 FP64 identity)
        var rng: UInt64 = 0xCAFE_BABE_1234_5678
        let nextRand: () -> Double = {
            rng ^= rng >> 12
            rng ^= rng << 25
            rng ^= rng >> 27
            return (Double((rng &* 0x2545_F491_4F6C_DD1D) >> 11) / Double(1 << 53)) * 2.0 - 1.0
        }
        for _ in 0..<500 {
            let x0 = nextRand(), x1 = nextRand(), x2 = nextRand(), x3 = nextRand()
            let a0 = -0.5 * x0 + 1.5 * x1 - 1.5 * x2 + 0.5 * x3
            let a1 = x0 - 2.5 * x1 + 2.0 * x2 - 0.5 * x3
            let a2 = -0.5 * x0 + 0.5 * x2
            let a3 = x1
            let p25 = ((a0 * 0.25 + a1) * 0.25 + a2) * 0.25 + a3
            let p50 = ((a0 * 0.50 + a1) * 0.50 + a2) * 0.50 + a3
            let p75 = ((a0 * 0.75 + a1) * 0.75 + a2) * 0.75 + a3
            let refPeak = max(max(abs(x1), abs(x2)), max(abs(p25), max(abs(p50), abs(p75))))
            let simdPeak = HeadroomISPProcessor.estimateTruePeak4x(x0: x0, x1: x1, x2: x2, x3: x3)
            XCTAssertEqual(simdPeak, refPeak, accuracy: 1.0e-14)
        }

        // 6c. MetalOverlapSaveOversampler hysteretic low-cushion AMX offload & delay-line continuity
        let metalOS = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 128, maxInputFrames: 512)
        XCTAssertFalse(metalOS.isOffloadingToAMXUnderCushionPressure)

        metalOS.updateRingBufferFillPressure(fillPercentage: 15.0)
        XCTAssertTrue(metalOS.isOffloadingToAMXUnderCushionPressure, "Below 18% cushion must offload Stage 1 to low-latency AMX CPU")

        metalOS.updateRingBufferFillPressure(fillPercentage: 25.0)
        XCTAssertTrue(metalOS.isOffloadingToAMXUnderCushionPressure, "Hysteresis band (18%..32%) must prevent rapid GPU/CPU toggling")

        metalOS.updateRingBufferFillPressure(fillPercentage: 36.0)
        XCTAssertFalse(metalOS.isOffloadingToAMXUnderCushionPressure, "Above 32% cushion must return to Metal GPU")

        let frames = 256
        var inL = [Double](repeating: 0, count: frames)
        var inR = [Double](repeating: 0, count: frames)
        let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: frames * 16 + 64)

        for block in 0..<4 {
            for i in 0..<frames {
                let ph = Double(block * frames + i) * 0.05
                inL[i] = sin(ph) * 0.5
                inR[i] = cos(ph) * 0.5
            }
            // Toggle pressure mid-stream across blocks 0 -> 1 -> 2 -> 3
            metalOS.updateRingBufferFillPressure(fillPercentage: (block == 1 || block == 2) ? 12.0 : 50.0)
            let produced = inL.withUnsafeBufferPointer { lPtr in
                inR.withUnsafeBufferPointer { rPtr in
                    metalOS.oversampleStereoBlock(
                        inputL: lPtr.baseAddress!,
                        inputR: rPtr.baseAddress!,
                        inputFrames: frames,
                        inputRateHz: 44_100,
                        targetRateHz: 352_800,
                        outputBuffer: outBuf
                    )
                }
            }
            XCTAssertEqual(produced, frames * 8)
            for k in 0..<produced {
                XCTAssertTrue(outBuf.left[k].isFinite && abs(outBuf.left[k]) < 1.0)
                XCTAssertTrue(outBuf.right[k].isFinite && abs(outBuf.right[k]) < 1.0)
            }
        }
    }

    func testHardwareSIMDProfileMorphingSortedM16SurvivorsAndMidByteTransientGuard() {
        var mod = TrellisViterbiModulator(
            profile: .transient,
            rate: .dsd256,
            grid: .grid44k1,
            trellisOrder: .m16,
            isiRegularizerEnabled: true
        )

        // 1. No-op transition to identical profile must NOT arm a 5 ms transition ramp
        mod.transitionToProfile(.transient, rate: .dsd256, grid: .grid44k1, crossfadeDurationSeconds: 0.005)
        XCTAssertEqual(mod.transitionSamplesRemaining, 0, "Identical NTF profile must skip 5 ms morphing")

        // 2. Live 5 ms profile morphing (.transient -> .superWide) at DSD256 M=16 (32 branches)
        // must execute via hardware-SIMD 128-sample sub-blocks within the real-time budget
        let dsdSamples = 512 * 16 // 8,192 DSD samples = 1,024 DSD bytes (one 512-frame DoP tile)
        var input = [Double](repeating: 0.0, count: dsdSamples)
        var outBytes = [UInt8](repeating: 0xAA, count: dsdSamples / 8)
        let twoPiF = 2.0 * Double.pi * 1_000.0 / 11_289_600.0
        for i in 0..<dsdSamples {
            input[i] = 0.5 * sin(Double(i) * twoPiF)
        }

        // Prime steady-state M=16 survivor bank (8 Radix-4 survivor slots = 32 branches)
        let nextSample0 = 0.5 * sin(Double(dsdSamples) * twoPiF)
        input.withUnsafeBufferPointer { inPtr in
            outBytes.withUnsafeMutableBufferPointer { outPtr in
                mod.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: dsdSamples,
                    lookaheadSample: nextSample0,
                    dsdOutputBytes: outPtr.baseAddress!
                )
            }
        }
        XCTAssertEqual(mod.activeSurvivorCount, 8)

        // Verify exported M=16 survivors have zero-centered normalized stage costs (min == 0, all >= 0 & finite)
        // and seamless M=16 -> M=8 -> M=16 governor survivor-bank continuity on Top-4 Lyapunov-sorted slots:
        var minStageCost = Double.greatestFiniteMagnitude
        for idx in 0..<mod.activeSurvivorCount {
            let c = mod.survivors[idx].cost
            XCTAssertTrue(c.isFinite && c >= 0.0, "Survivor slot \(idx) cost must be finite and non-negative")
            minStageCost = min(minStageCost, c)
        }
        XCTAssertEqual(minStageCost, 0.0, accuracy: 1.0e-12, "Active survivor bank must normalize minimum stage cost to 0.0")

        mod.trellisOrder = .m8
        input.withUnsafeBufferPointer { inPtr in
            outBytes.withUnsafeMutableBufferPointer { outPtr in
                mod.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: 128,
                    lookaheadSample: input[128],
                    dsdOutputBytes: outPtr.baseAddress!
                )
            }
        }
        XCTAssertEqual(mod.activeSurvivorCount, 4, "M=16 -> M=8 governor step-down must retain Top-4 Radix-4 survivor slots")
        mod.trellisOrder = .m16
        input.withUnsafeBufferPointer { inPtr in
            outBytes.withUnsafeMutableBufferPointer { outPtr in
                mod.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress! + 128,
                    sampleCount: 128,
                    lookaheadSample: input[256],
                    dsdOutputBytes: outPtr.baseAddress!
                )
            }
        }
        XCTAssertEqual(mod.activeSurvivorCount, 8, "M=8 -> M=16 governor step-up must re-expand to 8 Radix-4 survivor slots")

        // Trigger 5 ms live morphing (~56,448 DSD256 samples across ~7 tiles) and benchmark SIMD sub-block speed
        mod.transitionToProfile(.superWide, rate: .dsd256, grid: .grid44k1, crossfadeDurationSeconds: 0.005)
        XCTAssertGreaterThan(mod.transitionSamplesRemaining, 50_000)

        var minMorphTileMs = Double.greatestFiniteMagnitude
        for tileIdx in 0..<8 {
            for i in 0..<dsdSamples {
                let sampleIndex = (tileIdx + 1) * dsdSamples + i
                input[i] = 0.5 * sin(Double(sampleIndex) * twoPiF)
            }
            let lookahead = 0.5 * sin(Double((tileIdx + 2) * dsdSamples) * twoPiF)
            let t0 = DispatchTime.now().uptimeNanoseconds
            input.withUnsafeBufferPointer { inPtr in
                outBytes.withUnsafeMutableBufferPointer { outPtr in
                    mod.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: dsdSamples,
                        lookaheadSample: lookahead,
                        dsdOutputBytes: outPtr.baseAddress!
                    )
                }
            }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) * 1.0e-6
            if tileIdx < 6 {
                minMorphTileMs = min(minMorphTileMs, elapsedMs)
            }
            XCTAssertLessThanOrEqual(mod.activeSurvivorCount, 8, "Radix-4 survivor count must never exceed 8 during morphing")
            XCTAssertLessThanOrEqual(mod.peakIntegratorAmplitude, 1.38)
        }
        XCTAssertEqual(mod.transitionSamplesRemaining, 0, "5 ms profile transition must complete cleanly within 8 DSD256 tiles")
        XCTAssertLessThan(
            minMorphTileMs,
            11.6,
            "Single-channel SIMD profile morphing tile must finish well under the 11.61 ms RT budget (got \(String(format: "%.3f", minMorphTileMs)) ms)"
        )

        // 3. Mid-byte 0 dBFS transient step (quiet -> +0.96 starting at bit 3 inside a byte) must stay bounded
        var stepInput = [Double](repeating: 0.0, count: 1024)
        for i in 0..<1024 {
            let bitInByte = i & 7
            stepInput[i] = (bitInByte < 3) ? 0.0 : (((i >> 3) & 1) == 0 ? 0.96 : -0.96)
        }
        var stepOut = [UInt8](repeating: 0xAA, count: 128)
        stepInput.withUnsafeBufferPointer { inPtr in
            stepOut.withUnsafeMutableBufferPointer { outPtr in
                mod.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: 1024,
                    lookaheadSample: 0.0,
                    dsdOutputBytes: outPtr.baseAddress!
                )
            }
        }
        XCTAssertLessThanOrEqual(mod.peakIntegratorAmplitude, 1.38)
        for s in 0..<mod.activeSurvivorCount {
            XCTAssertTrue(mod.survivors[s].cost.isFinite)
        }
    }

    // MARK: - 17. HQ NOS PCM Ultra Pipeline: 20/24-Bit R2R Guard, Gerzon-Craven LNS15/NS9 (-48 dB), 64k/262k FP64 UPOLS, 0% Pre-Ring Stage 2A & ZOH sinc^-1

    func testHQNOSPCMUltraPipelineGerzonCravenLNS15UPOLS262kAndZOH() {
        // 17a. USB Audio Class 2.0 32-bit S32_LE truncation guard & MSB-aligned 20-bit / 24-bit word packing
        XCTAssertEqual(NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: .lns15, negotiatedHardwareBits: 32), 24)
        XCTAssertEqual(NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: .tpdf, negotiatedHardwareBits: 32), 24)
        XCTAssertEqual(NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: .lns15R2R20, negotiatedHardwareBits: 32), 20)
        XCTAssertEqual(NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: .ns9R2R20, negotiatedHardwareBits: 32), 20)
        XCTAssertEqual(NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: .lns15R2R20, negotiatedHardwareBits: 16), 16)

        // 17b. Closed-loop time-domain FFT verification of Gerzon-Craven LNS15 (-48 dB) & NS9 (-38 dB) @ 705.6 kHz
        let fsNos = 705_600.0
        let warmupN = 4096
        let fftN = 65_536
        let totalN = warmupN + fftN
        let log2FFT = vDSP_Length(16)
        guard let fftSetup = vDSP_create_fftsetupD(log2FFT, FFTRadix(kFFTRadix2)) else {
            XCTFail("Failed to create vDSP FFTSetupD(16)")
            return
        }
        defer { vDSP_destroy_fftsetupD(fftSetup) }

        let sigBin = 93 // ~1001.3 Hz coherent bin
        let sigFreq = Double(sigBin) * fsNos / Double(fftN)
        let amp60 = pow(10.0, -60.0 / 20.0)
        var inLeft = [Double](repeating: 0.0, count: totalN)
        var inRight = [Double](repeating: 0.0, count: totalN)
        for n in 0..<totalN {
            let ph = 2.0 * Double.pi * sigFreq * Double(n) / fsNos
            inLeft[n] = amp60 * sin(ph)
            inRight[n] = amp60 * cos(ph)
        }

        func measureClosedLoopNoisePowerAndMask(mode: NOSPCMDitherMode, bits: Int) -> (inBandNoisePower: Double, maskOR: UInt32) {
            var qL = NOSPCMDitherQuantizer(mode: mode, targetBits: bits, sampleRateHz: 705_600, seed: 0x1234_5678_9ABC_DEF0)
            var qR = NOSPCMDitherQuantizer(mode: mode, targetBits: bits, sampleRateHz: 705_600, seed: 0x0FED_CBA9_8765_4321)
            var outWords = [Int32](repeating: 0, count: totalN * 2)
            inLeft.withUnsafeBufferPointer { lPtr in
                inRight.withUnsafeBufferPointer { rPtr in
                    outWords.withUnsafeMutableBufferPointer { oPtr in
                        NOSPCMDitherQuantizer.quantizeStereoBlock(
                            left: lPtr.baseAddress!,
                            right: rPtr.baseAddress!,
                            frameCount: totalN,
                            quantizerL: &qL,
                            quantizerR: &qR,
                            interleavedOut: oPtr.baseAddress!
                        )
                    }
                }
            }

            let lsbMask: UInt32 = (bits == 20) ? 0x0000_0FFF : 0x0000_00FF
            var maskAcc: UInt32 = 0
            var errWindowed = [Double](repeating: 0.0, count: fftN)
            let invFullScale32 = 1.0 / 2_147_483_648.0
            for k in 0..<fftN {
                let rawWord = outWords[(warmupN + k) * 2]
                maskAcc |= (UInt32(bitPattern: rawWord) & lsbMask)
                let recon = Double(rawWord) * invFullScale32
                let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(k) / Double(fftN)))
                errWindowed[k] = (recon - inLeft[warmupN + k]) * hann
            }

            var re = [Double](repeating: 0.0, count: fftN / 2)
            var im = [Double](repeating: 0.0, count: fftN / 2)
            re.withUnsafeMutableBufferPointer { rBuf in
                im.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    errWindowed.withUnsafeBufferPointer { eBuf in
                        eBuf.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: fftN / 2) { cPtr in
                            vDSP_ctozD(cPtr, 2, &split, 1, vDSP_Length(fftN / 2))
                        }
                    }
                    vDSP_fft_zripD(fftSetup, &split, 1, log2FFT, FFTDirection(kFFTDirection_Forward))
                }
            }

            let minBin = max(2, Int(ceil(20.0 * Double(fftN) / fsNos)))
            let maxBin = Int(floor(20_000.0 * Double(fftN) / fsNos))
            var noisePwr = 0.0
            for b in minBin...maxBin {
                if abs(b - sigBin) <= 3 { continue }
                noisePwr += re[b] * re[b] + im[b] * im[b]
            }
            return (noisePwr, maskAcc)
        }

        let tpdf20  = measureClosedLoopNoisePowerAndMask(mode: .tpdf, bits: 20)
        let ns9_20  = measureClosedLoopNoisePowerAndMask(mode: .ns9R2R20, bits: 20)
        let lns15_20 = measureClosedLoopNoisePowerAndMask(mode: .lns15R2R20, bits: 20)
        let tpdf24  = measureClosedLoopNoisePowerAndMask(mode: .tpdf, bits: 24)
        let lns15_24 = measureClosedLoopNoisePowerAndMask(mode: .lns15, bits: 24)

        XCTAssertEqual(lns15_20.maskOR, 0, "20-bit R2R ladder mode must strictly zero lower 12 LSBs in S32_LE")
        XCTAssertEqual(ns9_20.maskOR, 0, "20-bit Gentle NS9 R2R mode must strictly zero lower 12 LSBs in S32_LE")
        XCTAssertEqual(lns15_24.maskOR, 0, "24-bit Reference LNS15 mode must strictly zero lower 8 LSBs in S32_LE")

        let gainLNS15_20dB = 10.0 * log10(tpdf20.inBandNoisePower / max(lns15_20.inBandNoisePower, 1.0e-36))
        let gainNS9_20dB   = 10.0 * log10(tpdf20.inBandNoisePower / max(ns9_20.inBandNoisePower, 1.0e-36))
        let gainLNS15_24dB = 10.0 * log10(tpdf24.inBandNoisePower / max(lns15_24.inBandNoisePower, 1.0e-36))

        XCTAssertGreaterThan(
            gainLNS15_20dB,
            46.5,
            "Gerzon-Craven LNS15 (20-bit R2R @ 705.6 kHz) must suppress 20 Hz - 20 kHz noise by > 46.5 dB over TPDF (got +\(String(format: "%.2f", gainLNS15_20dB)) dB)"
        )
        XCTAssertGreaterThan(
            gainNS9_20dB,
            36.5,
            "Gerzon-Craven NS9 (20-bit Gentle R2R @ 705.6 kHz) must suppress 20 Hz - 20 kHz noise by > 36.5 dB over TPDF (got +\(String(format: "%.2f", gainNS9_20dB)) dB)"
        )
        XCTAssertGreaterThan(
            gainLNS15_24dB,
            46.5,
            "Gerzon-Craven LNS15 (24-bit Reference @ 705.6 kHz) must suppress 20 Hz - 20 kHz noise by > 46.5 dB over TPDF (got +\(String(format: "%.2f", gainLNS15_24dB)) dB)"
        )

        // 17c. UPOLS Zero-Latency Arbitrary Sub-Block Continuity vs Direct Polyphase FIR Reference
        let bankTest = AccelerateAMXOversampler.synthesizePolyphaseBank(
            factor: 8,
            tapsPerPhase: 1024,
            phaseMode: .minimumPhase
        )
        let upolsTest = PolyphaseFFTOverlapSaveEngine(factor: 8, tapsPerPhase: 1024)
        upolsTest.loadPolyphaseBank(bankTest)

        let totalStreamIn = 1536
        var streamL = [Double](repeating: 0.0, count: totalStreamIn)
        var streamR = [Double](repeating: 0.0, count: totalStreamIn)
        for i in 0..<totalStreamIn {
            streamL[i] = 0.61 * sin(0.173 * Double(i)) + 0.22 * cos(1.91 * Double(i))
            streamR[i] = 0.54 * cos(0.311 * Double(i)) - 0.19 * sin(2.43 * Double(i))
        }

        // Process in mixed arbitrary sub-blocks (73, 128, 311, 512, 256, 256) vs single full-block run
        let chunkSizes = [73, 128, 311, 512, 256, 256]
        var mixedOutL = [Double](repeating: 0.0, count: totalStreamIn * 8)
        var mixedOutR = [Double](repeating: 0.0, count: totalStreamIn * 8)
        var cursor = 0
        for cs in chunkSizes {
            let produced = streamL.withUnsafeBufferPointer { sl in
                streamR.withUnsafeBufferPointer { sr in
                    mixedOutL.withUnsafeMutableBufferPointer { ol in
                        mixedOutR.withUnsafeMutableBufferPointer { orp in
                            upolsTest.processStereo(
                                inputL: sl.baseAddress!.advanced(by: cursor),
                                inputR: sr.baseAddress!.advanced(by: cursor),
                                inputFrames: cs,
                                outL: ol.baseAddress!.advanced(by: cursor * 8),
                                outR: orp.baseAddress!.advanced(by: cursor * 8)
                            )
                        }
                    }
                }
            }
            XCTAssertEqual(produced, cs * 8, "UPOLS must produce zero-latency exact cs * factor output frames on every sub-block")
            cursor += cs
        }

        upolsTest.reset()
        var fullOutL = [Double](repeating: 0.0, count: totalStreamIn * 8)
        var fullOutR = [Double](repeating: 0.0, count: totalStreamIn * 8)
        _ = streamL.withUnsafeBufferPointer { sl in
            streamR.withUnsafeBufferPointer { sr in
                fullOutL.withUnsafeMutableBufferPointer { ol in
                    fullOutR.withUnsafeMutableBufferPointer { orp in
                        upolsTest.processStereo(
                            inputL: sl.baseAddress!,
                            inputR: sr.baseAddress!,
                            inputFrames: totalStreamIn,
                            outL: ol.baseAddress!,
                            outR: orp.baseAddress!
                        )
                    }
                }
            }
        }
        var maxMixedVsFullErr = 0.0
        for k in 0..<(totalStreamIn * 8) {
            maxMixedVsFullErr = max(maxMixedVsFullErr, max(abs(mixedOutL[k] - fullOutL[k]), abs(mixedOutR[k] - fullOutR[k])))
        }
        XCTAssertLessThan(maxMixedVsFullErr, 1.0e-12, "Zero-latency partial sub-block UPOLS must match full-block UPOLS to FP64 machine precision")

        // 17d. 65,536-Tap AMX Min-Phase & 262,144-Tap Sinc-M Linear-Phase: Zero 20 kHz Droop, >155 dB Apodizing Nyquist Rejection & 0% Pre-Ringing
        let amx64kMin = AccelerateAMXOversampler(phaseMode: .minimumPhase, tapsPerPhase: 8_192, maxInputFrames: 512)
        let sincM262k = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 32_768, maxInputFrames: 512)
        XCTAssertTrue(sincM262k.usesDirectUPOLSEngine)

        let tileIn = 512
        let outBufNos = AlignedPlanarDoubleBuffer(capacityFrames: tileIn * 16 + 64)

        // Check 20.0 kHz passband flatness (no -4.5 dB HF rolloff!) AND 22.05 kHz Nyquist apodizing brickwall (> 155 dB rejection!)
        for (label, backend) in [("AMX-64k-MinPhase", amx64kMin as OversamplerBackend), ("SincM-262k-LinPhase", sincM262k as OversamplerBackend)] {
            backend.reset()
            let warmupTiles = (label.contains("262k")) ? 70 : 20
            var peak20k = 0.0
            var peakNyquist = 0.0
            var minTileMs = Double.greatestFiniteMagnitude

            for blk in 0..<(warmupTiles + 4) {
                var tL = [Double](repeating: 0.0, count: tileIn)
                var tR = [Double](repeating: 0.0, count: tileIn)
                for i in 0..<tileIn {
                    let n = blk * tileIn + i
                    tL[i] = 0.5 * sin(2.0 * Double.pi * 20_000.0 * Double(n) / 44_100.0)
                    // Exact 22,050 Hz Fs/2 Nyquist alternating sequence [+0.5, -0.5, +0.5, -0.5, ...]
                    tR[i] = ((n & 1) == 0) ? 0.5 : -0.5
                }
                let t0 = DispatchTime.now().uptimeNanoseconds
                let prod = tL.withUnsafeBufferPointer { lp in
                    tR.withUnsafeBufferPointer { rp in
                        backend.oversampleStereoBlock(
                            inputL: lp.baseAddress!,
                            inputR: rp.baseAddress!,
                            inputFrames: tileIn,
                            inputRateHz: 44_100,
                            targetRateHz: 705_600,
                            outputBuffer: outBufNos
                        )
                    }
                }
                let dtMs = Double(DispatchTime.now().uptimeNanoseconds - t0) * 1.0e-6
                minTileMs = min(minTileMs, dtMs)
                XCTAssertEqual(prod, tileIn * 16)
                if blk >= warmupTiles {
                    for k in 0..<prod {
                        peak20k = max(peak20k, abs(outBufNos.left[k]))
                        peakNyquist = max(peakNyquist, abs(outBufNos.right[k]))
                    }
                }
            }

            let droop20kDB = 20.0 * log10(max(peak20k, 1.0e-20) / 0.5)
            let nyquistAttenDB = -20.0 * log10(max(peakNyquist, 1.0e-20) / 0.5)
            print("[HQ NOS UPOLS BENCH] \(label): 20.0kHz=\(String(format: "%+.6f", droop20kDB)) dB, 22.05kHz Nyquist=-\(String(format: "%.1f", nyquistAttenDB)) dB, 512f->8192f stereo tile min=\(String(format: "%.3f", minTileMs)) ms")
            XCTAssertEqual(
                droop20kDB,
                0.0,
                accuracy: 0.015,
                "\(label) must keep 20.0 kHz ruler-flat within +-0.015 dB on 44.1 kHz RedBook tracks (got \(String(format: "%+.5f", droop20kDB)) dB)"
            )
            XCTAssertGreaterThan(
                nyquistAttenDB,
                155.0,
                "\(label) must apodize 22.05 kHz Nyquist ringing by > 155 dB (got \(String(format: "%.1f", nyquistAttenDB)) dB)"
            )
            XCTAssertLessThan(
                minTileMs,
                4.0,
                "\(label) 512-frame 44.1->705.6 kHz UPOLS tile must execute well under 4.0 ms of the 11.61 ms RT budget (got \(String(format: "%.3f", minTileMs)) ms)"
            )
        }

        // 17e. End-to-End Minimum-Phase Impulse Check (Stage 1 64k + Stage 2A 128-tap + ZOH sinc^-1): Strictly Zero Pre-Ringing!
        amx64kMin.reset()
        var zohMin = NOSZOHCompensator()
        var impL = [Double](repeating: 0.0, count: tileIn)
        let impR = [Double](repeating: 0.0, count: tileIn)
        impL[0] = 1.0
        let impOutCount = impL.withUnsafeBufferPointer { lp in
            impR.withUnsafeBufferPointer { rp in
                amx64kMin.oversampleStereoBlock(
                    inputL: lp.baseAddress!,
                    inputR: rp.baseAddress!,
                    inputFrames: tileIn,
                    inputRateHz: 44_100,
                    targetRateHz: 705_600,
                    outputBuffer: outBufNos
                )
            }
        }
        zohMin.processStereoInPlace(left: outBufNos.left, right: outBufNos.right, frameCount: impOutCount, phaseMode: .minimumPhase)
        var peakIdx = 0
        var peakVal = 0.0
        for k in 0..<impOutCount {
            if abs(outBufNos.left[k]) > peakVal {
                peakVal = abs(outBufNos.left[k])
                peakIdx = k
            }
        }
        var maxNegativePreOscillation = 0.0
        for k in 0..<peakIdx {
            if outBufNos.left[k] < 0.0 {
                maxNegativePreOscillation = max(maxNegativePreOscillation, -outBufNos.left[k])
            }
        }
        XCTAssertLessThan(
            maxNegativePreOscillation / max(peakVal, 1.0e-12),
            1.0e-5,
            "End-to-end Minimum-Phase HQ NOS cascade (Stage 1 + Stage 2A + ZOH) must have 0% oscillatory pre-ringing before causal peak (peakIdx=\(peakIdx))"
        )

        // 17f. ZOH sinc^-1 Exact High-Frequency Compensation Accuracy (+0.1844 dB @ 20 kHz / 176.4 kHz in both Linear & Minimum Phase)
        let fsZohTest = 176_400.0
        let fZohTone = 20_000.0
        let theta = Double.pi * fZohTone / fsZohTest
        let expectedZohBoostDB = 20.0 * log10(theta / sin(theta)) // +0.184448 dB
        for pm in [OversamplerPhaseMode.linearPhase, OversamplerPhaseMode.minimumPhase] {
            var zoh = NOSZOHCompensator()
            let nZoh = 2048
            var zL = [Double](repeating: 0.0, count: nZoh)
            var zR = [Double](repeating: 0.0, count: nZoh)
            for i in 0..<nZoh {
                zL[i] = 0.5 * sin(2.0 * Double.pi * fZohTone * Double(i) / fsZohTest)
                zR[i] = 0.5 * cos(2.0 * Double.pi * fZohTone * Double(i) / fsZohTest)
            }
            zL.withUnsafeMutableBufferPointer { lp in
                zR.withUnsafeMutableBufferPointer { rp in
                    zoh.processStereoInPlace(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: nZoh, phaseMode: pm)
                }
            }
            var steadyPower = 0.0
            let steadyCount = nZoh - 256
            for i in 256..<nZoh {
                steadyPower += zL[i] * zL[i] + zR[i] * zR[i]
            }
            let rmsPair = sqrt(steadyPower / Double(steadyCount)) // for 0.5*(sin, cos), unboosted hypot RMS = 0.5
            let measuredBoostDB = 20.0 * log10(rmsPair / 0.5)
            XCTAssertEqual(
                measuredBoostDB,
                expectedZohBoostDB,
                accuracy: 0.003,
                "NOSZOHCompensator (\(pm.rawValue)) must match analytical inverse ZOH x/sin(x) (+0.1844 dB @ 20k/176.4k)"
            )
        }
    }

    // MARK: - 18. End-to-End Audit Regressions: 176.4/192k NOS Ceiling, DXD Decimation, Hybrid 48k, Live Trellis & IOProc Underrun

    func testAuditRegressionsNOS192kCeilingDXDDecimationHybrid48kLiveTrellisAndIOProcPCMUnderrun() {
        let tile = 512
        let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile * 256 + 64)
        let amx = AccelerateAMXOversampler(phaseMode: .minimumPhase, tapsPerPhase: 8_192, maxInputFrames: tile)
        let metal = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 32_768, maxInputFrames: tile)

        // 18a. 176.4 / 192 kHz Max-Rate USB DAC in HQ NOS PCM: Exact 4x / 2x / 1x Frame Counts & Pitch Preservation
        let dac192Rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
        let nosCfg = EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 768_000, nosDitherMode: .lns15R2R20)

        let route44To176 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 44_100,
            configuration: nosCfg,
            supportedDeviceSampleRates: dac192Rates
        )
        XCTAssertEqual(route44To176.effectiveMode, .hqNOSPCM)
        XCTAssertEqual(route44To176.targetModulatorRateHz, 176_400)

        var inL = [Double](repeating: 0.0, count: tile)
        var inR = [Double](repeating: 0.0, count: tile)

        // Verify 44.1 -> 176.4 kHz produces 2048 frames (4x), 88.2 -> 176.4 produces 1024 (2x), 176.4 -> 176.4 produces 512 (1x)
        for (inRate, expectedOut) in [(44_100, tile * 4), (88_200, tile * 2), (176_400, tile)] {
            amx.reset()
            metal.reset()
            for i in 0..<tile {
                let ph = 2.0 * Double.pi * 1000.0 * Double(i) / Double(inRate)
                inL[i] = 0.5 * sin(ph)
                inR[i] = 0.5 * cos(ph)
            }
            let amxCount = inL.withUnsafeBufferPointer { lp in
                inR.withUnsafeBufferPointer { rp in
                    amx.oversampleStereoBlock(
                        inputL: lp.baseAddress!,
                        inputR: rp.baseAddress!,
                        inputFrames: tile,
                        inputRateHz: inRate,
                        targetRateHz: 176_400,
                        outputBuffer: outBuf
                    )
                }
            }
            XCTAssertEqual(amxCount, expectedOut, "AMX UPOLS \(inRate) -> 176400 Hz must emit exact \(expectedOut) frames (not 352.8k 2x slow-mo)")

            let metalCount = inL.withUnsafeBufferPointer { lp in
                inR.withUnsafeBufferPointer { rp in
                    metal.oversampleStereoBlock(
                        inputL: lp.baseAddress!,
                        inputR: rp.baseAddress!,
                        inputFrames: tile,
                        inputRateHz: inRate,
                        targetRateHz: 176_400,
                        outputBuffer: outBuf
                    )
                }
            }
            XCTAssertEqual(metalCount, expectedOut, "Sinc-M 262k \(inRate) -> 176400 Hz must emit exact \(expectedOut) frames")
        }

        // Verify 1 kHz tone frequency and unity amplitude at 44.1 -> 176.4 kHz after filter settling
        // (using an exact integer multiple of 176.4 samples/period: 1764 * 6 = 10,584 samples = 60.000000 periods of 1 kHz)
        amx.reset()
        var totalFrames176 = 0
        var power1k = 0.0
        var measuredSamples = 0
        let targetExactCycleSamples = 1764 * 6
        var sinProj = 0.0
        var cosProj = 0.0
        for blk in 0..<24 {
            for i in 0..<tile {
                let n = blk * tile + i
                let ph = 2.0 * Double.pi * 1000.0 * Double(n) / 44_100.0
                inL[i] = 0.5 * sin(ph)
                inR[i] = 0.5 * cos(ph)
            }
            let produced = inL.withUnsafeBufferPointer { lp in
                inR.withUnsafeBufferPointer { rp in
                    amx.oversampleStereoBlock(
                        inputL: lp.baseAddress!,
                        inputR: rp.baseAddress!,
                        inputFrames: tile,
                        inputRateHz: 44_100,
                        targetRateHz: 176_400,
                        outputBuffer: outBuf
                    )
                }
            }
            if blk >= 18 {
                for k in 0..<produced where measuredSamples < targetExactCycleSamples {
                    let outIdx = totalFrames176 + k
                    let y = outBuf.left[k]
                    let refPh = 2.0 * Double.pi * 1000.0 * Double(outIdx) / 176_400.0
                    power1k += y * y
                    sinProj += y * sin(refPh)
                    cosProj += y * cos(refPh)
                    measuredSamples += 1
                }
            }
            totalFrames176 += produced
        }
        XCTAssertEqual(measuredSamples, targetExactCycleSamples)
        let toneAmp176 = 2.0 * hypot(sinProj, cosProj) / Double(measuredSamples)
        let rms176 = sqrt(power1k / Double(measuredSamples))
        XCTAssertEqual(20.0 * log10(toneAmp176 / 0.5), 0.0, accuracy: 0.005, "44.1->176.4 kHz 1 kHz pitch & gain must match 0.5 amplitude within 0.005 dB")
        XCTAssertEqual(rms176, 0.5 / sqrt(2.0), accuracy: 0.0005)

        // 18b. Anti-Aliased Downsampling Fallback (`352.8 kHz DXD -> 176.4 kHz DAC`): Non-Zero Clean Audio + >85 dB Alias Suppression
        let routeDXDOn192DAC = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 352_800,
            configuration: nosCfg,
            supportedDeviceSampleRates: dac192Rates
        )
        XCTAssertEqual(routeDXDOn192DAC.targetModulatorRateHz, 176_400)

        amx.reset()
        var passPower = 0.0
        var aliasPower = 0.0
        var decimCountAcc = 0
        for pass in 0..<2 {
            amx.reset()
            let testFreq = (pass == 0) ? 1_000.0 : 120_000.0 // 1 kHz passband vs 120 kHz above 88.2 kHz Nyquist
            for blk in 0..<8 {
                for i in 0..<tile {
                    let n = blk * tile + i
                    let ph = 2.0 * Double.pi * testFreq * Double(n) / 352_800.0
                    inL[i] = 0.5 * sin(ph)
                    inR[i] = 0.5 * cos(ph)
                }
                let produced = inL.withUnsafeBufferPointer { lp in
                    inR.withUnsafeBufferPointer { rp in
                        amx.oversampleStereoBlock(
                            inputL: lp.baseAddress!,
                            inputR: rp.baseAddress!,
                            inputFrames: tile,
                            inputRateHz: 352_800,
                            targetRateHz: 176_400,
                            outputBuffer: outBuf
                        )
                    }
                }
                XCTAssertGreaterThan(produced, 0, "352.8->176.4 kHz decimation must never return 0 frames")
                if blk >= 2 {
                    for k in 0..<produced {
                        let v = outBuf.left[k]
                        if pass == 0 {
                            passPower += v * v
                            decimCountAcc += 1
                        } else {
                            aliasPower += v * v
                        }
                    }
                }
            }
        }
        let passRMS = sqrt(passPower / Double(max(1, decimCountAcc)))
        let aliasSuppressionDB = 20.0 * log10(max(1.0e-15, sqrt(aliasPower / Double(max(1, decimCountAcc)))) / max(1.0e-12, passRMS))
        XCTAssertEqual(20.0 * log10(passRMS / (0.5 / sqrt(2.0))), 0.0, accuracy: 0.05)
        XCTAssertLessThan(aliasSuppressionDB, -85.0, "120 kHz ultrasonic alias must be suppressed > 85 dB when decimating 352.8 -> 176.4 kHz")

        // 18c. Pure-DSD ClockGridPolicy Migration: Legacy "hybrid48kPCM" JSON never hijacks DSD mode into PCM
        let fullRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000]
        let legacyHybridJSON = Data(#"{"mode":"sdm_dop","dsdRate":256,"maxNOSPCMRateHz":384000,"clockPolicy":"hybrid48kPCM"}"#.utf8)
        let migratedCfg = (try? JSONDecoder().decode(EngineConfiguration.self, from: legacyHybridJSON))
            ?? EngineConfiguration(mode: .sdmDoP, dsdRate: .dsd256, clockPolicy: .adaptiveDualGrid)
        XCTAssertEqual(migratedCfg.clockPolicy, .adaptiveDualGrid, "Legacy hybrid48kPCM JSON must migrate to pure-DSD adaptiveDualGrid")
        for pol in ClockGridPolicy.allCases {
            var pureDSDCfg = migratedCfg
            pureDSDCfg.clockPolicy = pol
            let r44 = SampleRateRouter.resolveRoute(inputSampleRateHz: 44_100, configuration: pureDSDCfg, supportedDeviceSampleRates: fullRates)
            let r48 = SampleRateRouter.resolveRoute(inputSampleRateHz: 48_000, configuration: pureDSDCfg, supportedDeviceSampleRates: fullRates)
            XCTAssertEqual(r44.effectiveMode, .sdmDoP, "ClockGridPolicy \(pol) must stay in 1-bit DSD on 44.1 kHz")
            XCTAssertEqual(r48.effectiveMode, .sdmDoP, "ClockGridPolicy \(pol) must never drop DSD mode into PCM on 48 kHz")
        }

        // 18d. Live TrellisOrder Switching (M=16 -> M=8 -> M=4 -> M=1 -> M=16) + 5 ms Profile Morphing Without Reset
        var mod = TrellisViterbiModulator(
            profile: .balanced,
            rate: .dsd256,
            grid: .grid44k1,
            trellisOrder: .m16,
            isiRegularizerEnabled: true
        )
        let blockSamples = 4096
        var sdmIn = [Double](repeating: 0.0, count: blockSamples)
        var dsdOut = [UInt8](repeating: 0, count: blockSamples / 8)
        let liveSchedule: [(TrellisOrder, SDM7Profile)] = [
            (.m16, .balanced),
            (.m8, .transient),
            (.m4, .superWide),
            (.m1, .balanced),
            (.m16, .superWide)
        ]
        var sampleCursor = 0
        for (order, prof) in liveSchedule {
            mod.trellisOrder = order
            mod.transitionToProfile(prof, rate: .dsd256, grid: .grid44k1)
            for sub in 0..<4 {
                for i in 0..<blockSamples {
                    let t = Double(sampleCursor + i) / 11_289_600.0
                    sdmIn[i] = 0.45 * sin(2.0 * Double.pi * 1000.0 * t)
                }
                let nextLook = 0.45 * sin(2.0 * Double.pi * 1000.0 * Double(sampleCursor + blockSamples) / 11_289_600.0)
                sdmIn.withUnsafeBufferPointer { inPtr in
                    dsdOut.withUnsafeMutableBufferPointer { outPtr in
                        mod.processBlockToDSDBytes(
                            inputSamples: inPtr.baseAddress!,
                            sampleCount: blockSamples,
                            lookaheadSample: nextLook,
                            dsdOutputBytes: outPtr.baseAddress!
                        )
                    }
                }
                sampleCursor += blockSamples
                XCTAssertTrue(mod.peakIntegratorAmplitude.isFinite && mod.peakIntegratorAmplitude < 1.25,
                              "Modulator integrator peak must stay bounded (< 1.25) during live \(order) / \(prof) morph (sub=\(sub))")
                let ones = dsdOut.reduce(0) { $0 + $1.nonzeroBitCount }
                XCTAssertTrue(ones > 1200 && ones < 2900, "DSD bitstream density must remain healthy during live trellis/profile transition")
            }
        }

        // 18e. RealtimeIOProc Underrun Safety: Pure 0x00000000 Digital Silence in HQ NOS PCM vs Continuous 0x05/0xFA 0x6969 in DoP
        let ring = SPSCAtomicRingBuffer(capacityWords: 1024)
        let pcmWords: [Int32] = [0x1234_5000, -0x2345_6000, 0x3456_7000, -0x4567_8000]
        _ = pcmWords.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, wordCount: pcmWords.count) }

        var ioOutPCM = [Int32](repeating: 0x7FFF_FFFF, count: 12) // 6 stereo frames requested, only 2 available
        var dopState = DoPPackerState()
        ioOutPCM.withUnsafeMutableBufferPointer { dst in
            fillAndStampInterleavedS32FromRing(ring: ring, dstInt32: dst.baseAddress!, stereoFrames: 6, isDoP: false, dopState: &dopState)
        }
        for i in 0..<4 {
            XCTAssertEqual(ioOutPCM[i], pcmWords[i], "HQ NOS PCM words must pass through RealtimeIOProc 100% bit-exact without DoP marker stamping")
        }
        for i in 4..<12 {
            XCTAssertEqual(ioOutPCM[i], 0, "HQ NOS PCM underrun tail must output pure 0x00000000 silence (never 0x05696900 ultrasonic DoP markers!)")
        }

        // Verify DoP underrun preserves uninterrupted 0x05 <-> 0xFA marker alternation across data -> silence transition
        ring.reset()
        var writerDoP = DoPPackerState()
        var prefilledDoP = [Int32](repeating: 0, count: 6) // 3 stereo frames (0x05, 0xFA, 0x05)
        prefilledDoP.withUnsafeMutableBufferPointer {
            DoPPackerState.fillSilenceStereo32(state: &writerDoP, interleavedOutput: $0.baseAddress!, frameCount: 3)
            _ = ring.write(from: $0.baseAddress!, wordCount: 6)
        }
        var ioDoPState = DoPPackerState()
        var ioOutDoP = [Int32](repeating: 0, count: 14) // 7 stereo frames (3 from ring + 4 underrun)
        ioOutDoP.withUnsafeMutableBufferPointer { dst in
            fillAndStampInterleavedS32FromRing(ring: ring, dstInt32: dst.baseAddress!, stereoFrames: 7, isDoP: true, dopState: &ioDoPState)
        }
        for f in 0..<7 {
            let expectedMarker: UInt32 = ((f % 2) == 0) ? 0x05 : 0xFA
            let mL = UInt32(bitPattern: ioOutDoP[f * 2]) >> 24
            let mR = UInt32(bitPattern: ioOutDoP[f * 2 + 1]) >> 24
            XCTAssertEqual(mL, expectedMarker, "DoP L marker must alternate strictly across underrun boundary at frame \(f)")
            XCTAssertEqual(mR, expectedMarker, "DoP R marker must alternate strictly across underrun boundary at frame \(f)")
        }

        // 18f. Physical USB Wire Bit-Depth Resolution in Shared Float32 Mode + Unsupported DSD512 .dsf Rejection + ZOH 0 dBFS Step Guard
        let sharedFmt16Wire = NegotiatedHALOutputFormat(
            deviceID: 1,
            streamID: 2,
            sampleRateHz: 192_000,
            bitDepth: 32,
            physicalWireBitDepth: 16,
            physicalFormat: .float32LE,
            isIntegerMode: false,
            isHogModeLocked: false,
            dsdMultiplier: nil
        )
        XCTAssertEqual(
            NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: .lns15, negotiatedHardwareBits: sharedFmt16Wire.physicalWireBitDepth),
            16,
            "Shared Float32 virtual stream over a 16-bit physical USB wire must shape & dither to 16-bit physical wire depth"
        )
        let sharedFmt20Wire = NegotiatedHALOutputFormat(
            deviceID: 1,
            streamID: 2,
            sampleRateHz: 384_000,
            bitDepth: 32,
            physicalWireBitDepth: 20,
            physicalFormat: .float32LE,
            isIntegerMode: false,
            isHogModeLocked: false,
            dsdMultiplier: nil
        )
        XCTAssertEqual(
            NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: .lns15, negotiatedHardwareBits: sharedFmt20Wire.physicalWireBitDepth),
            20
        )

        // Verify DSD512 (22.5792 MHz) .dsf file is explicitly rejected by LocalAudioFileSource
        let tmpDSF512URL = FileManager.default.temporaryDirectory.appendingPathComponent("audit_dsd512_\(UUID().uuidString).dsf")
        defer { try? FileManager.default.removeItem(at: tmpDSF512URL) }
        var dsf512Header = Data(count: 100)
        dsf512Header.replaceSubrange(0..<4, with: Data("DSD ".utf8))
        dsf512Header.replaceSubrange(28..<32, with: Data("fmt ".utf8))
        var dsd512RateLE = UInt32(22_579_200).littleEndian
        withUnsafeBytes(of: &dsd512RateLE) { dsf512Header.replaceSubrange(56..<60, with: $0) }
        try? dsf512Header.write(to: tmpDSF512URL)
        let dsfSrc = LocalAudioFileSource()
        XCTAssertThrowsError(try dsfSrc.open(url: tmpDSF512URL), "DSD512 .dsf must be rejected cleanly because DoP supports up to DSD256")

        // Verify ZOH -1.1 dB (0.8810488735547721) maxLinearGainCap prevents clipping even when headroomDB = 0.0 on a 0 dBFS full-scale step
        let ispZeroHR = HeadroomISPProcessor(headroomDB: 0.0, ispProtectionEnabled: true)
        var stepL = [Double](repeating: 1.0, count: 64)
        var stepR = [Double](repeating: -1.0, count: 64)
        var zohStep = NOSZOHCompensator()
        stepL.withUnsafeMutableBufferPointer { lp in
            stepR.withUnsafeMutableBufferPointer { rp in
                ispZeroHR.processPlanarDoubleInPlace(
                    left: lp.baseAddress!,
                    right: rp.baseAddress!,
                    frameCount: 64,
                    maxLinearGainCap: 0.8810488735547721
                )
                zohStep.processStereoInPlace(
                    left: lp.baseAddress!,
                    right: rp.baseAddress!,
                    frameCount: 64,
                    phaseMode: .minimumPhase
                )
            }
        }
        let maxPostZohPeak = zip(stepL, stepR).reduce(0.0) { max($0, max(abs($1.0), abs($1.1))) }
        XCTAssertLessThan(maxPostZohPeak, 0.995, "ZOH -1.1 dB cap must prevent 0 dBFS step overshoot from clipping (< 1.0)")
    }

    // MARK: - 19. UPnP Native DSD512 Engine, 16x Spline, DSDIFF (.dff), Sony DSF (.dsf) & S24_LE NOS Stream Formatters

    func testNetworkDSD512ModulatorAndDSDIFFDSFStreamFormatters() {
        // 19a. SampleRateRouter gating: allowDSD512=false clamps .dsd512 -> .dsd256; allowDSD512=true unlocks 22.5792 / 24.576 MHz
        var cfg512 = EngineConfiguration()
        cfg512.mode = .sdmDoP
        cfg512.dsdRate = .dsd512
        cfg512.profile = .superWide
        cfg512.clockPolicy = .adaptiveDualGrid

        let clampedLocal = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 44_100,
            configuration: cfg512,
            supportedDeviceSampleRates: [],
            allowDSD512: false
        )
        XCTAssertEqual(clampedLocal.dsdMultiplier, .dsd256)
        XCTAssertEqual(clampedLocal.targetModulatorRateHz, 11_289_600)

        let upnp44 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 44_100,
            configuration: cfg512,
            supportedDeviceSampleRates: [],
            allowDSD512: true
        )
        XCTAssertEqual(upnp44.dsdMultiplier, .dsd512)
        XCTAssertEqual(upnp44.baseGrid, .grid44k1)
        XCTAssertEqual(upnp44.targetModulatorRateHz, 22_579_200)
        XCTAssertFalse(upnp44.usesASRC)

        let upnp192 = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 192_000,
            configuration: cfg512,
            supportedDeviceSampleRates: [],
            allowDSD512: true
        )
        XCTAssertEqual(upnp192.dsdMultiplier, .dsd512)
        XCTAssertEqual(upnp192.baseGrid, .grid48k)
        XCTAssertEqual(upnp192.targetModulatorRateHz, 24_576_000)
        XCTAssertFalse(upnp192.usesASRC)

        // 19b. DSD512 7th-Order SDM7 Trellis M=8 closed-loop SNR & stability across both Dual-Grids and all 3 profiles
        let log2N = 16
        let nFFT = 1 << log2N // 65,536
        let warmup = 4096
        let totalSamples = warmup + nFFT
        for grid in [BaseClockGrid.grid44k1, .grid48k] {
            let fsDSD = Double(grid.rawValue * 512)
            let fBin = 3.0 // ~1.03 kHz / ~1.125 kHz coherent bin
            let freqHz = fBin * fsDSD / Double(nFFT)
            let amp = pow(10.0, -3.5 / 20.0)
            var input = [Double](repeating: 0.0, count: totalSamples)
            for n in 0..<totalSamples {
                input[n] = amp * sin(2.0 * Double.pi * freqHz * Double(n) / fsDSD)
            }

            for profile in [SDM7Profile.transient, .balanced, .superWide] {
                var mod = TrellisViterbiModulator(
                    profile: profile,
                    rate: .dsd512,
                    grid: grid,
                    trellisOrder: .m8,
                    tracebackDepth: 20,
                    isiRegularizerEnabled: true,
                    ditherAmplitude: 0.0,
                    channelSeed: 0x5120_ABCD_EF01_2345
                )
                var outBytes = [UInt8](repeating: 0, count: totalSamples / 8)
                input.withUnsafeBufferPointer { inPtr in
                    outBytes.withUnsafeMutableBufferPointer { outPtr in
                        mod.processBlockToDSDBytes(
                            inputSamples: inPtr.baseAddress!,
                            sampleCount: totalSamples,
                            lookaheadSample: 0.0,
                            dsdOutputBytes: outPtr.baseAddress!
                        )
                    }
                }
                let peak = mod.consumePeakIntegratorAmplitude()
                XCTAssertFalse(peak.isNaN || peak.isInfinite)
                XCTAssertLessThanOrEqual(peak, 1.38, "DSD512 state bounded <= 1.38 for \(profile.displayName) @ \(grid)")

                if grid == .grid44k1 {
                    var bits = [Double](repeating: 0.0, count: nFFT)
                    let byteOffset = warmup / 8
                    for bIdx in 0..<(nFFT / 8) {
                        let byte = outBytes[byteOffset + bIdx]
                        let base = bIdx &<< 3
                        for bit in 0..<8 {
                            bits[base + bit] = (((byte >> (7 - bit)) & 1) == 1) ? 1.0 : -1.0
                        }
                    }
                    let metrics = measureClosedLoopSpectrum(bits: bits, fsDSD: fsDSD, log2N: log2N)
                    XCTAssertGreaterThanOrEqual(
                        metrics.snrDB,
                        165.0,
                        "Closed-loop DSD512 SNR must exceed 165 dB for \(profile.displayName) (got \(String(format: "%.2f", metrics.snrDB)) dB)"
                    )
                }
            }
        }

        // 19c. AccelerateAMXOversampler 512x (44.1 kHz -> 22.5792 MHz, exercising Stage-3 SIMD2 factor==16 spline fast path)
        let amx512 = AccelerateAMXOversampler(phaseMode: .minimumPhase)
        let inFrames = 64
        let outCap = inFrames * 512 + 64
        let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: outCap)
        let dcInL = [Double](repeating: 0.5, count: inFrames)
        let dcInR = [Double](repeating: -0.5, count: inFrames)
        // Warm up filter history then measure steady-state DC unity gain
        for iter in 0..<8 {
            let written = dcInL.withUnsafeBufferPointer { lp in
                dcInR.withUnsafeBufferPointer { rp in
                    amx512.oversampleStereoBlock(
                        inputL: lp.baseAddress!,
                        inputR: rp.baseAddress!,
                        inputFrames: inFrames,
                        inputRateHz: 44_100,
                        targetRateHz: 22_579_200,
                        outputBuffer: outBuf
                    )
                }
            }
            XCTAssertEqual(written, inFrames * 512)
            if iter == 7 {
                XCTAssertEqual(outBuf.left[written - 1], 0.5, accuracy: 1e-4)
                XCTAssertEqual(outBuf.right[written - 1], -0.5, accuracy: 1e-4)
            }
        }

        // 19d. Philips DSDIFF 1.5 (.dff) 130-byte header (with mandatory FVER 1.5.0.0 = 0x01050000) & 1-byte stereo MSB interleaving
        let dffHdr = NetworkDSDStreamFormatter.makeDSDIFFHeader(dsdSampleRateHz: 22_579_200, channels: 2)
        XCTAssertEqual(dffHdr.count, 130)
        XCTAssertEqual(String(data: dffHdr.subdata(in: 0..<4), encoding: .ascii), "FRM8")
        XCTAssertEqual(String(data: dffHdr.subdata(in: 12..<16), encoding: .ascii), "DSD ")
        XCTAssertEqual(String(data: dffHdr.subdata(in: 16..<20), encoding: .ascii), "FVER")
        let fverSizeBE = dffHdr.subdata(in: 20..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        let fverVerBE = dffHdr.subdata(in: 28..<32).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        XCTAssertEqual(fverSizeBE, 4)
        XCTAssertEqual(fverVerBE, 0x0105_0000)
        XCTAssertEqual(String(data: dffHdr.subdata(in: 32..<36), encoding: .ascii), "PROP")
        XCTAssertEqual(String(data: dffHdr.subdata(in: 44..<48), encoding: .ascii), "SND ")
        XCTAssertEqual(String(data: dffHdr.subdata(in: 48..<52), encoding: .ascii), "FS  ")
        let fsBE = dffHdr.subdata(in: 60..<64).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        XCTAssertEqual(fsBE, 22_579_200)
        XCTAssertEqual(String(data: dffHdr.subdata(in: 118..<122), encoding: .ascii), "DSD ")

        let leftMSB: [UInt8] = [0x11, 0x22, 0x33]
        let rightMSB: [UInt8] = [0xAA, 0xBB, 0xCC]
        var interleavedDFF = [UInt8](repeating: 0, count: 6)
        NetworkDSDStreamFormatter.interleaveStereoDSDIFFBytes(
            leftMSB: leftMSB,
            rightMSB: rightMSB,
            byteCountPerChannel: 3,
            into: &interleavedDFF
        )
        XCTAssertEqual(interleavedDFF, [0x11, 0xAA, 0x22, 0xBB, 0x33, 0xCC])

        // 19e. Sony DSF v1 (.dsf) 92-byte header (pmeta == 0, block_size == 4096) & 8192-byte LSB-first planar block accumulator
        let dsfHdr = NetworkDSDStreamFormatter.makeDSFHeader(dsdSampleRateHz: 24_576_000, channels: 2)
        XCTAssertEqual(dsfHdr.count, 92)
        XCTAssertEqual(String(data: dsfHdr.subdata(in: 0..<4), encoding: .ascii), "DSD ")
        let pmetaLE = dsfHdr.subdata(in: 20..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
        XCTAssertEqual(pmetaLE, 0, "DSF live stream must set pmeta=0 so MPD never attempts an HTTP Seek")
        XCTAssertEqual(String(data: dsfHdr.subdata(in: 28..<32), encoding: .ascii), "fmt ")
        let dsfRateLE = dsfHdr.subdata(in: 56..<60).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let dsfBitsLE = dsfHdr.subdata(in: 60..<64).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let dsfBlockLE = dsfHdr.subdata(in: 72..<76).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        XCTAssertEqual(dsfRateLE, 24_576_000)
        XCTAssertEqual(dsfBitsLE, 1)
        XCTAssertEqual(dsfBlockLE, 4096)
        XCTAssertEqual(String(data: dsfHdr.subdata(in: 80..<84), encoding: .ascii), "data")

        var dsfAcc = DSFPlanarBlockAccumulator()
        let blockL = [UInt8](repeating: 0x80, count: 4096) // MSB-first 0x80 -> LSB-first 0x01
        let blockR = [UInt8](repeating: 0xF0, count: 4096) // MSB-first 0xF0 -> LSB-first 0x0F
        let half1 = blockL.withUnsafeBufferPointer { lp in
            blockR.withUnsafeBufferPointer { rp in
                dsfAcc.appendPlanarMSBBytes(leftMSB: lp.baseAddress!, rightMSB: rp.baseAddress!, byteCountPerChannel: 2000)
            }
        }
        XCTAssertTrue(half1.isEmpty, "Accumulator must buffer until a full 4096-byte per-channel DSF frame is ready")
        let fullBlock = blockL.withUnsafeBufferPointer { lp in
            blockR.withUnsafeBufferPointer { rp in
                dsfAcc.appendPlanarMSBBytes(leftMSB: lp.baseAddress!, rightMSB: rp.baseAddress!, byteCountPerChannel: 2096)
            }
        }
        XCTAssertEqual(fullBlock.count, 8192)
        XCTAssertEqual(fullBlock[0], 0x01)
        XCTAssertEqual(fullBlock[4095], 0x01)
        XCTAssertEqual(fullBlock[4096], 0x0F)
        XCTAssertEqual(fullBlock[8191], 0x0F)

        // 19f. S32_LE -> S24_LE lossless NOS PCM packer preserving 20-bit R2R bottom-4-bit zeros
        let r2rWordL: Int32 = 0x12345 << 12 // 0x12345000 -> S24_LE = 0x123450 -> [0x50, 0x34, 0x12]
        let r2rWordR: Int32 = -0x01000      // 0xFFFFF000 -> S24_LE = 0xFFFFF0 -> [0xF0, 0xFF, 0xFF]
        let s32Words: [Int32] = [r2rWordL, r2rWordR]
        var s24Out = [UInt8](repeating: 0, count: 6)
        NetworkDSDStreamFormatter.packS32LEToS24LE(words: s32Words, wordCount: 2, into: &s24Out)
        XCTAssertEqual(s24Out, [0x50, 0x34, 0x12, 0xF0, 0xFF, 0xFF])
        XCTAssertEqual(s24Out[0] & 0x0F, 0, "Bottom 4 bits of 20-bit R2R word must remain strictly zero in S24_LE WAV stream")

        // 19g. DSD512 512-frame Stereo Tile Real-Time Benchmark (262,144 DSD bits/ch, 11.61 ms @ 22.58 MHz / 10.67 ms @ 24.58 MHz)
        //      & Multi-Tier Apple M1 Governor (M=16 -> M=8 -> M=4 -> M=1 with >= 42% load anti-oscillation hold)
        let tile512Samples = 512 * 512 // 262,144 DSD512 clocks per channel
        let benchAmp = pow(10.0, -3.5 / 20.0)
        var bInL = [Double](repeating: 0.0, count: tile512Samples)
        var bInR = [Double](repeating: 0.0, count: tile512Samples)
        for i in 0..<tile512Samples {
            let ph = 2.0 * Double.pi * 1000.0 * Double(i) / 22_579_200.0
            bInL[i] = benchAmp * sin(ph)
            bInR[i] = benchAmp * cos(ph)
        }
        var bOutL = [UInt8](repeating: 0, count: tile512Samples / 8)
        var bOutR = [UInt8](repeating: 0, count: tile512Samples / 8)

        for prof in [SDM7Profile.balanced, .superWide] {
            for order in [TrellisOrder.m1, .m4, .m8, .m16] {
                let exec512 = ParallelStereoSDMExecutor(
                    profile: prof,
                    rate: .dsd512,
                    grid: .grid44k1,
                    trellisOrder: order,
                    isiRegularizerEnabled: true
                )
                defer { exec512.shutdown() }

                // Warmup + 6 runs
                var minTileMs = Double.greatestFiniteMagnitude
                for r in 0..<7 {
                    bInL.withUnsafeBufferPointer { lp in
                        bInR.withUnsafeBufferPointer { rp in
                            bOutL.withUnsafeMutableBufferPointer { ol in
                                bOutR.withUnsafeMutableBufferPointer { orp in
                                    exec512.processStereoBlock(
                                        leftSamples: lp.baseAddress!,
                                        rightSamples: rp.baseAddress!,
                                        sampleCount: tile512Samples,
                                        leftDSDOut: ol.baseAddress!,
                                        rightDSDOut: orp.baseAddress!
                                    )
                                }
                            }
                        }
                    }
                    if r > 0 {
                        minTileMs = min(minTileMs, exec512.lastBlockComputeTimeMs)
                    }
                }
                print(String(
                    format: "[BENCH DSD512 TILE 512f @ 22.58MHz (budget 11.61ms / 10.67ms @ 24.58MHz)] %@ | %@ -> min=%.3f ms (%.1f%% RT)",
                    prof.displayName,
                    order.displayName,
                    minTileMs,
                    (minTileMs / 11.61) * 100.0
                ))
            }
        }

        // Verify progressive multi-tier DSD512 governor (M=16 -> M=8 -> M=4 -> M=1) and >=42% anti-oscillation guard
        let gov512 = ParallelStereoSDMExecutor(
            profile: .superWide,
            rate: .dsd512,
            grid: .grid48k,
            trellisOrder: .m16,
            isiRegularizerEnabled: true
        )
        defer { gov512.shutdown() }
        XCTAssertEqual(gov512.effectiveTrellisOrder, .m16)

        // Overload #1 (>82%): M=16 -> M=8 + 3-tile cooldown
        gov512.updateRingBufferFillPressure(fillPercentage: 25.0, recentLoadPercent: 135.0)
        XCTAssertEqual(gov512.effectiveTrellisOrder, .m8)
        XCTAssertTrue(gov512.isAdaptiveTrellisGovernorActive)
        // Drain 3-tile cooldown
        for _ in 0..<3 { gov512.updateRingBufferFillPressure(fillPercentage: 25.0, recentLoadPercent: 98.0) }
        // Overload #2 (still >82% on base M1 at M=8): M=8 -> M=4
        gov512.updateRingBufferFillPressure(fillPercentage: 25.0, recentLoadPercent: 98.0)
        XCTAssertEqual(gov512.effectiveTrellisOrder, .m4)
        for _ in 0..<3 { gov512.updateRingBufferFillPressure(fillPercentage: 65.0, recentLoadPercent: 64.0) }
        // At M=4 with 64% load (>=42%), anti-oscillation hold prevents stepping back up to M=8 even when cushion >= 62%!
        gov512.updateRingBufferFillPressure(fillPercentage: 70.0, recentLoadPercent: 64.0)
        XCTAssertEqual(gov512.effectiveTrellisOrder, .m4)

        // Verify per-subscriber DSFPlanarBlockAccumulator isolation across overlapping /stream/live.dsf HTTP reconnects
        let subA = UUID()
        let subB = UUID()
        final class ChunkBox: @unchecked Sendable {
            let lock = NSLock()
            var chunks: [Data] = []
            func append(_ d: Data) { lock.withLock { chunks.append(d) } }
            var snapshot: [Data] { lock.withLock { chunks } }
        }
        let boxA = ChunkBox()
        let boxB = ChunkBox()
        let controller = AudioEngineController.shared
        defer {
            controller.removeNetworkDSPStreamSubscriber(id: subA)
            controller.removeNetworkDSPStreamSubscriber(id: subB)
        }

        let chunkSize = 2048
        let srcL1 = [UInt8](repeating: 0x80, count: chunkSize) // MSB-first 0x80 -> LSB-first 0x01
        let srcR1 = [UInt8](repeating: 0x40, count: chunkSize) // MSB-first 0x40 -> LSB-first 0x02
        let srcL2 = [UInt8](repeating: 0xF0, count: chunkSize) // MSB-first 0xF0 -> LSB-first 0x0F
        let srcR2 = [UInt8](repeating: 0xAA, count: chunkSize) // MSB-first 0xAA -> LSB-first 0x55
        var scratch = [UInt8](repeating: 0, count: chunkSize * 2)

        controller.addNetworkDSPStreamSubscriber(id: subA, format: .dsf) { boxA.append($0) }
        srcL1.withUnsafeBufferPointer { lp in
            srcR1.withUnsafeBufferPointer { rp in
                scratch.withUnsafeMutableBufferPointer { sp in
                    controller.dispatchNetworkDSDPlanarBytes(
                        leftMSB: lp.baseAddress!,
                        rightMSB: rp.baseAddress!,
                        byteCountPerChannel: chunkSize,
                        scratch: sp.baseAddress!
                    )
                }
            }
        }
        XCTAssertEqual(boxA.snapshot.count, 0, "2048 bytes < 4096 DSF block size -> must buffer without premature emit")

        // Subscriber B connects mid-block before Subscriber A disconnects
        controller.addNetworkDSPStreamSubscriber(id: subB, format: .dsf) { boxB.append($0) }
        srcL2.withUnsafeBufferPointer { lp in
            srcR2.withUnsafeBufferPointer { rp in
                scratch.withUnsafeMutableBufferPointer { sp in
                    controller.dispatchNetworkDSDPlanarBytes(
                        leftMSB: lp.baseAddress!,
                        rightMSB: rp.baseAddress!,
                        byteCountPerChannel: chunkSize,
                        scratch: sp.baseAddress!
                    )
                }
            }
        }
        XCTAssertEqual(boxA.snapshot.count, 1, "Subscriber A reached 4096 bytes/ch -> must emit 1 complete 8192-byte DSF stereo block")
        XCTAssertEqual(boxA.snapshot.first?.count, 8192)
        XCTAssertEqual(boxB.snapshot.count, 0, "Subscriber B only received 2048 bytes/ch since joining -> must stay isolated")

        // Subscriber A closes; next 2048 bytes complete Subscriber B's very first 8192-byte DSF block cleanly from byte 0
        controller.removeNetworkDSPStreamSubscriber(id: subA)
        srcL1.withUnsafeBufferPointer { lp in
            srcR1.withUnsafeBufferPointer { rp in
                scratch.withUnsafeMutableBufferPointer { sp in
                    controller.dispatchNetworkDSDPlanarBytes(
                        leftMSB: lp.baseAddress!,
                        rightMSB: rp.baseAddress!,
                        byteCountPerChannel: chunkSize,
                        scratch: sp.baseAddress!
                    )
                }
            }
        }
        XCTAssertEqual(boxB.snapshot.count, 1)
        if let blockB = boxB.snapshot.first {
            XCTAssertEqual(blockB.count, 8192)
            // First 2048 bytes of L came from srcL2 (0xF0 -> 0x0F), next 2048 bytes of L from srcL1 (0x80 -> 0x01)
            XCTAssertEqual(blockB[0], 0x0F)
            XCTAssertEqual(blockB[2048], 0x01)
            // First 2048 bytes of R (offset 4096) came from srcR2 (0xAA -> 0x55), next 2048 from srcR1 (0x40 -> 0x02)
            XCTAssertEqual(blockB[4096], 0x55)
            XCTAssertEqual(blockB[4096 + 2048], 0x02)
        }
    }

    func testMultiTileBatchDSD512GovernorConvergesToM8WithoutStaleTelemetryCascade() {
        let executor = ParallelStereoSDMExecutor(
            profile: .balanced,
            rate: .dsd512,
            grid: .grid48k,
            trellisOrder: .m16,
            isiRegularizerEnabled: true
        )
        XCTAssertEqual(executor.effectiveTrellisOrder, .m16)

        // Simulate a 15-tile 192 kHz -> DSD512 batch (40 ms chunk) where M=16 initially exceeded budget (108% load),
        // while M=8 runs comfortably at 53% load (even if UI display smoother lastSmoothedCpuPct is still at 92%).
        var lastFastLoadPct = 108.0
        let simulatedTileLoadForOrder: (TrellisOrder) -> Double = { order in
            switch order {
            case .m16: return 108.0
            case .m8:  return 53.0
            case .m4:  return 31.0
            case .m1:  return 14.0
            }
        }

        for tileIdx in 0..<15 {
            let effectiveCushionPct = max(10.0, min(100.0, 100.0 - lastFastLoadPct * 0.80))
            let prevOrder = executor.effectiveTrellisOrder
            executor.updateRingBufferFillPressure(
                fillPercentage: effectiveCushionPct,
                recentLoadPercent: lastFastLoadPct
            )
            let didStep = (executor.effectiveTrellisOrder != prevOrder)
            let tileLoadPct = simulatedTileLoadForOrder(executor.effectiveTrellisOrder)
            if didStep {
                lastFastLoadPct = tileLoadPct
            } else {
                lastFastLoadPct = 0.5 * lastFastLoadPct + 0.5 * tileLoadPct
            }

            XCTAssertEqual(
                executor.effectiveTrellisOrder,
                .m8,
                "Tile \(tileIdx) in 15-tile 192 kHz batch must lock onto M=8 without cascading to M=4/M=1 or oscillating back to M=16"
            )
        }
        XCTAssertTrue(executor.isAdaptiveTrellisGovernorActive)
        XCTAssertEqual(executor.activeBranchCount, 16)
    }

    func testNOSMixableReleaseRateStepdownAndDistinctShapersVerification() {
        // 1. Exiting 705.6 / 768 kHz HQ NOS or DoP256 must NEVER leave a released USB DAC at > 192 kHz:
        let r1 = HALDeviceManager.resolveSafeMixableRestoreRateHz(
            deviceID: 0,
            currentNominalRateHz: 705_600.0,
            savedOriginalRateHz: 705_600.0,
            restoreOriginalSampleRate: false,
            preferredRestoreSampleRateHz: 88_200.0
        )
        XCTAssertEqual(r1, 88_200.0, "Live NOS -> Bit-Perfect switch during 88.2 kHz track must step DAC down to 88.2 kHz")

        let r2 = HALDeviceManager.resolveSafeMixableRestoreRateHz(
            deviceID: 0,
            currentNominalRateHz: 768_000.0,
            savedOriginalRateHz: nil,
            restoreOriginalSampleRate: false,
            preferredRestoreSampleRateHz: nil
        )
        XCTAssertEqual(r2, 48_000.0, "Releasing 768 kHz carrier with no preferred rate must step down to 48 kHz mixable PCM")

        let r3 = HALDeviceManager.resolveSafeMixableRestoreRateHz(
            deviceID: 0,
            currentNominalRateHz: 705_600.0,
            savedOriginalRateHz: 96_000.0,
            restoreOriginalSampleRate: false,
            preferredRestoreSampleRateHz: nil
        )
        XCTAssertEqual(r3, 96_000.0, "Releasing 705.6 kHz carrier when idle must restore pre-Hog <= 192 kHz sample rate")

        // 2. Verify all 4 NOSPCMDitherMode shapers produce distinct output streams & bit alignments on 32-bit USB wire:
        let frameCount = 1024
        var inL = [Double](repeating: 0.0, count: frameCount)
        var inR = [Double](repeating: 0.0, count: frameCount)
        let amp = pow(10.0, -70.0 / 20.0) // -70 dBFS quiet decay signal
        for i in 0..<frameCount {
            let phase = 2.0 * Double.pi * 997.0 * Double(i) / 705_600.0
            inL[i] = amp * sin(phase)
            inR[i] = amp * cos(phase)
        }

        var outputsByMode: [NOSPCMDitherMode: [Int32]] = [:]
        for mode in NOSPCMDitherMode.allCases {
            let ladderBits = NOSPCMDitherQuantizer.resolveEffectiveLadderBits(mode: mode, negotiatedHardwareBits: 32)
            var qL = NOSPCMDitherQuantizer(mode: mode, targetBits: ladderBits, sampleRateHz: 705_600, seed: 0x1234_5678_9ABC_DEF0)
            var qR = NOSPCMDitherQuantizer(mode: mode, targetBits: ladderBits, sampleRateHz: 705_600, seed: 0x0FED_CBA9_8765_4321)
            var outWords = [Int32](repeating: 0, count: frameCount * 2)
            inL.withUnsafeBufferPointer { lPtr in
                inR.withUnsafeBufferPointer { rPtr in
                    outWords.withUnsafeMutableBufferPointer { oPtr in
                        NOSPCMDitherQuantizer.quantizeStereoBlock(
                            left: lPtr.baseAddress!,
                            right: rPtr.baseAddress!,
                            frameCount: frameCount,
                            quantizerL: &qL,
                            quantizerR: &qR,
                            interleavedOut: oPtr.baseAddress!
                        )
                    }
                }
            }
            outputsByMode[mode] = outWords

            if mode == .lns15R2R20 || mode == .ns9R2R20 {
                XCTAssertEqual(ladderBits, 20)
                XCTAssertTrue(outWords.allSatisfy { ($0 & 0x0FFF) == 0 }, "\(mode) must zero lower 12 bits for 20-bit R-2R ladder")
            } else {
                XCTAssertEqual(ladderBits, 24)
                XCTAssertTrue(outWords.allSatisfy { ($0 & 0x00FF) == 0 }, "\(mode) must zero lower 8 bits for 24-bit ladder")
                XCTAssertTrue(outWords.contains { ($0 & 0x0F00) != 0 }, "\(mode) must actively populate bits 8..11 (21..24 MSB)")
            }
        }

        // Pairwise distinctness across all 4 modes:
        let modes = NOSPCMDitherMode.allCases
        for i in 0..<modes.count {
            for j in (i + 1)..<modes.count {
                XCTAssertNotEqual(
                    outputsByMode[modes[i]],
                    outputsByMode[modes[j]],
                    "NOS shapers \(modes[i].rawValue) and \(modes[j].rawValue) must produce distinct quantized streams"
                )
            }
        }

        // Switching 24-bit LNS15 -> 20-bit LNS15 R2R (same shaperOrder=15) must immediately reset error-feedback delay line:
        var liveQ = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 24, sampleRateHz: 705_600)
        _ = liveQ.quantizeSample(0.1234567)
        XCTAssertNotEqual(liveQ.err01, .zero)
        liveQ.mode = .lns15R2R20
        XCTAssertEqual(liveQ.err01, .zero, "Switching LNS15 24-bit <-> LNS15 20-bit must clear stale LSB-scaled error state")

        // 3. DSPPresetManager.configurationsMatch ignores DSD-only clockPolicy when comparing HQ NOS PCM presets:
        let nosA = EngineConfiguration(mode: .hqNOSPCM, clockPolicy: .adaptiveDualGrid, nosDitherMode: .lns15R2R20)
        let nosB = EngineConfiguration(mode: .hqNOSPCM, clockPolicy: .strictSACD44k1, nosDitherMode: .lns15R2R20)
        XCTAssertTrue(DSPPresetManager.configurationsMatch(nosA, nosB))

        let dsdA = EngineConfiguration(mode: .sdmDoP, clockPolicy: .adaptiveDualGrid)
        let dsdB = EngineConfiguration(mode: .sdmDoP, clockPolicy: .strictSACD44k1)
        XCTAssertFalse(DSPPresetManager.configurationsMatch(dsdA, dsdB))
    }

    func testDSD512Dynamic7ECPoleTrajectoryEntropyAndOverloadResilience() {
        // 1. Verify Fixed-(A, B) symplectic zero invariance & exact K2 nominal identity across all 6 DSD512 trajectories:
        for grid in [BaseClockGrid.grid44k1, .grid48k] {
            for profile in [SDM7Profile.transient, .balanced, .superWide] {
                let base = SDM7CoefficientBank.lookup(profile: profile, rate: .dsd512, grid: grid)
                let traj = SDM7DynamicECTrajectory.lookup(profile: profile, grid: grid)
                let atNominal = traj.coefficients(base: base, position: 2.0)

                XCTAssertEqual(atNominal.outOfBandGain, base.outOfBandGain, accuracy: 1e-14)
                XCTAssertEqual(atNominal.ff01.x, base.ff01.x, accuracy: 1e-14)
                XCTAssertEqual(atNominal.ff6IsiPad.x, base.ff6IsiPad.x, accuracy: 1e-14)
                XCTAssertEqual(atNominal.obs0_01.x, base.obs0_01.x, accuracy: 1e-14)
                XCTAssertEqual(atNominal.obs1_6Pad.x, base.obs1_6Pad.x, accuracy: 1e-14)

                var prevOBG = 0.0
                for step in 0...12 {
                    let pos = Double(step) * 0.25
                    let c = traj.coefficients(base: base, position: pos)
                    let sigmaA = c.aLink01.x / base.aLink01.x
                    XCTAssertGreaterThan(sigmaA, 0.25)
                    XCTAssertLessThan(sigmaA, 1.20)
                    XCTAssertEqual(c.b0 / base.b0, sigmaA, accuracy: 1e-15, "Full Covariant similarity D_full(sigma)=diag(sigma..sigma^7) must scale b0 by sigma")
                    XCTAssertEqual(c.cIntegrator01.x / base.cIntegrator01.x, sigmaA, accuracy: 1e-15, "Covariant similarity D_full(sigma) must scale a_k and c_k identically")
                    XCTAssertEqual(
                        c.gFeedback01.x * c.cIntegrator01.x,
                        base.gFeedback01.x * base.cIntegrator01.x,
                        accuracy: 1e-18,
                        "Resonator #1 unit-circle Chebyshev NTF zero g1*c1 must stay 100% invariant"
                    )
                    XCTAssertEqual(
                        c.gFeedback01.y * c.cIntegrator01.y,
                        base.gFeedback01.y * base.cIntegrator01.y,
                        accuracy: 1e-18,
                        "Resonator #2 unit-circle Chebyshev NTF zero g2*c2 must stay 100% invariant"
                    )
                    XCTAssertEqual(
                        c.gFeedback2Pad.x * c.cIntegrator2Pad.x,
                        base.gFeedback2Pad.x * base.cIntegrator2Pad.x,
                        accuracy: 1e-18,
                        "Resonator #3 unit-circle Chebyshev NTF zero g3*c3 must stay 100% invariant"
                    )
                    XCTAssertGreaterThan(c.outOfBandGain, prevOBG)
                    prevOBG = c.outOfBandGain
                }
            }
        }

        // 2. Quiet Micro-Dynamics (-26 dBFS): Dynamic 7EC glides to K3 (EC-Ultra OBG) and deepens closed-loop DSD512 SNR:
        let fsDSD = 22_579_200.0
        let log2N = 17
        let nFFT = 1 << log2N // 131,072
        let warmup = 65_536   // ~2.9 ms warmup so quiet tau=1.8ms reaches K3 steady cruise
        let totalQuiet = warmup + nFFT
        let quietAmp = pow(10.0, -26.0 / 20.0)
        let quietFreq = 7.0 * fsDSD / Double(nFFT) // ~1.206 kHz coherent bin
        var quietInput = [Double](repeating: 0.0, count: totalQuiet)
        for n in 0..<totalQuiet {
            quietInput[n] = quietAmp * sin(2.0 * Double.pi * quietFreq * Double(n) / fsDSD)
        }

        var modQuietStatic = TrellisViterbiModulator(
            profile: .balanced,
            rate: .dsd512,
            grid: .grid44k1,
            trellisOrder: .m8,
            tracebackDepth: 20,
            isiRegularizerEnabled: true,
            ditherAmplitude: 0.0,
            channelSeed: 0xEC51_2000_1111_2222,
            dynamicEC512Enabled: false
        )
        var modQuietDynamic = TrellisViterbiModulator(
            profile: .balanced,
            rate: .dsd512,
            grid: .grid44k1,
            trellisOrder: .m8,
            tracebackDepth: 20,
            isiRegularizerEnabled: true,
            ditherAmplitude: 0.0,
            channelSeed: 0xEC51_2000_1111_2222,
            dynamicEC512Enabled: true
        )
        var outQuietStatic = [UInt8](repeating: 0, count: totalQuiet / 8)
        var outQuietDynamic = [UInt8](repeating: 0, count: totalQuiet / 8)
        quietInput.withUnsafeBufferPointer { inPtr in
            outQuietStatic.withUnsafeMutableBufferPointer { stPtr in
                modQuietStatic.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: totalQuiet,
                    lookaheadSample: 0.0,
                    dsdOutputBytes: stPtr.baseAddress!
                )
            }
            outQuietDynamic.withUnsafeMutableBufferPointer { dynPtr in
                modQuietDynamic.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: totalQuiet,
                    lookaheadSample: 0.0,
                    dsdOutputBytes: dynPtr.baseAddress!
                )
            }
        }

        func unpackBits(_ bytes: [UInt8], offsetBytes: Int, countSamples: Int) -> [Double] {
            var bits = [Double](repeating: 0.0, count: countSamples)
            for bIdx in 0..<(countSamples / 8) {
                let byte = bytes[offsetBytes + bIdx]
                let base = bIdx &<< 3
                for bit in 0..<8 {
                    bits[base + bit] = (((byte >> (7 - bit)) & 1) == 1) ? 1.0 : -1.0
                }
            }
            return bits
        }

        let specStaticQuiet = measureClosedLoopSpectrum(
            bits: unpackBits(outQuietStatic, offsetBytes: warmup / 8, countSamples: nFFT),
            fsDSD: fsDSD,
            log2N: log2N
        )
        let specDynamicQuiet = measureClosedLoopSpectrum(
            bits: unpackBits(outQuietDynamic, offsetBytes: warmup / 8, countSamples: nFFT),
            fsDSD: fsDSD,
            log2N: log2N
        )
        print(String(
            format: "[DSD512 DYNAMIC 7EC QUIET -26dBFS] Static OBG=1.50 SNR=%.2f dB | Dynamic 7EC (maxOBG=%.3f, H2=%.4f bit/clk) SNR=%.2f dB (gain=%+.2f dB)",
            specStaticQuiet.snrDB,
            modQuietDynamic.dynamicEC512State.maxObservedOBG,
            modQuietDynamic.dynamicEC512State.shannonEntropyBitsPerClock,
            specDynamicQuiet.snrDB,
            specDynamicQuiet.snrDB - specStaticQuiet.snrDB
        ))
        XCTAssertGreaterThan(modQuietDynamic.dynamicEC512State.maxObservedOBG, 1.56, "Quiet passage must expand Balanced DSD512 OBG toward K3 (1.58)")
        XCTAssertGreaterThan(modQuietDynamic.dynamicEC512State.shannonEntropyBitsPerClock, 0.83, "Quiet 7th-order DSD512 bitstream must maintain healthy high-entropy switching (~0.88 bit/clk)")
        XCTAssertGreaterThan(specDynamicQuiet.snrDB, specStaticQuiet.snrDB + 1.0, "Dynamic 7EC quiet expansion must deepen closed-loop DSD512 SNR")

        // 3. Predictive Hot Transient & High-Slew Shield (-0.75 dBFS + 22 kHz transient -> calm recovery) on 7EC-Super:
        let introSamples = 16_384
        let burstSamples = 24_576
        let tailSamples = 49_152
        let totalBurstTest = introSamples + burstSamples + tailSamples
        var burstSignal = [Double](repeating: 0.0, count: totalBurstTest)
        for n in 0..<introSamples {
            burstSignal[n] = 0.08 * sin(2.0 * Double.pi * 1000.0 * Double(n) / fsDSD)
        }
        for n in 0..<burstSamples {
            let idx = introSamples + n
            // Steep -0.75 dBFS (~0.917) composite 1.5 kHz + 24 kHz transient wavefront
            let env = min(1.0, Double(n) / 128.0)
            let raw = 0.78 * sin(2.0 * Double.pi * 1500.0 * Double(n) / fsDSD)
                + 0.14 * sin(2.0 * Double.pi * 24_000.0 * Double(n) / fsDSD)
            burstSignal[idx] = env * max(-0.92, min(0.92, raw))
        }
        for n in 0..<tailSamples {
            let idx = introSamples + burstSamples + n
            burstSignal[idx] = 0.08 * sin(2.0 * Double.pi * 1000.0 * Double(idx) / fsDSD)
        }

        var modSuperStatic = TrellisViterbiModulator(
            profile: .superWide,
            rate: .dsd512,
            grid: .grid44k1,
            trellisOrder: .m8,
            tracebackDepth: 20,
            isiRegularizerEnabled: true,
            ditherAmplitude: 1.0e-7,
            channelSeed: 0xEC51_2000_3333_4444,
            dynamicEC512Enabled: false
        )
        var modSuperDynamic = TrellisViterbiModulator(
            profile: .superWide,
            rate: .dsd512,
            grid: .grid44k1,
            trellisOrder: .m8,
            tracebackDepth: 20,
            isiRegularizerEnabled: true,
            ditherAmplitude: 1.0e-7,
            channelSeed: 0xEC51_2000_3333_4444,
            dynamicEC512Enabled: true
        )
        var outBurstSt = [UInt8](repeating: 0, count: totalBurstTest / 8)
        var outBurstDyn = [UInt8](repeating: 0, count: totalBurstTest / 8)
        burstSignal.withUnsafeBufferPointer { inPtr in
            outBurstSt.withUnsafeMutableBufferPointer { stPtr in
                modSuperStatic.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: totalBurstTest,
                    lookaheadSample: 0.0,
                    dsdOutputBytes: stPtr.baseAddress!
                )
            }
            outBurstDyn.withUnsafeMutableBufferPointer { dynPtr in
                modSuperDynamic.processBlockToDSDBytes(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: totalBurstTest,
                    lookaheadSample: 0.0,
                    dsdOutputBytes: dynPtr.baseAddress!
                )
            }
        }
        let staticPeak = modSuperStatic.consumePeakIntegratorAmplitude()
        let dynamicPeak = modSuperDynamic.consumePeakIntegratorAmplitude()
        let ecStateAfter = modSuperDynamic.dynamicEC512State
        print(String(
            format: "[DSD512 DYNAMIC 7EC HOT BURST] Static 7EC-Super peak=%.3f | Dynamic 7EC peak=%.3f (minOBG=%.3f -> recoveredOBG=%.3f, H2=%.4f bit/clk)",
            staticPeak,
            dynamicPeak,
            ecStateAfter.minObservedOBG,
            ecStateAfter.currentOBG,
            ecStateAfter.shannonEntropyBitsPerClock
        ))
        XCTAssertLessThan(ecStateAfter.minObservedOBG, 1.50, "Dynamic 7EC must preemptively compress 7EC-Super OBG during -0.75 dBFS hot HF transient")
        XCTAssertGreaterThanOrEqual(ecStateAfter.currentOBG, 1.615, "Dynamic 7EC must smoothly recover OBG back to >= 1.62 after transient decays")
        XCTAssertLessThan(dynamicPeak, staticPeak, "Dynamic 7EC must reduce peak integrator stress during hot transient")
        XCTAssertLessThanOrEqual(dynamicPeak, 0.75, "Dynamic 7EC must keep 7th-order integrators purely linear (< 0.75) without saturation")
    }

    // MARK: - Regression: Rapid Track-Switch Rate Coalescing (96 kHz Pre-Inspect -> 88.2 kHz Live ALAC Without 705.6k/768k Ping-Pong)

    func testRapidTrackSwitch96kTo88k2CoalescesWithoutPingPongOscillation() async {
        let dlna = DLNADiscoveryManager.shared
        let controller = AudioEngineController.shared
        let tap = AudioProcessTapService.shared
        let prevActive = dlna.activeRendererUID
        let prevCfg = controller.currentConfigurationSnapshot()
        let prevTapFmt = tap.currentFormatSync()

        let renderer = DiscoveredDLNARenderer(
            id: "uuid:singxer-pingpong-regression",
            friendlyName: "AMR NAA Regression Endpoint",
            manufacturer: "Linux UPnP / MPD",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.89:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.89:49152/ctl/AVTransport")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff"
        )
        dlna.registerDevice(renderer)
        _ = dlna.selectRenderer(uid: renderer.id)

        // Prime device cache once before reconfiguration begins so non-blocking cache hit can be verified
        CoreAudioDeviceManager.shared.invalidateOutputDevicesCache()
        _ = CoreAudioDeviceManager.shared.getOutputDevices()

        var nosCfg = EngineConfiguration(mode: .hqNOSPCM)
        nosCfg.clockPolicy = .adaptiveDualGrid
        nosCfg.maxNOSPCMRateHz = 768_000
        nosCfg.nosDitherMode = .ns9R2R20
        nosCfg.zohCompensationEnabled = true

        await controller.updateConfiguration(nosCfg, inputSampleRateHz: 88_200)
        _ = tap.setFormatSync(sampleRate: 88_200, bitDepth: 24, notifyEngineOnRateChange: false)
        XCTAssertEqual(controller.latestTelemetrySnapshot().outputSampleRateHz, 705_600)

        controller.withStateLock {
            controller._simulatedHALSwitchDelayMsForTesting = 80
            controller._syncTapInTestingEnvironmentForTesting = true
            controller._reconfigurationHistoryForTesting.removeAll()
        }

        // Step 1 (t = 0 ms): PreInspectedTrackFormat guesses 96.0 kHz -> kicks off slow 80 ms 768 kHz reconfiguration
        controller.requestSourceSampleRateChange(96_000)
        tap.setFormat(sampleRate: 96_000, bitDepth: 24, notifyEngineOnRateChange: false)

        // Wait ~22 ms so the actor is mid-flight inside the synchronous 80 ms simulated PLL switch
        try? await Task.sleep(nanoseconds: 22_000_000)
        XCTAssertTrue(controller.isHardwareReconfigurationInFlight, "Simulated 80 ms PLL switch must still be in flight at +22 ms")

        // UI / status fast-path check: getOutputDevices() must return cached snapshot immediately without blocking
        let t0 = DispatchTime.now().uptimeNanoseconds
        _ = CoreAudioDeviceManager.shared.getOutputDevices()
        let elapsedQueryMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(elapsedQueryMs, 15.0, "getOutputDevices() must hit non-blocking cache while HAL reconfiguration is in flight")

        // Step 2 (t = +22 ms): Live ALAC decoder (ACCPEDecoderWrapper) locks real 88.2 kHz stream while 96 kHz switch is in flight
        controller.requestSourceSampleRateChange(88_200)
        tap.setFormat(sampleRate: 88_200, bitDepth: 24, notifyEngineOnRateChange: false)

        // Immediate non-isolated visibility: currentSourceSampleRateHz MUST already be 88,200 Hz before actor finishes 96 kHz pass!
        XCTAssertEqual(
            controller.currentSourceSampleRateHz,
            88_200,
            "requestSourceSampleRateChange must update currentSourceSampleRateHz synchronously without waiting for actor mailbox"
        )

        // Also inject a stale Engine->Tap 96 kHz sync and verify Tap rejects it instead of flipping back to 96 kHz or echoing
        _ = tap.setFormatSync(sampleRate: 96_000, notifyEngineOnRateChange: false, originatedFromDSPEngine: true)
        XCTAssertEqual(
            tap.currentFormatSync().sampleRate,
            88_200,
            "AudioProcessTapService must reject stale Engine->Tap 96 kHz sync when 88.2 kHz is already pending"
        )

        // Wait 380 ms (enough for >4 full 80 ms cycles if any 88.2k <-> 96k ping-pong feedback existed)
        try? await Task.sleep(nanoseconds: 380_000_000)

        let history = controller.withStateLock { controller._reconfigurationHistoryForTesting }
        let tel = controller.latestTelemetrySnapshot()
        XCTAssertEqual(controller.currentSourceSampleRateHz, 88_200)
        XCTAssertEqual(tap.currentFormatSync().sampleRate, 88_200)
        XCTAssertEqual(tel.inputSampleRateHz, 88_200)
        XCTAssertEqual(tel.outputSampleRateHz, 705_600)
        XCTAssertEqual(
            history,
            [96_000, 88_200],
            "96 kHz -> 88.2 kHz mid-switch override must coalesce cleanly in 2 passes with zero ping-pong oscillation (got \(history))"
        )

        // Cleanup before exiting so all resets complete deterministically
        controller.withStateLock {
            controller._simulatedHALSwitchDelayMsForTesting = 0
            controller._syncTapInTestingEnvironmentForTesting = false
            controller._reconfigurationHistoryForTesting.removeAll()
        }
        await controller.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
        dlna.stop()
        dlna.activeRendererUID = prevActive
        _ = tap.setFormatSync(sampleRate: prevTapFmt.sampleRate, bitDepth: prevTapFmt.bitDepth, notifyEngineOnRateChange: false)
        await controller.updateConfiguration(prevCfg)
    }

    func test48kHzSACDDoPTonalSpeedExactnessPrefillCushionAndDSD256GovernorHold() async {
        // 1a. SACD Reference presets (`builtin_dsd256_sacd`, `builtin_dsd64_spdif`) route 48 kHz onto SACD 44.1k (11.2896 / 2.8224 MHz via 256-tap ASRC),
        //     while Dual-Grid presets (`builtin_dsd256_super_metal`, `builtin_dsd128_transient`) route 48 kHz natively onto 48k DSD (12.288 / 6.144 MHz, 0 ASRC):
        let singxerRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000]
        for pid in ["builtin_dsd64_spdif", "builtin_dsd256_sacd"] {
            guard let preset = DSPPresetManager.builtInPresets.first(where: { $0.id == pid }) else {
                XCTFail("Missing built-in preset \(pid)")
                continue
            }
            XCTAssertEqual(preset.configuration.clockPolicy, .strictSACD44k1)
            let route48 = SampleRateRouter.resolveRoute(
                inputSampleRateHz: 48_000,
                configuration: preset.configuration,
                supportedDeviceSampleRates: singxerRates
            )
            XCTAssertEqual(route48.baseGrid, .grid44k1)
            XCTAssertTrue(route48.usesASRC)
            XCTAssertEqual(route48.dopCarrierRateHz % 44_100, 0)
        }

        for (pid, expectedLocalDoPCarrier, expectedLocalModHz, expectedUPnPNativeModHz) in [
            ("builtin_dsd128_transient", 352_800, 5_644_800, 6_144_000),
            ("builtin_dsd256_super_metal", 705_600, 11_289_600, 12_288_000)
        ] {
            guard let preset = DSPPresetManager.builtInPresets.first(where: { $0.id == pid }) else {
                XCTFail("Missing built-in preset \(pid)")
                continue
            }
            XCTAssertEqual(preset.configuration.clockPolicy, .adaptiveDualGrid)
            // Over local USB CoreAudio DoP (Singxer G2 -> I²S -> LAiV Harmony DAC 2), ALL DSD presets MUST lock to SACD 44.1k carriers!
            let route48LocalDoP = SampleRateRouter.resolveRoute(
                inputSampleRateHz: 48_000,
                configuration: preset.configuration,
                supportedDeviceSampleRates: singxerRates,
                allowDSD512: false
            )
            XCTAssertEqual(route48LocalDoP.effectiveMode, .sdmDoP)
            XCTAssertEqual(route48LocalDoP.baseGrid, .grid44k1)
            XCTAssertTrue(route48LocalDoP.usesASRC, "\(pid) over local USB DoP on 48 kHz must use SACD 44.1k carrier via 256-tap FP64 ASRC")
            XCTAssertEqual(route48LocalDoP.dopCarrierRateHz, expectedLocalDoPCarrier)
            XCTAssertEqual(route48LocalDoP.targetModulatorRateHz, expectedLocalModHz)

            // Over Network UPnP Native DSD (.dff/.dsf, allowDSD512 = true), adaptiveDualGrid unlocks 0-ASRC 48k Dual-Grid!
            let route48UPnP = SampleRateRouter.resolveRoute(
                inputSampleRateHz: 48_000,
                configuration: preset.configuration,
                supportedDeviceSampleRates: [],
                allowDSD512: true
            )
            XCTAssertEqual(route48UPnP.effectiveMode, .sdmDoP)
            XCTAssertEqual(route48UPnP.baseGrid, .grid48k)
            XCTAssertFalse(route48UPnP.usesASRC)
            XCTAssertEqual(route48UPnP.targetModulatorRateHz, expectedUPnPNativeModHz)
        }

        // 1b. Native Dual-Grid 48.0 kHz -> 12.288 MHz (768 kHz DoP, 0 ASRC): exact 256x integer sample count & 0.00 dB at 1 kHz / 20 kHz
        let dualGridSincM = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 32_768, maxInputFrames: 512)
        let dualBuf = AlignedPlanarDoubleBuffer(capacityFrames: 512 * 256 + 64)
        var dualInL = [Double](repeating: 0.0, count: 512)
        var dualInR = [Double](repeating: 0.0, count: 512)
        var dualSteadySamples = 0
        var dualPeak1k = 0.0
        var dualPeak20k = 0.0
        for blk in 0..<(64 + 64) {
            for i in 0..<512 {
                let n = blk * 512 + i
                dualInL[i] = 0.5 * sin(2.0 * Double.pi * 1_000.0 * Double(n) / 48_000.0)
                dualInR[i] = 0.5 * sin(2.0 * Double.pi * 20_000.0 * Double(n) / 48_000.0)
            }
            let produced = dualInL.withUnsafeBufferPointer { lp in
                dualInR.withUnsafeBufferPointer { rp in
                    dualGridSincM.oversampleStereoBlock(
                        inputL: lp.baseAddress!,
                        inputR: rp.baseAddress!,
                        inputFrames: 512,
                        inputRateHz: 48_000,
                        targetRateHz: 12_288_000,
                        outputBuffer: dualBuf
                    )
                }
            }
            if blk >= 64 {
                dualSteadySamples += produced
                if blk >= 120 {
                    for k in 0..<produced {
                        dualPeak1k = max(dualPeak1k, abs(dualBuf.left[k]))
                        dualPeak20k = max(dualPeak20k, abs(dualBuf.right[k]))
                    }
                }
            }
        }
        XCTAssertEqual(dualSteadySamples, 64 * 512 * 256, "48 kHz -> 12.288 MHz Dual-Grid must produce exact 256x integer DSD samples (0 sample drift)")
        XCTAssertEqual(20.0 * log10(max(dualPeak1k, 1e-18) / 0.5), 0.0, accuracy: 0.01)
        XCTAssertEqual(20.0 * log10(max(dualPeak20k, 1e-18) / 0.5), 0.0, accuracy: 0.01)

        // 2. Exact speed/duration & 1 kHz / 20 kHz tonal balance verification on 48.0 kHz -> 11.2896 MHz (DSD256 SACD DoP):
        //    48,000 input frames (= 1.000000 s) must yield 11,289,600 DSD samples (within filter startup latency, exact steady-state slope = 235.2x)
        //    and 0.00 dB passband flatness at both 1 kHz and 20 kHz:
        let amxMin = AccelerateAMXOversampler(phaseMode: .minimumPhase, tapsPerPhase: 1024, maxInputFrames: 512)
        let tile = 512
        let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile * 256 + 64)
        var inL = [Double](repeating: 0.0, count: tile)
        var inR = [Double](repeating: 0.0, count: tile)

        // Warmup 8 tiles, then measure exact output count over 160 tiles = 81,920 input frames @ 48 kHz:
        // Exact analytical output = 81,920 * (11,289,600 / 48,000) = 81,920 * 235.2 = 19,267,584 DSD samples (1,204,224 DoP frames)!
        var warmupDone = false
        var steadyInFrames = 0
        var steadyOutSamples = 0
        var peak1k = 0.0
        var peak20k = 0.0
        for blk in 0..<(8 + 160) {
            for i in 0..<tile {
                let n = blk * tile + i
                inL[i] = 0.5 * sin(2.0 * Double.pi * 1_000.0 * Double(n) / 48_000.0)
                inR[i] = 0.5 * sin(2.0 * Double.pi * 20_000.0 * Double(n) / 48_000.0)
            }
            let produced = inL.withUnsafeBufferPointer { lp in
                inR.withUnsafeBufferPointer { rp in
                    amxMin.oversampleStereoBlock(
                        inputL: lp.baseAddress!,
                        inputR: rp.baseAddress!,
                        inputFrames: tile,
                        inputRateHz: 48_000,
                        targetRateHz: 11_289_600,
                        outputBuffer: outBuf
                    )
                }
            }
            if blk == 7 {
                warmupDone = true
            } else if warmupDone {
                steadyInFrames += tile
                steadyOutSamples += produced
                if blk >= 150 {
                    for k in 0..<produced {
                        peak1k = max(peak1k, abs(outBuf.left[k]))
                        peak20k = max(peak20k, abs(outBuf.right[k]))
                    }
                }
            }
        }
        XCTAssertEqual(steadyInFrames, 81_920)
        // Fractional accumulator phase quantization is bounded to <= 32 DSD samples (< 2.8 microseconds over 1.706667 s = < 0.00017% = 0.00 cents):
        XCTAssertLessThanOrEqual(abs(steadyOutSamples - 19_267_584), 32, "48 kHz -> 11.2896 MHz ASRC must preserve exact 1:1 playback tempo (0.000% speed error)")
        let gain1kDB = 20.0 * log10(max(peak1k, 1e-18) / 0.5)
        let gain20kDB = 20.0 * log10(max(peak20k, 1e-18) / 0.5)
        XCTAssertEqual(gain1kDB, 0.0, accuracy: 0.01, "48 kHz ASRC 1 kHz level must match Bit-Perfect within 0.01 dB")
        XCTAssertEqual(gain20kDB, 0.0, accuracy: 0.02, "48 kHz ASRC 20 kHz HF air must match Bit-Perfect within 0.02 dB (no tonal roll-off)")

        // 3. Verify DSD256 DoP silence prefill exceeds 35% of outputRingBuffer (eliminating Tile #1 false M16 -> M8 drop)
        //    and DSD256 Adaptive Trellis Governor holds M8 without 32 <-> 16 oscillation when load >= 46%:
        let controller = AudioEngineController.shared
        let prevCfg = controller.currentConfigurationSnapshot()
        let dsd256Route = SampleRateRouteDecision(
            effectiveMode: .sdmDoP,
            inputSampleRateHz: 48_000,
            baseGrid: .grid44k1,
            dsdMultiplier: .dsd256,
            targetModulatorRateHz: 11_289_600,
            dopCarrierRateHz: 705_600,
            usesASRC: true,
            usesDXDBypass: false
        )
        controller.outputRingBuffer.reset()
        let startupPrefillFrames = max(16_384, (dsd256Route.dopCarrierRateHz * 3) / 10)
        await controller.prefillOutputSilence(route: dsd256Route, frames: startupPrefillFrames)
        XCTAssertGreaterThan(
            controller.outputRingBuffer.fillPercentage,
            38.0,
            "DSD256 DoP startup prefill must exceed 38% of outputRingBuffer (never clamped to 25%) so M=16 does not false-trip on Tile #1"
        )
        controller.outputRingBuffer.reset()

        let gov256 = ParallelStereoSDMExecutor(
            profile: .superWide,
            rate: .dsd256,
            grid: .grid44k1,
            trellisOrder: .m16,
            isiRegularizerEnabled: true
        )
        defer { gov256.shutdown() }
        XCTAssertEqual(gov256.effectiveTrellisOrder, .m16)
        // Healthy startup at 40% fill & 51% load must NOT step down M16 -> M8:
        gov256.updateRingBufferFillPressure(fillPercentage: 40.3, recentLoadPercent: 51.0)
        XCTAssertEqual(gov256.effectiveTrellisOrder, .m16)
        // Genuine CPU overload (>88%): steps down M16 -> M8 + 3-tile cooldown:
        gov256.updateRingBufferFillPressure(fillPercentage: 45.0, recentLoadPercent: 115.0)
        XCTAssertEqual(gov256.effectiveTrellisOrder, .m8)
        for _ in 0..<3 { gov256.updateRingBufferFillPressure(fillPercentage: 68.0, recentLoadPercent: 52.0) }
        // At M8 with 52% load (>= 46%), governor MUST hold M8 instead of oscillating back to M16 (which would spike >100%):
        gov256.updateRingBufferFillPressure(fillPercentage: 70.0, recentLoadPercent: 52.0)
        XCTAssertEqual(gov256.effectiveTrellisOrder, .m8)
        // Once background load drops (< 46%) and cushion >= 62%, M16 restores cleanly:
        gov256.updateRingBufferFillPressure(fillPercentage: 70.0, recentLoadPercent: 38.0)
        XCTAssertEqual(gov256.effectiveTrellisOrder, .m16)

        await controller.updateConfiguration(prevCfg)
    }

    func testHQNOSPresetsReferenceGainParityAndModeSafeHeadroomCap() {
        let builtInMap = Dictionary(uniqueKeysWithValues: DSPPresetManager.builtInPresets.map { ($0.id, $0) })
        guard let nos24Preset = builtInMap["builtin_hq_nos_r2r"],
              let nos20Preset = builtInMap["builtin_hq_nos_r2r20_minphase"] else {
            XCTFail("Built-in HQ NOS presets must exist")
            return
        }

        // 1. Both HQ NOS factory presets use -0.5 dB reference PCM headroom (matching HeadroomISPProcessor.ispCeiling = 0.94406,
        //    eliminating the unnecessary -3.0 dB 1-bit SDM modulator attenuation on linear multi-bit R2R PCM):
        XCTAssertEqual(nos24Preset.configuration.headroomDB, -0.5, accuracy: 0.001)
        XCTAssertEqual(nos20Preset.configuration.headroomDB, -0.5, accuracy: 0.001)

        // 2. Mode-safe headroom cap verification:
        //    - 16x oversampled HQ NOS (48 -> 768 kHz) with ZOH allows up to -0.05 dB (never artificially clamping -0.5 dB down to -1.1 dB!)
        let cap16x = AudioEngineController.computeModeSafeHeadroomCapGain(
            effectiveMode: .hqNOSPCM,
            inputRateHz: 48_000,
            targetRateHz: 768_000,
            deClipMode: .off,
            zohEnabled: true
        )
        XCTAssertGreaterThan(cap16x, 0.99, "16x HQ NOS ZOH cap must not clamp -0.5 dB reference level")

        //    - Direct 1:1 unfiltered pass (768 -> 768 kHz) retains -1.1 dB step guard
        let cap1x = AudioEngineController.computeModeSafeHeadroomCapGain(
            effectiveMode: .hqNOSPCM,
            inputRateHz: 768_000,
            targetRateHz: 768_000,
            deClipMode: .off,
            zohEnabled: true
        )
        XCTAssertEqual(cap1x, 0.8810488735547721, accuracy: 1.0e-9)

        //    - 1-bit SDM7 (.sdmDoP) enforces <= -2.0 dB (0.794328) stability guard even if raw JSON sets headroomDB = 0.0
        let capSDM = AudioEngineController.computeModeSafeHeadroomCapGain(
            effectiveMode: .sdmDoP,
            inputRateHz: 48_000,
            targetRateHz: 12_288_000,
            deClipMode: .off,
            zohEnabled: false
        )
        XCTAssertEqual(capSDM, 0.7943282347242815, accuracy: 1.0e-9)

        // 3. End-to-end 1 kHz 0 dBFS-referenced sine wave parity across both HQ NOS presets (24-bit Sinc-M & 20-bit R2R AMX Min-Phase):
        let inRate = 48_000
        let outRate = 768_000
        let tile = 512
        let refAmp = 0.99 // -0.087 dBFS full-scale non-overshooting sine

        for preset in [nos24Preset, nos20Preset] {
            let cfg = preset.configuration
            let headroom = HeadroomISPProcessor(headroomDB: cfg.headroomDB, ispProtectionEnabled: cfg.ispProtectionEnabled)
            let backend: OversamplerBackend = (cfg.oversamplerBackend == .metalOverlapSave)
                ? MetalOverlapSaveOversampler(phaseMode: cfg.phaseMode, tapsPerPhase: 2048, maxInputFrames: tile)
                : AccelerateAMXOversampler(phaseMode: cfg.phaseMode, tapsPerPhase: 1024, maxInputFrames: tile)
            var zoh = NOSZOHCompensator()
            let tpLimiter = NOSTruePeakOversampledLimiter(sampleRateHz: outRate)
            var qL = NOSPCMDitherQuantizer(mode: cfg.nosDitherMode, targetBits: cfg.nosDitherMode.preferredLadderBits, sampleRateHz: outRate)
            var qR = NOSPCMDitherQuantizer(mode: cfg.nosDitherMode, targetBits: cfg.nosDitherMode.preferredLadderBits, sampleRateHz: outRate)

            let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile)
            let osBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile * 16 + 64)
            let packed = UnsafeMutablePointer<Int32>.allocate(capacity: (tile * 16 + 64) * 2)
            defer { packed.deallocate() }

            var steadyPeakS32Norm = 0.0
            for blk in 0..<24 {
                for i in 0..<tile {
                    let s = refAmp * sin(2.0 * Double.pi * 1_000.0 * Double(blk * tile + i) / Double(inRate))
                    inBuf.left[i] = s
                    inBuf.right[i] = s
                }
                headroom.processPlanarDoubleInPlace(
                    left: inBuf.left,
                    right: inBuf.right,
                    frameCount: tile,
                    maxLinearGainCap: cap16x,
                    applyPreISPStage: false
                )
                let osFrames = backend.oversampleStereoBlock(
                    inputL: inBuf.left,
                    inputR: inBuf.right,
                    inputFrames: tile,
                    inputRateHz: inRate,
                    targetRateHz: outRate,
                    outputBuffer: osBuf
                )
                zoh.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames, phaseMode: cfg.phaseMode)
                tpLimiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames)
                NOSPCMDitherQuantizer.quantizeStereoBlock(
                    left: osBuf.left,
                    right: osBuf.right,
                    frameCount: osFrames,
                    quantizerL: &qL,
                    quantizerR: &qR,
                    interleavedOut: packed
                )
                if blk >= 16 {
                    for k in 0..<osFrames {
                        let normL = abs(Double(packed[k * 2])) / 2147483648.0
                        steadyPeakS32Norm = max(steadyPeakS32Norm, normL)
                    }
                }
            }

            let gainVsBitPerfectDB = 20.0 * log10(max(steadyPeakS32Norm, 1.0e-15) / refAmp)
            XCTAssertEqual(
                gainVsBitPerfectDB,
                -0.5,
                accuracy: 0.03,
                "Preset \(preset.id) S32_LE output must sit at -0.50 dB (±0.03 dB) relative to Bit-Perfect (got \(gainVsBitPerfectDB) dB)"
            )
            XCTAssertEqual(
                headroom.ispClipCount + tpLimiter.ispClipCount,
                0,
                "Preset \(preset.id) at -0.5 dB headroom must not false-trigger ISP limiter on clean <= 0 dBFS sine waves"
            )
        }
    }

    func testHQNOSPostOversamplerTruePeakLimiterAt0AndMinus05dB() {
        let inRate = 44_100
        let outRate = 705_600
        let tile = 512

        // Part A: At BOTH 0.0 dB and -0.5 dB headroom, a full-scale 0.0 dBFS (amplitude 1.000) 19 kHz clean sine wave
        // must pass with ZERO ISP limiter triggers (0 false ducking at 0.0 dB!) and exact linear level.
        for (headroomDB, zohOn, expectedDB) in [(0.0, true, -0.04), (0.0, false, -0.02), (-0.5, true, -0.49)] {
            let cap = AudioEngineController.computeModeSafeHeadroomCapGain(
                effectiveMode: .hqNOSPCM,
                inputRateHz: inRate,
                targetRateHz: outRate,
                deClipMode: .off,
                zohEnabled: zohOn
            )
            let headroom = HeadroomISPProcessor(headroomDB: headroomDB, ispProtectionEnabled: true)
            let oversampler = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 2048, maxInputFrames: tile)
            var zoh = NOSZOHCompensator()
            let tpLimiter = NOSTruePeakOversampledLimiter(sampleRateHz: outRate)

            let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile)
            let osBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile * 16 + 64)

            var steadyPeak = 0.0
            for blk in 0..<20 {
                for i in 0..<tile {
                    let gIdx = blk * tile + i
                    // Smooth 512-sample cosine ramp on block 0 (eliminating unwindowed t=0 Heaviside step Gibbs transient),
                    // then full-scale 1.000000 (0.0 dBFS) 19 kHz continuous wave for blocks 1..19:
                    let env: Double = (gIdx < tile)
                        ? (0.5 * (1.0 - cos(Double.pi * Double(gIdx) / Double(tile))))
                        : 1.0
                    let s = env * sin(2.0 * Double.pi * 19_000.0 * Double(gIdx) / Double(inRate))
                    inBuf.left[i] = s
                    inBuf.right[i] = -s
                }
                headroom.processPlanarDoubleInPlace(
                    left: inBuf.left,
                    right: inBuf.right,
                    frameCount: tile,
                    maxLinearGainCap: cap,
                    applyPreISPStage: false
                )
                let osFrames = oversampler.oversampleStereoBlock(
                    inputL: inBuf.left,
                    inputR: inBuf.right,
                    inputFrames: tile,
                    inputRateHz: inRate,
                    targetRateHz: outRate,
                    outputBuffer: osBuf
                )
                if zohOn {
                    zoh.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames, phaseMode: .linearPhase)
                }
                tpLimiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames)
                if blk >= 14 {
                    for k in 0..<osFrames {
                        steadyPeak = max(steadyPeak, max(abs(osBuf.left[k]), abs(osBuf.right[k])))
                    }
                }
            }

            XCTAssertEqual(
                tpLimiter.ispClipCount,
                0,
                "Clean 0.0 dBFS 19 kHz sine at headroom=\(headroomDB) dB (ZOH=\(zohOn)) must never false-trigger ISP limiter"
            )
            let actualDB = 20.0 * log10(max(steadyPeak, 1.0e-15))
            XCTAssertEqual(actualDB, expectedDB, accuracy: 0.03)
        }

        // Part B: Brutal +3.01 .. +3.8 dBTP brickwalled Fs/4 & Gibbs transient bursts at BOTH 0.0 dB and -0.5 dB headroom
        // across Sinc-M Linear-Phase (24-bit LNS15) & AMX Min-Phase (20-bit R2R LNS15):
        // must guarantee 0.00% hard clipping (<= ceiling = -0.01 dBFS), valid 20-bit <<12 masking, and clean recovery to unity!
        let cases: [(Double, OversamplerPhaseMode, Bool, NOSPCMDitherMode)] = [
            (0.0, .linearPhase, true, .lns15),
            (-0.5, .linearPhase, true, .lns15),
            (0.0, .minimumPhase, false, .lns15R2R20),
            (-0.5, .minimumPhase, false, .lns15R2R20)
        ]

        for (headroomDB, phaseMode, useMetal, ditherMode) in cases {
            let cap = AudioEngineController.computeModeSafeHeadroomCapGain(
                effectiveMode: .hqNOSPCM,
                inputRateHz: inRate,
                targetRateHz: outRate,
                deClipMode: .off,
                zohEnabled: true
            )
            let headroom = HeadroomISPProcessor(headroomDB: headroomDB, ispProtectionEnabled: true)
            let oversampler: OversamplerBackend = useMetal
                ? MetalOverlapSaveOversampler(phaseMode: phaseMode, tapsPerPhase: 2048, maxInputFrames: tile)
                : AccelerateAMXOversampler(phaseMode: phaseMode, tapsPerPhase: 1024, maxInputFrames: tile)
            var zoh = NOSZOHCompensator()
            let tpLimiter = NOSTruePeakOversampledLimiter(sampleRateHz: outRate)
            let ladderBits = ditherMode.preferredLadderBits
            var qL = NOSPCMDitherQuantizer(mode: ditherMode, targetBits: ladderBits, sampleRateHz: outRate)
            var qR = NOSPCMDitherQuantizer(mode: ditherMode, targetBits: ladderBits, sampleRateHz: outRate)

            let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile)
            let osBuf = AlignedPlanarDoubleBuffer(capacityFrames: tile * 16 + 64)
            let packed = UnsafeMutablePointer<Int32>.allocate(capacity: (tile * 16 + 64) * 2)
            defer { packed.deallocate() }

            var maxRawPreLimiterPeak = 0.0
            var maxPostLimiterSamplePeak = 0.0
            var maxPostLimiter4xTruePeak = 0.0
            var recoverySteadyPeak = 0.0

            let fullScalePosRailS32: Int32 = Int32(bitPattern: UInt32((1 << (ladderBits - 1)) - 1) << (32 - ladderBits))
            let fullScaleNegRailS32: Int32 = Int32.min
            var railHitCount = 0

            for blk in 0..<24 {
                for i in 0..<tile {
                    let gIdx = blk * tile + i
                    if blk < 12 {
                        // Alternating brickwalled Fs/4 [+1, +1, -1, -1] (+3.01 dBTP) punctuated by polarity reversals (+3.8 dBTP Gibbs)
                        let burstFlip = ((gIdx / 37) % 2 == 0) ? 1.0 : -1.0
                        let sign = (((gIdx / 2) % 2) == 0) ? 1.0 : -1.0
                        let v = sign * burstFlip
                        inBuf.left[i] = v
                        inBuf.right[i] = -v
                    } else {
                        // Quiet -6 dBFS 1 kHz recovery tail to verify limiter smoothly returns to exact unity (gain == 1.0)
                        let s = 0.5 * sin(2.0 * Double.pi * 1_000.0 * Double(gIdx) / Double(inRate))
                        inBuf.left[i] = s
                        inBuf.right[i] = s
                    }
                }

                headroom.processPlanarDoubleInPlace(
                    left: inBuf.left,
                    right: inBuf.right,
                    frameCount: tile,
                    maxLinearGainCap: cap,
                    applyPreISPStage: false
                )
                let osFrames = oversampler.oversampleStereoBlock(
                    inputL: inBuf.left,
                    inputR: inBuf.right,
                    inputFrames: tile,
                    inputRateHz: inRate,
                    targetRateHz: outRate,
                    outputBuffer: osBuf
                )
                zoh.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames, phaseMode: phaseMode)

                for k in 0..<osFrames {
                    maxRawPreLimiterPeak = max(maxRawPreLimiterPeak, max(abs(osBuf.left[k]), abs(osBuf.right[k])))
                }

                tpLimiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames)

                for k in 0..<osFrames {
                    maxPostLimiterSamplePeak = max(maxPostLimiterSamplePeak, max(abs(osBuf.left[k]), abs(osBuf.right[k])))
                    if k >= 3 {
                        let tp = HeadroomISPProcessor.estimateTruePeak4x(
                            x0: osBuf.left[k - 3],
                            x1: osBuf.left[k - 2],
                            x2: osBuf.left[k - 1],
                            x3: osBuf.left[k]
                        )
                        maxPostLimiter4xTruePeak = max(maxPostLimiter4xTruePeak, tp)
                    }
                }
                if blk >= 20 {
                    for k in 0..<osFrames {
                        recoverySteadyPeak = max(recoverySteadyPeak, abs(osBuf.left[k]))
                    }
                }

                NOSPCMDitherQuantizer.quantizeStereoBlock(
                    left: osBuf.left,
                    right: osBuf.right,
                    frameCount: osFrames,
                    quantizerL: &qL,
                    quantizerR: &qR,
                    interleavedOut: packed
                )
                for k in 0..<(osFrames * 2) {
                    let w = packed[k]
                    if w == fullScalePosRailS32 || w == fullScaleNegRailS32 {
                        railHitCount += 1
                    }
                    if ladderBits == 20 {
                        XCTAssertEqual(UInt32(bitPattern: w) & 0xFFF, 0, "20-bit R2R LSBs [11:0] must remain strictly zero under ISP limiting")
                    }
                }
            }

            XCTAssertGreaterThan(maxRawPreLimiterPeak, 1.30, "Brickwalled Fs/4 + Gibbs signal must exceed +2.3 dBTP pre-limiter")
            XCTAssertGreaterThan(tpLimiter.ispClipCount, 0, "Post-oversampler True-Peak limiter must detect and attenuate +3 dBTP bursts")
            XCTAssertLessThanOrEqual(
                maxPostLimiterSamplePeak,
                NOSTruePeakOversampledLimiter.defaultCeiling + 1.0e-12,
                "Post-limiter sample peak must never exceed -0.01 dBFS ceiling (\(maxPostLimiterSamplePeak))"
            )
            XCTAssertLessThan(
                maxPostLimiter4xTruePeak,
                1.0,
                "Post-limiter 4x reconstructed True Peak at 705.6 kHz must stay strictly < 1.0 (\(maxPostLimiter4xTruePeak))"
            )
            XCTAssertEqual(
                railHitCount,
                0,
                "LNS15 (\(ladderBits)-bit) output must suffer ZERO hard-rail digital clipping hits at headroom=\(headroomDB) dB"
            )
            let expectedRecoveryPeak = 0.5 * min(pow(10.0, headroomDB / 20.0), cap)
            XCTAssertEqual(
                recoverySteadyPeak,
                expectedRecoveryPeak,
                accuracy: 0.004,
                "Limiter must smoothly recover to 100% unity gain after transient burst ends"
            )
        }
    }

    func testSPSCRingBufferConcurrentConsumerDiscardAndCorruptedIndexGuardNeverWrapAround() {
        let ring = SPSCStereoFloatRingBuffer(minimumFrameCapacity: 4096)
        let stopFlag = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        stopFlag.initialize(to: 0)
        defer {
            stopFlag.deinitialize(count: 1)
            stopFlag.deallocate()
        }

        let producerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            let tileL = [Float](repeating: 0.125, count: 256)
            let tileR = [Float](repeating: -0.125, count: 256)
            tileL.withUnsafeBufferPointer { lp in
                tileR.withUnsafeBufferPointer { rp in
                    while amr_atomic_load_u32_acquire(stopFlag) == 0 {
                        _ = ring.writePlanar(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: 256)
                    }
                }
            }
            producerDone.signal()
        }

        var outL = [Float](repeating: 0.0, count: 512)
        var outR = [Float](repeating: 0.0, count: 512)
        for iter in 0..<2_000 {
            let avail = ring.availableFramesToRead
            XCTAssertLessThanOrEqual(avail, ring.frameCapacity, "SPSC availableFramesToRead must never exceed frameCapacity")
            if iter % 5 == 0 {
                let discarded = ring.discardAvailableForConsumer()
                XCTAssertLessThanOrEqual(discarded, ring.frameCapacity)
            } else {
                let got = outL.withUnsafeMutableBufferPointer { dl in
                    outR.withUnsafeMutableBufferPointer { dr in
                        ring.readPlanar(intoLeft: dl.baseAddress!, intoRight: dr.baseAddress!, maxFrames: 512)
                    }
                }
                XCTAssertLessThanOrEqual(got, 512)
            }
        }

        amr_atomic_store_u32_release(stopFlag, 1)
        producerDone.wait()

        // Synthetic index corruption (`writeIndex - readIndex >> frameCapacity`, simulating an illegal external writeIndex race):
        // Consumer MUST detect `diff > frameCapacity`, self-heal `readIndex = writeIndex`, and return 0 frames (zero stale garbage replay!).
        amr_atomic_store_i64_release(ring.indicesPtr.readIndexAtomicPtr, 0)
        amr_atomic_store_i64_release(ring.indicesPtr.writeIndexAtomicPtr, Int64(ring.frameCapacity * 100 + 512))
        XCTAssertEqual(ring.availableFramesToRead, 0)
        let healedRead = outL.withUnsafeMutableBufferPointer { dl in
            outR.withUnsafeMutableBufferPointer { dr in
                ring.readPlanar(intoLeft: dl.baseAddress!, intoRight: dr.baseAddress!, maxFrames: 512)
            }
        }
        XCTAssertEqual(healedRead, 0, "Corrupted index delta > capacity must self-heal to 0 rather than wrap-reading stale audio")
        XCTAssertEqual(
            amr_atomic_load_i64_acquire(ring.indicesPtr.readIndexAtomicPtr),
            amr_atomic_load_i64_acquire(ring.indicesPtr.writeIndexAtomicPtr)
        )
    }

    func testHQNOSPCMPipelineSanitizesNaNInfAndExtremeSpikesWithoutUPOLSFDLPoisoning() {
        let inFrames = 512
        let inRate = 88_200
        let outRate = 705_600 // 8x (88.2 -> 705.6 kHz, Mad World HQ NOS PCM!)
        let maxOutFrames = inFrames * 8

        let headroom = HeadroomISPProcessor(headroomDB: -0.5, ispProtectionEnabled: true)
        let oversampler = AccelerateAMXOversampler(phaseMode: .linearPhase, tapsPerPhase: 1024, maxInputFrames: inFrames)
        var zoh = NOSZOHCompensator()
        let tpLimiter = NOSTruePeakOversampledLimiter(sampleRateHz: outRate)
        var qL = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 20, sampleRateHz: outRate, seed: 0x1357_2468_ACE0_9753)
        var qR = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 20, sampleRateHz: outRate, seed: 0x2468_ACE0_1357_9753)

        var rawFloatL = [Float](repeating: 0.0, count: inFrames)
        var rawFloatR = [Float](repeating: 0.0, count: inFrames)
        // Inject quiet NaN (which ARM64 `vDSP_maxmgv` FMAXNM alone would miss!), ±Inf, and 1e30 integer-reinterpreted garbage
        rawFloatL[17] = Float.nan
        rawFloatL[128] = Float.infinity
        rawFloatL[333] = 1.0e30
        rawFloatR[42] = -Float.infinity
        rawFloatR[250] = -4.5e28
        rawFloatR[500] = Float.nan

        rawFloatL.withUnsafeMutableBufferPointer { lp in
            rawFloatR.withUnsafeMutableBufferPointer { rp in
                AudioEngineController.sanitizeCapturedFloat32TileInPlace(
                    left: lp.baseAddress!,
                    right: rp.baseAddress!,
                    frameCount: inFrames
                )
            }
        }
        for i in 0..<inFrames {
            XCTAssertTrue(rawFloatL[i].isFinite && abs(rawFloatL[i]) <= 8.0)
            XCTAssertTrue(rawFloatR[i].isFinite && abs(rawFloatR[i]) <= 8.0)
        }

        // Also test direct FP64 poisoning defense inside `HeadroomISPProcessor(applyPreISPStage: false)` -> `UPOLS` -> `LNS15`!
        let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: inFrames)
        let osBuf = AlignedPlanarDoubleBuffer(capacityFrames: maxOutFrames + 64)
        let packed = UnsafeMutablePointer<Int32>.allocate(capacity: (maxOutFrames + 64) * 2)
        defer { packed.deallocate() }

        for i in 0..<inFrames {
            inBuf.left[i] = 0.0
            inBuf.right[i] = 0.0
        }
        inBuf.left[10] = Double.nan
        inBuf.left[99] = 1.0e40
        inBuf.right[20] = -Double.infinity

        let cap = AudioEngineController.computeModeSafeHeadroomCapGain(
            effectiveMode: .hqNOSPCM,
            inputRateHz: inRate,
            targetRateHz: outRate,
            deClipMode: .off,
            zohEnabled: true
        )
        headroom.processPlanarDoubleInPlace(
            left: inBuf.left,
            right: inBuf.right,
            frameCount: inFrames,
            maxLinearGainCap: cap,
            applyPreISPStage: false // HQ NOS PCM disables pre-ISP stage!
        )
        let osFrames1 = oversampler.oversampleStereoBlock(
            inputL: inBuf.left,
            inputR: inBuf.right,
            inputFrames: inFrames,
            inputRateHz: inRate,
            targetRateHz: outRate,
            outputBuffer: osBuf
        )
        XCTAssertEqual(osFrames1, maxOutFrames)
        for k in 0..<osFrames1 {
            XCTAssertEqual(osBuf.left[k], 0.0, accuracy: 1.0e-12, "Sanitized corrupt block must not poison UPOLS FDL")
            XCTAssertEqual(osBuf.right[k], 0.0, accuracy: 1.0e-12, "Sanitized corrupt block must not poison UPOLS FDL")
        }

        // Feed clean -6 dBFS 1 kHz sine immediately afterwards through the SAME `UPOLS` FDL state and verify clean finite output!
        for block in 0..<6 {
            for i in 0..<inFrames {
                let n = block * inFrames + i
                let s = 0.5 * sin(2.0 * Double.pi * 1000.0 * Double(n) / Double(inRate))
                inBuf.left[i] = s
                inBuf.right[i] = s
            }
            headroom.processPlanarDoubleInPlace(
                left: inBuf.left,
                right: inBuf.right,
                frameCount: inFrames,
                maxLinearGainCap: cap,
                applyPreISPStage: false
            )
            let osFrames = oversampler.oversampleStereoBlock(
                inputL: inBuf.left,
                inputR: inBuf.right,
                inputFrames: inFrames,
                inputRateHz: inRate,
                targetRateHz: outRate,
                outputBuffer: osBuf
            )
            zoh.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames, phaseMode: .linearPhase)
            tpLimiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: osFrames)
            NOSPCMDitherQuantizer.quantizeStereoBlock(
                left: osBuf.left,
                right: osBuf.right,
                frameCount: osFrames,
                quantizerL: &qL,
                quantizerR: &qR,
                interleavedOut: packed
            )
            for k in 0..<osFrames {
                XCTAssertTrue(osBuf.left[k].isFinite && abs(osBuf.left[k]) < 1.0)
                XCTAssertTrue(osBuf.right[k].isFinite && abs(osBuf.right[k]) < 1.0)
            }
        }
    }

    func testHQNOSPCMResolvesStrictSynchronousPowerOfTwoGridAcrossAllTiers() {
        let fullUSBDACRates: [Double] = [
            44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000
        ]
        for supported in [[], fullUSBDACRates] {
            // 44.1 kHz & 88.2 kHz (`So Far Gone`) & 176.4 kHz must NEVER cross into 192 / 384 / 768 kHz (48k grid)
            for inRate in [44_100, 88_200, 176_400] {
                var cfg192 = EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 192_000)
                let r176 = SampleRateRouter.resolveRoute(inputSampleRateHz: inRate, configuration: cfg192, supportedDeviceSampleRates: supported)
                XCTAssertEqual(r176.baseGrid, .grid44k1)
                XCTAssertEqual(r176.targetModulatorRateHz, 176_400, "in=\(inRate) at NOS tier 176.4/192 must lock to 176400 Hz, never 192000 Hz")
                XCTAssertEqual(r176.targetModulatorRateHz % inRate, 0)

                cfg192.maxNOSPCMRateHz = 384_000
                let r352 = SampleRateRouter.resolveRoute(inputSampleRateHz: inRate, configuration: cfg192, supportedDeviceSampleRates: supported)
                XCTAssertEqual(r352.baseGrid, .grid44k1)
                XCTAssertEqual(r352.targetModulatorRateHz, 352_800, "in=\(inRate) at NOS tier 352.8/384 must lock to 352800 Hz, never 384000 Hz")
                XCTAssertEqual(r352.targetModulatorRateHz % inRate, 0)

                cfg192.maxNOSPCMRateHz = 768_000
                let r705 = SampleRateRouter.resolveRoute(inputSampleRateHz: inRate, configuration: cfg192, supportedDeviceSampleRates: supported)
                XCTAssertEqual(r705.baseGrid, .grid44k1)
                XCTAssertEqual(r705.targetModulatorRateHz, 705_600)
                XCTAssertEqual(r705.targetModulatorRateHz % inRate, 0)
            }

            // Local DXD 352.8 kHz file at tier 176.4/192 or 352.8/384 must stay 1:1 at 352,800 Hz (never cross to 384,000 Hz)
            for tier in [192_000, 384_000] {
                let cfgDXD = EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: tier)
                let rDXD = SampleRateRouter.resolveRoute(inputSampleRateHz: 352_800, configuration: cfgDXD, supportedDeviceSampleRates: supported)
                XCTAssertEqual(rDXD.targetModulatorRateHz, 352_800)
            }

            // 48 kHz, 96 kHz (`WINNER`), 192 kHz must resolve strictly on 48k synchronous grid (192 / 384 / 768 kHz)
            for inRate in [48_000, 96_000, 192_000] {
                let r192 = SampleRateRouter.resolveRoute(
                    inputSampleRateHz: inRate,
                    configuration: EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 192_000),
                    supportedDeviceSampleRates: supported
                )
                XCTAssertEqual(r192.baseGrid, .grid48k)
                XCTAssertEqual(r192.targetModulatorRateHz, 192_000)
                XCTAssertEqual(r192.targetModulatorRateHz % inRate, 0)

                let r384 = SampleRateRouter.resolveRoute(
                    inputSampleRateHz: inRate,
                    configuration: EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 384_000),
                    supportedDeviceSampleRates: supported
                )
                XCTAssertEqual(r384.baseGrid, .grid48k)
                XCTAssertEqual(r384.targetModulatorRateHz, 384_000)
                XCTAssertEqual(r384.targetModulatorRateHz % inRate, 0)

                let r768 = SampleRateRouter.resolveRoute(
                    inputSampleRateHz: inRate,
                    configuration: EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 768_000),
                    supportedDeviceSampleRates: supported
                )
                XCTAssertEqual(r768.baseGrid, .grid48k)
                XCTAssertEqual(r768.targetModulatorRateHz, 768_000)
                XCTAssertEqual(r768.targetModulatorRateHz % inRate, 0)
            }
        }
    }

    func testCoreAudioSetFormatBlocksHoggedDACCarrierFromPoisoningDSPSourceRate() async {
        let controller = AudioEngineController.shared
        let prevCfg = controller.currentConfigurationSnapshot()
        let prevRate = controller.currentSourceSampleRateHz
        let hadActiveDLNA = DLNADiscoveryManager.shared.hasActiveRenderer
        if hadActiveDLNA {
            DLNADiscoveryManager.shared.deselectRenderer()
        }
        defer {
            controller.setHardwareReconfigurationInFlightForTesting(false)
            controller.requestSourceSampleRateChange(Double(prevRate))
        }

        await controller.updateConfiguration(
            EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 768_000, targetDeviceUID: "nonexistent-test-dac"),
            inputSampleRateHz: 88_200
        )
        XCTAssertEqual(controller.currentSourceSampleRateHz, 88_200)

        controller.setHardwareReconfigurationInFlightForTesting(true)
        // 1. Direct call for an explicit physical DAC ID (e.g. SettingsWindow snapshot/popup) must NEVER poison _sourceSampleRateHz
        XCTAssertTrue(CoreAudioDeviceManager.shared.setSampleRate(352_800.0, for: 108))
        XCTAssertEqual(controller.currentSourceSampleRateHz, 88_200, "Hogged physical DAC carrier rate 352.8 kHz must never overwrite 88.2 kHz track rate")

        // 2. Any > 192 kHz DSP carrier rate passed even with deviceID == nil must also be rejected as a Music.app track rate
        XCTAssertTrue(CoreAudioDeviceManager.shared.setFormat(sampleRate: 384_000.0, bitDepth: 32, for: nil))
        XCTAssertEqual(controller.currentSourceSampleRateHz, 88_200)

        // 3. Legitimate default-output Music.app track format pre-stage (e.g. 96.0 kHz <= 192 kHz, deviceID == nil) routes cleanly
        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(
            deviceID: 9992,
            rates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
        )
        defer {
            AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(deviceID: nil, rates: [])
        }
        XCTAssertTrue(CoreAudioDeviceManager.shared.setFormat(sampleRate: 96_000.0, bitDepth: 24, for: nil))
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)

        controller.setHardwareReconfigurationInFlightForTesting(false)
        await controller.updateConfiguration(prevCfg, inputSampleRateHz: prevRate)
    }

    func testStagedConfigurationUpdatesCoalesceRapidNOSSwitchingInExactOrder() async {
        let controller = AudioEngineController.shared
        let prevCfg = controller.currentConfigurationSnapshot()

        var cfg1 = EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 192_000, targetDeviceUID: "nonexistent-test-dac")
        let s1 = controller.stageConfigurationUpdate(cfg1)
        XCTAssertTrue(s1.shouldSpawnDrain)
        XCTAssertEqual(controller.latestStagedOrCurrentConfigurationSnapshot().maxNOSPCMRateHz, 192_000)

        cfg1.maxNOSPCMRateHz = 384_000
        let s2 = controller.stageConfigurationUpdate(cfg1)
        XCTAssertFalse(s2.shouldSpawnDrain, "Second rapid click must coalesce into active drain without spawning competing Task")
        XCTAssertEqual(controller.latestStagedOrCurrentConfigurationSnapshot().maxNOSPCMRateHz, 384_000)

        cfg1.maxNOSPCMRateHz = 768_000
        let s3 = controller.stageConfigurationUpdate(cfg1)
        XCTAssertFalse(s3.shouldSpawnDrain)
        XCTAssertEqual(controller.latestStagedOrCurrentConfigurationSnapshot().maxNOSPCMRateHz, 768_000)

        cfg1.maxNOSPCMRateHz = 384_000
        let s4 = controller.stageConfigurationUpdate(cfg1)
        XCTAssertFalse(s4.shouldSpawnDrain)
        XCTAssertEqual(controller.latestStagedOrCurrentConfigurationSnapshot().maxNOSPCMRateHz, 384_000)

        await controller.drainStagedConfigurationUpdates()
        XCTAssertEqual(controller.currentConfigurationSnapshot().maxNOSPCMRateHz, 384_000)

        // Subsequent stage after drain completed must spawn a new drain cleanly
        let sReset = controller.stageConfigurationUpdate(prevCfg)
        XCTAssertTrue(sReset.shouldSpawnDrain)
        await controller.drainStagedConfigurationUpdates()
        XCTAssertEqual(controller.currentConfigurationSnapshot(), prevCfg)
    }
}
