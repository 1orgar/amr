//
//  BitPerfectLogMonitorFullTests.swift
//  AMRMacTests
//

import XCTest
@testable import AMRMac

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
}
