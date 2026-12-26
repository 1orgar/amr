//
//  WLEDDDPControllerTests.swift
//  AMRMacTests
//
//  Regression tests for WLED DDP Ambilight multi-tone harmonic color synthesis,
//  center-out symmetric presets (`vu_center`, `shockwave`, `harmonic`, `supernova`, `prism_center`, `duet_wings`),
//  real-time Float32 beat onset detection, silence stability, and Gamma 2.0 Schmitt-trigger anti-flicker quantization.
//

import XCTest
import os
@testable import AMRMac

final class WLEDDDPControllerTests: XCTestCase {

    override func setUp() {
        super.setUp()
        let wled = WLEDDDPController.shared
        wled.resetAudioFilterState()
        wled.shockwaveRings.removeAll()
        wled.prevBeatForRingTrigger = 0.0
        wled.lastRingSpawnMono = -1.0e9
        os_unfair_lock_lock(&wled.rtSpinLock)
        wled.rtAudioHookActive = true
        wled.rtAgcPeakBass = 0.06
        wled.rtAgcPeakMid = 0.06
        wled.rtAgcPeakHigh = 0.03
        os_unfair_lock_unlock(&wled.rtSpinLock)
    }

    override func tearDown() {
        let wled = WLEDDDPController.shared
        os_unfair_lock_lock(&wled.rtSpinLock)
        wled.rtAudioHookActive = false
        os_unfair_lock_unlock(&wled.rtSpinLock)
        wled.resetAudioFilterState()
        wled.shockwaveRings.removeAll()
        super.tearDown()
    }

    func testMonochromeCoverPreservesNeutralLowSaturationPalette() {
        let monoInput: [(r: Double, g: Double, b: Double)] = [
            WLEDDDPController.saturateForLED(r: 58, g: 56, b: 55),
            WLEDDDPController.saturateForLED(r: 132, g: 130, b: 128),
            WLEDDDPController.saturateForLED(r: 92, g: 90, b: 88)
        ]
        let zones = WLEDDDPController.buildRich16Zones(from: monoInput)
        XCTAssertEqual(zones.count, 16)
        for z in zones {
            let hsv = WLEDDDPController.rgbToHsv(r: z.r, g: z.g, b: z.b)
            XCTAssertLessThan(hsv.s, 0.20, "Monochrome cover must not be turned into high-saturation neon")
            XCTAssertGreaterThan(hsv.v, 0.45)
        }
    }

    func testCohesiveCrimsonCoverCreatesDistinctAnalogousSegmentHuesWithoutComplementaryClash() {
        let crimsonInput: [(r: Double, g: Double, b: Double)] = [
            WLEDDDPController.saturateForLED(r: 196, g: 24, b: 36),
            WLEDDDPController.saturateForLED(r: 145, g: 18, b: 28),
            WLEDDDPController.saturateForLED(r: 224, g: 40, b: 48)
        ]
        let refHue = WLEDDDPController.rgbToHsv(r: 196, g: 24, b: 36).h
        let anchors = WLEDDDPController.buildDistinctCoverAnchors(from: crimsonInput)
        let zones = WLEDDDPController.buildRich16Zones(from: crimsonInput, anchors: anchors)
        XCTAssertEqual(anchors.count, 4)
        XCTAssertEqual(zones.count, 16)

        var maxPairwiseSpread: Double = 0.0
        for i in 0..<zones.count {
            let hsvI = WLEDDDPController.rgbToHsv(r: zones[i].r, g: zones[i].g, b: zones[i].b)
            let distFromHero = WLEDDDPController.hueDistance(hsvI.h, refHue)
            XCTAssertLessThan(distFromHero, 75.0, "Single-hue crimson cover must stay harmonious without complementary cyan/green (got hue \(hsvI.h))")
            for j in (i + 1)..<zones.count {
                let hsvJ = WLEDDDPController.rgbToHsv(r: zones[j].r, g: zones[j].g, b: zones[j].b)
                maxPairwiseSpread = max(maxPairwiseSpread, WLEDDDPController.hueDistance(hsvI.h, hsvJ.h))
            }
        }
        XCTAssertGreaterThanOrEqual(maxPairwiseSpread, 25.0, "Zones must exhibit rich multi-hue contrast from center to wings")
    }

