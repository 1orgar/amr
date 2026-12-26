import XCTest
import CoreAudio
@testable import AMRMac

final class AudioProcessTapServiceTests: XCTestCase {

    func testMakeWAVHeaderStructure16Bit() {
        let service = AudioProcessTapService.shared
        let header = service.makeWAVHeader(sampleRate: 44100, bitDepth: 16)

        XCTAssertEqual(header.count, 44, "Standard PCM WAV header must be exactly 44 bytes")

        let riff = String(data: header.subdata(in: 0..<4), encoding: .ascii)
        XCTAssertEqual(riff, "RIFF")

        let wave = String(data: header.subdata(in: 8..<12), encoding: .ascii)
        XCTAssertEqual(wave, "WAVE")

        let fmt = String(data: header.subdata(in: 12..<16), encoding: .ascii)
        XCTAssertEqual(fmt, "fmt ")

        let dataTag = String(data: header.subdata(in: 36..<40), encoding: .ascii)
        XCTAssertEqual(dataTag, "data")

        // Subchunk1 size should be 16 for PCM
        let subchunk1Size: UInt32 = header.subdata(in: 16..<20).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(subchunk1Size, 16)

        // AudioFormat should be 1 (PCM)
        let format: UInt16 = header.subdata(in: 20..<22).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(format, 1)

        // Channels should be 2 (Stereo)
        let channels: UInt16 = header.subdata(in: 22..<24).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(channels, 2)

        // Bits per sample should be 16
        let bits: UInt16 = header.subdata(in: 34..<36).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(bits, 16)

        // Block align should be channels * (bits / 8) = 2 * 2 = 4
        let blockAlign: UInt16 = header.subdata(in: 32..<34).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(blockAlign, 4)

        // Byte rate should be sampleRate * blockAlign = 44100 * 4
        let byteRate: UInt32 = header.subdata(in: 28..<32).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let sampleRate: UInt32 = header.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(sampleRate, 44100)
        XCTAssertEqual(byteRate, 44100 * 4)
    }

    func testMakeWAVHeaderStructure24Bit() {
        let service = AudioProcessTapService.shared
        let header = service.makeWAVHeader(sampleRate: 96000, bitDepth: 24)

        XCTAssertEqual(header.count, 44, "Standard PCM WAV header must be exactly 44 bytes")

        // Bits per sample should be 24
        let bits: UInt16 = header.subdata(in: 34..<36).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(bits, 24)

        // Block align should be channels * (bits / 8) = 2 * 3 = 6
        let blockAlign: UInt16 = header.subdata(in: 32..<34).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(blockAlign, 6)

        // Byte rate should be sampleRate * blockAlign = 96000 * 6
        let byteRate: UInt32 = header.subdata(in: 28..<32).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let sampleRate: UInt32 = header.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(sampleRate, 96000)
        XCTAssertEqual(byteRate, 96000 * 6)
    }

    func testSubscribersManagement() {
        let service = AudioProcessTapService.shared
        let sub1 = UUID()
        let sub2 = UUID()

        service.addSubscriber(id: sub1) { _ in }
        XCTAssertTrue(service.hasSubscribers)

        service.addSubscriber(id: sub2) { _ in }
        XCTAssertTrue(service.hasSubscribers)

        service.removeSubscriber(id: sub1)
        XCTAssertTrue(service.hasSubscribers)

        service.removeSubscriber(id: sub2)
    }

