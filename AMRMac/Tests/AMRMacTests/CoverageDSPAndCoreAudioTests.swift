import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import XCTest
@testable import AMRMac

final class CoverageDSPAndCoreAudioTests: XCTestCase {

    // MARK: - 1. Swift SDM7 Trellis Kernels (M1, M4, M8 FastLinear + Peak Fallback, M16, SoATrellis, Morphing, DynamicEC512, BiquadLatticeState)

    func testSwiftSDM7TrellisKernelsBiquadLatticeAndDynamicEC512Exhaustive() {
        // 1a. Xoroshiro128Plus zero-seed guard & TPDF bounds
        var rng = Xoroshiro128Plus(seed0: 0, seed1: 0)
        XCTAssertNotEqual(rng.s0, 0)
        XCTAssertNotEqual(rng.s1, 0)
        for _ in 0..<32 {
            let u = rng.nextSymmetricUniform()
            XCTAssertGreaterThanOrEqual(u, -0.5)
            XCTAssertLessThan(u, 0.5)
            let t = rng.nextTPDF(amplitude: 1.0e-5)
            XCTAssertLessThanOrEqual(abs(t), 1.0e-5)
        }

        // 1b. BiquadLatticeState normal & high-amplitude overload branches
        let coeffs256 = SDM7CoefficientBank.lookup(profile: .superWide, rate: .dsd256, grid: .grid44k1)
        let quietState = BiquadLatticeState(
            s01: SIMD2<Double>(0.1, -0.1),
            s23: SIMD2<Double>(0.2, -0.2),
            s45: SIMD2<Double>(0.15, -0.15),
            s6Isi: SIMD2<Double>(0.05, 0.2)
        )
        XCTAssertLessThanOrEqual(quietState.maxAbsHighOrder, 1.14)
        XCTAssertGreaterThan(quietState.stateEnergy, 0.0)
        XCTAssertEqual(quietState.maxAbsIntegrator, 0.2, accuracy: 1e-12)
        XCTAssertGreaterThan(quietState.observabilityEnergy(coeffs: coeffs256), 0.0)
        _ = quietState.predictQuantizerInput(u: 0.25, coeffs: coeffs256)

        let hotState = BiquadLatticeState(
            s01: SIMD2<Double>(0.9, -0.8),
            s23: SIMD2<Double>(0.7, 1.35),
            s45: SIMD2<Double>(-1.40, 1.30),
            s6Isi: SIMD2<Double>(-1.45, 0.65)
        )
        XCTAssertGreaterThan(hotState.maxAbsHighOrder, 1.14)
        _ = hotState.predictQuantizerInput(u: 0.5, coeffs: coeffs256)
        let (steppedHot, barrierPenalty) = hotState.stepped(u: 0.6, y: -1.0, isTransition: true, coeffs: coeffs256)
        XCTAssertGreaterThanOrEqual(barrierPenalty, 0.0)
        XCTAssertTrue(steppedHot.maxAbsIntegrator.isFinite)
        XCTAssertEqual(BiquadLatticeState.softCeiling(0.8, ceiling: 1.2), 0.8, accuracy: 1e-12)
        XCTAssertGreaterThan(BiquadLatticeState.softCeiling(1.9, ceiling: 1.2), 1.2)
        XCTAssertLessThan(BiquadLatticeState.softCeiling(-1.9, ceiling: 1.2), -1.2)

        // 1c. ISI regularizer micro-zone & lookahead helper
        let isiZeroOutside = TrellisViterbiModulator.computeZeroDistortionISIPenalty(
            v0: 0.05, parentMaxHi: 0.02, parentHistory: 0b010, candidateBit: 1, prevIsiDensity: 0.6, isiLambda: 0.2
        )
        XCTAssertEqual(isiZeroOutside, 0.0)
        let isiSameBit = TrellisViterbiModulator.computeZeroDistortionISIPenalty(
            v0: 1.0e-6, parentMaxHi: 0.02, parentHistory: 0b011, candidateBit: 1, prevIsiDensity: 0.6, isiLambda: 0.2
        )
        XCTAssertEqual(isiSameBit, 0.0)
        let isiActive = TrellisViterbiModulator.computeZeroDistortionISIPenalty(
            v0: 1.0e-6, parentMaxHi: 0.02, parentHistory: 0b001, candidateBit: 0, prevIsiDensity: 0.7, isiLambda: 0.5
        )
        XCTAssertGreaterThan(isiActive, 0.0)
        let lookCost = TrellisViterbiModulator.evaluateLookaheadHorizon(
            s1: quietState, y0Bit: 1, u1: 0.1, coeffs: coeffs256
        )
        XCTAssertGreaterThan(lookCost, 0.0)

        // 1d. Pure-Swift Steady-State Kernels via tracebackDepth = 36 (> 32 bypasses C Radix-4 NEON)
        let sampleCount = 512
        let byteCount = sampleCount / 8
        var quietWave = [Double](repeating: 0.0, count: sampleCount)
        var hotBurstWave = [Double](repeating: 0.0, count: sampleCount)
        for i in 0..<sampleCount {
            // Include near-zero samples so ISI microzone triggers inside M1, M8FastLinear, and SoATrellis
            quietWave[i] = (i % 16 == 0) ? 0.0 : (0.18 * sin(2.0 * Double.pi * Double(i) / 64.0))
            // Hot transient > 0.92 forces M8FastLinear to abort mid-byte into stepBitCore + nonlinear SoATrellis window!
            hotBurstWave[i] = (i >= 64 && i < 192) ? 0.94 : (0.35 * sin(2.0 * Double.pi * Double(i) / 32.0))
        }
        var outBytes = [UInt8](repeating: 0, count: byteCount)
        let scratchRaw = UnsafeMutableRawPointer.allocate(
            byteCount: TrellisViterbiModulator.steadyScratchByteCount,
            alignment: 64
        )
        defer { scratchRaw.deallocate() }

        for order in [TrellisOrder.m1, .m4, .m8, .m16] {
            var mod = TrellisViterbiModulator(
                profile: .superWide,
                rate: .dsd256,
                grid: .grid44k1,
                trellisOrder: order,
                tracebackDepth: 20,
                isiRegularizerEnabled: true,
                ditherAmplitude: 1.0e-6
            )
            // Bypass C NEON kernel (which handles L in 1...32) so pure-Swift M1, M8FastLinear, and SoATrellis execute!
            mod.tracebackDepth = 36

            quietWave.withUnsafeBufferPointer { inPtr in
                outBytes.withUnsafeMutableBufferPointer { outPtr in
                    // With preallocated scratchRaw
                    mod.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: sampleCount,
                        lookaheadSample: 0.05,
                        dsdOutputBytes: outPtr.baseAddress!,
                        scratchRaw: scratchRaw
                    )
                    // Without scratchRaw (exercises internal allocation fallback path in +BlockDispatch)
                    mod.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: 128,
                        lookaheadSample: 0.9, // |lookahead - last| > 0.05 -> linear extrapolation branch
                        dsdOutputBytes: outPtr.baseAddress!,
                        scratchRaw: nil
                    )
                }
            }