    func testAllCenterOutPresetsAreSymmetricAndProduceDistinctSegmentHues() {
        let wled = WLEDDDPController.shared
        let anchors = WLEDDDPController.defaultAnchors
        let zones = WLEDDDPController.defaultZones
        wled.shockwaveRings = [
            WLEDDDPController.ShockwaveRing(pos: 0.42, energy: 0.88, colorIdx: 0),
            WLEDDDPController.ShockwaveRing(pos: 0.78, energy: 0.62, colorIdx: 2)
        ]

        let centerSymmetricModes = [
            "vu_center",
            "shockwave",
            "harmonic",
            "supernova",
            "prism_center",
            "duet_wings",
            "spectrum",
            "breathing"
        ]

        for mode in centerSymmetricModes {
            XCTAssertTrue(WLEDDDPController.supportedModes.contains(mode), "Missing mode \(mode) in supportedModes")

            let ledCount = 60
            var pixels: [(r: Double, g: Double, b: Double)] = []
            for i in 0..<ledCount {
                let normPos = Double(i) / Double(ledCount - 1)
                let dist = abs(normPos - 0.5) * 2.0
                let zIdx = normPos * 15.0
                let rgb = wled.evaluateModePixelRGB(
                    mode: mode,
                    normPos: normPos,
                    distFromCenter: dist,
                    baseZoneIdx: zIdx,
                    zonesSnapshot: zones,
                    anchors: anchors,
                    effectiveBri: 1.0,
                    motionWeight: 1.0,
                    bassEnergy: 0.72,
                    midEnergy: 0.58,
                    highEnergy: 0.48,
                    beatPunch: 0.65
                )
                pixels.append(rgb)
            }

            // 1. Exact left/right mirror symmetry from center
            for i in 0..<(ledCount / 2) {
                let left = pixels[i]
                let right = pixels[ledCount - 1 - i]
                XCTAssertEqual(left.r, right.r, accuracy: 0.001, "Mode \(mode) must be symmetric from center")
                XCTAssertEqual(left.g, right.g, accuracy: 0.001, "Mode \(mode) must be symmetric from center")
                XCTAssertEqual(left.b, right.b, accuracy: 0.001, "Mode \(mode) must be symmetric from center")
            }

            // 2. Meaningful hue difference between center and outer segments
            let centerHsv = WLEDDDPController.rgbToHsv(r: pixels[ledCount / 2].r, g: pixels[ledCount / 2].g, b: pixels[ledCount / 2].b)
            var maxHueDelta: Double = 0.0
            for p in pixels {
                let hsv = WLEDDDPController.rgbToHsv(r: p.r, g: p.g, b: p.b)
                maxHueDelta = max(maxHueDelta, WLEDDDPController.hueDistance(centerHsv.h, hsv.h))
            }
            XCTAssertGreaterThanOrEqual(maxHueDelta, 15.0, "Mode \(mode) should vary hues visibly across segments")
        }
    }

    func testShockwaveSpawnsAndAdvancesRingsOnBeatTransients() {
        let wled = WLEDDDPController.shared
        wled.stepShockwaveRingsOnQueue(nowMono: 10.0, isPlaying: true, rawBeat: 0.05, smoothedBass: 0.3)
        XCTAssertTrue(wled.shockwaveRings.isEmpty)

        // Sharp beat transient spawns ring at center (pos == 0.0)
        wled.stepShockwaveRingsOnQueue(nowMono: 10.20, isPlaying: true, rawBeat: 0.75, smoothedBass: 0.6)
        XCTAssertEqual(wled.shockwaveRings.count, 1)
        XCTAssertEqual(wled.shockwaveRings[0].pos, 0.0, accuracy: 0.0001)

        // Subsequent frame advances ring outward toward strip edges (wall-clock dt-invariant)
        wled.stepShockwaveRingsOnQueue(nowMono: 10.225, isPlaying: true, rawBeat: 0.55, smoothedBass: 0.6, dt: 0.025)
        XCTAssertGreaterThan(wled.shockwaveRings[0].pos, 0.04)
    }

    func testLarge4096FrameBufferSubSlicingPreservesSharpKickTransientAndStopPreviewAutoOff() {
        let wled = WLEDDDPController.shared
        let sr = 48_000
        let largeFrames = 4096

        // 1. Prime steady background over two 4096-frame (~85 ms) buffers
        var phase300: Double = 0.0
        for _ in 0..<2 {
            var steady = [Float](repeating: 0, count: largeFrames)
            for i in 0..<largeFrames {
                steady[i] = Float(0.16 * sin(phase300))
                phase300 += 2.0 * Double.pi * 300.0 / Double(sr)
            }
            steady.withUnsafeBufferPointer { ptr in
                wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: largeFrames, sampleRate: sr)
            }
        }