    func testMakeWAVHeaderWithCustomSampleRatesAndBitDepths() {
        let service = AudioProcessTapService.shared
        for rate in [44100, 48000, 88200, 96000, 176400, 192000] {
            // Test 16-bit
            let header16 = service.makeWAVHeader(sampleRate: rate, bitDepth: 16)
            XCTAssertEqual(header16.count, 44)
            let sRate16: UInt32 = header16.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            XCTAssertEqual(sRate16, UInt32(rate))
            let byteRate16: UInt32 = header16.subdata(in: 28..<32).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            XCTAssertEqual(byteRate16, UInt32(rate * 4))
            let bits16: UInt16 = header16.subdata(in: 34..<36).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
            XCTAssertEqual(bits16, 16)

            // Test 24-bit
            let header24 = service.makeWAVHeader(sampleRate: rate, bitDepth: 24)
            XCTAssertEqual(header24.count, 44)
            let sRate24: UInt32 = header24.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            XCTAssertEqual(sRate24, UInt32(rate))
            let byteRate24: UInt32 = header24.subdata(in: 28..<32).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            XCTAssertEqual(byteRate24, UInt32(rate * 6))
            let bits24: UInt16 = header24.subdata(in: 34..<36).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
            XCTAssertEqual(bits24, 24)
        }
    }

    func testSetFormat() {
        let service = AudioProcessTapService.shared
        service.setFormat(sampleRate: 96000, bitDepth: 24)
        let header = service.makeWAVHeader(sampleRate: 96000, bitDepth: 24)
        let sRate: UInt32 = header.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(sRate, 96000)
        let bits: UInt16 = header.subdata(in: 34..<36).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        XCTAssertEqual(bits, 24)
    }

    // MARK: - Item 1: BluOS / DLNA 176.4 & 192 kHz Virtual Clock & Zero Double-Resample

    func testDLNAHiResSampleRateResolutionEliminatesDoubleResamplingWithAndWithoutVirtualBridge() {
        let service = AudioProcessTapService.shared
        let bridgeMgr = AMRHiResBridgeManager.shared
        defer {
            service.simulatedHostSupportedRatesForTesting = nil
            bridgeMgr.configureSimulatedBridgeForTesting(deviceID: nil, rates: [])
        }

        // 1. Without AMRHiResBridge on a <= 96 kHz Mac mini speaker:
        //    must resolve honestly to 96 kHz / 88.2 kHz (never asking Aggregate Tap to upsample 96 -> 192!)
        bridgeMgr.configureSimulatedBridgeForTesting(deviceID: nil, rates: [])
        service.simulatedHostSupportedRatesForTesting = [44_100, 48_000, 88_200, 96_000]
        XCTAssertEqual(service.resolveEffectiveTapSampleRate(forRequestedRate: 192_000), 96_000)
        XCTAssertEqual(service.resolveEffectiveTapSampleRate(forRequestedRate: 176_400), 88_200)
        XCTAssertEqual(service.resolveEffectiveTapSampleRate(forRequestedRate: 96_000), 96_000)

        // On HDMI-only output capped at 48 kHz:
        service.simulatedHostSupportedRatesForTesting = [44_100, 48_000]
        XCTAssertEqual(service.resolveEffectiveTapSampleRate(forRequestedRate: 192_000), 48_000)
        XCTAssertEqual(service.resolveEffectiveTapSampleRate(forRequestedRate: 176_400), 44_100)

        // 2. With AMRHiResBridge (44.1 – 384 kHz) available:
        //    even on a Mac with <= 96 kHz physical speakers, BluOS / DLNA captures 176.4 & 192 kHz 1:1!
        bridgeMgr.configureSimulatedBridgeForTesting(
            deviceID: 777,
            rates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
        )
        XCTAssertEqual(service.resolveEffectiveTapSampleRate(forRequestedRate: 192_000), 192_000)
        XCTAssertEqual(service.resolveEffectiveTapSampleRate(forRequestedRate: 176_400), 176_400)
    }

    // MARK: - Item 2: Bit-Exact 2^15 / 2^23 PCM Quantization & Conditional TPDF Dither

