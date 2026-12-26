import Accelerate
import Foundation
import XCTest
@testable import AMRMac

final class LiveDSPClicklessMatrixRegressionTests: XCTestCase {

    private func makeContinuousSine(rate: Int, durationSec: Double, freqHz: Double = 997.0, ampDBFS: Double = -3.0) -> ([Double], [Double]) {
        let n = Int((Double(rate) * durationSec).rounded())
        let amp = pow(10.0, ampDBFS / 20.0)
        var l = [Double](repeating: 0.0, count: n)
        var r = [Double](repeating: 0.0, count: n)
        let w = 2.0 * Double.pi * freqHz / Double(rate)
        for i in 0..<n {
            let ph = w * Double(i)
            l[i] = amp * sin(ph)
            r[i] = amp * cos(ph)
        }
        return (l, r)
    }

    private func maxSecondDifference(_ x: [Double], from startIdx: Int, to endIdx: Int) -> Double {
        guard endIdx - startIdx >= 3 else { return 0.0 }
        var maxD2 = 0.0
        for i in max(2, startIdx)..<min(x.count, endIdx) {
            let d2 = abs(x[i] - 2.0 * x[i - 1] + x[i - 2])
            if d2 > maxD2 { maxD2 = d2 }
        }
        return maxD2
    }

    // MARK: - 1. RoomEQProcessor Clickless Live Toggle & Profile A/B Switch

    func testRoomEQProcessorLiveToggleAndProfileSwitchZeroClick() {
        let sr = 96_000
        let eq = RoomEQProcessor()
        let bandsA = [
            RoomEQBand(frequencyHz: 80.0, gainDB: 3.0, q: 0.71, filterType: "low_shelf"),
            RoomEQBand(frequencyHz: 1000.0, gainDB: -4.5, q: 2.0, filterType: "peaking"),
            RoomEQBand(frequencyHz: 8000.0, gainDB: -2.0, q: 0.71, filterType: "high_shelf")
        ]
        let bandsB = [
            RoomEQBand(frequencyHz: 120.0, gainDB: -3.5, q: 1.4, filterType: "peaking"),
            RoomEQBand(frequencyHz: 3500.0, gainDB: 2.0, q: 1.2, filterType: "peaking")
        ]

        let (origL, origR) = makeContinuousSine(rate: sr, durationSec: 0.80, freqHz: 997.0, ampDBFS: -3.0)
        var outL = origL
        var outR = origR

        var cur = 0
        var phase = 0
        while cur < outL.count {
            let t = Double(cur) / Double(sr)
            if t >= 0.15 && phase == 0 {
                phase = 1
                eq.configure(enabled: true, bands: bandsA, preampGainDB: -4.5)
            } else if t >= 0.35 && phase == 1 {
                phase = 2
                eq.configure(enabled: true, bands: bandsB, preampGainDB: -2.0)
            } else if t >= 0.55 && phase == 2 {
                phase = 3
                eq.configure(enabled: false, bands: bandsB, preampGainDB: -2.0)
            }
            let blk = min(256, outL.count - cur)
            outL.withUnsafeMutableBufferPointer { lP in
                outR.withUnsafeMutableBufferPointer { rP in
                    eq.processPlanarDouble(
                        left: lP.baseAddress!.advanced(by: cur),
                        right: rP.baseAddress!.advanced(by: cur),
                        frameCount: blk,
                        sampleRate: sr
                    )
                }
            }
            cur += blk
        }

        // Pure 997 Hz @ 96 kHz -3 dBFS sine has natural |d2| = 0.7079 * (2*pi*997/96000)^2 = 0.00301
        let maxD2L = maxSecondDifference(outL, from: 100, to: outL.count - 100)
        let maxD2R = maxSecondDifference(outR, from: 100, to: outR.count - 100)
        XCTAssertLessThan(maxD2L, 0.006, "RoomEQ live toggle/profile switch L must have zero step/click discontinuity")
        XCTAssertLessThan(maxD2R, 0.006, "RoomEQ live toggle/profile switch R must have zero step/click discontinuity")

        // After 0.55s + 24ms fade (< 0.62s), RoomEQ must return to 100% bit-exact IEEE-754 passthrough!
        let tailStart = Int(0.65 * Double(sr))
        for i in tailStart..<outL.count {
            XCTAssertEqual(outL[i].bitPattern, origL[i].bitPattern, "RoomEQ must return to bit-exact bypass after disengage fade")
            XCTAssertEqual(outR[i].bitPattern, origR[i].bitPattern, "RoomEQ must return to bit-exact bypass after disengage fade")
        }
    }

