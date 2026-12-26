//
//  CoverageGapClosureServerDSPAndSystemDeepTests.swift
//  AMRMacTests
//
//  Targeted deterministic unit tests covering SDM7DynamicEC512 (C & portable Swift fallback),
//  HALDeviceManager+FormatNegotiation, CoreAudioDeviceManager capabilities, ExternalAmpProfile
//  (all 10 TCP/eISCP amplifier protocols), MasteringRestorationProcessor, LateNightDRCProcessor,
//  SpectralIntegrityAnalyzer, AppleSoundCheckService, DSPPresetManager LWW/tombstones,
//  WLEDDDPController, and @MainActor SettingsWindow tabs.
//

import AppKit
import CoreAudio
import Foundation
import simd
import XCTest
@testable import AMRMac

final class CoverageGapClosureServerDSPAndSystemDeepTests: XCTestCase {

    // MARK: - 1. SDM7DynamicEC512, HALFormatNegotiation, CoreAudio Capabilities & DSP Processors

    func testSDM7DynamicEC512AndCoreAudioFormatNegotiationDeepPaths() {
        // 1. SDM7DynamicECTrajectory across all 6 (profile, grid) combinations & interpolation ranges
        for profile in SDM7Profile.allCases {
            for grid in BaseClockGrid.allCases {
                let baseCoeffs = SDM7CoefficientBank.lookup(profile: profile, rate: .dsd512, grid: grid)
                let traj = SDM7DynamicECTrajectory.lookup(profile: profile, grid: grid)
                let cKnot = traj.k0.makeCKnot()
                XCTAssertEqual(cKnot.sigma, traj.k0.sigma, accuracy: 1e-12)
                let cTraj = traj.makeCTrajectory(base: baseCoeffs)
                XCTAssertEqual(Int(cTraj.sampleRateHz), baseCoeffs.sampleRateHz)

                for pos in [-0.5, 0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5] {
                    let interp = traj.coefficients(base: baseCoeffs, position: pos, entropyChatterMultiplier: 1.15)
                    XCTAssertEqual(interp.sampleRateHz, baseCoeffs.sampleRateHz)
                    XCTAssertGreaterThan(interp.outOfBandGain, 1.0)
                    XCTAssertGreaterThan(interp.cNorm, 0.0)
                }

                let midInterp = baseCoeffs.interpolated(to: traj.coefficients(base: baseCoeffs, position: 1.0), t: 0.5)
                XCTAssertEqual(midInterp.sampleRateHz, baseCoeffs.sampleRateHz)
            }
        }

        // SDM7DynamicEC512State entropy & reset
        var ecState = SDM7DynamicEC512State(nominalOBG: 1.50)
        XCTAssertGreaterThan(ecState.shannonEntropyBitsPerClock, 0.8)
        ecState.minObservedOBG = 1.14
        ecState.maxObservedOBG = 1.62
        ecState.currentOBG = 1.48
        ecState.resetObservationRange()
        XCTAssertEqual(ecState.minObservedOBG, 1.48, accuracy: 1e-9)
        XCTAssertEqual(ecState.maxObservedOBG, 1.48, accuracy: 1e-9)

        let fullState = SDM7DynamicEC512State(
            polePosition: 1.75,
            currentSigma: 0.88,
            slowEnvelope: 0.42,
            transitionDensityEMA: 0.50,
            prevInputSample: 0.1,
            stressHoldSamples: 12,
            prevOutputLSB: 1,
            needsInitialEnvelopeSeed: false,
            currentOBG: 1.42,
            minObservedOBG: 1.20,
            maxObservedOBG: 1.55
        )
        XCTAssertEqual(fullState.shannonEntropyBitsPerClock, 1.0, accuracy: 1e-6)

        // Execute both C dispatch (L = 16 across M = 1, 4, 8, 16) and portable Swift fallback (L = 0 across M = 1 and M = 4 with/without scratch)
        let sampleCount = 64 // 8 bytes of DSD output
        let byteCount = sampleCount / 8
        let inputSamples = (0..<sampleCount).map { i in
            0.25 * sin(2.0 * Double.pi * Double(i) / Double(sampleCount))
        }
        var dsdOut = [UInt8](repeating: 0, count: byteCount)
        let base512 = SDM7CoefficientBank.lookup(profile: .balanced, rate: .dsd512, grid: .grid44k1)

        for maxSurv in [1, 4, 8, 16] {
            var modC = TrellisViterbiModulator(profile: .balanced, rate: .dsd512, grid: .grid44k1, trellisOrder: .trellis8)
            inputSamples.withUnsafeBufferPointer { inPtr in
                dsdOut.withUnsafeMutableBufferPointer { outPtr in
                    modC.processSteadyBlockDynamicEC512(
                        inputSamples: inPtr.baseAddress!,
                        sampleCount: sampleCount,
                        byteCount: byteCount,
                        tailNextSample: 0.0,
                        dsdOutputBytes: outPtr.baseAddress!,
                        maxSurvivors: maxSurv,
                        L: 16,
                        isiOn: true,
                        ditherAmp: 1.0e-7,
                        baseCoeffs: base512,
                        scratchRaw: nil
                    )
                }
            }
            XCTAssertGreaterThanOrEqual(modC.consumePeakIntegratorAmplitude(), 0.0)
        }

        // Portable Swift fallback (L = 0 bypasses C kernel condition L >= 1 && L <= 32)
        var modFallbackM1 = TrellisViterbiModulator(profile: .transient, rate: .dsd512, grid: .grid48k, trellisOrder: .trellis4)
        let base48 = SDM7CoefficientBank.lookup(profile: .transient, rate: .dsd512, grid: .grid48k)
        inputSamples.withUnsafeBufferPointer { inPtr in
            dsdOut.withUnsafeMutableBufferPointer { outPtr in
                modFallbackM1.processSteadyBlockDynamicEC512(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: sampleCount,
                    byteCount: byteCount,
                    tailNextSample: 0.0,
                    dsdOutputBytes: outPtr.baseAddress!,
                    maxSurvivors: 1,
                    L: 0,
                    isiOn: true,
                    ditherAmp: 1.0e-7,
                    baseCoeffs: base48,
                    scratchRaw: nil
                )
            }
        }

        var modFallbackM4NoScratch = TrellisViterbiModulator(profile: .superWide, rate: .dsd512, grid: .grid44k1, trellisOrder: .trellis8)
        inputSamples.withUnsafeBufferPointer { inPtr in
            dsdOut.withUnsafeMutableBufferPointer { outPtr in
                modFallbackM4NoScratch.processSteadyBlockDynamicEC512(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: sampleCount,
                    byteCount: byteCount,
                    tailNextSample: 0.0,
                    dsdOutputBytes: outPtr.baseAddress!,
                    maxSurvivors: 8,
                    L: 36,
                    isiOn: false,
                    ditherAmp: 0.0,
                    baseCoeffs: base512,
                    scratchRaw: nil
                )
            }
        }

        let rawScratch = UnsafeMutableRawPointer.allocate(byteCount: TrellisViterbiModulator.steadyScratchByteCount, alignment: 64)
        defer { rawScratch.deallocate() }
        var modFallbackM4WithScratch = TrellisViterbiModulator(profile: .balanced, rate: .dsd512, grid: .grid44k1, trellisOrder: .trellis4)
        inputSamples.withUnsafeBufferPointer { inPtr in
            dsdOut.withUnsafeMutableBufferPointer { outPtr in
                modFallbackM4WithScratch.processSteadyBlockDynamicEC512(
                    inputSamples: inPtr.baseAddress!,
                    sampleCount: sampleCount,
                    byteCount: byteCount,
                    tailNextSample: 0.0,
                    dsdOutputBytes: outPtr.baseAddress!,
                    maxSurvivors: 4,
                    L: 36,
                    isiOn: true,
                    ditherAmp: 1.0e-7,
                    baseCoeffs: base512,
                    scratchRaw: rawScratch
                )
            }
        }

        // 2. HALDeviceManager+FormatNegotiation pure mapping & safe restore rates
        let floatASBD = AudioStreamBasicDescription(
            mSampleRate: 96_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(floatASBD).format, .float32LE)
        XCTAssertFalse(HALDeviceManager.mapASBDToHALStreamFormat(floatASBD).isInteger)

        let int32ASBD = AudioStreamBasicDescription(
            mSampleRate: 352_800, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(int32ASBD).format, .signedInt32LE)
        XCTAssertTrue(HALDeviceManager.mapASBDToHALStreamFormat(int32ASBD).isInteger)

        let int24PackedASBD = AudioStreamBasicDescription(
            mSampleRate: 176_400, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 6, mFramesPerPacket: 1, mBytesPerFrame: 6, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(int24PackedASBD).format, .signedInt24PackedLE)

        let int24HighASBD = AudioStreamBasicDescription(
            mSampleRate: 176_400, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(int24HighASBD).format, .signedInt32LE)

        let int24LowASBD = AudioStreamBasicDescription(
            mSampleRate: 176_400, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(int24LowASBD).format, .signedInt24LowAligned32LE)

        let int16ASBD = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        XCTAssertEqual(HALDeviceManager.mapASBDToHALStreamFormat(int16ASBD).bitDepth, 16)

        let unknownASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: 0,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        XCTAssertFalse(HALDeviceManager.mapASBDToHALStreamFormat(unknownASBD).isInteger)

        // resolveSafeMixableRestoreRateHz branches with deviceID = 0 (read-only)
        XCTAssertEqual(
            HALDeviceManager.resolveSafeMixableRestoreRateHz(
                deviceID: 0, currentNominalRateHz: 705_600, savedOriginalRateHz: 48_000,
                restoreOriginalSampleRate: false, preferredRestoreSampleRateHz: 96_000
            ),
            96_000, accuracy: 0.5
        )
        XCTAssertEqual(
            HALDeviceManager.resolveSafeMixableRestoreRateHz(
                deviceID: 0, currentNominalRateHz: 88_200, savedOriginalRateHz: 44_100,
                restoreOriginalSampleRate: true, preferredRestoreSampleRateHz: nil
            ),
            44_100, accuracy: 0.5
        )
        XCTAssertEqual(
            HALDeviceManager.resolveSafeMixableRestoreRateHz(
                deviceID: 0, currentNominalRateHz: 705_600, savedOriginalRateHz: 96_000,
                restoreOriginalSampleRate: false, preferredRestoreSampleRateHz: nil
            ),
            96_000, accuracy: 0.5
        )
        XCTAssertEqual(
            HALDeviceManager.resolveSafeMixableRestoreRateHz(
                deviceID: 0, currentNominalRateHz: 48_000, savedOriginalRateHz: nil,
                restoreOriginalSampleRate: false, preferredRestoreSampleRateHz: nil
            ),
            48_000, accuracy: 0.5
        )
        XCTAssertEqual(
            HALDeviceManager.resolveSafeMixableRestoreRateHz(
                deviceID: 0, currentNominalRateHz: 768_000, savedOriginalRateHz: nil,
                restoreOriginalSampleRate: false, preferredRestoreSampleRateHz: nil
            ),
            48_000, accuracy: 0.5
        )
        XCTAssertEqual(
            HALDeviceManager.resolveSafeMixableRestoreRateHz(
                deviceID: 0, currentNominalRateHz: 705_600, savedOriginalRateHz: nil,
                restoreOriginalSampleRate: false, preferredRestoreSampleRateHz: nil
            ),
            44_100, accuracy: 0.5
        )

        // Read-only HALDeviceManager queries on deviceID 0 & current default output
        let hal = HALDeviceManager()
        XCTAssertEqual(HALDeviceManager.deviceName(deviceID: 0), "")
        XCTAssertGreaterThanOrEqual(HALDeviceManager.nominalSampleRate(deviceID: 0), 0.0)
        XCTAssertFalse(HALDeviceManager.isBuiltInDevice(0))
        XCTAssertFalse(HALDeviceManager.isUSBDevice(0))
        XCTAssertFalse(HALDeviceManager.isThunderboltDevice(0))
        XCTAssertFalse(HALDeviceManager.isEligibleExternalDACDevice(0))
        XCTAssertTrue(hal.getOutputStreams(for: 0).isEmpty)
        XCTAssertTrue(hal.getAvailablePhysicalFormats(for: 0).isEmpty)
        XCTAssertTrue(hal.getAvailableVirtualFormats(for: 0).isEmpty)
        XCTAssertNil(hal.currentStreamFormat(for: 0, selector: kAudioStreamPropertyPhysicalFormat))
        _ = hal.resolveOutputDevice(uid: "nonexistent-dac-uid")
        _ = HALDeviceManager.findDeviceID(byUID: "nonexistent-dac-uid")
        if let dop48 = hal.negotiateBestDoPRate(deviceID: 0, grid: .grid48k, preferredMax: .dsd128) {
            XCTAssertEqual(dop48.dsdRate, .dsd128)
            XCTAssertEqual(dop48.containerRateHz, 384_000)
        }
        if let defID = HALDeviceManager.defaultOutputDeviceID() {
            _ = HALDeviceManager.deviceName(deviceID: defID)
            _ = HALDeviceManager.isBuiltInDevice(defID)
            _ = HALDeviceManager.isUSBDevice(defID)
            _ = HALDeviceManager.isThunderboltDevice(defID)
            _ = HALDeviceManager.isEligibleExternalDACDevice(defID)
            _ = CoreAudioDeviceManager.shared.transportIconName(deviceID: defID)
        }
        XCTAssertEqual(CoreAudioDeviceManager.shared.transportIconName(deviceID: 0), "speaker.wave.2.fill")
        XCTAssertEqual(CoreAudioDeviceManager.shared.nearestSupportedSampleRate(96_000, deviceID: 0), 96_000)

        // 3. CoreAudioDeviceManager.evaluateDSPCapabilities across all transports & rates
        let transportCases: [(UInt32?, String)] = [
            (kAudioDeviceTransportTypeUSB, "usb"),
            (kAudioDeviceTransportTypeThunderbolt, "thunderbolt"),
            (kAudioDeviceTransportTypeBuiltIn, "builtin"),
            (kAudioDeviceTransportTypeBluetooth, "bluetooth"),
            (kAudioDeviceTransportTypeAirPlay, "airplay"),
            (kAudioDeviceTransportTypeHDMI, "hdmi"),
            (kAudioDeviceTransportTypeFireWire, "firewire"),
            (kAudioDeviceTransportTypePCI, "pci"),
            (kAudioDeviceTransportTypeVirtual, "virtual"),
            (0x7A7A_7A7A, "unknown"),
            (nil, "unknown")
        ]
        for (rawT, expectedKey) in transportCases {
            let cap = CoreAudioDeviceManager.evaluateDSPCapabilities(
                rawTransport: rawT,
                name: "Test DAC",
                uid: "test-dac-uid",
                availableRates: [44_100, 48_000, 176_400, 352_800, 705_600],
                maxBitDepth: 32,
                hasStereoOutput: true,
                hasBitTransparentInteger: true
            )
            XCTAssertEqual(cap.transportType, expectedKey)
        }

        let dsd128Cap = CoreAudioDeviceManager.evaluateDSPCapabilities(
            rawTransport: kAudioDeviceTransportTypeUSB, name: "USB 128", uid: "usb-128",
            availableRates: [44_100, 176_400, 352_800], maxBitDepth: 24, hasStereoOutput: true
        )
        XCTAssertEqual(dsd128Cap.maxDSDRate, 128)
        XCTAssertTrue(dsd128Cap.supportsDSDDoP)

        let dsd64Cap = CoreAudioDeviceManager.evaluateDSPCapabilities(
            rawTransport: kAudioDeviceTransportTypeThunderbolt, name: "TB 64", uid: "tb-64",
            availableRates: [44_100, 176_400], maxBitDepth: 24, hasStereoOutput: true
        )
        XCTAssertEqual(dsd64Cap.maxDSDRate, 64)
        XCTAssertTrue(dsd64Cap.supportsNOS)

        let floatOnlyCap = CoreAudioDeviceManager.evaluateDSPCapabilities(
            rawTransport: kAudioDeviceTransportTypeUSB, name: "Float USB", uid: "usb-float",
            availableRates: [44_100, 352_800, 705_600], maxBitDepth: 32, hasStereoOutput: true,
            hasBitTransparentInteger: false
        )
        XCTAssertEqual(floatOnlyCap.maxDSDRate, 0)
        XCTAssertFalse(floatOnlyCap.supportsDSDDoP)
        XCTAssertTrue(floatOnlyCap.supportsNOS)
    }