    func testBitExactPowerOfTwoPCMQuantizationAndConditionalPreDSPDither() {
        let service = AudioProcessTapService.shared

        // 1. 16-bit bit-exact round-trip when Pre-DSP is OFF (enableTPDFDither = false)
        let exact16Codes: [Int16] = [-32768, -16384, -12345, -1, 0, 1, 12345, 16384, 32767]
        let float16L = exact16Codes.map { Float($0) / 32_768.0 }
        let float16R = exact16Codes.reversed().map { Float($0) / 32_768.0 }
        var bytes16 = [UInt8](repeating: 0, count: exact16Codes.count * 4)
        var dstIdx16 = 0
        float16L.withUnsafeBufferPointer { lPtr in
            float16R.withUnsafeBufferPointer { rPtr in
                bytes16.withUnsafeMutableBufferPointer { outPtr in
                    service.quantizeScratchTileToPCMBytes(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        tileCount: exact16Codes.count,
                        bitDepth: 16,
                        dstPtr: outPtr.baseAddress!,
                        dstIdx: &dstIdx16,
                        enableTPDFDither: false
                    )
                }
            }
        }
        XCTAssertEqual(dstIdx16, exact16Codes.count * 4)
        let rev16Codes = Array(exact16Codes.reversed())
        for i in 0..<exact16Codes.count {
            let base = i * 4
            let uL = UInt16(bytes16[base]) | (UInt16(bytes16[base + 1]) << 8)
            let uR = UInt16(bytes16[base + 2]) | (UInt16(bytes16[base + 3]) << 8)
            XCTAssertEqual(Int16(bitPattern: uL), exact16Codes[i], "16-bit code \(exact16Codes[i]) must reconstruct with 0 LSB error")
            XCTAssertEqual(Int16(bitPattern: uR), rev16Codes[i], "16-bit code \(rev16Codes[i]) must reconstruct with 0 LSB error")
        }

        // 2. 24-bit bit-exact round-trip when Pre-DSP is OFF (enableTPDFDither = false)
        let exact24Codes: [Int32] = [-8_388_608, -4_194_304, -1_234_567, -1, 0, 1, 1_234_567, 4_194_304, 8_388_607]
        let float24L = exact24Codes.map { Float($0) / 8_388_608.0 }
        let float24R = exact24Codes.reversed().map { Float($0) / 8_388_608.0 }
        var bytes24 = [UInt8](repeating: 0, count: exact24Codes.count * 6)
        var dstIdx24 = 0
        float24L.withUnsafeBufferPointer { lPtr in
            float24R.withUnsafeBufferPointer { rPtr in
                bytes24.withUnsafeMutableBufferPointer { outPtr in
                    service.quantizeScratchTileToPCMBytes(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        tileCount: exact24Codes.count,
                        bitDepth: 24,
                        dstPtr: outPtr.baseAddress!,
                        dstIdx: &dstIdx24,
                        enableTPDFDither: false
                    )
                }
            }
        }
        XCTAssertEqual(dstIdx24, exact24Codes.count * 6)
        let rev24Codes = Array(exact24Codes.reversed())
        let decode24LE: (UInt8, UInt8, UInt8) -> Int32 = { b0, b1, b2 in
            let raw = UInt32(b0) | (UInt32(b1) << 8) | (UInt32(b2) << 16)
            return ((raw & 0x0080_0000) != 0) ? Int32(bitPattern: raw | 0xFF00_0000) : Int32(bitPattern: raw)
        }
        for i in 0..<exact24Codes.count {
            let base = i * 6
            let decL = decode24LE(bytes24[base], bytes24[base + 1], bytes24[base + 2])
            let decR = decode24LE(bytes24[base + 3], bytes24[base + 4], bytes24[base + 5])
            XCTAssertEqual(decL, exact24Codes[i], "24-bit code \(exact24Codes[i]) must reconstruct with 0 LSB error")
            XCTAssertEqual(decR, rev24Codes[i], "24-bit code \(rev24Codes[i]) must reconstruct with 0 LSB error")
        }

        // 3. When Pre-DSP is active (enableTPDFDither = true), dither stays bounded within ±1 LSB and actually decorrelates quantization error
        let constZeros = [Float](repeating: 0.25, count: 64)
        var dithered24 = [UInt8](repeating: 0, count: 64 * 6)
        var dstDither = 0
        constZeros.withUnsafeBufferPointer { ptr in
            dithered24.withUnsafeMutableBufferPointer { outPtr in
                service.quantizeScratchTileToPCMBytes(
                    left: ptr.baseAddress!,
                    right: ptr.baseAddress!,
                    tileCount: 64,
                    bitDepth: 24,
                    dstPtr: outPtr.baseAddress!,
                    dstIdx: &dstDither,
                    enableTPDFDither: true
                )
            }
        }
        let target24: Int32 = 2_097_152 // 0.25 * 2^23
        var uniqueCodes = Set<Int32>()
        for i in 0..<64 {
            let cL = decode24LE(dithered24[i * 6], dithered24[i * 6 + 1], dithered24[i * 6 + 2])
            XCTAssertLessThanOrEqual(abs(cL - target24), 1, "TPDF dither must stay strictly within ±1 LSB")
            uniqueCodes.insert(cL)
        }
        XCTAssertGreaterThan(uniqueCodes.count, 1, "TPDF dither must toggle adjacent LSBs when Pre-DSP is active")
    }