    // MARK: - 2. MasteringRestorationService Live De-Clipper Toggle Zero-Click & Bit-Exact Return

    func testMasteringDeClipperLiveToggleZeroClickAndBitExactReturn() {
        let sr = 96_000
        let defaults = UserDefaults(suiteName: "amr.test.mastering.live.\(UUID().uuidString)")!
        let svc = MasteringRestorationService(userDefaults: defaults)
        svc.updateModes(deClipMode: .off, deEsserMode: .off, notifyCloudSync: false)

        let (origL, origR) = makeContinuousSine(rate: sr, durationSec: 0.90, freqHz: 997.0, ampDBFS: -3.0)
        var outL = origL
        var outR = origR

        var cur = 0
        var phase = 0
        while cur < outL.count {
            let t = Double(cur) / Double(sr)
            if t >= 0.15 && phase == 0 {
                phase = 1
                svc.updateModes(deClipMode: .auto, deEsserMode: nil, notifyCloudSync: false)
            } else if t >= 0.35 && phase == 1 {
                phase = 2
                svc.updateModes(deClipMode: .studio, deEsserMode: nil, notifyCloudSync: false)
            } else if t >= 0.55 && phase == 2 {
                phase = 3
                svc.updateModes(deClipMode: .off, deEsserMode: .off, notifyCloudSync: false)
            }
            let blk = min(256, outL.count - cur)
            outL.withUnsafeMutableBufferPointer { lP in
                outR.withUnsafeMutableBufferPointer { rP in
                    _ = svc.processDSPPlanarDoubleIfEnabled(
                        left: lP.baseAddress!.advanced(by: cur),
                        right: rP.baseAddress!.advanced(by: cur),
                        frameCount: blk,
                        sampleRate: Double(sr)
                    )
                }
            }
            cur += blk
        }

        // Verify zero 256-sample mute dropout (quadrature L^2 + R^2 on sin/cos never drops to 0!)
        var minQuadratureMag = Double.greatestFiniteMagnitude
        for i in 0..<outL.count {
            let mag = hypot(outL[i], outR[i])
            if mag < minQuadratureMag { minQuadratureMag = mag }
        }
        XCTAssertGreaterThan(minQuadratureMag, 0.15, "De-Clipper live engage/disengage must never punch zero-filled lookahead dropouts")

        let maxD2L = maxSecondDifference(outL, from: 100, to: outL.count - 100)
        let maxD2R = maxSecondDifference(outR, from: 100, to: outR.count - 100)
        XCTAssertLessThan(maxD2L, 0.006, "De-Clipper live toggle L must be C¹ clickless")
        XCTAssertLessThan(maxD2R, 0.006, "De-Clipper live toggle R must be C¹ clickless")

        let tailStart = Int(0.65 * Double(sr))
        for i in tailStart..<outL.count {
            XCTAssertEqual(outL[i].bitPattern, origL[i].bitPattern, "De-Clipper must return to bit-exact bypass after disengage fade")
            XCTAssertEqual(outR[i].bitPattern, origR[i].bitPattern, "De-Clipper must return to bit-exact bypass after disengage fade")
        }
    }

    // MARK: - 3. LateNightDRCService Live Toggle Zero-Click & Bit-Exact Return

