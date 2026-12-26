//
//  RoomAcousticAndDLNAVolumeTests.swift
//  AMRMacTests
//
//  Unit tests for Quick Room Acoustic Measurement (vDSP Welch FFT + 64-bit Auto-PEQ),
//  Cloud Sync of Room Acoustic Profiles, and Per-Device Room Measurement Permissions.
//

import ScriptingBridge
import XCTest
@testable import AMRMac

final class RoomAcousticAndDLNAVolumeTests: XCTestCase {

    private var tempDir: URL!
    private var suiteNameA: String!
    private var suiteNameB: String!
    private var defaultsA: UserDefaults!
    private var defaultsB: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amr-room-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        suiteNameA = "com.amr.tests.roomA.\(UUID().uuidString)"
        suiteNameB = "com.amr.tests.roomB.\(UUID().uuidString)"
        defaultsA = UserDefaults(suiteName: suiteNameA)
        defaultsB = UserDefaults(suiteName: suiteNameB)
    }

    override func tearDownWithError() throws {
        if let suiteNameA {
            defaultsA?.removePersistentDomain(forName: suiteNameA)
        }
        if let suiteNameB {
            defaultsB?.removePersistentDomain(forName: suiteNameB)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testRoomAcousticThirdOctaveAutoPEQAnd64BitProcessorAttenuatesRoomPeak() throws {
        let roomService = RoomAcousticService(userDefaults: defaultsA, isIsolatedInstance: true)

        // Simulate flat in-room curve except a +10.5 dB standing-wave room mode around 80 Hz (index 6)
        var measuredBands = [Double](repeating: 0.0, count: RoomAcousticService.isoThirdOctaveBandsHz.count)
        measuredBands[5] = 4.5  // 63 Hz
        measuredBands[6] = 10.5 // 80 Hz room resonance
        measuredBands[7] = 4.5  // 100 Hz

        let profile = try XCTUnwrap(
            roomService.createProfileFromThirdOctaveBands(
                rawBandsDB: measuredBands,
                profileName: "Гостиная iPad Pro",
                deviceName: "iPad Pro",
                applyMEMSMicCompensation: false,
                autoSaveAndEnable: true
            )
        )

        XCTAssertTrue(roomService.isCorrectionEnabled)
        XCTAssertEqual(roomService.activeProfile?.id, profile.id)
        XCTAssertFalse(profile.eqBands.isEmpty)

        // Expect a cutting filter near 63..100 Hz with negative gain
        let bassCutBand = profile.eqBands.first {
            $0.frequencyHz >= 55.0 && $0.frequencyHz <= 110.0 && $0.gainDB < -2.0
        }
        XCTAssertNotNil(bassCutBand, "Expected Auto-PEQ to synthesize a bass room-mode cut around 80 Hz")

        // Verify real-time 64-bit RoomEQProcessor attenuates an 80 Hz sine wave more than a 1 kHz sine wave
        let processor = roomService.dspEngineProcessor
        let sampleRate = 48_000
        let frameCount = 4_096

        var left80 = [Double](repeating: 0.0, count: frameCount)
        var right80 = [Double](repeating: 0.0, count: frameCount)
        for n in 0..<frameCount {
            let s = 0.5 * sin(2.0 * Double.pi * 80.0 * Double(n) / Double(sampleRate))
            left80[n] = s
            right80[n] = s
        }
        left80.withUnsafeMutableBufferPointer { lBuf in
            right80.withUnsafeMutableBufferPointer { rBuf in
                processor.processPlanarDouble(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: frameCount,
                    sampleRate: sampleRate
                )
            }
        }
        let tailStart = frameCount / 2
        let rms80Out = sqrt(left80[tailStart...].reduce(0.0) { $0 + $1 * $1 } / Double(frameCount - tailStart))

        var left1k = [Double](repeating: 0.0, count: frameCount)
        var right1k = [Double](repeating: 0.0, count: frameCount)
        for n in 0..<frameCount {
            let s = 0.5 * sin(2.0 * Double.pi * 1_000.0 * Double(n) / Double(sampleRate))
            left1k[n] = s
            right1k[n] = s
        }
        left1k.withUnsafeMutableBufferPointer { lBuf in
            right1k.withUnsafeMutableBufferPointer { rBuf in
                processor.processPlanarDouble(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: frameCount,
                    sampleRate: sampleRate
                )
            }
        }
        let rms1kOut = sqrt(left1k[tailStart...].reduce(0.0) { $0 + $1 * $1 } / Double(frameCount - tailStart))

        XCTAssertLessThan(rms80Out, rms1kOut * 0.82, "80 Hz room mode should be significantly attenuated compared to 1 kHz reference")
    }

    func testWelchFFTAnalyzePCMMonoSamplesDetectsResonance() throws {
        let roomService = RoomAcousticService(userDefaults: defaultsA, isIsolatedInstance: true)
        let sampleRate = 48_000.0
        let totalSamples = 96_000 // 2 seconds at 48 kHz

        // Generate deterministic pink-weighted noise + strong 125 Hz room mode peak
        var samples = [Float](repeating: 0.0, count: totalSamples)
        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        var b0 = 0.0, b1 = 0.0, b2 = 0.0
        for i in 0..<totalSamples {
            rng ^= rng >> 12
            rng ^= rng << 25
            rng ^= rng >> 27
            let u = Double((rng &* 0x2545_F491_4F6C_DD1D) >> 11) * (1.0 / 9_007_199_254_740_992.0)
            let white = u * 2.0 - 1.0
            b0 = 0.99765 * b0 + white * 0.0990460
            b1 = 0.96300 * b1 + white * 0.2965164
            b2 = 0.57000 * b2 + white * 1.0526913
            let pink = (b0 + b1 + b2 + white * 0.1848) * 0.04
            let mode125 = 0.18 * sin(2.0 * Double.pi * 125.0 * Double(i) / sampleRate)
            samples[i] = Float(pink + mode125)
        }

        let profile = try roomService.analyzePCMMonoSamples(
            samples,
            sampleRate: sampleRate,
            profileName: "Замер iPhone 16 Pro",
            deviceName: "iPhone 16 Pro",
            applyMEMSMicCompensation: true,
            autoSaveAndEnable: true
        )

        XCTAssertEqual(profile.measuredResponseDB.count, 31)
        let cutNear125 = profile.eqBands.contains {
            $0.frequencyHz >= 95.0 && $0.frequencyHz <= 165.0 && $0.gainDB < -2.0
        }
        XCTAssertTrue(cutNear125, "Welch vDSP FFT analyzer should detect and cut the 125 Hz resonant peak")
    }

    func testCloudTwoWaySyncForRoomAcousticProfilesAndTombstones() throws {
        let cloudFileURL = tempDir
            .appendingPathComponent("CloudRoomSync", isDirectory: true)
            .appendingPathComponent(CloudSettingsSyncService.cloudFileName, isDirectory: false)

        let dspA = DSPPresetManager(loadFromDefaults: false)
        let scA = AppleSoundCheckService(customCacheFileURL: tempDir.appendingPathComponent("sc_ra.json"))
        let specA = SpectralIntegrityAnalyzer(customCacheFileURL: tempDir.appendingPathComponent("spec_ra.json"))
        let roomA = RoomAcousticService(userDefaults: defaultsA, isIsolatedInstance: true)

        let dspB = DSPPresetManager(loadFromDefaults: false)
        let scB = AppleSoundCheckService(customCacheFileURL: tempDir.appendingPathComponent("sc_rb.json"))
        let specB = SpectralIntegrityAnalyzer(customCacheFileURL: tempDir.appendingPathComponent("spec_rb.json"))
        let roomB = RoomAcousticService(userDefaults: defaultsB, isIsolatedInstance: true)

        var bands = [Double](repeating: 0.0, count: 31)
        bands[6] = 8.5
        let createdOnA = try XCTUnwrap(
            roomA.createProfileFromThirdOctaveBands(
                rawBandsDB: bands,
                profileName: "Кабинет KEF",
                deviceName: "iPhone",
                autoSaveAndEnable: true
            )
        )

        // 1. Sync Mac A -> Cloud
        let sumA1 = try CloudSettingsSyncService.performTwoWaySync(
            fileURL: cloudFileURL,
            dspManager: dspA,
            soundCheckService: scA,
            spectralAnalyzer: specA,
            normPolicyProvider: { nil },
            normPolicyMerger: { _ in false },
            roomService: roomA
        )
        XCTAssertTrue(sumA1.wroteRemoteUpdate)
        XCTAssertEqual(sumA1.totalSyncedRoomProfiles, 1)

        // 2. Sync Cloud -> Mac B
        let sumB1 = try CloudSettingsSyncService.performTwoWaySync(
            fileURL: cloudFileURL,
            dspManager: dspB,
            soundCheckService: scB,
            spectralAnalyzer: specB,
            normPolicyProvider: { nil },
            normPolicyMerger: { _ in false },
            roomService: roomB
        )
        XCTAssertTrue(sumB1.roomProfilesChanged)
        XCTAssertFalse(sumB1.wroteRemoteUpdate)
        XCTAssertEqual(roomB.allProfiles().count, 1)
        XCTAssertEqual(roomB.activeProfile?.id, createdOnA.id)
        XCTAssertEqual(roomB.activeProfile?.name, "Кабинет KEF")
        XCTAssertTrue(roomB.isCorrectionEnabled)

        // 3. Delete profile on Mac B and sync tombstone back to Mac A
        XCTAssertTrue(roomB.deleteProfile(id: createdOnA.id))
        let sumB2 = try CloudSettingsSyncService.performTwoWaySync(
            fileURL: cloudFileURL,
            dspManager: dspB,
            soundCheckService: scB,
            spectralAnalyzer: specB,
            normPolicyProvider: { nil },
            normPolicyMerger: { _ in false },
            roomService: roomB
        )
        XCTAssertTrue(sumB2.wroteRemoteUpdate)
        XCTAssertEqual(sumB2.totalSyncedRoomProfiles, 0)

        let sumA2 = try CloudSettingsSyncService.performTwoWaySync(
            fileURL: cloudFileURL,
            dspManager: dspA,
            soundCheckService: scA,
            spectralAnalyzer: specA,
            normPolicyProvider: { nil },
            normPolicyMerger: { _ in false },
            roomService: roomA
        )
        XCTAssertTrue(sumA2.roomProfilesChanged)
        XCTAssertTrue(roomA.allProfiles().isEmpty)
        XCTAssertFalse(sumA2.wroteRemoteUpdate)
    }

    func testPerDeviceRoomMeasurementPermission() {
        let manager = ClientDeviceManager.shared
        let connId = UUID()
        let headlessConnId = UUID()
        let testDeviceId = "test-room-perm-\(UUID().uuidString.lowercased())"

        defer {
            manager.unregisterConnection(connectionId: connId)
            manager.removeDevice(deviceId: testDeviceId)
        }

        // Unbound headless connections remain allowed
        XCTAssertTrue(manager.canConnectionMeasureRoom(connectionId: headlessConnId))

        let record = manager.registerConnection(
            connectionId: connId,
            deviceId: testDeviceId,
            deviceName: "iPad Air Гостевой",
            deviceType: "tablet",
            preferredLockScreen: false,
            remoteIP: "192.168.1.120"
        )
        XCTAssertFalse(record.isAuthorized)
        XCTAssertTrue(record.allowRoomMeasurement)
        XCTAssertEqual(record.dictionary["allow_room_measurement"] as? Bool, true)
        // While pending authorization on Mac, room measurement must be blocked
        XCTAssertFalse(manager.canConnectionMeasureRoom(connectionId: connId))
        XCTAssertFalse(manager.canDeviceMeasureRoom(deviceId: testDeviceId))

        // Authorize device on Mac -> room measurement becomes allowed by default
        manager.setAuthorized(deviceId: testDeviceId, authorized: true)
        XCTAssertTrue(manager.canConnectionMeasureRoom(connectionId: connId))
        XCTAssertTrue(manager.canDeviceMeasureRoom(deviceId: testDeviceId))

        manager.setAllowRoomMeasurement(deviceId: testDeviceId, enabled: false)
        XCTAssertFalse(manager.canConnectionMeasureRoom(connectionId: connId))
        XCTAssertFalse(manager.canDeviceMeasureRoom(deviceId: testDeviceId))
        XCTAssertEqual(manager.getDevice(deviceId: testDeviceId)?.allowRoomMeasurement, false)

        manager.setAllowRoomMeasurement(deviceId: testDeviceId, enabled: true)
        XCTAssertTrue(manager.canConnectionMeasureRoom(connectionId: connId))
        XCTAssertTrue(manager.canDeviceMeasureRoom(deviceId: testDeviceId))
    }

    func testLocalPassthroughMutesMusicInstantlyDuringPinkNoiseAndRestoresTransportOnStop() {
        @objc final class RoomTestMockMusicApp: NSObject, MusicApplicationProtocol {
            var playerState: MusicEPlS = .playing
            var playerPosition: Double = 14.0
            var soundVolume: Int = 100
            var shuffleEnabled: Bool = false
            var songRepeat: MusicERpt = .off
            var currentTrack: SBObject? { nil }
            var currentPlaylist: SBObject? { nil }
            func playlists() -> SBElementArray { SBElementArray() }
            func tracks() -> SBElementArray { SBElementArray() }
            func playpause() { playerState = (playerState == .playing) ? .paused : .playing }
            func playOnce(_ once: Bool) { playerState = .playing }
            func pause() { playerState = .paused }
            func stop() { playerState = .stopped }
            func nextTrack() {}
            func previousTrack() {}
            func backTrack() {}
        }

        let roomService = RoomAcousticService(userDefaults: defaultsA, isIsolatedInstance: true)
        var measured = [Double](repeating: 0.0, count: RoomAcousticService.isoThirdOctaveBandsHz.count)
        measured[5] = 8.0 // 63 Hz standing mode
        _ = roomService.createProfileFromThirdOctaveBands(
            rawBandsDB: measured,
            profileName: "Local Passthrough Mute Test",
            deviceName: "iPhone 16 Pro",
            applyMEMSMicCompensation: false,
            autoSaveAndEnable: true
        )

        let sr = 96_000
        roomService.setSimulatedLocalPassthroughActiveForTesting(true, initialSampleRateHz: Double(sr))
        defer {
            roomService.stopTestSignal()
            roomService.setSimulatedLocalPassthroughActiveForTesting(false)
        }

        let blockFrames = 512
        var inL = [Float](repeating: 0.0, count: blockFrames)
        var inR = [Float](repeating: 0.0, count: blockFrames)
        for i in 0..<blockFrames {
            let s = Float(0.6 * sin(2.0 * Double.pi * 440.0 * Double(i) / Double(sr)))
            inL[i] = s
            inR[i] = s
        }
        var outL = [Float](repeating: -1.0, count: blockFrames)
        var outR = [Float](repeating: -1.0, count: blockFrames)

        // 1. Normal music playback through Local Passthrough Pre-DSP (warm past 12 ms startup fade)
        for _ in 0..<4 {
            inL.withUnsafeBufferPointer { lIn in
                inR.withUnsafeBufferPointer { rIn in
                    roomService.feedLocalPassthroughPlanarFloat32(
                        left: lIn.baseAddress!,
                        right: rIn.baseAddress!,
                        frames: blockFrames,
                        sampleRate: sr
                    )
                }
            }
            outL.withUnsafeMutableBufferPointer { lOut in
                outR.withUnsafeMutableBufferPointer { rOut in
                    roomService.renderLocalPassthroughFramesForTesting(
                        leftOut: lOut.baseAddress!,
                        rightOut: rOut.baseAddress!,
                        frames: blockFrames
                    )
                }
            }
        }
        let activeMusicPeak = outL.map { abs($0) }.max() ?? 0.0
        XCTAssertGreaterThan(activeMusicPeak, 0.25, "Local Passthrough EQ should output active music before Pink Noise starts")

        // 2. Start Pink Noise while feeding loud music into Local Passthrough ring -> output MUST be 100% digital silence (zero music bleed!)
        roomService.startTestSignal(durationSeconds: 10.0)
        XCTAssertTrue(roomService.isTestSignalPlaying)
        for _ in 0..<3 {
            inL.withUnsafeBufferPointer { lIn in
                inR.withUnsafeBufferPointer { rIn in
                    roomService.feedLocalPassthroughPlanarFloat32(
                        left: lIn.baseAddress!,
                        right: rIn.baseAddress!,
                        frames: blockFrames,
                        sampleRate: sr
                    )
                }
            }
            outL.withUnsafeMutableBufferPointer { lOut in
                outR.withUnsafeMutableBufferPointer { rOut in
                    roomService.renderLocalPassthroughFramesForTesting(
                        leftOut: lOut.baseAddress!,
                        rightOut: rOut.baseAddress!,
                        frames: blockFrames
                    )
                }
            }
            let bleedPeakL = outL.map { abs($0) }.max() ?? 1.0
            let bleedPeakR = outR.map { abs($0) }.max() ?? 1.0
            XCTAssertEqual(bleedPeakL, 0.0, "Local Passthrough must output 0.0 silence (zero music bleed) while Pink Noise is active")
            XCTAssertEqual(bleedPeakR, 0.0, "Local Passthrough must output 0.0 silence (zero music bleed) while Pink Noise is active")
        }

        // 3. Stop Pink Noise -> music returns smoothly via armed 12 ms fade-in (sample 0 starts at 0.0, then ramps up cleanly)
        roomService.stopTestSignal()
        XCTAssertFalse(roomService.isTestSignalPlaying)
        inL.withUnsafeBufferPointer { lIn in
            inR.withUnsafeBufferPointer { rIn in
                roomService.feedLocalPassthroughPlanarFloat32(
                    left: lIn.baseAddress!,
                    right: rIn.baseAddress!,
                    frames: blockFrames,
                    sampleRate: sr
                )
            }
        }
        outL.withUnsafeMutableBufferPointer { lOut in
            outR.withUnsafeMutableBufferPointer { rOut in
                roomService.renderLocalPassthroughFramesForTesting(
                    leftOut: lOut.baseAddress!,
                    rightOut: rOut.baseAddress!,
                    frames: blockFrames
                )
            }
        }
        XCTAssertLessThan(abs(outL[0]), 1.0e-5, "First sample after Pink Noise stop must start from 0.0 fade-in without step click")
        let tailMusicPeak = outL.suffix(128).map { abs($0) }.max() ?? 0.0
        XCTAssertGreaterThan(tailMusicPeak, 0.08, "Music must smoothly ramp back in after Pink Noise stops")

        // 4. Verify Music.app pause-on-start and automatic resume-on-stop handshake (and non-resume when already paused)
        let prevMock = MusicAppProvider.shared.mockMusicAppForTesting
        let prevUserPaused = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused }
        let mockApp = RoomTestMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        defer {
            MusicAppProvider.shared.mockMusicAppForTesting = prevMock
            PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused = prevUserPaused }
        }

        // Case A: Music.app WAS playing -> pauses during Pink Noise, resumes automatically on stop
        mockApp.playerState = .playing
        PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused = false }
        roomService.startTestSignal(durationSeconds: 10.0)
        let genA = roomService.lock.withLock { roomService.testSignalSessionGeneration }
        roomService.pauseActiveMusicForTestSignalIfNeeded(sessionGeneration: genA)
        XCTAssertTrue(roomService.lock.withLock { roomService.pausedMusicForTestSignal })
        XCTAssertTrue(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused })
        roomService.stopTestSignal()
        roomService.restoreTransportAfterTestSignalStop(shouldResumeMusic: true)
        XCTAssertFalse(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused })

        // Case B: Music.app was ALREADY paused -> stays paused after Pink Noise stops
        mockApp.playerState = .paused
        PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused = true }
        roomService.startTestSignal(durationSeconds: 10.0)
        let genB = roomService.lock.withLock { roomService.testSignalSessionGeneration }
        roomService.pauseActiveMusicForTestSignalIfNeeded(sessionGeneration: genB)
        XCTAssertFalse(roomService.lock.withLock { roomService.pausedMusicForTestSignal })
        roomService.stopTestSignal()
        roomService.restoreTransportAfterTestSignalStop(shouldResumeMusic: false)
        XCTAssertTrue(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused })
    }

    func testPWANeverUsesCameraCaptureAttributeAndMobileSignalPathModalIsFullWidth() throws {
        let html = WebUIContent.indexHTML
        XCTAssertTrue(html.contains("id=\"room-mic-source-select\""))
        XCTAssertTrue(html.contains("id=\"btn-toggle-pink-noise\""))
        XCTAssertTrue(html.contains("id=\"room-mic-file-input\""))
        XCTAssertFalse(
            html.contains("id=\"room-mic-file-input\" accept=\"audio/*\" capture"),
            "File input must NEVER carry `capture` attribute (which launches iOS Photo Camera instead of audio recording)"
        )

        let cssURL = WebSocketServer.compileTimeSourceWebDirectory.appendingPathComponent("style.css")
        let css = try String(contentsOf: cssURL, encoding: .utf8)
        XCTAssertTrue(css.contains("#quality-modal.modal-backdrop"))
        XCTAssertTrue(css.contains("min-width: 100% !important"))

        // Verify 4096-pt live preview curve & CoreAudio microphone filter
        var win4096L = [Float](repeating: 0.0, count: 4096)
        var win4096R = [Float](repeating: 0.0, count: 4096)
        win4096L.withUnsafeMutableBufferPointer { lBuf in
            win4096R.withUnsafeMutableBufferPointer { rBuf in
                RoomAcousticService.shared.fillPinkNoiseStereoFloat32(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: 4096
                )
            }
        }
        let preview = RoomAcousticService.computeLivePreviewRelativeCurveDB(
            window4096: win4096L,
            sampleRate: 48_000.0,
            applyMEMSCompensation: true
        )
        XCTAssertEqual(preview?.count, RoomAcousticService.isoThirdOctaveBandsHz.count)

        let mics = RoomAcousticService.shared.listCoreAudioInputMicrophones()
        XCTAssertFalse(mics.contains(where: { $0.uid == AMRHiResBridgeManager.bridgeDeviceUID || $0.uid.contains("AMR-Tap-Aggregate") }))
    }

    func testContinuityMicrophoneDetectionAndWebSocketDisconnectImmunity() {
        XCTAssertTrue(RoomAcousticService.isContinuityIOSMicrophone(name: "Микрофон (iPhone (Кирилл))", uid: "CC88-1122-AppleContinuity"))
        XCTAssertTrue(RoomAcousticService.isContinuityIOSMicrophone(name: "iPad Pro Microphone", uid: "BuiltInMic-iPad"))
        XCTAssertFalse(RoomAcousticService.isContinuityIOSMicrophone(name: "Микрофон MacBook Air", uid: "BuiltInMicrophoneDevice"))
        XCTAssertFalse(RoomAcousticService.isContinuityIOSMicrophone(name: "UMIK-1 Gain: 18dB", uid: "AppleUSBAudioEngine:miniDSP:UMIK-1"))

        let roomService = RoomAcousticService(userDefaults: defaultsA, isIsolatedInstance: true)
        let dummyContinuitySession = MacMicrophoneCaptureSession(
            deviceID: 999,
            deviceUID: "AppleContinuity-iPhone",
            deviceName: "Микрофон (iPhone (Кирилл))",
            sampleRate: 48_000.0,
            channelCount: 1,
            applyMEMSCompensation: true,
            maxDurationSeconds: 10.0
        )
        let clientID = UUID()
        roomService.lock.withLock {
            roomService.activeMacMicSession = dummyContinuitySession
            roomService.latestServerMeasurementProgress = [
                "is_measuring": true,
                "progress": 42,
                "mic_name": "Микрофон (iPhone (Кирилл))"
            ]
        }
        defer {
            roomService.cancelServerMicrophoneMeasurement(stopNoiseToo: true)
        }

        // Even if initiatingClientID was bound, an active Continuity / Mac mic session MUST NOT abort when iOS suspends Safari's WebSocket!
        roomService.startTestSignal(durationSeconds: 20.0, initiatingClientID: clientID)
        XCTAssertTrue(roomService.isTestSignalPlaying)
        XCTAssertEqual(roomService.currentServerMeasurementProgressSnapshot()?["progress"] as? Int, 42)

        roomService.stopTestSignalIfInitiatedBy(clientID: clientID)
        XCTAssertTrue(
            roomService.isTestSignalPlaying,
            "Continuity iOS WebSocket suspension must NEVER stop calibrated Pink Noise while server microphone capture is active"
        )
        XCTAssertNotNil(roomService.lock.withLock { roomService.activeMacMicSession })

        roomService.cancelServerMicrophoneMeasurement(stopNoiseToo: true)
        XCTAssertFalse(roomService.isTestSignalPlaying)
        XCTAssertNil(roomService.currentServerMeasurementProgressSnapshot())
    }

    func testFullSixSecondRawFloat32PCMStreamAndHTTPPCMUploadDetectRoomMode() throws {
        let roomService = RoomAcousticService(userDefaults: defaultsA, isIsolatedInstance: true)
        defer {
            roomService.stopTestSignal()
        }

        let sampleRate = 48_000.0
        let totalSamples = Int(sampleRate * 6.0) // Full 6.0s = 288,000 raw Float32 samples
        var left = [Float](repeating: 0.0, count: totalSamples)
        var right = [Float](repeating: 0.0, count: totalSamples)
        left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                roomService.fillPinkNoiseStereoFloat32(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frameCount: totalSamples
                )
            }
        }

        // Inject a realistic +9 dB room standing-wave resonance at 80 Hz (Q = 3.0)
        let roomModeBand = RoomEQBand(frequencyHz: 80.0, gainDB: 9.0, q: 3.0, filterType: "peaking")
        let bq = RoomBiquadCoefficients.makeRBJ(band: roomModeBand, sampleRate: sampleRate)
        var z1 = 0.0
        var z2 = 0.0
        var shapedMono = [Float](repeating: 0.0, count: totalSamples)
        for i in 0..<totalSamples {
            let x = Double(left[i])
            let y = bq.b0 * x + z1
            z1 = bq.b1 * x - bq.a1 * y + z2
            z2 = bq.b2 * x - bq.a2 * y
            shapedMono[i] = Float(y)
        }

        let streamID = UUID().uuidString.lowercased()
        let disconnectedClientID = UUID()
        roomService.beginPWARoomPCMStream(
            streamID: streamID,
            sampleRate: sampleRate,
            profileName: "Room Stream 6s",
            deviceName: "Mac Localhost PWA",
            applyMEMSCompensation: true,
            durationSeconds: 40.0
        )
        XCTAssertTrue(roomService.isTestSignalPlaying)

        roomService.stopTestSignalIfInitiatedBy(clientID: disconnectedClientID)
        XCTAssertTrue(roomService.isTestSignalPlaying)

        let batchSize = 16_384
        var offset = 0
        var lastCount = 0
        while offset < totalSamples {
            let end = min(totalSamples, offset + batchSize)
            var chunkData = Data(capacity: (end - offset) * 4)
            for idx in offset..<end {
                var leBits = shapedMono[idx].bitPattern.littleEndian
                withUnsafeBytes(of: &leBits) { chunkData.append(contentsOf: $0) }
            }
            let updated = roomService.appendPWARoomPCMStreamChunk(streamID: streamID, rawFloat32LittleEndian: chunkData)
            XCTAssertNotNil(updated)
            lastCount = updated?.totalSamples ?? 0
            offset = end
        }
        XCTAssertEqual(lastCount, totalSamples)

        let profile = try roomService.finalizePWARoomPCMStream(
            streamID: streamID,
            expectedSamples: totalSamples
        )
        XCTAssertFalse(roomService.isTestSignalPlaying)
        XCTAssertEqual(profile.name, "Room Stream 6s")
        XCTAssertTrue(roomService.isCorrectionEnabled)
        XCTAssertTrue(
            profile.eqBands.contains(where: { $0.frequencyHz >= 55.0 && $0.frequencyHz <= 115.0 && $0.gainDB <= -2.5 }),
            "4096-pt Welch vDSP analyzer over 6.0s PCM must synthesize an attenuating PEQ cut at the 80 Hz room mode"
        )

        // Verify HTTP `POST /api/room-measurement/pcm` over standard HTTP listener (no HTTPS!)
        let server = WebSocketServer.shared
        let prevRunning = server.isRunning
        let prevPort = server.port
        let httpPort = Int.random(in: 24_100...24_600)
        guard server.start(port: httpPort) else { return }
        defer {
            server.stop()
            if prevRunning {
                _ = server.start(port: prevPort)
            }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))

        let shortSamples = 96_000
        var bodyBytes = Data(capacity: shortSamples * 4)
        for v in shapedMono.prefix(shortSamples) {
            var le = v.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { bodyBytes.append(contentsOf: $0) }
        }

        let prevProfiles = RoomAcousticService.shared.allProfiles()
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(httpPort)/api/room-measurement/pcm?sample_rate=48000&mems=1&name=HTTP_PCM_E2E")!)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(ClientDeviceManager.shared.localAPIToken)", forHTTPHeaderField: "Authorization")
        req.setValue("http://127.0.0.1:\(httpPort)", forHTTPHeaderField: "Origin")
        req.httpBody = bodyBytes

        let postExp = expectation(description: "HTTP raw PCM POST")
        var postStatus = 0
        var createdProfileID: String?
        URLSession.shared.dataTask(with: req) { data, resp, err in
            XCTAssertNil(err)
            postStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let created = json["created_profile"] as? [String: Any] {
                createdProfileID = created["id"] as? String
            }
            postExp.fulfill()
        }.resume()
        wait(for: [postExp], timeout: 6.0)

        if let cid = createdProfileID, !prevProfiles.contains(where: { $0.id == cid }) {
            _ = RoomAcousticService.shared.deleteProfile(id: cid)
        }
        XCTAssertEqual(postStatus, 200)
        XCTAssertNotNil(createdProfileID)
    }
}