    // MARK: - Item 4: Local Passthrough Pre-DSP mlock Ring Wrap-Around memcpy & 24-bit TPDF Dither

    func testLocalPassthroughPreDSPMlockRingWrapAroundMemcpyAnd24BitTPDFDither() {
        let suiteName = "org.ksholokhov.amr.tests.roomeq.ring.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        let service = RoomAcousticService(userDefaults: ud, isIsolatedInstance: true)
        service.setCorrectionEnabled(false)
        service.setSimulatedLocalPassthroughActiveForTesting(true, initialSampleRateHz: 48_000.0)
        // Disarm startup fade-in so exact sample continuity across ring wrap-around is measured 1:1
        os_unfair_lock_lock(&service.localEQRingLock)
        service.localEQFadeInCurrent = 1.0
        service.localEQFadeInStep = 0.0
        service.localEQRingPrimed = true
        os_unfair_lock_unlock(&service.localEQRingLock)

        // 1. Push and drain 18 blocks of 4000 frames (72,000 frames > 65,536 capacity!) to exercise 2-segment wrap-around memcpy
        let chunkFrames = 4000
        var outL = [Float](repeating: 0, count: chunkFrames)
        var outR = [Float](repeating: 0, count: chunkFrames)
        let lsb24Tol: Float = 2.5 / 8_388_608.0

        for block in 0..<18 {
            var inL = [Float](repeating: 0, count: chunkFrames)
            var inR = [Float](repeating: 0, count: chunkFrames)
            for i in 0..<chunkFrames {
                let globalIdx = block * chunkFrames + i
                inL[i] = Float(sin(Double(globalIdx) * 0.031)) * 0.5
                inR[i] = Float(cos(Double(globalIdx) * 0.027)) * 0.5
            }
            inL.withUnsafeBufferPointer { lPtr in
                inR.withUnsafeBufferPointer { rPtr in
                    service.feedLocalPassthroughPlanarFloat32(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frames: chunkFrames,
                        sampleRate: 48_000
                    )
                }
            }
            outL.withUnsafeMutableBufferPointer { lOut in
                outR.withUnsafeMutableBufferPointer { rOut in
                    service.renderLocalPassthroughBlock(
                        leftOut: lOut.baseAddress!,
                        rightOut: rOut.baseAddress!,
                        frames: chunkFrames,
                        useStartupCushion: false
                    )
                }
            }
            for i in stride(from: 0, to: chunkFrames, by: 37) {
                XCTAssertEqual(outL[i], inL[i], accuracy: lsb24Tol, "Wrap-around block \(block) sample \(i) L mismatch")
                XCTAssertEqual(outR[i], inR[i], accuracy: lsb24Tol, "Wrap-around block \(block) sample \(i) R mismatch")
            }
        }

        // 2. Pure digital silence (0.0) must NOT receive TPDF dither noise (stays exact 0.0)
        let zeros = [Float](repeating: 0.0, count: 512)
        var silentOutL = [Float](repeating: 1.0, count: 512)
        var silentOutR = [Float](repeating: 1.0, count: 512)
        zeros.withUnsafeBufferPointer { zPtr in
            service.feedLocalPassthroughPlanarFloat32(left: zPtr.baseAddress!, right: zPtr.baseAddress!, frames: 512, sampleRate: 48_000)
        }
        silentOutL.withUnsafeMutableBufferPointer { lOut in
            silentOutR.withUnsafeMutableBufferPointer { rOut in
                service.renderLocalPassthroughBlock(leftOut: lOut.baseAddress!, rightOut: rOut.baseAddress!, frames: 512, useStartupCushion: false)
            }
        }
        XCTAssertTrue(silentOutL.allSatisfy { $0 == 0.0 }, "Pure digital silence must stay exact 0.0 without dither noise")
        XCTAssertTrue(silentOutR.allSatisfy { $0 == 0.0 }, "Pure digital silence must stay exact 0.0 without dither noise")
    }