    func testLateNightDRCLiveToggleZeroClickAndBitExactReturn() {
        let sr = 96_000
        let defaults = UserDefaults(suiteName: "amr.test.drc.live.\(UUID().uuidString)")!
        let svc = LateNightDRCService(userDefaults: defaults)
        svc.setMode(.off, notifyCloudSync: false)

        let (origL, origR) = makeContinuousSine(rate: sr, durationSec: 0.90, freqHz: 997.0, ampDBFS: -28.0)
        var outL = origL
        var outR = origR

        var cur = 0
        var phase = 0
        while cur < outL.count {
            let t = Double(cur) / Double(sr)
            if t >= 0.15 && phase == 0 {
                phase = 1
                svc.setMode(.gentle, notifyCloudSync: false)
            } else if t >= 0.35 && phase == 1 {
                phase = 2
                svc.setMode(.concert, notifyCloudSync: false)
            } else if t >= 0.55 && phase == 2 {
                phase = 3
                svc.setMode(.off, notifyCloudSync: false)
            }
            let blk = min(256, outL.count - cur)
            outL.withUnsafeMutableBufferPointer { lP in
                outR.withUnsafeMutableBufferPointer { rP in
                    svc.processPlanarDoubleIfEnabled(
                        left: lP.baseAddress!.advanced(by: cur),
                        right: rP.baseAddress!.advanced(by: cur),
                        frameCount: blk,
                        sampleRate: Double(sr)
                    )
                }
            }
            cur += blk
        }

        var minQuadratureMag = Double.greatestFiniteMagnitude
        for i in 0..<outL.count {
            let mag = hypot(outL[i], outR[i])
            if mag < minQuadratureMag { minQuadratureMag = mag }
        }
        XCTAssertGreaterThan(minQuadratureMag, 0.015, "LateNightDRC live engage must never emit 64 zeroed lookahead samples")

        let maxD2L = maxSecondDifference(outL, from: 100, to: outL.count - 100)
        let maxD2R = maxSecondDifference(outR, from: 100, to: outR.count - 100)
        XCTAssertLessThan(maxD2L, 0.0012, "LateNightDRC live toggle L must be C¹ clickless")
        XCTAssertLessThan(maxD2R, 0.0012, "LateNightDRC live toggle R must be C¹ clickless")

        let tailStart = Int(0.65 * Double(sr))
        for i in tailStart..<outL.count {
            XCTAssertEqual(outL[i].bitPattern, origL[i].bitPattern, "LateNightDRC must return to bit-exact bypass after disengage fade")
            XCTAssertEqual(outR[i].bitPattern, origR[i].bitPattern, "LateNightDRC must return to bit-exact bypass after disengage fade")
        }
    }

    // MARK: - 4. Pink Noise Subsonic DC Blocker

    func testPinkNoiseSubsonicDCBlockerEliminatesBaselineWander() {
        let frames = 48_000 * 2
        var left = [Float](repeating: 0.0, count: frames)
        var right = [Float](repeating: 0.0, count: frames)
        let svc = RoomAcousticService(
            userDefaults: UserDefaults(suiteName: "amr.test.pink.dc.\(UUID().uuidString)")!,
            isIsolatedInstance: true
        )
        left.withUnsafeMutableBufferPointer { lP in
            right.withUnsafeMutableBufferPointer { rP in
                svc.fillPinkNoiseStereoFloat32(left: lP.baseAddress!, right: rP.baseAddress!, frameCount: frames)
            }
        }

        let meanL = left.reduce(0.0) { $0 + Double($1) } / Double(frames)
        let rmsL = sqrt(left.dropFirst(1024).reduce(0.0) { $0 + Double($1) * Double($1) } / Double(frames - 1024))
        XCTAssertLessThan(abs(meanL), 0.002, "Pink noise must have zero DC offset")
        XCTAssertGreaterThan(rmsL, 0.02, "Pink noise must retain calibrated acoustic energy")
    }

    // MARK: - 5. HQ NOS PCM Live ZOH, Headroom & True-Peak Limiter Toggles Zero-Click