            // Hot transient block (triggers M8FastLinear nonlinear fallback + SoATrellis soft-ceiling barrier)
            hotBurstWave.withUnsafeBufferPointer { inPtr in
                outBytes.withUnsafeMutableBufferPointer { outPtr in
                    mod.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: sampleCount,
                        lookaheadSample: 0.0,
                        dsdOutputBytes: outPtr.baseAddress!,
                        scratchRaw: scratchRaw
                    )
                }
            }

            // Profile morphing transition (5ms crossfade -> exercises morphing loop in +BlockDispatch & stepBitCore)
            mod.transitionToProfile(.transient, rate: .dsd256, grid: .grid44k1, crossfadeDurationSeconds: 0.001)
            // No-op transition when target already matches active? Also test grid change reset branch:
            quietWave.withUnsafeBufferPointer { inPtr in
                outBytes.withUnsafeMutableBufferPointer { outPtr in
                    mod.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: 256,
                        lookaheadSample: 0.0,
                        dsdOutputBytes: outPtr.baseAddress!,
                        scratchRaw: scratchRaw
                    )
                }
            }

            // Direct single-bit stepper (`stepBit`) across morphing & steady state
            for i in 0..<80 {
                _ = mod.stepBit(u0: quietWave[i], u1: quietWave[i + 1])
            }
            let consumedPeak = mod.consumePeakIntegratorAmplitude()
            XCTAssertGreaterThanOrEqual(consumedPeak, 0.0)
            XCTAssertEqual(mod.consumePeakIntegratorAmplitude(), 0.0)

            // Rate/grid mismatch in transitionToProfile triggers clean reset()
            mod.transitionToProfile(.balanced, rate: .dsd128, grid: .grid48k)
            XCTAssertEqual(mod.activeRate, DSDRateMultiplier.dsd128)
            // Duplicate same-profile transition when transitionSamplesRemaining == 0 hits early return
            mod.transitionToProfile(.balanced, rate: .dsd128, grid: .grid48k)
        }

        // 1e. Dynamic 7EC DSD512 across M=1, M=4, M=8, M=16 (quiet + hot overload recovery)
        for order in [TrellisOrder.m1, .m4, .m8, .m16] {
            var mod512 = TrellisViterbiModulator(
                profile: .superWide,
                rate: .dsd512,
                grid: .grid44k1,
                trellisOrder: order,
                tracebackDepth: 20,
                isiRegularizerEnabled: true,
                dynamicEC512Enabled: true
            )
            quietWave.withUnsafeBufferPointer { inPtr in
                outBytes.withUnsafeMutableBufferPointer { outPtr in
                    mod512.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: sampleCount,
                        lookaheadSample: 0.0,
                        dsdOutputBytes: outPtr.baseAddress!,
                        scratchRaw: scratchRaw
                    )
                }
            }
            hotBurstWave.withUnsafeBufferPointer { inPtr in
                outBytes.withUnsafeMutableBufferPointer { outPtr in
                    mod512.processBlockToDSDBytes(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: sampleCount,
                        lookaheadSample: 0.0,
                        dsdOutputBytes: outPtr.baseAddress!,
                        scratchRaw: nil
                    )
                }
            }
            XCTAssertTrue(mod512.consumePeakIntegratorAmplitude().isFinite)
        }
    }

    // MARK: - 2. RealtimeHALAudioIOProc & HALDeviceManager Format Negotiation

    func testRealtimeHALAudioIOProcAllPhysicalFormatsInterleavedAndPlanar() {
        let ring = SPSCAtomicRingBuffer(capacityWords: 4096)
        var ctx = RealtimeIOContext(scratchStereoFrames: 2048)
        defer { ctx.deallocateScratch() }
        ctx.ringView = ring.rawView

        var ts = AudioTimeStamp()
        var emptyIn = AudioBufferList(mNumberBuffers: 0, mBuffers: AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil))

        // 2a. nil clientData zeroes output safely
        var dummyBytes = [UInt8](repeating: 0xAA, count: 64)
        dummyBytes.withUnsafeMutableBytes { raw in
            var outABL = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 64, mData: raw.baseAddress)
            )
            let st = realtimeHALAudioIOProc(0, &ts, &emptyIn, &ts, &outABL, &ts, nil)
            XCTAssertEqual(st, noErr)
        }
        XCTAssertTrue(dummyBytes.allSatisfy { $0 == 0 })

        // 2b. Test all 4 HALPhysicalStreamFormat variants in BOTH DoP & PCM, interleaved (1 buffer) & planar (3 buffers!)
        let formats: [HALPhysicalStreamFormat] = [
            .signedInt32LE,
            .signedInt24PackedLE,
            .signedInt24LowAligned32LE,
            .float32LE
        ]

        for isDoP in [true, false] {
            ctx.isDoPModeFlag = isDoP ? 1 : 0
            for fmt in formats {
                ctx.physicalFormatRaw = fmt.rawValue

                // Seed 16 frames (32 Int32 words) so IOProc exercises BOTH ring read (16 frames) AND underrun tail fill (16 frames)
                var seed = [Int32](repeating: 0, count: 32)
                for i in 0..<32 {
                    seed[i] = isDoP ? Int32(bitPattern: 0x0569_6900) : Int32(i * 1024)
                }
                _ = seed.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 32) }

                // Interleaved 1-buffer output (with +3 trailing odd bytes to hit zeroRemainingBytes)
                let frameBytes = (fmt == .signedInt24PackedLE) ? 6 : 8
                let interleavedSize = 32 * frameBytes + 3
                var interBuf = [UInt8](repeating: 0x7F, count: interleavedSize)
                withUnsafeMutablePointer(to: &ctx) { ctxPtr in
                    interBuf.withUnsafeMutableBytes { raw in
                        var outABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(interleavedSize), mData: raw.baseAddress)
                        )
                        let st = realtimeHALAudioIOProc(0, &ts, &emptyIn, &ts, &outABL, &ts, ctxPtr)
                        XCTAssertEqual(st, noErr)

                        // Tiny < 1-frame buffer hits guard stereoFrames > 0 zero-fill branch
                        var tinyABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 2, mData: raw.baseAddress)
                        )
                        _ = realtimeHALAudioIOProc(0, &ts, &emptyIn, &ts, &tinyABL, &ts, ctxPtr)
                    }
                }

                // Planar 3-buffer output (L, R + extra ch 2 zeroed)
                _ = seed.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 32) }
                let chSampleBytes = (fmt == .signedInt24PackedLE) ? 3 : 4
                let planarChSize = 32 * chSampleBytes + 2
                var leftBuf = [UInt8](repeating: 0x55, count: planarChSize)
                var rightBuf = [UInt8](repeating: 0x55, count: planarChSize)
                var extraBuf = [UInt8](repeating: 0x55, count: 32)

                let ablByteCount = MemoryLayout<AudioBufferList>.size + 2 * MemoryLayout<AudioBuffer>.stride
                let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: ablByteCount, alignment: 16)
                defer { ablRaw.deallocate() }
                memset(ablRaw, 0, ablByteCount)
                let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)

                leftBuf.withUnsafeMutableBytes { lRaw in
                    rightBuf.withUnsafeMutableBytes { rRaw in
                        extraBuf.withUnsafeMutableBytes { eRaw in
                            let mutABL = UnsafeMutableAudioBufferListPointer(ablPtr)
                            ablPtr.pointee.mNumberBuffers = 3
                            let mutABL3 = UnsafeMutableAudioBufferListPointer(ablPtr)
                            mutABL3[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(planarChSize), mData: lRaw.baseAddress)
                            mutABL3[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(planarChSize), mData: rRaw.baseAddress)
                            mutABL3[2] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 32, mData: eRaw.baseAddress)
                            _ = mutABL
                            withUnsafeMutablePointer(to: &ctx) { ctxPtr in
                                let st = realtimeHALAudioIOProc(0, &ts, &emptyIn, &ts, ablPtr, &ts, ctxPtr)
                                XCTAssertEqual(st, noErr)

                                // Tiny < 1-frame planar guard branch
                                mutABL3[0].mDataByteSize = 1
                                mutABL3[1].mDataByteSize = 1
                                _ = realtimeHALAudioIOProc(0, &ts, &emptyIn, &ts, ablPtr, &ts, ctxPtr)
                            }
                        }
                    }
                }
                XCTAssertTrue(extraBuf.allSatisfy { $0 == 0 })
            }
        }
    }

    func testHALDeviceManagerDiscoveryAndFormatMappingSafePaths() {
        let hal = HALDeviceManager()
        defer { hal.stopAndReleaseDevice() }

        // ASBD format mapping across Float32, S32_LE, S24_3LE packed (6 bytes/frame), S24 high-aligned, S24 low-aligned, fallback
        let floatASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(floatASBD).format, .float32LE)

        let s32ASBD = AudioStreamBasicDescription(
            mSampleRate: 705_600, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(s32ASBD).format, .signedInt32LE)

        let s24PackedASBD = AudioStreamBasicDescription(
            mSampleRate: 352_800, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 6, mFramesPerPacket: 1, mBytesPerFrame: 6, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(s24PackedASBD).format, .signedInt24PackedLE)

        let s24LowASBD = AudioStreamBasicDescription(
            mSampleRate: 352_800, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(s24LowASBD).format, .signedInt24LowAligned32LE)

        let s24HighASBD = AudioStreamBasicDescription(
            mSampleRate: 352_800, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(s24HighASBD).format, .signedInt32LE)

        let s16ASBD = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(s16ASBD).bitDepth, 16)

        let unknownASBD = AudioStreamBasicDescription()
        XCTAssertFalse(HALDeviceManager.mapASBDToHALStreamFormat(unknownASBD).isInteger)

        // Safe invalid/zero device queries (guaranteed zero side-effects on host audio)
        XCTAssertNil(HALDeviceManager.findDeviceID(byUID: "nonexistent-dac-uid"))
        _ = HALDeviceManager.defaultOutputDeviceID()
        XCTAssertEqual(HALDeviceManager.nominalSampleRate(deviceID: 0), 0.0)
        XCTAssertEqual(HALDeviceManager.deviceName(deviceID: 0), "")
        _ = hal.resolveOutputDevice(uid: nil)
        _ = hal.resolveOutputDevice(uid: "nonexistent-dac-uid")
        XCTAssertTrue(hal.getOutputStreams(for: 0).isEmpty)
        XCTAssertTrue(hal.getAvailablePhysicalFormats(for: 0).isEmpty)
        XCTAssertTrue(hal.getAvailableVirtualFormats(for: 0).isEmpty)
        XCTAssertNil(hal.currentStreamFormat(for: 0, selector: kAudioStreamPropertyPhysicalFormat))
        XCTAssertFalse(HALDeviceManager.isBuiltInDevice(0))
        XCTAssertFalse(HALDeviceManager.isUSBDevice(0))
        XCTAssertFalse(HALDeviceManager.isThunderboltDevice(0))
        XCTAssertFalse(HALDeviceManager.isEligibleExternalDACDevice(0))
        XCTAssertFalse(hal.acquireHogMode(for: 0))
        hal.releaseHogMode(for: 0)

        let dop44 = hal.negotiateBestDoPRate(deviceID: 0, grid: .grid44k1, preferredMax: .dsd256)
        XCTAssertEqual(dop44?.containerRateHz, 705_600)
        let dop48 = hal.negotiateBestDoPRate(deviceID: 0, grid: .grid48k, preferredMax: .dsd128)
        XCTAssertEqual(dop48?.containerRateHz, 384_000)

        let ring = SPSCAtomicRingBuffer(capacityWords: 1024)
        XCTAssertNil(hal.startOutput(deviceID: 0, sampleRateHz: 176_400, isDoPMode: true, dsdMultiplier: .dsd64, enableHogMode: true, ringBuffer: ring))

        // Read-only inspection on existing built-in device if present (never starts IOProc because built-in is ineligible!)
        if let builtIn = CoreAudioDeviceManager.shared.getOutputDevices().first(where: { HALDeviceManager.isBuiltInDevice($0.id) }) {
            _ = HALDeviceManager.deviceName(deviceID: builtIn.id)
            _ = HALDeviceManager.nominalSampleRate(deviceID: builtIn.id)
            let streams = hal.getOutputStreams(for: builtIn.id)
            if let s0 = streams.first {
                _ = hal.getAvailablePhysicalFormats(for: s0)
                _ = hal.getAvailableVirtualFormats(for: s0)
                _ = hal.currentStreamFormat(for: s0, selector: kAudioStreamPropertyPhysicalFormat)
            }
            // Built-in device must be rejected cleanly by startOutput guard!
            XCTAssertNil(hal.startOutput(deviceID: builtIn.id, sampleRateHz: 48_000, isDoPMode: false, dsdMultiplier: nil, enableHogMode: false, ringBuffer: ring))
        }
    }

    // MARK: - 3. LocalAudioFileSource (.wav & .dsf), LoopbackAudioCaptureSession & SignalPathTopologyStore

    func testLocalAudioFileSourceWAVAndDSFAndSignalPathTopologyStore() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("amr_dsp_cov_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 3a. Create a real 48 kHz stereo Float32 WAV file
        let wavURL = tmpDir.appendingPathComponent("ref48k.wav")
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        do {
            let outFile = try AVAudioFile(forWriting: wavURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32_768)!
            buf.frameLength = 32_768
            for i in 0..<32_768 {
                let s = Float(0.25 * sin(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0))
                buf.floatChannelData![0][i] = s
                buf.floatChannelData![1][i] = s
            }
            try outFile.write(from: buf)
        }

        let src = LocalAudioFileSource()
        let pcmRing = SPSCStereoFloatRingBuffer(capacityFrames: 8192)
        try src.open(url: wavURL)
        XCTAssertEqual(src.sampleRateHz, 48_000)
        XCTAssertFalse(src.isNativeDSD)
        let readPCM = src.readNextPCMChunk(into: pcmRing, maxFrames: 1024)
        XCTAssertEqual(readPCM, 1024)
        src.close()

        // 3b. Create corrupt & valid Sony .dsf DSD64 files
        let shortDSF = tmpDir.appendingPathComponent("short.dsf")
        try Data([0x44, 0x53, 0x44, 0x20]).write(to: shortDSF)
        XCTAssertThrowsError(try src.open(url: shortDSF))

        let badMagicDSF = tmpDir.appendingPathComponent("badmagic.dsf")
        try Data(repeating: 0x00, count: 128).write(to: badMagicDSF)
        XCTAssertThrowsError(try src.open(url: badMagicDSF))

        let badRateDSF = tmpDir.appendingPathComponent("badrate.dsf")
        var badHeader = Data(repeating: 0, count: 92)
        badHeader.replaceSubrange(0..<4, with: Data("DSD ".utf8))
        badHeader.replaceSubrange(28..<32, with: Data("fmt ".utf8))
        try badHeader.write(to: badRateDSF)
        XCTAssertThrowsError(try src.open(url: badRateDSF))

        let validDSF = tmpDir.appendingPathComponent("valid_dsd64.dsf")
        var dsfData = Data(repeating: 0, count: 92)
        dsfData.replaceSubrange(0..<4, with: Data("DSD ".utf8))
        dsfData.replaceSubrange(28..<32, with: Data("fmt ".utf8))
        var dsd64RateLE = UInt32(2_822_400).littleEndian
        withUnsafeBytes(of: &dsd64RateLE) { dsfData.replaceSubrange(56..<60, with: $0) }
        var blockSzLE = UInt32(64).littleEndian
        withUnsafeBytes(of: &blockSzLE) { dsfData.replaceSubrange(68..<72, with: $0) }
        var dataChunkTotalLE = UInt64(12 + 256).littleEndian
        withUnsafeBytes(of: &dataChunkTotalLE) { dsfData.replaceSubrange(84..<92, with: $0) }
        dsfData.append(Data(repeating: 0x69, count: 256))
        try dsfData.write(to: validDSF)

        try src.open(url: validDSF)
        XCTAssertTrue(src.isNativeDSD)
        XCTAssertEqual(src.sampleRateHz, 2_822_400)
        let dopRing = SPSCAtomicRingBuffer(capacityWords: 4096)
        var dopPacker = DoPPackerState()
        let dopFrames = src.readNextDSFDoPWords(into: dopRing, dopPackerState: &dopPacker, maxDoPFrames: 512)
        XCTAssertEqual(dopFrames, 64)
        src.close()

        // 3c. LoopbackAudioCaptureSession safe non-existent UID start/stop
        let loopSession = LoopbackAudioCaptureSession(captureRingBuffer: pcmRing)
        _ = LoopbackAudioCaptureSession.findLoopbackInputDevice()
        loopSession.stop()

        // 3d. SignalPathTopologyStore full lifecycle, sanitization & summaryText
        let topoStore = SignalPathTopologyStore(storageKey: "AMRTestSignalPathTopology_\(UUID().uuidString)")
        XCTAssertFalse(topoStore.current.hasActiveCustomization)
        XCTAssertTrue(topoStore.summaryText(isEn: true).contains("Standard chain"))
        XCTAssertTrue(topoStore.summaryText(isEn: false).contains("Стандартный тракт"))

        let applied = topoStore.applyDictionary([
            "dac_name_override": "LAiV Harmony DAC 2\n",
            "dac_connection_label": "I2S\tLVDS",
            "nodes": [
                ["id": "dup-id", "role": "ddc", "name": "Singxer SU-6", "connection": "USB", "details": "OCXO", "placement": "before_dac", "enabled": true],
                ["id": "dup-id", "role": "preamp", "name": "Holo Serene", "connection": "XLR", "placement": "after_dac", "enabled": true],
                ["role": "power_amp", "name": "Benchmark AHB2", "connection": "XLR", "placement": "after_amp", "enabled": true],
                ["role": "custom", "name": "   ", "enabled": true] // empty name filtered out
            ]
        ])
        XCTAssertTrue(applied.hasActiveCustomization)
        XCTAssertEqual(applied.nodes.count, 3)
        XCTAssertNotEqual(applied.nodes[0].id, applied.nodes[1].id)
        let summaryEn = topoStore.summaryText(isEn: true, activeDacName: "USB DAC", hasExternalAmp: true, ampName: "Rotel")
        XCTAssertTrue(summaryEn.contains("Singxer SU-6") && summaryEn.contains("LAiV Harmony DAC 2") && summaryEn.contains("Holo Serene") && summaryEn.contains("Rotel") && summaryEn.contains("Benchmark AHB2"))
        _ = topoStore.toDictionary()
        _ = topoStore.replace(SignalPathTopologyConfig())

        // 3e. AppleSoundCheckService local WAV loudness scanner, iTunNORM UTF-8 & UTF-16LE, provisional LRU
        let scIso = AppleSoundCheckService(customCacheFileURL: tmpDir.appendingPathComponent("sc_cov.json"))
        let wavLoudness = scIso.computeLocalFileLoudnessGainDb(fileURL: wavURL)
        XCTAssertNotNil(wavLoudness)

        let normHex = " 000003E8 000003E8 00000000 00000000 00000000 00000000 00007FFF 00007FFF 00000000 00000000"
        XCTAssertEqual(AppleSoundCheckService.parseITunNormHex(normHex) ?? 99, 0.0, accuracy: 0.01)
        XCTAssertNil(AppleSoundCheckService.parseITunNormHex("00000000 00000000"))

        var utf8Tag = Data("moov.udta.iTunNORM".utf8)
        utf8Tag.append(Data(normHex.utf8))
        XCTAssertEqual(AppleSoundCheckService.extractITunNormGainDb(from: utf8Tag) ?? 99, 0.0, accuracy: 0.01)

        var utf16Tag = Data([0x69, 0x00, 0x54, 0x00, 0x75, 0x00, 0x6E, 0x00, 0x4E, 0x00, 0x4F, 0x00, 0x52, 0x00, 0x4D])
        for ch in normHex.utf8 {
            utf16Tag.append(ch)
            utf16Tag.append(0x00)
        }
        XCTAssertEqual(AppleSoundCheckService.extractITunNormGainDb(from: utf16Tag) ?? 99, 0.0, accuracy: 0.01)

        scIso.lock.withLock {
            for idx in 0..<(AppleSoundCheckService.maxProvisionalKeys + 8) {
                scIso.insertProvisionalKeyLocked("artist:track_\(idx)")
            }
            scIso.removeProvisionalKeyLocked("artist:track_500")
        }
        XCTAssertLessThanOrEqual(scIso.lock.withLock { scIso.liveDspProvisionalKeys.count }, AppleSoundCheckService.maxProvisionalKeys)
    }

    // MARK: - 4. AudioEngineController Network Subscribers, Device Eligibility, Tap Ingestion & RoomAcousticService

    func testAudioEngineControllerNetworkDispatchTapIngestionAndRoomAcousticPreDSP() async {
        let controller = AudioEngineController.shared
        let savedCfg = controller.currentConfigurationSnapshot()
        defer {
            Task { await controller.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough)) }
            _ = savedCfg
        }

        // 4a. USBDACAvailabilitySummary & evaluateUSBDACAvailability all branches
        let usbDac = AudioOutputDevice(
            id: 101, uid: "usb-singxer-1", name: "Singxer SU-6",
            iconName: "hifispeaker",
            currentSampleRate: 48_000,
            availableSampleRates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000],
            isDefault: false, transportType: "usb", isUSB: true,
            maxBitDepth: 32, supportsNOS: true, supportsDSDDoP: true, maxDSDRate: 256
        )
        let spk = AudioOutputDevice(
            id: 50, uid: "builtin-spk", name: "MacBook Pro Speakers",
            iconName: "laptopcomputer",
            currentSampleRate: 48_000,
            availableSampleRates: [44_100, 48_000, 96_000],
            isDefault: true, transportType: "builtin", isUSB: false,
            maxBitDepth: 24, supportsNOS: false, supportsDSDDoP: false, maxDSDRate: 0
        )
        let unselected = AudioEngineController.evaluateUSBDACAvailability(devices: [spk, usbDac], defaultDevice: spk)
        XCTAssertFalse(unselected.hasEligibleUSBDAC)
        XCTAssertEqual(unselected.unselectedConnectedDACName, "Singxer SU-6")
        XCTAssertTrue(unselected.isModeSupported(.bitPerfectPassthrough))
        XCTAssertFalse(unselected.isModeSupported(.hqNOSPCM))
        XCTAssertFalse(unselected.isModeSupported(.sdmDoP, dsdRate: .dsd64))

        let hoggedAvail = AudioEngineController.evaluateUSBDACAvailability(
            devices: [spk, usbDac], defaultDevice: spk, activeHoggedDeviceUID: "usb-singxer-1"
        )
        XCTAssertTrue(hoggedAvail.hasEligibleUSBDAC)
        XCTAssertTrue(hoggedAvail.isModeSupported(.hqNOSPCM))
        XCTAssertTrue(hoggedAvail.isModeSupported(.sdmDoP, dsdRate: .dsd256))
        XCTAssertFalse(hoggedAvail.isModeSupported(.sdmDoP, dsdRate: .dsd512)) // blocked on local DoP <= 256

        let pinnedAvail = AudioEngineController.evaluateUSBDACAvailability(
            devices: [spk, usbDac], defaultDevice: spk, pinnedAutoDeviceUID: "usb-singxer-1"
        )
        XCTAssertTrue(pinnedAvail.hasEligibleUSBDAC)

        let explicitTargetAvail = AudioEngineController.evaluateUSBDACAvailability(
            devices: [spk, usbDac], defaultDevice: spk, targetDeviceUID: "usb-singxer-1"
        )
        XCTAssertTrue(explicitTargetAvail.hasEligibleUSBDAC)

        let missingTargetAvail = AudioEngineController.evaluateUSBDACAvailability(
            devices: [spk, usbDac], defaultDevice: spk, targetDeviceUID: "missing-uid"
        )
        XCTAssertFalse(missingTargetAvail.hasEligibleUSBDAC)

        // 4b. Network DSP Stream Subscribers (.dsdiff, .dsf, .pcm24LE) + Silence Tile + Mach constraints
        let machParams = AudioEngineController.computeMachTimeConstraintParams(chunkDurationMs: 10)
        XCTAssertEqual(machParams.periodMs, 10.0)
        XCTAssertLessThan(machParams.computationMs, machParams.constraintMs)

        let dffId = UUID()
        let dsfId = UUID()
        let pcmId = UUID()
        let chunkLock = NSLock()
        nonisolated(unsafe) var dffBytes = 0
        nonisolated(unsafe) var dsfBytes = 0
        nonisolated(unsafe) var pcmBytes = 0

        controller.addNetworkDSPStreamSubscriber(id: dffId, format: .dsdiff) { d in
            chunkLock.withLock { dffBytes += d.count }
        }
        controller.addNetworkDSPStreamSubscriber(id: dsfId, format: .dsf) { d in
            chunkLock.withLock { dsfBytes += d.count }
        }
        controller.addNetworkDSPStreamSubscriber(id: pcmId, format: .pcm24LE) { d in
            chunkLock.withLock { pcmBytes += d.count }
        }
        defer {
            controller.removeNetworkDSPStreamSubscriber(id: dffId)
            controller.removeNetworkDSPStreamSubscriber(id: dsfId)
            controller.removeNetworkDSPStreamSubscriber(id: pcmId)
        }
        XCTAssertGreaterThanOrEqual(controller.networkSubscriberCount, 3)

        var leftMSB = [UInt8](repeating: 0x69, count: 4096)
        var rightMSB = [UInt8](repeating: 0x69, count: 4096)
        var outScratch = [UInt8](repeating: 0, count: 16_384)
        controller.dispatchNetworkDSDPlanarBytes(
            leftMSB: &leftMSB, rightMSB: &rightMSB, byteCountPerChannel: 4096, scratch: &outScratch
        )
        var nosWords = [Int32](repeating: 0x0012_3400, count: 512)
        controller.dispatchNetworkNOSPCM24Words(words: &nosWords, frameCount: 256, scratch: &outScratch)

        let sdmRoute = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 48_000,
            configuration: EngineConfiguration(mode: .sdmDoP, dsdRate: .dsd128),
            supportedDeviceSampleRates: []
        )
        controller.dispatchNetworkSilenceTile(
            route: sdmRoute, inputFrames: 64, dsdScratchL: &leftMSB, dsdScratchR: &rightMSB,
            maxDSDBytesPerChannel: 4096, outScratch: &outScratch
        )
        let nosRoute = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 48_000,
            configuration: EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 384_000),
            supportedDeviceSampleRates: []
        )
        controller.dispatchNetworkSilenceTile(
            route: nosRoute, inputFrames: 64, dsdScratchL: &leftMSB, dsdScratchR: &rightMSB,
            maxDSDBytesPerChannel: 4096, outScratch: &outScratch
        )

        XCTAssertGreaterThan(chunkLock.withLock { dffBytes }, 0)
        XCTAssertGreaterThan(chunkLock.withLock { dsfBytes }, 0)
        XCTAssertGreaterThan(chunkLock.withLock { pcmBytes }, 0)

        // 4c. AudioProcessTapService: processCoreAudioInput (planar & interleaved), quantization (16-bit & 24-bit TPDF), HAL rate helpers
        let tap = AudioProcessTapService.shared
        XCTAssertEqual(AudioProcessTapService.resolveBestHostClockRate(requestedRate: 192_000, availableRates: [44_100, 48_000, 96_000]), 96_000)
        XCTAssertEqual(AudioProcessTapService.resolveBestHostClockRate(requestedRate: 176_400, availableRates: [44_100, 48_000]), 44_100)

        tap.simulatedHostSupportedRatesForTesting = [44_100.0, 48_000.0, 96_000.0]
        XCTAssertEqual(tap.resolveEffectiveTapSampleRate(forRequestedRate: 192_000), 96_000)
        let bridgeRates: [Double] = [44_100, 48_000, 96_000, 176_400, 192_000, 352_800, 384_000]
        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: bridgeRates,
            engagedSampleRateHz: nil
        )
        XCTAssertEqual(tap.resolveEffectiveTapSampleRate(forRequestedRate: 192_000), 192_000)
        _ = AMRHiResBridgeManager.shared.resolveUIState()
        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: bridgeRates,
            engagedSampleRateHz: 192_000
        )
        if case .engagedInHogMode = AMRHiResBridgeManager.shared.resolveUIState() {} else {
            XCTFail("Expected engagedInHogMode simulated UI state")
        }
        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(deviceID: nil)
        tap.simulatedHostSupportedRatesForTesting = nil

        // Driver version SHA-256 comparison logic
        let vOld = AMRHiResBridgeManager.DriverVersionInfo(shortVersion: "1.0.0", buildNumber: 2, sourceSHA256: nil)
        let vBaseline = AMRHiResBridgeManager.DriverVersionInfo(
            shortVersion: "1.0.1", buildNumber: 3, sourceSHA256: AMRHiResBridgeManager.baselineBuild2SourceSHA256
        )
        XCTAssertFalse(AMRHiResBridgeManager.isDriverUpdateRequired(installed: vOld, bundled: vBaseline))
        let vChanged = AMRHiResBridgeManager.DriverVersionInfo(shortVersion: "1.0.2", buildNumber: 4, sourceSHA256: "deadbeef")
        XCTAssertTrue(AMRHiResBridgeManager.isDriverUpdateRequired(installed: vBaseline, bundled: vChanged))

        // Quantizer 16-bit & 24-bit with & without TPDF dither
        var qL = [Float](repeating: 0.25, count: 64)
        var qR = [Float](repeating: -0.25, count: 64)
        var qOut = [UInt8](repeating: 0, count: 64 * 6)
        for bits in [16, 24] {
            for dither in [false, true] {
                var dstIdx = 0
                tap.quantizeScratchTileToPCMBytes(
                    left: &qL, right: &qR, tileCount: 64, bitDepth: bits,
                    dstPtr: &qOut, dstIdx: &dstIdx, enableTPDFDither: dither
                )
                XCTAssertEqual(dstIdx, 64 * 2 * (bits == 16 ? 2 : 3))
            }
        }

        // Feed planar & interleaved AudioBufferList into processCoreAudioInput with an active stream subscriber
        let subId = UUID()
        let rxLock = NSLock()
        nonisolated(unsafe) var rxStreamBytes = 0
        tap.addSubscriber(id: subId) { chunk in
            rxLock.withLock { rxStreamBytes += chunk.count }
        }
        tap.runSyncOnQueue {}
        defer {
            tap.removeSubscriber(id: subId)
            tap.runSyncOnQueue {}
        }

        var planarL = (0..<1024).map { Float(0.2 * sin(Double($0) * 0.1)) }
        var planarR = planarL
        let abl2Raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride,
            alignment: 16
        )
        defer { abl2Raw.deallocate() }
        let abl2Ptr = abl2Raw.assumingMemoryBound(to: AudioBufferList.self)
        planarL.withUnsafeMutableBytes { lRaw in
            planarR.withUnsafeMutableBytes { rRaw in
                abl2Ptr.pointee.mNumberBuffers = 2
                let mut = UnsafeMutableAudioBufferListPointer(abl2Ptr)
                mut[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(1024 * 4), mData: lRaw.baseAddress)
                mut[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(1024 * 4), mData: rRaw.baseAddress)
                for _ in 0..<4 {
                    tap.processCoreAudioInput(inInputData: abl2Ptr)
                }
            }
        }

        var interLR = (0..<2048).map { Float(0.15 * cos(Double($0) * 0.05)) }
        interLR.withUnsafeMutableBytes { iRaw in
            var abl1 = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(2048 * 4), mData: iRaw.baseAddress)
            )
            for _ in 0..<4 {
                tap.processCoreAudioInput(inInputData: &abl1)
            }
        }
        for _ in 0..<30 {
            if rxLock.withLock({ rxStreamBytes }) > 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(rxLock.withLock { rxStreamBytes }, 0)
        tap.suspendForHardwareTeardownSync()

        // 4d. RoomAcousticService isolated Pre-DSP ring ingestion, rendering & Pink Noise WAV chunks
        let roomSuite = "AMRTestRoomCov_\(UUID().uuidString)"
        let roomUD = UserDefaults(suiteName: roomSuite)!
        defer { roomUD.removePersistentDomain(forName: roomSuite) }
        let isoRoom = RoomAcousticService(
            userDefaults: roomUD,
            isIsolatedInstance: true
        )
        let configureIsoRoom: () -> Void = {
            os_unfair_lock_lock(&isoRoom.localEQRingLock)
            isoRoom.localEQRingUnitActiveFlag = true
            isoRoom.localEQRingConfiguredUnitRate = 48_000.0
            isoRoom.resetLocalPassthroughRingLocked(sampleRate: 48_000.0, armFadeIn: true)
            os_unfair_lock_unlock(&isoRoom.localEQRingLock)
        }
        configureIsoRoom()

        let feedFrames = 4096
        var feedL = [Float](repeating: 0.1, count: feedFrames)
        var feedR = [Float](repeating: -0.1, count: feedFrames)
        isoRoom.feedLocalPassthroughPlanarFloat32(left: &feedL, right: &feedR, frames: feedFrames, sampleRate: 48_000)
        var feedInter = [Float](repeating: 0.08, count: feedFrames * 2)
        isoRoom.feedLocalPassthroughInterleavedFloat32(interleaved: &feedInter, frames: feedFrames, channels: 2, sampleRate: 48_000)

        var renderL = [Float](repeating: 0.0, count: 512)
        var renderR = [Float](repeating: 0.0, count: 512)
        isoRoom.renderLocalPassthroughBlock(leftOut: &renderL, rightOut: &renderR, frames: 512, useStartupCushion: false)
        isoRoom.resetLocalPassthroughBufferForRateTransition(sampleRateHz: 96_000.0)

        var pinkL = [Float](repeating: 0, count: 256)
        var pinkR = [Float](repeating: 0, count: 256)
        isoRoom.fillPinkNoiseStereoFloat32(left: &pinkL, right: &pinkR, frameCount: 256)
        XCTAssertEqual(isoRoom.makePinkNoiseWAVChunk(sampleRate: 48_000, bitDepth: 16, frameCount: 128).count, 128 * 4)
        XCTAssertEqual(isoRoom.makePinkNoiseWAVChunk(sampleRate: 48_000, bitDepth: 24, frameCount: 128).count, 128 * 6)
        let clientUUID = UUID()
        isoRoom.startTestSignal(durationSeconds: 5.0, initiatingClientID: clientUUID)
        XCTAssertTrue(isoRoom.isTestSignalPlaying)
        isoRoom.stopTestSignalIfInitiatedBy(clientID: clientUUID)
        XCTAssertFalse(isoRoom.isTestSignalPlaying)

        // 4e. BitPerfectLogMonitor+StereoMaster enforce & reversible backup restoration
        let prefLock = NSLock()
        nonisolated(unsafe) var mockAtmos: Int? = BitPerfectLogMonitor.musicDolbyAtmosAutomatic
        nonisolated(unsafe) var mockLossless: Bool? = false
        nonisolated(unsafe) var mockStreamQ: Int? = BitPerfectLogMonitor.musicStreamQualityAAC256
        nonisolated(unsafe) var mockDownQ: Int? = BitPerfectLogMonitor.musicStreamQualityAAC256
        nonisolated(unsafe) var mockSC: Bool? = true
        nonisolated(unsafe) var mockSE: Bool? = true
        nonisolated(unsafe) var mockEQ: Bool? = true

        BitPerfectLogMonitor.shared.musicStereoMasterPrefAccessorForTesting = StereoMasterPreferencesAccessor(
            readDolbyAtmos: { prefLock.withLock { mockAtmos } },
            writeDolbyAtmos: { v in prefLock.withLock { mockAtmos = v } },
            readLosslessEnabled: { prefLock.withLock { mockLossless } },
            writeLosslessEnabled: { v in prefLock.withLock { mockLossless = v } },
            readStreamQuality: { prefLock.withLock { mockStreamQ } },
            writeStreamQuality: { v in prefLock.withLock { mockStreamQ = v } },
            readDownloadQuality: { prefLock.withLock { mockDownQ } },
            writeDownloadQuality: { v in prefLock.withLock { mockDownQ = v } },
            readSoundCheckEnabled: { prefLock.withLock { mockSC } },
            writeSoundCheckEnabled: { v in prefLock.withLock { mockSC = v } },
            readSoundEnhancerEnabled: { prefLock.withLock { mockSE } },
            writeSoundEnhancerEnabled: { v in prefLock.withLock { mockSE = v } },
            readEQEnabled: { prefLock.withLock { mockEQ } },
            writeEQEnabled: { v in prefLock.withLock { mockEQ = v } }
        )
        defer { BitPerfectLogMonitor.shared.musicStereoMasterPrefAccessorForTesting = nil }

        BitPerfectLogMonitor.shared.syncMusicAppStereoMasterPreferences(enabled: true)
        XCTAssertEqual(prefLock.withLock { mockAtmos }, BitPerfectLogMonitor.musicDolbyAtmosOff)
        XCTAssertEqual(prefLock.withLock { mockLossless }, true)
        XCTAssertEqual(prefLock.withLock { mockStreamQ }, BitPerfectLogMonitor.musicStreamQualityHiRes192k)
        XCTAssertEqual(prefLock.withLock { mockSC }, false)
        XCTAssertEqual(prefLock.withLock { mockSE }, false)
        XCTAssertEqual(prefLock.withLock { mockEQ }, false)

        BitPerfectLogMonitor.shared.syncMusicAppStereoMasterPreferences(enabled: false)
        XCTAssertEqual(prefLock.withLock { mockAtmos }, BitPerfectLogMonitor.musicDolbyAtmosAutomatic)
        XCTAssertEqual(prefLock.withLock { mockSC }, true)
    }
}