    // MARK: - Item 5: 4096-Frame HALS_MultiTap Overrun Prevention (`Prove 48k -> Mad World 88.2k` Gapless Prebuffer)

    func testResolveOptimalTapBufferFrameSizePreventsMultiTapOverrunInDSPNetworkAndWLEDModes() {
        // 1. Whenever DSP, network streaming, or a muted tap is active (even if WLED is also ON and host reports 512),
        //    AMR Tap Aggregate MUST use 4096 frames (8 x 512 DSP tiles) so mid-track AQMEIO_HAL cross-rate gapless
        //    AudioQueue attach (which resizes host IOBufferFrameSize to 4096) never overruns HALS_MultiTap.
        for rate in [44_100, 48_000, 88_200, 96_000, 176_400, 192_000] {
            XCTAssertEqual(
                AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                    sampleRate: rate,
                    isDSPOrNetworkPipelineActive: true,
                    isMutedTap: true,
                    isWLEDActive: true,
                    hostOutputBufferFrameSize: 512
                ),
                4096,
                "DSP/Network muted tap at \(rate) Hz must always lock to 4096 frames"
            )
            XCTAssertEqual(
                AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                    sampleRate: rate,
                    isDSPOrNetworkPipelineActive: false,
                    isMutedTap: true,
                    isWLEDActive: true,
                    hostOutputBufferFrameSize: 0
                ),
                4096,
                "Muted tap at \(rate) Hz must always lock to 4096 frames"
            )
            XCTAssertEqual(
                AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                    sampleRate: rate,
                    isDSPOrNetworkPipelineActive: false,
                    isMutedTap: false,
                    isWLEDActive: false,
                    hostOutputBufferFrameSize: 512
                ),
                4096,
                "Passive spectral analysis without WLED at \(rate) Hz must use 4096 frames"
            )
        }

        // 2. Purely passive unmuted WLED visualizer uses low-latency 512/1024/2048 frames ONLY when host buffer <= desired,
        //    and immediately scales up to >= hostOutputBufferFrameSize (e.g. 4096) so HALS_MultiTap never wraps.
        XCTAssertEqual(
            AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                sampleRate: 48_000,
                isDSPOrNetworkPipelineActive: false,
                isMutedTap: false,
                isWLEDActive: true,
                hostOutputBufferFrameSize: 512
            ),
            512
        )
        XCTAssertEqual(
            AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                sampleRate: 96_000,
                isDSPOrNetworkPipelineActive: false,
                isMutedTap: false,
                isWLEDActive: true,
                hostOutputBufferFrameSize: 512
            ),
            1024
        )
        XCTAssertEqual(
            AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                sampleRate: 48_000,
                isDSPOrNetworkPipelineActive: false,
                isMutedTap: false,
                isWLEDActive: true,
                hostOutputBufferFrameSize: 4096
            ),
            4096,
            "Unmuted WLED tap must never configure BufferFrameSize smaller than host output device's 4096-frame quantum"
        )
        XCTAssertEqual(
            AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                sampleRate: 48_000,
                isDSPOrNetworkPipelineActive: true,
                isMutedTap: true,
                isWLEDActive: false,
                hostOutputBufferFrameSize: 4096,
                supportedRange: 128...2048
            ),
            2048,
            "Must clamp cleanly to device's reported kAudioDevicePropertyBufferFrameSizeRange"
        )
    }

    func testClockAnchoredTapAggregateDictionaryAndHostMatchedQuantum() {
        let anchored = AudioProcessTapService.buildTapAggregateDeviceDictionary(
            aggregateUID: "AMR-Tap-Aggregate-Test",
            tapUID: "Tap-UID-123",
            clockDeviceUID: "com.amraudio.hires-bridge"
        )
        XCTAssertEqual(anchored[kAudioAggregateDeviceNameKey] as? String, "AMR Tap Aggregate")
        XCTAssertEqual(anchored[kAudioAggregateDeviceUIDKey] as? String, "AMR-Tap-Aggregate-Test")
        XCTAssertEqual(anchored[kAudioAggregateDeviceIsPrivateKey] as? Bool, true)
        XCTAssertEqual(anchored[kAudioAggregateDeviceClockDeviceKey] as? String, "com.amraudio.hires-bridge")
        XCTAssertNil(
            anchored[kAudioAggregateDeviceSubDeviceListKey],
            "Clock-anchored tap aggregate must omit subdevices so zero extra output streams open on physical DACs"
        )
        let anchoredTaps = anchored[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        XCTAssertEqual(anchoredTaps?.count, 1)
        XCTAssertEqual(anchoredTaps?.first?[kAudioSubTapUIDKey] as? String, "Tap-UID-123")
        XCTAssertEqual(
            anchoredTaps?.first?[kAudioSubTapDriftCompensationKey] as? Bool,
            false,
            "Same-clock stream-scoped anchored tap must disable HALS_TapDriftCompensator ASRC for bit-exact 1:1 Float32 capture"
        )

        let crossClockAnchored = AudioProcessTapService.buildTapAggregateDeviceDictionary(
            aggregateUID: "AMR-Tap-Aggregate-CrossClock",
            tapUID: "Tap-UID-Cross",
            clockDeviceUID: "com.amraudio.hires-bridge",
            enableDriftCompensation: true
        )
        let crossClockTaps = crossClockAnchored[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        XCTAssertEqual(crossClockTaps?.first?[kAudioSubTapDriftCompensationKey] as? Bool, true)

        let unanchored = AudioProcessTapService.buildTapAggregateDeviceDictionary(
            aggregateUID: "AMR-Tap-Aggregate-Fallback",
            tapUID: "Tap-UID-456",
            clockDeviceUID: nil
        )
        XCTAssertNil(unanchored[kAudioAggregateDeviceClockDeviceKey])
        let unanchoredTaps = unanchored[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        XCTAssertNil(unanchoredTaps?.first?[kAudioSubTapDriftCompensationKey])

        // Clock-anchored mode enforces >= ~10.7..11.6 ms DSP-tile-aligned quantum (`512` @ 44.1/48k, `1024` @ 88.2/96k,
        // `2048` @ 176.4/192k — never squeezing 96/192 kHz down to 5.33 / 2.67 ms) and scales up to 4096 when host buffer is 4096.
        let expectedQuantumByRate: [(Int, UInt32)] = [
            (44_100, 512),
            (48_000, 512),
            (88_200, 1024),
            (96_000, 1024),
            (176_400, 2048),
            (192_000, 2048)
        ]
        for (rate, expectedFrames) in expectedQuantumByRate {
            XCTAssertEqual(
                AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                    sampleRate: rate,
                    isDSPOrNetworkPipelineActive: true,
                    isMutedTap: true,
                    isWLEDActive: false,
                    hostOutputBufferFrameSize: 512,
                    isClockAnchoredToHost: true
                ),
                expectedFrames,
                "Rate \(rate) Hz must maintain >= ~10.7 ms quantum (\(expectedFrames) frames)"
            )
            XCTAssertEqual(
                AudioProcessTapService.resolveOptimalTapBufferFrameSize(
                    sampleRate: rate,
                    isDSPOrNetworkPipelineActive: true,
                    isMutedTap: true,
                    isWLEDActive: false,
                    hostOutputBufferFrameSize: 4096,
                    isClockAnchoredToHost: true
                ),
                4096
            )
        }
    }

    func testClockAnchoredTapNeverFiresBlindZeroedDSPTapWatchdogDuringHLS96kBuffering() {
        let tap = AudioProcessTapService.shared
        let monitor = BitPerfectLogMonitor.shared
        let prevRate = tap.sampleRate
        let prevAnchored = tap.isClockAnchoredActiveTap
        defer {
            tap.isClockAnchoredActiveTap = prevAnchored
            tap.sampleRate = prevRate
            os_unfair_lock_lock(&tap.silenceSpinLock)
            tap.zeroedDSPTapRebindCountForCurrentCycle = 0
            tap.dspZeroSignalAccumulatedSec = 0.0
            tap.hasDeliveredNonZeroAudioForCurrentTapCycle = false
            os_unfair_lock_unlock(&tap.silenceSpinLock)
            monitor.resetTrackStateSyncForTesting(trackKey: nil)
        }

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.lastSkipTime = .distantPast
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.isActivelyStagingInBuffer = false
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = true
            PlaybackStateStore.shared.lastCloudPlayTime = .distantPast
        }

        // Exact `22:42:22 -> 22:42:26` `Judgement (44.1 kHz) -> LUCK LIFE — しるし (96.0 kHz)` timeline:
        // 1. Pre-bound stream-scoped, clock-anchored tap is active at 96,000 Hz on `com.amraudio.hires-bridge`.
        // 2. `ACCPEDecoderWrapper` logs `96000 Hz, qlac` at `t = +1.39s` while FairPlay HLS + intro silence lasts `1.89s`.
        // 3. Because the tap is clock-anchored 1:1 to `AMRHiResBridge` stream 0, blind 0.95s zero-signal watchdog MUST NOT fire!
        tap.sampleRate = 96_000
        tap.isClockAnchoredActiveTap = true
        monitor.resetTrackStateSyncForTesting(trackKey: "luck life:しるし")
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertFalse(monitor.isAwaitingLiveDecoderStartup)

        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        os_unfair_lock_lock(&tap.silenceSpinLock)
        tap.lastTapCaptureStartMono = nowMono - 2.4
        tap.zeroedDSPTapRebindCountForCurrentCycle = 0
        tap.hasDeliveredNonZeroAudioForCurrentTapCycle = false
        os_unfair_lock_unlock(&tap.silenceSpinLock)

        XCTAssertFalse(
            tap.canEvaluateZeroedDSPTapRebind(nowMono: nowMono),
            "Clock-anchored stream-scoped tap on AMRHiResBridge must never be ripped off mid-playback during HLS 96 kHz startup/intro silence"
        )

        // Fallback unanchored global mixdown tap retains dead-tap auto-heal eligibility:
        tap.isClockAnchoredActiveTap = false
        XCTAssertTrue(
            tap.canEvaluateZeroedDSPTapRebind(nowMono: nowMono),
            "Unanchored fallback mixdown tap must retain zeroed-tap auto-heal eligibility"
        )
    }
}