    func testHQNOSLiveZOHHeadroomAndTruePeakLimiterTogglesZeroClick() {
        let inRate = 48_000
        let outRate = 768_000
        let (inL, inR) = makeContinuousSine(rate: inRate, durationSec: 1.0, freqHz: 997.0, ampDBFS: -3.0)

        let headroom = HeadroomISPProcessor(headroomDB: -0.5, ispProtectionEnabled: true)
        let os = AccelerateAMXOversampler(phaseMode: .linearPhase, tapsPerPhase: 8_192, maxInputFrames: 512)
        var zoh = NOSZOHCompensator()
        let lim = NOSTruePeakOversampledLimiter(sampleRateHz: outRate)

        let tile = 512
        let inB = AlignedPlanarDoubleBuffer(capacityFrames: tile)
        let osB = AlignedPlanarDoubleBuffer(capacityFrames: tile * 16 + 64)
        var fullOutL: [Double] = []
        fullOutL.reserveCapacity(inL.count * 16)

        var zohOn = true
        var ispOn = true
        var cur = 0
        var st = 0
        while cur < inL.count {
            let t = Double(cur) / Double(inRate)
            if t >= 0.30 && st == 0 { st = 1; zohOn = false }
            else if t >= 0.45 && st == 1 { st = 2; zohOn = true }
            else if t >= 0.60 && st == 2 { st = 3; headroom.headroomDB = -3.5 }
            else if t >= 0.75 && st == 3 { st = 4; ispOn = false }
            else if t >= 0.88 && st == 4 { st = 5; ispOn = true }

            let blk = min(tile, inL.count - cur)
            for i in 0..<blk { inB.left[i] = inL[cur + i]; inB.right[i] = inR[cur + i] }
            headroom.processPlanarDoubleInPlace(left: inB.left, right: inB.right, frameCount: blk, maxLinearGainCap: 0.99426, applyPreISPStage: false)
            let prod = os.oversampleStereoBlock(inputL: inB.left, inputR: inB.right, inputFrames: blk, inputRateHz: inRate, targetRateHz: outRate, outputBuffer: osB)
            zoh.processStereoInPlace(left: osB.left, right: osB.right, frameCount: prod, phaseMode: .linearPhase, enabled: zohOn)
            lim.processStereoInPlace(left: osB.left, right: osB.right, frameCount: prod, enabled: ispOn)
            for k in 0..<prod { fullOutL.append(osB.left[k]) }
            cur += blk
        }

        // Skip 0.22s oversampler startup group delay, check entire live-toggle region 0.22s..0.95s!
        // Natural |d2| of 997 Hz @ 768 kHz is 0.7079 * (2*pi*997/768000)^2 = 0.000047
        let maxD2 = maxSecondDifference(fullOutL, from: Int(0.22 * Double(outRate)), to: Int(0.95 * Double(outRate)))
        XCTAssertLessThan(maxD2, 0.00015, "HQ NOS live ZOH, Headroom & True-Peak Limiter toggles must have zero clicks/phase jumps")
    }

    // MARK: - 6. SDM7 Live Trellis M=1 Traceback Alignment & Gauge-Covariant Profile Morphing