        // 2. Deliver a single 4096-frame buffer where a sharp kick arrives only in the final 512 frames (~10.6 ms):
        //    Without <=256-frame sub-slicing, RMS would be diluted 8x across 4096 frames; with sub-slicing, beat pulse locks immediately!
        var mixed = [Float](repeating: 0, count: largeFrames)
        var phase55: Double = 0.0
        for i in 0..<largeFrames {
            if i >= largeFrames - 512 {
                mixed[i] = Float(0.78 * sin(phase55) + 0.16 * sin(phase300))
                phase55 += 2.0 * Double.pi * 55.0 / Double(sr)
            } else {
                mixed[i] = Float(0.16 * sin(phase300))
            }
            phase300 += 2.0 * Double.pi * 300.0 / Double(sr)
        }
        mixed.withUnsafeBufferPointer { ptr in
            wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: largeFrames, sampleRate: sr)
        }

        os_unfair_lock_lock(&wled.rtSpinLock)
        let subSlicedBeat = wled.rtBeatPulse
        let subSlicedBass = wled.rtBassLevel
        os_unfair_lock_unlock(&wled.rtSpinLock)
        XCTAssertGreaterThan(subSlicedBeat, 0.45, "Sub-sliced 4096-frame tap buffer must preserve sharp transient beat punch")
        XCTAssertGreaterThan(subSlicedBass, 0.45)

        // 3. Enabling WLED while stopped arms manual preview first and then auto-offs after idleAutoOffSeconds
        let prevSnap = wled.getSettingsDictionary()
        defer {
            _ = wled.updateSettings(
                enabled: prevSnap["enabled"] as? Bool ?? false,
                ip: prevSnap["ip"] as? String ?? "",
                mode: prevSnap["mode"] as? String ?? "vu_center",
                ledCount: prevSnap["led_count"] as? Int ?? 120,
                brightness: prevSnap["brightness"] as? Double ?? 0.92,
                defaultTVMode: prevSnap["default_tv_mode"] as? Bool ?? false,
                idleAutoOffSeconds: prevSnap["idle_auto_off_seconds"] as? Int ?? WLEDDDPController.defaultIdleAutoOffSeconds
            )
            wled.ddpQueue.sync {}
        }

        _ = wled.updateSettings(enabled: true, ip: "192.168.1.150", mode: "shockwave", idleAutoOffSeconds: 15)
        wled.ddpQueue.sync {
            let startMono = wled.lastActivePlaybackMono
            XCTAssertGreaterThan(wled.manualPreviewUntilMono, startMono + 5.0, "Turning WLED on while stopped must arm interactive preview window")
            let afterInterval = wled.evaluateIdleSleepStateOnQueue(
                nowMono: startMono + 15.1,
                isPlaying: false,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 15,
                ip: "192.168.1.150"
            )
            XCTAssertTrue(afterInterval.isSleeping, "Manual Stop check must still automatically power off after configured interval")
            XCTAssertTrue(wled.isIdleSleeping)
        }
    }

    func testRealTimeFloat32KickTransientProducesBeatPulseOverSteadyBackground() {
        let wled = WLEDDDPController.shared
        let sr = 48_000
        let blockFrames = 512

        var phase300: Double = 0.0
        for _ in 0..<35 {
            var block = [Float](repeating: 0, count: blockFrames)
            for i in 0..<blockFrames {
                block[i] = Float(0.18 * sin(phase300))
                phase300 += 2.0 * Double.pi * 300.0 / Double(sr)
            }
            block.withUnsafeBufferPointer { ptr in
                wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: blockFrames, sampleRate: sr)
            }
        }

        os_unfair_lock_lock(&wled.rtSpinLock)
        let steadyBeat = wled.rtBeatPulse
        os_unfair_lock_unlock(&wled.rtSpinLock)
        XCTAssertLessThan(steadyBeat, 0.15, "Steady continuous tone should not trigger beat pulses")

        var phase55: Double = 0.0
        for _ in 0..<3 {
            var kickBlock = [Float](repeating: 0, count: blockFrames)
            for i in 0..<blockFrames {
                kickBlock[i] = Float(0.75 * sin(phase55) + 0.18 * sin(phase300))
                phase55 += 2.0 * Double.pi * 55.0 / Double(sr)
                phase300 += 2.0 * Double.pi * 300.0 / Double(sr)
            }
            kickBlock.withUnsafeBufferPointer { ptr in
                wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: blockFrames, sampleRate: sr)
            }
        }

        os_unfair_lock_lock(&wled.rtSpinLock)
        let transientBeat = wled.rtBeatPulse
        let transientBass = wled.rtBassLevel
        os_unfair_lock_unlock(&wled.rtSpinLock)

        XCTAssertGreaterThan(transientBeat, 0.45, "Kick transient must trigger strong beat onset pulse")
        XCTAssertGreaterThan(transientBass, 0.45)
    }

    func testSilenceUpdatesTapTimestampAndDecaysWithoutNoiseAmplification() {
        let wled = WLEDDDPController.shared
        let sr = 48_000
        let blockFrames = 512
        let tinyHiss = [Float](repeating: 0.00005, count: blockFrames)

        for _ in 0..<20 {
            tinyHiss.withUnsafeBufferPointer { ptr in
                wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: blockFrames, sampleRate: sr)
            }
        }

        os_unfair_lock_lock(&wled.rtSpinLock)
        let lastTap = wled.rtLastTapCallbackMono
        let bass = wled.rtBassLevel
        let beat = wled.rtBeatPulse
        os_unfair_lock_unlock(&wled.rtSpinLock)

        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        XCTAssertLessThan(nowMono - lastTap, 0.5, "Silence/hiss frames must still refresh tap liveness timestamp")
        XCTAssertEqual(bass, 0.0, accuracy: 0.001)
        XCTAssertEqual(beat, 0.0, accuracy: 0.001)
    }

    func testGamma2QuantizerWithHysteresisPreventsBoundaryStepFlicker() {
        let initial = WLEDDDPController.quantizeGamma2WithHysteresis(linear255: 80.6, previousByte: 0)
        var prev = initial
        var transitions = 0
        for step in 0..<40 {
            let jittered = 80.6 + (step % 2 == 0 ? 0.18 : -0.18)
            let next = WLEDDDPController.quantizeGamma2WithHysteresis(linear255: jittered, previousByte: prev)
            if next != prev {
                transitions += 1
            }
            prev = next
        }
        XCTAssertEqual(transitions, 0, "Sub-LSB jitter must not cause 8-bit boundary step flicker")
    }

    func testWebUIBundleIncludesNewCenterOutLightingPresets() {
        let html = WebUIContent.indexHTML
        XCTAssertTrue(html.contains("value=\"shockwave\""))
        XCTAssertTrue(html.contains("value=\"supernova\""))
        XCTAssertTrue(html.contains("value=\"prism_center\""))
        XCTAssertTrue(html.contains("value=\"duet_wings\""))
        XCTAssertTrue(html.contains("Гармонический резонанс (волны цвета от центра)"))
        XCTAssertTrue(html.contains("id=\"wled-idle-timeout-select\""))
    }

    func testIdleAutoOffFadeSleepAndInstantWakeLifecycle() {
        let wled = WLEDDDPController.shared
        let prevSnap = wled.getSettingsDictionary()
        defer {
            _ = wled.updateSettings(
                enabled: prevSnap["enabled"] as? Bool ?? false,
                ip: prevSnap["ip"] as? String ?? "",
                mode: prevSnap["mode"] as? String ?? "vu_center",
                ledCount: prevSnap["led_count"] as? Int ?? 120,
                brightness: prevSnap["brightness"] as? Double ?? 0.92,
                defaultTVMode: prevSnap["default_tv_mode"] as? Bool ?? false,
                idleAutoOffSeconds: prevSnap["idle_auto_off_seconds"] as? Int ?? WLEDDDPController.defaultIdleAutoOffSeconds
            )
            wled.ddpQueue.sync {}
        }

        // 1. Sanitization invariants
        XCTAssertEqual(WLEDDDPController.sanitizeIdleAutoOffSeconds(0), 0)
        XCTAssertEqual(WLEDDDPController.sanitizeIdleAutoOffSeconds(-15), 0)
        XCTAssertEqual(WLEDDDPController.sanitizeIdleAutoOffSeconds(2), 5)
        XCTAssertEqual(WLEDDDPController.sanitizeIdleAutoOffSeconds(30), 30)
        XCTAssertEqual(WLEDDDPController.sanitizeIdleAutoOffSeconds(300), 300)
        XCTAssertEqual(WLEDDDPController.sanitizeIdleAutoOffSeconds(200_000), 86_400)

        let updated = wled.updateSettings(enabled: true, ip: "192.168.1.150", mode: "vu_center", idleAutoOffSeconds: 30)
        XCTAssertEqual(updated["idle_auto_off_seconds"] as? Int, 30)
        XCTAssertEqual(updated["idle_sleeping"] as? Bool, false)

        wled.ddpQueue.sync {
            // 2. Playing at t = 100s -> fully awake
            let s0 = wled.evaluateIdleSleepStateOnQueue(
                nowMono: 100.0,
                isPlaying: true,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 30,
                ip: "192.168.1.150"
            )
            XCTAssertFalse(s0.isSleeping)
            XCTAssertEqual(s0.idleFadeScale, 1.0, accuracy: 0.001)
            XCTAssertFalse(wled.isIdleSleeping)
            XCTAssertTrue(wled.isActivelyStreaming)

            // 3. Paused for 15s (< 30s timeout, before fade window) -> dimmed ambient glow (scale = 1.0)
            let s1 = wled.evaluateIdleSleepStateOnQueue(
                nowMono: 115.0,
                isPlaying: false,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 30,
                ip: "192.168.1.150"
            )
            XCTAssertFalse(s1.isSleeping)
            XCTAssertEqual(s1.idleFadeScale, 1.0, accuracy: 0.001)
            XCTAssertFalse(wled.isIdleSleeping)

            // 4. Paused at 29.1s (inside final 1.8s smooth fade-out window) -> smoothly fading toward 0
            let s2 = wled.evaluateIdleSleepStateOnQueue(
                nowMono: 129.1,
                isPlaying: false,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 30,
                ip: "192.168.1.150"
            )
            XCTAssertFalse(s2.isSleeping)
            XCTAssertGreaterThan(s2.idleFadeScale, 0.0)
            XCTAssertLessThan(s2.idleFadeScale, 1.0)

            // 5. Paused at 30.1s (>= 30s timeout) -> enters Idle Sleep, detaches RT tap & stops active streaming
            let s3 = wled.evaluateIdleSleepStateOnQueue(
                nowMono: 130.1,
                isPlaying: false,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 30,
                ip: "192.168.1.150"
            )
            XCTAssertTrue(s3.isSleeping)
            XCTAssertEqual(s3.idleFadeScale, 0.0, accuracy: 0.001)
            XCTAssertTrue(wled.isIdleSleeping)
            XCTAssertFalse(wled.isActivelyStreaming)
            XCTAssertFalse(wled.isRealTimeAudioTapNeeded)
            XCTAssertEqual(wled.playbackDimFactor, 0.0, accuracy: 0.001)

            // 6. Playback resumes at 250.0s -> wakes immediately and re-arms RT audio tap
            let s4 = wled.evaluateIdleSleepStateOnQueue(
                nowMono: 250.0,
                isPlaying: true,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 30,
                ip: "192.168.1.150"
            )
            XCTAssertFalse(s4.isSleeping)
            XCTAssertEqual(s4.idleFadeScale, 1.0, accuracy: 0.001)
            XCTAssertFalse(wled.isIdleSleeping)
            XCTAssertTrue(wled.isActivelyStreaming)
            XCTAssertTrue(wled.isRealTimeAudioTapNeeded)
            XCTAssertGreaterThanOrEqual(wled.playbackDimFactor, 0.02)

            // 7. Sleep again, then set timeout to 0 ('Never') -> wakes immediately
            _ = wled.evaluateIdleSleepStateOnQueue(
                nowMono: 285.0,
                isPlaying: false,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 30,
                ip: "192.168.1.150"
            )
            XCTAssertTrue(wled.isIdleSleeping)

            let s5 = wled.evaluateIdleSleepStateOnQueue(
                nowMono: 286.0,
                isPlaying: false,
                isTransitioningTrack: false,
                idleTimeoutSeconds: 0,
                ip: "192.168.1.150"
            )
            XCTAssertFalse(s5.isSleeping)
            XCTAssertFalse(wled.isIdleSleeping)
            XCTAssertTrue(wled.isActivelyStreaming)
        }
    }

    func testNativeDRGBPacketFramingAndControllerPacingBudget() {
        XCTAssertEqual(WLEDDDPController.activeFrameIntervalMs, 20, "20 ms (50.0 FPS) for ESP32 stays strictly above WLED's 15 ms MIN_SHOW_DELAY while cutting frame quantization lag by ~40%")
        XCTAssertEqual(WLEDDDPController.resolvedActiveFrameIntervalMs(arch: "esp32", ledCount: 56), 20)
        XCTAssertEqual(WLEDDDPController.resolvedActiveFrameIntervalMs(arch: "esp32-s3", ledCount: 180), 20)
        XCTAssertEqual(WLEDDDPController.resolvedActiveFrameIntervalMs(arch: "esp32", ledCount: 300), 24)
        XCTAssertEqual(WLEDDDPController.resolvedActiveFrameIntervalMs(arch: "esp8266", ledCount: 56), 28)
        XCTAssertEqual(WLEDDDPController.resolvedActiveFrameIntervalMs(arch: "esp32", ledCount: 420), 28)

        let rgb: [UInt8] = [255, 40, 60, 12, 180, 240]
        let packet = WLEDDDPController.buildDRGBPacket(rgbPayload: rgb, timeoutSeconds: 2)
        XCTAssertEqual(packet.count, 8)
        XCTAssertEqual(packet[0], 0x02, "Byte 0 must select WLED Native DRGB protocol (2)")
        XCTAssertEqual(packet[1], 0x02, "Byte 1 must set 2s realtime override timeout")
        XCTAssertEqual(Array(packet.dropFirst(2)), rgb)

        let snap = WLEDDDPController.shared.getSettingsDictionary()
        XCTAssertEqual(snap["udp_port"] as? Int, 21324)
    }

    func testDenseLoudMetalMixDoubleKickNeverSaturatesOrStarvesBeatDetection() {
        let wled = WLEDDDPController.shared
        let sr = 48_000
        let blockFrames = 256 // ~5.33 ms

        var p95 = 0.0
        var p240 = 0.0
        var p980 = 0.0
        var p52 = 0.0

        func feedWallBlock(withKickAmp kickAmp: Double) {
            var block = [Float](repeating: 0, count: blockFrames)
            for i in 0..<blockFrames {
                // Loud compressed rock/metal wall: continuous bass guitar (95 Hz) + rhythm guitars (240 Hz & 980 Hz)
                let wall = 0.34 * sin(p95) + 0.28 * sin(p240) + 0.22 * sin(p980)
                let kick = kickAmp * sin(p52)
                block[i] = Float(max(-0.98, min(0.98, wall + kick)))
                p95 += 2.0 * Double.pi * 95.0 / Double(sr)
                p240 += 2.0 * Double.pi * 240.0 / Double(sr)
                p980 += 2.0 * Double.pi * 980.0 / Double(sr)
                p52 += 2.0 * Double.pi * 52.0 / Double(sr)
            }
            block.withUnsafeBufferPointer { ptr in
                wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: blockFrames, sampleRate: sr)
            }
        }

        // 1. Prime 100 blocks (~533 ms) of dense loud wall so AGC & slow baselines fully settle at chorus loudness
        for _ in 0..<100 {
            feedWallBlock(withKickAmp: 0.0)
        }

        os_unfair_lock_lock(&wled.rtSpinLock)
        let wallBeat = wled.rtBeatPulse
        let wallBass = wled.rtBassLevel
        os_unfair_lock_unlock(&wled.rtSpinLock)
        XCTAssertLessThan(wallBeat, 0.12, "Continuous dense guitar/bass wall must not self-trigger beat flashes")
        XCTAssertLessThan(wallBass, 0.78, "Dynamic contrast shaping must keep steady wall below 100% saturation so kicks have headroom")

        // 2. Fire two fast 185 BPM double-kick hits (~160 ms = 30 sub-blocks apart) ON TOP of the loud chorus wall
        for kickIdx in 0..<2 {
            for _ in 0..<3 {
                feedWallBlock(withKickAmp: 0.56)
            }
            os_unfair_lock_lock(&wled.rtSpinLock)
            let kickBeat = wled.rtBeatPulse
            let kickBass = wled.rtBassLevel
            os_unfair_lock_unlock(&wled.rtSpinLock)

            XCTAssertGreaterThan(kickBeat, 0.45, "Double-kick #\(kickIdx + 1) inside -5 LUFS chorus must fire crisp beat pulse without AGC clipping")
            XCTAssertGreaterThan(kickBass - wallBass, 0.18, "Double-kick #\(kickIdx + 1) must produce strong visible brightness contrast over steady wall")

            // Let 27 sub-blocks (~144 ms) of dense wall pass before the next 185 BPM double-kick
            for _ in 0..<27 {
                feedWallBlock(withKickAmp: 0.0)
            }
            os_unfair_lock_lock(&wled.rtSpinLock)
            let betweenKicksBeat = wled.rtBeatPulse
            os_unfair_lock_unlock(&wled.rtSpinLock)
            XCTAssertLessThan(betweenKicksBeat, 0.20, "Staccato 58 ms beat decay must cleanly separate 185 BPM double-kicks without smearing")
        }
    }

    func testInterFramePeakHoldLatchPreservesEarlySubBlockTransientAcross4096FrameCallback() {
        let wled = WLEDDDPController.shared
        let sr = 48_000
        let largeFrames = 4096 // ~85.3 ms CoreAudio chunk

        // Prime steady mid background
        var p320 = 0.0
        var steady = [Float](repeating: 0, count: largeFrames)
        for i in 0..<largeFrames {
            steady[i] = Float(0.14 * sin(p320))
            p320 += 2.0 * Double.pi * 320.0 / Double(sr)
        }
        steady.withUnsafeBufferPointer { ptr in
            wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: largeFrames, sampleRate: sr)
        }
        _ = wled.consumeRealTimeTelemetrySnapshot()

        // Deliver a 4096-frame callback where a sharp 55 Hz kick occurs ONLY in the FIRST 512 frames (0..10.6 ms),
        // followed by 3584 frames (~74.6 ms) of steady background before `tickFrame()` wakes up!
        var earlyKickChunk = [Float](repeating: 0, count: largeFrames)
        var p55 = 0.0
        for i in 0..<largeFrames {
            if i < 512 {
                earlyKickChunk[i] = Float(0.78 * sin(p55) + 0.14 * sin(p320))
                p55 += 2.0 * Double.pi * 55.0 / Double(sr)
            } else {
                earlyKickChunk[i] = Float(0.14 * sin(p320))
            }
            p320 += 2.0 * Double.pi * 320.0 / Double(sr)
        }
        earlyKickChunk.withUnsafeBufferPointer { ptr in
            wled.feedRealTimePlanarFloat32(left: ptr.baseAddress!, right: ptr.baseAddress!, frameCount: largeFrames, sampleRate: sr)
        }

        // Instantaneous `rtBeatPulse` at the end of the 85 ms buffer has naturally decayed,
        // whereas `consumeRealTimeTelemetrySnapshot()` MUST deliver the full latched peak!
        os_unfair_lock_lock(&wled.rtSpinLock)
        let endOfBufferDecayedBeat = wled.rtBeatPulse
        os_unfair_lock_unlock(&wled.rtSpinLock)

        let latchedSnap = wled.consumeRealTimeTelemetrySnapshot()
        XCTAssertGreaterThan(latchedSnap.beat, 0.55, "Inter-frame peak-hold latch must preserve 100% of early sub-block transient peak")
        XCTAssertGreaterThan(latchedSnap.beat, endOfBufferDecayedBeat + 0.20, "Latched beat must exceed end-of-chunk decayed value")

        // Second read without new audio must see cleared peak-hold latch (returning current decayed state)
        let postConsumeSnap = wled.consumeRealTimeTelemetrySnapshot()
        XCTAssertEqual(postConsumeSnap.beat, endOfBufferDecayedBeat, accuracy: 0.001)
    }

    func testAVSyncDelayRingZeroLagInBitPerfectAndExactAlignmentInHQNOS() {
        let wled = WLEDDDPController.shared
        wled.ddpQueue.sync {
            wled.clearAVSyncHistoryOnQueue()

            // 1. Bit-Perfect (`targetDelaySec == 0.0`): zero added delay, immediate transient passthrough
            let immediate = wled.sampleAVSyncEnvelopeOnQueue(
                nowMono: 100.0,
                dt: 0.020,
                rawBass: 0.88,
                rawMid: 0.42,
                rawHigh: 0.31,
                rawBeat: 0.92,
                targetDelaySec: 0.0
            )
            XCTAssertEqual(immediate.bass, 0.88, accuracy: 0.0001)
            XCTAssertEqual(immediate.beat, 0.92, accuracy: 0.0001)

            // 2. HQ NOS / SDM-Link (`targetDelaySec == 0.200s` = ten 20 ms frames):
            //    Impulse injected at t = 200.000s must NOT flash early at t = 200.020..200.160s,
            //    and MUST arrive at full unattenuated peak at t = 200.200s!
            wled.clearAVSyncHistoryOnQueue()
            for step in 0..<5 {
                let t = 199.900 + Double(step) * 0.020
                _ = wled.sampleAVSyncEnvelopeOnQueue(
                    nowMono: t,
                    dt: 0.020,
                    rawBass: 0.10,
                    rawMid: 0.10,
                    rawHigh: 0.10,
                    rawBeat: 0.0,
                    targetDelaySec: 0.200
                )
            }

            // Inject sharp drum hit at t = 200.000
            let atHit = wled.sampleAVSyncEnvelopeOnQueue(
                nowMono: 200.000,
                dt: 0.020,
                rawBass: 0.95,
                rawMid: 0.50,
                rawHigh: 0.40,
                rawBeat: 0.94,
                targetDelaySec: 0.200
            )
            XCTAssertLessThan(atHit.beat, 0.05, "With 200 ms DSP cushion, WLED must not flash 200 ms ahead of speakers")

            for step in 1...9 {
                let t = 200.000 + Double(step) * 0.020
                let early = wled.sampleAVSyncEnvelopeOnQueue(
                    nowMono: t,
                    dt: 0.020,
                    rawBass: 0.12,
                    rawMid: 0.10,
                    rawHigh: 0.10,
                    rawBeat: 0.0,
                    targetDelaySec: 0.200
                )
                if step <= 8 {
                    XCTAssertLessThan(early.beat, 0.05, "Frame at +\(step * 20) ms must still hold pre-hit quiet state")
                }
            }

            // At t = 200.200 (+200 ms, exact speaker acoustic emission instant!), full beat peak arrives unattenuated
            let alignedOut = wled.sampleAVSyncEnvelopeOnQueue(
                nowMono: 200.200,
                dt: 0.020,
                rawBass: 0.12,
                rawMid: 0.10,
                rawHigh: 0.10,
                rawBeat: 0.0,
                targetDelaySec: 0.200
            )
            XCTAssertEqual(alignedOut.beat, 0.94, accuracy: 0.001, "Time-aligned A/V ring must deliver 100% of transient beat peak at exact speaker delay")
            XCTAssertEqual(alignedOut.bass, 0.95, accuracy: 0.02)

            wled.clearAVSyncHistoryOnQueue()
        }
    }

    func testLowLatencyUDPSocketSetsDSCPEFAndInterleavedAndSilenceHooksWork() {
        let wled = WLEDDDPController.shared
        let sr = 48_000
        let frames = 256
        var interleaved = [Float](repeating: 0, count: frames * 2)
        var phase = 0.0
        for i in 0..<frames {
            let s = Float(0.72 * sin(phase))
            interleaved[i * 2] = s
            interleaved[i * 2 + 1] = s
            phase += 2.0 * Double.pi * 58.0 / Double(sr)
        }
        interleaved.withUnsafeBufferPointer { ptr in
            wled.feedRealTimeInterleavedFloat32(interleaved: ptr.baseAddress!, frameCount: frames, channels: 2, sampleRate: sr)
        }
        let snap1 = wled.consumeRealTimeTelemetrySnapshot()
        XCTAssertGreaterThan(snap1.bass, 0.35)

        for _ in 0..<40 {
            wled.notifyRealTimeTapSilence(frameCount: frames, sampleRate: sr)
        }
        wled.notifyRealTimeTapAliveWhileSilent()
        let snap2 = wled.consumeRealTimeTelemetrySnapshot()
        XCTAssertLessThan(snap2.bass, 0.05)

        wled.ddpQueue.sync {
            wled.ensureSocket(for: "127.0.0.1", port: 21324)
            XCTAssertGreaterThanOrEqual(wled.udpSocket, 0)
            var tos: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            let rc = Darwin.getsockopt(wled.udpSocket, IPPROTO_IP, IP_TOS, &tos, &len)
            XCTAssertEqual(rc, 0)
            XCTAssertEqual(tos, WLEDDDPController.lowLatencyUDPTrafficClassTOS, "WLED UDP socket must carry DSCP EF (0xB8) for Wi-Fi WMM low-latency priority")
            wled.stopTimerAndSocket()
        }
    }
}