    // MARK: - 2. All 10 ExternalAmpProfile Protocols, DSP Processors, Spectral & SoundCheck

    func testExternalAmpProfilesMasteringDRCSpectralAndSoundCheck() {
        // 1. All 10 ExternalAmpProfile command builders, wire encoders/decoders, and token parsers
        for profile in ExternalAmpProfile.allCases {
            XCTAssertFalse(profile.displayName.isEmpty)
            XCTAssertFalse(profile.menuTitle.isEmpty)
            XCTAssertGreaterThan(profile.defaultPort, 0)
            XCTAssertGreaterThan(profile.nativeMaxVolume, 0)

            let pOn = profile.buildPowerCommand(on: true)
            let pOff = profile.buildPowerCommand(on: false)
            XCTAssertNotEqual(pOn, pOff)

            let vSet = profile.buildSetVolumeCommand(45)
            XCTAssertFalse(vSet.isEmpty)
            XCTAssertNotEqual(profile.buildStepVolumeCommand(up: true), profile.buildStepVolumeCommand(up: false))

            _ = profile.buildMuteCommand(muted: nil)
            XCTAssertNotEqual(profile.buildMuteCommand(muted: true), profile.buildMuteCommand(muted: false))
            XCTAssertNotEqual(profile.buildQueryStatusCommand(includePower: true), profile.buildQueryStatusCommand(includePower: false))

            if let wire = profile.encodeWireData(pOn) {
                let decoded = profile.decodeWireChunk(wire)
                XCTAssertNotNil(decoded)
            }
            XCTAssertNil(profile.decodeWireChunk(Data()))
        }

        // Binary eISCP multi-command framing round-trip for Onkyo/Pioneer
        let onkyoMulti = ExternalAmpProfile.onkyoPioneer.buildQueryStatusCommand(includePower: true)
        if let onkyoWire = ExternalAmpProfile.onkyoPioneer.encodeWireData(onkyoMulti),
           let onkyoDecoded = ExternalAmpProfile.onkyoPioneer.decodeWireChunk(onkyoWire) {
            XCTAssertTrue(onkyoDecoded.contains("!1PWRQSTN"))
            XCTAssertTrue(onkyoDecoded.contains("!1MVLQSTN"))
            XCTAssertTrue(onkyoDecoded.contains("!1AMTQSTN"))
        }
        XCTAssertNil(ExternalAmpProfile.onkyoPioneer.encodeWireData("  \r\n "))

        // Token parsing matrix across all 10 brands + corrupted frame rejection
        let tokenMatrix: [(ExternalAmpProfile, String, Int?, Bool?, Bool?)] = [
            (.rotel, "power=on", nil, nil, true),
            (.rotel, "power=standby", nil, nil, false),
            (.rotel, "volume=45", 45, nil, nil),
            (.rotel, "vol=min", 0, nil, nil),
            (.rotel, "vol=max", ExternalAmpProfile.rotel.nativeMaxVolume, nil, nil),
            (.rotel, "mute=on", nil, true, nil),
            (.rotel, "mute=off", nil, false, nil),
            (.rotel, "volume=08freq=48k", nil, nil, nil), // anti-spike regression guard!
            (.rotel, "volume=-65.5dB", nil, nil, nil),
            (.denonMarantz, "PWON", nil, nil, true),
            (.denonMarantz, "PWSTANDBY", nil, nil, false),
            (.denonMarantz, "MV455", 45, nil, nil),
            (.denonMarantz, "MUON", nil, true, nil),
            (.denonMarantz, "MUOFF", nil, false, nil),
            (.hegel, "-p.1", nil, nil, true),
            (.hegel, "-p.0", nil, nil, false),
            (.hegel, "-v.42", 42, nil, nil),
            (.hegel, "-m.1", nil, true, nil),
            (.hegel, "-m.0", nil, false, nil),
            (.nad, "Main.Power=On", nil, nil, true),
            (.nad, "Main.Power=Off", nil, nil, false),
            (.nad, "Main.Volume=55", 55, nil, nil),
            (.nad, "Main.Mute=On", nil, true, nil),
            (.nad, "Main.Mute=Off", nil, false, nil),
            (.lyngdorf, "!PWR(ON)", nil, nil, true),
            (.lyngdorf, "!PWR(OFF)", nil, nil, false),
            (.lyngdorf, "!VOL(-320)", 60, nil, nil),
            (.lyngdorf, "!MUTEON", nil, true, nil),
            (.lyngdorf, "!MUTEOFF", nil, false, nil),
            (.yamaha, "@MAIN:PWR=On", nil, nil, true),
            (.yamaha, "@MAIN:PWR=Standby", nil, nil, false),
            (.yamaha, "@MAIN:VOL=-32.0", 60, nil, nil),
            (.yamaha, "@MAIN:MUTE=On", nil, true, nil),
            (.yamaha, "@MAIN:MUTE=Off", nil, false, nil),
            (.onkyoPioneer, "!1PWR01", nil, nil, true),
            (.onkyoPioneer, "!1PWR00", nil, nil, false),
            (.onkyoPioneer, "!1MVL2D", 45, nil, nil),
            (.onkyoPioneer, "!1AMT01", nil, true, nil),
            (.onkyoPioneer, "!1AMT00", nil, false, nil),
            (.anthem, "Z1POW1", nil, nil, true),
            (.anthem, "Z1POW0", nil, nil, false),
            (.anthem, "Z1VOL-36.0", 60, nil, nil),
            (.anthem, "Z1MUT1", nil, true, nil),
            (.anthem, "Z1MUT0", nil, false, nil),
            (.mcintosh, "(PWR 1)", nil, nil, true),
            (.mcintosh, "(PWR 0)", nil, nil, false),
            (.mcintosh, "(VOL 38)", 38, nil, nil),
            (.mcintosh, "(MUT 1)", nil, true, nil),
            (.mcintosh, "(MUT 0)", nil, false, nil),
            (.cambridge, "#02,01,1", nil, nil, true),
            (.cambridge, "#02,01,0", nil, nil, false),
            (.cambridge, "#02,04,44", 44, nil, nil),
            (.cambridge, "#02,03,1", nil, true, nil),
            (.cambridge, "#02,03,0", nil, false, nil)
        ]

        for (prof, raw, expVol, expMute, expPwr) in tokenMatrix {
            let parsed = prof.parseStatusToken(raw)
            XCTAssertEqual(parsed.volume, expVol, "Failed volume for \(prof) token \(raw)")
            XCTAssertEqual(parsed.muted, expMute, "Failed mute for \(prof) token \(raw)")
            XCTAssertEqual(parsed.poweredOn, expPwr, "Failed power for \(prof) token \(raw)")
            let legacy = prof.parseToken(raw)
            XCTAssertEqual(legacy.volume, expVol)
            XCTAssertEqual(legacy.muted, expMute)
        }

        // 2. MasteringRestorationProcessor (De-Clipper + Weiss-style De-Esser across Planar Double & Float32)
        let restoration = MasteringRestorationProcessor()
        restoration.configure(deClipMode: .auto, deEsserMode: .vocal, cleanMasterAutoBypass: false)
        XCTAssertEqual(restoration.deClipMode, .auto)
        XCTAssertEqual(restoration.deEsserMode, .vocal)

        let frames = 1024
        var leftD = [Double](repeating: 0.0, count: frames)
        var rightD = [Double](repeating: 0.0, count: frames)
        for i in 0..<frames {
            // Clipped low-frequency wave + strong 6.5 kHz sibilant burst
            let raw = 1.25 * sin(2.0 * Double.pi * 400.0 * Double(i) / 48_000.0)
                + 0.45 * sin(2.0 * Double.pi * 6_500.0 * Double(i) / 48_000.0)
            let clipped = min(0.995, max(-0.995, raw))
            leftD[i] = clipped
            rightD[i] = -clipped
        }
        let appliedMode = leftD.withUnsafeMutableBufferPointer { lPtr in
            rightD.withUnsafeMutableBufferPointer { rPtr in
                restoration.processPlanarDouble(
                    left: lPtr.baseAddress!, right: rPtr.baseAddress!,
                    frameCount: frames, sampleRate: 48_000.0, applyOutputHeadroom: true
                )
            }
        }
        XCTAssertEqual(appliedMode, .auto)
        XCTAssertLessThanOrEqual(restoration.telemetrySnapshot().deEsserGainReductionDB, 0.0)

        restoration.setCleanMasterAutoBypass(true)
        XCTAssertTrue(restoration.telemetrySnapshot().autoBypassedCleanMaster)

        restoration.configure(deClipMode: .gentle, deEsserMode: .gentle, cleanMasterAutoBypass: false)
        var leftF = leftD.map(Float.init)
        var rightF = rightD.map(Float.init)
        leftF.withUnsafeMutableBufferPointer { lPtr in
            rightF.withUnsafeMutableBufferPointer { rPtr in
                restoration.processPlanarFloat32(
                    left: lPtr.baseAddress!, right: rPtr.baseAddress!,
                    frameCount: frames, sampleRate: 48_000.0, applyOutputHeadroom: true
                )
            }
        }
        restoration.resetState(resetClipCounters: true)
        XCTAssertEqual(restoration.telemetrySnapshot().reconstructedClipsCount, 0)
        restoration.configure(deClipMode: .off, deEsserMode: .off)

        // 3. LateNightDRCProcessor (gentle & concert across Double, Float32, and StereoFloatPair)
        let drc = LateNightDRCProcessor()
        for mode in [LateNightDRCMode.gentle, .concert] {
            drc.setMode(mode)
            XCTAssertEqual(drc.mode, mode)
            var dL = (0..<512).map { i in 0.03 * sin(2.0 * Double.pi * 1000.0 * Double(i) / 48_000.0) }
            var dR = dL
            dL.withUnsafeMutableBufferPointer { lPtr in
                dR.withUnsafeMutableBufferPointer { rPtr in
                    drc.processPlanarDouble(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 512, sampleRate: 48_000.0)
                }
            }
            var fL = (0..<512).map { i in Float(0.95 * sin(2.0 * Double.pi * 1000.0 * Double(i) / 48_000.0)) }
            var fR = fL
            fL.withUnsafeMutableBufferPointer { lPtr in
                fR.withUnsafeMutableBufferPointer { rPtr in
                    drc.processPlanarFloat32(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 512, sampleRate: 48_000.0)
                }
            }
            var sL: Float = 0.5
            var sR: Float = -0.5
            drc.processStereoFloatPair(left: &sL, right: &sR, sampleRate: 48_000.0)
            XCTAssertEqual(drc.activeSampleRateHz, 48_000.0, accuracy: 0.5)
            _ = drc.telemetrySnapshot()
        }
        drc.resetState()
        drc.setMode(.off)

        // 4. SpectralIntegrityAnalyzer (ISP clipping, anti-phase correlation, cached track validation)
        let savedSpectralEnabled = SpectralIntegrityAnalyzer.shared.isEnabled
        defer { SpectralIntegrityAnalyzer.shared.isEnabled = savedSpectralEnabled }

        let specCount = 16_384
        var ispLeft = [Float](repeating: 0, count: specCount)
        var ispRight = [Float](repeating: 0, count: specCount)
        for i in 0..<specCount {
            let v = Float(1.06 * sin(2.0 * Double.pi * 3_000.0 * Double(i) / 48_000.0))
            ispLeft[i] = v
            ispRight[i] = -v
        }
        let specRes1 = SpectralIntegrityAnalyzer.shared.processStereoSamplesForTesting(
            left: ispLeft, right: ispRight, sampleRate: 48_000, claimedBitDepth: 24,
            isLossless: true, trackKey: "cov-artist:cov-isp-track", trackId: "99887766", isLocal: false
        )
        XCTAssertGreaterThan(specRes1.sampleRate, 0)
        _ = SpectralIntegrityAnalyzer.shared.processFloatSamplesForTesting(
            samples: ispLeft, sampleRate: 96_000, claimedBitDepth: 24,
            isLossless: true, trackKey: "cov-artist:cov-isp-track", trackId: "99887766", isLocal: false
        )

        // 5. AppleSoundCheckService (UTF-8 & UTF-16LE iTunNORM extraction, perceptual RMS loudness, provisional -> refined DSP cache)
        XCTAssertEqual(AppleSoundCheckService.parseITunNormHex(" 000003E8 000003E8 00000000 "), 0.0)
        XCTAssertNil(AppleSoundCheckService.parseITunNormHex("invalid"))
        XCTAssertTrue(AppleSoundCheckService.isValidCatalogId("1440857781"))
        XCTAssertFalse(AppleSoundCheckService.isValidCatalogId("4500"))

        let utf8Tag = Data("moovudtametailstiTunNORM\0\0\0\0 000007D0 000003E8 00000000".utf8)
        if let g8 = AppleSoundCheckService.extractITunNormGainDb(from: utf8Tag) {
            XCTAssertLessThan(g8, -2.5)
        }
        var utf16Tag = Data([0x69, 0x00, 0x54, 0x00, 0x75, 0x00, 0x6E, 0x00, 0x4E, 0x00, 0x4F, 0x00, 0x52, 0x00, 0x4D, 0x00, 0x20, 0x00])
        for ch in "000003E8 000003E8".utf8 {
            utf16Tag.append(ch)
            utf16Tag.append(0x00)
        }
        XCTAssertEqual(AppleSoundCheckService.extractITunNormGainDb(from: utf16Tag), 0.0)

        let loudSine = (0..<4096).map { i in Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(i) / 44_100.0)) }
        XCTAssertNotNil(AppleSoundCheckService.computePerceptualLoudnessGainDb(fromSamples: loudSine))
        XCTAssertNil(AppleSoundCheckService.computePerceptualLoudnessGainDb(fromSamples: [Float](repeating: 0, count: 1024)))

        let sc = AppleSoundCheckService.shared
        let testArtist = "CovSCArtist"
        let testTrack = "CovSCTrack"
        let testKey = AppleSoundCheckService.makeCanonicalKey(artist: testArtist, name: testTrack)
        defer { sc.clearCacheEntryForTesting(artist: testArtist, name: testTrack, trackId: "1777888999") }

        sc.clearCacheEntryForTesting(artist: testArtist, name: testTrack, trackId: "1777888999")
        sc.recordLiveDSPLoudness(trackId: "1777888999", trackKey: testKey, gainDb: -3.45, isRefined: false)
        XCTAssertFalse(sc.hasFinalizedCachedGain(trackId: "1777888999", trackKey: testKey))
        sc.recordLiveDSPLoudness(trackId: "1777888999", trackKey: testKey, gainDb: -4.10, isRefined: true)
        XCTAssertTrue(sc.hasFinalizedCachedGain(trackId: "1777888999", trackKey: testKey))
        XCTAssertEqual(sc.getCachedGainDb(artist: testArtist, name: testTrack, trackId: "1777888999"), -4.10)
        sc.syncCurrentTrack(
            trackKey: testKey, trackId: "1777888999", catalogId: "1777888999",
            name: testTrack, artist: testArtist, album: "CovAlbum", isLocal: false, isExplicitTransition: true
        )
        sc.reapplyCurrentTrack()
    }

    // MARK: - 3. DSPPresetManager LWW/Tombstones, WLEDDDPController & @MainActor SettingsWindow

    @MainActor
    func testDSPPresetManagerWLEDAndSettingsWindowActions() {
        // 1. DSPPresetManager configurationsMatch, summarizeConfiguration, CRUD & Cloud LWW merge
        let cfgBP1 = EngineConfiguration(mode: .bitPerfectPassthrough)
        var cfgBP2 = EngineConfiguration(mode: .bitPerfectPassthrough)
        cfgBP2.headroomDB = -6.0
        XCTAssertTrue(DSPPresetManager.configurationsMatch(cfgBP1, cfgBP2))

        var cfgDSD = EngineConfiguration(mode: .sdmDoP)
        cfgDSD.clockPolicy = .forceDualGridDoP
        cfgDSD.dsdRate = .dsd256
        cfgDSD.oversamplerBackend = .metalOverlapSave
        XCTAssertFalse(DSPPresetManager.configurationsMatch(cfgBP1, cfgDSD))
        XCTAssertTrue(DSPPresetManager.configurationsMatch(cfgDSD, cfgDSD))
        XCTAssertTrue(DSPPresetManager.summarizeConfiguration(cfgDSD).contains("DSD256"))

        var cfgNOS = EngineConfiguration(mode: .hqNOSPCM)
        cfgNOS.maxNOSPCMRateHz = 705_600
        cfgNOS.zohCompensationEnabled = true
        XCTAssertTrue(DSPPresetManager.configurationsMatch(cfgNOS, cfgNOS))
        XCTAssertTrue(DSPPresetManager.summarizeConfiguration(cfgNOS).contains("ZOH"))
        XCTAssertEqual(DSPPresetManager.summarizeConfiguration(cfgBP1), "Bit-Perfect PCM Passthrough")

        let pm = DSPPresetManager.shared
        let created = pm.saveCustomPreset(name: "Cov Custom NOS", subtitle: nil, configuration: cfgNOS)
        defer { _ = pm.deleteCustomPreset(id: created.id) }

        XCTAssertNotNil(pm.preset(withID: created.id))
        XCTAssertEqual(pm.preferredCustomPresetID(), created.id)
        let updated = pm.saveCustomPreset(name: "Cov Custom DSD", subtitle: "Custom Sub", configuration: cfgDSD, updatingPresetID: created.id)
        XCTAssertEqual(updated.id, created.id)
        XCTAssertEqual(updated.subtitle, "Custom Sub")

        let renamed = pm.renameCustomPreset(id: created.id, newName: "Cov Renamed DSD")
        XCTAssertEqual(renamed?.name, "Cov Renamed DSD")
        XCTAssertNil(pm.renameCustomPreset(id: created.id, newName: "   "))

        let infoMatched = pm.buildTelemetryPresetInfo(for: cfgDSD)
        XCTAssertEqual(infoMatched.activeID, created.id)

        var unmatchingNOS = cfgNOS
        unmatchingNOS.headroomDB = -5.7
        let infoUnsaved = pm.buildTelemetryPresetInfo(for: unmatchingNOS)
        XCTAssertEqual(infoUnsaved.activeID, DSPPresetManager.unsavedCustomPresetID)

        // Cloud LWW merge: remote newer preset + tombstone killing older preset
        let remoteID = "custom_covrem01"
        let tombstoneKilledID = "custom_covkill1"
        defer {
            _ = pm.deleteCustomPreset(id: remoteID)
            _ = pm.deleteCustomPreset(id: tombstoneKilledID)
        }
        let remotePreset = DSPPreset(
            id: remoteID, name: "Remote Synced Preset", subtitle: "Synced",
            isBuiltIn: false, configuration: cfgNOS, updatedAt: Date().timeIntervalSince1970 + 30
        )
        let killedPreset = DSPPreset(
            id: tombstoneKilledID, name: "Killed Preset", subtitle: "Old",
            isBuiltIn: false, configuration: cfgNOS, updatedAt: 1_000.0
        )
        let didMerge = pm.mergeCloudSyncState(
            remotePresets: [remotePreset, killedPreset],
            remoteDeletedTimestamps: [tombstoneKilledID: 2_000.0]
        )
        XCTAssertTrue(didMerge)
        XCTAssertNotNil(pm.preset(withID: remoteID))
        XCTAssertNil(pm.preset(withID: tombstoneKilledID))
        let exportedState = pm.exportCloudSyncState()
        XCTAssertTrue(exportedState.customPresets.contains(where: { $0.id == remoteID }))

        // 2. WLEDDDPController packet framing, IP sanitization & idle state evaluation
        let wled = WLEDDDPController.shared
        let savedWledDict = wled.getSettingsDictionary()
        defer {
            _ = wled.updateSettings(
                enabled: savedWledDict["enabled"] as? Bool ?? false,
                ip: savedWledDict["ip"] as? String ?? "",
                mode: savedWledDict["mode"] as? String ?? "vu_center",
                ledCount: savedWledDict["led_count"] as? Int ?? 120,
                brightness: savedWledDict["brightness"] as? Double ?? 0.85,
                defaultTVMode: savedWledDict["default_tv_mode"] as? Bool ?? false,
                idleAutoOffSeconds: savedWledDict["idle_auto_off_seconds"] as? Int ?? 300
            )
        }

        let drgb = WLEDDDPController.buildDRGBPacket(rgbPayload: [255, 128, 64], timeoutSeconds: 3)
        XCTAssertEqual(drgb, [0x02, 3, 255, 128, 64])

        // Reject public non-LAN IP, accept private/loopback IP
        let rejected = wled.updateSettings(enabled: false, ip: "8.8.8.8", mode: "shockwave", ledCount: 60, brightness: 0.7)
        XCTAssertEqual(rejected["ip"] as? String, "")
        let accepted = wled.updateSettings(enabled: false, ip: "127.0.0.1", mode: "harmonic", ledCount: 64, brightness: 0.8, idleAutoOffSeconds: 30)
        XCTAssertEqual(accepted["ip"] as? String, "127.0.0.1")
        wled.updateCoverPalette(ambientRGB: [[240, 80, 40], [30, 120, 250]], spatialZones: [[255, 100, 50], [20, 180, 220]])
        wled.updatePalette([[120, 200, 90], [220, 60, 140]])

        // 3. @MainActor SettingsWindow views & safe non-modal actions
        let sw = SettingsWindow.shared
        _ = sw.buildPlaybackTabView()
        _ = sw.buildAmplifierTabView()
        _ = sw.buildWLEDTabView()
        _ = sw.buildAdvancedTabView()

        let savedBP = BitPerfectLogMonitor.shared.isEnabled
        let savedStereo = BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled
        let savedGuard = CoreAudioDeviceManager.shared.isMutingGuardEnabled
        let savedGuardMs = CoreAudioDeviceManager.shared.mutingGuardDurationMs
        let savedSpec = SpectralIntegrityAnalyzer.shared.isEnabled
        let savedCloudFolder = CloudSettingsSyncService.shared.customFolderPath
        let savedFriendly = SSDPService.shared.friendlyName
        defer {
            BitPerfectLogMonitor.shared.isEnabled = savedBP
            BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled = savedStereo
            CoreAudioDeviceManager.shared.isMutingGuardEnabled = savedGuard
            CoreAudioDeviceManager.shared.mutingGuardDurationMs = savedGuardMs
            SpectralIntegrityAnalyzer.shared.isEnabled = savedSpec
            CloudSettingsSyncService.shared.customFolderPath = savedCloudFolder
            SSDPService.shared.friendlyName = savedFriendly
        }

        let dummyDev = AudioOutputDevice(
            id: 999,
            uid: "usb-laiv-harmony",
            name: "Laiv Harmony DAC",
            iconName: "hifispeaker.fill",
            currentSampleRate: 352_800,
            availableSampleRates: [44_100, 48_000, 96_000, 176_400, 352_800, 705_600],
            isDefault: true,
            transportType: "usb",
            isUSB: true,
            maxBitDepth: 32,
            supportsNOS: true,
            supportsDSDDoP: true,
            maxDSDRate: 256
        )
        XCTAssertEqual(dummyDev.dictionary["name"] as? String, "Laiv Harmony DAC")
        sw.populateSampleRates(for: dummyDev)
        XCTAssertGreaterThan(sw.sampleRatePopUp.numberOfItems, 6)
        sw.updateDLNAStatusLabel()
        sw.refreshSignalPathSummaryLabel()

        sw.bitPerfectSwitch.state = savedBP ? .off : .on
        sw.bitPerfectToggled(sw.bitPerfectSwitch)
        sw.stereoMasterSwitch.state = savedStereo ? .off : .on
        sw.stereoMasterToggled(sw.stereoMasterSwitch)
        sw.dacMutingGuardSwitch.state = .on
        sw.dacMutingGuardToggled(sw.dacMutingGuardSwitch)
        sw.dacMutingGuardPopUp.selectItem(withTag: 150)
        sw.dacMutingGuardDurationChanged(sw.dacMutingGuardPopUp)
        XCTAssertEqual(CoreAudioDeviceManager.shared.mutingGuardDurationMs, 150)
        sw.spectralAnalyzerSwitch.state = savedSpec ? .off : .on
        sw.spectralAnalyzerToggled(sw.spectralAnalyzerSwitch)

        sw.refreshAmpStatusLabel()
        sw.refreshFileLoggingStatusLabelAsync()
        sw.refreshCloudSyncStatusLabel()
        sw.upnpFriendlyNameField.stringValue = "AMR Test Renderer"
        sw.saveFriendlyNameClicked()
        XCTAssertEqual(SSDPService.shared.friendlyName, "AMR Test Renderer")
        sw.resetCloudSyncToICloudClicked()

        // Guarded under XCTest (returns immediately without opening NSOpenPanel/NSSavePanel/Finder)
        sw.chooseCloudSyncFolderClicked()
        sw.exportCloudSnapshotClicked()
        sw.importCloudSnapshotClicked()
    }
}