    func testSDM7LiveTrellisM1AndProfileGaugeCovariantSwitchPreservesHighSINAD() {
        let dsdRate = 5_644_800 // DSD128
        let totalSamples = 564_480 // 0.10 s = 70,560 DSD bytes (aligned to 8)
        let amp = pow(10.0, -6.0 / 20.0)
        let w = 2.0 * Double.pi * 1000.0 / Double(dsdRate)
        var input = [Double](repeating: 0.0, count: totalSamples)
        for i in 0..<totalSamples {
            input[i] = amp * sin(w * Double(i))
        }

        var mod = TrellisViterbiModulator(
            profile: .balanced,
            rate: .dsd128,
            grid: .grid44k1,
            trellisOrder: .m8,
            tracebackDepth: 20,
            isiRegularizerEnabled: true
        )
        let chunkSamples = 11_200 // multiple of 16
        let chunkBytes = chunkSamples / 8
        var dsdOut = [UInt8](repeating: 0, count: totalSamples / 8)

        var cur = 0
        var stage = 0
        while cur < totalSamples {
            let frac = Double(cur) / Double(totalSamples)
            if frac >= 0.25 && stage == 0 {
                stage = 1
                mod.trellisOrder = .m16
                mod.transitionToProfile(.superWide, rate: .dsd128, grid: .grid44k1)
            } else if frac >= 0.50 && stage == 1 {
                stage = 2
                mod.trellisOrder = .m1 // Must preserve exact L=20 history charge without step transient!
            } else if frac >= 0.72 && stage == 2 {
                stage = 3
                mod.trellisOrder = .m4
                mod.isiRegularizerEnabled = false
                mod.transitionToProfile(.transient, rate: .dsd128, grid: .grid44k1)
            }
            let n = min(chunkSamples, totalSamples - cur)
            let look = (cur + n < totalSamples) ? input[cur + n] : input[totalSamples - 1]
            input.withUnsafeBufferPointer { inP in
                dsdOut.withUnsafeMutableBufferPointer { outP in
                    mod.processBlockToDSDBytes(
                        inputSamples: inP.baseAddress!.advanced(by: cur),
                        sampleCount: n,
                        lookaheadSample: look,
                        dsdOutputBytes: outP.baseAddress!.advanced(by: cur / 8)
                    )
                }
            }
            _ = chunkBytes
            cur += n
        }

        // Demodulate post-startup [0.02s .. 0.095s] with 4-pole 28 kHz LPF and check step-free 1 kHz reconstruction error!
        let alpha = 1.0 - exp(-2.0 * Double.pi * 28_000.0 / Double(dsdRate))
        var l1 = 0.0, l2 = 0.0, l3 = 0.0, l4 = 0.0
        let evalStart = Int(0.020 * Double(dsdRate))
        let evalEnd = Int(0.095 * Double(dsdRate))
        var demod: [Double] = []
        demod.reserveCapacity((evalEnd - evalStart) / 64)

        for byteIdx in 0..<dsdOut.count {
            let b = dsdOut[byteIdx]
            for bit in 0..<8 {
                let sIdx = byteIdx * 8 + bit
                let y: Double = ((b & (0x80 >> bit)) != 0) ? 1.0 : -1.0
                l1 += alpha * (y - l1)
                l2 += alpha * (l1 - l2)
                l3 += alpha * (l2 - l3)
                l4 += alpha * (l3 - l4)
                if sIdx >= evalStart && sIdx < evalEnd && ((sIdx - evalStart) % 64 == 0) {
                    demod.append(l4)
                }
            }
        }

        // Fit 1 kHz sin/cos + DC on decimated audio-band waveform (88.2 kHz) and verify SNR > 80 dB across all live transitions
        let decRate = Double(dsdRate) / 64.0
        let wDec = 2.0 * Double.pi * 1000.0 / decRate
        var sumS = 0.0, sumC = 0.0, sum1 = 0.0
        for (k, v) in demod.enumerated() {
            let p = wDec * Double(k)
            sumS += v * sin(p)
            sumC += v * cos(p)
            sum1 += v
        }
        let nDec = Double(demod.count)
        let aS = 2.0 * sumS / nDec
        let aC = 2.0 * sumC / nDec
        let dc = sum1 / nDec
        var sigPow = 0.0, errPow = 0.0
        for (k, v) in demod.enumerated() {
            let p = wDec * Double(k)
            let fit = aS * sin(p) + aC * cos(p)
            sigPow += fit * fit
            let e = (v - dc) - fit
            errPow += e * e
        }
        let snrDB = 10.0 * log10(sigPow / max(errPow, 1.0e-30))
        XCTAssertLessThan(abs(dc), 1.0e-4, "M=16 <-> M=1 and SuperWide <-> Transient live transitions must not inject DC charge offset")
        XCTAssertGreaterThan(snrDB, 80.0, "Demodulated DSD128 SNR across live M=1 & profile transitions must exceed 80 dB (got \(snrDB) dB)")
    }
}
