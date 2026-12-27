//
//  BitPerfectLogMonitorFullTests.swift
//  AMRMacTests
//

import CAtomicPrimitives
import CoreAudio
import ScriptingBridge
import XCTest
@testable import AMRMac

private final class MockClockLockMusicApp: NSObject, MusicApplicationProtocol {
    var playerState: MusicEPlS = .playing
    var playerPosition: Double = 0.02
    var soundVolume: Int {
        get { eventLock.withLock { trackedSoundVolume } }
        set {
            eventLock.withLock {
                trackedSoundVolume = newValue
                eventLog.append("volume:\(newValue)")
            }
        }
    }
    var shuffleEnabled: Bool = false
    var songRepeat: MusicERpt = .off
    var currentTrack: SBObject? = nil
    var currentPlaylist: SBObject? = nil
    var pauseCallCount: Int = 0
    var playpauseCallCount: Int = 0
    var eventLog: [String] = []
    private let eventLock = NSLock()
    private var trackedSoundVolume: Int = 100

    func recordEvent(_ event: String) {
        eventLock.withLock { eventLog.append(event) }
    }
    func recordedEvents() -> [String] {
        eventLock.withLock { eventLog }
    }

    func playlists() -> SBElementArray { SBElementArray() }
    func tracks() -> SBElementArray { SBElementArray() }
    func playpause() {
        playpauseCallCount += 1
        playerState = (playerState == .playing) ? .paused : .playing
        recordEvent("playpause")
    }
    func playOnce(_ once: Bool) { playerState = .playing }
    func pause() {
        pauseCallCount += 1
        playerState = .paused
        recordEvent("pause")
    }
    func nextTrack() {}
    func previousTrack() {}
    func backTrack() {}
}

final class BitPerfectLogMonitorFullTests: XCTestCase {

    override func setUp() {
        super.setUp()
        BitPerfectLogMonitor.shared.onFormatChanged = nil
        BitPerfectLogMonitor.shared.resetTrackStateSyncForTesting()
    }

    override func tearDown() {
        BitPerfectLogMonitor.shared.onFormatChanged = nil
        BitPerfectLogMonitor.shared.onSmartTransitionScheduleDetected = nil
        BitPerfectLogMonitor.shared.onSmartTransitionBegan = nil
        BitPerfectLogMonitor.shared.simulateLiveLogStreamAttachedForTesting = false
        BitPerfectLogMonitor.shared.gaplessContinuationHealDelayForTesting = nil
        BitPerfectLogMonitor.shared.resetTrackStateSyncForTesting()
        super.tearDown()
    }

    func testReportLocalTrackFormatStandardAndHiRes() {
        let monitor = BitPerfectLogMonitor.shared

        // Reset track state first
        monitor.resetTrackState()

        let expectation1 = expectation(description: "Report 44.1kHz standard format")
        monitor.onFormatChanged = { rate, depth, desc in
            XCTAssertEqual(rate, 44100.0)
            XCTAssertEqual(depth, 16)
            XCTAssertTrue(desc.contains("44.1 кГц"))
            expectation1.fulfill()
        }

        monitor.reportLocalTrackFormat(sampleRate: 44100.0, bitDepth: 16)
        wait(for: [expectation1], timeout: 2.0)

        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)

        // Reset and test Hi-Res (96kHz)
        monitor.resetTrackState()
        let expectation2 = expectation(description: "Report 96kHz Hi-Res format")
        monitor.onFormatChanged = { rate, depth, desc in
            XCTAssertEqual(rate, 96000.0)
            XCTAssertEqual(depth, 24)
            XCTAssertTrue(desc.contains("96 кГц"))
            XCTAssertTrue(desc.contains("Hi-Res Lossless"))
            expectation2.fulfill()
        }

        monitor.reportLocalTrackFormat(sampleRate: 96000.0, bitDepth: 24)
        wait(for: [expectation2], timeout: 2.0)

        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
    }

    func testReportLocalTrackFormatDoesNotOverrideWhenLocked() {
        let monitor = BitPerfectLogMonitor.shared
        monitor.resetTrackState()

        let expFirst = expectation(description: "Initial lock")
        monitor.onFormatChanged = { _, _, _ in
            expFirst.fulfill()
        }
        monitor.reportLocalTrackFormat(sampleRate: 48000.0, bitDepth: 24)
        wait(for: [expFirst], timeout: 2.0)

        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)

        // Subsequent call while locked should be ignored
        var wasCalledAgain = false
        monitor.onFormatChanged = { _, _, _ in
            wasCalledAgain = true
        }

        monitor.reportLocalTrackFormat(sampleRate: 192000.0, bitDepth: 24)

        let expWait = expectation(description: "Wait check")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            expWait.fulfill()
        }
        wait(for: [expWait], timeout: 1.0)

        XCTAssertFalse(wasCalledAgain, "Report must be ignored when format is locked for current track")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
    }

    func testFormatQualityStringAllStandardRates() {
        let monitor = BitPerfectLogMonitor.shared

        let q44 = monitor.formatQualityString(rate: 44100.0, bitDepth: 16)
        XCTAssertEqual(q44, "44.1 кГц (Lossless 16-бит)")

        let q48 = monitor.formatQualityString(rate: 48000.0, bitDepth: 24)
        XCTAssertEqual(q48, "48 кГц (Lossless 24-бит)")

        let q88 = monitor.formatQualityString(rate: 88200.0, bitDepth: 24)
        XCTAssertEqual(q88, "88.2 кГц (Hi-Res Lossless 24-бит)")

        let q96 = monitor.formatQualityString(rate: 96000.0, bitDepth: 24)
        XCTAssertEqual(q96, "96 кГц (Hi-Res Lossless 24-бит)")

        let q176 = monitor.formatQualityString(rate: 176400.0, bitDepth: 24)
        XCTAssertEqual(q176, "176.4 кГц (Hi-Res Lossless 24-бит)")

        let q192 = monitor.formatQualityString(rate: 192000.0, bitDepth: 24)
        XCTAssertEqual(q192, "192 кГц (Hi-Res Lossless 24-бит)")

        let q384 = monitor.formatQualityString(rate: 384000.0, bitDepth: 32)
        XCTAssertEqual(q384, "384 кГц (Hi-Res Lossless 32-бит)")

        let q768 = monitor.formatQualityString(rate: 768000.0, bitDepth: 32)
        XCTAssertEqual(q768, "768 кГц (Hi-Res Lossless 32-бит)")
    }

    func testNormalizeRateEdgeCases() {
        let monitor = BitPerfectLogMonitor.shared

        // Negative rates
        XCTAssertNil(monitor.normalizeRate(-100.0))
        // Zero rate
        XCTAssertNil(monitor.normalizeRate(0.0))

        // Snapping within 300 Hz
        XCTAssertEqual(monitor.normalizeRate(44200.0), 44100.0)
        XCTAssertEqual(monitor.normalizeRate(43900.0), 44100.0)
        XCTAssertEqual(monitor.normalizeRate(96200.0), 96000.0)
        XCTAssertEqual(monitor.normalizeRate(191850.0), 192000.0)

        // Non-standard rate outside 300 Hz snap threshold is preserved
        let customRate = monitor.normalizeRate(50000.0)
        XCTAssertEqual(customRate, 50000.0)
    }

    func testBitPerfectMonitorEnabledByDefault() {
        let monitor = BitPerfectLogMonitor.shared
        XCTAssertTrue(monitor.isEnabled)
    }

    func testResetTrackStateWithPreInspectedFormat() {
        let monitor = BitPerfectLogMonitor.shared
        let exp = expectation(description: "Queue sync")
        monitor.resetTrackState(expectedSampleRate: 48000.0, expectedBitDepth: 24)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
            XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
            XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.0)
    }

    func testThreshold48kHzIs24BitByDefault() {
        let monitor = BitPerfectLogMonitor.shared
        let exp = expectation(description: "Queue sync 48kHz default")
        monitor.resetTrackState(expectedSampleRate: 48000.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
            XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.0)
    }

    func testTrackFormatCaching() {
        let monitor = BitPerfectLogMonitor.shared
        monitor.cacheTrackFormat(artist: "Mrs. GREEN APPLE", title: "Inferno", sampleRate: 48000.0, bitDepth: 24)
        let cached = monitor.getCachedFormat(artist: "mrs. green apple", title: "inferno")
        XCTAssertNotNil(cached)
        XCTAssertEqual(cached?.sampleRate, 48000.0)
        XCTAssertEqual(cached?.bitDepth, 24)

        // Non-cached track
        XCTAssertNil(monitor.getCachedFormat(artist: "Unknown", title: "Nonexistent"))
    }

    func testStrictMidPlaybackFormatLockAndGaplessPrebufferIsolation() {
        let monitor = BitPerfectLogMonitor.shared

        // 1. Start Track A ("guano apes:open your eyes") -> ALAC decoder locks at 44.1 kHz / 16-bit
        monitor.resetTrackStateSyncForTesting(trackKey: "guano apes:open your eyes")
        XCTAssertFalse(monitor.isFormatLockedForCurrentTrack)

        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:251   Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // 2. 10 seconds before Track A ends, Music.app pre-buffers Track B at 96.0 kHz / 24-bit!
        // Strict Format Lock must NOT switch the DAC mid-track, and must buffer 96.0 kHz / 24-bit in pendingNextTrackFormat!
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:251   Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0, "Mid-playback prebuffer log must NOT switch active track sample rate")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16, "Mid-playback prebuffer log must NOT switch active track bit depth")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "CoreAudio setFormat must be called strictly once for Track A")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 96000.0)
        XCTAssertEqual(monitor.pendingNextTrackFormat?.bitDepth, 24)

        // 3. Track B physically starts -> resetTrackState consumes pendingNextTrackFormat and locks immediately to 96.0 kHz / 24-bit!
        monitor.resetTrackStateSyncForTesting(trackKey: "pianoprinceofanime:sketch")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertNil(monitor.pendingNextTrackFormat)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)
    }

    func testFalseResetTrackStateGuardOnSameTrackKey() {
        let monitor = BitPerfectLogMonitor.shared

        monitor.resetTrackStateSyncForTesting(trackKey: "guano apes:lords of the boards")
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:251   Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)

        // Intermediate playerInfo notification (pause/resume/artwork/favorite) arrives for the SAME track
        monitor.resetTrackStateSyncForTesting(trackKey: "Guano Apes:Lords of the Boards")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack, "Redundant resetTrackState for the same trackKey must NOT release format lock")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
    }

    func testZeroBitAnd16BitFigPlaybackReportIgnoredWhenLockedOn24Bit() {
        let monitor = BitPerfectLogMonitor.shared

        monitor.resetTrackStateSyncForTesting(trackKey: "pianoprinceofanime:sketch")
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:251   Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)

        // FigStreamPlayer emits 0-bit and 16-bit reports mid-playback
        monitor.processLogMessageForTesting("fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat qaac is decodable] [SampleRate 48000] [BitDepth 0]")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24, "0-bit FigPlaybackReport must never overwrite 24-bit lock")
        XCTAssertNil(monitor.pendingNextTrackFormat, "0-bit report while locked must not pollute pendingNextTrackFormat")

        monitor.processLogMessageForTesting("fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat alac is decodable] [SampleRate 48000] [BitDepth 16]")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24, "16-bit FigPlaybackReport must not downgrade 24-bit lock")
    }

    func testTwoTierZeroStallPollerLightweightPulseAndInvalidation() {
        let engine = PlayerStatusEngine.shared
        let meta = StaticTrackMetadata(
            dbId: 20180,
            name: "SKETCH (from \"My Hero Academia Season 6\")",
            artist: "PianoPrinceOfAnime",
            album: "SKETCH - Single",
            duration: 200.0,
            hasLoc: false,
            kind: "Аудиофайл Apple Music AAC",
            bitRate: 256,
            sampleRate: 44100,
            isFavorited: false,
            currentPlaylistName: "Очередь AMR",
            shuffle: false,
            repeatMode: "off",
            volume: 100
        )
        engine.seedStaticMetadataForTesting(meta)

        // 1. Normal playback progression uses Tier 1 Lightweight Pulse
        XCTAssertTrue(engine.shouldUseLightweightPulse(rawState: "playing", rawPosition: 15.0))
        XCTAssertTrue(engine.shouldUseLightweightPulse(rawState: "paused", rawPosition: 15.5))

        // 2. Transition to stopped state triggers Tier 2 Full Static Metadata refresh
        XCTAssertFalse(engine.shouldUseLightweightPulse(rawState: "stopped", rawPosition: 0.0))

        // 3. Explicit cache invalidation triggers Tier 2 Full Static Metadata refresh
        engine.seedStaticMetadataForTesting(meta)
        PlaybackStateStore.shared.invalidateStatusCache()
        XCTAssertFalse(engine.shouldUseLightweightPulse(rawState: "playing", rawPosition: 20.0))
    }

    func testSmartTransitionObservabilityAndPreOverlapCutoff() {
        let monitor = BitPerfectLogMonitor.shared
        monitor.resetTrackStateSyncForTesting(trackKey: "coldrain:vengeance")
        XCTAssertNil(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart })

        var capturedSchedule: Double?
        var beganCount = 0
        monitor.onSmartTransitionScheduleDetected = { sec in
            capturedSchedule = sec
        }
        monitor.onSmartTransitionBegan = {
            beganCount += 1
        }

        // 1. MediaPlaybackCore logs "Observe transition start: 236.0" 11s before Vengeance (238.534s) ends
        monitor.processLogMessageForTesting("Observe transition start: 236.0")
        XCTAssertEqual(capturedSchedule ?? 0.0, 236.0, accuracy: 0.001)
        XCTAssertEqual(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart } ?? 0.0, 236.0, accuracy: 0.001)

        // 2. Also parses overlapStartSourceTime even if the message contains ignored substrings like "itemoverlap" or "pts"
        monitor.processLogMessageForTesting("Transition controller itemoverlap pts did finish: <overlapStartSourceTime: 235.95; transitionEndSourceTime: 238.534>")
        XCTAssertEqual(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart } ?? 0.0, 235.95, accuracy: 0.001)

        // 3. Seeking before smartStart preserves the cutoff; seeking past smartStart clears it
        PlaybackStateStore.shared.setSeekTarget(position: 231.0)
        XCTAssertEqual(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart } ?? 0.0, 235.95, accuracy: 0.001)
        PlaybackStateStore.shared.setSeekTarget(position: 237.2)
        XCTAssertNil(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart })
        PlaybackStateStore.shared.clearSeekTarget()

        // 4. Immediate smartTransitionWillBegin / overlappedPlaybackWillBegin triggers callback without altering locked ALAC format,
        //    while /usr/bin/log's startup banner ("Filtering the log data using ...") is strictly ignored!
        monitor.processLogMessageForTesting(#"Filtering the log data using "(process == \"Music\") AND (composedMessage CONTAINS \"smartTransitionWillBegin\" OR composedMessage CONTAINS \"Observe transition start: 236.0\")""#)
        XCTAssertEqual(beganCount, 0, "log stream startup banner must never trigger smartTransitionBegan")
        XCTAssertNil(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart })

        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:251   Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        monitor.processLogMessageForTesting("PlaybackEngine smartTransitionWillBegin for itemoverlap")
        monitor.processLogMessageForTesting("PlaybackEngine overlappedPlaybackWillBegin")
        XCTAssertEqual(beganCount, 2)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)

        // 5. Track change clears scheduledSmartTransitionStart
        monitor.processLogMessageForTesting("Observe transition start: 236.0")
        XCTAssertNotNil(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart })
        monitor.resetTrackStateSyncForTesting(trackKey: "mindaryn:like flames")
        XCTAssertNil(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.scheduledSmartTransitionStart })
    }

    func testBitPerfectAutomaticallyDisablesAndRestoresMusicAppSmartTransitions() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        var simulatedMusicTransitionsEnabled: Bool? = true
        var writeHistory: [Bool] = []

        AppStorageProvider.shared.removeObject(forKey: "BitPerfectSavedMusicTransitionsEnabled")
        monitor.musicTransitionsPrefAccessorForTesting = (
            read: { simulatedMusicTransitionsEnabled },
            write: { newVal in
                simulatedMusicTransitionsEnabled = newVal
                writeHistory.append(newVal)
            }
        )
        defer {
            monitor.musicTransitionsPrefAccessorForTesting = nil
            AppStorageProvider.shared.removeObject(forKey: "BitPerfectSavedMusicTransitionsEnabled")
            monitor.isEnabled = prevEnabled
        }

        // 1. Turning Bit-Perfect ON when Music.app has Smart Transition ON -> disables it and remembers previous state
        monitor.isEnabled = true
        XCTAssertEqual(simulatedMusicTransitionsEnabled, false)
        XCTAssertEqual(writeHistory, [false])
        XCTAssertTrue(AppStorageProvider.shared.bool(forKey: "BitPerfectSavedMusicTransitionsEnabled"))

        // 2. Turning Bit-Perfect OFF -> restores Music.app Smart Transition back to ON
        monitor.isEnabled = false
        XCTAssertEqual(simulatedMusicTransitionsEnabled, true)
        XCTAssertEqual(writeHistory, [false, true])
        XCTAssertFalse(AppStorageProvider.shared.bool(forKey: "BitPerfectSavedMusicTransitionsEnabled"))

        // 3. When user ALREADY had Smart Transition OFF before enabling Bit-Perfect, turning Bit-Perfect OFF leaves it OFF
        simulatedMusicTransitionsEnabled = false
        writeHistory.removeAll()
        monitor.isEnabled = true
        XCTAssertEqual(simulatedMusicTransitionsEnabled, false)
        XCTAssertEqual(writeHistory, [])
        monitor.isEnabled = false
        XCTAssertEqual(simulatedMusicTransitionsEnabled, false)
        XCTAssertEqual(writeHistory, [])

        // 4. While Bit-Perfect is ON, if Music.app manually re-enables Smart Transition and logs overlapStartSourceTime,
        //    BitPerfectLogMonitor immediately forces TransitionsEnabled back to false!
        monitor.isEnabled = true
        simulatedMusicTransitionsEnabled = true
        writeHistory.removeAll()
        monitor.processLogMessageForTesting("[MediaPlaybackCore] overlapStartSourceTime: 166.51")
        XCTAssertEqual(simulatedMusicTransitionsEnabled, false)
        XCTAssertEqual(writeHistory, [false])
    }

    func testSameFormatGaplessPrebufferPreservesLosslessLockAcrossTrackTransition() {
        let monitor = BitPerfectLogMonitor.shared
        monitor.resetTrackStateSyncForTesting()

        // 1. Track 1 locks at 44.1 kHz / 16-bit ALAC
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:251   Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertTrue(monitor.currentIsLossless)

        // 2. Simulate 20s before EOF (elapsed > 5.0s): Music.app gaplessly pre-buffers Track 2, ALSO 44.1 kHz / 16-bit ALAC
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-140.0)
        }
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:251   Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet")
        XCTAssertNotNil(monitor.pendingNextTrackFormat, "Same-format gapless pre-buffer after 5s must be buffered for Track 2")

        // 3. At 0:00 of Track 2, resetTrackState applies the pre-buffered 44.1 kHz / 16-bit ALAC lock immediately (never drops to AAC!)
        monitor.resetTrackStateSyncForTesting(trackKey: "artist:track two")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
    }

    func testMetallicaSearchEditionsAndPrevNextTeardownDoNotCrossPoisonRates() {
        let monitor = BitPerfectLogMonitor.shared
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
        }
        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused = false
                PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
            }
        }

        // 1. Enter Sandman (Black Album Remastered, cid=1572046436) -> 44.1 kHz / 24-bit
        monitor.resetTrackStateSyncForTesting(trackKey: "metallica:enter sandman", catalogId: "1572046436")
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  44100 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.getCachedFormat(artist: "Metallica", title: "Enter Sandman", catalogId: "1572046436")?.sampleRate, 44100.0)

        // 2. Different search edition of "Enter Sandman" (e.g. cid=1999999999) must NOT collide with cid=1572046436!
        XCTAssertNil(monitor.getCachedFormat(artist: "Metallica", title: "Enter Sandman", catalogId: "1999999999"))

        // 3. User presses Next -> Fade to Black (cid=579149037, real 96.0 kHz / 24-bit):
        //    Dying Enter Sandman teardown log (44.1 kHz) BEFORE endExplicitTrackSwitch MUST be ignored!
        monitor.beginExplicitTrackSwitch()
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  44100 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertFalse(monitor.isFormatLockedForCurrentTrack, "Teardown log during queue staging must never lock")

        monitor.endExplicitTrackSwitch(trackKey: "metallica:fade to black", catalogId: "579149037")
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.getCachedFormat(artist: "Metallica", title: "Fade to Black", catalogId: "579149037")?.sampleRate, 96000.0)

        // 4. Self-healing PreInspectedTrackFormat: even if Nothing Else Matters (cid=1572046444) started with a stale 96.0 kHz prediction,
        //    live ACAppleLosslessDecoder (44.1 kHz / 24-bit) within 12s MUST override to 44.1 kHz and NEVER pollute pendingNextTrackFormat!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "metallica:nothing else matters",
            catalogId: "1572046444",
            expectedSampleRate: 96000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)

        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  44100 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0, "Live ACAppleLosslessDecoder must self-heal stale pre-inspected sample rate")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertNil(monitor.pendingNextTrackFormat, "Live current-track decoder must never be mistaken for next-track prebuffer")
        XCTAssertEqual(monitor.getCachedFormat(artist: "Metallica", title: "Nothing Else Matters", catalogId: "1572046444")?.sampleRate, 44100.0)

        // 5. Seeking within a track must NOT store post-seek decoder recreation as pendingNextTrackFormat
        PlaybackStateStore.shared.setSeekTarget(position: 45.0)
        PlaybackStateStore.shared.clearSeekTarget()
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  44100 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertNil(monitor.pendingNextTrackFormat, "Post-seek decoder flush must never pollute pendingNextTrackFormat")
    }

    func testNativeNextSkipAdoptsEarlyALACLockDuringLastSkipWindowAndNeverFallsBackToAAC() {
        let monitor = BitPerfectLogMonitor.shared
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.isActivelyStagingInBuffer = false
            PlaybackStateStore.shared.lastSkipTime = Date()
        }
        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastSkipTime = .distantPast
            }
        }

        // 1. Simulate native `nextTrack()`: unkeyed switch begins & ends, and `lastSkipTime` is fresh (< 2.5s -> `isTransitioningTrack == true`)
        monitor.queue.sync {
            monitor.isSuppressingTeardownLogs = true
            monitor.teardownSuppressStartedAt = Date()
        }
        monitor.resetTrackStateSyncForTesting(trackKey: nil)
        XCTAssertFalse(monitor.isFormatLockedForCurrentTrack)

        // 2. +70ms: Music.app starts gaplessly pre-buffered `zaq:minor piece` at 96.0 kHz / 24-bit BEFORE `playerInfo` arrives!
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   (0xa9dad2300) Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)

        // 3. +1.3s (still within `lastSkipTime < 2.5s`): `PlayerStatusEngine` and `WebSocketServer` both notify `'zaq:minor piece'`
        monitor.resetTrackStateSyncForTesting(trackKey: "zaq:minor piece")
        monitor.resetTrackStateSyncForTesting(trackKey: "zaq:minor piece")

        // Format lock MUST stay strictly at 96.0 kHz / 24-bit Lossless (never wiped, never scheduling AAC fallback), and cache `zaq:minor piece`!
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack, "Delayed track notification during lastSkipTime window must adopt 96 kHz lock, never release it")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(monitor.getCachedFormat(artist: "ZAQ", title: "Minor Piece")?.sampleRate, 96000.0)
        XCTAssertEqual(monitor.getCachedFormat(artist: "ZAQ", title: "Minor Piece")?.bitDepth, 24)
    }

    func testLocalizedArtistNotificationWithSameCatalogIdPreservesHiResLockInMixedQueue() {
        let monitor = BitPerfectLogMonitor.shared

        // 1. Custom/mixed queue arms English catalog track `wayne shorter:speak no evil` (cid=1440857120)
        monitor.endExplicitTrackSwitch(trackKey: "wayne shorter:speak no evil", catalogId: "1440857120")
        let expLock = expectation(description: "Queue sync after endExplicitTrackSwitch")
        monitor.queue.async { expLock.fulfill() }
        wait(for: [expLock], timeout: 1.0)

        // 2. Live ACAppleLosslessDecoder locks 96.0 kHz / 24-bit
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)

        // 3. Music.app emits localized Russian artist `уэйн шортер:speak no evil` for the SAME `catalogId` ("1440857120")
        monitor.resetTrackStateSyncForTesting(trackKey: "уэйн шортер:speak no evil", catalogId: "1440857120")

        // Must preserve 96.0 kHz / 24-bit lock without releasing or scheduling AAC fallback, and cache localized key too!
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(monitor.getCachedFormat(artist: "Уэйн Шортер", title: "Speak No Evil", catalogId: "1440857120")?.sampleRate, 96000.0)
    }

    func testDownloadedAppleMusicHLSTrackDoesNotOverrideAuthoritativeHiResLockWithLegacy44kHzMetadata() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        monitor.isEnabled = true
        defer { monitor.isEnabled = prevEnabled }

        // Downloaded Apple Music `.movpkg` track in Library: AppleScript reports `hasLoc = true`, `knd = "Медиафайл HLS"`,
        // and legacy catalog header `sRate = 44100`, `bRate = 256`, while `ACAppleLosslessDecoder` decodes 96.0 kHz / 24-bit ALAC!
        let sample = RawMusicAppStatusSample(
            rawState: "playing",
            rawPos: 12.0,
            vol: 100,
            dur: 245.0,
            tName: "Nefertiti (HLS Test)",
            tArtist: "Miles Davis Quintet",
            tAlbum: "Nefertiti",
            dbId: 424242,
            persistentId: "AABBCCDDEEFF0011",
            shuf: false,
            repMode: "off",
            hasLoc: true,
            curPlNameRaw: "Очередь AMR",
            knd: "Медиафайл HLS",
            bRate: 256,
            sRate: 44100,
            isFavorited: true
        )
        let queueTrack = TrackInfo(
            id: "1999888777",
            numericId: 424242,
            name: "Nefertiti (HLS Test)",
            artist: "Miles Davis Quintet",
            album: "Nefertiti",
            duration: 245.0,
            isLocal: true,
            catalogId: "1999888777"
        )

        // First status sample before ALACDecoder must NOT pre-lock 44.1 kHz / 16-bit on an Apple Music HLS `.movpkg`
        _ = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: sample,
            isRadio: false,
            stationName: nil,
            isCustom: true,
            customQueue: [queueTrack],
            customIndex: 0,
            customName: "Jazz Mix",
            storeRepMode: "off",
            origPl: nil
        )
        let exp1 = expectation(description: "Drain BitPerfectLogMonitor queue after initial HLS sample")
        monitor.queue.async { exp1.fulfill() }
        wait(for: [exp1], timeout: 1.0)
        XCTAssertFalse(monitor.isFormatLockedForCurrentTrack, "Apple Music HLS download must await real ALACDecoder instead of pre-locking legacy 44.1 kHz catalog header")

        // Live ACAppleLosslessDecoder locks 96.0 kHz / 24-bit
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)

        // Subsequent StatusBuilder assembly MUST surface 96000 Hz / 24-bit Hi-Res Lossless, never 44100 Hz / AAC!
        let status = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: sample,
            isRadio: false,
            stationName: nil,
            isCustom: true,
            customQueue: [queueTrack],
            customIndex: 0,
            customName: "Jazz Mix",
            storeRepMode: "off",
            origPl: nil
        )
        XCTAssertEqual(status.track?.sampleRate, 96000)
        XCTAssertEqual(status.track?.bitDepth, 24)
        XCTAssertEqual(status.audioQuality, "Hi-Res Lossless (ALAC 24-bit/96kHz)")
    }

    func testEarlyGaplessALACPrebufferAndNoMidTrackHardwareSwitchOrFalseAACFallback() {
        let monitor = BitPerfectLogMonitor.shared

        // 1. Track 1 locks at 48.0 kHz / 24-bit ALAC; simulate playback at pos=40s of a 220s track (180s before EOF — far earlier than 55s!)
        monitor.resetTrackStateSyncForTesting(trackKey: "artist:previous 48k track")
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
            PlaybackStateStore.shared.lastKnownPosition = 40.0
            let dummyStatus = PlayerStatus(
                playerState: "playing",
                position: 40.0,
                duration: 220.0,
                volume: 100,
                shuffle: false,
                repeatMode: "off",
                playlist: "AutoPlay",
                isRadio: false,
                audioQuality: "Lossless (ALAC 24-bit/48kHz)",
                track: TrackInfo(id: "1", name: "Previous 48k Track", artist: "Artist", album: "Album", duration: 220.0, isLocal: false)
            )
            PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), dummyStatus)
        }
        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayerStatusCache = nil
                PlaybackStateStore.shared.lastKnownPosition = 0.0
            }
        }

        // Music.app gaplessly pre-buffers `keina suda:veil` (44.1 kHz / 16-bit ALAC) 180s before Track 1 ends!
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-40.0)
        }
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0, "Active 48 kHz track must stay untouched during early prebuffer")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 44100.0, "Early ALAC prebuffer >55s before EOF must NOT be discarded")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.bitDepth, 16)

        // 2. At 0:00 of `keina suda:veil`, pre-buffered 44.1 kHz / 16-bit ALAC locks immediately at track start (never AAC!)
        monitor.resetTrackStateSyncForTesting(trackKey: "keina suda:veil")
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertTrue(monitor.currentIsLossless, "ALAC track must never falsely report AAC 256 kbps")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertTrue(monitor.currentQualityDescription.contains("Lossless"))

        // 3. Silent-decoder continuation guard (`allowHardwareSwitch: false`) must NEVER switch hardware DAC mid-song
        monitor.resetTrackStateSyncForTesting(trackKey: "keina suda:unlogged continuation")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 0)
        monitor.queue.sync {
            monitor.isFormatLockedForCurrentTrack = true
            monitor.confirmSampleRate(
                44100.0,
                bitDepth: 16,
                isLossless: monitor.wasLastAuthoritativeStreamLossless,
                reason: "SilentDecoderContinuationGuard(NoMidTrackDACSwitch)",
                allowHardwareSwitch: false
            )
        }
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 0, "Mid-song continuation guard must never invoke hardware DAC format switch")
        XCTAssertTrue(monitor.currentIsLossless, "Continuation after ALAC stream must preserve Lossless state")
    }

    func testColdHLSAdaptiveBitrateLadderCoalescesAndUpgradesToHiResWithoutFalsePrebuffer() {
        let monitor = BitPerfectLogMonitor.shared

        // Case A: Exact "ONE OK ROCK — Save Yourself" cold HLS ABR ladder (AAC 48k -> qlac 48k -> Hi-Res 88.2k + FigPlaybackReport):
        // Coalesces the intermediate 48 kHz step so hardware switches strictly ONCE directly to 88.2 kHz / 24-bit!
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:save yourself", catalogId: "1631270111")
        monitor.queue.sync {
            monitor.wasLastAuthoritativeStreamLossless = true
        }

        // Rung 1: Fast-start AAC 48 kHz
        monitor.processLogMessageForTesting("ACMP4AACBaseDecoder.cpp:311   (0x7bc73cdc00) Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame")
        XCTAssertFalse(monitor.isFormatLockedForCurrentTrack, "Cold-start AAC must not prematurely lock while awaiting lossless HLS")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 0)

        // Rung 2 (+243ms): Intermediate 48 kHz qlac held in brief HLS settle window
        monitor.processLogMessageForTesting("ACCPEDecoderWrapper.cpp:320   (0x7bc862e880) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame")
        XCTAssertFalse(monitor.isFormatLockedForCurrentTrack, "Intermediate <=48 kHz rung after cold AAC probe waits briefly for Hi-Res rung")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 0)

        // Rung 3 (+680ms): Real Hi-Res 88.2 kHz / 24-bit arrives -> locks immediately in ONE single hardware switch!
        monitor.processLogMessageForTesting("ACCPEDecoderWrapper.cpp:320   (0x7bc862e900) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame")
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")

        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88200.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Must switch hardware strictly ONCE directly to 88.2 kHz (zero interruptions)")
        XCTAssertNil(monitor.pendingNextTrackFormat, "Active track Hi-Res rung must never be mistaken for next-track prebuffer")
        XCTAssertEqual(monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate, 88200.0)

        // +6.5s later: FigPlaybackReport for the active 88.2 kHz stream must NEVER pollute pendingNextTrackFormat!
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-6.5)
        }
        monitor.processLogMessageForTesting("fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat qlac is decodable] [SampleRate 88200] [BitDepth 24]")
        XCTAssertNil(monitor.pendingNextTrackFormat, "FigPlaybackReport >5s into playback must never be stored as next-track prebuffer")

        // Case B: Slower HLS ABR upgrade (track starts directly on 48 kHz qlac without AAC, locks, and 2s later upgrades to 96 kHz Hi-Res)
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:neon", catalogId: "1631270112")
        monitor.processLogMessageForTesting("ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48000.0)

        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96000.0, "Delayed HLS ABR upward step must upgrade active track to 96 kHz Hi-Res")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertNil(monitor.pendingNextTrackFormat)
        XCTAssertEqual(monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Neon", catalogId: "1631270112")?.sampleRate, 96000.0)
    }

    func testStereoMasterEnforcementSyncsAndReversiblyRestoresMusicAppPreferences() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnforced = monitor.isStereoMasterEnforcementEnabled

        final class MockStereoPrefs: @unchecked Sendable {
            private let lock = NSLock()
            private var _atmos: Int?
            private var _lossless: Bool?
            private var _streamQuality: Int?
            init(atmos: Int?, lossless: Bool?, streamQuality: Int?) {
                self._atmos = atmos
                self._lossless = lossless
                self._streamQuality = streamQuality
            }
            var atmos: Int? {
                get { lock.withLock { _atmos } }
                set { lock.withLock { _atmos = newValue } }
            }
            var lossless: Bool? {
                get { lock.withLock { _lossless } }
                set { lock.withLock { _lossless = newValue } }
            }
            var streamQuality: Int? {
                get { lock.withLock { _streamQuality } }
                set { lock.withLock { _streamQuality = newValue } }
            }
        }

        let mock = MockStereoPrefs(
            atmos: BitPerfectLogMonitor.musicDolbyAtmosAutomatic, // 10 = Automatic
            lossless: false,
            streamQuality: BitPerfectLogMonitor.musicStreamQualityLossless48k // 15 = Lossless 24/48
        )

        let storage = AppStorageProvider.shared
        for key in [
            "StereoMasterSavedHasBackup",
            "StereoMasterSavedDolbyAtmosSetting",
            "StereoMasterSavedLosslessEnabled",
            "StereoMasterSavedStreamQuality"
        ] {
            storage.removeObject(forKey: key)
        }

        monitor.musicStereoMasterPrefAccessorForTesting = StereoMasterPreferencesAccessor(
            readDolbyAtmos: { mock.atmos },
            writeDolbyAtmos: { mock.atmos = $0 },
            readLosslessEnabled: { mock.lossless },
            writeLosslessEnabled: { mock.lossless = $0 },
            readStreamQuality: { mock.streamQuality },
            writeStreamQuality: { mock.streamQuality = $0 }
        )
        defer {
            monitor.musicStereoMasterPrefAccessorForTesting = nil
            for key in [
                "StereoMasterSavedHasBackup",
                "StereoMasterSavedDolbyAtmosSetting",
                "StereoMasterSavedLosslessEnabled",
                "StereoMasterSavedStreamQuality"
            ] {
                storage.removeObject(forKey: key)
            }
            monitor.isStereoMasterEnforcementEnabled = prevEnforced
        }

        // 1. Enabling Stereo Master Enforcement sets Dolby Atmos = Off (30), Lossless = true, Stream = Hi-Res 24/192 (20)
        monitor.isStereoMasterEnforcementEnabled = true
        XCTAssertEqual(mock.atmos, BitPerfectLogMonitor.musicDolbyAtmosOff)
        XCTAssertEqual(mock.lossless, true)
        XCTAssertEqual(mock.streamQuality, BitPerfectLogMonitor.musicStreamQualityHiRes192k)

        // 2. Repeated sync calls (e.g. on Music.app relaunch) are idempotent and preserve the original backup
        monitor.syncMusicAppStereoMasterPreferences(enabled: true)
        XCTAssertEqual(storage.integer(forKey: "StereoMasterSavedDolbyAtmosSetting"), BitPerfectLogMonitor.musicDolbyAtmosAutomatic)
        XCTAssertEqual(storage.integer(forKey: "StereoMasterSavedLosslessEnabled"), 0)
        XCTAssertEqual(storage.integer(forKey: "StereoMasterSavedStreamQuality"), BitPerfectLogMonitor.musicStreamQualityLossless48k)

        // 3. Disabling Stereo Master Enforcement restores 100% of the user's original Music.app settings
        monitor.isStereoMasterEnforcementEnabled = false
        XCTAssertEqual(mock.atmos, BitPerfectLogMonitor.musicDolbyAtmosAutomatic)
        XCTAssertEqual(mock.lossless, false)
        XCTAssertEqual(mock.streamQuality, BitPerfectLogMonitor.musicStreamQualityLossless48k)
        XCTAssertFalse(storage.bool(forKey: "StereoMasterSavedHasBackup"))
    }

    func testPassiveSpatialAtmosDownmixDetectionProtectsCacheAndNeverClaimsBitPerfect() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnforced = monitor.isStereoMasterEnforcementEnabled
        final class MockAtmosBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _atmos: Int? = BitPerfectLogMonitor.musicDolbyAtmosAutomatic
            var atmos: Int? {
                get { lock.withLock { _atmos } }
                set { lock.withLock { _atmos = newValue } }
            }
        }
        let atmosBox = MockAtmosBox()

        monitor.musicStereoMasterPrefAccessorForTesting = StereoMasterPreferencesAccessor(
            readDolbyAtmos: { atmosBox.atmos },
            writeDolbyAtmos: { atmosBox.atmos = $0 },
            readLosslessEnabled: { true },
            writeLosslessEnabled: { _ in },
            readStreamQuality: { BitPerfectLogMonitor.musicStreamQualityHiRes192k },
            writeStreamQuality: { _ in }
        )
        monitor.queue.sync {
            monitor.lastStereoMasterEnforcementAt = .distantPast
        }
        defer {
            monitor.musicStereoMasterPrefAccessorForTesting = nil
            AppStorageProvider.shared.removeObject(forKey: "StereoMasterSavedHasBackup")
            monitor.isStereoMasterEnforcementEnabled = prevEnforced
        }

        monitor.isStereoMasterEnforcementEnabled = true
        atmosBox.atmos = BitPerfectLogMonitor.musicDolbyAtmosAutomatic // Simulate external drift back to Automatic
        monitor.queue.sync {
            monitor.lastStereoMasterEnforcementAt = .distantPast
        }

        // 1. Offline/cached Spatial track emits E-AC-3 (`qec3`) 48 kHz stream
        monitor.resetTrackStateSyncForTesting(trackKey: "daft punk:get lucky", catalogId: "617154366")
        monitor.queue.sync {
            monitor.wasLastAuthoritativeStreamLossless = false
            monitor.coldLossyDebounceInterval = 0.02
        }
        defer {
            monitor.queue.sync {
                monitor.coldLossyDebounceInterval = 1.8
            }
        }

        monitor.processLogMessageForTesting("fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat qec3 is decodable] [SampleRate 48000] [BitDepth 0]")
        let expLock = expectation(description: "Debounce spatial downmix")
        monitor.queue.asyncAfter(deadline: .now() + 0.65) { expLock.fulfill() }
        wait(for: [expLock], timeout: 1.5)

        XCTAssertTrue(monitor.currentIsSpatialAtmos)
        XCTAssertFalse(monitor.currentIsLossless, "Spatial E-AC-3 downmix must never be marked lossless")
        XCTAssertEqual(monitor.currentQualityDescription, "Dolby Atmos (48 кГц Downmix)")
        XCTAssertNil(monitor.getCachedFormat(artist: "Daft Punk", title: "Get Lucky", catalogId: "617154366"), "48 kHz Atmos downmix must NEVER poison trackFormatCache")
        XCTAssertEqual(atmosBox.atmos, BitPerfectLogMonitor.musicDolbyAtmosOff, "Detecting qec3 while enforced must re-apply Dolby Atmos = Off for subsequent tracks")

        // Verify PipelineOverlay never claims isBitPerfect on a Spatial Atmos downmix
        var status = PlayerStatus(
            playerState: "playing",
            position: 5.0,
            duration: 369.0,
            volume: 100,
            audioQuality: "Dolby Atmos (48 кГц Downmix)",
            track: TrackInfo(id: "617154366", name: "Get Lucky", artist: "Daft Punk", album: "Random Access Memories", duration: 369.0, isLocal: false, sampleRate: 48000, bitDepth: 16, catalogId: "617154366")
        )
        _ = PlayerStatusEngine.shared.applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: false)
        XCTAssertEqual(status.isBitPerfect, false, "Dolby Atmos 48 kHz downmix must never report Bit-Perfect = true")
        XCTAssertEqual(status.isStereoMasterEnforced, true)

        // 2. When stereo Hi-Res ALAC (88.2 kHz / 24-bit) arrives, it cleanly upgrades and clears Spatial state
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet")
        XCTAssertFalse(monitor.currentIsSpatialAtmos)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88200.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.getCachedFormat(artist: "Daft Punk", title: "Get Lucky", catalogId: "617154366")?.sampleRate, 88200.0)
    }

    // MARK: - Item 3: Music.app Internal DSP Bypass (Sound Check, EQ, Sound Enhancer, Download Hi-Res)

    func testStereoMasterEnforcementBypassesAndRestoresMusicAppInternalSoundCheckEQAndSoundEnhancer() {
        let monitor = BitPerfectLogMonitor.shared
        final class MockMusicPrefs: @unchecked Sendable {
            var atmos: Int? = BitPerfectLogMonitor.musicDolbyAtmosAutomatic
            var lossless: Bool? = false
            var streamQual: Int? = BitPerfectLogMonitor.musicStreamQualityLossless48k
            var downloadQual: Int? = BitPerfectLogMonitor.musicStreamQualityAAC256
            var soundCheck: Bool? = true
            var soundEnhancer: Bool? = true
            var eqEnabled: Bool? = true
        }
        let prefs = MockMusicPrefs()

        AppStorageProvider.shared.removeObject(forKey: "StereoMasterSavedHasBackup")
        AppStorageProvider.shared.removeObject(forKey: "StereoMasterSavedHasExtendedDSPBackup")
        monitor.musicStereoMasterPrefAccessorForTesting = StereoMasterPreferencesAccessor(
            readDolbyAtmos: { prefs.atmos },
            writeDolbyAtmos: { prefs.atmos = $0 },
            readLosslessEnabled: { prefs.lossless },
            writeLosslessEnabled: { prefs.lossless = $0 },
            readStreamQuality: { prefs.streamQual },
            writeStreamQuality: { prefs.streamQual = $0 },
            readDownloadQuality: { prefs.downloadQual },
            writeDownloadQuality: { prefs.downloadQual = $0 },
            readSoundCheckEnabled: { prefs.soundCheck },
            writeSoundCheckEnabled: { prefs.soundCheck = $0 },
            readSoundEnhancerEnabled: { prefs.soundEnhancer },
            writeSoundEnhancerEnabled: { prefs.soundEnhancer = $0 },
            readEQEnabled: { prefs.eqEnabled },
            writeEQEnabled: { prefs.eqEnabled = $0 }
        )
        defer {
            monitor.musicStereoMasterPrefAccessorForTesting = nil
            AppStorageProvider.shared.removeObject(forKey: "StereoMasterSavedHasBackup")
            AppStorageProvider.shared.removeObject(forKey: "StereoMasterSavedHasExtendedDSPBackup")
        }

        // 1. Enable Stereo Master Enforcement -> must enforce Hi-Res 24/192 AND bypass Sound Check, EQ & Sound Enhancer
        monitor.syncMusicAppStereoMasterPreferences(enabled: true)
        XCTAssertEqual(prefs.atmos, BitPerfectLogMonitor.musicDolbyAtmosOff)
        XCTAssertEqual(prefs.lossless, true)
        XCTAssertEqual(prefs.streamQual, BitPerfectLogMonitor.musicStreamQualityHiRes192k)
        XCTAssertEqual(prefs.downloadQual, BitPerfectLogMonitor.musicStreamQualityHiRes192k)
        XCTAssertEqual(prefs.soundCheck, false, "Music.app digital Sound Check (optimizeSongVolume) must be disabled")
        XCTAssertEqual(prefs.soundEnhancer, false, "Music.app Sound Enhancer must be disabled")
        XCTAssertEqual(prefs.eqEnabled, false, "Music.app internal Graphic Equalizer must be disabled")

        // 2. Disable Stereo Master Enforcement -> must restore all 7 original user settings 1:1
        monitor.syncMusicAppStereoMasterPreferences(enabled: false)
        XCTAssertEqual(prefs.atmos, BitPerfectLogMonitor.musicDolbyAtmosAutomatic)
        XCTAssertEqual(prefs.lossless, false)
        XCTAssertEqual(prefs.streamQual, BitPerfectLogMonitor.musicStreamQualityLossless48k)
        XCTAssertEqual(prefs.downloadQual, BitPerfectLogMonitor.musicStreamQualityAAC256)
        XCTAssertEqual(prefs.soundCheck, true)
        XCTAssertEqual(prefs.soundEnhancer, true)
        XCTAssertEqual(prefs.eqEnabled, true)
    }

    // MARK: - Item 5: Persistent Disk-Backed TrackFormatCache Round-Trip

    func testPersistentTrackFormatCacheDiskRoundTripAndEditionIsolation() {
        let monitor = BitPerfectLogMonitor.shared
        let tempCacheURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("amr_track_format_cache_\(UUID().uuidString).json")
        monitor.customFormatCacheFileURLForTesting = tempCacheURL
        defer {
            monitor.customFormatCacheFileURLForTesting = nil
            try? FileManager.default.removeItem(at: tempCacheURL)
        }

        monitor.clearTrackFormatCacheForTesting()
        monitor.cacheTrackFormat(
            artist: "Pink Floyd",
            title: "Time",
            catalogId: "1665303755",
            sampleRate: 192_000.0,
            bitDepth: 24
        )
        monitor.cacheTrackFormat(
            artist: "Pink Floyd",
            title: "Time",
            catalogId: "1065973699",
            sampleRate: 44_100.0,
            bitDepth: 16
        )
        monitor.cacheTrackFormat(
            artist: "Norah Jones",
            title: "Come Away With Me",
            catalogId: "1624928111",
            sampleRate: 192_000.0,
            bitDepth: 24
        )

        monitor.flushTrackFormatCacheToDisk()
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempCacheURL.path))

        // Simulate cold relaunch by wiping RAM cache and reloading from disk
        monitor.clearTrackFormatCacheForTesting()
        XCTAssertNil(monitor.getCachedFormat(artist: "Pink Floyd", title: "Time", catalogId: "1665303755"))
        XCTAssertEqual(monitor.trackFormatCacheCountForTesting, 0)

        monitor.loadTrackFormatCacheFromDisk()
        let hiResEdition = monitor.getCachedFormat(artist: "Pink Floyd", title: "Time", catalogId: "1665303755")
        let cdEdition = monitor.getCachedFormat(artist: "Pink Floyd", title: "Time", catalogId: "1065973699")
        let norah = monitor.getCachedFormat(artist: "Norah Jones", title: "Come Away With Me")

        XCTAssertEqual(hiResEdition?.sampleRate, 192_000.0)
        XCTAssertEqual(hiResEdition?.bitDepth, 24)
        XCTAssertEqual(cdEdition?.sampleRate, 44_100.0)
        XCTAssertEqual(cdEdition?.bitDepth, 16)
        XCTAssertEqual(norah?.sampleRate, 192_000.0)
        XCTAssertEqual(norah?.bitDepth, 24)
    }

    func testJudgement44k1_16BitNeverUpgradesTo96kNextTrackPrebufferAndSelfHealsPoisonedCache() {
        let monitor = BitPerfectLogMonitor.shared
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.lastSkipTime = .distantPast
            PlaybackStateStore.shared.lastKnownPosition = 3.6
            let playingStatus = PlayerStatus(
                playerState: "playing",
                position: 3.6,
                duration: 221.0,
                volume: 100,
                audioQuality: "44.1 кГц (Lossless 16-бит)",
                track: TrackInfo(
                    id: "1835644721",
                    name: "Judgement (HYPERBEAT ver.)",
                    artist: "ASH DA HERO",
                    album: "HYPERBEAT",
                    duration: 221.0,
                    isLocal: false,
                    catalogId: "1835644721"
                )
            )
            PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), playingStatus)
        }
        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayerStatusCache = nil
                PlaybackStateStore.shared.lastKnownPosition = 0.0
            }
        }

        // Part 1: Exact amr.log trace for ASH DA HERO — Judgement (HYPERBEAT ver.) (cid=1835644721):
        // Active track opens 44100 Hz, qlac (0x00000001) = 16-bit Redbook ALAC.
        monitor.resetTrackStateSyncForTesting(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: "1835644721"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc8ec4900) Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // +2.0s / +4.4s later: Music.app AVQueuePlayer pre-buffers the NEXT queued track at 96000 Hz, qlac (0x00000003)!
        // Must NEVER falsely trigger [HLS ABR Upgrade] onto the 48 kHz grid or poison cid:1835644721!
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-2.03)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc8ec6340) Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )

        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "16-bit 44.1 kHz ALAC track must never upgrade to 96 kHz next-track prebuffer")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Hardware/DSP clock grid must stay on 44.1 kHz (705.6 kHz NOS)")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 96_000.0, "Next-track 96 kHz format must be isolated into pendingNextTrackFormat")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.bitDepth, 24)

        let cachedClean = monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")
        XCTAssertEqual(cachedClean?.sampleRate, 44_100.0)
        XCTAssertEqual(cachedClean?.bitDepth, 16)

        // Part 2: Self-healing an ALREADY-poisoned disk cache entry (96 kHz / 24-bit saved previously for cid=1835644721):
        // Simulate starting a fresh playback session of Judgement where TrackFormatCache was previously poisoned with 96 kHz.
        // Even if the live decoder log arrives 3.1s after track reset (pos=3.6s > 2.2s), authoritative self-heal MUST switch hardware back to 44.1 kHz and overwrite the cache!
        monitor.resetTrackStateSyncForTesting()
        monitor.cacheTrackFormat(
            artist: "ASH DA HERO",
            title: "Judgement (HYPERBEAT ver.)",
            catalogId: "1835644721",
            sampleRate: 96_000.0,
            bitDepth: 24
        )
        monitor.resetTrackStateSyncForTesting(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: "1835644721",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        monitor.queue.sync {
            monitor.lastResetTimestamp = Date().addingTimeInterval(-3.1)
            monitor.lockTimestamp = Date().addingTimeInterval(-3.1)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc8ec4900) Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )

        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Poisoned 96 kHz pre-inspection must self-heal to 44.1 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 2, "Authoritative self-heal must actively switch hardware clock back to 44.1 kHz even after 2.4s")
        let healedCache = monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")
        XCTAssertEqual(healedCache?.sampleRate, 44_100.0)
        XCTAssertEqual(healedCache?.bitDepth, 16)
    }

    func testAbortedHLSProbeCleanupAndGenuineSecondPlayOrRepeatOneHiResUpgrade() {
        let monitor = BitPerfectLogMonitor.shared
        let nextQueuedSong = TrackInfo(
            id: "1590001111",
            name: "Shirushi",
            artist: "LUCK LIFE",
            album: "Shirushi - Single",
            duration: 250.0,
            isLocal: false,
            catalogId: "1590001111"
        )
        monitor.clearTrackFormatCacheForTesting()
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.lastSkipTime = .distantPast
            PlaybackStateStore.shared.lastKnownPosition = 2.1
            PlaybackStateStore.shared.latestUpcomingTracks = [nextQueuedSong]
            let playingStatus = PlayerStatus(
                playerState: "playing",
                position: 2.1,
                duration: 221.0,
                volume: 100,
                audioQuality: "44.1 кГц (Lossless 16-бит)",
                track: TrackInfo(
                    id: "1835644721",
                    name: "Judgement (HYPERBEAT ver.)",
                    artist: "ASH DA HERO",
                    album: "HYPERBEAT",
                    duration: 221.0,
                    isLocal: false,
                    catalogId: "1835644721"
                )
            )
            PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), playingStatus)
        }
        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayerStatusCache = nil
                PlaybackStateStore.shared.lastKnownPosition = 0.0
                PlaybackStateStore.shared.latestUpcomingTracks = []
            }
        }

        // 1. Play #1: Judgement starts at 44.1 kHz / 16-bit, probes 96 kHz via ACCPEDecoderWrapper (+2.03s),
        //    ABORTS without AudioQueue/FigPlaybackReport confirmation, and resumes 44.1 kHz / 16-bit segments.
        monitor.resetTrackStateSyncForTesting(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: "1835644721"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc8ec4900) Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-2.03)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc8ec6340) Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Unconfirmed 96 kHz CPE probe must not switch active DAC clock")
        XCTAssertNil(
            monitor.getCachedFormat(artist: "LUCK LIFE", title: "Shirushi", catalogId: "1590001111"),
            "Unconfirmed opening ABR probe (<10s) on Track A must NEVER poison Track B's persistent format cache"
        )

        // FigStreamPlayer aborts 96 kHz probe and keeps opening 44.1 kHz / 16-bit segments -> discards candidate & speculative prebuffer
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc8ec4900) Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertNil(monitor.pendingNextTrackFormat, "Aborted 96 kHz probe must be cleared when active stream resumes 44.1 kHz")
        XCTAssertEqual(monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")?.sampleRate, 44_100.0)

        // 2. Play #2 (second play after switching back): Track starts from cached 44.1 kHz / 16-bit, opens 44.1 kHz segment 0,
        //    and +2.2s later GENUINELY upgrades active audible AudioQueue to 96.0 kHz / 24-bit (`subaq_performStartupSync` confirms!).
        monitor.resetTrackStateSyncForTesting()
        monitor.resetTrackStateSyncForTesting(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: "1835644721",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc862db60) Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-2.2)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7bc862e0a0) Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Still 44.1 kHz until audible queue starts 96 kHz")

        // Audible FigAudioQueue startup sync confirms 96000 Hz actually started rendering!
        monitor.processLogMessageForTesting("subaq_performStartupSync: faq->srcASBD->mSampleRate 96000")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Confirmed audible 44.1k/16 -> 96k/24 upgrade on Play #2 MUST switch hardware to 96 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 2)
        XCTAssertNil(monitor.pendingNextTrackFormat, "Confirmed current-track upgrade must never linger in pendingNextTrackFormat")
        let upgradedCache = monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")
        XCTAssertEqual(upgradedCache?.sampleRate, 96_000.0)
        XCTAssertEqual(upgradedCache?.bitDepth, 24)

        // 3. Play #3 via Same-Track Repeat One (`pos: 210s -> 0.4s` without track change!):
        //    Suppose Play #1 ran for 210s at 44.1 kHz / 16-bit (`lockTimestamp` 210s old!), then Repeat One wraps to 0.4s
        //    and Music.app genuinely upgrades active playback to 96 kHz / 24-bit (`FigPlaybackReport` with `[BitDepth 0]`).
        monitor.resetTrackStateSyncForTesting()
        let judgementTrack = TrackInfo(
            id: "1835644721",
            numericId: 777001,
            name: "Judgement (HYPERBEAT ver.)",
            artist: "ASH DA HERO",
            album: "HYPERBEAT",
            duration: 221.0,
            isLocal: false,
            catalogId: "1835644721"
        )
        let sampleAt210s = RawMusicAppStatusSample(
            rawState: "playing",
            rawPos: 210.0,
            vol: 100,
            dur: 221.0,
            tName: "Judgement (HYPERBEAT ver.)",
            tArtist: "ASH DA HERO",
            tAlbum: "HYPERBEAT",
            dbId: 777001,
            persistentId: "1122334455667788",
            shuf: false,
            repMode: "one",
            hasLoc: false,
            curPlNameRaw: "Очередь AMR",
            knd: "Аудиофайл Apple Music",
            bRate: 256,
            sRate: 44100,
            isFavorited: false
        )
        monitor.cacheTrackFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721", sampleRate: 44_100.0, bitDepth: 16)
        _ = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: sampleAt210s,
            isRadio: false,
            stationName: nil,
            isCustom: true,
            customQueue: [judgementTrack],
            customIndex: 0,
            customName: "Anime Hits",
            storeRepMode: "one",
            origPl: nil
        )
        let drain1 = expectation(description: "Drain initial status reset")
        monitor.queue.async { drain1.fulfill() }
        wait(for: [drain1], timeout: 1.0)

        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-210.0)
        }

        // Repeat One wraps from 210.0s -> 0.4s on the SAME trackKey!
        var sampleWrapped = sampleAt210s
        sampleWrapped.rawPos = 0.4
        _ = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: sampleWrapped,
            isRadio: false,
            stationName: nil,
            isCustom: true,
            customQueue: [judgementTrack],
            customIndex: 0,
            customName: "Anime Hits",
            storeRepMode: "one",
            origPl: nil
        )
        let drain2 = expectation(description: "Drain Repeat-One replay rearm")
        monitor.queue.async { drain2.fulfill() }
        wait(for: [drain2], timeout: 1.0)

        let switchesBeforeReplayUpgrade = monitor.formatSwitchCountForCurrentTrack
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Silent Repeat-One wrap keeps existing 44.1 kHz lock hitlessly")

        // On Loop #2, Music.app upgrades to 96 kHz / 24-bit and reports active playback via FigPlaybackReport (`[BitDepth 0]` qlac ASBD)!
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat qlac is decodable] [SampleRate 96000] [BitDepth 0]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Repeat-One loop #2 confirmed Hi-Res upgrade must switch to 96 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24, "0-bit qlac FigPlaybackReport must adopt 24-bit depth from staged 0x00000003 candidate")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, switchesBeforeReplayUpgrade + 1)
        XCTAssertNil(monitor.pendingNextTrackFormat)
        XCTAssertEqual(monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")?.sampleRate, 96_000.0)

        // And if bandwidth drops mid-startup and FigPlaybackReport confirms active playback fell back to 44.1 kHz / 16-bit, AMR self-heals back down!
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat qlac is decodable] [SampleRate 44100] [BitDepth 16]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Confirmed FigPlaybackReport ABR fallback must revert clock to 44.1 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")?.sampleRate, 44_100.0)
    }

    func testNaturalQueueAdvanceVeil44kToMinorPiece96kNeverCrossMatchesViaActiveTitleVariants() {
        let monitor = BitPerfectLogMonitor.shared
        monitor.isEnabled = false
        monitor.clearTrackFormatCacheForTesting()

        let veilTrack = TrackInfo(
            id: "i.veil",
            numericId: 0,
            name: "veil",
            artist: "Suda Keina",
            album: "veil - Single",
            duration: 215,
            catalogId: "1473452503"
        )
        let minorPieceTrack = TrackInfo(
            id: "i.minorpiece",
            numericId: 0,
            name: "Minor Piece",
            artist: "ZAQ",
            album: "Minor Piece - Single",
            duration: 238,
            catalogId: "1712345678"
        )

        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isCustomQueuePlayback = false
                PlaybackStateStore.shared.activeCustomQueue = []
                PlaybackStateStore.shared.activeCustomQueueIndex = 0
                PlaybackStateStore.shared.activeTrackTitleVariants = []
            }
        }

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [veilTrack, minorPieceTrack]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            PlaybackStateStore.shared.activeTrackTitleVariants = [(name: "veil", artist: "須田景凪")]
        }

        // 1. Lock Suda Keina — veil at 44.1 kHz / 16-bit
        monitor.resetTrackStateSyncForTesting(
            trackKey: "suda keina:veil",
            catalogId: "1473452503",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:200 Input format: 2 ch, 44100 Hz, alac from 16-bit source"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)

        // 2. 10s before veil ends, Music.app gaplessly pre-buffers ZAQ — Minor Piece (96 kHz / 24-bit)
        monitor.lockTimestamp = Date().addingTimeInterval(-200.0)
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:200 Input format: 2 ch, 96000 Hz, alac from 24-bit source"
        )
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 96_000.0)

        // 3. Reproduce the exact concurrency interleaving where QueueManager advances activeCustomQueueIndex + activeTrackTitleVariants
        // to ZAQ — Minor Piece while an un-ID'd `playerInfo` reset arrives for `'zaq:minor piece'`:
        // `matchesExpectedQueueTrack(veilTrack, ...)` MUST NOT adopt `activeTrackTitleVariants` belonging to `minorPieceTrack`,
        // and `resetTrackState` MUST NOT ignore `'zaq:minor piece'` as redundant!
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.activeCustomQueueIndex = 1
            PlaybackStateStore.shared.activeTrackTitleVariants = [(name: "Minor Piece", artist: "ZAQ")]
        }
        XCTAssertFalse(
            QueueManager.shared.matchesExpectedQueueTrack(
                veilTrack,
                candidateName: "Minor Piece",
                candidateArtist: "ZAQ"
            ),
            "Outgoing track must never match incoming track via newly-updated activeTrackTitleVariants"
        )

        monitor.resetTrackStateSyncForTesting(
            trackKey: "zaq:minor piece",
            catalogId: nil,
            expectedSampleRate: nil,
            expectedBitDepth: nil
        )
        XCTAssertEqual(monitor.currentLockedTrackKey, "zaq:minor piece")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "ZAQ — Minor Piece must apply pre-buffered 96 kHz instead of staying stuck on 44.1 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)

        // 4. Also verify conflicting catalog IDs (`inCid != curCid`) never collide even when artist:title is identical
        // (e.g. 44.1 kHz standard edition followed by 96 kHz Hi-Res remaster of the same song!)
        monitor.resetTrackStateSyncForTesting()
        monitor.resetTrackStateSyncForTesting(
            trackKey: "zaq:minor piece",
            catalogId: "1700000001",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        XCTAssertEqual(monitor.currentLockedCatalogId, "1700000001")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)

        monitor.resetTrackStateSyncForTesting(
            trackKey: "zaq:minor piece",
            catalogId: "1712345678",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentLockedCatalogId, "1712345678")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Distinct catalogId edition must reset and switch to 96 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
    }

    func testPreInspectedCachedTrackConfirmsAuthoritativeLiveDecoderFormat() {
        let monitor = BitPerfectLogMonitor.shared
        monitor.isEnabled = false
        monitor.clearTrackFormatCacheForTesting()

        // coldrain — Vengeance starts from cache (`PreInspectedTrackFormat`: 48.0 kHz / 24-bit, `isAuthoritativelyLocked == false`)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "coldrain:vengeance",
            catalogId: "1727310749",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)

        // Live Music.app ALAC decoder arrives at 48.0 kHz / 24-bit -> promotes to `isAuthoritativelyLocked = true` and logs confirmation
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:200 Input format: 2 ch, 48000 Hz, alac from 24-bit source"
        )
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
    }

    func testSilentSameFormatGaplessContinuationLikeFlamesToJudgementHolds44kAndHealsPoisoned96kCache() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        monitor.isEnabled = false
        monitor.clearTrackFormatCacheForTesting()
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.gaplessContinuationHealDelayForTesting = 0.08
        defer {
            monitor.simulateLiveLogStreamAttachedForTesting = false
            monitor.gaplessContinuationHealDelayForTesting = nil
            monitor.isEnabled = prevEnabled
        }

        // Pre-poison cache with stale 96.0 kHz / 24-bit entry for ASH DA HERO — Judgement (HYPERBEAT ver.)
        monitor.cacheTrackFormat(
            artist: "ASH DA HERO",
            title: "Judgement (HYPERBEAT ver.)",
            catalogId: "1835644721",
            sampleRate: 96_000.0,
            bitDepth: 24
        )
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")?.sampleRate,
            96_000.0
        )

        // 1. Outgoing track `MindaRyn — Like Flames` plays at 44.1 kHz / 16-bit for 250s
        monitor.resetTrackStateSyncForTesting(
            trackKey: "mindaryn:like flames",
            catalogId: "1590009999",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-250.0)
        }

        // 2. Music.app gaplessly advances to `Judgement (HYPERBEAT ver.)` ALSO at 44.1 kHz / 16-bit,
        //    silently reusing Like Flames's 44.1 kHz AudioQueue (`pendingNextTrackFormat == nil`)!
        //    Even if Notification #1 arrives without catalogId and Notification #2 arrives 20ms later WITH catalogId & stale 96 kHz cache,
        //    AMR MUST hold 44.1 kHz / 16-bit without ever jumping to 96 kHz!
        XCTAssertNil(monitor.pendingNextTrackFormat)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: nil,
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        monitor.resetTrackStateSyncForTesting(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: "1835644721",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Silent 44.1->44.1 gapless continuation must NOT jump to poisoned 96 kHz cache")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 0)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)

        // StatusBuilder UI must immediately report 44.1 kHz / 16-bit while holding gapless continuation (even before cache heals)
        let judgementTrack = TrackInfo(
            id: "1835644721",
            numericId: 888111,
            name: "Judgement (HYPERBEAT ver.)",
            artist: "ASH DA HERO",
            album: "HYPERBEAT",
            duration: 221.0,
            isLocal: false,
            catalogId: "1835644721"
        )
        let judgementSample = RawMusicAppStatusSample(
            rawState: "playing",
            rawPos: 1.0,
            vol: 100,
            dur: 221.0,
            tName: "Judgement (HYPERBEAT ver.)",
            tArtist: "ASH DA HERO",
            tAlbum: "HYPERBEAT",
            dbId: 888111,
            persistentId: "8881112223334445",
            shuf: false,
            repMode: "off",
            hasLoc: false,
            curPlNameRaw: "Очередь AMR",
            knd: "Аудиофайл Apple Music",
            bRate: 256,
            sRate: 44100,
            isFavorited: false
        )
        monitor.isEnabled = true
        let immediateStatus = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: judgementSample,
            isRadio: false,
            stationName: nil,
            isCustom: true,
            customQueue: [judgementTrack],
            customIndex: 0,
            customName: "Anime",
            storeRepMode: "off",
            origPl: nil
        )
        monitor.isEnabled = false
        XCTAssertEqual(immediateStatus.track?.sampleRate, 44_100)
        XCTAssertEqual(immediateStatus.track?.bitDepth, 16)
        XCTAssertEqual(immediateStatus.audioQuality, "Lossless (ALAC 16-bit/44.1kHz)")

        // 3. After verification window passes with zero cross-rate decoder logs, AMR promotes lock & heals BOTH cache keys to 44.1 kHz / 16-bit!
        let expHealed = expectation(description: "Gapless continuation heals stale 96 kHz cache")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.18) {
            monitor.queue.async { expHealed.fulfill() }
        }
        wait(for: [expHealed], timeout: 1.5)

        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        let healedByCid = monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")
        let healedByTitle = monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)")
        XCTAssertEqual(healedByCid?.sampleRate, 44_100.0, "Stale cid cache entry must be healed to 44.1 kHz")
        XCTAssertEqual(healedByCid?.bitDepth, 16)
        XCTAssertEqual(healedByTitle?.sampleRate, 44_100.0, "Stale artist:title cache entry must be healed to 44.1 kHz")
        XCTAssertEqual(healedByTitle?.bitDepth, 16)

        // 4. Converse: if a cached 96 kHz track advances with `pendingNextTrackFormat == nil` and Music.app DOES open a live 96 kHz decoder
        //    right after track change, AMR immediately switches to 96.0 kHz / 24-bit!
        monitor.cacheTrackFormat(artist: "ZAQ", title: "Minor Piece", catalogId: "1712345678", sampleRate: 96_000.0, bitDepth: 24)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-180.0)
        }
        monitor.resetTrackStateSyncForTesting(
            trackKey: "zaq:minor piece",
            catalogId: "1712345678",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Holds 44.1 kHz briefly until live 96 kHz decoder log arrives")
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Live 96 kHz decoder arriving right after transition immediately switches to 96 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
    }

    func testLivePendingNextTrackPrebufferOverridesStaleHistoricalCacheAndSymmetricArtistWordOrderMatches() {
        let monitor = BitPerfectLogMonitor.shared
        monitor.isEnabled = false
        monitor.clearTrackFormatCacheForTesting()

        let veilTrack = TrackInfo(
            id: "1473452503",
            numericId: 0,
            name: "veil",
            artist: "Suda Keina",
            album: "veil - Single",
            duration: 218,
            catalogId: "1473452503"
        )
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [veilTrack]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
        }
        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isCustomQueuePlayback = false
                PlaybackStateStore.shared.activeCustomQueue = []
                PlaybackStateStore.shared.activeCustomQueueIndex = 0
            }
        }

        // Poison historical cache for veil with 96.0 kHz / 24-bit
        monitor.cacheTrackFormat(artist: "Keina Suda", title: "veil", catalogId: "1473452503", sampleRate: 96_000.0, bitDepth: 24)
        monitor.cacheTrackFormat(artist: "Suda Keina", title: "veil", catalogId: "1473452503", sampleRate: 96_000.0, bitDepth: 24)

        // Outgoing track plays at 48.0 kHz / 24-bit, then Music.app pre-buffers veil at 44.1 kHz / 16-bit
        monitor.resetTrackStateSyncForTesting(trackKey: "coldrain:vengeance", catalogId: "1727310749", expectedSampleRate: 48_000.0, expectedBitDepth: 24)
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-100.0)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 44_100.0)

        // Notification #1 arrives as `'keina suda:veil'` (`catalogId: nil`, `expectedSampleRate: 96_000` from stale cache):
        // Live `pendingNextTrackFormat` (44.1 kHz / 16-bit) MUST take priority over historical 96 kHz cache!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "keina suda:veil",
            catalogId: nil,
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Live gapless pre-buffer must override stale historical cache")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // Notification #2 arrives 20ms later as `'suda keina:veil'` WITH `catalogId: "1473452503"` and stale `expectedSampleRate: 96_000`:
        // Symmetric `matchesCurrentLockedTrack` MUST recognize it as the SAME active track and heal `cid:1473452503` without re-resetting!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "suda keina:veil",
            catalogId: "1473452503",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Word-order artist notification with catalogId must not trigger a second reset")
        XCTAssertEqual(monitor.getCachedFormat(artist: "Suda Keina", title: "veil", catalogId: "1473452503")?.sampleRate, 44_100.0)
    }

    func testBoundaryCase1CachedStandardTrackUpgradesWhenHiResBecomesAvailable() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        monitor.isEnabled = false
        monitor.clearTrackFormatCacheForTesting()
        defer { monitor.isEnabled = prevEnabled }

        // Sub-case 1A: Track was cached earlier as 44.1 kHz / 16-bit (no Hi-Res existed), later CDN serves 96.0 kHz / 24-bit directly
        monitor.cacheTrackFormat(artist: "Aimer", title: "Zankyosanka", catalogId: "1599000111", sampleRate: 44_100.0, bitDepth: 16)
        monitor.endExplicitTrackSwitch(
            trackKey: "aimer:zankyosanka",
            catalogId: "1599000111",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        let drainA = expectation(description: "Drain explicit switch 1A")
        monitor.queue.async { drainA.fulfill() }
        wait(for: [drainA], timeout: 1.0)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)

        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Direct Hi-Res open must upgrade cached 44.1 kHz track to 96 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.getCachedFormat(artist: "Aimer", title: "Zankyosanka", catalogId: "1599000111")?.sampleRate, 96_000.0)
        XCTAssertEqual(monitor.getCachedFormat(artist: "Aimer", title: "Zankyosanka", catalogId: "1599000111")?.bitDepth, 24)

        // Sub-case 1B: Multi-step HLS ABR ladder on stock macOS (`ACCPEDecoderWrapper` only: `44.1k/16 cache -> 48k/24 rung -> 96k/24 Hi-Res rung`)
        monitor.resetTrackStateSyncForTesting()
        monitor.cacheTrackFormat(artist: "LiSA", title: "Gurenge", catalogId: "1599000222", sampleRate: 44_100.0, bitDepth: 16)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "lisa:gurenge",
            catalogId: "1599000222",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        // Segment 0 opens at 48.0 kHz / 24-bit
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        // +1.4s later Segment 1 steps up to 96.0 kHz / 24-bit (same 48 kHz crystal family, 24-bit)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-1.4)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "24-bit same-family qlac ABR step-up must upgrade to 96 kHz without requiring private Fig logs")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.getCachedFormat(artist: "LiSA", title: "Gurenge", catalogId: "1599000222")?.sampleRate, 96_000.0)

        // Sub-case 1C: Gapless pre-buffer of newly available 96 kHz Hi-Res + outgoing 48 kHz EOF decoder teardown protection
        monitor.resetTrackStateSyncForTesting()
        monitor.cacheTrackFormat(artist: "YOASOBI", title: "Idol", catalogId: "1599000333", sampleRate: 44_100.0, bitDepth: 16)
        monitor.resetTrackStateSyncForTesting(trackKey: "outgoing:48k track", catalogId: "1599000300", expectedSampleRate: 48_000.0, expectedBitDepth: 24)
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-120.0)
        }
        // Music.app pre-buffers incoming track at newly available 96.0 kHz / 24-bit
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 96_000.0)
        // 1.5s before EOF, outgoing 48 kHz track destroys its own 48 kHz decoder — must NOT overwrite pendingNextTrackFormat (96 kHz)!
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 96_000.0, "Outgoing EOF same-rate decoder teardown must never clobber cross-rate next-track prebuffer")

        monitor.resetTrackStateSyncForTesting(
            trackKey: "yoasobi:idol",
            catalogId: "1599000333",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Pre-buffered 96 kHz Hi-Res must override old 44.1 kHz cache at 0.0s")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.getCachedFormat(artist: "YOASOBI", title: "Idol", catalogId: "1599000333")?.sampleRate, 96_000.0)
    }

    func testBoundaryCase2CachedLosslessTrackDowngradesAndEvictsCacheWhenCDNDropsLosslessAfterRestart() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        let prevLossyDebounce = monitor.coldLossyDebounceInterval
        monitor.isEnabled = false
        monitor.coldLossyDebounceInterval = 0.08
        monitor.clearTrackFormatCacheForTesting()
        defer {
            monitor.coldLossyDebounceInterval = prevLossyDebounce
            monitor.simulateLiveLogStreamAttachedForTesting = false
            monitor.gaplessContinuationHealDelayForTesting = nil
            monitor.isEnabled = prevEnabled
        }

        // Sub-case 2A: After Music.app restart, track cached as 96.0 kHz / 24-bit receives ONLY lossy AAC (44.1 kHz) from CDN
        monitor.cacheTrackFormat(artist: "Keina Suda", title: "veil", catalogId: "1473452503", sampleRate: 96_000.0, bitDepth: 24)
        monitor.cacheTrackFormat(artist: "Suda Keina", title: "veil", catalogId: "1473452503", sampleRate: 96_000.0, bitDepth: 24)

        monitor.endExplicitTrackSwitch(
            trackKey: "suda keina:veil",
            catalogId: "1473452503",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        let drain1 = expectation(description: "Drain explicit switch 2A")
        monitor.queue.async { drain1.fulfill() }
        wait(for: [drain1], timeout: 1.0)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)

        // Music.app receives only AAC 44.1 kHz from CDN
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   (0x7bc73cdc00) Input format:  2 ch,  44100 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )

        let expLossy = expectation(description: "Lossy fallback self-heal evicts stale cache")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.18) {
            monitor.queue.async { expLossy.fulfill() }
        }
        wait(for: [expLossy], timeout: 1.5)

        XCTAssertFalse(monitor.currentIsLossless, "Track must downgrade from cached Lossless to live AAC")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "DAC/Tap rate must self-heal from stale 96 kHz down to 44.1 kHz AAC")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertNil(monitor.getCachedFormat(artist: "Suda Keina", title: "veil", catalogId: "1473452503"), "Stale cid lossless cache must be evicted")
        XCTAssertNil(monitor.getCachedFormat(artist: "Suda Keina", title: "veil"), "Stale artist:title lossless cache must be evicted")
        XCTAssertNil(monitor.getCachedFormat(artist: "Keina Suda", title: "veil"), "Word-order variant lossless cache must also be evicted")

        // Verify PlayerStatusEngine UI immediately reports AAC (256 kbps), NEVER stale Hi-Res Lossless!
        let veilTrack = TrackInfo(
            id: "1473452503",
            numericId: 900101,
            name: "veil",
            artist: "Suda Keina",
            album: "veil - Single",
            duration: 218.0,
            isLocal: false,
            catalogId: "1473452503"
        )
        let veilSample = RawMusicAppStatusSample(
            rawState: "playing",
            rawPos: 3.0,
            vol: 100,
            dur: 218.0,
            tName: "veil",
            tArtist: "Suda Keina",
            tAlbum: "veil - Single",
            dbId: 900101,
            persistentId: "9001010000000001",
            shuf: false,
            repMode: "off",
            hasLoc: false,
            curPlNameRaw: "Очередь AMR",
            knd: "Аудиофайл Apple Music",
            bRate: 256,
            sRate: 44100,
            isFavorited: false
        )
        monitor.isEnabled = true
        let lossyStatus = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: veilSample,
            isRadio: false,
            stationName: nil,
            isCustom: true,
            customQueue: [veilTrack],
            customIndex: 0,
            customName: "Anime",
            storeRepMode: "off",
            origPl: nil
        )
        monitor.isEnabled = false
        XCTAssertEqual(lossyStatus.audioQuality, "AAC (256 kbps)")
        XCTAssertEqual(lossyStatus.track?.sampleRate, 44_100)
        XCTAssertEqual(lossyStatus.track?.bitDepth, 16)

        // Sub-case 2B: Fast-start AAC followed quickly by real Hi-Res qlac (< debounce) MUST NOT evict cache or double-switch!
        monitor.resetTrackStateSyncForTesting()
        monitor.coldLossyDebounceInterval = 0.5
        monitor.cacheTrackFormat(artist: "ZAQ", title: "Minor Piece", catalogId: "1712345678", sampleRate: 96_000.0, bitDepth: 24)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "zaq:minor piece",
            catalogId: "1712345678",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Cold AAC->qlac confirmation matching cached 96 kHz must not cause extra hardware switches")
        XCTAssertEqual(monitor.getCachedFormat(artist: "ZAQ", title: "Minor Piece", catalogId: "1712345678")?.sampleRate, 96_000.0)

        // Sub-case 2C: Gapless pre-buffered AAC during outgoing 96 kHz track + silent AAC->AAC continuation onto cached 44.1 kHz lossless track
        monitor.coldLossyDebounceInterval = 0.08
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.gaplessContinuationHealDelayForTesting = 0.08
        monitor.cacheTrackFormat(artist: "coldrain", title: "Vengeance", catalogId: "1727310749", sampleRate: 48_000.0, bitDepth: 24)
        monitor.cacheTrackFormat(artist: "MindaRyn", title: "Like Flames", catalogId: "1573895296", sampleRate: 44_100.0, bitDepth: 16)

        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-120.0)
        }
        // Outgoing 96 kHz track pre-buffers AAC 44.1 kHz for `coldrain:vengeance` (and then emits its own 96 kHz EOF teardown!)
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   Input format:  2 ch,  44100 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertNil(monitor.pendingNextTrackFormat, "Outgoing 96 kHz EOF teardown must not overwrite lossy next-track prebuffer")

        monitor.resetTrackStateSyncForTesting(
            trackKey: "coldrain:vengeance",
            catalogId: "1727310749",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        let expPrebufLossy = expectation(description: "Pre-buffered lossy self-heal")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.18) {
            monitor.queue.async { expPrebufLossy.fulfill() }
        }
        wait(for: [expPrebufLossy], timeout: 1.5)
        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertNil(monitor.getCachedFormat(artist: "coldrain", title: "Vengeance", catalogId: "1727310749"))

        // Now `coldrain:vengeance` (44.1 kHz AAC) gaplessly continues silently into `mindaryn:like flames` (cached as 44.1 kHz / 16-bit Lossless!)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-180.0)
        }
        monitor.resetTrackStateSyncForTesting(
            trackKey: "mindaryn:like flames",
            catalogId: "1573895296",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        XCTAssertFalse(monitor.currentIsLossless, "Silent AAC->AAC continuation must hold AAC even when incoming track had 44.1 kHz Lossless in cache")
        let expSilentLossy = expectation(description: "Silent AAC continuation evicts stale 44.1 kHz lossless cache")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.18) {
            monitor.queue.async { expSilentLossy.fulfill() }
        }
        wait(for: [expSilentLossy], timeout: 1.5)
        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertNil(monitor.getCachedFormat(artist: "MindaRyn", title: "Like Flames", catalogId: "1573895296"), "Silent AAC continuation must evict stale 44.1 kHz lossless cache")
    }

    func testCrossGridAAC48kVsLossless44k1AndViceVersaAcrossExplicitGaplessAndStatusOverlay() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        let prevLossyDebounce = monitor.coldLossyDebounceInterval
        monitor.isEnabled = false
        monitor.coldLossyDebounceInterval = 0.06
        monitor.clearTrackFormatCacheForTesting()
        defer {
            monitor.coldLossyDebounceInterval = prevLossyDebounce
            monitor.simulateLiveLogStreamAttachedForTesting = false
            monitor.gaplessContinuationHealDelayForTesting = nil
            monitor.isEnabled = prevEnabled
        }

        // 1. Cross-grid downgrade: Track cached as 44.1 kHz / 16-bit Lossless -> CDN delivers 48.0 kHz AAC!
        monitor.cacheTrackFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721", sampleRate: 44_100.0, bitDepth: 16)
        monitor.endExplicitTrackSwitch(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: "1835644721",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        let drain1 = expectation(description: "Drain explicit switch cross-grid 1")
        monitor.queue.async { drain1.fulfill() }
        wait(for: [drain1], timeout: 1.0)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)

        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        let exp48kAAC = expectation(description: "Cross-grid 44.1k Lossless -> 48.0k AAC self-heal")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.14) {
            monitor.queue.async { exp48kAAC.fulfill() }
        }
        wait(for: [exp48kAAC], timeout: 1.5)

        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Must switch from cached 44.1 kHz grid to live 48.0 kHz AAC grid")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertNil(monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721"))

        // Verify StatusBuilder + PipelineOverlay preserve 48000 Hz (NEVER clobbering 48 kHz AAC to hardcoded 44100 Hz!)
        let jTrack = TrackInfo(
            id: "1835644721",
            numericId: 910201,
            name: "Judgement (HYPERBEAT ver.)",
            artist: "ASH DA HERO",
            album: "HYPERBEAT",
            duration: 221.0,
            isLocal: false,
            catalogId: "1835644721"
        )
        let jSample = RawMusicAppStatusSample(
            rawState: "playing",
            rawPos: 2.5,
            vol: 100,
            dur: 221.0,
            tName: "Judgement (HYPERBEAT ver.)",
            tArtist: "ASH DA HERO",
            tAlbum: "HYPERBEAT",
            dbId: 910201,
            persistentId: "9102010000000001",
            shuf: false,
            repMode: "off",
            hasLoc: false,
            curPlNameRaw: "Очередь AMR",
            knd: "Аудиофайл Apple Music",
            bRate: 256,
            sRate: 44100,
            isFavorited: false
        )
        monitor.isEnabled = true
        let status48kAAC = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: jSample,
            isRadio: false,
            stationName: nil,
            isCustom: true,
            customQueue: [jTrack],
            customIndex: 0,
            customName: "Anime",
            storeRepMode: "off",
            origPl: nil
        )
        monitor.isEnabled = false
        XCTAssertEqual(status48kAAC.audioQuality, "AAC (256 kbps)")
        XCTAssertEqual(status48kAAC.track?.sampleRate, 48_000, "48.0 kHz AAC must report 48000 Hz, never hardcoded 44100 Hz")
        XCTAssertEqual(status48kAAC.sourceSampleRate, 48_000)
        XCTAssertEqual(status48kAAC.track?.bitDepth, 16)

        // 2. Cross-grid upgrade: Active 48.0 kHz AAC stream upgrades +2.0s later to 44.1 kHz / 16-bit Lossless (`48000 -> 44100` Hz!)
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.currentIsLossless, "48.0 kHz AAC -> 44.1 kHz ALAC must be recognized as a quality upgrade despite lower sample rate")
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
        XCTAssertEqual(monitor.getCachedFormat(artist: "ASH DA HERO", title: "Judgement (HYPERBEAT ver.)", catalogId: "1835644721")?.sampleRate, 44_100.0)

        // 3. Cross-grid lossy->lossy gapless pre-buffer: Outgoing 48.0 kHz AAC track pre-buffers 44.1 kHz AAC next track (cached as 96 kHz Lossless)
        monitor.resetTrackStateSyncForTesting(trackKey: "outgoing:48k aac")
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        let expOutLock = expectation(description: "Lock outgoing 48k AAC")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.14) {
            monitor.queue.async { expOutLock.fulfill() }
        }
        wait(for: [expOutLock], timeout: 1.5)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertFalse(monitor.currentIsLossless)

        // Pre-poison incoming track cache with 96.0 kHz Lossless; outgoing 48 kHz AAC track pre-buffers 44.1 kHz AAC 20s before EOF
        monitor.cacheTrackFormat(artist: "Suda Keina", title: "veil", catalogId: "1473452503", sampleRate: 96_000.0, bitDepth: 24)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-120.0)
        }
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   Input format:  2 ch,  44100 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            if let lp = monitor.pendingNextTrackLossyPrebuffer {
                monitor.pendingNextTrackLossyPrebuffer = (
                    sampleRate: lp.sampleRate,
                    isSpatialAtmos: lp.isSpatialAtmos,
                    timestamp: Date().addingTimeInterval(-20.0),
                    reason: lp.reason
                )
            }
        }

        // At 0.0s of `veil`, pre-buffered 44.1 kHz AAC (>= debounce old) locks IMMEDIATELY at 0.0s without sitting on 96/48 kHz!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "suda keina:veil",
            catalogId: "1473452503",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Aged cross-grid 44.1 kHz AAC prebuffer must switch immediately at 0.0s")
        XCTAssertNil(monitor.getCachedFormat(artist: "Suda Keina", title: "veil", catalogId: "1473452503"))

        // 4. Gapless continuation holding 44.1 kHz AAC -> live 48.0 kHz AAC decoder arrives right after 0.0s!
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.gaplessContinuationHealDelayForTesting = 0.25
        monitor.cacheTrackFormat(artist: "coldrain", title: "Vengeance", catalogId: "1727310749", sampleRate: 96_000.0, bitDepth: 24)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-180.0)
        }
        monitor.resetTrackStateSyncForTesting(
            trackKey: "coldrain:vengeance",
            catalogId: "1727310749",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Initially holds outgoing 44.1 kHz AAC")
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        let expCrossAAC = expectation(description: "Cross-grid 44.1k AAC -> 48.0k AAC shift")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.14) {
            monitor.queue.async { expCrossAAC.fulfill() }
        }
        wait(for: [expCrossAAC], timeout: 1.5)
        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Live 48.0 kHz AAC decoder must shift clock grid from held 44.1 kHz AAC to 48.0 kHz")
        XCTAssertNil(monitor.getCachedFormat(artist: "coldrain", title: "Vengeance", catalogId: "1727310749"))
    }

    func testCloudTrackMidSongAndStartupRateFallbacksUpdateSDMAndKeepHonestColdStartCache() {
        let monitor = BitPerfectLogMonitor.shared
        let prevLossyDebounce = monitor.coldLossyDebounceInterval
        let prevSettle = monitor.coldHLSSettleInterval
        defer {
            monitor.coldLossyDebounceInterval = prevLossyDebounce
            monitor.coldHLSSettleInterval = prevSettle
            monitor.evictCachedTrackFormat(lockedKey: "one ok rock:save yourself", catalogId: "1631270111")
        }
        monitor.coldLossyDebounceInterval = 0.08
        monitor.coldHLSSettleInterval = 0.0

        // 1. Exact `Save Yourself` (cid=1631270111) mid-track cloud fallback trace:
        //    88.2 kHz qlac (RP/MT.76) -> 14.0s mid-track fallback to 48.0 kHz qaac (RP/MT.77) -> 56.25s recovery to 48.0 kHz qlac (RP/MT.78)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:save yourself",
            catalogId: "1631270111"
        )
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca2000|RP/MT.76] subaq_buildCAAudioQueue: Creating AudioQueue (format:'qlac', sampleRate:88200, channels:2)"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca2000|RP/MT.76] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 27868420000000, mSampleTime 0 (0.000 seconds), faq->srcASBD->mSampleRate 88200"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            88_200.0
        )

        // Advance simulated lock age to +14.0s into playback
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-14.0)
        }
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0xb1e5f1400|RP/MT.77] subaq_buildCAAudioQueue: Creating AudioQueue (format:'qaac', sampleRate:48000, channels:2)"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  48000 Hz, qaac (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        // Pre-clocked `mHostTime 0` timing shim must be ignored until hardware-clocked `mHostTime > 0`
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0xb1e5f1400|RP/MT.77] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x1, mHostTime 0, mSampleTime 673723 (14.036 seconds), faq->srcASBD->mSampleRate 48000"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Pre-clocked mHostTime=0 shim must not switch before real startup sync")

        // Real hardware-clocked startup sync at mSampleTime 14.036s confirms mid-track fallback immediately!
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0xb1e5f1400|RP/MT.77] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 27868757054116, mSampleTime 673723 (14.036 seconds), faq->srcASBD->mSampleRate 48000"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Mid-track HLS fallback to 48 kHz qaac must immediately re-clock SDM to 48.0 kHz")
        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertNil(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111"),
            "Mid-track fallback to lossy qaac must evict stale 88.2 kHz cache entry"
        )
        XCTAssertNil(monitor.pendingNextTrackLossyPrebuffer, "Mid-track fallback on current song must not linger as next-track lossy prebuffer")

        // Trailing FigPlaybackReport for the same 48 kHz qaac fallback keeps 48 kHz lossy cleanly
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat qaac] [SampleRate 48000] [BitDepth 0]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertFalse(monitor.currentIsLossless)

        // +42s later (56.25s into track, >30s after fallback), HLS ABR recovers to 48.0 kHz 24-bit Lossless (RP/MT.78)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-42.0)
        }
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0xb1e5f2800|RP/MT.78] subaq_buildCAAudioQueue: Creating AudioQueue (format:'qlac', sampleRate:48000, channels:2)"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0xb1e5f2800|RP/MT.78] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 27869760000000, mSampleTime 2700000 (56.250 seconds), faq->srcASBD->mSampleRate 48000"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless, "Mid-track recovery from 48 kHz qaac back to 48 kHz qlac >30s later must restore Lossless state")
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            48_000.0
        )

        // 2. Exact `Save Yourself` cold-start triple-bounce prevention:
        //    Pre-locked from 88.2 kHz cache -> starts on 48.0 kHz qlac (RP/MT.69) -> +6.2s delayed cross-grid upgrade 48.0 -> 88.2 kHz (RP/MT.70)
        //    + retired RP/MT.69 48 kHz final timestamp read 200ms later!
        monitor.resetTrackStateSyncForTesting()
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111", sampleRate: 88_200.0, bitDepth: 24)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:save yourself",
            catalogId: "1631270111",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)

        // Cold HLS stream opens at 48.0 kHz qlac (RP/MT.69) -> self-heals live SDM and cache to 48.0 kHz
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca1000|RP/MT.69] subaq_buildCAAudioQueue: Creating AudioQueue (format:'qlac', sampleRate:48000, channels:2)"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca1000|RP/MT.69] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 27860000000000, mSampleTime 0 (0.000 seconds), faq->srcASBD->mSampleRate 48000"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            48_000.0,
            "Startup fallback from cached 88.2 kHz to 48.0 kHz must overwrite stale 88.2 kHz cache"
        )

        // +6.176s into playback, HLS upgrades cross-grid 48.0 -> 88.2 kHz (RP/MT.70)
        monitor.queue.sync {
            monitor.lastResetTimestamp = Date().addingTimeInterval(-6.2)
            monitor.lockTimestamp = Date().addingTimeInterval(-6.2)
        }
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca1800|RP/MT.70] subaq_buildCAAudioQueue: Creating AudioQueue (format:'qlac', sampleRate:88200, channels:2)"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca1800|RP/MT.70] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 27860150000000, mSampleTime 544752 (6.176 seconds), faq->srcASBD->mSampleRate 88200"
        )
        // ~206ms later, CoreMedia queries subaq_performStartupSync one final time on retired RP/MT.69 (48000 Hz)
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca1000|RP/MT.69] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 27860155000000, mSampleTime 296448 (6.176 seconds), faq->srcASBD->mSampleRate 48000"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Live SDM must switch to 88.2 kHz and ignore retired RP/MT.69 48 kHz timestamp query")
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            48_000.0,
            "Delayed (>=4s) cross-grid HLS upgrade must NOT overwrite cold-start 48.0 kHz cache with 88.2 kHz"
        )

        // When a subsequent play opens directly at 88.2 kHz at 0.0s without falling back, cache updates to 88.2 kHz!
        monitor.resetTrackStateSyncForTesting()
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:save yourself",
            catalogId: "1631270111",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            88_200.0,
            "Direct 0.0s open at 88.2 kHz must cache 88.2 kHz"
        )

        // 3. Same-track replay (`Repeat One` / `rearmUpgradeWindowForSameTrackReplay`) falling back from 88.2 -> 48.0 kHz
        monitor.rearmUpgradeWindowForSameTrackReplaySyncForTesting()
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Same-track replay fallback to 48 kHz must immediately update SDM")
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            48_000.0
        )
    }

    // MARK: - Cross-Grid HQ NOS & Zero-44.1kHz-Hop Regression Suite

    func testNoIntermediate44100HopWhileAwaitingInitialCloudTrackDecoderLock() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        let prevSimLive = monitor.simulateLiveLogStreamAttachedForTesting
        let prevTapFmt = AudioProcessTapService.shared.currentFormatSync()
        defer {
            monitor.simulateLiveLogStreamAttachedForTesting = prevSimLive
            monitor.isEnabled = prevEnabled
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Vandalize", catalogId: "1631270115")
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Uncached Next Track", catalogId: "1631270999")
            monitor.resetTrackStateSyncForTesting()
            _ = AudioProcessTapService.shared.setFormatSync(
                sampleRate: prevTapFmt.sampleRate,
                bitDepth: prevTapFmt.bitDepth,
                notifyEngineOnRateChange: false
            )
        }

        monitor.isEnabled = true
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Uncached Next Track", catalogId: "1631270999")

        // 1. Outgoing track is locked at 88.2 kHz / 24-bit
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:vandalize", catalogId: "1631270115")
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:696   Input format:  2 ch,  88200 Hz, alac (0x00000003) 24 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        _ = AudioProcessTapService.shared.setFormatSync(sampleRate: 88_200, bitDepth: 24, notifyEngineOnRateChange: false)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertFalse(monitor.isAwaitingInitialTrackFormatLock)

        // 2. Transition to uncached cloud track B -> format lock is released while awaiting ALAC/AAC decoder log
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:uncached next track", catalogId: "1631270999")
        XCTAssertTrue(monitor.isAwaitingInitialTrackFormatLock, "Monitor must mark awaiting-decoder window right after uncached track reset")
        XCTAssertNil(monitor.currentDetectedSampleRate)

        // 3. Status overlay poll during awaiting-decoder window must hold 88.2 kHz and NEVER push 44.1 kHz / 16-bit into Process Tap!
        var status = PlayerStatus(
            playerState: "playing",
            position: 0.05,
            duration: 210.0,
            audioQuality: "Определение формата…",
            track: TrackInfo(
                id: "1631270999",
                numericId: nil,
                name: "Uncached Next Track",
                artist: "ONE OK ROCK",
                album: "Luxury Disease",
                duration: 210.0,
                isLocal: false,
                sampleRate: nil,
                bitDepth: nil,
                catalogId: "1631270999"
            )
        )
        _ = PlayerStatusEngine.shared.applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: true)
        XCTAssertEqual(AudioProcessTapService.shared.currentFormatSync().sampleRate, 88_200, "Status poll must never drop Process Tap to 44.1 kHz while awaiting decoder")
        XCTAssertEqual(AudioProcessTapService.shared.currentFormatSync().bitDepth, 24)
        XCTAssertEqual(status.sourceSampleRate, 88_200)
        XCTAssertEqual(status.sourceBitDepth, 24)

        // 4. Incoming 96.0 kHz Hi-Res decoder log arrives -> transitions directly 88.2 -> 96.0 kHz with zero 44.1 kHz hop!
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:696   Input format:  2 ch,  96000 Hz, alac (0x00000003) 24 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertFalse(monitor.isAwaitingInitialTrackFormatLock)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(AudioProcessTapService.shared.currentFormatSync().sampleRate, 96_000)
    }

    func testExplicitTrackSwitchPreLockSuppressesOutgoingTeardownAndPreservesIncomingUpgrade() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        defer {
            monitor.isEnabled = prevEnabled
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Vandalize", catalogId: "1631270115")
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "When They Turn the Lights On", catalogId: "1631270116")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.isEnabled = true
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:vandalize", catalogId: "1631270115")
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:696   Input format:  2 ch,  88200 Hz, alac (0x00000003) 24 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)

        // Explicit skip begins -> queue replaced -> `play` called with cached 48.0 kHz pre-lock while keeping teardown suppression active
        monitor.beginExplicitTrackSwitch()
        monitor.preLockExpectedTrackDuringExplicitSwitch(
            trackKey: "one ok rock:when they turn the lights on",
            catalogId: "1631270116",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24,
            maxPostPlayTeardownSuppression: 0.5
        )
        monitor.queue.sync {}
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)

        // +67ms after `play` (before `com.apple.Music.playerInfo` arrives), outgoing Vandalize 88.2 kHz qlac teardown flushes through `/usr/bin/log stream`
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0xb1b896ce0) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(
            monitor.currentDetectedSampleRate,
            48_000.0,
            "Outgoing 88.2 kHz teardown decoder log before playerInfo confirmation must be suppressed"
        )

        // `playerInfo` confirms the new track -> teardown suppression ends -> real 96.0 kHz incoming stream arrives and upgrades cleanly
        monitor.endExplicitTrackSwitch(
            trackKey: "one ok rock:when they turn the lights on",
            catalogId: "1631270116",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.queue.sync {}
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:365   Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: [AudioFormat qlac] [SampleRate 96000] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
    }

    func testCrossFormatNextTrackPrebufferAfterNearEndSeekAndZeroDebounceStartupSync() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        defer {
            monitor.isEnabled = prevEnabled
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
            }
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Let Me Let You Go", catalogId: "1631270112")
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "So Far Gone", catalogId: "1631270113")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.isEnabled = true
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:let me let you go", catalogId: "1631270112")
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:696   Input format:  2 ch,  48000 Hz, alac (0x00000003) 24 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-30.0)
        }

        // User sought near the end of the 48.0 kHz track 1.0s ago; Music.app pre-buffers next track (`So Far Gone`) at 88.2 kHz
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastSeekCommandTime = Date().addingTimeInterval(-1.0)
        }
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:696   Input format:  2 ch,  88200 Hz, alac (0x00000003) 24 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Outgoing track must stay locked at 48.0 kHz")
        XCTAssertEqual(
            monitor.pendingNextTrackFormat?.sampleRate,
            88_200.0,
            "Cross-format 88.2 kHz gapless pre-buffer 1.0s after seek must be preserved in pendingNextTrackFormat"
        )

        // Also verify `subaq_performStartupSync` (`mHostTime > 0`) on an unlocked track locks in 0ms with zero 600ms debounce
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:so far gone", catalogId: "1631270113")
        monitor.queue.sync {
            monitor.pendingNextTrackFormat = nil
            monitor.isFormatLockedForCurrentTrack = false
            monitor.currentDetectedSampleRate = nil
        }
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca2000|RP/MT.81] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 28000000000000, mSampleTime 0 (0.000 seconds), faq->srcASBD->mSampleRate 88200"
        )
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack, "Audible subaq_performStartupSync on unlocked track must lock immediately with 0ms debounce")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
    }

    func testSingleOwnerDSPFormatRoutingAndTapConvergenceGuardPreventsPingPong() {
        let controller = AudioEngineController.shared
        let tap = AudioProcessTapService.shared
        let prevTapFmt = tap.currentFormatSync()
        let savedEngineState = controller.withStateLock {
            (
                controller._isPipelineActive,
                controller._cachedConfig,
                controller._isNetworkTransportActive,
                controller._sourceSampleRateHz,
                controller._isReconfiguringHardwareFlag,
                controller._syncTapInTestingEnvironmentForTesting
            )
        }
        defer {
            controller.withStateLock {
                controller._isPipelineActive = savedEngineState.0
                controller._cachedConfig = savedEngineState.1
                controller._isNetworkTransportActive = savedEngineState.2
                controller._sourceSampleRateHz = savedEngineState.3
                controller._isReconfiguringHardwareFlag = savedEngineState.4
                controller._syncTapInTestingEnvironmentForTesting = savedEngineState.5
            }
            _ = tap.setFormatSync(
                sampleRate: prevTapFmt.sampleRate,
                bitDepth: prevTapFmt.bitDepth,
                notifyEngineOnRateChange: false
            )
        }

        _ = tap.setFormatSync(sampleRate: 48_000, bitDepth: 24, notifyEngineOnRateChange: false)
        controller.withStateLock {
            controller._isPipelineActive = true
            controller._isNetworkTransportActive = false
            controller._cachedConfig = EngineConfiguration(mode: .hqNOSPCM)
            controller._sourceSampleRateHz = 48_000
            controller._isReconfiguringHardwareFlag = true
            controller._syncTapInTestingEnvironmentForTesting = true
        }

        // 1. While HQ NOS hardware reconfiguration is in flight (e.g. switching 768.0 -> 705.6 kHz),
        //    unconverged or `notifyEngineOnRateChange == false` tap callbacks must NEVER bounce rate back to AudioEngineController!
        XCTAssertFalse(
            tap.shouldPropagateConvergedTapRateToEngine(
                effectiveTarget: 48_000,
                requestedRate: 88_200,
                notifyEngineOnRateChange: false
            ),
            "Stale pre-convergence Aggregate readback (48k while targeting 88.2k) must never bounce AudioEngineController back to 48k"
        )

        // 2. When AudioEngineController finishes locking 705.6 kHz for 88.2 kHz source, `bindCaptureForActiveDSPEngine`
        //    atomically binds Process Tap to 88.2 kHz while rejecting superseded stale rates.
        controller.withStateLock {
            controller._isReconfiguringHardwareFlag = false
            controller._sourceSampleRateHz = 96_000
        }
        tap.bindCaptureForActiveDSPEngine(sampleRate: 88_200)
        XCTAssertEqual(tap.currentFormatSync().sampleRate, 48_000, "Stale 88.2 kHz bind must be ignored when engine already targets 96 kHz")

        tap.bindCaptureForActiveDSPEngine(sampleRate: 96_000)
        XCTAssertEqual(tap.currentFormatSync().sampleRate, 96_000, "Active engine rate 96 kHz must bind Process Tap cleanly after HAL lock")
    }

    func testZeroedTapAutoHealSkipsDuringCDNDecodeWaitOrAfterProvenAudioAndPlaylistSwitchSuppressesTeardown() {
        let monitor = BitPerfectLogMonitor.shared
        let tap = AudioProcessTapService.shared
        let prevEnabled = monitor.isEnabled
        let prevSimLive = monitor.simulateLiveLogStreamAttachedForTesting
        let (prevPaused, prevStaging, prevSkipTime) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.isStagingCloudTrack,
                PlaybackStateStore.shared.lastSkipTime
            )
        }
        os_unfair_lock_lock(&tap.silenceSpinLock)
        let savedTapSpin = (
            tap.lastTapCaptureStartMono,
            tap.zeroedDSPTapRebindCountForCurrentCycle,
            tap.hasDeliveredNonZeroAudioForCurrentTapCycle,
            tap.dspZeroSignalAccumulatedSec
        )
        os_unfair_lock_unlock(&tap.silenceSpinLock)
        defer {
            os_unfair_lock_lock(&tap.silenceSpinLock)
            tap.lastTapCaptureStartMono = savedTapSpin.0
            tap.zeroedDSPTapRebindCountForCurrentCycle = savedTapSpin.1
            tap.hasDeliveredNonZeroAudioForCurrentTapCycle = savedTapSpin.2
            tap.dspZeroSignalAccumulatedSec = savedTapSpin.3
            os_unfair_lock_unlock(&tap.silenceSpinLock)
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused = prevPaused
                PlaybackStateStore.shared.isStagingCloudTrack = prevStaging
                PlaybackStateStore.shared.lastSkipTime = prevSkipTime
            }
            monitor.simulateLiveLogStreamAttachedForTesting = prevSimLive
            monitor.isEnabled = prevEnabled
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")
            monitor.removeCachedFormat(artist: "coldrain", title: "Vengeance")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.isEnabled = true
        monitor.simulateLiveLogStreamAttachedForTesting = true
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.lastSkipTime = .distantPast
        }

        // Part A: Zeroed-tap auto-heal eligibility
        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        os_unfair_lock_lock(&tap.silenceSpinLock)
        tap.lastTapCaptureStartMono = nowMono - 1.5
        tap.zeroedDSPTapRebindCountForCurrentCycle = 0
        tap.hasDeliveredNonZeroAudioForCurrentTapCycle = false
        os_unfair_lock_unlock(&tap.silenceSpinLock)

        // While awaiting the incoming cloud track's first ALAC decoder log (`isAwaitingInitialTrackFormatLock == true`),
        // 1s CDN buffering silence must NOT trigger a zeroed-tap rebind on the old sample rate!
        monitor.resetTrackStateSyncForTesting(trackKey: "keina suda:veil")
        XCTAssertTrue(monitor.isAwaitingInitialTrackFormatLock)
        XCTAssertFalse(
            tap.canEvaluateZeroedDSPTapRebind(nowMono: nowMono),
            "Zeroed-tap rebind must not fire while awaiting initial CDN decoder format lock"
        )

        // Once the track format locks and a fresh tap has NOT yet delivered any non-zero audio, dead-tap auto-heal IS eligible:
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertFalse(monitor.isAwaitingInitialTrackFormatLock)
        XCTAssertTrue(
            tap.canEvaluateZeroedDSPTapRebind(nowMono: nowMono),
            "Freshly created tap producing pure zeros after format lock must be eligible for auto-heal"
        )

        // Once the tap delivers real non-zero audio (`hasDeliveredNonZeroAudioForCurrentTapCycle == true`),
        // it is proven healthy and must never falsely rebind on subsequent quiet passages or track skips!
        os_unfair_lock_lock(&tap.silenceSpinLock)
        tap.hasDeliveredNonZeroAudioForCurrentTapCycle = true
        os_unfair_lock_unlock(&tap.silenceSpinLock)
        XCTAssertFalse(
            tap.canEvaluateZeroedDSPTapRebind(nowMono: nowMono),
            "Proven active tap that already delivered audio must never falsely trigger dead-tap rebind"
        )

        // Part B: AppleScript `play_playlist` teardown suppression (`Save Yourself 88.2k -> coldrain Vengeance 48.0k`)
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:save yourself", catalogId: "1631270111")
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)

        monitor.beginExplicitTrackSwitch()
        monitor.preLockExpectedTrackDuringExplicitSwitch(
            trackKey: nil,
            maxPostPlayTeardownSuppression: 0.06
        )
        monitor.queue.sync {}

        // Outgoing `Save Yourself` 88.2 kHz teardown log flushing during `stop + play plTarget` is suppressed:
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0xb1b8bbf40) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertFalse(monitor.isFormatLockedForCurrentTrack, "Suppressed outgoing 88.2 kHz teardown must not lock onto new playlist track")

        // Post-play suppression window expires -> `coldrain:vengeance` track change arrives -> locks directly onto 48.0 kHz!
        Thread.sleep(forTimeInterval: 0.08)
        monitor.queue.sync {}
        monitor.resetTrackState(trackKey: "coldrain:vengeance")
        monitor.queue.sync {}
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0xb1beea260) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Playlist first track must lock directly onto 48.0 kHz without 88.2 kHz detour")
        XCTAssertNil(monitor.getCachedFormat(artist: "coldrain", title: "Vengeance")?.sampleRate == 88_200.0 ? 88_200.0 : nil)
        XCTAssertEqual(monitor.getCachedFormat(artist: "coldrain", title: "Vengeance")?.sampleRate, 48_000.0)
    }

    func testMadWorldHiResFastStartSegmentHolds88k2Without28sClickAndFallsBackWhenHiResNeverArrives() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        let obsId = "test.madworld.faststart.\(UUID().uuidString)"
        defer {
            monitor.removeFormatChangedObserver(id: obsId)
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.isEnabled = prevEnabled
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1786543210")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.isEnabled = true
        monitor.coldHLSSettleInterval = 0.25
        monitor.hlsHiResFastStartHoldInterval = 0.14

        // 1. Lock `ONE OK ROCK — Mad World` at 88.2 kHz / 24-bit
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:mad world", catalogId: "1786543210")
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0xb1b800010) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)

        let lock = NSLock()
        var formatSwitches: [Double] = []
        monitor.addFormatChangedObserver(id: obsId) { rate, _, _ in
            lock.lock()
            formatSwitches.append(rate)
            lock.unlock()
        }

        // 2. User presses `⏮` (`seek(to: 0.0)`) -> `rearmUpgradeWindowForSameTrackReplay`
        monitor.rearmUpgradeWindowForSameTrackReplaySyncForTesting()

        // +0.08s: FairPlay HLS opens segment 0 (`0.0–2.8s`) at 48.0 kHz ALAC fast-start
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0xb1b800100) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "FigAudioQueue: [0x9f2ca2000|RP/MT.71] subaq_performStartupSync: AudioQueueGetCurrentTime -> mFlags 0x7, mHostTime 28000000000000, mSampleTime 0 (0.000 seconds), faq->srcASBD->mSampleRate 48000"
        )
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: <0xb1ee20000|I/CVQ.01> [AudioFormat qlac] [SampleRate 48000] [BitDepth 24]"
        )

        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "88.2 kHz lock must hold across 48.0 kHz HLS segment 0 fast-start")
        XCTAssertEqual(lock.withLock { formatSwitches.count }, 0, "Zero hardware/DSP teardown allowed on 48 kHz fast-start segment")

        // +0.05s (representing +2.81s in production within 4.2s window): segment 1 upgrades to 88.2 kHz / 24-bit
        Thread.sleep(forTimeInterval: 0.05)
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: <0xb1ee20000|I/CVQ.01> [AudioFormat qlac] [SampleRate 88200] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)

        // Wait past `hlsHiResFastStartHoldInterval` (0.14s) while pumping main RunLoop to prove 0 callbacks fire
        RunLoop.current.run(until: Date().addingTimeInterval(0.18))
        monitor.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(lock.withLock { formatSwitches.count }, 0, "Zero switches at 0.08s and zero clicks at 2.81s when 88.2 kHz confirms")

        // 3. Replay where CDN/Streaming Quality genuinely dropped to 48.0 kHz (no 88.2 kHz segment arrives):
        //    after hold window expires, honestly switches hardware & heals cache to 48.0 kHz
        monitor.rearmUpgradeWindowForSameTrackReplaySyncForTesting()
        lock.withLock { formatSwitches.removeAll() }

        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0xb1b800300) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Must initially hold 88.2 kHz during fast-start window")
        XCTAssertEqual(lock.withLock { formatSwitches.count }, 0)

        RunLoop.current.run(until: Date().addingTimeInterval(0.22))
        monitor.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Must fall back to 48.0 kHz when no Hi-Res segment arrives within hold window")
        XCTAssertEqual(lock.withLock { formatSwitches }, [48_000.0])
        XCTAssertEqual(monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1786543210")?.sampleRate, 48_000.0)
    }

    func testHitlessSDMDoPAndNOSRateSwitchBridgePreservesDoPMarkersFadesSmoothlyAndBuilds260msCushion() async {
        let engine = AudioEngineController.shared
        await engine.stopPipeline()

        let savedOutWords = engine.outputRingBuffer.availableToRead
        let savedCapFrames = engine.captureRingBuffer.availableFramesToRead
        _ = savedOutWords
        _ = savedCapFrames
        defer {
            engine.captureRingBuffer.reset()
            engine.outputRingBuffer.reset()
            engine.dopPackerState.reset()
        }

        engine.captureRingBuffer.reset()
        engine.outputRingBuffer.reset()
        engine.dopPackerState.reset()
        engine.setSilentStandby(false)

        // Seed 512 frames of non-zero stereo waveform into `captureRingBuffer` (simulating live mid-track audio right before rate switch)
        let seedFrames = 512
        var leftSeed = [Float](repeating: 0.0, count: seedFrames)
        var rightSeed = [Float](repeating: 0.0, count: seedFrames)
        for i in 0..<seedFrames {
            let phase = (2.0 * Double.pi * 1000.0 * Double(i)) / 48_000.0
            leftSeed[i] = Float(0.55 * sin(phase))
            rightSeed[i] = Float(0.55 * cos(phase))
        }
        leftSeed.withUnsafeBufferPointer { lPtr in
            rightSeed.withUnsafeBufferPointer { rPtr in
                _ = engine.captureRingBuffer.writePlanar(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frames: seedFrames)
            }
        }

        let dopCfg = EngineConfiguration(
            mode: .sdmDoP,
            dsdRate: .dsd128,
            clockPolicy: .strictSACD44k1
        )
        let prevDoPRoute = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 48_000,
            configuration: dopCfg
        )
        XCTAssertEqual(prevDoPRoute.effectiveMode, .sdmDoP)

        // Pre-write 10 DoP frames so `dopPackerState` is mid-stream before the hitless rate switch
        await engine.prefillOutputSilence(route: prevDoPRoute, frames: 10)

        await engine.bridgeHitlessTransitionTailAndCushion(
            prevRoute: prevDoPRoute,
            cfg: dopCfg,
            isLocalNativeDSD: false,
            minimumCushionMs: 260
        )

        let totalWords = engine.outputRingBuffer.availableToRead
        let totalDoPFrames = totalWords / 2
        let expectedMinFrames = (prevDoPRoute.dopCarrierRateHz * 260) / 1_000
        XCTAssertGreaterThanOrEqual(
            totalDoPFrames,
            expectedMinFrames,
            "Hitless DoP transition must build >= 260ms ring buffer cushion to bridge ~195ms AMRHiResBridge + Process Tap switch with 0 underruns"
        )

        // Verify 100% unbroken `0x05 <-> 0xFA` DoP marker alternation across pre-existing frames + fade-out + SDM ring-down + silence cushion!
        var readBuf = [Int32](repeating: 0, count: totalWords)
        let readCount = readBuf.withUnsafeMutableBufferPointer { ptr in
            engine.outputRingBuffer.read(into: ptr.baseAddress!, count: totalWords)
        }
        XCTAssertEqual(readCount, totalWords)

        var expectedMarker: UInt32 = 0x05
        var markerViolations = 0
        for frameIdx in 0..<totalDoPFrames {
            let wordL = UInt32(bitPattern: readBuf[frameIdx * 2])
            let wordR = UInt32(bitPattern: readBuf[frameIdx * 2 + 1])
            let markerL = (wordL >> 24) & 0xFF
            let markerR = (wordR >> 24) & 0xFF
            if markerL != expectedMarker || markerR != expectedMarker {
                markerViolations += 1
            }
            expectedMarker = (expectedMarker == 0x05) ? 0xFA : 0x05
        }
        XCTAssertEqual(markerViolations, 0, "DoP 0x05/0xFA markers must alternate without a single break across fade-out and silence cushion")
    }

    func testMusicTransportHoldAcrossCrossGridHardwareClockLockPreservesIntroAndPlayingStatus() {
        let controller = AudioEngineController.shared
        let mockApp = MockClockLockMusicApp()
        mockApp.playerState = .playing
        mockApp.playerPosition = 0.02

        let prevMock = MusicAppProvider.shared.mockMusicAppForTesting
        let savedStore = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.isStagingCloudTrack,
                PlaybackStateStore.shared.isActivelyStagingInBuffer,
                PlaybackStateStore.shared.isRadioPlayback,
                PlaybackStateStore.shared.activeOverlapTransition
            )
        }
        defer {
            controller.setHoldingTransportForHardwareClockLockForTesting(false)
            MusicAppProvider.shared.mockMusicAppForTesting = prevMock
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused = savedStore.0
                PlaybackStateStore.shared.isStagingCloudTrack = savedStore.1
                PlaybackStateStore.shared.isActivelyStagingInBuffer = savedStore.2
                PlaybackStateStore.shared.isRadioPlayback = savedStore.3
                PlaybackStateStore.shared.activeOverlapTransition = savedStore.4
            }
        }

        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.isActivelyStagingInBuffer = false
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.activeOverlapTransition = nil
        }

        // 1. Cross-grid USB DAC clock relock (`768.0 -> 705.6 kHz`) pauses Music.app at 0.02s without seeking
        XCTAssertTrue(controller.acquireMusicTransportHoldForClockLockIfNeeded(allowInTesting: true))
        XCTAssertTrue(controller.isHoldingTransportForHardwareClockLock)
        XCTAssertEqual(mockApp.playerState, .paused)
        XCTAssertEqual(mockApp.pauseCallCount, 1)
        XCTAssertEqual(mockApp.playerPosition, 0.02, accuracy: 0.0001)
        XCTAssertTrue(AudioProcessTapService.shared.isTrackTransitionOrAwaitingDecoderInFlight())

        // 2. While holding transport for DAC clock lock, PlayerStatusEngine keeps UI `playerState == "playing"`
        let sample = RawMusicAppStatusSample(
            rawState: "paused",
            rawPos: 0.02,
            dur: 185.0,
            tName: "Mad World",
            tArtist: "ONE OK ROCK",
            tAlbum: "Luxury Disease"
        )
        let assembled = PlayerStatusEngine.shared.assemblePlayerStatusLocked(
            sample: sample,
            isRadio: false,
            stationName: nil,
            isCustom: false,
            customQueue: [],
            customIndex: 0,
            customName: nil,
            storeRepMode: "off",
            origPl: nil
        )
        XCTAssertEqual(assembled.playerState, "playing", "UI must remain 'playing' during transient DAC clock relock transport hold")

        // 3. Releasing transport hold after Process Tap bind resumes Music.app right from 0.02s (`0.00s` skipped!)
        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        XCTAssertFalse(controller.isHoldingTransportForHardwareClockLock)
        XCTAssertEqual(mockApp.playerState, .playing)
        XCTAssertEqual(mockApp.playpauseCallCount, 1)

        // 4. If user explicitly pressed Pause during the DAC clock relock, releasing hold must NOT unpause Music.app
        XCTAssertTrue(controller.acquireMusicTransportHoldForClockLockIfNeeded(allowInTesting: true))
        XCTAssertEqual(mockApp.playerState, .paused)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = true
        }
        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        XCTAssertFalse(controller.isHoldingTransportForHardwareClockLock)
        XCTAssertEqual(mockApp.playerState, .paused, "Explicit user pause during DAC clock lock must be honored")
        XCTAssertEqual(mockApp.playpauseCallCount, 1)
    }

    func testNaturalEndOfTrackCrossGridBitPerfectUSBDACSwitchWithExternalAmpEliminatesClickAndRestoresOrder() {
        let mgr = CoreAudioDeviceManager.shared
        let controller = AudioEngineController.shared
        let tap = AudioProcessTapService.shared
        let amp = ExternalAmpTCPController.shared
        let mockApp = MockClockLockMusicApp()
        mockApp.playerState = .playing
        mockApp.playerPosition = 0.02

        let prevMock = MusicAppProvider.shared.mockMusicAppForTesting
        let prevGuardEnabled = mgr.isMutingGuardEnabled
        let prevGuardMs = mgr.mutingGuardDurationMs
        let prevVolumeLock = PlaybackStateStore.shared.isVolumeLockedTo100
        let prevDLNAUID = DLNADiscoveryManager.shared.activeRendererUID
        let savedAmp = amp.lock.withLock { (amp._isEnabled, amp._host, amp._currentVolume, amp._cachedVolumeLockedTo100) }
        let savedStore = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.isStagingCloudTrack,
                PlaybackStateStore.shared.isActivelyStagingInBuffer,
                PlaybackStateStore.shared.isRadioPlayback,
                PlaybackStateStore.shared.activeOverlapTransition,
                PlaybackStateStore.shared.scheduledSmartTransitionStart,
                PlaybackStateStore.shared.isDLNAMuted
            )
        }

        defer {
            mgr.mutingGuardLock.withLock {
                mgr.allowLiveSoftwareMuteInTesting = false
            }
            mgr.isMutingGuardEnabled = prevGuardEnabled
            mgr.mutingGuardDurationMs = prevGuardMs
            controller.setHoldingTransportForHardwareClockLockForTesting(false)
            tap.resumePassiveTapAfterOutputRateSwitchSync(allowInTesting: true)
            tap.setPassiveAnalysisEnabled(false)
            tap.setMutingGuardZeroFill(false)
            MusicAppProvider.shared.mockMusicAppForTesting = prevMock
            DLNADiscoveryManager.shared.activeRendererUID = prevDLNAUID
            PlaybackStateStore.shared.isVolumeLockedTo100 = prevVolumeLock
            amp.lock.withLock {
                amp._isEnabled = savedAmp.0
                amp._host = savedAmp.1
                amp._currentVolume = savedAmp.2
                amp._cachedVolumeLockedTo100 = savedAmp.3
            }
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused = savedStore.0
                PlaybackStateStore.shared.isStagingCloudTrack = savedStore.1
                PlaybackStateStore.shared.isActivelyStagingInBuffer = savedStore.2
                PlaybackStateStore.shared.isRadioPlayback = savedStore.3
                PlaybackStateStore.shared.activeOverlapTransition = savedStore.4
                PlaybackStateStore.shared.scheduledSmartTransitionStart = savedStore.5
                PlaybackStateStore.shared.isDLNAMuted = savedStore.6
            }
        }

        // Exact user state on natural transition `So Far Gone (88.2 kHz)` -> `Prove (48.0 kHz)` on USB DAC + External TCP Amp:
        // - Volume Lock 100% ON, ExternalAmpTCPController active at volume 42
        // - QueueManager.completeNaturalForwardQueueAdvance set `activeOverlapTransition` (with `scheduledSmartTransitionStart == nil`)
        // - Passive SpectralIntegrityAnalyzer tap active at 88.2 kHz
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        DLNADiscoveryManager.shared.activeRendererUID = nil
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        amp.lock.withLock {
            amp._isEnabled = true
            amp._host = "192.0.2.55"
            amp._currentVolume = 42
            amp._cachedVolumeLockedTo100 = true
        }
        XCTAssertTrue(amp.isActive)

        let incomingProve = TrackInfo(
            id: "1631270125",
            numericId: nil,
            name: "Prove",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            duration: 215.0,
            catalogId: "1631270125"
        )
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.isActivelyStagingInBuffer = false
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.isDLNAMuted = false
            PlaybackStateStore.shared.scheduledSmartTransitionStart = nil
            PlaybackStateStore.shared.activeOverlapTransition = OverlapTransitionSnapshot(
                outgoingName: "So Far Gone",
                incomingTrack: incomingProve,
                startedAt: Date(),
                initialPosition: 0.0
            )
        }

        tap.runSyncOnQueue {
            tap.isPassiveAnalysisActive = true
            tap.sampleRate = 88_200
            tap.bitDepth = 24
        }

        mgr.isMutingGuardEnabled = true
        mgr.mutingGuardDurationMs = 100
        mgr.mutingGuardLock.withLock {
            mgr.allowLiveSoftwareMuteInTesting = true
        }

        let releaseExp = expectation(description: "Natural cross-grid USB DAC click-free switch completes")
        var volumeDuringSwitch = -1
        var savedUIVolumeDuringSwitch: Int? = nil
        var holdActiveDuringSwitch = false
        var tapDeferredDuringSwitch = false
        var lockEnforceBlockedDuringSwitch = true

        // Execute on background queue (matching BitPerfectLogMonitor.queue `!Thread.isMainThread`)
        DispatchQueue.global(qos: .userInitiated).async {
            let suspendedTap = tap.suspendPassiveTapForOutputRateSwitchSync(
                targetSampleRate: 48_000,
                targetBitDepth: 24,
                allowInTesting: true
            )
            mgr.performClickFreeSwitchCycle(
                deviceID: 92,
                fromRate: 88_200.0,
                toRate: 48_000.0,
                isExternalDAC: true,
                isTargetingDefaultOutput: true,
                didSuspendPassiveTap: suspendedTap,
                targetBitDepth: 24,
                switchOperation: {
                    mockApp.recordEvent("switch:48000")
                    volumeDuringSwitch = mockApp.soundVolume
                    savedUIVolumeDuringSwitch = mgr.savedPreGuardVolumeForUI
                    holdActiveDuringSwitch = controller.isHoldingTransportForHardwareClockLock
                    tapDeferredDuringSwitch = tap.isPassiveTapCurrentlyDeferredForTesting
                    // Volume Lock 100% periodic watchdog must NOT fight `soundVolume = 0` during guard!
                    lockEnforceBlockedDuringSwitch = !PlaybackTransportController.shared.checkAndEnforceVolumeLock()
                },
                completion: {
                    releaseExp.fulfill()
                }
            )
        }

        waitForExpectations(timeout: 2.0)

        XCTAssertEqual(volumeDuringSwitch, 0, "Music.app digital PCM feed must zero before USB DAC clock flip even when ExternalAmpTCPController is active")
        XCTAssertEqual(savedUIVolumeDuringSwitch, 100, "UI pre-guard volume snapshot must stay masked at 100%")
        XCTAssertEqual(amp.currentVolume, 42, "External TCP amplifier listening volume must never be touched during DAC sample-rate guard")
        XCTAssertTrue(holdActiveDuringSwitch, "Music.app playhead must be held across cross-grid USB DAC clock relock even with natural activeOverlapTransition")
        XCTAssertTrue(tapDeferredDuringSwitch, "Passive CATapDescription must stay detached while USB DAC clock settles")
        XCTAssertTrue(lockEnforceBlockedDuringSwitch, "checkAndEnforceVolumeLock must stand down while DAC Muting Guard is active")

        XCTAssertFalse(mgr.isMutingGuardActive)
        XCTAssertFalse(controller.isHoldingTransportForHardwareClockLock)
        XCTAssertFalse(tap.isPassiveTapCurrentlyDeferredForTesting)
        XCTAssertEqual(tap.sampleRate, 48_000)
        XCTAssertEqual(mockApp.soundVolume, 100)
        XCTAssertEqual(mockApp.playerState, .playing)

        // Verify strict causal ordering:
        // 1) Digital volume ramps to 0 -> 2) Transport pauses at 0.0 -> 3) USB DAC switches to 48 kHz ->
        // 4) Unity 100% volume restored while paused -> 5) Transport unpauses cleanly at 48 kHz!
        let events = mockApp.recordedEvents()
        XCTAssertEqual(
            events,
            ["volume:0", "pause", "switch:48000", "volume:100", "playpause"],
            "Unexpected click-free switch event sequence: \(events)"
        )

        // Also verify that a genuine scheduled AutoMix crossfade (`scheduledSmartTransitionStart != nil`) still suppresses transport pause
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.scheduledSmartTransitionStart = 205.0
        }
        XCTAssertFalse(
            controller.acquireMusicTransportHoldForClockLockIfNeeded(allowInTesting: true),
            "Transport hold must not pause Music.app during an active scheduled AutoMix crossfade"
        )
    }

    func testRealtimeIOProcDoPToPCMHardwareUnlatchSequenceClearsDoPLatchWithoutUnderrun() {
        let ring = SPSCAtomicRingBuffer(capacityWords: 16_384)
        var packer = DoPPackerState(altMarker: false)
        var seedWords = [Int32](repeating: 0, count: 1024)
        seedWords.withUnsafeMutableBufferPointer { ptr in
            packer.fillSilenceS32(into: ptr.baseAddress!, stereoFrameCount: 512)
            _ = ring.write(from: ptr.baseAddress!, count: 1024)
        }
        XCTAssertEqual(ring.underrunCount, 0)

        let rawCtx = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<RealtimeIOContext>.stride,
            alignment: 64
        )
        let ctxPtr = rawCtx.initializeMemory(as: RealtimeIOContext.self, repeating: RealtimeIOContext(), count: 1)
        defer {
            ctxPtr.pointee.deallocateScratch()
            rawCtx.deallocate()
        }

        ctxPtr.pointee.ringView = ring.rawView
        ctxPtr.pointee.isDoPModeFlag = 1
        ctxPtr.pointee.physicalFormatRaw = HALPhysicalStreamFormat.signedInt32LE.rawValue
        ctxPtr.pointee.fallbackDoPState = DoPPackerState(altMarker: false)
        amr_atomic_store_u64_relaxed(ctxPtr.callbackTickCountAtomicPtr, 0)
        amr_atomic_store_u32_release(ctxPtr.transitionOverrideAtomicPtr, HALTransitionOverrideMode.normal.rawValue)

        let stereoFrames = 128
        let byteLen = stereoFrames * 2 * MemoryLayout<Int32>.stride
        let outWords = UnsafeMutablePointer<Int32>.allocate(capacity: stereoFrames * 2)
        defer { outWords.deallocate() }

        var dummyTS = AudioTimeStamp()
        var emptyInABL = AudioBufferList()
        var outABL = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 2,
                mDataByteSize: UInt32(byteLen),
                mData: UnsafeMutableRawPointer(outWords)
            )
        )

        // 1. Normal DoP tick: consumes 128 stereo frames from `ring` and stamps alternating `0x05 <-> 0xFA` markers
        _ = realtimeHALAudioIOProc(92, &dummyTS, &emptyInABL, &dummyTS, &outABL, &dummyTS, rawCtx)
        XCTAssertEqual(amr_atomic_load_u64_relaxed(ctxPtr.callbackTickCountAtomicPtr), 1)
        XCTAssertEqual(ring.availableToRead, (512 - 128) * 2)
        XCTAssertEqual((UInt32(bitPattern: outWords[0]) >> 24) & 0xFF, 0x05)
        XCTAssertEqual((UInt32(bitPattern: outWords[2]) >> 24) & 0xFF, 0xFA)

        // 2. Phase 1 (`dopZeroDCSettle`): outputs neutral `0x69` DoP zero-DC silence with continuous `0x05/0xFA` phase,
        // without draining `ring` or incrementing `underrunCount`
        amr_atomic_store_u32_release(ctxPtr.transitionOverrideAtomicPtr, HALTransitionOverrideMode.dopZeroDCSettle.rawValue)
        _ = realtimeHALAudioIOProc(92, &dummyTS, &emptyInABL, &dummyTS, &outABL, &dummyTS, rawCtx)
        XCTAssertEqual(ring.availableToRead, (512 - 128) * 2, "dopZeroDCSettle must not race or drain SPSC ring")
        XCTAssertEqual(ring.underrunCount, 0)
        var expectedMarker: UInt32 = 0x05
        for f in 0..<stereoFrames {
            let wL = UInt32(bitPattern: outWords[f * 2])
            let wR = UInt32(bitPattern: outWords[f * 2 + 1])
            XCTAssertEqual((wL >> 24) & 0xFF, expectedMarker)
            XCTAssertEqual((wR >> 24) & 0xFF, expectedMarker)
            XCTAssertEqual(wL & 0x00FF_FFFF, 0x0069_6900)
            XCTAssertEqual(wR & 0x00FF_FFFF, 0x0069_6900)
            expectedMarker = (expectedMarker == 0x05) ? 0xFA : 0x05
        }

        // 3. Phase 2 (`pcmZeroUnlatch`): outputs pure `0x00000000` PCM zeros (MSB = `0x00`, breaking `0x05/0xFA` latch on XMOS/AK4493S)
        // even while `isDoPModeFlag == 1` on the stable 705.6 kHz crystal before `AudioDeviceStop` & crystal switch to 768.0 kHz!
        amr_atomic_store_u32_release(ctxPtr.transitionOverrideAtomicPtr, HALTransitionOverrideMode.pcmZeroUnlatch.rawValue)
        _ = realtimeHALAudioIOProc(92, &dummyTS, &emptyInABL, &dummyTS, &outABL, &dummyTS, rawCtx)
        XCTAssertEqual(amr_atomic_load_u64_relaxed(ctxPtr.callbackTickCountAtomicPtr), 3)
        XCTAssertEqual(ring.underrunCount, 0)
        for i in 0..<(stereoFrames * 2) {
            XCTAssertEqual(outWords[i], 0, "pcmZeroUnlatch must emit 100% pure 0x00000000 PCM words with MSB 0x00")
        }
    }

    func testFreeThem48kDoPToHQNOS768kSincMWaveformIntegrityAndZeroArtifacts() {
        // Reproduces `ONE OK ROCK — Free Them (feat. Teddy Swims)` (`48.0 kHz / 24-bit`):
        // Pass 1: `DoP` (`48.0 kHz -> 11.2896 MHz`, SACD 44.1k carrier `705.6 kHz` via 256-tap ASRC)
        // Pass 2: Live switch to `HQ NOS PCM` (`48.0 kHz -> 768.0 kHz`, UPOLS `R=8` + `HB127` + `ZOH` + `TruePeakLimiter` + `LNS15 24-bit`)
        let oversampler = MetalOverlapSaveOversampler(
            phaseMode: .linearPhase,
            tapsPerPhase: 2048, // Exercises direct UPOLS FP64 (`usesDirectUPOLSEngine == true`, `P = 4`, `R = 8`)
            maxInputFrames: 1024
        )
        XCTAssertTrue(oversampler.usesDirectUPOLSEngine)

        let tileFrames = 512
        let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: tileFrames)
        let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: tileFrames * 256 + 64)

        // 1. Run 4 tiles in `DoP` (`48,000 Hz -> 11,289,600 Hz`, ASRC path) with hot +1.8 dBTP rock waveform
        for tile in 0..<4 {
            for i in 0..<tileFrames {
                let n = tile * tileFrames + i
                let t = Double(n) / 48_000.0
                inBuf.left[i] = 0.65 * sin(2.0 * Double.pi * 997.0 * t) + 0.25 * sin(2.0 * Double.pi * 7_500.0 * t)
                inBuf.right[i] = 0.65 * cos(2.0 * Double.pi * 997.0 * t) + 0.25 * cos(2.0 * Double.pi * 7_500.0 * t)
            }
            let dopFrames = oversampler.oversampleStereoBlock(
                inputL: inBuf.left,
                inputR: inBuf.right,
                inputFrames: tileFrames,
                inputRateHz: 48_000,
                targetRateHz: 11_289_600,
                outputBuffer: outBuf
            )
            XCTAssertGreaterThan(dopFrames, 110_000)
        }

        // 2. Live switch `DoP -> HQ NOS PCM` (`48,000 Hz -> 768,000 Hz`, `headroomDB = -0.5`, `ZOH = on`, `ISP = on`, `LNS15 24-bit`)
        let headroom = HeadroomISPProcessor(headroomDB: -0.5, ispProtectionEnabled: true)
        headroom.reset()
        oversampler.phaseMode = .linearPhase
        oversampler.reset()
        var zoh = NOSZOHCompensator()
        zoh.reset()
        let limiter = NOSTruePeakOversampledLimiter(sampleRateHz: 768_000)
        limiter.updateSampleRate(768_000)
        limiter.reset()
        var quantL = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 24, sampleRateHz: 768_000, seed: 0x9E37_79B9_7F4A_7C15)
        var quantR = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 24, sampleRateHz: 768_000, seed: 0xD1B5_4A32_D192_ED03)
        quantL.reset()
        quantR.reset()
        var fade = CosineFadeEnvelope()
        fade.triggerFadeIn(sampleRate: 48_000.0, durationMs: 20.0)

        let capGain = AudioEngineController.computeModeSafeHeadroomCapGain(
            effectiveMode: .hqNOSPCM,
            inputRateHz: 48_000,
            targetRateHz: 768_000,
            deClipMode: .off,
            zohEnabled: true
        )

        var packedOut = [Int32](repeating: 0, count: tileFrames * 16 * 2)
        var prevSampleL = 0.0
        var prevSampleR = 0.0
        var maxStepDelta = 0.0
        var steadyStatePeakL = 0.0

        for tile in 0..<12 {
            for i in 0..<tileFrames {
                let n = tile * tileFrames + i
                let t = Double(n) / 48_000.0
                inBuf.left[i] = 0.85 * sin(2.0 * Double.pi * 1_000.0 * t)
                inBuf.right[i] = 0.85 * cos(2.0 * Double.pi * 1_000.0 * t)
            }
            headroom.processPlanarDoubleInPlace(
                left: inBuf.left,
                right: inBuf.right,
                frameCount: tileFrames,
                maxLinearGainCap: capGain,
                applyPreISPStage: false
            )
            for i in 0..<tileFrames {
                let g = fade.nextGain()
                if g < 0.999999 {
                    inBuf.left[i] *= g
                    inBuf.right[i] *= g
                }
            }

            let nosFrames = oversampler.oversampleStereoBlock(
                inputL: inBuf.left,
                inputR: inBuf.right,
                inputFrames: tileFrames,
                inputRateHz: 48_000,
                targetRateHz: 768_000,
                outputBuffer: outBuf
            )
            XCTAssertEqual(nosFrames, tileFrames * 16, "48 kHz -> 768 kHz UPOLS R=8 + HB127 must produce exact 16x frames")

            zoh.processStereoInPlace(left: outBuf.left, right: outBuf.right, frameCount: nosFrames, phaseMode: .linearPhase)
            limiter.processStereoInPlace(left: outBuf.left, right: outBuf.right, frameCount: nosFrames)

            packedOut.withUnsafeMutableBufferPointer { dst in
                NOSPCMDitherQuantizer.quantizeStereoBlock(
                    left: outBuf.left,
                    right: outBuf.right,
                    frameCount: nosFrames,
                    quantizerL: &quantL,
                    quantizerR: &quantR,
                    interleavedOut: dst.baseAddress!
                )
            }

            let normScale = 1.0 / 2_147_483_648.0
            for f in 0..<nosFrames {
                let wL = packedOut[f * 2]
                let wR = packedOut[f * 2 + 1]
                // 24-bit ladder in S32_LE must keep bottom 8 bits strictly zero
                XCTAssertEqual(wL & 0xFF, 0)
                XCTAssertEqual(wR & 0xFF, 0)

                let sL = Double(wL) * normScale
                let sR = Double(wR) * normScale
                let dL = abs(sL - prevSampleL)
                let dR = abs(sR - prevSampleR)
                maxStepDelta = max(maxStepDelta, max(dL, dR))
                if tile >= 8 {
                    steadyStatePeakL = max(steadyStatePeakL, abs(sL))
                }
                prevSampleL = sL
                prevSampleR = sR
            }
        }

        // For a 1 kHz sine at 768 kHz (`2*pi*1000/768000 = 0.00818`), adjacent sample delta must stay smooth (< 0.02, zero spikes/clicks!)
        XCTAssertLessThan(maxStepDelta, 0.02, "768 kHz HQ NOS waveform after DoP switch must have 0 step discontinuities or clicks")
        XCTAssertGreaterThan(steadyStatePeakL, 0.75, "Steady-state 1 kHz tone must pass cleanly at expected -0.5 dB headroom amplitude")
        XCTAssertLessThanOrEqual(steadyStatePeakL, 1.0)
    }

    func testHardwareReconfigSameFormatDecoderLogDoesNotPollutePendingNextTrackPrebuffer() {
        let monitor = BitPerfectLogMonitor.shared
        let controller = AudioEngineController.shared
        let savedUserPaused = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused }
        defer {
            controller.setHardwareReconfigurationInFlightForTesting(false)
            controller.setHoldingTransportForHardwareClockLockForTesting(false)
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused = savedUserPaused
            }
        }

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
        }

        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:free them (feat. teddy swims)",
            catalogId: "1631270130"
        )
        monitor.handleLine(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x911dfd620) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-12.0)
            XCTAssertNil(monitor.pendingNextTrackFormat)
        }

        // 1. Mid-track `DoP -> NOS` hardware reconfiguration triggers a duplicate `48.0 kHz` decoder log (`amr.log:1480, 1580`):
        // must NOT pollute `pendingNextTrackFormat`!
        controller.setHardwareReconfigurationInFlightForTesting(true)
        monitor.handleLine(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x9122959a0) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            XCTAssertNil(
                monitor.pendingNextTrackFormat,
                "Self-induced same-format decoder log during DSP hardware reconfiguration must NOT pollute pendingNextTrackFormat"
            )
        }

        // 2. Genuine cross-format next-track gapless prebuffer (`88.2 kHz` for `Mad World` / `Save Yourself`) MUST still be captured!
        monitor.handleLine(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x91233ece0) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 88_200.0)
            XCTAssertEqual(monitor.pendingNextTrackFormat?.bitDepth, 24)
        }
    }

    func testMadWorldUPnPNativeDSDZeroWrongGridOn48kTo88k2TransitionAndPreviousReplay() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        let prevSimLive = monitor.simulateLiveLogStreamAttachedForTesting
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        let prevEngineCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let obsId = "test.madworld.upnp.dsd512.\(UUID().uuidString)"
        defer {
            monitor.removeFormatChangedObserver(id: obsId)
            AudioEngineController.shared.withStateLock {
                AudioEngineController.shared._cachedConfig = prevEngineCfg
            }
            monitor.simulateLiveLogStreamAttachedForTesting = prevSimLive
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.isEnabled = prevEnabled
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125")
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.isEnabled = true
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.coldHLSSettleInterval = 0.25
        monitor.hlsHiResFastStartHoldInterval = 0.20

        AudioEngineController.shared.withStateLock {
            AudioEngineController.shared._cachedConfig = EngineConfiguration(
                mode: .sdmDoP,
                dsdRate: .dsd512,
                clockPolicy: .adaptiveDualGrid
            )
        }

        let upnpNativeDSDRenderer = DiscoveredDLNARenderer(
            id: "uuid:sdm-upnp-native-dsd-test",
            friendlyName: "SDM Audio Transport",
            manufacturer: "SDM Audio",
            modelName: "sdm-ctl UPnP/AV Renderer",
            locationURL: URL(string: "http://192.168.1.22:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.22:49152/upnp/control/AVTransport1"),
            renderingControlURL: URL(string: "http://192.168.1.22:49152/upnp/control/RenderingControl1"),
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff",
            supportsHiResNOS: true,
            sinkProtocolInfo: "http-get:*:audio/x-dff:*,http-get:*:audio/x-dsf:*,http-get:*:audio/wav:*"
        )

        // Pre-populate verified catalog cache for `Mad World` (`88.2 kHz / 24-bit`, `22.5792 MHz` DSD512)
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129", sampleRate: 88_200.0, bitDepth: 24)

        // 1. Outgoing track `Prove` plays at `48.0 kHz / 24-bit` (`24.576 MHz` DSD512) for 3 minutes
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:prove", catalogId: "1631270125")
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0x912000100) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-180.0)
        }
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)

        let lock = NSLock()
        var formatSwitches: [Double] = []
        monitor.addFormatChangedObserver(id: obsId) { rate, _, _ in
            lock.lock()
            formatSwitches.append(rate)
            lock.unlock()
        }

        // 2. Natural advance `Prove (48.0 kHz) -> Mad World (88.2 kHz)` (`amr.log:3278-3325`):
        //    `pendingNextTrackFormat` is nil because FairPlay HLS shares the 48.0 kHz / 24-bit AudioQueue for Segment 0 (`0..2.37s`).
        //    AMR MUST lock `88.2 kHz` (`22.5792 MHz`) IMMEDIATELY at `0.00s` with 0 ms on `24.576 MHz`!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1631270129",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Mad World must lock 88.2 kHz immediately at 0.00s instead of holding Prove's 48.0 kHz")
        let initialSpec = DLNADiscoveryManager.shared.resolveExpectedOutboundStreamSpec(
            inputSampleRate: Int((monitor.currentDetectedSampleRate ?? 0).rounded()),
            bitDepth: monitor.currentDetectedBitDepth ?? 24,
            renderer: upnpNativeDSDRenderer
        )
        XCTAssertEqual(initialSpec.outPath, "/stream/live.dff")
        XCTAssertEqual(initialSpec.outRate, 22_579_200, "UPnP HTTP Native DSD512 must immediately stream 22.5792 MHz (44.1k grid), never 24.576 MHz")
        XCTAssertEqual(lock.withLock { formatSwitches }, [88_200.0])

        // Segment-0 `48.0 kHz` FigPlaybackReport arrives during startup -> held under fast-start shield, 0 switches to 48 kHz!
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: <0x90fb42a00|I/SSE.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)

        // Segment-1 `88.2 kHz` FigPlaybackReport confirms Hi-Res authoritatively -> 0 extra stream switches!
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: <0x90fb42a00|I/SSE.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 88200] [BitDepth 24]"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(lock.withLock { formatSwitches }, [88_200.0], "Zero 48 -> 88.2 -> 48 -> 88.2 kHz bounces allowed")

        // 3. Pressing `previous` (`seek(to: 0.0)`) on `Mad World` (`amr.log:3327-3331` & `3389-3393`):
        //    Exact live log sequence: `48000 Hz qlac` -> +16ms `88200 Hz qlac` -> +30ms `FigPlaybackReport 48000 Hz` -> +60ms poll re-arm!
        lock.withLock { formatSwitches.removeAll() }
        monitor.rearmUpgradeWindowForSameTrackReplaySyncForTesting()

        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x9122cf100) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x9122cff40) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: <0x90fb42a00|I/SSE.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        // Simulate PlayerStatusEngine's +400ms poll calling `rearmUpgradeWindowForSameTrackReplay()` after `16.1s -> 0.1s`
        monitor.rearmUpgradeWindowForSameTrackReplay()
        monitor.queue.sync {}

        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Confirmed 88.2 kHz Segment-1 decoder must shield trailing 48.0 kHz Segment-0 FigPlaybackReport")
        RunLoop.current.run(until: Date().addingTimeInterval(0.26))
        monitor.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Must remain at 88.2 kHz / 22.5792 MHz past fast-start hold window")
        XCTAssertEqual(lock.withLock { formatSwitches.count }, 0, "Zero switches to 24.576 MHz allowed on Mad World previous/replay")
    }

    func testPendingNextTrackPrebufferHiResShieldsTrailingSegment0FigPlaybackReport() {
        let monitor = BitPerfectLogMonitor.shared
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        defer {
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.pendingNextTrackFormat = nil
            monitor.simulateLiveLogStreamAttachedForTesting = false
        }

        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.coldHLSSettleInterval = 0.25
        monitor.hlsHiResFastStartHoldInterval = 0.20

        var observedRates: [Double] = []
        let lock = NSLock()
        monitor.onFormatChanged = { rate, _, _ in
            lock.withLock { observedRates.append(rate) }
        }

        // 1. Outgoing track `Prove` locks at 48.0 kHz / 24-bit and pre-buffers incoming `Mad World` (88.2 kHz / 24-bit)
        monitor.pendingNextTrackFormat = nil
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x90ab11000) Input format:  2 ch,  48000 Hz, alac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        monitor.pendingNextTrackFormat = (sampleRate: 88_200.0, bitDepth: 24, timestamp: Date())

        lock.withLock { observedRates.removeAll() }

        // 2. Natural EOF transition into `Mad World` where `PendingNextTrackPrebuffer` wins the reset race (`amr.log 16:58:41.752`)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1640000118",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // 3. +43 ms later (`amr.log 16:58:42.957`), FairPlay HLS emits trailing Segment-0 `48.0 kHz, 24-bit` FigPlaybackReport!
        //    Fast-start shield MUST absorb it with ZERO `88.2 -> 48.0 -> 88.2 kHz` USB DAC double teardown!
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: <0x8f8fa6c00|I/SSE.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        monitor.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))

        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "PendingNextTrackPrebuffer 88.2 kHz lock must shield trailing 48.0 kHz Segment-0 FigPlaybackReport")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Zero 88.2 -> 48.0 -> 88.2 kHz stutter switches allowed")
        XCTAssertEqual(lock.withLock { observedRates }, [88_200.0])
    }

    func testNaturalCrossGridNOSTransportHoldRewindsPreRenderedIntroToZero() {
        let controller = AudioEngineController.shared
        let store = PlaybackStateStore.shared
        let monitor = BitPerfectLogMonitor.shared
        let mockApp = MockClockLockMusicApp()
        mockApp.playerState = .playing
        mockApp.playerPosition = 0.46 // Music.app gaplessly rendered 0.46s of Mad World into old 48 kHz bridge before pause

        let prevMockApp = MusicAppProvider.shared.mockMusicAppForTesting
        let prevUserPaused = store.withLock { store.isUserPaused }
        let prevStaging = store.withLock { store.isStagingCloudTrack }
        let prevBuffer = store.withLock { store.isActivelyStagingInBuffer }
        let prevRadio = store.withLock { store.isRadioPlayback }
        let prevSeekTime = store.withLock { store.lastSeekCommandTime }
        let prevLastPos = store.withLock { store.lastKnownPosition }
        defer {
            controller.setHoldingTransportForHardwareClockLockForTesting(false)
            MusicAppProvider.shared.mockMusicAppForTesting = prevMockApp
            store.withLock {
                store.isUserPaused = prevUserPaused
                store.isStagingCloudTrack = prevStaging
                store.isActivelyStagingInBuffer = prevBuffer
                store.isRadioPlayback = prevRadio
                store.lastSeekCommandTime = prevSeekTime
                store.lastKnownPosition = prevLastPos
            }
        }

        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        controller.setHoldingTransportForHardwareClockLockForTesting(false)
        store.withLock {
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
            store.isRadioPlayback = false
            store.lastSeekCommandTime = .distantPast
            store.lastKnownPosition = 0.46
        }
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1640000118",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )

        let held = controller.acquireMusicTransportHoldForClockLockIfNeeded(allowInTesting: true)
        XCTAssertTrue(held)
        XCTAssertEqual(mockApp.playerState, .paused)
        XCTAssertEqual(mockApp.playerPosition, 0.0, accuracy: 1.0e-6, "Pre-rendered 0.46s intro discarded by ring flush must rewind to 0.00s while paused")
        XCTAssertEqual(store.withLock { store.lastKnownPosition }, 0.0, accuracy: 1.0e-6)

        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        XCTAssertEqual(mockApp.playerState, .playing)
        XCTAssertEqual(mockApp.playerPosition, 0.0, accuracy: 1.0e-6)
    }

    func testHALOptimalBufferFrameSizeAt768kHzAndNOSNaNResilienceAndWAV24BitAlignment() {
        // 1. USB DAC UAC2 BufferFrameSize must NOT collapse to 256 frames (0.333 ms) at 768 kHz!
        XCTAssertEqual(
            HALDeviceManager.computeOptimalHardwareBufferFrameSize(sampleRateHz: 768_000, minFrames: 15, maxFrames: 4096),
            4096
        )
        XCTAssertEqual(
            HALDeviceManager.computeOptimalHardwareBufferFrameSize(sampleRateHz: 705_600, minFrames: 64, maxFrames: 8192),
            4096
        )
        XCTAssertEqual(
            HALDeviceManager.computeOptimalHardwareBufferFrameSize(sampleRateHz: 352_800, minFrames: 64, maxFrames: 4096),
            2048
        )
        XCTAssertEqual(
            HALDeviceManager.computeOptimalHardwareBufferFrameSize(sampleRateHz: 96_000, minFrames: 64, maxFrames: 4096),
            1024
        )
        XCTAssertEqual(
            HALDeviceManager.computeOptimalHardwareBufferFrameSize(sampleRateHz: 44_100, minFrames: 64, maxFrames: 4096),
            512
        )

        // 2. UPnP 24-bit WAV streaming header (`S24_3LE`, 6 bytes/frame) @ 768 kHz must be strictly 6-byte frame-aligned
        // and satisfy `riffChunkSize == dataChunkSize + 36` so MPD / libsndfile / FFmpeg never shift 24-bit sample bytes into white noise!
        XCTAssertEqual(AudioProcessTapService.frameAlignedStreamingWAVDataLength % 6, 0)
        XCTAssertEqual(AudioProcessTapService.frameAlignedStreamingWAVDataLength % 24, 0)
        let wav768 = AudioProcessTapService.shared.makeWAVHeader(
            sampleRate: 768_000,
            bitDepth: 24,
            dataLength: AudioProcessTapService.frameAlignedStreamingWAVDataLength
        )
        XCTAssertEqual(wav768.count, 44)
        let riffSize = wav768.subdata(in: 4..<8).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        let dataSize = wav768.subdata(in: 40..<44).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        XCTAssertEqual(dataSize % 6, 0, "24-bit stereo WAV data chunk must be an exact multiple of 6 bytes")
        XCTAssertEqual(riffSize, dataSize + 36, "RIFF chunk size must equal dataSize + 36 without UInt32 clamp skew")

        // 3. ZOH + LNS15 quantizer at 768 kHz must scrub NaN/Inf to 0 instead of railing to -1.0 full-scale or latching noise!
        var zoh = NOSZOHCompensator()
        var qL = NOSPCMDitherQuantizer(mode: .lns15R2R20, sampleRateHz: 768_000, seed: 0x1234_5678)
        var qR = NOSPCMDitherQuantizer(mode: .lns15R2R20, sampleRateHz: 768_000, seed: 0x8765_4321)
        let n = 64
        var bufL = [Double](repeating: 0.0, count: n)
        var bufR = [Double](repeating: 0.0, count: n)
        bufL[0] = .nan
        bufR[0] = .infinity
        bufL[1] = -.infinity
        var outWords = [Int32](repeating: 0, count: n * 2)

        bufL.withUnsafeMutableBufferPointer { lPtr in
            bufR.withUnsafeMutableBufferPointer { rPtr in
                zoh.processStereoInPlace(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: n, phaseMode: .minimumPhase)
                for k in 0..<n {
                    XCTAssertTrue(lPtr[k].isFinite)
                    XCTAssertTrue(rPtr[k].isFinite)
                }
                outWords.withUnsafeMutableBufferPointer { outPtr in
                    NOSPCMDitherQuantizer.quantizeStereoBlock(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frameCount: n,
                        quantizerL: &qL,
                        quantizerR: &qR,
                        interleavedOut: outPtr.baseAddress!
                    )
                }
            }
        }
        // None of the output words may rail near Int32.min / Int32.max (only tiny +/- few LSB dither around 0)
        let maxAbsWord = outWords.map { abs(Int64($0)) }.max() ?? 0
        XCTAssertLessThan(maxAbsWord, 1 << 18, "NaN/Inf input must be scrubbed cleanly without full-scale rail or LNS15 latch")

        // 4. AccelerateAMXOversampler auto-resets when switching 48 kHz <-> 96 kHz within 768 kHz grid
        let amx = AccelerateAMXOversampler(phaseMode: .minimumPhase, tapsPerPhase: 256, maxInputFrames: 512)
        let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: 64)
        let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: 64 * 16 + 64)
        for i in 0..<64 {
            inBuf.left[i] = 0.25 * sin(2.0 * .pi * Double(i) / 16.0)
            inBuf.right[i] = inBuf.left[i]
        }
        let out48 = amx.oversampleStereoBlock(inputL: inBuf.left, inputR: inBuf.right, inputFrames: 64, inputRateHz: 48_000, targetRateHz: 768_000, outputBuffer: outBuf)
        XCTAssertEqual(out48, 1024)
        let out96 = amx.oversampleStereoBlock(inputL: inBuf.left, inputR: inBuf.right, inputFrames: 64, inputRateHz: 96_000, targetRateHz: 768_000, outputBuffer: outBuf)
        XCTAssertEqual(out96, 512)
        XCTAssertFalse(AudioEngineController.sanitizePlanarDoubleTileInPlace(left: outBuf.left, right: outBuf.right, frameCount: out96))
    }

    func testMinorPieceMidTrack96kHzAudioQueueStartupSyncAtZeroSampleTimeUpgradesWithoutSeek() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        monitor.isEnabled = false
        monitor.clearTrackFormatCacheForTesting()
        monitor.simulateLiveLogStreamAttachedForTesting = true
        defer {
            monitor.simulateLiveLogStreamAttachedForTesting = false
            monitor.isEnabled = prevEnabled
        }

        // Cache Minor Piece at 96.0 kHz / 24-bit
        monitor.cacheTrackFormat(artist: "ZAQ", title: "Minor Piece", catalogId: "1712345678", sampleRate: 96_000.0, bitDepth: 24)

        // 1. Outgoing track `veil` locked at 44.1 kHz / 16-bit for > 3.5s
        monitor.resetTrackStateSyncForTesting(
            trackKey: "suda keina:veil",
            catalogId: "1473452503",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )
        monitor.processLogMessageForTesting("ACAppleLosslessDecoder.cpp:680 Input format: 2 ch, 44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet")
        monitor.lockTimestamp = Date().addingTimeInterval(-180.0)

        // 2. Gapless natural transition to `zaq:minor piece` with `pendingNextTrackFormat == nil` holds 44.1 kHz initially
        monitor.resetTrackStateSyncForTesting(
            trackKey: "zaq:minor piece",
            catalogId: "1712345678",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0)

        // 3. At t = 4.2s (`elapsed > 3.0s`), CoreMedia constructs the 96,000 Hz qlac decoder and starts the new 96,000 Hz FigAudioQueue
        // whose own internal `mSampleTime` starts at `0.0s` (`< 0.75s`): must upgrade immediately without requiring a user seek!
        monitor.lockTimestamp = Date().addingTimeInterval(-4.2)
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320 Input format: 2 ch, 96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "<<<< FigAudioQueue >>>> subaq_performStartupSync: [0x9123dce00|RP/MT.12] faq->srcASBD->mSampleRate = 96000.0, mSampleTime = 0.0"
        )

        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Minor Piece 96 kHz AudioQueue startup sync at mSampleTime=0.0 must confirm upgrade immediately")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
    }

    func testShirushiArtworkResolvedByCatalogIdAcrossLocalizedTitleMismatch() {
        let mk = MusicKitManager.shared
        let shirushiUrl = "https://is1-ssl.mzstatic.com/image/thumb/Music221/v4/aa/bb/cc/shirushi/600x600bb.jpg"
        mk.cacheTrackArtworkUrl(
            shirushiUrl,
            name: "Shirushi",
            artist: "LUCK LIFE",
            album: "Shirushi - Single",
            catalogId: "1838928926",
            persist: false
        )

        // Music.app AppleScript reports localized Japanese title/artist (`しるし` / `ラックライフ`), differing from queue's Romaji metadata
        let hit = mk.getCachedTrackArtwork(
            name: "しるし",
            artist: "ラックライフ",
            album: "しるし - Single",
            catalogId: "1838928926"
        )
        XCTAssertEqual(hit, shirushiUrl, "CatalogId-indexed artwork cache must hit on first play despite localized player vs queue title mismatch")
    }

    func testTransientCrossGridBoundaryMuteBlocksOldGridLeakAndAutoClears() {
        let tap = AudioProcessTapService.shared
        tap.setMutingGuardZeroFill(false)
        tap.clearTransientCrossGridBoundaryMute()
        XCTAssertFalse(tap.isZeroFillingForMutingGuard)

        tap.armTransientCrossGridBoundaryMute(maxDurationSeconds: 0.5)
        XCTAssertTrue(tap.isZeroFillingForMutingGuard, "Pre-EOF cross-grid boundary mute must zero-fill outgoing grid frames")

        tap.clearTransientCrossGridBoundaryMute()
        XCTAssertFalse(tap.isZeroFillingForMutingGuard, "Tap rebind / clock relock completion must immediately lift boundary mute")
    }

    func testUPnPSerializedStreamSwitchReservesNewRateAndDeduplicatesOverlappingCalls() {
        let dlna = DLNADiscoveryManager.shared
        let renderer = DiscoveredDLNARenderer(
            id: "uuid:test-sdm-upnp-renderer",
            friendlyName: "SDM Audio Transport Test",
            manufacturer: "AMR",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://10.10.30.22:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://10.10.30.22:49152/ctl/AVTransport"),
            renderingControlURL: URL(string: "http://10.10.30.22:49152/ctl/RenderingControl"),
            connectionManagerControlURL: nil,
            isBluOS: false,
            bluOSBaseURL: nil,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            supportsHiResNOS: true
        )

        let prevActiveUID = AppStorageProvider.shared.string(forKey: DLNADiscoveryManager.activeRendererDefaultsKey)
        let prevRate = dlna.lock.withLock { dlna.lastSentStreamRate }
        let prevDepth = dlna.lock.withLock { dlna.lastSentStreamDepth }
        let prevPath = dlna.lock.withLock { dlna.lastSentStreamPath }
        let prevTitle = dlna.lock.withLock { dlna.lastSentStreamTitle }
        dlna.lock.withLock {
            dlna.discoveredRenderers[renderer.id] = renderer
        }
        AppStorageProvider.shared.set(renderer.id, forKey: DLNADiscoveryManager.activeRendererDefaultsKey)
        defer {
            if let prevActiveUID {
                AppStorageProvider.shared.set(prevActiveUID, forKey: DLNADiscoveryManager.activeRendererDefaultsKey)
            } else {
                AppStorageProvider.shared.removeObject(forKey: DLNADiscoveryManager.activeRendererDefaultsKey)
            }
            dlna.lock.withLock {
                dlna.discoveredRenderers.removeValue(forKey: renderer.id)
                dlna.lastSentStreamRate = prevRate
                dlna.lastSentStreamDepth = prevDepth
                dlna.lastSentStreamPath = prevPath
                dlna.lastSentStreamTitle = prevTitle
            }
        }

        let genBefore = dlna.lock.withLock { dlna.avTransportTransitionGeneration }
        var completedOk = false
        dlna.dispatchSerializedUPnPStreamSwitch(
            renderer: renderer,
            shouldStopFirst: true,
            holdMusicTransportForCrossRate: false,
            streamURL: "http://10.10.30.10:8080/stream/live.dff?rate=24576000&in_rate=48000&sid=test1",
            metadata: "",
            imageURL: nil,
            title: "ONE OK ROCK - Prove",
            shouldPlayIfPlaying: false,
            forcePlay: false
        ) { ok, _ in
            completedOk = ok
        }

        XCTAssertTrue(completedOk)
        let (genAfter, reservedRate, reservedDepth, reservedPath) = dlna.lock.withLock {
            (dlna.avTransportTransitionGeneration, dlna.lastSentStreamRate, dlna.lastSentStreamDepth, dlna.lastSentStreamPath)
        }
        XCTAssertEqual(genAfter, genBefore + 1)
        XCTAssertEqual(reservedRate, 24_576_000)
        XCTAssertEqual(reservedDepth, 1)
        XCTAssertEqual(reservedPath, "/stream/live.dff")
    }

    func testMetalOverlapSaveOversampler1024TapsUsesDirectUPOLSAndCushionHandoffContinuity96To768() {
        let sincM1024 = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 1024, maxInputFrames: 1024)
        XCTAssertTrue(
            sincM1024.usesDirectUPOLSEngine,
            "1024 taps/phase (Sinc-M 65k) must execute directly via 53-bit FP64 UPOLS without blocking MTLCommandBuffer round-trips or 1024<->512 tap delay jumps"
        )

        let blockFrames = 512
        var inL = [Double](repeating: 0.0, count: blockFrames)
        var inR = [Double](repeating: 0.0, count: blockFrames)
        let outBuf = AlignedPlanarDoubleBuffer(capacityFrames: blockFrames * 16 + 64)

        var phase = 0.0
        let step96k = 2.0 * Double.pi * 1_000.0 / 96_000.0
        for blockIdx in 0..<8 {
            for i in 0..<blockFrames {
                let s = 0.5 * sin(phase)
                inL[i] = s
                inR[i] = -s
                phase += step96k
            }
            // Simulate cushion pressure oscillation across 18% / 32% thresholds at 96 -> 768 kHz (`Journey` -> `しるし`)
            sincM1024.updateRingBufferFillPressure(fillPercentage: (blockIdx % 2 == 0) ? 10.0 : 50.0)
            let produced = inL.withUnsafeBufferPointer { lPtr in
                inR.withUnsafeBufferPointer { rPtr in
                    sincM1024.oversampleStereoBlock(
                        inputL: lPtr.baseAddress!,
                        inputR: rPtr.baseAddress!,
                        inputFrames: blockFrames,
                        inputRateHz: 96_000,
                        targetRateHz: 768_000,
                        outputBuffer: outBuf
                    )
                }
            }
            XCTAssertEqual(produced, blockFrames * 8)
            for k in 0..<produced {
                XCTAssertTrue(outBuf.left[k].isFinite && abs(outBuf.left[k]) < 0.65)
                XCTAssertTrue(outBuf.right[k].isFinite && abs(outBuf.right[k]) < 0.65)
            }
        }

        // Also verify <1024-tap MetalOversampler resets cleanly when targetRateHz changes while inputRateHz stays 96 kHz
        let hybrid256 = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 256, maxInputFrames: 1024)
        for pressure in [50.0, 12.0, 48.0, 10.0, 60.0] {
            hybrid256.updateRingBufferFillPressure(fillPercentage: pressure)
            let produced = inL.withUnsafeBufferPointer { lPtr in
                inR.withUnsafeBufferPointer { rPtr in
                    hybrid256.oversampleStereoBlock(
                        inputL: lPtr.baseAddress!,
                        inputR: rPtr.baseAddress!,
                        inputFrames: blockFrames,
                        inputRateHz: 96_000,
                        targetRateHz: 768_000,
                        outputBuffer: outBuf
                    )
                }
            }
            XCTAssertEqual(produced, blockFrames * 8)
            for k in 0..<produced {
                XCTAssertTrue(outBuf.left[k].isFinite && abs(outBuf.left[k]) < 0.70)
            }
        }
        let produced384 = inL.withUnsafeBufferPointer { lPtr in
            inR.withUnsafeBufferPointer { rPtr in
                hybrid256.oversampleStereoBlock(
                    inputL: lPtr.baseAddress!,
                    inputR: rPtr.baseAddress!,
                    inputFrames: blockFrames,
                    inputRateHz: 96_000,
                    targetRateHz: 384_000,
                    outputBuffer: outBuf
                )
            }
        }
        XCTAssertEqual(produced384, blockFrames * 4)
    }

    func testAwaitingLiveDecoderStartupProtectsPreLockedCloudTrackUntilAuthoritativeDecoder() {
        let monitor = BitPerfectLogMonitor.shared
        let prevSim = monitor.simulateLiveLogStreamAttachedForTesting
        monitor.simulateLiveLogStreamAttachedForTesting = true
        defer {
            monitor.simulateLiveLogStreamAttachedForTesting = prevSim
            monitor.resetTrackStateSyncForTesting(trackKey: nil)
        }

        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "So Far Gone", catalogId: "1631270122", sampleRate: 88_200.0, bitDepth: 24)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:so far gone",
            catalogId: "1631270122",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )

        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertFalse(monitor.isAuthoritativelyLocked)
        XCTAssertFalse(monitor.isAwaitingInitialTrackFormatLock)
        XCTAssertTrue(
            monitor.isAwaitingLiveDecoderStartup,
            "Pre-locked cloud track must remain in live-decoder startup protection until ALAC/qlac decoder actually opens (preventing +0.97s CATapDescription teardown)"
        )

        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319 (0x9112ae180) Input format: 2 ch, 88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertFalse(monitor.isAwaitingLiveDecoderStartup)
    }

    func testReverseOrderFormatChangeBeforeTrackChangeCoalescesIntoInFlightUPnPSwitch() {
        let dlna = DLNADiscoveryManager.shared
        let renderer = DiscoveredDLNARenderer(
            id: "uuid:test-sdm-dmr-reverse-order",
            friendlyName: "SDM Audio Transport",
            manufacturer: "AMR",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://10.10.30.22:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://10.10.30.22:49152/ctl/AVTransport"),
            renderingControlURL: URL(string: "http://10.10.30.22:49152/ctl/RenderingControl"),
            connectionManagerControlURL: nil,
            isBluOS: false,
            bluOSBaseURL: nil,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            supportsHiResNOS: true
        )

        let prevActiveUID = AppStorageProvider.shared.string(forKey: DLNADiscoveryManager.activeRendererDefaultsKey)
        let savedState = dlna.lock.withLock {
            (
                dlna.lastSentStreamRate,
                dlna.lastSentStreamDepth,
                dlna.lastSentStreamPath,
                dlna.lastSentStreamTitle,
                dlna.lastSentStreamDate,
                dlna.lastTrackId,
                dlna.lastTrackTitle,
                dlna.lastTrackArtist,
                dlna.lastObservedTrackPosition,
                dlna.lastObservedTrackDuration,
                dlna.inFlightAVTransportTransitionGen,
                dlna.inFlightTransitionPendingStop
            )
        }
        let prevCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        var dsdCfg = prevCfg
        dsdCfg.mode = .sdmDoP
        dsdCfg.dsdRate = .dsd512
        dsdCfg.clockPolicy = .adaptiveDualGrid
        AudioEngineController.shared.withStateLock {
            AudioEngineController.shared._cachedConfig = dsdCfg
        }

        let monitor = BitPerfectLogMonitor.shared
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )

        let genSimulated: UInt64 = 99_001
        dlna.lock.withLock {
            dlna.discoveredRenderers[renderer.id] = renderer
            dlna.lastTrackId = "1631270122"
            dlna.lastTrackTitle = "So Far Gone"
            dlna.lastTrackArtist = "ONE OK ROCK"
            dlna.lastObservedTrackPosition = 205.8
            dlna.lastObservedTrackDuration = 206.0
            dlna.lastSentStreamPath = "/stream/live.dff"
            dlna.lastSentStreamRate = 24_576_000
            dlna.lastSentStreamDepth = 1
            dlna.lastSentStreamTitle = "ONE OK ROCK - So Far Gone"
            dlna.lastSentStreamDate = Date()
            dlna.avTransportTransitionGeneration = genSimulated
            dlna.inFlightAVTransportTransitionGen = genSimulated
            dlna.inFlightTransitionPendingStop = true
        }
        AppStorageProvider.shared.set(renderer.id, forKey: DLNADiscoveryManager.activeRendererDefaultsKey)

        defer {
            AudioEngineController.shared.withStateLock {
                AudioEngineController.shared._cachedConfig = prevCfg
            }
            if let prevActiveUID {
                AppStorageProvider.shared.set(prevActiveUID, forKey: DLNADiscoveryManager.activeRendererDefaultsKey)
            } else {
                AppStorageProvider.shared.removeObject(forKey: DLNADiscoveryManager.activeRendererDefaultsKey)
            }
            dlna.lock.withLock {
                dlna.discoveredRenderers.removeValue(forKey: renderer.id)
                dlna.lastSentStreamRate = savedState.0
                dlna.lastSentStreamDepth = savedState.1
                dlna.lastSentStreamPath = savedState.2
                dlna.lastSentStreamTitle = savedState.3
                dlna.lastSentStreamDate = savedState.4
                dlna.lastTrackId = savedState.5
                dlna.lastTrackTitle = savedState.6
                dlna.lastTrackArtist = savedState.7
                dlna.lastObservedTrackPosition = savedState.8
                dlna.lastObservedTrackDuration = savedState.9
                dlna.inFlightAVTransportTransitionGen = savedState.10
                dlna.inFlightTransitionPendingStop = savedState.11
            }
            monitor.resetTrackStateSyncForTesting(trackKey: nil)
        }

        let proveTrack = TrackInfo(
            id: "1631270125",
            numericId: nil,
            name: "Prove",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            duration: 226.0,
            sampleRate: 48_000,
            bitDepth: 24,
            catalogId: "1631270125"
        )
        let status = PlayerStatus(
            playerState: "playing",
            position: 0.05,
            duration: 226.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Lossless (ALAC 24-bit/48kHz)",
            track: proveTrack
        )

        dlna.handleTrackChanged(status: status)

        let (genAfter, inFlightGenAfter, pendingStopAfter, updatedTitle) = dlna.lock.withLock {
            (
                dlna.avTransportTransitionGeneration,
                dlna.inFlightAVTransportTransitionGen,
                dlna.inFlightTransitionPendingStop,
                dlna.lastSentStreamTitle
            )
        }
        XCTAssertEqual(genAfter, genSimulated, "handleTrackChanged must coalesce into already-in-flight cross-rate switch instead of cancelling its Stop -> SetAVTransportURI")
        XCTAssertEqual(inFlightGenAfter, genSimulated)
        XCTAssertTrue(pendingStopAfter)
        XCTAssertEqual(updatedTitle, "ONE OK ROCK - Prove")
    }

    func testRemoveSubscriberSyncImmediatelyDropsTapSubscriberCountToZero() {
        let tap = AudioProcessTapService.shared
        let subID = UUID()
        let beforeCount = tap.subscriberCount
        tap.addSubscriber(id: subID) { _ in }
        tap.runSyncOnQueue {}
        XCTAssertEqual(tap.subscriberCount, beforeCount + 1)

        tap.removeSubscriberSync(id: subID)
        XCTAssertEqual(tap.subscriberCount, beforeCount, "removeSubscriberSync must synchronously remove old stream subscriber before next HTTP GET")
    }

    func testStaleSegment0FigPlaybackReportOnTransportResumeNeverCausesPingPongOscillation() {
        let monitor = BitPerfectLogMonitor.shared
        let prevColdLossy = monitor.coldLossyDebounceInterval
        defer {
            monitor.coldLossyDebounceInterval = prevColdLossy
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayResumeCommandTime = .distantPast
            }
        }
        monitor.coldLossyDebounceInterval = 1.8
        monitor.clearTrackFormatCacheForTesting()
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129", sampleRate: 88_200.0, bitDepth: 24)

        // Case A (`amr.log:3458-3648`): Cold start of `Mad World` pre-locked at 88.2 kHz -> Segment-0 `qaac 48000` `<0x90fd4dc00|I/ACV.01>`
        // -> +1.15s `48000 qlac` -> `88200 alac` + `subaq_performStartupSync` -> transport resume -> stale `<0x90fd4dc00|I/ACV.01>` echo!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1631270129",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)

        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x91f0d2300|P/XY]: <0x90fd4dc00|I/ACV.01>: [AudioFormat qaac is  decodable] [AudioChannels 2] [Rendition Stereo] [SampleRate 48000] [BitDepth 0]"
        )
        // Must debounce cold-start AAC instead of immediately dropping 88.2 kHz in 0 ms
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)

        // +1.15s later, 48.0 kHz 24-bit qlac fast-start rung arrives (held at 88.2 kHz without 48 kHz bounce!), followed by 88.2 kHz confirmation
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0x90f88eb20) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)

        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x920663200) Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x91085c700:0x90f53f480] RP/XY.473 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 470843 (5.338 seconds), faq->srcASBD->mSampleRate 88200, mHostTime 4621210722309 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        let switchesAfterUpgrade = monitor.formatSwitchCountForCurrentTrack

        // +38ms after transport-hold resume, FigStreamPlayer re-emits Segment-0 `<0x90fd4dc00|I/ACV.01>` (48000 qaac)
        AudioEngineController.shared.noteTransportResumeForTesting()
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x91f0d2300|P/XY]: <0x90fd4dc00|I/ACV.01>: [AudioFormat qaac is  decodable] [AudioChannels 2] [Rendition Stereo] [SampleRate 48000] [BitDepth 0]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Stale Segment-0 AAC FigPlaybackReport must never revert confirmed 88.2 kHz upgrade")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, switchesAfterUpgrade)

        // +17s later user clicks Play (`amr.log:3600-3602`) -> same superseded `<0x90fd4dc00|I/ACV.01>` must still be ignored
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x91f0d2300|P/XY]: <0x90fd4dc00|I/ACV.01>: [AudioFormat qaac is  decodable] [AudioChannels 2] [Rendition Stereo] [SampleRate 48000] [BitDepth 0]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, switchesAfterUpgrade)

        // Case B (`amr.log:4236-4458`): Lossless Segment-0 `<0x911930000|I/LFC.01>` (48000 qlac 24-bit) re-emitted +48ms after transport resume
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1631270129",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x9219c9680) Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x920408f00) Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x910dfc380:0x911552a00] RP/XY.534 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 507187 (5.750 seconds), faq->srcASBD->mSampleRate 88200, mHostTime 4644680284965 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        let switchesCaseB = monitor.formatSwitchCountForCurrentTrack

        AudioEngineController.shared.noteTransportResumeForTesting()
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x91f0d2300|P/XY]: <0x911930000|I/LFC.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Post-resume Segment-0 48 kHz Lossless FigPlaybackReport must not trigger 88.2 <-> 48.0 oscillation")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, switchesCaseB)
    }

    func testFastStart48k24BitPrebufferHoldsExpected88kHiResAtTrackBoundaryAndSelfHealsIfNoHiResArrives() {
        let monitor = BitPerfectLogMonitor.shared
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        defer {
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.pendingNextTrackFormat = nil
            monitor.simulateLiveLogStreamAttachedForTesting = false
        }
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.coldHLSSettleInterval = 0.20
        monitor.hlsHiResFastStartHoldInterval = 0.16

        // 1. Outgoing `Prove` (48.0 kHz / 24-bit) pre-buffers `Mad World`'s 48.0 kHz / 24-bit HLS Segment 0 (`amr.log:4234`)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.queue.sync { monitor.lockTimestamp = Date().addingTimeInterval(-60.0) }
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 48_000.0)

        // 2. Track changes to `Mad World` (cached 88.2 kHz / 24-bit): must lock 88.2 kHz right at 0:00!
        monitor.queue.sync {
            monitor.resetTrackState(
                trackKey: "one ok rock:mad world",
                catalogId: "1631270129",
                expectedSampleRate: 88_200.0,
                expectedBitDepth: 24,
                clearPrebuffer: false
            )
        }
        monitor.queue.sync {}
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Must lock 88.2 kHz at 0:00 instead of starting on 48.0 kHz Segment-0 prebuffer")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // +40ms later, 88.2 kHz Segment-1 decoder confirms -> 0 additional hardware switches!
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.22))
        monitor.queue.sync {}
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // 3. Boundary case: if CDN downgraded track to 48.0 kHz / 24-bit and NO 88.2 kHz decoder arrives within hold window, self-heals to 48.0 kHz!
        monitor.pendingNextTrackFormat = (sampleRate: 48_000.0, bitDepth: 24, timestamp: Date())
        monitor.queue.sync {
            monitor.resetTrackState(
                trackKey: "one ok rock:renegades",
                catalogId: "1631270199",
                expectedSampleRate: 88_200.0,
                expectedBitDepth: 24,
                clearPrebuffer: false
            )
        }
        monitor.queue.sync {}
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.22))
        monitor.queue.sync {}
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Must fall back to 48.0 kHz if no 88.2 kHz segment arrives within hold window")
    }

    func testRealtimeIOProcPCMZeroUnlatchAndUnderrunApplySmoothstepZeroClickRamp() {
        let ring = SPSCAtomicRingBuffer(capacityWords: 16_384)
        let peakSample: Int32 = 1_825_361_100 // ~0.85 FS 32-bit PCM
        let src = [Int32](repeating: peakSample, count: 2048)
        _ = src.withUnsafeBufferPointer { ptr in
            ring.write(from: ptr.baseAddress!, wordCount: ptr.count)
        }

        var dst = [Int32](repeating: 0, count: 2048)
        var dop = DoPPackerState()
        var lastL: Int32 = 0
        var lastR: Int32 = 0

        // 1. Normal PCM callback records last rendered sample
        dst.withUnsafeMutableBufferPointer { buf in
            fillAndStampInterleavedS32FromRingView(
                ringView: ring.rawView,
                dstInt32: buf.baseAddress!,
                stereoFrames: 1024,
                isDoP: false,
                dopState: &dop,
                overrideMode: HALTransitionOverrideMode.normal.rawValue,
                lastPCML: &lastL,
                lastPCMR: &lastR
            )
        }
        XCTAssertEqual(lastL, peakSample)
        XCTAssertEqual(lastR, peakSample)

        // 2. Engaging pcmZeroUnlatch ramps smoothly over 512 frames from peakSample -> 0 (0 brick-wall step click!)
        dst.withUnsafeMutableBufferPointer { buf in
            fillAndStampInterleavedS32FromRingView(
                ringView: ring.rawView,
                dstInt32: buf.baseAddress!,
                stereoFrames: 1024,
                isDoP: false,
                dopState: &dop,
                overrideMode: HALTransitionOverrideMode.pcmZeroUnlatch.rawValue,
                lastPCML: &lastL,
                lastPCMR: &lastR
            )
        }
        XCTAssertEqual(lastL, 0)
        XCTAssertEqual(lastR, 0)
        XCTAssertGreaterThan(dst[0], peakSample - 5_000_000, "First unlatch sample must join seamlessly with prior callback without step jump")
        var prev = peakSample
        for f in 0..<512 {
            let cur = dst[f * 2]
            XCTAssertLessThanOrEqual(cur, prev)
            XCTAssertGreaterThanOrEqual(cur, 0)
            prev = cur
        }
        XCTAssertEqual(dst[511 * 2], 0, "End of 512-frame smoothstep ramp must reach exact 0")
        for idx in (512 * 2)..<2048 {
            XCTAssertEqual(dst[idx], 0)
        }
    }

    func testLiveDSPPassthroughRestoreSelectsExactMixableBitDepthAndRejectsNonMixable() {
        let rateRange = AudioValueRange(mMinimum: 44_100.0, mMaximum: 768_000.0)
        let makeRanged: (UInt32, AudioFormatFlags, UInt32) -> AudioStreamRangedDescription = { bits, flags, bytesPerFrame in
            AudioStreamRangedDescription(
                mFormat: AudioStreamBasicDescription(
                    mSampleRate: 96_000.0,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: flags,
                    mBytesPerPacket: bytesPerFrame,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: bytesPerFrame,
                    mChannelsPerFrame: 2,
                    mBitsPerChannel: bits,
                    mReserved: 0
                ),
                mSampleRateRange: rateRange
            )
        }

        // Exact UAC2 descriptor table shape of Topping E30 II Lite (`device 92`), with Non-Mixable listed ahead of Mixable
        let e30PhysTable: [AudioStreamRangedDescription] = [
            makeRanged(32, kAudioFormatFlagIsNonMixable | kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 8), // 0x4c
            makeRanged(24, kAudioFormatFlagIsNonMixable | kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh, 8), // 0x54
            makeRanged(32, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 8), // 0x0c
            makeRanged(24, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh, 8), // 0x14
            makeRanged(16, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4) // 0x0c 16-bit
        ]

        // 1. Live `NOS/DoP -> Bit-Perfect` teardown on `LUCK LIFE — しるし` (`96.0 kHz / 24-bit`) MUST restore `24-bit Mixable (0x14)`
        // in ONE atomic step before releasing Hog Mode instead of `32-bit Mixable (0x0c)`!
        let restored24 = HALDeviceManager.selectMixableRestorePhysicalASBD(
            availablePhys: e30PhysTable,
            targetRestoreRate: 96_000.0,
            preferredBitDepth: 24,
            restoreOriginalSampleRate: false,
            savedOriginalPhysicalFormat: nil
        )
        XCTAssertNotNil(restored24)
        XCTAssertEqual(restored24?.mSampleRate, 96_000.0)
        XCTAssertEqual(restored24?.mBitsPerChannel, 24, "Must restore 24-bit Mixable directly so no secondary UAC2 SET_INTERFACE reset fires mid-migration")
        XCTAssertEqual((restored24?.mFormatFlags ?? kAudioFormatFlagIsNonMixable) & kAudioFormatFlagIsNonMixable, 0)

        // 2. `CoreAudioDeviceManager` Bit-Perfect helpers must NEVER pick or accept a `Non-Mixable` (`0x4c`/`0x54`) format!
        let mixableDepths = CoreAudioDeviceManager.availableMixableBitDepths(
            sampleRate: 96_000.0,
            availableFormats: e30PhysTable
        )
        XCTAssertEqual(Set(mixableDepths), Set([16, 24, 32]))

        let chosenMixable24 = CoreAudioDeviceManager.selectMixablePhysicalASBD(
            targetBits: 24,
            sampleRate: 96_000.0,
            availableFormats: e30PhysTable
        )
        XCTAssertNotNil(chosenMixable24)
        XCTAssertEqual(chosenMixable24?.mBitsPerChannel, 24)
        XCTAssertEqual((chosenMixable24?.mFormatFlags ?? kAudioFormatFlagIsNonMixable) & kAudioFormatFlagIsNonMixable, 0)

        XCTAssertFalse(
            CoreAudioDeviceManager.streamAlreadySatisfiesBitDepth(
                currentBits: 24,
                targetBits: 24,
                availableBitsAtSampleRate: [16, 24, 32],
                isCurrentFormatMixable: false
            ),
            "A leftover 24-bit Non-Mixable (0x54) stream must NOT be treated as satisfying Bit-Perfect Mixable mode"
        )
        XCTAssertTrue(
            CoreAudioDeviceManager.streamAlreadySatisfiesBitDepth(
                currentBits: 24,
                targetBits: 24,
                availableBitsAtSampleRate: [16, 24, 32],
                isCurrentFormatMixable: true
            )
        )
    }

    func testTransportHoldReleaseRetriesAcrossTransientStagingWithoutDroppingHold() {
        let prevMock = MusicAppProvider.shared.mockMusicAppForTesting
        let mockApp = MockClockLockMusicApp()
        mockApp.playerState = .playing
        mockApp.playerPosition = 12.4
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp

        let savedStaging = PlaybackStateStore.shared.withLock {
            let prev = (
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.isStagingCloudTrack,
                PlaybackStateStore.shared.isActivelyStagingInBuffer
            )
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.isActivelyStagingInBuffer = false
            return prev
        }

        defer {
            AudioEngineController.shared.withStateLock {
                AudioEngineController.shared._isHoldingTransportForHardwareClockLock = false
            }
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused = savedStaging.0
                PlaybackStateStore.shared.isStagingCloudTrack = savedStaging.1
                PlaybackStateStore.shared.isActivelyStagingInBuffer = savedStaging.2
            }
            MusicAppProvider.shared.mockMusicAppForTesting = prevMock
        }

        let acquired = AudioEngineController.shared.acquireMusicTransportHoldForClockLockIfNeeded(allowInTesting: true)
        XCTAssertTrue(acquired)
        XCTAssertEqual(mockApp.playerState, .paused)
        XCTAssertTrue(AudioEngineController.shared.isHoldingTransportForHardwareClockLock)

        // Simulate transient `isStagingCloudTrack == true` at the exact instant clock-lock hold release fires (`amr.log:5843-5870` race)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isStagingCloudTrack = true
        }
        AudioEngineController.shared.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)

        // Hold MUST stay owned (never dropped to `false` while Music.app is still paused by us!)
        XCTAssertEqual(mockApp.playerState, .paused)
        XCTAssertTrue(
            AudioEngineController.shared.isHoldingTransportForHardwareClockLock,
            "Must retain transport hold ownership across transient cloud staging instead of stranding Music.app paused"
        )

        // Once transient staging clears, the scheduled 120 ms retry must automatically unpause Music.app and release hold
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isStagingCloudTrack = false
        }
        let deadline = Date().addingTimeInterval(1.0)
        while AudioEngineController.shared.isHoldingTransportForHardwareClockLock && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        }
        XCTAssertFalse(AudioEngineController.shared.isHoldingTransportForHardwareClockLock)
        XCTAssertEqual(mockApp.playerState, .playing, "Music.app must automatically resume .playing once transient staging clears")
    }

    func testArbitraryLinearPCMToPlanarFloat32ConverterPreventsIntegerReinterpretationNoise() {
        let frames = 128
        var refL = [Float](repeating: 0, count: frames)
        var refR = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let ph = 2.0 * Double.pi * 997.0 * Double(i) / 96_000.0
            refL[i] = Float(0.5 * sin(ph))
            refR[i] = Float(-0.4 * cos(ph))
        }

        var outL = [Float](repeating: 0, count: frames)
        var outR = [Float](repeating: 0, count: frames)

        // 1. Int16 Interleaved LE
        var int16Bytes = [UInt8](repeating: 0, count: frames * 4)
        for i in 0..<frames {
            let sL = Int16(clamping: Int((Double(refL[i]) * 32_768.0).rounded()))
            let sR = Int16(clamping: Int((Double(refR[i]) * 32_768.0).rounded()))
            let uL = UInt16(bitPattern: sL).littleEndian
            let uR = UInt16(bitPattern: sR).littleEndian
            int16Bytes[i * 4 + 0] = UInt8(uL & 0xFF)
            int16Bytes[i * 4 + 1] = UInt8((uL >> 8) & 0xFF)
            int16Bytes[i * 4 + 2] = UInt8(uR & 0xFF)
            int16Bytes[i * 4 + 3] = UInt8((uR >> 8) & 0xFF)
        }
        let asbdInt16 = AudioStreamBasicDescription(
            mSampleRate: 96_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let decoded16 = int16Bytes.withUnsafeMutableBytes { raw -> Int? in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 4), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &abl) { ablPtr in
                let list = UnsafeMutableAudioBufferListPointer(ablPtr)
                return outL.withUnsafeMutableBufferPointer { lp in
                    outR.withUnsafeMutableBufferPointer { rp in
                        AudioProcessTapService.decodeArbitraryLinearPCMToPlanarFloat32(
                            bufferList: list,
                            asbd: asbdInt16,
                            dstLeft: lp.baseAddress!,
                            dstRight: rp.baseAddress!,
                            maxFrames: frames
                        )
                    }
                }
            }
        }
        XCTAssertEqual(decoded16, frames)
        for i in 0..<frames {
            XCTAssertEqual(outL[i], refL[i], accuracy: 1.0e-4)
            XCTAssertEqual(outR[i], refR[i], accuracy: 1.0e-4)
        }

        // 2. Int24 Packed 3-byte Interleaved LE (`S24_3LE`)
        var int24Packed = [UInt8](repeating: 0, count: frames * 6)
        for i in 0..<frames {
            let sL = Int32(clamping: Int((Double(refL[i]) * 8_388_608.0).rounded()))
            let sR = Int32(clamping: Int((Double(refR[i]) * 8_388_608.0).rounded()))
            let uL = UInt32(bitPattern: sL)
            let uR = UInt32(bitPattern: sR)
            int24Packed[i * 6 + 0] = UInt8(uL & 0xFF)
            int24Packed[i * 6 + 1] = UInt8((uL >> 8) & 0xFF)
            int24Packed[i * 6 + 2] = UInt8((uL >> 16) & 0xFF)
            int24Packed[i * 6 + 3] = UInt8(uR & 0xFF)
            int24Packed[i * 6 + 4] = UInt8((uR >> 8) & 0xFF)
            int24Packed[i * 6 + 5] = UInt8((uR >> 16) & 0xFF)
        }
        let asbd24Packed = AudioStreamBasicDescription(
            mSampleRate: 96_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 6,
            mFramesPerPacket: 1,
            mBytesPerFrame: 6,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        let decoded24P = int24Packed.withUnsafeMutableBytes { raw -> Int? in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 6), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &abl) { ablPtr in
                let list = UnsafeMutableAudioBufferListPointer(ablPtr)
                return outL.withUnsafeMutableBufferPointer { lp in
                    outR.withUnsafeMutableBufferPointer { rp in
                        AudioProcessTapService.decodeArbitraryLinearPCMToPlanarFloat32(
                            bufferList: list,
                            asbd: asbd24Packed,
                            dstLeft: lp.baseAddress!,
                            dstRight: rp.baseAddress!,
                            maxFrames: frames
                        )
                    }
                }
            }
        }
        XCTAssertEqual(decoded24P, frames)
        for i in 0..<frames {
            XCTAssertEqual(outL[i], refL[i], accuracy: 1.0e-6)
            XCTAssertEqual(outR[i], refR[i], accuracy: 1.0e-6)
        }

        // 3. Int24-in-32 Low-Aligned (zero-padded top byte) AND High-Aligned (`0x14`)
        for alignedHigh in [false, true] {
            var words = [UInt32](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let sL = Int32(clamping: Int((Double(refL[i]) * 8_388_608.0).rounded()))
                let sR = Int32(clamping: Int((Double(refR[i]) * 8_388_608.0).rounded()))
                if alignedHigh {
                    words[i * 2 + 0] = UInt32(bitPattern: sL << 8).littleEndian
                    words[i * 2 + 1] = UInt32(bitPattern: sR << 8).littleEndian
                } else {
                    // Intentionally zero-pad top 8 bits on negative numbers (`& 0x00FF_FFFF`) to verify sign extension!
                    words[i * 2 + 0] = (UInt32(bitPattern: sL) & 0x00FF_FFFF).littleEndian
                    words[i * 2 + 1] = (UInt32(bitPattern: sR) & 0x00FF_FFFF).littleEndian
                }
            }
            let asbd24In32 = AudioStreamBasicDescription(
                mSampleRate: 96_000.0,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | (alignedHigh ? kAudioFormatFlagIsAlignedHigh : 0),
                mBytesPerPacket: 8,
                mFramesPerPacket: 1,
                mBytesPerFrame: 8,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 24,
                mReserved: 0
            )
            let decoded = words.withUnsafeMutableBytes { raw -> Int? in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: raw.baseAddress)
                )
                return withUnsafeMutablePointer(to: &abl) { ablPtr in
                    let list = UnsafeMutableAudioBufferListPointer(ablPtr)
                    return outL.withUnsafeMutableBufferPointer { lp in
                        outR.withUnsafeMutableBufferPointer { rp in
                            AudioProcessTapService.decodeArbitraryLinearPCMToPlanarFloat32(
                                bufferList: list,
                                asbd: asbd24In32,
                                dstLeft: lp.baseAddress!,
                                dstRight: rp.baseAddress!,
                                maxFrames: frames
                            )
                        }
                    }
                }
            }
            XCTAssertEqual(decoded, frames)
            for i in 0..<frames {
                XCTAssertEqual(outL[i], refL[i], accuracy: 1.0e-6)
                XCTAssertEqual(outR[i], refR[i], accuracy: 1.0e-6)
            }
        }

        // 4. Float64 Interleaved LE
        var f64 = [Double](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            f64[i * 2 + 0] = Double(refL[i])
            f64[i * 2 + 1] = Double(refR[i])
        }
        let asbdF64 = AudioStreamBasicDescription(
            mSampleRate: 96_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 16,
            mFramesPerPacket: 1,
            mBytesPerFrame: 16,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 64,
            mReserved: 0
        )
        let decodedF64 = f64.withUnsafeMutableBytes { raw -> Int? in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 16), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &abl) { ablPtr in
                let list = UnsafeMutableAudioBufferListPointer(ablPtr)
                return outL.withUnsafeMutableBufferPointer { lp in
                    outR.withUnsafeMutableBufferPointer { rp in
                        AudioProcessTapService.decodeArbitraryLinearPCMToPlanarFloat32(
                            bufferList: list,
                            asbd: asbdF64,
                            dstLeft: lp.baseAddress!,
                            dstRight: rp.baseAddress!,
                            maxFrames: frames
                        )
                    }
                }
            }
        }
        XCTAssertEqual(decodedF64, frames)
        for i in 0..<frames {
            XCTAssertEqual(outL[i], refL[i], accuracy: 1.0e-6)
            XCTAssertEqual(outR[i], refR[i], accuracy: 1.0e-6)
        }
    }

    func testPreDecoderProcessTapSuppressionAndPostDecoderRelatchEliminateHQNOSStartupNoise() {
        let tap = AudioProcessTapService.shared
        let engine = AudioEngineController.shared
        let savedEngineState = engine.withStateLock {
            let prev = (engine._isPipelineActive, engine._cachedConfig, engine._isLocalFilePlaybackActive)
            var nosCfg = engine._cachedConfig
            nosCfg.mode = .hqNOSPCM
            engine._cachedConfig = nosCfg
            engine._isLocalFilePlaybackActive = false
            engine._isPipelineActive = true
            return prev
        }
        let prevTapRate = tap.sampleRate

        engine.captureRingBuffer.reset()
        tap.setFormatSync(sampleRate: 48_000, bitDepth: 24, notifyEngineOnRateChange: false)

        var relatchedRateHz: Int? = nil
        tap.onPostDecoderRelatchExecutedForTesting = { rate in
            relatchedRateHz = rate
        }

        defer {
            tap.onPostDecoderRelatchExecutedForTesting = nil
            os_unfair_lock_lock(&tap.mutingGuardSpinLock)
            tap.isAwaitingPostDecoderTapRelatchFlag = false
            tap.suppressPreDecoderAudioUntilRelatchFlag = false
            tap.suppressPreDecoderDeadlineNs = 0
            tap.hasActiveInputStreamASBD = false
            os_unfair_lock_unlock(&tap.mutingGuardSpinLock)
            tap.setFormatSync(sampleRate: prevTapRate, bitDepth: 24, notifyEngineOnRateChange: false)
            engine.captureRingBuffer.reset()
            engine.withStateLock {
                engine._isPipelineActive = savedEngineState.0
                engine._cachedConfig = savedEngineState.1
                engine._isLocalFilePlaybackActive = savedEngineState.2
            }
        }

        // 1. Arm post-decoder relatch (`WINNER` -1628 ms / `Vengeance` -300 ms scenario where Tap was created before GenericDecoder)
        tap.armPostDecoderTapRelatchForTesting(awaitingLiveDecoder: true, suppressDurationSec: 2.8)
        XCTAssertTrue(tap.isAwaitingPostDecoderTapRelatchForTesting)
        XCTAssertTrue(tap.isSuppressingPreDecoderAudioForTesting)

        // 2. Feed pre-decoder torn audio block (0.75 amplitude noise) into `processCoreAudioInput` -> must be 100% zero-suppressed!
        let frames = 256
        var preNoise = [Float](repeating: 0.75, count: frames * 2)
        preNoise.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: raw.baseAddress)
            )
            withUnsafePointer(to: &abl) { ablPtr in
                tap.processCoreAudioInput(inInputData: ablPtr)
            }
        }

        XCTAssertEqual(engine.captureRingBuffer.availableFramesToRead, frames)
        var readL = [Float](repeating: 1.0, count: frames)
        var readR = [Float](repeating: 1.0, count: frames)
        let readPre = readL.withUnsafeMutableBufferPointer { lp in
            readR.withUnsafeMutableBufferPointer { rp in
                engine.captureRingBuffer.readPlanar(intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, maxFrames: frames)
            }
        }
        XCTAssertEqual(readPre, frames)
        for i in 0..<frames {
            XCTAssertEqual(readL[i], 0.0, "Pre-decoder torn HALS_Tap frames must be 100% zero-suppressed before GenericDecoder latches")
            XCTAssertEqual(readR[i], 0.0)
        }

        // 3. `Music.app` initializes `GenericDecoder` at 96.0 kHz (`WINNER`) -> triggers one-shot post-decoder relatch!
        tap.notifyLiveTrackDecoderConfirmed(sampleRateHz: 96_000, allowInTesting: true)
        tap.runSyncOnQueue {}

        XCTAssertEqual(relatchedRateHz, 96_000)
        XCTAssertFalse(tap.isAwaitingPostDecoderTapRelatchForTesting)
        XCTAssertFalse(tap.isSuppressingPreDecoderAudioForTesting)
        XCTAssertEqual(tap.sampleRate, 96_000)

        // 4. Subsequent clean 96.0 kHz stereo sine passes straight into `captureRingBuffer` and renders clean `96 -> 768 kHz` `HQ NOS PCM`!
        engine.captureRingBuffer.reset()
        var cleanSine = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let ph = 2.0 * Double.pi * 1_000.0 * Double(i) / 96_000.0
            cleanSine[i * 2 + 0] = Float(0.5 * sin(ph))
            cleanSine[i * 2 + 1] = Float(0.5 * cos(ph))
        }
        cleanSine.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: raw.baseAddress)
            )
            withUnsafePointer(to: &abl) { ablPtr in
                tap.processCoreAudioInput(inInputData: ablPtr)
            }
        }

        let readPost = readL.withUnsafeMutableBufferPointer { lp in
            readR.withUnsafeMutableBufferPointer { rp in
                engine.captureRingBuffer.readPlanar(intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, maxFrames: frames)
            }
        }
        XCTAssertEqual(readPost, frames)
        for i in 0..<frames {
            XCTAssertEqual(readL[i], cleanSine[i * 2 + 0], accuracy: 1.0e-6)
            XCTAssertEqual(readR[i], cleanSine[i * 2 + 1], accuracy: 1.0e-6)
        }
    }

    func testJudgementToWinner44k1To96kNaturalTransitionAfterEndOfTrackSeekLocks96kWithoutPoisoningCache() {
        let monitor = BitPerfectLogMonitor.shared
        let store = PlaybackStateStore.shared
        let prevSimLive = monitor.simulateLiveLogStreamAttachedForTesting
        let prevCacheState = store.withLock {
            (
                store.lastPlayerStatusCache,
                store.lastKnownPosition,
                store.lastSeekCommandTime,
                store.seekTargetPosition,
                store.seekTargetDate,
                store.isUserPaused
            )
        }

        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.clearTrackFormatCacheForTesting()
        monitor.cacheTrackFormat(
            artist: "ASH DA HERO",
            title: "Judgement (HYPERBEAT ver.)",
            catalogId: "1835644721",
            sampleRate: 44_100.0,
            bitDepth: 16
        )
        monitor.cacheTrackFormat(
            artist: "Shugo Nakamura",
            title: "WINNER",
            catalogId: "1796118624",
            sampleRate: 96_000.0,
            bitDepth: 24
        )

        defer {
            monitor.simulateLiveLogStreamAttachedForTesting = prevSimLive
            store.withLock {
                store.lastPlayerStatusCache = prevCacheState.0
                store.lastKnownPosition = prevCacheState.1
                store.lastSeekCommandTime = prevCacheState.2
                store.seekTargetPosition = prevCacheState.3
                store.seekTargetDate = prevCacheState.4
                store.isUserPaused = prevCacheState.5
            }
            monitor.resetTrackStateSyncForTesting()
        }

        // 1. Exact `amr.log:854-861` + Music.app unified log (`22:50:36 - 22:50:42`):
        //    `Judgement (HYPERBEAT ver.)` (`222.0s`, `44.1 kHz / 16-bit`) starts, and 5.4s later user seeks to `211.9s` (`10.1s` before EOF).
        let judgementTrack = TrackInfo(
            id: "1835644721",
            numericId: nil,
            name: "Judgement (HYPERBEAT ver.)",
            artist: "ASH DA HERO",
            album: "HYPERBEAT",
            duration: 222.0,
            sampleRate: 44_100,
            bitDepth: 16,
            catalogId: "1835644721"
        )
        store.withLock {
            store.isUserPaused = false
            store.lastKnownPosition = 5.4
            store.lastPlayerStatusCache = (
                timestamp: Date(),
                status: PlayerStatus(
                    playerState: "playing",
                    position: 5.4,
                    duration: 222.0,
                    volume: 100,
                    shuffle: false,
                    repeatMode: "off",
                    audioQuality: "Lossless (ALAC 16-bit/44.1kHz)",
                    track: judgementTrack
                )
            )
        }

        monitor.resetTrackStateSyncForTesting(
            trackKey: "ash da hero:judgement (hyperbeat ver.)",
            catalogId: "1835644721",
            expectedSampleRate: 44_100.0,
            expectedBitDepth: 16
        )

        // User scrubs to 211.9s (`22:50:42.215`)
        store.withLock {
            let now = Date()
            store.lastSeekCommandTime = now
            store.seekTargetDate = now
            store.seekTargetPosition = 211.9
            store.lastKnownPosition = 211.9
        }

        // +91ms (`22:50:42.306`): Judgement's own 44.1 kHz / 16-bit seek decoder & FigPlaybackReport `<I/GQA.01>`
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0x911e173e0) Input format:  2 ch,  44100 Hz, qlac (0x00000001) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x91f0d2300|P/XY]: <0x90e584e00|I/GQA.01>: [AudioFormat qlac is  decodable] [AudioChannels 2] [Rendition Lossless] [SampleRate 44100] [BitDepth 16]"
        )

        // +145ms (`22:50:42.360`): Music.app immediately gaplessly pre-buffers `WINNER` (`96.0 kHz, 24-bit`)!
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0x90f97bca0) Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x920693c00) Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )

        // +152ms (`22:50:42.367`): Judgement's post-seek `subaq_performStartupSync` (`44100 Hz, media time 211.927`) MUST NOT wipe `pendingNextTrackFormat`!
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x911d6e680:0x90f53ed80] RP/XY.733 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime -498 (-0.011 seconds), faq->srcASBD->mSampleRate 44100, mHostTime 4826070389689 (201086.266 seconds) }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Judgement itself must remain locked on 44.1 kHz until EOF")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 96_000.0, "WINNER's 96.0 kHz prebuffer after end-of-track seek must survive Judgement's 44.1 kHz startupSync")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.bitDepth, 24)

        // 2. Also verify boundary `FigPlaybackReport` (`<I/DKW.01>`) + `subaq_performStartupSync` (`96000 Hz, -0.011s`) arriving 393 ms BEFORE `playerInfo` (`22:50:52.446-456`)
        //    even if `pendingNextTrackFormat` had not been populated earlier!
        monitor.pendingNextTrackFormat = nil
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x91f0d2300|P/XY]: <0x90e586a00|I/DKW.01>: [AudioFormat qlac is  decodable] [AudioChannels 2] [Rendition Lossless] [SampleRate 96000] [BitDepth 24]"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x90f98ad80:0x90f53ca80] RP/XY.734 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime -1092 (-0.011 seconds), faq->srcASBD->mSampleRate 96000, mHostTime 4826312528921 (201096.355 seconds) }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Outgoing track must not prematurely claim incoming FigPlaybackItem")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 96_000.0, "Boundary FigPlaybackItem <I/DKW.01> ahead of playerInfo must populate pendingNextTrackFormat")
        XCTAssertEqual(monitor.pendingNextTrackFormat?.bitDepth, 24)

        // 3. `22:50:52.839`: `PlayerStatusEngine` detects track change to `Shugo Nakamura — WINNER` -> must lock `96.0 kHz / 24-bit` IMMEDIATELY at `0:00`!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "shugo nakamura:winner",
            catalogId: "1796118624",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Judgement -> WINNER natural transition must switch immediately to 96.0 kHz")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "Shugo Nakamura", title: "WINNER", catalogId: "1796118624")?.sampleRate,
            96_000.0,
            "WINNER's 96.0 kHz cache entry must never be overwritten with 44.1 kHz"
        )
    }

    func testHardwareMuteDetectionAndLaunchTerminationSanitizerGuards() {
        let mgr = CoreAudioDeviceManager.shared
        // Invalid / zero device ID must safely report false without CoreAudio HAL errors
        XCTAssertFalse(mgr.isHardwareMuted(for: 0))

        // Under XCTest environment, launch & termination sanitizers must be safe no-ops that never mutate live hardware
        AppStorageProvider.shared.set("AppleUSBAudioEngine:TestDAC:1", forKey: CoreAudioDeviceManager.persistedMutingGuardMutedUIDKey)
        mgr.sanitizeDefaultOutputDeviceOnLaunch(startingDSPPipelineImmediately: false)
        mgr.forceReleaseMutingGuardForTermination()
        AppStorageProvider.shared.removeObject(forKey: CoreAudioDeviceManager.persistedMutingGuardMutedUIDKey)
    }

    func testCrossGridClockSwitchContentionNeverFlashesNilTrackOrDoubleReloadsArtwork() {
        let store = PlaybackStateStore.shared
        let engine = PlayerStatusEngine.shared
        let monitor = BitPerfectLogMonitor.shared
        let prevMonitorEnabled = monitor.isEnabled

        let likeFlames = TrackInfo(
            id: "1573895296",
            numericId: nil,
            name: "Like Flames",
            artist: "MindaRyn",
            album: "Like Flames - Single",
            duration: 245.0,
            hasArtwork: true,
            artworkUrl: "https://is1-ssl.mzstatic.com/image/thumb/Music125/like_flames_600x600bb.jpg",
            favorited: false,
            isLocal: false,
            catalogId: "1573895296"
        )
        let winner = TrackInfo(
            id: "1796118624",
            numericId: nil,
            name: "WINNER",
            artist: "Shugo Nakamura",
            album: "WINNER - Single",
            duration: 218.0,
            hasArtwork: true,
            artworkUrl: "https://is1-ssl.mzstatic.com/image/thumb/Music221/winner_600x600bb.jpg",
            favorited: true,
            isLocal: false,
            catalogId: "1796118624"
        )

        defer {
            monitor.isEnabled = prevMonitorEnabled
            monitor.removeCachedFormat(artist: "Shugo Nakamura", title: "WINNER", catalogId: "1796118624")
            store.resetPlaybackState()
        }

        monitor.isEnabled = true
        monitor.cacheTrackFormat(
            artist: "Shugo Nakamura",
            title: "WINNER",
            catalogId: "1796118624",
            sampleRate: 96_000.0,
            bitDepth: 24
        )

        // 1. Seed initial status on `Like Flames` (44.1 kHz), then advance custom queue to `WINNER` (96.0 kHz)
        //    and invalidate `lastPlayerStatusCache` (exact sequence during a 900 ms cross-grid USB DAC + Tap switch).
        store.withLock {
            store.playbackGeneration &+= 1
            store.isCustomQueuePlayback = true
            store.activeCustomQueue = [likeFlames, winner]
            store.activeCustomQueueIndex = 0
            store.activeCustomQueueName = "Очередь"
            store.isUserPaused = false
            store.lastPlayerStatusCache = (
                Date(),
                PlayerStatus(
                    playerState: "playing",
                    position: 244.8,
                    duration: 245.0,
                    volume: 100,
                    track: likeFlames
                )
            )
        }

        // Advance queue index to `WINNER` and invalidate `lastPlayerStatusCache` (setting it to `nil`)
        store.withLock {
            store.activeCustomQueueIndex = 1
        }
        store.invalidateStatusCache()
        XCTAssertNil(store.withLock { store.lastPlayerStatusCache })
        XCTAssertNotNil(store.withLock { store.lastFallbackPlayerStatus }, "Fallback snapshot must survive cache invalidation")

        // 2. Simulate `statusLock` held > 400 ms by Thread A inside `sampleMusicAppStatusLocked` during DAC clock switch:
        //    `buildContentionOrTimeoutFallbackStatus()` MUST return `WINNER` (never `Like Flames`, and NEVER `track == nil`!)
        let contentionStatus = engine.buildContentionOrTimeoutFallbackStatus()
        XCTAssertEqual(contentionStatus.playerState, "playing")
        XCTAssertEqual(contentionStatus.track?.name, "WINNER")
        XCTAssertEqual(contentionStatus.track?.artist, "Shugo Nakamura")
        XCTAssertEqual(contentionStatus.track?.catalogId, "1796118624")
        XCTAssertEqual(contentionStatus.track?.artworkUrl, "https://is1-ssl.mzstatic.com/image/thumb/Music221/winner_600x600bb.jpg")
        XCTAssertEqual(contentionStatus.track?.sampleRate, 96_000)
        XCTAssertEqual(contentionStatus.track?.bitDepth, 24)
        XCTAssertTrue(contentionStatus.audioQuality.contains("96"), "Expected 96 kHz Hi-Res quality, got \(contentionStatus.audioQuality)")

        // 3. Also verify Web UI bundle contains canonical same-track identity & zero-dim artwork upgrade guard
        let bundledJS = WebUIContent.appJS
        XCTAssertTrue(bundledJS.contains("function areTracksSameIdentity("))
        XCTAssertTrue(bundledJS.contains("isSameTrackArtworkUpgrade"))
    }

    func testUAC2ExternalClientQuiescenceWaitsForSustainedMultiContextDetachAndDrains90ms() {
        // 1. Exact live Bit-Perfect (96 kHz, 24-bit 0x14) -> HQ NOS PCM (768 kHz, 32-bit 0x4c) handoff race:
        //    Two CoreAudio IOContexts (e.g. Context 57678 + Music.app Context 57690) detach with a transient `false` gap.
        //    Must NOT exit on the first `false`; must wait for 3 consecutive `false` polls AND drain 90 ms for
        //    `CADefaultDeviceAggregate` deactivation (~66 ms) + XMOS UAC2 `AltSetting = 0` FIFO reset.
        let sequence1: [Bool] = [true, true, false, true, false, false, false]
        var cursor1 = 0
        var sleeps1: [Int] = []
        let outcome1 = HALDeviceManager.evaluateExternalClientQuiescence(
            maxWaitMs: 360,
            pollIntervalMs: 8,
            requiredConsecutiveIdlePolls: 3,
            postStopUAC2DrainMs: 90,
            assumedInitiallyActive: false,
            isDeviceRunning: {
                let val = cursor1 < sequence1.count ? sequence1[cursor1] : false
                cursor1 += 1
                return val
            },
            sleepMs: { sleeps1.append($0) }
        )
        XCTAssertTrue(outcome1.sawActiveExternalIO)
        XCTAssertTrue(outcome1.reachedSustainedIdle)
        XCTAssertEqual(outcome1.appliedPostStopUAC2DrainMs, 90)
        XCTAssertGreaterThanOrEqual(cursor1, 7, "Must not exit early on single transient idle poll between detaching IOContexts")

        // 2. DAC stream stopped inside `setDefaultOutputWithVerification` (~28 ms) right before polling starts:
        //    `assumedInitiallyActive = true` MUST still enforce the full 90 ms post-stop UAC2 drain!
        var sleeps2: [Int] = []
        let outcome2 = HALDeviceManager.evaluateExternalClientQuiescence(
            maxWaitMs: 360,
            pollIntervalMs: 8,
            requiredConsecutiveIdlePolls: 3,
            postStopUAC2DrainMs: 90,
            assumedInitiallyActive: true,
            isDeviceRunning: { false },
            sleepMs: { sleeps2.append($0) }
        )
        XCTAssertTrue(outcome2.sawActiveExternalIO)
        XCTAssertTrue(outcome2.reachedSustainedIdle)
        XCTAssertEqual(outcome2.appliedPostStopUAC2DrainMs, 90)

        // 3. Already-idle DAC (`assumedInitiallyActive = false`, `isRunning == false`):
        //    Confirms 3 consecutive idle polls and applies 0 ms post-stop drain!
        var sleeps3: [Int] = []
        let outcome3 = HALDeviceManager.evaluateExternalClientQuiescence(
            maxWaitMs: 360,
            pollIntervalMs: 8,
            requiredConsecutiveIdlePolls: 3,
            postStopUAC2DrainMs: 90,
            assumedInitiallyActive: false,
            isDeviceRunning: { false },
            sleepMs: { sleeps3.append($0) }
        )
        XCTAssertFalse(outcome3.sawActiveExternalIO)
        XCTAssertTrue(outcome3.reachedSustainedIdle)
        XCTAssertEqual(outcome3.totalPolls, 3)
        XCTAssertEqual(outcome3.appliedPostStopUAC2DrainMs, 0)
        XCTAssertEqual(sleeps3, [8, 8])

        // 4. Late transient wake during post-stop drain extends drain slices cleanly (bounded by cap):
        var drainPollIdx = 0
        let outcome4 = HALDeviceManager.evaluateExternalClientQuiescence(
            maxWaitMs: 360,
            pollIntervalMs: 8,
            requiredConsecutiveIdlePolls: 3,
            postStopUAC2DrainMs: 90,
            assumedInitiallyActive: true,
            isDeviceRunning: {
                defer { drainPollIdx += 1 }
                // First 3 polls idle, then 1 transient wake during drain slice #2, then idle
                return drainPollIdx == 4
            },
            sleepMs: { _ in }
        )
        XCTAssertTrue(outcome4.sawActiveExternalIO)
        XCTAssertTrue(outcome4.reachedSustainedIdle)
        XCTAssertEqual(outcome4.appliedPostStopUAC2DrainMs, 100)
    }

    func testTwoStageUAC2SubslotAlignmentStages96kHz32BitNonMixableBefore768kHzClockSwitch() {
        func makePCMDesc(
            rate: Float64,
            bits: UInt32,
            bytesPerFrame: UInt32,
            flags: AudioFormatFlags
        ) -> AudioStreamRangedDescription {
            let asbd = AudioStreamBasicDescription(
                mSampleRate: rate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags,
                mBytesPerPacket: bytesPerFrame,
                mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: 2,
                mBitsPerChannel: bits,
                mReserved: 0
            )
            return AudioStreamRangedDescription(
                mFormat: asbd,
                mSampleRateRange: AudioValueRange(mMinimum: rate, mMaximum: rate)
            )
        }

        // Exact discrete format matrix of Topping E30 II Lite (XMOS XU208 + AK4493S, Stream 93 PHYS):
        let discreteRates: [Float64] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000]
        var e30PhysicalFormats: [AudioStreamRangedDescription] = []
        for r in discreteRates {
            e30PhysicalFormats.append(makePCMDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x0c)) // 32-bit Mixable
            e30PhysicalFormats.append(makePCMDesc(rate: r, bits: 24, bytesPerFrame: 6, flags: 0x14)) // 24-bit Mixable (UAC2 AltSetting 2, bSubslotSize=3)
            e30PhysicalFormats.append(makePCMDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x4c)) // 32-bit Non-Mixable (UAC2 AltSetting 1, bSubslotSize=4)
            e30PhysicalFormats.append(makePCMDesc(rate: r, bits: 24, bytesPerFrame: 6, flags: 0x54)) // 24-bit Non-Mixable
        }

        let cur96Mixable24 = makePCMDesc(rate: 96_000, bits: 24, bytesPerFrame: 6, flags: 0x14).mFormat
        let target768NonMixable32 = makePCMDesc(rate: 768_000, bits: 32, bytesPerFrame: 8, flags: 0x4c).mFormat

        // 1. WINNER case: 96 kHz 24-bit Mixable (0x14) -> 768 kHz 32-bit Non-Mixable (0x4c)
        //    MUST stage 96 kHz 32-bit Non-Mixable (0x4c) first so UAC2 AltSetting 2 (6 B/f) -> AltSetting 1 (8 B/f)
        //    completes without PLL clock change before 96 kHz -> 768 kHz!
        let stage1 = HALDeviceManager.selectIntermediateSameRateFormatStageASBD(
            currentPhysicalASBD: cur96Mixable24,
            targetPhysicalASBD: target768NonMixable32,
            availablePhysicalFormats: e30PhysicalFormats,
            preferNonMixable: true
        )
        XCTAssertNotNil(stage1)
        XCTAssertEqual(stage1?.mSampleRate, 96_000.0)
        XCTAssertEqual(stage1?.mBitsPerChannel, 32)
        XCTAssertEqual(stage1?.mBytesPerFrame, 8)
        XCTAssertEqual(stage1?.mFormatFlags, 0x4c)

        // 2. 44.1 kHz 24-bit Mixable (0x14) -> 705.6 kHz 32-bit Non-Mixable (0x4c) stages 44.1 kHz 32-bit 0x4c
        let cur44Mixable24 = makePCMDesc(rate: 44_100, bits: 24, bytesPerFrame: 6, flags: 0x14).mFormat
        let target705NonMixable32 = makePCMDesc(rate: 705_600, bits: 32, bytesPerFrame: 8, flags: 0x4c).mFormat
        let stage2 = HALDeviceManager.selectIntermediateSameRateFormatStageASBD(
            currentPhysicalASBD: cur44Mixable24,
            targetPhysicalASBD: target705NonMixable32,
            availablePhysicalFormats: e30PhysicalFormats,
            preferNonMixable: true
        )
        XCTAssertEqual(stage2?.mSampleRate, 44_100.0)
        XCTAssertEqual(stage2?.mBitsPerChannel, 32)
        XCTAssertEqual(stage2?.mFormatFlags, 0x4c)

        // 3. Already in 32-bit Non-Mixable 0x4c (e.g. 705.6 kHz <-> 768.0 kHz cross-grid NOS/DoP track transition):
        //    MUST return `nil` (zero redundant intermediate call)!
        let stageCrossGrid = HALDeviceManager.selectIntermediateSameRateFormatStageASBD(
            currentPhysicalASBD: target705NonMixable32,
            targetPhysicalASBD: target768NonMixable32,
            availablePhysicalFormats: e30PhysicalFormats,
            preferNonMixable: true
        )
        XCTAssertNil(stageCrossGrid)

        // 4. Bit-Perfect Passthrough (`preferNonMixable = false`) or DAC lacking 96 kHz 0x4c returns `nil` cleanly
        XCTAssertNil(
            HALDeviceManager.selectIntermediateSameRateFormatStageASBD(
                currentPhysicalASBD: cur96Mixable24,
                targetPhysicalASBD: target768NonMixable32,
                availablePhysicalFormats: e30PhysicalFormats,
                preferNonMixable: false
            )
        )
        let hiRateOnlyFormats = e30PhysicalFormats.filter { $0.mSampleRateRange.mMinimum >= 352_800 }
        XCTAssertNil(
            HALDeviceManager.selectIntermediateSameRateFormatStageASBD(
                currentPhysicalASBD: cur96Mixable24,
                targetPhysicalASBD: target768NonMixable32,
                availablePhysicalFormats: hiRateOnlyFormats,
                preferNonMixable: true
            )
        )
    }

    func testPostDecoderRelatchArmsEvenWhenDecoderLoggedDuringUSBDACClockLock() {
        // 1. Exact `12:19:57` `Judgement (44.1 kHz) -> WINNER (96.0 kHz)` race on `HQ NOS PCM`:
        //    `ACCPEDecoderWrapper (96000 Hz)` logged at `57.552` during the `565 ms` USB DAC `768 kHz` clock lock
        //    (`173 ms` BEFORE `Tap 149` was created at `57.725`), so `awaitingDecoder == false` while `logStreamLive == true`.
        //    Because `AMRHiResBridge` switched `44.1 -> 96.0 kHz` (`virtualHostClockSwitchedSinceLastLiveRelatch == true`)
        //    and `Music.app` was held paused (`isHoldingTransportForClockLock == true`), relatch + pre-relatch suppression MUST arm!
        let judgementToWinnerDecision = AudioProcessTapService.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: false,
            shouldMute: true,
            awaitingDecoder: false,
            virtualHostClockSwitchedSinceLastLiveRelatch: true,
            isHoldingTransportForClockLock: true
        )
        XCTAssertEqual(
            judgementToWinnerDecision,
            AudioProcessTapService.PostDecoderRelatchArmDecision(
                needsRelatch: true,
                suppressPreRelatchAudio: true
            )
        )

        // 2. UPnP NOS / mid-track `Bit-Perfect -> HQ NOS PCM` route/clock switch where `isHoldingTransportForClockLock == false`
        //    and `awaitingDecoder == false`, but `virtualHostClockSwitchedSinceLastLiveRelatch == true`:
        let routeOrClockSwitchOnly = AudioProcessTapService.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: false,
            shouldMute: true,
            awaitingDecoder: false,
            virtualHostClockSwitchedSinceLastLiveRelatch: true,
            isHoldingTransportForClockLock: false
        )
        XCTAssertTrue(routeOrClockSwitchOnly.needsRelatch)
        XCTAssertTrue(routeOrClockSwitchOnly.suppressPreRelatchAudio)

        // 3. Transport held for clock lock even on same virtual host rate (e.g. `AMRHiResBridge` was already parked at `96.0 kHz`):
        let transportHoldOnly = AudioProcessTapService.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: false,
            shouldMute: true,
            awaitingDecoder: false,
            virtualHostClockSwitchedSinceLastLiveRelatch: false,
            isHoldingTransportForClockLock: true
        )
        XCTAssertTrue(transportHoldOnly.needsRelatch)
        XCTAssertTrue(transportHoldOnly.suppressPreRelatchAudio)

        // 4. `isPostDecoderRelatch == true` MUST disarm to prevent infinite relatch loops:
        let postRelatchPass = AudioProcessTapService.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: true,
            shouldMute: true,
            awaitingDecoder: true,
            virtualHostClockSwitchedSinceLastLiveRelatch: true,
            isHoldingTransportForClockLock: true
        )
        XCTAssertFalse(postRelatchPass.needsRelatch)
        XCTAssertFalse(postRelatchPass.suppressPreRelatchAudio)

        // 5. Unmuted passive FFT analyzer tap (`shouldMute == false`) or steady same-clock muted tap must NOT arm:
        let unmutedPassive = AudioProcessTapService.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: false,
            shouldMute: false,
            awaitingDecoder: true,
            virtualHostClockSwitchedSinceLastLiveRelatch: true,
            isHoldingTransportForClockLock: true
        )
        XCTAssertFalse(unmutedPassive.needsRelatch)
        XCTAssertFalse(unmutedPassive.suppressPreRelatchAudio)

        let steadySameClock = AudioProcessTapService.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: false,
            shouldMute: true,
            awaitingDecoder: false,
            virtualHostClockSwitchedSinceLastLiveRelatch: false,
            isHoldingTransportForClockLock: false
        )
        XCTAssertFalse(steadySameClock.needsRelatch)
        XCTAssertFalse(steadySameClock.suppressPreRelatchAudio)

        // 6. Stream-scoped + host-clock-anchored tap (`isClockAnchoredAndRateLocked == true` on `com.amraudio.hires-bridge` stream 0)
        //    is already locked 1:1 in `HALS_IOEngine` BEFORE `Music.app` calls `AudioDeviceStart`, so destructive post-decoder
        //    live tap teardown MUST NEVER arm:
        let clockAnchoredLocked = AudioProcessTapService.evaluatePostDecoderRelatchArmDecision(
            isPostDecoderRelatch: false,
            shouldMute: true,
            awaitingDecoder: true,
            virtualHostClockSwitchedSinceLastLiveRelatch: true,
            isHoldingTransportForClockLock: true,
            isClockAnchoredAndRateLocked: true
        )
        XCTAssertFalse(clockAnchoredLocked.needsRelatch)
        XCTAssertFalse(clockAnchoredLocked.suppressPreRelatchAudio)
    }

    func testPostResumeAndIOProcRelatchFiresWithoutStallingOnLastSkipTimeOrPreDecoderSuppression() {
        let tap = AudioProcessTapService.shared
        let store = PlaybackStateStore.shared
        let prevRate = tap.currentFormatSync().sampleRate

        defer {
            tap.onPostDecoderRelatchExecutedForTesting = nil
            tap.clearVirtualHostClockSwitchedFlag()
            tap.setFormat(sampleRate: prevRate)
            store.resetPlaybackState()
        }

        // Simulate recent manual skip (`isTransitioningTrack == true` for 2.5s via `lastSkipTime`)
        // to prove `handlePostDecoderTapRelatchSignalOnQueue` does NOT stall for 2.5s!
        store.withLock {
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
            store.lastSkipTime = Date()
        }
        XCTAssertTrue(store.withLock { store.isTransitioningTrack })

        // 1. Verify `noteVirtualHostClockSwitched` + `notifyMusicTransportResumedAfterClockLock` triggers relatch
        //    even when `awaitingLiveDecoder == false` (decoder already logged during USB DAC clock lock):
        tap.setFormat(sampleRate: 96_000)
        tap.noteVirtualHostClockSwitched(toSampleRateHz: 96_000)
        XCTAssertTrue(tap.hasVirtualHostClockSwitchedSinceLastLiveRelatch)

        tap.armPostDecoderTapRelatchForTesting(
            awaitingLiveDecoder: false,
            suppressPreRelatchAudio: true,
            suppressDurationSec: 0.0 // lazy IOProc deadline
        )
        XCTAssertTrue(tap.isAwaitingPostDecoderTapRelatchForTesting)
        XCTAssertTrue(tap.isSuppressingPreDecoderAudioForTesting)

        let resumeRelatchExp = expectation(description: "Post-resume relatch executes without awaitingDecoder")
        var relatchedRate1: Int?
        tap.onPostDecoderRelatchExecutedForTesting = { rate in
            relatchedRate1 = rate
            resumeRelatchExp.fulfill()
        }

        tap.notifyMusicTransportResumedAfterClockLock(allowInTesting: true)
        wait(for: [resumeRelatchExp], timeout: 1.5)
        XCTAssertEqual(relatchedRate1, 96_000)
        XCTAssertFalse(tap.isAwaitingPostDecoderTapRelatchForTesting)
        XCTAssertFalse(tap.isSuppressingPreDecoderAudioForTesting)
        XCTAssertFalse(tap.hasVirtualHostClockSwitchedSinceLastLiveRelatch)

        // 2. Verify IOProc `processCoreAudioInput` triggers `tapControlSignalPostDecoderRelatch` EVEN WHILE
        //    `isPreDecoderSuppressed == true` (fixing the `!isPreDecoderSuppressed` deadlock when `GenericDecoder`
        //    logged earlier!), while suppressing pre-relatch noise from entering subscribers/DSP!
        tap.noteVirtualHostClockSwitched(toSampleRateHz: 96_000)
        tap.armPostDecoderTapRelatchForTesting(
            awaitingLiveDecoder: false,
            suppressPreRelatchAudio: true,
            suppressDurationSec: 0.0
        )

        let ioRelatchExp = expectation(description: "IOProc non-zero block signals relatch while keeping pre-relatch audio muted")
        var relatchedRate2: Int?
        tap.onPostDecoderRelatchExecutedForTesting = { rate in
            relatchedRate2 = rate
            ioRelatchExp.fulfill()
        }

        let frameCount = 256
        var leftSamples = [Float](repeating: 0.42, count: frameCount)
        var rightSamples = [Float](repeating: -0.42, count: frameCount)
        leftSamples.withUnsafeMutableBufferPointer { lBuf in
            rightSamples.withUnsafeMutableBufferPointer { rBuf in
                let byteSize = UInt32(frameCount * MemoryLayout<Float>.size)
                let ablPtr = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(ablPtr.unsafeMutablePointer) }
                ablPtr[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(lBuf.baseAddress))
                ablPtr[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(rBuf.baseAddress))
                tap.processCoreAudioInput(inInputData: ablPtr.unsafePointer)
            }
        }

        wait(for: [ioRelatchExp], timeout: 1.5)
        XCTAssertEqual(relatchedRate2, 96_000)
        XCTAssertFalse(tap.isAwaitingPostDecoderTapRelatchForTesting)
        XCTAssertFalse(tap.isSuppressingPreDecoderAudioForTesting)
        XCTAssertFalse(tap.hasVirtualHostClockSwitchedSinceLastLiveRelatch)
    }

    func testProveMidTrackCrossRateNextTrackPrebufferTriggersSingleHitlessMicroRelatchWithoutUnlocking48k() {
        let monitor = BitPerfectLogMonitor.shared
        let tap = AudioProcessTapService.shared
        let store = PlaybackStateStore.shared
        let engine = AudioEngineController.shared

        let prevAllowInTesting = monitor.allowMidTrackPrebufferRelatchInTesting
        let prevSettle = monitor.midTrackPrebufferRelatchSettleInterval
        monitor.queue.sync {
            monitor.allowMidTrackPrebufferRelatchInTesting = true
            monitor.midTrackPrebufferRelatchSettleInterval = 0.02
        }
        tap.resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: true)

        defer {
            tap.onMidTrackHitlessRelatchExecutedForTesting = nil
            tap.onMidTrackPrebufferPassiveVerifiedForTesting = nil
            tap.resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: true)
            monitor.queue.sync {
                monitor.allowMidTrackPrebufferRelatchInTesting = prevAllowInTesting
                monitor.midTrackPrebufferRelatchSettleInterval = prevSettle
            }
            store.resetPlaybackState()
        }

        // 1. Lock `ONE OK ROCK — Prove` at 48.0 kHz / 24-bit and advance playhead to 1:41.8 / 3:46.77
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e1061fc0) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        let switchCountAfterLock = monitor.formatSwitchCountForCurrentTrack

        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-101.8)
        }
        store.withLock {
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
            store.lastKnownPosition = 101.8
            let status = PlayerStatus(
                playerState: "playing",
                position: 101.8,
                duration: 226.77,
                track: TrackInfo(id: "1631270125", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 226.77)
            )
            store.lastPlayerStatusCache = (timestamp: Date(), status: status)
        }

        let flushGenBefore = engine.withStateLock { engine._discontinuityFlushGeneration }
        let holdBeginBefore = engine.withStateLock { engine._tapMicroRelatchHoldBeginGeneration }
        let microGenBefore = engine.withStateLock { engine._tapMicroRelatchGeneration }

        var destructiveRelatchCount = 0
        tap.onMidTrackHitlessRelatchExecutedForTesting = { _, _ in
            destructiveRelatchCount += 1
        }
        let passiveExp = expectation(description: "Passive zero-interruption mid-track prebuffer verification")
        var passiveEvents: [(active: Int, prebuffered: Int)] = []
        tap.onMidTrackPrebufferPassiveVerifiedForTesting = { activeHz, prebufHz in
            passiveEvents.append((activeHz, prebufHz))
            if passiveEvents.count == 1 {
                passiveExp.fulfill()
            }
        }

        // 2. At 1:41.8 (`1:43` audible click regression case `1.3`), Music.app finishes Prove's HLS download and attaches
        //    a cross-rate 88.2 kHz AudioQueue for `Mad World`: MUST NEVER mute input, dip UPOLS gain, or tear down Process Tap!
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e4776800) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertFalse(tap.isMidTrackRelatchInputMuted, "Mid-track prebuffer must NEVER mute Process Tap input (zero 1:43 dropout/click)")
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )

        wait(for: [passiveExp], timeout: 1.0)

        // 3. Active track format remains strictly locked on 48.0 kHz, next-track prebuffer is preserved at 88.2 kHz,
        //    and ZERO gain hold, ZERO discontinuity flush, and ZERO tap teardowns occurred!
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, switchCountAfterLock)
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 88_200.0)
        XCTAssertEqual(destructiveRelatchCount, 0)
        XCTAssertEqual(passiveEvents.count, 1)
        XCTAssertEqual(passiveEvents.first?.active, 48_000)
        XCTAssertEqual(passiveEvents.first?.prebuffered, 88_200)

        let flushGenAfter = engine.withStateLock { engine._discontinuityFlushGeneration }
        let holdBeginAfter = engine.withStateLock { engine._tapMicroRelatchHoldBeginGeneration }
        let microGenAfter = engine.withStateLock { engine._tapMicroRelatchGeneration }
        XCTAssertEqual(flushGenAfter, flushGenBefore, "Must never flush UPOLS FDL mid-song")
        XCTAssertEqual(holdBeginAfter, holdBeginBefore, "Must never dip AudioEngineController gain to 0.0 mid-song")
        XCTAssertEqual(microGenAfter, microGenBefore)

        // 4. Subsequent duplicate 88.2 kHz prebuffer logs on the same locked track remain deduplicated
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        tap.runSyncOnQueue {}
        usleep(40_000)
        tap.runSyncOnQueue {}
        XCTAssertEqual(passiveEvents.count, 1)
    }

    func testSaveYourselfExplicitStartHolds88200kHzAcross48kHzQlacFastStartWithoutCachePollution() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        let obsId = "test.saveyourself.explicit.faststart.\(UUID().uuidString)"
        defer {
            monitor.removeFormatChangedObserver(id: obsId)
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.isEnabled = prevEnabled
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.isEnabled = true
        monitor.coldHLSSettleInterval = 0.25
        monitor.hlsHiResFastStartHoldInterval = 0.16

        // 1. Pre-populate cached Hi-Res format for `ONE OK ROCK — Save Yourself` (`88.2 kHz / 24-bit`, `705.6 kHz` NOS)
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111", sampleRate: 88_200.0, bitDepth: 24)

        let lock = NSLock()
        var formatSwitches: [Double] = []
        monitor.addFormatChangedObserver(id: obsId) { rate, _, _ in
            lock.withLock { formatSwitches.append(rate) }
        }

        // 2. Explicit `play_album` start (`clearPrebuffer = true`, exact `amr.log:108-137` trace):
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:save yourself",
            catalogId: "1631270111",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(lock.withLock { formatSwitches }, [88_200.0])

        // 3. FairPlay HLS opens Segment 0 (`0.0–5.3s`) at `48.0 kHz / 24-bit qlac` (`RP/LA.131`):
        //    MUST hold `88.2 kHz` (`705.6 kHz` 44.1k grid) without dropping to `48.0 kHz` (`768 kHz` 48k grid) or polluting cache!
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x8efea4000:0x8e16f4a80] RP/LA.131 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e11bbbc0) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Save Yourself must hold 88.2 kHz across 48.0 kHz 24-bit qlac HLS fast-start Segment 0")
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            88_200.0,
            "48.0 kHz HLS Segment 0 must never overwrite cached 88.2 kHz Hi-Res format"
        )
        XCTAssertEqual(lock.withLock { formatSwitches }, [88_200.0], "Zero switches to 48 kHz grid allowed during Segment-0 fast-start")

        // 4. +50ms later (representing +551ms in `amr.log:137`), Segment 1 (`88.2 kHz / 24-bit qlac`, `RP/LA.134`) confirms Hi-Res:
        usleep(45_000)
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x8efea4380:0x8e16f4e00] RP/LA.134 Created new AudioQueue for format:'qlac' (0x716C6163), channelsPerFrame:2, framesPerPacket:4096, sampleRate:88200"
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e122c120) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        // Trailing Segment-0 FigPlaybackReport (`48000 Hz`) must also remain shielded!
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: <0x8ef552a00|I/CQM.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )

        RunLoop.current.run(until: Date().addingTimeInterval(0.22))
        monitor.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(lock.withLock { formatSwitches }, [88_200.0], "Save Yourself must lock 88.2 kHz once with zero 48 kHz grid excursion")
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Save Yourself", catalogId: "1631270111")?.sampleRate,
            88_200.0
        )

        // 5. Genuine CDN downgrade to 48.0 kHz / 24-bit (no 88.2 kHz Segment 1 arrives within hold window) MUST still self-heal after hold window:
        lock.withLock { formatSwitches.removeAll() }
        monitor.resetTrackStateSyncForTesting()
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:save yourself",
            catalogId: "1631270111",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e1999110) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0, "Initially holds 88.2 kHz during fast-start window")
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline && monitor.currentDetectedSampleRate != 48_000.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            monitor.queue.sync {}
        }
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Must self-heal to 48.0 kHz if no Hi-Res Segment 1 arrives within hold window")
    }

    func testVengeanceSameTrackStartupFigAudioQueueRebuildTriggersTapRelatchWhileSkippingPrebuiltGaplessQueue() {
        let monitor = BitPerfectLogMonitor.shared
        let tap = AudioProcessTapService.shared
        let store = PlaybackStateStore.shared

        let prevAllowRebuild = monitor.queue.sync { monitor.allowSameTrackQueueRebuildRelatchInTesting }
        monitor.queue.sync { monitor.allowSameTrackQueueRebuildRelatchInTesting = true }
        tap.resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: true)
        store.withLock {
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
        }

        defer {
            tap.onSameTrackQueueRebuildRelatchForTesting = nil
            tap.resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: true)
            os_unfair_lock_lock(&tap.mutingGuardSpinLock)
            tap.suppressPreDecoderAudioUntilRelatchFlag = false
            tap.suppressPreDecoderDeadlineNs = 0
            os_unfair_lock_unlock(&tap.mutingGuardSpinLock)
            monitor.queue.sync { monitor.allowSameTrackQueueRebuildRelatchInTesting = prevAllowRebuild }
            store.resetPlaybackState()
        }

        var rebuildRelatches: [(rate: Int, rp: Int?)] = []
        let rebuildLock = NSLock()
        tap.onSameTrackQueueRebuildRelatchForTesting = { rateHz, rp in
            rebuildLock.withLock { rebuildRelatches.append((rateHz, rp)) }
        }

        // Part A: Exact `coldrain — Vengeance` startup trace (`amr.log:525-554` + `steps/24100:50-128`):
        // 1. Pre-locked at `48.0 kHz / 24-bit`, `RP/LA.158` (`0x8e11bb3e0`) opens, and initial post-decoder relatch fires at `t1`:
        monitor.resetTrackStateSyncForTesting(
            trackKey: "coldrain:vengeance",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x8ef5bdc00:0x8e0d4d180] RP/LA.158 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e11bb3e0) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        // Simulate initial post-decoder Process Tap relatch completing on `RP/LA.158` (`17:02:24.758`):
        usleep(10_000)
        os_unfair_lock_lock(&tap.mutingGuardSpinLock)
        tap.isAwaitingPostDecoderTapRelatchFlag = false
        tap.suppressPreDecoderAudioUntilRelatchFlag = false
        tap.lastTapCaptureStartWallDate = Date()
        os_unfair_lock_unlock(&tap.mutingGuardSpinLock)

        // `RP/LA.158` startup sync arrives at `17:02:24.772` (built BEFORE `lastTapCaptureStartWallDate`) -> 0 extra relatches!
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x8ef5bdc00:0x8e0d4d180] RP/LA.158 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 0 (0.000 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 5635723364219 }"
        )
        tap.runSyncOnQueue {}
        XCTAssertEqual(rebuildLock.withLock { rebuildRelatches.count }, 0, "RP/LA.158 built before tap start must not trigger duplicate relatch")

        // 2. +20ms later (representing +102ms at `17:02:24.860`), Music.app disposes `RP/LA.158` and builds `RP/LA.159` (`0x8e1864ba0`):
        usleep(20_000)
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x8ef5bdc00:0x8e0d4ce00] RP/LA.159 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e1864ba0) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        // Pre-relatch torn frames MUST be immediately suppressed before `subaq_performStartupSync` arrives!
        let suppressedDuringRebuild = { () -> Bool in
            os_unfair_lock_lock(&tap.mutingGuardSpinLock)
            let v = tap.suppressPreDecoderAudioUntilRelatchFlag
            os_unfair_lock_unlock(&tap.mutingGuardSpinLock)
            return v
        }()
        XCTAssertTrue(suppressedDuringRebuild, "Must immediately suppress pre-relatch frames when RP/LA.159 rebuilds after tap start")

        // `RP/LA.159` finishes `AudioDeviceStart` and logs `subaq_performStartupSync` (`17:02:24.910`):
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x8ef5bdc00:0x8e0d4ce00] RP/LA.159 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 212 (0.004 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 5635726681040 }"
        )
        tap.runSyncOnQueue {}

        let eventsAfter159 = rebuildLock.withLock { rebuildRelatches }
        XCTAssertEqual(eventsAfter159.count, 1, "Must re-latch Process Tap onto rebuilt RP/LA.159 queue")
        XCTAssertEqual(eventsAfter159.first?.rate, 48_000)
        XCTAssertEqual(eventsAfter159.first?.rp, 159)

        // Duplicate `subaq_performStartupSync` line (`FigAudioQueueTimingShimGetCurrentTime` for `RP/LA.159`) must NOT relatch twice:
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x8ef5bdc00:0x8e0d4ce00] RP/LA.159 FigAudioQueueTimingShimGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 212 (0.004 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 5635726681040 }"
        )
        tap.runSyncOnQueue {}
        XCTAssertEqual(rebuildLock.withLock { rebuildRelatches.count }, 1)

        // Part B: `Mad World` (`1.2 ок`, `steps/24164`): `RP/LA.156` built BEFORE tap start must NOT relatch at `17:02:04.150`!
        rebuildLock.withLock { rebuildRelatches.removeAll() }
        tap.resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: true)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1631270129",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x8ef4eed80:0x8e0d4ce00] RP/LA.156 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:88200"
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e1864660) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        usleep(15_000)
        // Post-decoder tap relatch completes AFTER `RP/LA.156` was already built:
        os_unfair_lock_lock(&tap.mutingGuardSpinLock)
        tap.isAwaitingPostDecoderTapRelatchFlag = false
        tap.suppressPreDecoderAudioUntilRelatchFlag = false
        tap.lastTapCaptureStartWallDate = Date()
        os_unfair_lock_unlock(&tap.mutingGuardSpinLock)

        // +1.18s into Mad World, pre-attached `RP/LA.156` logs `subaq_performStartupSync` without any new `subaq_buildCAAudioQueue`:
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x8ef4eed80:0x8e0d4ce00] RP/LA.156 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 103482 (1.173 seconds), faq->srcASBD->mSampleRate 88200, mHostTime 5635228440408 }"
        )
        tap.runSyncOnQueue {}
        XCTAssertEqual(rebuildLock.withLock { rebuildRelatches.count }, 0, "Pre-attached gapless RP/LA.156 built before tap start must never trigger mid-intro relatch")

        // Part C: When `isClockAnchoredActiveTap == true` (stream-scoped + clock-anchored to `com.amraudio.hires-bridge` stream 0),
        // rebuilding `RP/LA` `FigAudioQueue` instances on stream 0 MUST NOT suppress pre-decoder audio or tear down Process Tap!
        rebuildLock.withLock { rebuildRelatches.removeAll() }
        tap.isClockAnchoredActiveTap = true
        defer { tap.isClockAnchoredActiveTap = false }
        usleep(15_000)
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x8ef4eed80:0x8e0d4ce00] RP/LA.199 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:88200"
        )
        XCTAssertFalse(
            tap.isSuppressingPreDecoderAudioForTesting,
            "Clock-anchored stream-0 tap must never suppress audio on same-rate FigAudioQueue rebuild"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x8ef4eed80:0x8e0d4ce00] RP/LA.199 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 128 (0.001 seconds), faq->srcASBD->mSampleRate 88200, mHostTime 5635228540408 }"
        )
        tap.runSyncOnQueue {}
        XCTAssertEqual(rebuildLock.withLock { rebuildRelatches.count }, 0, "Clock-anchored stream-0 tap must not tear down on same-rate queue rebuild")
    }

    func testMidTrackCrossRatePrebufferImmediatelyGatesTornTapInputAndSkipsNearTrackEnd() {
        let monitor = BitPerfectLogMonitor.shared
        let tap = AudioProcessTapService.shared
        let engine = AudioEngineController.shared
        let store = PlaybackStateStore.shared

        tap.resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: true)
        defer {
            tap.onMidTrackHitlessRelatchExecutedForTesting = nil
            tap.onMidTrackPrebufferPassiveVerifiedForTesting = nil
            tap.resetMidTrackPrebufferRelatchState(synchronizeOnQueueForTesting: true)
            store.resetPlaybackState()
        }

        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "GenericDecoder:   ACCPEDecoderWrapper.cpp:319   (0x8e1061fc0) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )

        // 1. Within `<= 4.5s` of track end (e.g. `So Far Gone -> Prove` `3.0s` before EOF), skips passive check cleanly:
        store.withLock {
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
            store.lastKnownPosition = 223.8
            let status = PlayerStatus(
                playerState: "playing",
                position: 223.8,
                duration: 226.77,
                track: TrackInfo(id: "1631270125", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 226.77)
            )
            store.lastPlayerStatusCache = (timestamp: Date(), status: status)
        }
        var destructiveRelatchCount = 0
        var passiveVerifyCount = 0
        tap.onMidTrackHitlessRelatchExecutedForTesting = { _, _ in destructiveRelatchCount += 1 }
        tap.onMidTrackPrebufferPassiveVerifiedForTesting = { _, _ in passiveVerifyCount += 1 }
        tap.notifyMidTrackCrossRatePrebufferAttached(
            trackKey: "one ok rock:prove",
            activeTrackRateHz: 48_000,
            prebufferedRateHz: 88_200,
            settleDelaySeconds: 0.01,
            allowInTesting: true
        )
        XCTAssertFalse(tap.isMidTrackRelatchInputMuted)
        usleep(25_000)
        tap.runSyncOnQueue {}
        XCTAssertEqual(destructiveRelatchCount, 0)
        XCTAssertEqual(passiveVerifyCount, 0)

        // 2. Mid-track (`1:41.8` AND `3:32` = `15s` before EOF on `Prove -> Mad World`, user cases `1.3` and `1.4`):
        //    MUST NEVER arm `isMidTrackRelatchInputMuted`, MUST NEVER arm `_tapMicroRelatchHoldBeginGeneration` (`0` gain hole),
        //    and MUST NEVER execute a mid-track tap teardown!
        store.withLock {
            store.lastKnownPosition = 211.7 // 15s before 226.77s EOF (`Prove -> Mad World` case `1.4`)
            let status = PlayerStatus(
                playerState: "playing",
                position: 211.7,
                duration: 226.77,
                track: TrackInfo(id: "1631270125", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 226.77)
            )
            store.lastPlayerStatusCache = (timestamp: Date(), status: status)
        }
        let holdBeginBefore = engine.withStateLock { engine._tapMicroRelatchHoldBeginGeneration }
        let doneExp = expectation(description: "Passive mid-track prebuffer verification completed with zero dropout")
        tap.onMidTrackPrebufferPassiveVerifiedForTesting = { _, _ in
            passiveVerifyCount += 1
            doneExp.fulfill()
        }

        tap.notifyMidTrackCrossRatePrebufferAttached(
            trackKey: "one ok rock:prove",
            activeTrackRateHz: 48_000,
            prebufferedRateHz: 88_200,
            settleDelaySeconds: 0.03,
            allowInTesting: true
        )
        XCTAssertFalse(tap.isMidTrackRelatchInputMuted, "Must NEVER mute Process Tap input mid-track (fixes 1.3 & 1.4 clicks)")
        let holdBeginDuring = engine.withStateLock { engine._tapMicroRelatchHoldBeginGeneration }
        XCTAssertEqual(holdBeginDuring, holdBeginBefore, "Must NEVER dip AudioEngineController gain to 0.0 mid-track")

        wait(for: [doneExp], timeout: 1.0)
        XCTAssertFalse(tap.isMidTrackRelatchInputMuted)
        XCTAssertEqual(engine.withStateLock { engine._tapMicroRelatchHoldDeadlineNs }, 0)
        XCTAssertEqual(destructiveRelatchCount, 0)
        XCTAssertEqual(passiveVerifyCount, 1)
    }

    func testJudgement44kToWinner96kNOSPreBindsTapBeforeDACLockAndRendersZeroNoiseWaveform() {
        let tap = AudioProcessTapService.shared
        let engine = AudioEngineController.shared

        // Part 1: Verify pre-DAC-lock Process Tap pre-binding & `setSilentStandby(true)` zero-filtering / intro-preservation
        // state machine (`Judgement 44.1 kHz -> WINNER 96.0 kHz` manual `Next`, user case `2.2`):
        let prevCfg = engine.currentConfigurationSnapshot()
        defer {
            tap.onDSPTapBoundForTesting = nil
            engine.setSilentStandby(false)
            engine.withStateLock {
                engine._cachedConfig = prevCfg
                engine._isStartingDSPPipelinePass = false
                engine._isPreBoundTapCaptureOpen = false
                engine._isRejectingTapInputDuringBridgeSwitch = false
                engine._pendingOutputDeviceID = 0
                engine._isPipelineActive = false
            }
            engine.captureRingBuffer.reset()
        }

        var nosCfg = prevCfg
        nosCfg.mode = .hqNOSPCM
        nosCfg.nosDitherMode = .lns15
        nosCfg.zohCompensationEnabled = true
        nosCfg.oversamplerBackend = .metalOverlapSave

        engine.captureRingBuffer.reset()
        engine.withStateLock {
            engine._cachedConfig = nosCfg
            engine._sourceSampleRateHz = 96_000
            engine._isPipelineActive = false
            engine._isLocalFilePlaybackActive = false
            engine._isStartingDSPPipelinePass = true
            engine._pendingOutputDeviceID = 90 // Simulated hogged E30 II Lite
            engine._isRejectingTapInputDuringBridgeSwitch = true
            engine._isPreBoundTapCaptureOpen = false
        }
        XCTAssertTrue(engine.isActiveOrStartingDSPPipelineHook, "Cold/cross-grid DSP reconfiguration must report starting hook so tap binds as .muted")
        XCTAssertEqual(engine.activeOrPendingHardwareOutputDeviceID, 90)
        XCTAssertFalse(engine.isAcceptingProcessTapCapture, "Old 44.1 kHz frames must be rejected while AMRHiResBridge switches 44.1 -> 96.0 kHz")

        // Stale 44.1 kHz block arriving during AMRHiResBridge switch MUST be dropped:
        let staleInterleaved = [Float](repeating: 0.75, count: 512 * 2)
        staleInterleaved.withUnsafeBufferPointer { ptr in
            engine.feedInterleavedFloat32FromTap(interleaved: ptr.baseAddress!, frames: 512, channels: 2, peakAbs: 0.75)
        }
        XCTAssertEqual(engine.captureRingBuffer.availableFramesToRead, 0)

        // AMRHiResBridge is now at 96.0 kHz -> pre-bind Process Tap BEFORE USB DAC startOutput (650 ms):
        var boundTapRates: [Int] = []
        tap.onDSPTapBoundForTesting = { boundTapRates.append($0) }
        engine.setSilentStandby(true)
        engine.withStateLock {
            engine._isRejectingTapInputDuringBridgeSwitch = false
            engine._isPreBoundTapCaptureOpen = true
        }
        tap.bindCaptureForActiveDSPEngineSync(sampleRate: 96_000)
        XCTAssertEqual(boundTapRates, [96_000])
        XCTAssertEqual(tap.sampleRate, 96_000)

        // Idle digital zeros arriving during the first 600 ms of USB DAC lock are discarded (`0` latency buildup):
        let silentInterleaved = [Float](repeating: 0.0, count: 512 * 2)
        for _ in 0..<8 {
            silentInterleaved.withUnsafeBufferPointer { ptr in
                engine.feedInterleavedFloat32FromTap(interleaved: ptr.baseAddress!, frames: 512, channels: 2, peakAbs: 0.0)
            }
        }
        XCTAssertEqual(engine.captureRingBuffer.availableFramesToRead, 0, "Idle silence during DAC UAC2 lock must not add latency")

        // At t = +600 ms (50 ms before USB DAC finishes locking), Music.app starts WINNER (96 kHz interleaved Float32 `0x9`):
        let introFrames = 1024
        var winnerIntro = [Float](repeating: 0.0, count: introFrames * 2)
        for n in 0..<introFrames {
            let s = Float(0.5 * sin(2.0 * Double.pi * 1000.0 * Double(n) / 96_000.0))
            winnerIntro[n * 2] = s
            winnerIntro[n * 2 + 1] = -s
        }
        winnerIntro.withUnsafeBufferPointer { ptr in
            engine.feedInterleavedFloat32FromTap(interleaved: ptr.baseAddress!, frames: introFrames, channels: 2, peakAbs: 0.5)
        }
        XCTAssertEqual(engine.captureRingBuffer.availableFramesToRead, introFrames, "WINNER non-zero intro frames must be captured from sample 0")

        // Part 2: End-to-end `HQ NOS PCM` DSP chain verification across `44.1 -> 705.6 kHz` (`Judgement`) -> `96.0 -> 768.0 kHz` (`WINNER`)
        // and `48.0 -> 768.0 kHz` (`Prove` continuous across 1:43 prebuffer):
        let oversampler = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 2048, maxInputFrames: 1024)
        var zoh = NOSZOHCompensator()
        let limiter = NOSTruePeakOversampledLimiter(sampleRateHz: 705_600)
        var quantL = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 20, sampleRateHz: 705_600, seed: 0x1234_5678_9ABC_DEF0)
        var quantR = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 20, sampleRateHz: 705_600, seed: 0x0FED_CBA9_8765_4321)

        let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: 512)
        let osBuf = AlignedPlanarDoubleBuffer(capacityFrames: 512 * 16 + 64)
        var packedOut = [Int32](repeating: 0, count: (512 * 16 + 64) * 2)

        let runBlocksAndVerifyCleanSine: (Int, Int, Double, Int, Int?) -> Void = { inRate, outRate, freqHz, blockCount, midTrackPrebufferBlock in
            oversampler.reset()
            zoh.reset()
            limiter.updateSampleRate(outRate)
            limiter.reset()
            quantL.sampleRateHz = outRate
            quantR.sampleRateHz = outRate
            quantL.reset()
            quantR.reset()

            let ratio = outRate / inRate
            let expectedMaxStep = (2.0 * Double.pi * freqHz / Double(outRate)) * 0.55 + 0.015 // 20-bit LNS15 + sine slope bound
            var prevOutL: Double? = nil
            var steadySamplesChecked = 0

            for b in 0..<blockCount {
                if let triggerBlock = midTrackPrebufferBlock, b == triggerBlock {
                    tap.notifyMidTrackCrossRatePrebufferAttached(
                        trackKey: "one ok rock:prove",
                        activeTrackRateHz: inRate,
                        prebufferedRateHz: 88_200,
                        settleDelaySeconds: 0.0,
                        allowInTesting: true
                    )
                    tap.runSyncOnQueue {}
                }
                for i in 0..<512 {
                    let t = Double(b * 512 + i) / Double(inRate)
                    let v = 0.5 * sin(2.0 * Double.pi * freqHz * t)
                    inBuf.left[i] = v
                    inBuf.right[i] = -v
                }
                let produced = oversampler.oversampleStereoBlock(
                    inputL: inBuf.left,
                    inputR: inBuf.right,
                    inputFrames: 512,
                    inputRateHz: inRate,
                    targetRateHz: outRate,
                    outputBuffer: osBuf
                )
                XCTAssertEqual(produced, 512 * ratio)
                zoh.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: produced, phaseMode: .linearPhase)
                limiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: produced)
                packedOut.withUnsafeMutableBufferPointer { outPtr in
                    NOSPCMDitherQuantizer.quantizeStereoBlock(
                        left: osBuf.left,
                        right: osBuf.right,
                        frameCount: produced,
                        quantizerL: &quantL,
                        quantizerR: &quantR,
                        interleavedOut: outPtr.baseAddress!
                    )
                }

                // After FIR + limiter look-ahead group delay settles (block >= 6), verify 100% smooth, noise-free, click-free sine!
                if b >= 6 {
                    var blockPeak = 0.0
                    for k in 0..<produced {
                        let wL = packedOut[k * 2]
                        let wR = packedOut[k * 2 + 1]
                        XCTAssertEqual(wL & 0xFFF, 0, "20-bit R2R LNS15 output must keep bottom 12 bits zeroed")
                        XCTAssertEqual(wR & 0xFFF, 0, "20-bit R2R LNS15 output must keep bottom 12 bits zeroed")
                        let sL = Double(wL) / 2_147_483_648.0
                        blockPeak = max(blockPeak, abs(sL))
                        if let prev = prevOutL {
                            let step = abs(sL - prev)
                            XCTAssertLessThan(
                                step,
                                expectedMaxStep,
                                "Detected click or digital noise spike (\(step) >= \(expectedMaxStep)) at \(inRate)->\(outRate) Hz block \(b) sample \(k)"
                            )
                        }
                        prevOutL = sL
                        steadySamplesChecked += 1
                    }
                    XCTAssertGreaterThan(blockPeak, 0.45, "Sine wave must not suffer mid-track gain hole at \(inRate)->\(outRate) Hz")
                    XCTAssertLessThanOrEqual(blockPeak, 0.55)
                }
            }
            XCTAssertGreaterThan(steadySamplesChecked, 10_000)
        }

        // 1. Judgement (`44.1 kHz -> 705.6 kHz` 16x NOS) -> WINNER (`96.0 kHz -> 768.0 kHz` 8x NOS):
        runBlocksAndVerifyCleanSine(44_100, 705_600, 1_000.0, 14, nil)
        runBlocksAndVerifyCleanSine(96_000, 768_000, 1_000.0, 14, nil)

        // 2. Prove (`48.0 kHz -> 768.0 kHz` 16x NOS) playing continuously BEFORE, DURING, and AFTER mid-track 88.2 kHz prebuffer at block 10:
        runBlocksAndVerifyCleanSine(48_000, 768_000, 997.0, 16, 10)

        // 3. Natural transition to Mad World (`88.2 kHz -> 705.6 kHz` 8x NOS):
        runBlocksAndVerifyCleanSine(88_200, 705_600, 1_000.0, 14, nil)
    }

    func testUAC2HighRateCrossClockResetStageForcesAltSettingInterfaceResetOnE30IILite() {
        func makeDesc(rate: Double, bits: UInt32, bytesPerFrame: UInt32, flags: UInt32) -> AudioStreamRangedDescription {
            let asbd = AudioStreamBasicDescription(
                mSampleRate: rate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags,
                mBytesPerPacket: bytesPerFrame,
                mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: 2,
                mBitsPerChannel: bits,
                mReserved: 0
            )
            return AudioStreamRangedDescription(
                mFormat: asbd,
                mSampleRateRange: AudioValueRange(mMinimum: rate, mMaximum: rate)
            )
        }

        // Exact 40 physical descriptors dumped from live Topping E30 II Lite (stream 91):
        // AltSetting 1 = 32-bit 8 B/f (0x0c Mixable, 0x4c Non-Mixable)
        // AltSetting 2 = 24-bit 8 B/f (0x14 Mixable, 0x54 Non-Mixable)
        let rates: [Double] = [768_000, 705_600, 384_000, 352_800, 192_000, 176_400, 96_000, 88_200, 48_000, 44_100]
        var e30Formats: [AudioStreamRangedDescription] = []
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x0c)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 24, bytesPerFrame: 8, flags: 0x14)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x4c)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 24, bytesPerFrame: 8, flags: 0x54)) }

        let phys705k32 = makeDesc(rate: 705_600, bits: 32, bytesPerFrame: 8, flags: 0x4c).mFormat
        let phys768k32 = makeDesc(rate: 768_000, bits: 32, bytesPerFrame: 8, flags: 0x4c).mFormat

        // 1. Judgement (44.1->705.6k) -> しるし / WINNER (96.0->768.0k):
        //    MUST select 768,000 Hz 24-bit Non-Mixable (0x54, AltSetting 2) directly AT target rate (NO 48 kHz flash!)
        //    so subsequent 768,000 Hz 32-bit 0x4c start forces USB SET_INTERFACE(1, 1) AT 768,000 Hz on stabilized 49.152 MHz clock!
        let to768Reset = HALDeviceManager.selectHighRateCrossClockResetStageASBD(
            currentPhysicalASBD: phys705k32,
            targetPhysicalASBD: phys768k32,
            availablePhysicalFormats: e30Formats,
            preferNonMixable: true
        )
        XCTAssertNotNil(to768Reset)
        XCTAssertEqual(to768Reset?.mSampleRate, 768_000.0)
        XCTAssertEqual(to768Reset?.mBitsPerChannel, 24)
        XCTAssertEqual(to768Reset?.mFormatFlags, 0x54)
        XCTAssertNotEqual((to768Reset?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonMixable, 0)

        // 2. Reverse grid switch 768.0 kHz (0x4c) -> 705.6 kHz (0x4c) (Prove -> Mad World / Judgement):
        //    MUST select 705,600 Hz 24-bit Non-Mixable (0x54, AltSetting 2) directly AT target rate (NO 44.1 kHz flash!)
        let to705Reset = HALDeviceManager.selectHighRateCrossClockResetStageASBD(
            currentPhysicalASBD: phys768k32,
            targetPhysicalASBD: phys705k32,
            availablePhysicalFormats: e30Formats,
            preferNonMixable: true
        )
        XCTAssertNotNil(to705Reset)
        XCTAssertEqual(to705Reset?.mSampleRate, 705_600.0)
        XCTAssertEqual(to705Reset?.mBitsPerChannel, 24)
        XCTAssertEqual(to705Reset?.mFormatFlags, 0x54)

        // 3. Single-AltSetting 32-bit-only UAC2 DDC (Singxer SU-2) has no alternate AltSetting -> returns nil (clean direct switch)
        let singleAltFormats = e30Formats.filter { $0.mFormat.mBitsPerChannel == 32 }
        let singleAltReset = HALDeviceManager.selectHighRateCrossClockResetStageASBD(
            currentPhysicalASBD: phys705k32,
            targetPhysicalASBD: phys768k32,
            availablePhysicalFormats: singleAltFormats,
            preferNonMixable: true
        )
        XCTAssertNil(singleAltReset)

        // 4. Same rate (768k -> 768k) or low-rate Bit-Perfect entry (96k -> 768k) returns nil for cross-clock helper
        XCTAssertNil(
            HALDeviceManager.selectHighRateCrossClockResetStageASBD(
                currentPhysicalASBD: phys768k32,
                targetPhysicalASBD: phys768k32,
                availablePhysicalFormats: e30Formats,
                preferNonMixable: true
            )
        )
        let phys96k32 = makeDesc(rate: 96_000, bits: 32, bytesPerFrame: 8, flags: 0x4c).mFormat
        XCTAssertNil(
            HALDeviceManager.selectHighRateCrossClockResetStageASBD(
                currentPhysicalASBD: phys96k32,
                targetPhysicalASBD: phys768k32,
                availablePhysicalFormats: e30Formats,
                preferNonMixable: true
            )
        )
    }

    func testFull262kUPOLSR4AndLNS1524BitJudgement44kToShirushi96kZeroNoiseAndLimiterRateReset() {
        // Exercises the exact production `tapsPerPhase = 32_768` (`Sinc-M 262,144` taps, `usesDirectUPOLSEngine == true`),
        // `HeadroomISPProcessor(-0.5 dB)`, `NOSZOHCompensator`, `NOSTruePeakOversampledLimiter`, and `24-bit LNS15`
        // across `Judgement` (`44.1 -> 705.6 kHz` `upolsR8` with hot 0 dBFS ISP peaks) -> `しるし` (`96.0 -> 768.0 kHz` `upolsR4`).
        let headroom = HeadroomISPProcessor(headroomDB: -0.5, ispProtectionEnabled: true)
        let oversampler = MetalOverlapSaveOversampler(phaseMode: .linearPhase, tapsPerPhase: 32_768, maxInputFrames: 1024)
        XCTAssertTrue(oversampler.usesDirectUPOLSEngine)
        var zoh = NOSZOHCompensator()
        let limiter = NOSTruePeakOversampledLimiter(sampleRateHz: 705_600)
        var quantL = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 24, sampleRateHz: 705_600, seed: 0x9E37_79B9_7F4A_7C15)
        var quantR = NOSPCMDitherQuantizer(mode: .lns15, targetBits: 24, sampleRateHz: 705_600, seed: 0xD1B5_4A32_D192_ED03)

        let inBuf = AlignedPlanarDoubleBuffer(capacityFrames: 512)
        let osBuf = AlignedPlanarDoubleBuffer(capacityFrames: 512 * 16 + 64)
        var packedOut = [Int32](repeating: 0, count: (512 * 16 + 64) * 2)

        // Phase 1: Hot 44.1 kHz -> 705.6 kHz (`Judgement`) with +3 dB inter-sample transients filling limiter delay ring & LNS15 state:
        for b in 0..<8 {
            for i in 0..<512 {
                let s = ((i & 3) < 2) ? 0.999 : -0.999
                inBuf.left[i] = (b < 7) ? s : 0.7
                inBuf.right[i] = (b < 7) ? -s : -0.7
            }
            headroom.processPlanarDoubleInPlace(left: inBuf.left, right: inBuf.right, frameCount: 512, maxLinearGainCap: 0.99426, applyPreISPStage: false)
            let produced = oversampler.oversampleStereoBlock(
                inputL: inBuf.left,
                inputR: inBuf.right,
                inputFrames: 512,
                inputRateHz: 44_100,
                targetRateHz: 705_600,
                outputBuffer: osBuf
            )
            XCTAssertEqual(produced, 512 * 16)
            zoh.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: produced, phaseMode: .linearPhase)
            limiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: produced)
            packedOut.withUnsafeMutableBufferPointer { ptr in
                NOSPCMDitherQuantizer.quantizeStereoBlock(
                    left: osBuf.left,
                    right: osBuf.right,
                    frameCount: produced,
                    quantizerL: &quantL,
                    quantizerR: &quantR,
                    interleavedOut: ptr.baseAddress!
                )
            }
        }

        // Phase 2: Switch rate 705,600 -> 768,000 Hz (`96.0 kHz -> 768.0 kHz` `しるし`, `upolsR4`):
        // Verify `limiter.updateSampleRate(768_000)` and `quantL.sampleRateHz = 768_000` self-reset 100% of delay/error state!
        limiter.updateSampleRate(768_000)
        quantL.sampleRateHz = 768_000
        quantR.sampleRateHz = 768_000
        zoh.reset()
        XCTAssertEqual(quantL.err01, .zero, "705.6 -> 768.0 kHz rate change must zero LNS15 error-feedback history")
        XCTAssertEqual(quantR.err01, .zero)

        // Feed pure silence first at 96->768 kHz: must emit zero residual bleed from 705.6 kHz limiter delay ring!
        inBuf.clear(frames: 512)
        let silentOutCount = oversampler.oversampleStereoBlock(
            inputL: inBuf.left,
            inputR: inBuf.right,
            inputFrames: 512,
            inputRateHz: 96_000,
            targetRateHz: 768_000,
            outputBuffer: osBuf
        )
        XCTAssertEqual(silentOutCount, 512 * 8)
        limiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: silentOutCount)
        var maxBleed = 0.0
        for k in 0..<silentOutCount {
            maxBleed = max(maxBleed, max(abs(osBuf.left[k]), abs(osBuf.right[k])))
        }
        XCTAssertEqual(maxBleed, 0.0, "Zero leftover 705.6 kHz samples may bleed out of NOSTruePeakOversampledLimiter after 768.0 kHz switch")

        // Feed 1 kHz 96 kHz sine (`しるし`) across 48 blocks (`24,576` input frames > `16,384` half-length of 32,768 taps/phase UPOLS R4!):
        let freqHz = 1_000.0
        let maxAllowedStep = (2.0 * Double.pi * freqHz / 768_000.0) * 0.52 + 0.002
        var prevL: Double? = nil
        var checkedFrames = 0

        for b in 0..<48 {
            for i in 0..<512 {
                let t = Double(b * 512 + i) / 96_000.0
                let s = 0.5 * sin(2.0 * Double.pi * freqHz * t)
                inBuf.left[i] = s
                inBuf.right[i] = -s
            }
            headroom.processPlanarDoubleInPlace(left: inBuf.left, right: inBuf.right, frameCount: 512, maxLinearGainCap: 0.99426, applyPreISPStage: false)
            let produced = oversampler.oversampleStereoBlock(
                inputL: inBuf.left,
                inputR: inBuf.right,
                inputFrames: 512,
                inputRateHz: 96_000,
                targetRateHz: 768_000,
                outputBuffer: osBuf
            )
            XCTAssertEqual(produced, 4096)
            zoh.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: produced, phaseMode: .linearPhase)
            limiter.processStereoInPlace(left: osBuf.left, right: osBuf.right, frameCount: produced)
            packedOut.withUnsafeMutableBufferPointer { ptr in
                NOSPCMDitherQuantizer.quantizeStereoBlock(
                    left: osBuf.left,
                    right: osBuf.right,
                    frameCount: produced,
                    quantizerL: &quantL,
                    quantizerR: &quantR,
                    interleavedOut: ptr.baseAddress!
                )
            }

            // Linear-phase 32,768 taps/phase center is at 16,384 input frames (block 32) + 512-sample limiter lookahead:
            if b >= 36 {
                var peak = 0.0
                for k in 0..<produced {
                    let wL = packedOut[k * 2]
                    let wR = packedOut[k * 2 + 1]
                    XCTAssertEqual(wL & 0xFF, 0, "24-bit LNS15 S32_LE word must keep bottom 8 bits zeroed")
                    XCTAssertEqual(wR & 0xFF, 0)
                    let normL = Double(wL) / 2_147_483_648.0
                    peak = max(peak, abs(normL))
                    if let p = prevL {
                        XCTAssertLessThan(abs(normL - p), maxAllowedStep, "Noise/click at 96->768 kHz UPOLS R4 block \(b) sample \(k)")
                    }
                    prevL = normL
                    checkedFrames += 1
                }
                XCTAssertGreaterThan(peak, 0.44)
                XCTAssertLessThan(peak, 0.50)
            }
        }
        XCTAssertEqual(checkedFrames, 12 * 4096)
    }

    func testUSBDoPToPCMBaseRateIOPrimerSelectsNonMixableAltSetting2AndResetsLatchState() {
        func makeDesc(rate: Double, bits: UInt32, bytesPerFrame: UInt32, flags: AudioFormatFlags) -> AudioStreamRangedDescription {
            let asbd = AudioStreamBasicDescription(
                mSampleRate: rate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags,
                mBytesPerPacket: bytesPerFrame,
                mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: 2,
                mBitsPerChannel: bits,
                mReserved: 0
            )
            return AudioStreamRangedDescription(
                mFormat: asbd,
                mSampleRateRange: AudioValueRange(mMinimum: rate, mMaximum: rate)
            )
        }

        let rates: [Double] = [768_000, 705_600, 384_000, 352_800, 192_000, 176_400, 96_000, 88_200, 48_000, 44_100]
        var e30Formats: [AudioStreamRangedDescription] = []
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x0c)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 24, bytesPerFrame: 8, flags: 0x14)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x4c)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 24, bytesPerFrame: 8, flags: 0x54)) }

        // 1. WINNER (DoP 705.6 kHz -> HQ NOS PCM 768.0 kHz) on dual-AltSetting XMOS DAC (E30 II Lite):
        //    MUST select 768,000 Hz 24-bit Non-Mixable (0x54, AltSetting 2) directly AT target rate (NO 48 kHz hop!)
        //    so live IO primer locks 49.152 MHz crystal in AltSetting 2 and forces SET_INTERFACE(1, 1) AT 768,000 Hz!
        let primer768 = HALDeviceManager.selectDoPToPCMBaseRatePrimerASBD(
            targetSampleRateHz: 768_000,
            availablePhysicalFormats: e30Formats,
            preferNonMixable: true
        )
        XCTAssertNotNil(primer768)
        XCTAssertEqual(primer768?.mSampleRate, 768_000.0)
        XCTAssertEqual(primer768?.mBitsPerChannel, 24)
        XCTAssertEqual(primer768?.mFormatFlags, 0x54)

        // 2. Mad World (DoP 705.6 kHz -> HQ NOS PCM 705.6 kHz, same rate DoP->NOS):
        //    MUST select 705,600 Hz 24-bit Non-Mixable (0x54, AltSetting 2) directly AT 705,600 Hz (NO 44.1 kHz hop!)
        let primer705 = HALDeviceManager.selectDoPToPCMBaseRatePrimerASBD(
            targetSampleRateHz: 705_600,
            availablePhysicalFormats: e30Formats,
            preferNonMixable: true
        )
        XCTAssertNotNil(primer705)
        XCTAssertEqual(primer705?.mSampleRate, 705_600.0)
        XCTAssertEqual(primer705?.mBitsPerChannel, 24)
        XCTAssertEqual(primer705?.mFormatFlags, 0x54)

        // 3. Single-AltSetting 32-bit DDC (Singxer SU-2) has no distinct AltSetting -> returns nil (in-band 0x00000000 flush already ran)
        let singleAltFormats = e30Formats.filter { $0.mFormat.mBitsPerChannel == 32 }
        let singlePrimer = HALDeviceManager.selectDoPToPCMBaseRatePrimerASBD(
            targetSampleRateHz: 768_000,
            availablePhysicalFormats: singleAltFormats,
            preferNonMixable: true
        )
        XCTAssertNil(singlePrimer)

        // 4. Below 176.4 kHz returns nil (Bit-Perfect mixable restore handles < 176.4 kHz directly)
        XCTAssertNil(
            HALDeviceManager.selectDoPToPCMBaseRatePrimerASBD(
                targetSampleRateHz: 96_000,
                availablePhysicalFormats: e30Formats,
                preferNonMixable: true
            )
        )

        // 5. Verify pending primer latch lifecycle on HALDeviceManager (using synthetic non-existent AudioDeviceID)
        let hal = HALDeviceManager()
        hal.activeDeviceID = 999_999
        hal.pendingDoPToPCMUSBBasePrimerDeviceID = 999_999
        hal.ioContextPtr.pointee.isDoPModeFlag = 1
        hal.stopAndReleaseDeviceLocked(preferredRestoreSampleRateHz: 96_000, preferredRestoreBitDepth: 24)
        XCTAssertEqual(hal.pendingDoPToPCMUSBBasePrimerDeviceID, 0, "stopAndReleaseDevice must clear pending DoP->PCM primer latch")
    }

    func testProve48k24BitHoldsSingleSwitchAcross44k16BitHLSFastStartSegment0AndSelfHealsOnDowngrade() {
        let monitor = BitPerfectLogMonitor.shared
        let prevEnabled = monitor.isEnabled
        let prevSimLive = monitor.simulateLiveLogStreamAttachedForTesting
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        let obsId = "test.prove.48k.hls.faststart.\(UUID().uuidString)"
        defer {
            monitor.removeFormatChangedObserver(id: obsId)
            monitor.simulateLiveLogStreamAttachedForTesting = prevSimLive
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.isEnabled = prevEnabled
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.isEnabled = true
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.coldHLSSettleInterval = 0.25
        monitor.hlsHiResFastStartHoldInterval = 0.16
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125", sampleRate: 48_000.0, bitDepth: 24)

        let lock = NSLock()
        var formatSwitches: [Double] = []
        monitor.addFormatChangedObserver(id: obsId) { rate, _, _ in
            lock.withLock { formatSwitches.append(rate) }
        }

        // 1. Replay exact `amr.log` 22:14:28.898 trace: `Prove` pre-locks at 48.0 kHz / 24-bit (768 kHz NOS / 24.576 MHz DSD)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(lock.withLock { formatSwitches }, [48_000.0])

        // 2. +2 ms later (`amr.log` 22:14:28.900): FairPlay HLS opens fast-start Segment 0 at 44.1 kHz / 16-bit ALAC:
        //    MUST hold 48.0 kHz / 24-bit (zero intermediate 768 -> 705.6 -> 768 kHz switches, zero 44.1 kHz cache pollution!)
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x8efd71400) Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Must hold 48.0 kHz across 44.1 kHz 16-bit HLS fast-start Segment 0")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125")?.sampleRate,
            48_000.0,
            "44.1 kHz HLS Segment 0 must never poison cached 48.0 kHz / 24-bit format"
        )
        XCTAssertEqual(lock.withLock { formatSwitches }, [48_000.0], "Zero intermediate 705.6 kHz switch allowed")

        // 3. +45 ms later (representing +1.47s in `amr.log` 22:14:30.379): FigPlaybackReport confirms 48.0 kHz / 24-bit Segment 1
        usleep(45_000)
        monitor.processLogMessageForTesting(
            "fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8e59b8000|I/DJO.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )

        RunLoop.current.run(until: Date().addingTimeInterval(0.22))
        monitor.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Network & USB DAC must switch frequency strictly ONCE")
        XCTAssertEqual(lock.withLock { formatSwitches }, [48_000.0])

        // 4. Genuine CDN downgrade to 44.1 kHz / 16-bit (no 48.0 kHz Segment 1 arrives within hold window) still self-heals:
        lock.withLock { formatSwitches.removeAll() }
        monitor.resetTrackStateSyncForTesting()
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x8efd79900) Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, 4096 frames/packet"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline && monitor.currentDetectedSampleRate != 44_100.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            monitor.queue.sync {}
        }
        XCTAssertEqual(monitor.currentDetectedSampleRate, 44_100.0, "Must self-heal to 44.1 kHz if no 48.0 kHz Segment 1 arrives")
        XCTAssertEqual(monitor.currentDetectedBitDepth, 16)
    }

    func testUSBHighRateCrossClockAndColdStartBaseRateIOPrimerPreventsWinner768kBackgroundNoise() {
        func makeDesc(rate: Double, bits: UInt32, bytesPerFrame: UInt32, flags: AudioFormatFlags) -> AudioStreamRangedDescription {
            let asbd = AudioStreamBasicDescription(
                mSampleRate: rate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags,
                mBytesPerPacket: bytesPerFrame,
                mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: 2,
                mBitsPerChannel: bits,
                mReserved: 0
            )
            return AudioStreamRangedDescription(
                mFormat: asbd,
                mSampleRateRange: AudioValueRange(mMinimum: rate, mMaximum: rate)
            )
        }

        // Exact 40 physical descriptors of Topping E30 II Lite (XMOS XU208 + AK4493S, stream 109):
        let rates: [Double] = [768_000, 705_600, 384_000, 352_800, 192_000, 176_400, 96_000, 88_200, 48_000, 44_100]
        var e30Formats: [AudioStreamRangedDescription] = []
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x0c)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 24, bytesPerFrame: 8, flags: 0x14)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 32, bytesPerFrame: 8, flags: 0x4c)) }
        for r in rates { e30Formats.append(makeDesc(rate: r, bits: 24, bytesPerFrame: 8, flags: 0x54)) }

        let phys705k32 = makeDesc(rate: 705_600, bits: 32, bytesPerFrame: 8, flags: 0x4c).mFormat
        let phys768k32 = makeDesc(rate: 768_000, bits: 32, bytesPerFrame: 8, flags: 0x4c).mFormat
        let phys96kMix24 = makeDesc(rate: 96_000, bits: 24, bytesPerFrame: 8, flags: 0x14).mFormat
        let phys48kMix24 = makeDesc(rate: 48_000, bits: 24, bytesPerFrame: 8, flags: 0x14).mFormat

        // 1. Exact QA 3.1 / #80 reproduction (`amr.log` 21:26:28 -> 21:26:31):
        //    E30 II Lite was running Judgement at 705,600 Hz (32-bit 0x4c, AltSetting 1) and switched to
        //    `Shugo Nakamura — WINNER` (`96 kHz -> 768,000 Hz`, 32-bit 0x4c, AltSetting 1):
        //    MUST run 1-stage target-rate AltSetting 2 primer AT 768,000 Hz (24-bit 0x54) — NEVER 44.1/48 kHz and NEVER ending on 32-bit!
        //    This switches the DAC display directly `705.6 -> 768.0` and forces `usbaudiod` to issue `SET_INTERFACE(1, 1)` AT 768,000 Hz!
        XCTAssertTrue(
            HALDeviceManager.shouldRunUSBBaseRateIOPrimer(
                isUSBDevice: true,
                targetSampleRateHz: 768_000,
                targetIsDoP: false,
                preferNonMixable: true,
                hasPendingDoPToPCMPrimer: false,
                priorStoppedRateHz: 705_600,
                priorStoppedWasDoP: false,
                currentPhysicalASBD: phys705k32
            ),
            "Cross-crystal 705.6 kHz -> 768.0 kHz HQ NOS PCM transition MUST execute target-rate AltSetting 2 IO primer"
        )

        let stages705To768 = HALDeviceManager.selectUSBBaseRatePrimerStageASBDs(
            targetSampleRateHz: 768_000,
            currentPhysicalASBD: phys705k32,
            priorWasDoP: false,
            availablePhysicalFormats: e30Formats,
            preferNonMixable: true
        )
        XCTAssertEqual(stages705To768.count, 1)
        XCTAssertEqual(stages705To768.first?.mSampleRate, 768_000.0)
        XCTAssertEqual(stages705To768.first?.mBitsPerChannel, 24)
        XCTAssertEqual(stages705To768.first?.mFormatFlags, 0x54)

        // 2. Reverse cross-crystal 768,000 Hz -> 705,600 Hz (Prove 48k -> Mad World 88.2k, QA 3.2):
        //    Direct 1-stage primer AT 705,600 Hz (24-bit 0x54, AltSetting 2), ZERO 44.1 kHz flash!
        XCTAssertTrue(
            HALDeviceManager.shouldRunUSBBaseRateIOPrimer(
                isUSBDevice: true,
                targetSampleRateHz: 705_600,
                targetIsDoP: false,
                preferNonMixable: true,
                hasPendingDoPToPCMPrimer: false,
                priorStoppedRateHz: 768_000,
                priorStoppedWasDoP: false,
                currentPhysicalASBD: phys768k32
            )
        )
        let stages768To705 = HALDeviceManager.selectUSBBaseRatePrimerStageASBDs(
            targetSampleRateHz: 705_600,
            currentPhysicalASBD: phys768k32,
            priorWasDoP: false,
            availablePhysicalFormats: e30Formats,
            preferNonMixable: true
        )
        XCTAssertEqual(stages768To705.count, 1)
        XCTAssertEqual(stages768To705.first?.mSampleRate, 705_600.0)
        XCTAssertEqual(stages768To705.first?.mBitsPerChannel, 24)
        XCTAssertEqual(stages768To705.first?.mFormatFlags, 0x54)

        // 3. Cold start from Bit-Perfect Passthrough (96 kHz WINNER or 48 kHz Vengeance, 24-bit Mixable 0x14 AltSetting 2)
        //    OR cold restart when DAC was previously left at 768,000 Hz 32-bit 0x4c (AltSetting 1):
        //    ALWAYS runs 1-stage 768,000 Hz 24-bit 0x54 primer so 49.152 MHz crystal locks in AltSetting 2 first,
        //    followed by 0-ms-clock-wait SET_INTERFACE(1, 1) AT 768,000 Hz!
        for coldPhys in [phys96kMix24, phys48kMix24, phys768k32] {
            XCTAssertTrue(
                HALDeviceManager.shouldRunUSBBaseRateIOPrimer(
                    isUSBDevice: true,
                    targetSampleRateHz: 768_000,
                    targetIsDoP: false,
                    preferNonMixable: true,
                    hasPendingDoPToPCMPrimer: false,
                    priorStoppedRateHz: 0,
                    priorStoppedWasDoP: false,
                    currentPhysicalASBD: coldPhys
                )
            )
            let coldStages = HALDeviceManager.selectUSBBaseRatePrimerStageASBDs(
                targetSampleRateHz: 768_000,
                currentPhysicalASBD: coldPhys,
                priorWasDoP: false,
                availablePhysicalFormats: e30Formats,
                preferNonMixable: true
            )
            XCTAssertEqual(coldStages.count, 1)
            XCTAssertEqual(coldStages.first?.mSampleRate, 768_000.0)
            XCTAssertEqual(coldStages.first?.mBitsPerChannel, 24)
            XCTAssertEqual(coldStages.first?.mFormatFlags, 0x54)
        }

        // 4. Single-AltSetting 32-bit DDC (Singxer SU-2 / G2) has no 24-bit AltSetting -> 0 primer stages (direct single-shot start as in v3.0.1):
        let singleAltFormats = e30Formats.filter { $0.mFormat.mBitsPerChannel == 32 }
        let singxerStages = HALDeviceManager.selectUSBBaseRatePrimerStageASBDs(
            targetSampleRateHz: 768_000,
            currentPhysicalASBD: phys705k32,
            priorWasDoP: true,
            availablePhysicalFormats: singleAltFormats,
            preferNonMixable: true
        )
        XCTAssertTrue(singxerStages.isEmpty)

        // 5. Fallback for older dual-AltSetting DAC whose 24-bit AltSetting 2 caps at 192 kHz while 32-bit AltSetting 1 reaches 768 kHz:
        //    Picks highest same-grid 24-bit rate (192,000 Hz, 24-bit 0x54) — still in AltSetting 2 so 768 kHz forces SET_INTERFACE(1, 1)!
        let capped24Formats = e30Formats.filter { $0.mFormat.mBitsPerChannel == 32 || $0.mSampleRateRange.mMaximum <= 192_000.0 }
        let cappedStages = HALDeviceManager.selectUSBBaseRatePrimerStageASBDs(
            targetSampleRateHz: 768_000,
            currentPhysicalASBD: phys705k32,
            priorWasDoP: false,
            availablePhysicalFormats: capped24Formats,
            preferNonMixable: true
        )
        XCTAssertEqual(cappedStages.count, 1)
        XCTAssertEqual(cappedStages.first?.mSampleRate, 192_000.0)
        XCTAssertEqual(cappedStages.first?.mBitsPerChannel, 24)
        XCTAssertEqual(cappedStages.first?.mFormatFlags, 0x54)

        // 6. Non-USB devices or rates below 176.4 kHz return false:
        XCTAssertFalse(
            HALDeviceManager.shouldRunUSBBaseRateIOPrimer(
                isUSBDevice: true,
                targetSampleRateHz: 96_000,
                targetIsDoP: false,
                preferNonMixable: true,
                hasPendingDoPToPCMPrimer: false,
                priorStoppedRateHz: 44_100,
                priorStoppedWasDoP: false,
                currentPhysicalASBD: phys96kMix24
            )
        )
        XCTAssertFalse(
            HALDeviceManager.shouldRunUSBBaseRateIOPrimer(
                isUSBDevice: false,
                targetSampleRateHz: 768_000,
                targetIsDoP: false,
                preferNonMixable: true,
                hasPendingDoPToPCMPrimer: true,
                priorStoppedRateHz: 705_600,
                priorStoppedWasDoP: true,
                currentPhysicalASBD: phys705k32
            )
        )

        // 7. Track-start intro preservation invariant (`0.00s` WINNER intro swallowed):
        //    `captureRingBuffer` holds 524,288 frames (`5.46s @ 96 kHz`) and `isWithinTrackStartIntroPreservationWindow`
        //    returns `true` right after track reset / at `< 3.0s` playhead, and `false` mid-track (`>= 3.0s`, reset `> 5.5s` ago).
        XCTAssertGreaterThanOrEqual(AudioEngineController.shared.captureRingBuffer.availableFramesToWrite + AudioEngineController.shared.captureRingBuffer.availableFramesToRead, 524_288)
        let monitor = BitPerfectLogMonitor.shared
        let savedResetTs = monitor.lastResetTimestamp
        let savedPos = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.lastKnownPosition }
        let savedStaging = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isStagingCloudTrack }
        defer {
            monitor.queue.sync { monitor.lastResetTimestamp = savedResetTs }
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastKnownPosition = savedPos
                PlaybackStateStore.shared.isStagingCloudTrack = savedStaging
            }
        }
        monitor.queue.sync { monitor.lastResetTimestamp = Date() }
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastKnownPosition = 1.6
            PlaybackStateStore.shared.isStagingCloudTrack = false
        }
        XCTAssertTrue(AudioEngineController.isWithinTrackStartIntroPreservationWindow())

        monitor.queue.sync { monitor.lastResetTimestamp = Date().addingTimeInterval(-30.0) }
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastKnownPosition = 42.0
            PlaybackStateStore.shared.isStagingCloudTrack = false
        }
        XCTAssertFalse(AudioEngineController.isWithinTrackStartIntroPreservationWindow())

        // 7. `lastStoppedUSBContext` survives no-op second `stopIOProcOnlyLocked` (when `AudioEngineController` calls
        //    `stopIOProcPreservingHogMode` before `startOutput`) and clears on `stopAndReleaseDeviceLocked`:
        let hal = HALDeviceManager()
        hal.lastStoppedUSBContext = HALDeviceManager.StoppedUSBStreamContext(
            deviceID: 999_999,
            sampleRateHz: 705_600,
            wasDoP: false
        )
        hal.stopIOProcOnlyLocked(preparingForPCMTransition: true, nextSampleRateHz: 768_000)
        XCTAssertEqual(
            hal.lastStoppedUSBContext,
            HALDeviceManager.StoppedUSBStreamContext(deviceID: 999_999, sampleRateHz: 705_600, wasDoP: false),
            "No-op stopIOProcOnlyLocked inside startOutput must not wipe lastStoppedUSBContext recorded by stopIOProcPreservingHogMode"
        )
        hal.stopAndReleaseDeviceLocked(preferredRestoreSampleRateHz: 96_000, preferredRestoreBitDepth: 24)
        XCTAssertNil(hal.lastStoppedUSBContext)
    }

    func testProveToMadWorldPrebuffered88k2SurvivesSegment0BoundaryFigReportAndWinner48k24BitFallbackUpdatesNetworkAudioQuality() async {
        let monitor = BitPerfectLogMonitor.shared
        let store = PlaybackStateStore.shared
        let prevEnabled = monitor.isEnabled
        let prevSimLive = monitor.simulateLiveLogStreamAttachedForTesting
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        let prevMockStatus = PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting
        let prevDSPConfig = AudioEngineController.shared.currentConfigurationSnapshot()
        let prevCacheState = store.withLock {
            (store.lastPlayerStatusCache, store.lastKnownPosition, store.isUserPaused)
        }

        defer {
            PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = prevMockStatus
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.simulateLiveLogStreamAttachedForTesting = prevSimLive
            monitor.isEnabled = prevEnabled
            store.withLock {
                store.lastPlayerStatusCache = prevCacheState.0
                store.lastKnownPosition = prevCacheState.1
                store.isUserPaused = prevCacheState.2
            }
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125")
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129")
            monitor.removeCachedFormat(artist: "Shugo Nakamura", title: "WINNER", catalogId: "1796118624")
            monitor.resetTrackStateSyncForTesting()
        }

        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.isEnabled = true
        monitor.coldHLSSettleInterval = 0.20
        monitor.hlsHiResFastStartHoldInterval = 0.14
        monitor.clearTrackFormatCacheForTesting()
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125", sampleRate: 48_000.0, bitDepth: 24)
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129", sampleRate: 88_200.0, bitDepth: 24)

        // --- Part A1 (`amr.log:357-376` Run 1): `Prove (48k)` prebuffers `Mad World (88.2k)` followed 2.4s later by Segment-0 `[Boundary FigReport] (48k/24)` ---
        let proveTrack = TrackInfo(
            id: "1631270125",
            numericId: nil,
            name: "Prove",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            duration: 215.0,
            sampleRate: 48_000,
            bitDepth: 24,
            catalogId: "1631270125"
        )
        store.withLock {
            store.isUserPaused = false
            store.lastKnownPosition = 212.2
            store.lastPlayerStatusCache = (
                timestamp: Date(),
                status: PlayerStatus(
                    playerState: "playing",
                    position: 212.2,
                    duration: 215.0,
                    volume: 100,
                    shuffle: false,
                    repeatMode: "off",
                    audioQuality: "Lossless (ALAC 24-bit/48kHz)",
                    track: proveTrack
                )
            )
        }

        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8ef550100|I/PRV.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)

        // Music.app prebuffers Mad World's 88.2 kHz decoder ~2.8s before track boundary:
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0x8e1900100) Input format:  2 ch,  88200 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 88_200.0)

        // +2.4s later (`0.4s` before `playerInfo`), FairPlay HLS emits Mad World's Segment-0 `[Boundary FigReport]` (`48.0 kHz / 24-bit`, `<I/MWD.01>`):
        // MUST preserve the already-instantiated `88.2 kHz` decoder instead of clobbering `pendingNextTrackFormat` down to `48.0 kHz`!
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8ef550200|I/MWD.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        XCTAssertEqual(
            monitor.pendingNextTrackFormat?.sampleRate,
            88_200.0,
            "Segment-0 48.0 kHz Boundary FigReport must never clobber an already-prebuffered 88.2 kHz Hi-Res next-track decoder"
        )

        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1631270129",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isAuthoritativelyLocked)

        // Wait past `hlsHiResFastStartHoldInterval` (0.14s) to prove Mad World NEVER falsely drops to 48.0 kHz at +4.2s!
        try? await Task.sleep(nanoseconds: 200_000_000)
        monitor.queue.sync {}
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129")?.sampleRate, 88_200.0)

        // --- Part A2 (`amr.log:453-466` Run 2/3): Uncached first-play `Mad World` opens 48.0 kHz Segment-0 (`5.75s` long), stages 88.2 kHz at +2.1s, confirms at `mSampleTime = 5.749s` -> MUST persist 88.2 kHz into cache! ---
        store.withLock {
            store.lastKnownPosition = 0.0
            store.lastPlayerStatusCache = nil
        }
        monitor.resetTrackStateSyncForTesting()
        monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129")
        monitor.coldHLSSettleInterval = 0.0
        monitor.resetTrackStateSyncForTesting(trackKey: "one ok rock:mad world", catalogId: "1631270129")
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0x8dfad9380) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x8efd71e00) Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x8f1541f80:0x8e220b800] RP/NL.431 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 507059 (5.749 seconds), faq->srcASBD->mSampleRate 88200, mHostTime 10435384085496 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129")?.sampleRate,
            88_200.0,
            "Segment-1 88.2 kHz upgrade staged within <3.8s of cold start must persist 88.2 kHz into trackFormatCache even when Segment-0 was 5.75s long"
        )

        // --- Part B (`WINNER` DSD over SDM-Link: `isEnabled == false`, `mode == .sdmDoP`, mid-track `96 -> 48/24` AudioQueue fallback) ---
        monitor.isEnabled = false
        var dsdCfg = prevDSPConfig
        dsdCfg.mode = .sdmDoP
        dsdCfg.dsdRate = .dsd256
        await AudioEngineController.shared.updateConfiguration(dsdCfg)

        monitor.cacheTrackFormat(artist: "Shugo Nakamura", title: "WINNER", catalogId: "1796118624", sampleRate: 96_000.0, bitDepth: 24)
        monitor.resetTrackStateSyncForTesting(
            trackKey: "shugo nakamura:winner",
            catalogId: "1796118624",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8ef550e00|I/JJS.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 96000] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)

        let winnerTrack = TrackInfo(
            id: "1796118624",
            numericId: nil,
            name: "WINNER",
            artist: "Shugo Nakamura",
            album: "WINNER",
            duration: 210.0,
            isLocal: false,
            sampleRate: 96_000,
            bitDepth: 24,
            catalogId: "1796118624"
        )
        let cached96Status = PlayerStatus(
            playerState: "playing",
            position: 18.0,
            duration: 210.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Hi-Res Lossless (ALAC 24-bit/96kHz)",
            track: winnerTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { cached96Status }
        store.withLock {
            store.lastKnownPosition = 18.0
            store.lastPlayerStatusCache = (timestamp: Date(), status: cached96Status)
        }
        XCTAssertEqual(PlayerStatusEngine.shared.getPlayerStatus().audioQuality, "Hi-Res Lossless (ALAC 24-bit/96kHz)")

        // Simulate mid-track (`elapsed = 10.0s`, `!isNearTrackEnd`) HLS ABR fallback to 48.0 kHz / 24-bit where the new queue `RP/NL.465` reports `mSampleTime = -0.011s`:
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-10.0)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-10.0)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x8f1541c00:0x8dfbaf100] RP/NL.465 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:319   (0x8dfa97ae0) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x8f1541c00:0x8dfbaf100] RP/NL.465 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime -520 (-0.011 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 10451275184008 }"
        )

        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Mid-track exact-RP 48.0 kHz AudioQueue fallback must immediately update live detected rate")
        store.withLock {
            store.lastKnownPosition = 18.5
            store.lastPlayerStatusCache = (timestamp: Date(), status: cached96Status)
        }
        let overlaidStatus = PlayerStatusEngine.shared.getPlayerStatus()
        XCTAssertEqual(overlaidStatus.track?.sampleRate, 48_000)
        XCTAssertEqual(overlaidStatus.sourceSampleRate, 48_000)
        XCTAssertEqual(
            overlaidStatus.audioQuality,
            "Lossless (ALAC 24-bit/48kHz)",
            "PWA audioQuality overlay must update to 48kHz even when local USB BitPerfectLogMonitor.isEnabled is false during network DSP/SDM-Link playback"
        )
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "Shugo Nakamura", title: "WINNER", catalogId: "1796118624")?.sampleRate,
            96_000.0,
            "Mid-track temporary CDN congestion fallback must not permanently overwrite WINNER's confirmed 96.0 kHz cache entry"
        )
        await AudioEngineController.shared.updateConfiguration(prevDSPConfig)
        AudioEngineController.shared.resetHardwareReconfigTimestampForTesting()
    }

    /// Regression test for natural end-of-track cross-grid transitions on Local USB DAC `Bit-Perfect Passthrough`
    /// (`Prove 48.0 kHz -> Mad World 88.2 kHz` and `So Far Gone 88.2 kHz -> Prove 48.0 kHz`, `amr.log 20:58:16..20:59:16`):
    /// 1. `[Boundary FigReport]` (`isDifferentFigPlaybackItem == true`) immediately pre-switches the local USB DAC at `0.00s`
    ///    (`~450 ms` ahead of lazy `playerInfo`), including preserving pre-buffered `88.2 kHz` across `48.0 kHz` Segment-0,
    ///    without mutating `currentDetectedSampleRate` / `formatCache` of the outgoing track.
    /// 2. Direct USB DAC `maxIntroRewindPositionSeconds = 0.24` rewinds inaudible `<= 0.22s` boundary lead-in to `0.00s`
    ///    while NEVER rewinding `0.60s / 0.74s` of already-audible playback (preventing double-start `рестарт`).
    func testLocalUSBDACBitPerfectBoundaryFigReportZeroLatencyPreSwitchAndNoAudibleRestart() async {
        let monitor = BitPerfectLogMonitor.shared
        let controller = AudioEngineController.shared
        let store = PlaybackStateStore.shared

        let prevEnabled = monitor.isEnabled
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevDSPConfig = controller.currentConfigurationSnapshot()
        let prevMockApp = MusicAppProvider.shared.mockMusicAppForTesting
        var preSwitchedFormats: [(Double, Int)] = []
        monitor.boundaryLocalDACPreSwitchHookForTesting = { rate, depth in
            preSwitchedFormats.append((rate, depth))
        }
        defer {
            monitor.boundaryLocalDACPreSwitchHookForTesting = nil
            monitor.isEnabled = prevEnabled
            monitor.coldHLSSettleInterval = prevColdHLS
            MusicAppProvider.shared.mockMusicAppForTesting = prevMockApp
            controller.setHoldingTransportForHardwareClockLockForTesting(false)
            monitor.resetTrackStateSyncForTesting()
        }

        var passthroughCfg = prevDSPConfig
        passthroughCfg.mode = .bitPerfectPassthrough
        await controller.updateConfiguration(passthroughCfg)
        DLNADiscoveryManager.shared.deselectRenderer()

        store.withLock {
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
            store.stopAfterCurrentTrack = false
            store.repeatMode = "off"
            store.isRadioPlayback = false
            store.lastSeekCommandTime = .distantPast
        }
        monitor.isEnabled = true
        monitor.coldHLSSettleInterval = 0.0

        // 1. `Prove (48.0 kHz)` -> `Mad World (88.2 kHz prebuffered + 48.0 kHz Segment-0 Boundary FigReport)`:
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:prove",
            catalogId: "1631270125",
            expectedSampleRate: 48_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8ef550100|I/PRV.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        monitor.processLogMessageForTesting(
            "ACAppleLosslessDecoder.cpp:680   (0x8efc16a80) Input format:  2 ch,  88200 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        XCTAssertEqual(monitor.pendingNextTrackFormat?.sampleRate, 88_200.0)
        XCTAssertTrue(preSwitchedFormats.isEmpty, "Silent decoder prebuffer 16s ahead of EOF must not pre-switch the local DAC early")

        // At `t = 0.00s` (`475 ms` ahead of `playerInfo`), `FigStreamPlayer` pivots to `Mad World` `<I/MWD.01>` with Segment-0 `48.0 kHz`:
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8ef550200|I/MWD.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        XCTAssertEqual(preSwitchedFormats.count, 1)
        XCTAssertEqual(preSwitchedFormats.first?.0, 88_200.0, "Boundary FigReport must pre-switch local USB DAC directly to preserved 88.2 kHz at 0.00s")
        XCTAssertEqual(preSwitchedFormats.first?.1, 24)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0, "Outgoing track state/cache must remain 48.0 kHz until resetTrackState")

        // 2. `So Far Gone (88.2 kHz)` -> `Prove (48.0 kHz Boundary FigReport)`:
        preSwitchedFormats.removeAll()
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:so far gone",
            catalogId: "1631270122",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8ef550300|I/SFG.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 88200] [BitDepth 24]"
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x8f1541880|P/NL]: <0x8e59b8000|I/PHX.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]"
        )
        XCTAssertEqual(preSwitchedFormats.count, 1)
        XCTAssertEqual(preSwitchedFormats.first?.0, 48_000.0, "Boundary FigReport must pre-switch local USB DAC 88.2 -> 48.0 kHz at 0.00s")
        XCTAssertEqual(preSwitchedFormats.first?.1, 24)

        // 3. Direct USB DAC `maxIntroRewindPositionSeconds = 0.24` must rewind `0.12s` boundary lead-in, but NEVER rewind `0.74s` already-audible audio:
        let mockApp = MockClockLockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        mockApp.playerState = .playing
        mockApp.playerPosition = 0.74
        controller.setHoldingTransportForHardwareClockLockForTesting(false)
        XCTAssertTrue(
            controller.acquireMusicTransportHoldForClockLockIfNeeded(
                allowInTesting: true,
                forceRewindIntroIfNearStart: true,
                maxIntroRewindPositionSeconds: 0.24,
                existingMusicApp: mockApp
            )
        )
        XCTAssertEqual(mockApp.playerPosition, 0.74, accuracy: 1.0e-6, "Already-audible 0.74s playback on direct USB DAC must never jump back to 0.00s")
        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        XCTAssertEqual(mockApp.playerState, .playing)

        mockApp.playerPosition = 0.12
        XCTAssertTrue(
            controller.acquireMusicTransportHoldForClockLockIfNeeded(
                allowInTesting: true,
                forceRewindIntroIfNearStart: true,
                maxIntroRewindPositionSeconds: 0.24,
                existingMusicApp: mockApp
            )
        )
        XCTAssertEqual(mockApp.playerPosition, 0.0, accuracy: 1.0e-6, "Inaudible 0.12s boundary lead-in at [Boundary FigReport] must rewind cleanly to 0.00s")
        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        XCTAssertEqual(mockApp.playerState, .playing)

        await controller.updateConfiguration(prevDSPConfig)
    }

    /// Regression test for exact v3.1.1 production hardware log (`Red Hot Chili Peppers — Snow (Hey Oh)`,
    /// `96.0 kHz / 24-bit` -> `768 kHz HQ NOS PCM` on `Singxer USB Audio 2.0 G2`, `amr.log 18:24:31..18:29:17`):
    /// - Dip #1 (`0:42.9`): `96.0 kHz (24-bit)` -> `48.0 kHz (AAC)` (`RP/AB.165`) -> `+215 ms` recovery `96.0 kHz (24-bit)`
    /// - Dip #2 (`4:28.7`): `96.0 kHz (24-bit)` -> `48.0 kHz (24-bit ALAC)` (`RP/AB.168`)
    /// - Dip #3 (`4:43.9`): `48.0 kHz (24-bit)` -> `96.0 kHz (24-bit)` (`I/AYC.01`)
    /// Verifies that same-family (`96.0 % 48.0 == 0`) mid-track HLS ABR dips hold the active `96.0 kHz` host/DSP clock
    /// (`formatSwitchCountForCurrentTrack == 1`, zero `AMRHiResBridge`/`Process Tap` teardowns, zero `Music.app` transport pauses)
    /// while updating live stream quality diagnostics honestly and recovering `96.0 kHz` seamlessly.
    func testSnowHeyOhMidTrackSameFamilyHLSABRDipsHold96kHostClockWithZeroPipelineInterruptions() async {
        let monitor = BitPerfectLogMonitor.shared
        let controller = AudioEngineController.shared
        let store = PlaybackStateStore.shared

        let prevEnabled = monitor.isEnabled
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevDSPConfig = controller.currentConfigurationSnapshot()
        let prevLiveStatusProvider = PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting
        let prevLastKnownPos = store.withLock { store.lastKnownPosition }
        let prevStatusCache = store.withLock { store.lastPlayerStatusCache }
        defer {
            PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = prevLiveStatusProvider
            store.withLock {
                store.lastKnownPosition = prevLastKnownPos
                store.lastPlayerStatusCache = prevStatusCache
            }
            monitor.isEnabled = prevEnabled
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.evictCachedTrackFormat(lockedKey: "red hot chili peppers:snow (hey oh)", catalogId: "945578420")
            monitor.resetTrackStateSyncForTesting()
            controller.resetHardwareReconfigTimestampForTesting()
        }

        monitor.isEnabled = true
        monitor.coldHLSSettleInterval = 0.0

        var nosCfg = prevDSPConfig
        nosCfg.mode = .hqNOSPCM
        nosCfg.maxNOSPCMRateHz = 768_000
        await controller.updateConfiguration(nosCfg)

        // 0. Incoming gapless pre-buffer from preceding track (`Scar Tissue`, `I/SC1.01` -> `Snow (Hey Oh)`, `I/AYC.01` 96 kHz / 24-bit):
        monitor.resetTrackStateSyncForTesting(
            trackKey: "red hot chili peppers:scar tissue",
            catalogId: "945575406",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x74b10f0800|P/AB]: <0x74aa111000|I/SC1.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 96000] [BitDepth 24]"
        )
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-190.0)
        }
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x74b10f0800|P/AB]: <0x74ac6cc000|I/AYC.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 96000] [BitDepth 24]"
        )

        // 1. `18:24:31.533` — `Snow (Hey Oh)` starts and locks `96.0 kHz / 24-bit` from gapless pre-buffer:
        monitor.resetTrackStateSyncForTesting(
            trackKey: "red hot chili peppers:snow (hey oh)",
            catalogId: "945578420",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        controller.requestSourceSampleRateChange(96_000.0)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertNil(monitor.activeHeldMidTrackHostSampleRateHz)

        let snowTrack = TrackInfo(
            id: "945578420",
            numericId: nil,
            name: "Snow (Hey Oh)",
            artist: "Red Hot Chili Peppers",
            album: "Stadium Arcadium",
            duration: 334.0,
            isLocal: false,
            sampleRate: 96_000,
            bitDepth: 24,
            catalogId: "945578420"
        )

        // 2. Dip #1 (`0:42.9`, `18:25:14.317`): `96.0 kHz (24-bit) -> 48.0 kHz (AAC)` (`RP/AB.165`, `mSampleTime 42.875s`):
        let statusAt43s = PlayerStatus(
            playerState: "playing",
            position: 42.9,
            duration: 334.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Hi-Res Lossless (ALAC 24-bit/96kHz)",
            track: snowTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { statusAt43s }
        store.withLock {
            store.lastKnownPosition = 42.9
            store.lastPlayerStatusCache = (timestamp: Date(), status: statusAt43s)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-42.8)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-42.8)
        }
        XCTAssertFalse(
            AudioEngineController.isWithinTrackStartIntroPreservationWindow(),
            "42.9s into playback must be strictly outside the track-start intro preservation window"
        )

        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x74b0b03c00:0x74994dc000] RP/AB.165 Creating AudioQueue with format:'aac ', framesPerPacket:1024, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   (0x74b2108000) Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x74b0b03c00:0x74994dc000] RP/AB.165 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 2058016 (42.875 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 47460011589970 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertEqual(monitor.activeHeldMidTrackHostSampleRateHz, 96_000, "Must hold active 96.0 kHz host/DSP clock across mid-track 48.0 kHz AAC dip")
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000, "DSP engine input clock must remain locked at 96.0 kHz with zero interruption")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Zero hardware/bridge switches allowed on mid-track same-family dip")

        // `+215 ms` (`18:25:14.532`): `ACCPEDecoderWrapper` restores `96.0 kHz / 24-bit` + trailing stale 48 kHz FigReport at `18:25:16.265`:
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x74b0f88820) Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertNil(monitor.activeHeldMidTrackHostSampleRateHz)
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Recovery onto already-held 96.0 kHz host clock must be a 0 ms no-op")

        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x74b10f0800|P/AB]: <0x74ac6cc000|I/AYC.01>: [AudioFormat aac ] [Rendition HighQuality] [SampleRate 48000] [BitDepth 0]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertTrue(monitor.currentIsLossless)

        // 3. Dip #2 (`4:28.7`, `18:29:02.018`): `96.0 kHz (24-bit) -> 48.0 kHz (24-bit ALAC)` (`RP/AB.168`, `mSampleTime 225.807s`):
        let statusAt269s = PlayerStatus(
            playerState: "playing",
            position: 268.7,
            duration: 334.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Hi-Res Lossless (ALAC 24-bit/96kHz)",
            track: snowTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { statusAt269s }
        store.withLock {
            store.lastKnownPosition = 268.7
            store.lastPlayerStatusCache = (timestamp: Date(), status: statusAt269s)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-227.5)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-270.5)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x74b0b02800:0x74994dc000] RP/AB.168 Creating AudioQueue with format:'alac', framesPerPacket:4096, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "ALACDecoder: ACAppleLosslessDecoder.cpp:681   (0x74b0972580) Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x74b0b02800:0x74994dc000] RP/AB.168 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 10838752 (225.807 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 47465476380037 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "Red Hot Chili Peppers", title: "Snow (Hey Oh)", catalogId: "945578420")?.sampleRate,
            96_000.0
        )
        XCTAssertEqual(monitor.activeHeldMidTrackHostSampleRateHz, 96_000)
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // 4. Dip #3 (`4:36.9` -> `4:43.9`, `18:29:10.217` -> `18:29:17.216`): recovery back to `96.0 kHz / 24-bit`:
        let statusAt277s = PlayerStatus(
            playerState: "playing",
            position: 276.9,
            duration: 334.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Lossless (ALAC 24-bit/48kHz)",
            track: snowTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { statusAt277s }
        store.withLock {
            store.lastKnownPosition = 276.9
            store.lastPlayerStatusCache = (timestamp: Date(), status: statusAt277s)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-8.2)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x74b0b04400:0x74994dc000] RP/AB.169 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:96000"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x74b0f91200) Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertNotNil(
            monitor.pendingHLSUpgradeCandidate,
            "Mid-track recovery back to prior confirmed 96.0 kHz rate must stage pendingHLSUpgradeCandidate even at pos > 20s"
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x74b10f0800|P/AB]: <0x74ac6cc000|I/AYC.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 96000] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertNil(monitor.activeHeldMidTrackHostSampleRateHz)
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Entire 5:34 Snow (Hey Oh) trace must execute strictly 1 hardware format switch at 0:00")

        await controller.updateConfiguration(prevDSPConfig)
    }

    /// Regression test for exact cold-HLS-cache production hardware log (`amr.log 21:13:33..21:26:58`,
    /// after flushing `~/Library/Caches/com.apple.Music` on `Singxer USB Audio 2.0 G2` `768 kHz HQ NOS PCM`):
    /// 1. `Snow (Hey Oh)` (`lines 291–365`):
    ///    - `0:00`: Pre-locked `96.0 kHz` across `48.0 kHz / 24-bit` Segment-0 prebuffer
    ///    - `+4.23s`: `[HLS Fast-Start Fallback]` (`96 -> 48 kHz / 24-bit`) holds `96.0 kHz` host clock (0 switches, 0 `app.pause()`, `96.0 kHz` cache preserved)
    ///    - `1:17.6`: `FigPlaybackReport` upgrade (`48 -> 96 kHz / 24-bit`) resumes on already-held `96.0 kHz` clock (0 switches)
    ///    - `1:42.2`: `subaq_performStartupSync` (`RP/XJ.36`) fallback (`96 -> 48 kHz AAC`) holds `96.0 kHz` clock & `96.0 kHz` cache (0 switches)
    ///    - `3:45.0`: Intermediate ABR rung (`48 kHz AAC -> 48 kHz / 24-bit ALAC`, `RP/XJ.37`) CONTINUES holding `96.0 kHz` clock (0 switches!)
    ///    - `3:57.6`: Final ABR rung (`48 kHz / 24-bit -> 96 kHz / 24-bit ALAC`, `RP/XJ.38`) resumes on already-held `96.0 kHz` clock (0 switches!)
    /// 2. `Otherside` (`lines 234–268`):
    ///    - `96.0 kHz` -> `48.0 kHz AAC` (`RP/XJ.19`) -> direct `<12s` `ACCPEDecoderWrapper 48.0 kHz / 24-bit qlac` -> `96.0 kHz / 24-bit alac` (`RP/XJ.21`) -> `48.0 kHz AAC` (`RP/XJ.22`) at EOF
    ///    - Executes strictly `1` hardware switch at `0:00` and preserves `96.0 kHz` in `trackFormatCache` across EOF AAC dip.
    func testColdHLSCacheSnowHeyOhAndOthersideMultiRungSameFamilyFastStartAndRecoveryZeroInterruptions() async {
        let monitor = BitPerfectLogMonitor.shared
        let controller = AudioEngineController.shared
        let store = PlaybackStateStore.shared

        let prevEnabled = monitor.isEnabled
        let prevColdHLS = monitor.coldHLSSettleInterval
        let prevFastHold = monitor.hlsHiResFastStartHoldInterval
        let prevSimLive = monitor.simulateLiveLogStreamAttachedForTesting
        let prevDSPConfig = controller.currentConfigurationSnapshot()
        let prevLiveStatusProvider = PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting
        let prevLastKnownPos = store.withLock { store.lastKnownPosition }
        let prevStatusCache = store.withLock { store.lastPlayerStatusCache }
        defer {
            PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = prevLiveStatusProvider
            store.withLock {
                store.lastKnownPosition = prevLastKnownPos
                store.lastPlayerStatusCache = prevStatusCache
            }
            monitor.simulateLiveLogStreamAttachedForTesting = prevSimLive
            monitor.isEnabled = prevEnabled
            monitor.coldHLSSettleInterval = prevColdHLS
            monitor.hlsHiResFastStartHoldInterval = prevFastHold
            monitor.evictCachedTrackFormat(lockedKey: "red hot chili peppers:snow (hey oh)", catalogId: "945578420")
            monitor.evictCachedTrackFormat(lockedKey: "red hot chili peppers:otherside", catalogId: "945575410")
            monitor.resetTrackStateSyncForTesting()
            controller.resetHardwareReconfigTimestampForTesting()
        }

        monitor.isEnabled = true
        monitor.simulateLiveLogStreamAttachedForTesting = true
        monitor.coldHLSSettleInterval = 0.10
        monitor.hlsHiResFastStartHoldInterval = 0.14

        var nosCfg = prevDSPConfig
        nosCfg.mode = .hqNOSPCM
        nosCfg.maxNOSPCMRateHz = 768_000
        await controller.updateConfiguration(nosCfg)

        // =========================================================================
        // PART A: Cold-HLS `Snow (Hey Oh)` (`amr.log:291-365`)
        // =========================================================================
        monitor.cacheTrackFormat(
            artist: "Red Hot Chili Peppers",
            title: "Snow (Hey Oh)",
            catalogId: "945578420",
            sampleRate: 96_000.0,
            bitDepth: 24
        )
        monitor.pendingNextTrackFormat = (sampleRate: 48_000.0, bitDepth: 24, timestamp: Date())
        monitor.pendingNextTrackPrebufferMeta = (
            reason: "FigPlaybackReport: <0x750462ce00|I/IGE.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 48000] [BitDepth 24]",
            isHLSAdaptive: true
        )

        monitor.resetTrackStateSyncForTesting(
            trackKey: "red hot chili peppers:snow (hey oh)",
            catalogId: "945578420",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        controller.requestSourceSampleRateChange(96_000.0)
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)

        let snowTrack = TrackInfo(
            id: "945578420",
            numericId: nil,
            name: "Snow (Hey Oh)",
            artist: "Red Hot Chili Peppers",
            album: "Stadium Arcadium",
            duration: 334.0,
            isLocal: false,
            sampleRate: 96_000,
            bitDepth: 24,
            catalogId: "945578420"
        )

        // 1. `+4.23s` (`21:22:35.694`): `[HLS Fast-Start Fallback]` fires (`96.0 -> 48.0 kHz / 24-bit`):
        let statusAt4s = PlayerStatus(
            playerState: "playing",
            position: 4.23,
            duration: 334.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Hi-Res Lossless (ALAC 24-bit/96kHz)",
            track: snowTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { statusAt4s }
        store.withLock {
            store.lastKnownPosition = 4.23
            store.lastPlayerStatusCache = (timestamp: Date(), status: statusAt4s)
        }

        let fastStartDeadline = Date().addingTimeInterval(0.60)
        while Date() < fastStartDeadline && monitor.currentDetectedSampleRate != 48_000.0 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            monitor.queue.sync {}
        }
        monitor.queue.sync {
            monitor.lastResetTimestamp = Date().addingTimeInterval(-4.23)
        }
        XCTAssertFalse(
            AudioEngineController.isWithinBoundaryTransportHoldWindow(),
            "+4.23s into playback must NEVER pause Music.app transport"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(
            monitor.activeHeldMidTrackHostSampleRateHz,
            96_000,
            "Same-family 96 -> 48 kHz HLS Fast-Start Fallback must hold 96.0 kHz host clock with 0 ms interruption"
        )
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Interruption #1 at 0:04.2 eliminated: 0 bridge/tap switches")
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "Red Hot Chili Peppers", title: "Snow (Hey Oh)", catalogId: "945578420")?.sampleRate,
            96_000.0,
            "Holding same-family 96.0 kHz host clock across cold 48.0 kHz fast-start must preserve 96.0 kHz cache entry"
        )

        // 2. `1:17.6` (`21:23:49.024`): `FigPlaybackReport` upgrades `48.0 -> 96.0 kHz / 24-bit`:
        let statusAt78s = PlayerStatus(
            playerState: "playing",
            position: 77.6,
            duration: 334.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Lossless (ALAC 24-bit/48kHz)",
            track: snowTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { statusAt78s }
        store.withLock {
            store.lastKnownPosition = 77.6
            store.lastPlayerStatusCache = (timestamp: Date(), status: statusAt78s)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-73.3)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-77.6)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7507cc1100) Input format:  2 ch,  96000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertNotNil(
            monitor.pendingHLSUpgradeCandidate,
            "Pre-inspected 96.0 kHz ceiling must stage pendingHLSUpgradeCandidate at 1:11 even after cold +4.2s fast-start fallback"
        )
        monitor.processLogMessageForTesting(
            "<<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x7507aef400|P/XJ]: <0x750462ce00|I/IGE.01>: [AudioFormat qlac is  decodable] [Rendition Lossless] [SampleRate 96000] [BitDepth 24]"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertNil(monitor.activeHeldMidTrackHostSampleRateHz)
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Interruption #2 at 1:17.6 eliminated: already on 96.0 kHz host clock")

        // 3. `1:42.2` (`21:24:13.639`): `subaq_performStartupSync RP/XJ.36` fallback `96.0 kHz -> 48.0 kHz AAC`:
        let statusAt102s = PlayerStatus(
            playerState: "playing",
            position: 102.2,
            duration: 334.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Hi-Res Lossless (ALAC 24-bit/96kHz)",
            track: snowTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { statusAt102s }
        store.withLock {
            store.lastKnownPosition = 102.2
            store.lastPlayerStatusCache = (timestamp: Date(), status: statusAt102s)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-24.6)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-102.2)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x7505bddc00:0x75047a7480] RP/XJ.36 Creating AudioQueue with format:'aac ', framesPerPacket:1024, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   (0x7507a7c000) Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x7505bddc00:0x75047a7480] RP/XJ.36 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 1165295 (24.277 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 47717755035579 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertFalse(monitor.currentIsLossless)
        XCTAssertEqual(monitor.activeHeldMidTrackHostSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "Red Hot Chili Peppers", title: "Snow (Hey Oh)", catalogId: "945578420")?.sampleRate,
            96_000.0,
            "Same-family 96 -> 48 kHz AAC mid-track dip must preserve 96.0 kHz cache entry"
        )

        // 4. `3:45.0` (`21:26:16.481`): Intermediate ABR recovery rung `48.0 kHz AAC -> 48.0 kHz (24-bit ALAC)` (`RP/XJ.37`):
        let statusAt225s = PlayerStatus(
            playerState: "playing",
            position: 225.0,
            duration: 334.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "AAC (256 kbps)",
            track: snowTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { statusAt225s }
        store.withLock {
            store.lastKnownPosition = 225.0
            store.lastPlayerStatusCache = (timestamp: Date(), status: statusAt225s)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-122.8)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-225.0)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x7505bde000:0x75047a4380] RP/XJ.37 Creating AudioQueue with format:'alac', framesPerPacket:4096, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "ALACDecoder: ACAppleLosslessDecoder.cpp:681   (0x750802b700) Input format:  2 ch,  48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x7505bde000:0x75047a4380] RP/XJ.37 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 5828513 (121.427 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 47720703254735 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(
            monitor.activeHeldMidTrackHostSampleRateHz,
            96_000,
            "Intermediate 48.0 kHz (24-bit ALAC) ABR rung MUST keep holding 96.0 kHz host clock instead of tearing down 96 -> 48 kHz"
        )
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Interruption #3a at 3:45.0 eliminated: 0 bridge/tap switches")

        // 5. `3:57.6` (`21:26:29.051`): Final ABR recovery rung `48.0 kHz (24-bit) -> 96.0 kHz (24-bit ALAC)` (`RP/XJ.38`):
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-12.5)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x7505bde800:0x75047a7480] RP/XJ.38 Creating AudioQueue with format:'alac', framesPerPacket:4096, sampleRate:96000"
        )
        monitor.processLogMessageForTesting(
            "ALACDecoder: ACAppleLosslessDecoder.cpp:681   (0x7507ccd900) Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x7505bde800:0x75047a7480] RP/XJ.38 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 1059409 (11.036 seconds), faq->srcASBD->mSampleRate 96000, mHostTime 47721004909586 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertNil(monitor.activeHeldMidTrackHostSampleRateHz)
        XCTAssertEqual(controller.currentSourceSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1, "Interruption #3b at 3:57.6 eliminated: entire cold-HLS Snow (Hey Oh) ran with 0 mid-track switches")

        // =========================================================================
        // PART B: Cold-HLS `Otherside` (`amr.log:234-268`) — direct `<12s` `ACCPEDecoderWrapper 48k qlac` + EOF in AAC dip
        // =========================================================================
        monitor.pendingNextTrackFormat = (sampleRate: 96_000.0, bitDepth: 24, timestamp: Date())
        monitor.resetTrackStateSyncForTesting(
            trackKey: "red hot chili peppers:otherside",
            catalogId: "945575410",
            expectedSampleRate: 96_000.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        let othersideTrack = TrackInfo(
            id: "945575410",
            numericId: nil,
            name: "Otherside",
            artist: "Red Hot Chili Peppers",
            album: "Californication",
            duration: 255.0,
            isLocal: false,
            sampleRate: 96_000,
            bitDepth: 24,
            catalogId: "945575410"
        )
        let othersideStatus = PlayerStatus(
            playerState: "playing",
            position: 57.3,
            duration: 255.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Hi-Res Lossless (ALAC 24-bit/96kHz)",
            track: othersideTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { othersideStatus }
        store.withLock {
            store.lastKnownPosition = 57.3
            store.lastPlayerStatusCache = (timestamp: Date(), status: othersideStatus)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-57.0)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-57.0)
        }

        // `21:14:30.194`: `96.0 kHz -> 48.0 kHz AAC` (`RP/XJ.19`)
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x7507aeec00:0x75047a7480] RP/XJ.19 Creating AudioQueue with format:'aac ', framesPerPacket:1024, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   (0x7507146a00) Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x7507aeec00:0x75047a7480] RP/XJ.19 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 2752305 (57.340 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 47703752376068 }"
        )
        XCTAssertEqual(monitor.activeHeldMidTrackHostSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // `+11.2s` (`21:14:41.400`, `< 12.0s` unauthoritative window!): direct `ACCPEDecoderWrapper 48000 Hz qlac`
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-11.2)
        }
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7507adda80) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)
        XCTAssertTrue(monitor.currentIsLossless)
        XCTAssertEqual(monitor.activeHeldMidTrackHostSampleRateHz, 96_000, "Direct <12s 48 kHz qlac lock must continue holding 96.0 kHz host clock")
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // `+19.8s` (`21:15:01.257`): `48.0 -> 96.0 kHz` (`RP/XJ.21`)
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-19.8)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x7506f17c00:0x75047a7480] RP/XJ.21 Creating AudioQueue with format:'alac', framesPerPacket:4096, sampleRate:96000"
        )
        monitor.processLogMessageForTesting(
            "ALACDecoder: ACAppleLosslessDecoder.cpp:681   (0x7507cd2080) Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x7506f17c00:0x75047a7480] RP/XJ.21 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 1278519 (13.318 seconds), faq->srcASBD->mSampleRate 96000, mHostTime 47704497878513 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0)
        XCTAssertNil(monitor.activeHeldMidTrackHostSampleRateHz)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)

        // `+30.3s` (`21:15:31.512`): `96.0 kHz -> 48.0 kHz AAC` (`RP/XJ.22`) until track ends
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-30.3)
        }
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_buildCAAudioQueue: [0x7507aed000:0x75047a4380] RP/XJ.22 Creating AudioQueue with format:'aac ', framesPerPacket:1024, sampleRate:48000"
        )
        monitor.processLogMessageForTesting(
            "ACMP4AACBaseDecoder.cpp:311   (0x7507a7c000) Input format:  2 ch,  48000 Hz, aac  (0x00000000) 0 bits/channel, 0 bytes/packet, 1024 frames/packet, 0 bytes/frame"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x7507aed000:0x75047a4380] RP/XJ.22 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 1377737 (28.703 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 47705224009278 }"
        )
        XCTAssertEqual(monitor.activeHeldMidTrackHostSampleRateHz, 96_000)
        XCTAssertEqual(monitor.formatSwitchCountForCurrentTrack, 1)
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "Red Hot Chili Peppers", title: "Otherside", catalogId: "945575410")?.sampleRate,
            96_000.0,
            "Ending song during same-family 48 kHz AAC dip must preserve 96.0 kHz cache entry for subsequent cold starts"
        )

        // =========================================================================
        // PHASE C: Uncached cold-HLS `96.0 kHz` song (`Can't Stop`) starting at `48.0 kHz / 24-bit`
        // and upgrading `48.0 -> 96.0 kHz` at `1:17` via `subaq_performStartupSync` (`mSampleTime >= 4.0s`)
        // =========================================================================
        let cantStopTrack = TrackInfo(
            id: "945581830",
            numericId: 3003,
            name: "Can't Stop",
            artist: "Red Hot Chili Peppers",
            album: "By the Way (Deluxe Edition)",
            duration: 269.0,
            isLocal: false,
            catalogId: "945581830"
        )
        monitor.resetTrackStateSyncForTesting(
            trackKey: "red hot chili peppers:can't stop",
            catalogId: "945581830"
        )
        monitor.processLogMessageForTesting(
            "ACCPEDecoderWrapper.cpp:320   (0x7507a7c880) Input format:  2 ch,  48000 Hz, qlac (0x00000003) 0 bits/channel, 0 bytes/packet, 4096 frames/packet, 0 bytes/frame"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        let cantStopStatus = PlayerStatus(
            playerState: "playing",
            position: 77.0,
            duration: 269.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Lossless (ALAC 24-bit/48kHz)",
            track: cantStopTrack
        )
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = { cantStopStatus }
        store.withLock {
            store.lastKnownPosition = 77.0
            store.lastPlayerStatusCache = (timestamp: Date(), status: cantStopStatus)
        }
        monitor.queue.sync {
            monitor.lockTimestamp = Date().addingTimeInterval(-77.0)
            monitor.lastResetTimestamp = Date().addingTimeInterval(-77.0)
        }
        monitor.processLogMessageForTesting(
            "ALACDecoder: ACAppleLosslessDecoder.cpp:681   (0x7507ccd900) Input format:  2 ch,  96000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"
        )
        monitor.processLogMessageForTesting(
            "<<<< FAQ >>>> subaq_performStartupSync: [0x7505bde800:0x75047a7480] RP/XJ.50 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 1363200 (14.200 seconds), faq->srcASBD->mSampleRate 96000, mHostTime 47721004909586 }"
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 96_000.0, "Mid-track AudioQueue upgrade (mSampleTime >= 4.0s) on uncached song must promote to 96.0 kHz")
        XCTAssertEqual(
            monitor.getCachedFormat(artist: "Red Hot Chili Peppers", title: "Can't Stop", catalogId: "945581830")?.sampleRate,
            96_000.0,
            "Confirmed 96.0 kHz mid-track upgrade must populate trackFormatCache for subsequent zero-switch cold starts"
        )

        await controller.updateConfiguration(prevDSPConfig)
    }

    func testSystemMusicPlayerBridgeColdStartupConfirmationTimeoutsAndWarmTransition() {
        let bridge = SystemMusicPlayerBridge.shared
        let lifecycle = MusicAppLifecycleManager.shared
        let prevNowProvider = lifecycle.nowProvider
        let baseNow = Date()
        defer {
            lifecycle.nowProvider = prevNowProvider
            lifecycle.resetForTesting()
            bridge.resetColdStartupSessionState()
        }

        // 1. Fresh cold start (`< 90s` since bridge init or `< 3` confirmed cloud starts): extended 9.5s primary / 4.0s prepare budget
        lifecycle.resetForTesting()
        bridge.setColdStartupStateForTesting(initializedAt: baseNow.addingTimeInterval(-12.0), confirmedCloudStarts: 1)
        let coldByInit = bridge.resolveConfirmationTimeouts(now: baseNow)
        XCTAssertTrue(coldByInit.isColdStartWindow)
        XCTAssertEqual(coldByInit.primaryWaitSeconds, 9.5, accuracy: 0.01)
        XCTAssertEqual(coldByInit.alternateWaitSeconds, 7.5, accuracy: 0.01)
        XCTAssertEqual(coldByInit.prepareBackgroundTimeoutSeconds, 4.0, accuracy: 0.01)

        // 2. `> 90s` after AMR startup, still `< 3` confirmed cloud starts in `Music.app` session -> remains in cold warmup
        bridge.setColdStartupStateForTesting(initializedAt: baseNow.addingTimeInterval(-180.0), confirmedCloudStarts: 2)
        let coldBySessionCount = bridge.resolveConfirmationTimeouts(now: baseNow)
        XCTAssertTrue(coldBySessionCount.isColdStartWindow)
        XCTAssertEqual(coldBySessionCount.primaryWaitSeconds, 9.5, accuracy: 0.01)

        // 3. `>= 3` confirmed cloud starts AND `> 90s` since launch (and no recent hardware clock reconfig) -> fast warm 4.2s / 4.4s budget
        AudioEngineController.shared.withStateLock {
            AudioEngineController.shared._lastHardwareReconfigCompletedAt = .distantPast
        }
        bridge.recordConfirmedCloudStart()
        let warm = bridge.resolveConfirmationTimeouts(now: baseNow)
        XCTAssertFalse(warm.isColdStartWindow)
        XCTAssertEqual(warm.primaryWaitSeconds, 4.2, accuracy: 0.01)
        XCTAssertEqual(warm.alternateWaitSeconds, 4.4, accuracy: 0.01)
        XCTAssertEqual(warm.prepareBackgroundTimeoutSeconds, 2.0, accuracy: 0.01)

        // 4. `Music.app` relaunch (`handleAppLaunched`) within `< 90s` re-enters cold warmup window (`39s` after launch + amp warmup)
        lifecycle.nowProvider = { baseNow.addingTimeInterval(-39.0) }
        lifecycle.handleAppLaunched(pid: 47501)
        lifecycle.nowProvider = { baseNow }
        XCTAssertEqual(lifecycle.secondsSinceLastLaunch ?? -1.0, 39.0, accuracy: 0.5)
        let coldAfterRelaunch = bridge.resolveConfirmationTimeouts(now: baseNow)
        XCTAssertTrue(coldAfterRelaunch.isColdStartWindow)
        XCTAssertEqual(coldAfterRelaunch.primaryWaitSeconds, 9.5, accuracy: 0.01)
    }
}
