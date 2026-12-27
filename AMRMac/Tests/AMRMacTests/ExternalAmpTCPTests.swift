import XCTest
import Network
@testable import AMRMac

final class ExternalAmpTCPTests: XCTestCase {
    private var savedLock100: Bool = true
    private var savedAmpEnabled: Bool = false
    private var savedAmpProfile: ExternalAmpProfile = .rotel
    private var savedAmpHost: String = ""
    private var savedAmpPort: UInt16 = 9590
    private var savedAmpCap: Int = 96
    private var savedSoundCheck: Bool = false
    private var savedLowVolSmartNorm: Bool = true
    private var savedCompressionComp: Bool = true
    private var savedAutoWake: Bool = true
    private var savedPowerOnDelay: Int = 5
    private var savedIdleStandby: Int = 900

    override func setUp() {
        super.setUp()
        savedLock100 = PlaybackStateStore.shared.isVolumeLockedTo100
        savedAmpEnabled = ExternalAmpTCPController.shared.isEnabled
        savedAmpProfile = ExternalAmpTCPController.shared.profile
        savedAmpHost = ExternalAmpTCPController.shared.host
        savedAmpPort = ExternalAmpTCPController.shared.port
        savedAmpCap = ExternalAmpTCPController.shared.maxVolumeCap
        savedSoundCheck = ExternalAmpTCPController.shared.isSoundCheckEnabled
        savedLowVolSmartNorm = ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled
        savedCompressionComp = ExternalAmpTCPController.shared.isCompressionCompensationEnabled
        savedAutoWake = ExternalAmpTCPController.shared.isAutoWakeOnPlayEnabled
        savedPowerOnDelay = ExternalAmpTCPController.shared.powerOnDelaySeconds
        savedIdleStandby = ExternalAmpTCPController.shared.idleStandbySeconds
    }

    override func tearDown() {
        ExternalAmpTCPController.shared.cancelPendingWarmupWait()
        ExternalAmpTCPController.shared.allowWarmupInTesting = false
        ExternalAmpTCPController.shared.customWarmupDurationOverrideForTesting = nil
        ExternalAmpTCPController.shared.lock.withLock {
            ExternalAmpTCPController.shared.customReconnectBackoffScheduleForTesting = nil
            ExternalAmpTCPController.shared.connectAttemptTimeoutForTesting = nil
            ExternalAmpTCPController.shared.pollIntervalForTesting = nil
            ExternalAmpTCPController.shared.pollWatchdogTimeoutForTesting = nil
        }
        ExternalAmpTCPController.shared.isAutoWakeOnPlayEnabled = savedAutoWake
        ExternalAmpTCPController.shared.powerOnDelaySeconds = savedPowerOnDelay
        ExternalAmpTCPController.shared.idleStandbySeconds = savedIdleStandby
        ExternalAmpTCPController.shared.isCompressionCompensationEnabled = savedCompressionComp
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = savedLowVolSmartNorm
        ExternalAmpTCPController.shared.isSoundCheckEnabled = savedSoundCheck
        PlaybackStateStore.shared.isVolumeLockedTo100 = savedLock100
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: savedAmpProfile,
            host: savedAmpHost,
            port: savedAmpPort,
            maxVolumeCap: savedAmpCap,
            isEnabled: savedAmpEnabled
        )
        super.tearDown()
    }

    func testRotelCommandGenerationAndStreamParsing() {
        let profile = ExternalAmpProfile.rotel
        XCTAssertEqual(profile.defaultPort, 9590)
        XCTAssertEqual(profile.nativeMaxVolume, 96)
        XCTAssertEqual(profile.buildSetVolumeCommand(45), "vol_45!")
        XCTAssertEqual(profile.buildSetVolumeCommand(5), "vol_05!")
        XCTAssertEqual(profile.buildSetVolumeCommand(120), "vol_96!")
        XCTAssertEqual(profile.buildMuteCommand(muted: true), "mute_on!")
        XCTAssertEqual(profile.buildMuteCommand(muted: false), "mute_off!")
        XCTAssertEqual(profile.buildQueryStatusCommand(), "volume?mute?")
        XCTAssertEqual(profile.buildQueryStatusCommand(includePower: true), "power?volume?mute?")
        XCTAssertEqual(profile.legacyFallbackQueryStatusCommand, "get_current_power!get_current_volume!get_mute_status!")

        let p1 = profile.parseToken("volume=42")
        XCTAssertEqual(p1.volume, 42)
        XCTAssertNil(p1.muted)

        let p2 = profile.parseToken("vol=08")
        XCTAssertEqual(p2.volume, 8)

        let p3 = profile.parseToken("mute=on")
        XCTAssertEqual(p3.muted, true)

        let p4 = profile.parseToken("mute=off")
        XCTAssertEqual(p4.muted, false)
    }

    func testDenonHegelNADLyngdorfProtocols() {
        // Denon / Marantz
        let denon = ExternalAmpProfile.denonMarantz
        XCTAssertEqual(denon.buildSetVolumeCommand(50), "MV50\r")
        XCTAssertEqual(denon.parseToken("MV52").volume, 52)
        XCTAssertEqual(denon.parseToken("MV525").volume, 52) // 52.5 dB step
        XCTAssertEqual(denon.parseToken("MUON").muted, true)
        XCTAssertEqual(denon.parseToken("MUOFF").muted, false)

        // Hegel
        let hegel = ExternalAmpProfile.hegel
        XCTAssertEqual(hegel.buildSetVolumeCommand(37), "-v.37\r")
        XCTAssertEqual(hegel.parseToken("-v.37").volume, 37)
        XCTAssertEqual(hegel.parseToken("-m.1").muted, true)
        XCTAssertEqual(hegel.parseToken("-m.0").muted, false)

        // NAD
        let nad = ExternalAmpProfile.nad
        XCTAssertEqual(nad.buildSetVolumeCommand(64), "Main.Volume=64\r\n")
        XCTAssertEqual(nad.parseToken("Main.Volume=64").volume, 64)
        XCTAssertEqual(nad.parseToken("Main.Mute=On").muted, true)

        // Lyngdorf
        let lyngdorf = ExternalAmpProfile.lyngdorf
        let cmd50 = lyngdorf.buildSetVolumeCommand(50)
        XCTAssertEqual(cmd50, "!VOL(-400)\r")
        XCTAssertEqual(lyngdorf.parseToken("!VOL(-400)").volume, 50)
        XCTAssertEqual(lyngdorf.parseToken("!MUTEON").muted, true)
    }

    func testMutualExclusionWithVolumeLock100() {
        // 1. Enable Volume Lock 100% and configure External Amp
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59590,
            maxVolumeCap: 80,
            isEnabled: true
        )
        XCTAssertTrue(ExternalAmpTCPController.shared.isEnabled)
        XCTAssertTrue(ExternalAmpTCPController.shared.isActive)

        // 2. When Volume Lock 100% + External Amp Active, setVolume routes to External Amp (clamped to maxVolumeCap=80)
        let ok = PlaybackTransportController.shared.setVolume(62)
        XCTAssertTrue(ok)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 62)

        let cappedOk = PlaybackTransportController.shared.setVolume(95)
        XCTAssertTrue(cappedOk)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 80)

        // 3. SoundCheck can be enabled when External Amp TCP control is ON, and must automatically turn OFF when Amp control is disabled
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true
        XCTAssertTrue(ExternalAmpTCPController.shared.isSoundCheckEnabled)

        ExternalAmpTCPController.shared.isEnabled = false
        XCTAssertFalse(ExternalAmpTCPController.shared.isEnabled)
        XCTAssertFalse(ExternalAmpTCPController.shared.isSoundCheckEnabled)

        // Attempting to enable SoundCheck while External Amp TCP control is OFF must be rejected
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true
        XCTAssertFalse(ExternalAmpTCPController.shared.isSoundCheckEnabled)

        // Re-enable External Amp + SoundCheck, then verify turning OFF Volume Lock 100% disables both
        ExternalAmpTCPController.shared.isEnabled = true
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true
        XCTAssertTrue(ExternalAmpTCPController.shared.isSoundCheckEnabled)

        PlaybackStateStore.shared.isVolumeLockedTo100 = false
        XCTAssertFalse(ExternalAmpTCPController.shared.isEnabled)
        XCTAssertFalse(ExternalAmpTCPController.shared.isActive)
        XCTAssertFalse(ExternalAmpTCPController.shared.isSoundCheckEnabled)

        // 4. Attempting to enable External Amp or SoundCheck while Volume Lock 100% is OFF must be rejected
        ExternalAmpTCPController.shared.isEnabled = true
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true
        XCTAssertFalse(ExternalAmpTCPController.shared.isEnabled)
        XCTAssertFalse(ExternalAmpTCPController.shared.isActive)
        XCTAssertFalse(ExternalAmpTCPController.shared.isSoundCheckEnabled)
    }

    func testChunkStreamBufferParsingForRotelPushUpdates() {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59591,
            maxVolumeCap: 96,
            isEnabled: true
        )

        // Simulate fragmented TCP stream from Rotel amp when user turns knob on front panel or remote
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("vol")
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("ume=53$mute=on$")
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 53)
        XCTAssertTrue(ExternalAmpTCPController.shared.isMuted)

        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=41!mute=off!")
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 41)
        XCTAssertFalse(ExternalAmpTCPController.shared.isMuted)
    }

    func testAppleSoundCheckITunNormParsingAndHardwareNormalization() {
        // 1. Verify Apple SoundCheck iTunNORM hex formula (-10 * log10(max(v0, v1) / 1000))
        // Reference 0x000003E8 (1000) -> 0.0 dB
        let refGain = AppleSoundCheckService.parseITunNormHex(
            " 000003E8 000003E8 000003E8 000003E8 00000000 00000000 00007FFF 00007FFF 00000000 00000000"
        )
        XCTAssertNotNil(refGain)
        XCTAssertEqual(refGain ?? -99, 0.0, accuracy: 0.05)

        // Loud track (Metallica - The Day That Never Comes: 0x0000126D = 4717 -> -6.74 dB)
        let loudGain = AppleSoundCheckService.parseITunNormHex(
            " 0000126D 00000F2E 00004F35 00004B66 00024CA8 00024CA8 00007FFF 00007FFF 00024CA8 00024CA8"
        )
        XCTAssertNotNil(loudGain)
        XCTAssertEqual(loudGain ?? 0, -6.74, accuracy: 0.05)

        // Quiet jazz track (Miles Davis - Blue In Green: 0x0000011C = 284 -> +5.47 dB)
        let quietGain = AppleSoundCheckService.parseITunNormHex(
            " 0000011C 00000056 000005BE 000001D2 0001389A 0001B000 000079C0 000068E3 0000765D 00022B80"
        )
        XCTAssertNotNil(quietGain)
        XCTAssertEqual(quietGain ?? 0, 5.47, accuracy: 0.05)

        // 2. Verify binary MP4 atom scanning for iTunNORM
        var fakeMp4Header = Data([0x00, 0x00, 0x00, 0x1C])
        fakeMp4Header.append(Data("meancom.apple.iTunesnameiTunNORM".utf8))
        fakeMp4Header.append(Data([0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]))
        fakeMp4Header.append(Data(" 0000061F 000005BE 0000192A 000016FA 00024CA8 00024CA8 00007FFF 00007FFF 00024CA8 00024CA8".utf8))
        let extractedDb = AppleSoundCheckService.extractITunNormGainDb(from: fakeMp4Header)
        XCTAssertNotNil(extractedDb)
        XCTAssertEqual(extractedDb ?? 0, -1.95, accuracy: 0.05)

        // 3. Verify Hardware Amplifier Volume Offset & Base Volume Tracking
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59592,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ExternalAmpTCPController.shared.isSoundCheckEnabled = false
        ExternalAmpTCPController.shared.setVolume(45)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 45)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 45)

        // Enable Hardware SoundCheck
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true

        // Track 1: Loud track (-6.74 dB -> offset -7%) -> Amp goes to 45 - 7 = 38%
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "metallica:the day that never comes", gainDb: -6.74)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -7)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 45)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 38)

        // Simulate stale TCP poll echo from amplifier reporting previous volume (45) right after auto-norm step:
        // baseListeningVolume must NOT ratchet up to 45 - (-7) = 52!
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=45$")
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 45)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 38)

        // Simulate amplifier confirming the auto-norm target volume (38): baseListeningVolume remains 45
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=38$")
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 45)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 38)

        // User manually nudges volume from 38% -> 40% (+2% louder while loud track is playing)
        // Base listening volume must shift from 45% -> 47% (40 - (-7) = 47)
        ExternalAmpTCPController.shared.setVolume(40)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 40)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 47)

        // Track 2: Quiet track (+5.47 dB -> offset +5%) -> Amp goes to 47 + 5 = 52%
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "miles davis:blue in green", gainDb: 5.47)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, 5)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 47)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 52)

        // Disabling SoundCheck restores amplifier volume back to baseListeningVolume (47%)
        ExternalAmpTCPController.shared.isSoundCheckEnabled = false
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, 0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 47)
    }

    func testSelfComputedDSPLoudnessMatrixAndTrackIdCachingForTracksWithoutMetadata() {
        // 1. Direct PCM gated RMS loudness computation
        // Generate a loud sine wave at -10.5 dBFS RMS (~6 dB louder than the -16.5 dBFS reference -> expected gain ~ -6.0 dB)
        let sampleCount = 32768
        let amplitude: Float = 0.4217 // RMS = 0.4217 / sqrt(2) = 0.2982 -> -10.51 dBFS
        var loudSamples = [Float](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            loudSamples[i] = amplitude * sin(Float(i) * 2.0 * .pi * 1000.0 / 44100.0)
        }
        let computedGain = AppleSoundCheckService.computePerceptualLoudnessGainDb(fromSamples: loudSamples)
        XCTAssertNotNil(computedGain)
        XCTAssertEqual(computedGain ?? 0, -6.0, accuracy: 0.35)

        // 2. Verify Live DSP Loudness Matrix recording & caching by trackId and artist:name
        let customTrackId = "bootleg_local_998877"
        let customArtist = "Rare Bootleg Artist"
        let customTitle = "Unreleased Studio Jam"
        let canonicalKey = "\(customArtist.lowercased()):\(customTitle.lowercased())"
        AppleSoundCheckService.shared.clearCacheEntryForTesting(artist: customArtist, name: customTitle, trackId: customTrackId)

        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59592,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: canonicalKey, gainDb: nil)
        ExternalAmpTCPController.shared.setVolume(45)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 45)

        // Record live DSP loudness matrix result (-4.2 dB) for the metadata-less track
        AppleSoundCheckService.shared.recordLiveDSPLoudness(
            trackId: customTrackId,
            trackKey: canonicalKey,
            gainDb: -4.2,
            isRefined: true
        )

        // Verify cache lookup succeeds both by trackId and by artist+title
        let cachedById = AppleSoundCheckService.shared.getCachedGainDb(
            artist: "Different Alias",
            name: "Different Title",
            trackId: customTrackId
        )
        XCTAssertEqual(cachedById ?? 0, -4.2, accuracy: 0.05)

        let cachedByMeta = AppleSoundCheckService.shared.getCachedGainDb(
            artist: customArtist,
            name: customTitle
        )
        XCTAssertEqual(cachedByMeta ?? 0, -4.2, accuracy: 0.05)
        XCTAssertTrue(AppleSoundCheckService.shared.hasFinalizedCachedGain(trackId: customTrackId, trackKey: canonicalKey))

        // Verify hardware amplifier immediately adjusted to base (45) + offset (-4) = 41
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -4)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 41)

        AppleSoundCheckService.shared.clearCacheEntryForTesting(artist: customArtist, name: customTitle, trackId: customTrackId)
        ExternalAmpTCPController.shared.isSoundCheckEnabled = false
    }

    func testInitialSyncWithPendingSoundCheckAndRestartPersistence() {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59593,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = false
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true

        // Scenario A: Track SoundCheck (-6 dB) is evaluated BEFORE the amplifier's initial TCP volume response arrives
        ExternalAmpTCPController.shared.resetSyncStateForTesting(baseVolume: 20, lastPersistedAmpVolume: 0)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "tool:lateralus", gainDb: -5.58)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -6)

        // Amplifier connects and reports its un-normalized hardware volume (20):
        // Base listening volume must remain 20 (NOT 20 - (-6) = 26!), and pending offset (-6) must immediately adjust amp to 14
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=20$")
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 20)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 14)

        // Scenario B: App restarts while amplifier is still at normalized volume (14) from previous session (base=20, lastPersisted=14)
        ExternalAmpTCPController.shared.resetSyncStateForTesting(baseVolume: 20, lastPersistedAmpVolume: 14)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "tool:lateralus", gainDb: -5.58)
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=14$")
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 20)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 14)
    }

    func testLoudMastersOffsetRangeAndZeroVolumeRecovery() {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59594,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = false
        ExternalAmpTCPController.shared.setVolume(20)
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true

        // 1. Verify loud masters between -8.5 dB and -12 dB are differentiated instead of all clamping at -8
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "porcupine tree:the sound of muzak", gainDb: -8.48)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -8)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 12)

        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "a perfect circle:judith", gainDb: -9.72)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -10)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 10)

        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "deftones:knife prty", gainDb: -10.65)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -11)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 9)

        // 2. Verify automatic SoundCheck floor (minAutoVol = 1, never 0!) when low baseListeningVolume (e.g. 6) is attenuated by a loud track
        ExternalAmpTCPController.shared.setVolume(6) // while offset is -11 -> base becomes 17; now set base to 6 with 0 dB track
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "ref:neutral", gainDb: 0.0)
        ExternalAmpTCPController.shared.setVolume(6)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 6)

        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "loud:track", gainDb: -10.0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 1) // Never 0!

        // Next track at -2 dB must recover from 1 -> 6 - 2 = 4!
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "moderate:track", gainDb: -2.0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 4)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 6)

        // 3. Verify manual setVolume(0) during a loud (-10 dB) track keeps baseListeningVolume at 0 (not 0 - (-10) = 10!)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "loud:track2", gainDb: -10.0)
        ExternalAmpTCPController.shared.setVolume(0)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 0)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "next:track", gainDb: 0.0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 0)

        // 4. Verify physical knob adjustment on the amplifier right after an automatic SoundCheck step
        ExternalAmpTCPController.shared.setVolume(20)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "tool:schism", gainDb: -6.0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 14)
        // Stale poll echo of previous volume (20) before amp processes vol_14! must be ignored
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=20$")
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 20)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 14)
        // Amp confirms vol_14!
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=14$")
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 20)
        // User immediately turns physical knob on the Rotel to 18 (within < 1s of track start)
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=18$")
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 18)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 24) // 18 - (-6) = 24

        // 5. Verify AudioDuckingController preserves baseListeningVolume and restores to current track's SoundCheck volume
        ExternalAmpTCPController.shared.setVolume(20) // offset is -6 -> base becomes 26
        let (duckOk, duckedVol, _) = AudioDuckingController.shared.activate(reductionPercent: 80.0)
        XCTAssertTrue(duckOk)
        XCTAssertEqual(duckedVol, 4)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 4)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 26)
        // Track changes to -10 dB while ducked: amp must stay ducked at 4 until unduck, then restore to 26 - 10 = 16
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "deftones:bored", gainDb: -10.0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 4)
        let (unduckOk, restoredVol) = AudioDuckingController.shared.deactivate()
        XCTAssertTrue(unduckOk)
        XCTAssertEqual(restoredVol, 16)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 16)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 26)
    }

    func testPreviewCandidateSelectionPrefersStudioAlbumOverLiveAndTribute() {
        let ruResults: [[String: Any]] = [
            [
                "artistName": "Porcupine Tree",
                "trackName": "The Sound of Muzak (Live)",
                "collectionName": "Arriving Somewhere (Live)",
                "previewUrl": "https://example.com/live.m4a"
            ],
            [
                "artistName": "Levi S.",
                "trackName": "The Sound of Muzak (Tribute to Porcupine Tree)",
                "collectionName": "Prog Tributes",
                "previewUrl": "https://example.com/tribute.m4a"
            ],
            [
                "artistName": "Lion Drome",
                "trackName": "Black Light Cobra",
                "collectionName": "Other",
                "previewUrl": "https://example.com/unrelated.m4a"
            ]
        ]

        let usResults: [[String: Any]] = [
            [
                "artistName": "Porcupine Tree",
                "trackName": "The Sound Of Muzak (2017 Remaster)",
                "collectionName": "In Absentia (Deluxe Edition) [2017 Remaster]",
                "previewUrl": "https://example.com/remaster2017.m4a"
            ],
            [
                "artistName": "Porcupine Tree",
                "trackName": "The Sound Of Muzak",
                "collectionName": "In Absentia",
                "previewUrl": "https://example.com/studio_original.m4a"
            ]
        ]

        let ruCand = AppleSoundCheckService.selectBestPreviewCandidate(
            from: ruResults,
            expectedArtist: "Porcupine Tree",
            expectedName: "The Sound Of Muzak",
            expectedAlbum: "In Absentia"
        )
        let usCand = AppleSoundCheckService.selectBestPreviewCandidate(
            from: usResults,
            expectedArtist: "Porcupine Tree",
            expectedName: "The Sound Of Muzak",
            expectedAlbum: "In Absentia"
        )

        XCTAssertNotNil(usCand)
        XCTAssertEqual(usCand?.url.absoluteString, "https://example.com/studio_original.m4a")
        XCTAssertGreaterThan(usCand?.score ?? 0, ruCand?.score ?? 0)
        XCTAssertGreaterThanOrEqual(usCand?.score ?? 0, 95)

        // Unrelated results must return nil (never fallback to random first item on search)
        let unrelatedOnly = [ruResults[2]]
        let noMatch = AppleSoundCheckService.selectBestPreviewCandidate(
            from: unrelatedOnly,
            expectedArtist: "Porcupine Tree",
            expectedName: "The Sound Of Muzak",
            expectedAlbum: "In Absentia"
        )
        XCTAssertNil(noMatch)

        // Catalog ID validation must reject local Music.app database IDs (< 5,000,000) and accept real Apple Music Adam IDs
        XCTAssertFalse(AppleSoundCheckService.isValidCatalogId("0"))
        XCTAssertFalse(AppleSoundCheckService.isValidCatalogId("4135"))
        XCTAssertFalse(AppleSoundCheckService.isValidCatalogId("9099"))
        XCTAssertTrue(AppleSoundCheckService.isValidCatalogId("1474893965"))

        // UTF-16LE ID3v2.3 COMM iTunNORM tag extraction test
        var utf16Payload = Data([0xFF, 0xFE])
        let tagText = "iTunNORM 0000127A 00001100 00002500 00002400 00024CA8 00024CA8 00007FFF 00007FFF 00024CA8 00024CA8"
        for scalar in tagText.unicodeScalars {
            let v = UInt16(scalar.value)
            utf16Payload.append(UInt8(v & 0xFF))
            utf16Payload.append(UInt8((v >> 8) & 0xFF))
        }
        let extractedUtf16 = AppleSoundCheckService.extractITunNormGainDb(from: utf16Payload)
        XCTAssertNotNil(extractedUtf16)
        XCTAssertEqual(extractedUtf16 ?? 0, -6.75, accuracy: 0.05)
    }

    func testSmartLowVolumeNonLinearNormalizationAndLiveToggle() {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59595,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = true
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true

        // 1. At normal/high listening volume (base = 50 >= 40), smart low-volume curve gives full 1:1 dB step offset (-8)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "ref:neutral", gainDb: 0.0)
        ExternalAmpTCPController.shared.setVolume(50)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "porcupine tree:the sound of muzak", gainDb: -8.48)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -8)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 42)

        // 2. At quiet evening listening volume (base = 20 < 40), Rotel's steeper resistor ladder steps are compensated:
        // -8.48 dB produces a gentle -4 step offset (20 -> 16) instead of plunging -8 steps to 12
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "ref:neutral", gainDb: 0.0)
        ExternalAmpTCPController.shared.setVolume(20)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "porcupine tree:the sound of muzak", gainDb: -8.48)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -4)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 16)

        // 3. Toggling Smart Low-Volume Normalization OFF on the fly immediately switches to linear offset (-8 -> vol 12)
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = false
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -8)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 12)

        // 4. Toggling Smart Low-Volume Normalization back ON immediately restores smart low-volume offset (-4 -> vol 16)
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = true
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -4)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 16)

        // 5. At whisper-quiet listening volume (base = 8), a loud -10 dB track steps down gently (8 -> 5) instead of muting to 0
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "ref:neutral", gainDb: 0.0)
        ExternalAmpTCPController.shared.setVolume(8)
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "deftones:knife prty", gainDb: -10.0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -3)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 5)

        // 6. Verify TCP Zero-Jump Guard: sudden uncommanded volume=00$ from amplifier (e.g. Standby / relay transient)
        // when currentVolume >= 6 must NOT collapse currentVolume or baseListeningVolume to 0
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "ref:neutral", gainDb: 0.0)
        ExternalAmpTCPController.shared.setVolume(25)
        Thread.sleep(forTimeInterval: 0.5)
        ExternalAmpTCPController.shared.processIncomingChunkForTesting("volume=00$")
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 25)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 25)
    }

    func testPsychoacousticCompressionCompensationAndDoubleAttenuationGuard() {
        // 1. Dynamic audiophile track (Crest 13.5 dB >= 10.5 dB) must NOT receive artificial boost
        let dynGain = ExternalAmpTCPController.computeEffectiveSoundCheckGainDb(
            rawGainDb: -4.2,
            compressionCompensation: true,
            crestFactorDb: 13.5,
            digitalSoundCheckAlreadyActive: false
        )
        XCTAssertEqual(dynGain ?? 0, -4.2, accuracy: 0.01)

        // 2. Brickwalled "Loudness War" master (iTunNORM = -10.5 dB, Crest = 5.0 dB):
        // Deficit = 10.5 - 5.0 = 5.5 dB -> +2.475 dB relief -> effective gain -8.025 dB (-8 steps instead of -11)
        let crushedGain = ExternalAmpTCPController.computeEffectiveSoundCheckGainDb(
            rawGainDb: -10.5,
            compressionCompensation: true,
            crestFactorDb: 5.0,
            digitalSoundCheckAlreadyActive: false
        )
        XCTAssertEqual(crushedGain ?? 0, -8.025, accuracy: 0.05)

        // 3. Verify live ExternalAmpTCPController state transitions (Crest update, toggle, and Music.app SC Guard)
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59596,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = true
        ExternalAmpTCPController.shared.isCompressionCompensationEnabled = true
        ExternalAmpTCPController.shared.isSoundCheckEnabled = true

        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: "ref:neutral", gainDb: 0.0)
        ExternalAmpTCPController.shared.setVolume(50)
        XCTAssertEqual(ExternalAmpTCPController.shared.baseListeningVolume, 50)

        // Initial metadata arrives (-10.5 dB, crest not yet measured -> raw -11 step offset -> ampVol = 39)
        let trackKey = "metallica:death magnetic"
        ExternalAmpTCPController.shared.applyTrackSoundCheck(trackKey: trackKey, gainDb: -10.5)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -11)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 39)

        // Live SpectralIntegrityAnalyzer reports crushed Crest = 5.0 dB (Music.app digital SC is OFF)
        ExternalAmpTCPController.shared.updateLiveTrackDynamics(
            trackKey: trackKey,
            crestFactorDb: 5.0,
            digitalSoundCheckAlreadyActive: false
        )
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackCrestDb ?? 0, 5.0, accuracy: 0.01)
        XCTAssertFalse(ExternalAmpTCPController.shared.isDigitalSoundCheckDetected)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -8)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 42)

        // Toggling Compression Compensation OFF immediately reverts to raw -11 offset (ampVol = 39)
        ExternalAmpTCPController.shared.isCompressionCompensationEnabled = false
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -11)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 39)

        // Toggling Compression Compensation back ON restores -8 offset (ampVol = 42)
        ExternalAmpTCPController.shared.isCompressionCompensationEnabled = true
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, -8)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 42)

        // If Music.app internal digital Sound Check is detected simultaneously, cancel duplicate hardware attenuation (offset = 0 -> ampVol = 50)
        ExternalAmpTCPController.shared.updateLiveTrackDynamics(
            trackKey: trackKey,
            crestFactorDb: 5.0,
            digitalSoundCheckAlreadyActive: true
        )
        XCTAssertTrue(ExternalAmpTCPController.shared.isDigitalSoundCheckDetected)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentTrackVolumeOffset, 0)
        XCTAssertEqual(ExternalAmpTCPController.shared.currentVolume, 50)
    }

    func testAllTenBrandProtocolsPowerCommandsAndBijectiveVolumeParsing() throws {
        XCTAssertEqual(ExternalAmpProfile.allCases.count, 10)

        // 1. Yamaha YNCA (:50000) — bijective 0.5 dB mapping (-80.0 dB .. 0.0 dB)
        let yamaha = ExternalAmpProfile.yamaha
        XCTAssertEqual(yamaha.defaultPort, 50000)
        XCTAssertEqual(yamaha.buildPowerCommand(on: true), "@MAIN:PWR=On\r\n")
        XCTAssertEqual(yamaha.buildPowerCommand(on: false), "@MAIN:PWR=Standby\r\n")
        XCTAssertEqual(yamaha.parseStatusToken("@MAIN:PWR=On").poweredOn, true)
        XCTAssertEqual(yamaha.parseStatusToken("@MAIN:PWR=Standby").poweredOn, false)
        XCTAssertEqual(yamaha.parseStatusToken("@MAIN:MUTE=On").muted, true)
        XCTAssertEqual(yamaha.parseStatusToken("@MAIN:MUTE=Off").muted, false)
        for pct in [0, 1, 25, 37, 50, 73, 100] {
            let cmd = yamaha.buildSetVolumeCommand(pct).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(yamaha.parseStatusToken(cmd).volume, pct, "Yamaha round-trip failed at \(pct)% (\(cmd))")
        }

        // 2. Onkyo / Integra / Pioneer eISCP (:60128) — 16-byte binary ISCP header + hex volume (0x00 .. 0x64)
        let onkyo = ExternalAmpProfile.onkyoPioneer
        XCTAssertEqual(onkyo.defaultPort, 60128)
        XCTAssertEqual(onkyo.buildPowerCommand(on: true), "!1PWR01\r")
        XCTAssertEqual(onkyo.buildPowerCommand(on: false), "!1PWR00\r")
        XCTAssertEqual(onkyo.buildSetVolumeCommand(42), "!1MVL2A\r")
        let framedPwr = try XCTUnwrap(onkyo.encodeWireData("!1PWR01\r"))
        let framedVol = try XCTUnwrap(onkyo.encodeWireData("!1MVL2A\r"))
        XCTAssertEqual(String(decoding: framedPwr.prefix(4), as: UTF8.self), "ISCP")
        XCTAssertGreaterThan(framedPwr.count, 16)

        // Concatenate two binary eISCP packets to verify 16-byte header stripping & token extraction
        var combinedStream = Data()
        combinedStream.append(framedPwr)
        combinedStream.append(framedVol)
        let decodedText = try XCTUnwrap(onkyo.decodeWireChunk(combinedStream))
        let tokens = decodedText.components(separatedBy: CharacterSet(charactersIn: "\r\n")).filter { !$0.isEmpty }
        XCTAssertEqual(tokens, ["!1PWR01", "!1MVL2A"])
        XCTAssertEqual(onkyo.parseStatusToken("!1PWR01").poweredOn, true)
        XCTAssertEqual(onkyo.parseStatusToken("!1PWR00").poweredOn, false)
        XCTAssertEqual(onkyo.parseStatusToken("!1MVL2A").volume, 42)
        XCTAssertEqual(onkyo.parseStatusToken("!1AMT01").muted, true)

        // 3. Anthem STR / AVM / MRX (:14999) — bijective 0.5 dB mapping (-90.0 dB .. 0.0 dB)
        let anthem = ExternalAmpProfile.anthem
        XCTAssertEqual(anthem.defaultPort, 14999)
        XCTAssertEqual(anthem.buildPowerCommand(on: true), "Z1POW1;")
        XCTAssertEqual(anthem.buildPowerCommand(on: false), "Z1POW0;")
        XCTAssertEqual(anthem.parseStatusToken("Z1POW1").poweredOn, true)
        XCTAssertEqual(anthem.parseStatusToken("Z1POW0").poweredOn, false)
        XCTAssertEqual(anthem.parseStatusToken("Z1MUT1").muted, true)
        for pct in [0, 1, 20, 45, 50, 77, 100] {
            let cmd = anthem.buildSetVolumeCommand(pct).trimmingCharacters(in: CharacterSet(charactersIn: ";"))
            XCTAssertEqual(anthem.parseStatusToken(cmd).volume, pct, "Anthem round-trip failed at \(pct)% (\(cmd))")
        }

        // 4. McIntosh MA / C-Series (:5002)
        let mcintosh = ExternalAmpProfile.mcintosh
        XCTAssertEqual(mcintosh.defaultPort, 5002)
        XCTAssertEqual(mcintosh.buildPowerCommand(on: true), "(PWR 1)\r")
        XCTAssertEqual(mcintosh.buildPowerCommand(on: false), "(PWR 0)\r")
        XCTAssertEqual(mcintosh.buildSetVolumeCommand(55), "(VOL 55)\r")
        XCTAssertEqual(mcintosh.parseStatusToken("(PWR 1)").poweredOn, true)
        XCTAssertEqual(mcintosh.parseStatusToken("(PWR 0)").poweredOn, false)
        XCTAssertEqual(mcintosh.parseStatusToken("(VOL 55)").volume, 55)
        XCTAssertEqual(mcintosh.parseStatusToken("(MUT 1)").muted, true)

        // 5. Cambridge Audio (:23) — 01=Power, 03=Mute, 04=Volume
        let cambridge = ExternalAmpProfile.cambridge
        XCTAssertEqual(cambridge.defaultPort, 23)
        XCTAssertEqual(cambridge.buildPowerCommand(on: true), "#01,01,1\r")
        XCTAssertEqual(cambridge.buildPowerCommand(on: false), "#01,01,0\r")
        XCTAssertEqual(cambridge.buildSetVolumeCommand(38), "#01,04,38\r")
        XCTAssertEqual(cambridge.parseStatusToken("#02,01,1").poweredOn, true)
        XCTAssertEqual(cambridge.parseStatusToken("#02,01,0").poweredOn, false)
        XCTAssertEqual(cambridge.parseStatusToken("#02,04,38").volume, 38)
        XCTAssertEqual(cambridge.parseStatusToken("#02,03,1").muted, true)

        // 6. Verify Power status parsing on existing 5 brands too
        XCTAssertEqual(ExternalAmpProfile.rotel.parseStatusToken("power=on").poweredOn, true)
        XCTAssertEqual(ExternalAmpProfile.rotel.parseStatusToken("power=standby").poweredOn, false)
        XCTAssertEqual(ExternalAmpProfile.denonMarantz.parseStatusToken("PWON").poweredOn, true)
        XCTAssertEqual(ExternalAmpProfile.denonMarantz.parseStatusToken("PWSTANDBY").poweredOn, false)
        XCTAssertEqual(ExternalAmpProfile.hegel.parseStatusToken("-p.1").poweredOn, true)
        XCTAssertEqual(ExternalAmpProfile.hegel.parseStatusToken("-p.0").poweredOn, false)
        XCTAssertEqual(ExternalAmpProfile.nad.parseStatusToken("Main.Power=On").poweredOn, true)
        XCTAssertEqual(ExternalAmpProfile.nad.parseStatusToken("Main.Power=Off").poweredOn, false)
        XCTAssertEqual(ExternalAmpProfile.lyngdorf.parseStatusToken("!PWRON").poweredOn, true)
        XCTAssertEqual(ExternalAmpProfile.lyngdorf.parseStatusToken("!PWROFF").poweredOn, false)
    }

    func testSmartAutoWakeOnPlayWarmupSpinnerAndPauseCancellation() async {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        let ctrl = ExternalAmpTCPController.shared
        ctrl.updateConfiguration(
            profile: .yamaha,
            host: "127.0.0.1",
            port: 59597,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ctrl.isAutoWakeOnPlayEnabled = true
        ctrl.powerOnDelaySeconds = 5
        ctrl.allowWarmupInTesting = true

        // Scenario A: Amplifier is in Standby -> playback initiation holds for warm-up, exposes spinner countdown, then wakes ON
        _ = ctrl.setPower(false, reason: "test-setup")
        XCTAssertEqual(ctrl.isPoweredOn, false)
        ctrl.customWarmupDurationOverrideForTesting = 0.35

        let warmupTask = Task<Bool, Never> {
            await ctrl.ensurePoweredOnBeforePlayback()
        }

        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(ctrl.isWarmingUp)
        XCTAssertGreaterThanOrEqual(ctrl.warmupRemainingSeconds, 1)

        let completedProceed = await warmupTask.value
        XCTAssertTrue(completedProceed)
        XCTAssertEqual(ctrl.isPoweredOn, true)
        XCTAssertFalse(ctrl.isWarmingUp)
        XCTAssertEqual(ctrl.warmupRemainingSeconds, 0)

        // Scenario B: User presses Pause/Stop during warm-up -> cancels wait immediately and returns false so Music.app never starts!
        _ = ctrl.setPower(false, reason: "test-setup-cancel")
        ctrl.customWarmupDurationOverrideForTesting = 3.0
        let cancelStart = Date()
        let cancellableTask = Task<Bool, Never> {
            await ctrl.ensurePoweredOnBeforePlayback()
        }
        try? await Task.sleep(nanoseconds: 70_000_000)
        XCTAssertTrue(ctrl.isWarmingUp)
        ctrl.cancelPendingWarmupWait()

        let cancelledProceed = await cancellableTask.value
        let elapsed = Date().timeIntervalSince(cancelStart)
        XCTAssertFalse(cancelledProceed)
        XCTAssertFalse(ctrl.isWarmingUp)
        XCTAssertLessThan(elapsed, 0.8)

        ctrl.allowWarmupInTesting = false
        ctrl.customWarmupDurationOverrideForTesting = nil
    }

    func testSmartAutoStandbyOnIdleAndPlaybackActivityReset() async {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        let savedUserPaused = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused }
        defer {
            PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused = savedUserPaused }
        }
        PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused = true }

        let ctrl = ExternalAmpTCPController.shared
        ctrl.updateConfiguration(
            profile: .anthem,
            host: "127.0.0.1",
            port: 59598,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ctrl.idleStandbySeconds = 300
        _ = ctrl.setPower(true, reason: "test-setup")
        ctrl.notifyPlaybackState(isPlaying: false)

        // 1. If playback resumes before idle timer expires, amplifier must remain ON
        ctrl.scheduleIdleStandbyTimerIfNeeded(resetStartTime: true, customTimeoutForTesting: 0.25)
        try? await Task.sleep(nanoseconds: 80_000_000)
        ctrl.notifyPlaybackState(isPlaying: true)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(ctrl.isPoweredOn, true)

        // 2. When paused/idle continuously past timeout, amplifier automatically enters Standby
        ctrl.notifyPlaybackState(isPlaying: false)
        ctrl.scheduleIdleStandbyTimerIfNeeded(resetStartTime: true, customTimeoutForTesting: 0.16)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(ctrl.isPoweredOn, false)
    }

    func testWebUIContainsAmpPowerStepButtonsAndBookletCreditsMatrix() {
        XCTAssertFalse(WebUIContent.indexHTML.contains("id=\"btn-amp-power\""))
        XCTAssertFalse(WebUIContent.indexHTML.contains("id=\"standby-btn-amp-power\""))
        XCTAssertFalse(WebUIContent.indexHTML.contains("id=\"player-amp-offline-banner\""))
        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"btn-vol-step-down\""))
        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"btn-vol-step-up\""))
        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"btn-signal-amp-power\""))
        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"btn-signal-amp-reconnect\""))
        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"signal-amp-status-pill\""))
        XCTAssertTrue(WebUIContent.appJS.contains("isExternalAmpVolumeInteractive"))
        XCTAssertTrue(WebUIContent.appJS.contains("step_volume"))
        XCTAssertTrue(WebUIContent.appJS.contains("set_amp_power"))
        XCTAssertTrue(WebUIContent.appJS.contains("booklet-credits-matrix-card"))
        XCTAssertTrue(WebUIContent.appJS.contains("booklet-credit-chip"))
        XCTAssertTrue(WebUIContent.appJS.contains("fallbackToSearchOnEmpty"))
        XCTAssertTrue(WebUIContent.styleCSS.contains(".booklet-credit-chip"))
        XCTAssertTrue(WebUIContent.styleCSS.contains(".player-loading-pill.is-amp-warmup"))
    }

    // MARK: - Reconnect Retry Engine (Waiting/Refused Recovery, Exponential Backoff, Poll Watchdog & Multi-Attempt Probe)

    func testExponentialBackoffScheduleAndJitterBounds() {
        let expected: [TimeInterval] = [1.0, 2.0, 3.5, 5.0, 8.0, 12.0, 15.0]
        for (idx, base) in expected.enumerated() {
            let exact = ExternalAmpTCPController.computeReconnectDelaySeconds(
                forAttempt: idx + 1,
                customSchedule: nil,
                addJitter: false
            )
            XCTAssertEqual(exact, base, accuracy: 1e-6)

            for _ in 0..<10 {
                let jittered = ExternalAmpTCPController.computeReconnectDelaySeconds(
                    forAttempt: idx + 1,
                    customSchedule: nil,
                    addJitter: true
                )
                XCTAssertGreaterThanOrEqual(jittered, base * 0.89)
                XCTAssertLessThanOrEqual(jittered, base * 1.11)
            }
        }
        // Attempts past schedule length clamp cleanly at 15.0 s ceiling
        let capped = ExternalAmpTCPController.computeReconnectDelaySeconds(
            forAttempt: 25,
            customSchedule: nil,
            addJitter: false
        )
        XCTAssertEqual(capped, 15.0, accuracy: 1e-6)
    }

    private final class MockLoopbackRotelServer: @unchecked Sendable {
        let port: UInt16
        private var listenFD: Int32 = -1
        private let lock = NSLock()
        private var clientFDs: Set<Int32> = []
        private var running = false
        var replyToCommands: Bool = true
        var dropWithRstImmediatelyOnAccept: Bool = false
        var reportedVolume: Int = 34
        private(set) var acceptedCount: Int = 0
        private(set) var receivedPayloads: [String] = []

        static func reserveEphemeralPort() -> UInt16 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { return 59615 }
            defer { Darwin.close(fd) }
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else { return 59615 }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            return UInt16(bigEndian: addr.sin_port)
        }

        init(port: UInt16) {
            self.port = port
        }

        @discardableResult
        func start() -> Bool {
            lock.lock()
            if running {
                lock.unlock()
                return true
            }
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                lock.unlock()
                return false
            }
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bindOK = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            guard bindOK, Darwin.listen(fd, 8) == 0 else {
                Darwin.close(fd)
                lock.unlock()
                return false
            }
            listenFD = fd
            running = true
            lock.unlock()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop(serverFD: fd)
            }
            return true
        }

        private func acceptLoop(serverFD: Int32) {
            while true {
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(serverFD, $0, &clen)
                    }
                }
                if cfd < 0 { break }
                var noSigPipe: Int32 = 1
                _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                let shouldDropRst = lock.withLock { () -> Bool in
                    guard running else {
                        Darwin.close(cfd)
                        return false
                    }
                    acceptedCount += 1
                    if dropWithRstImmediatelyOnAccept {
                        return true
                    }
                    clientFDs.insert(cfd)
                    return false
                }
                if shouldDropRst {
                    // Simulate Rotel lwIP single-client slot full: accept SYN-ACK, then send immediate TCP RST (ECONNRESET) 2ms later!
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.002) {
                        var rstLinger = Darwin.linger(l_onoff: 1, l_linger: 0)
                        _ = setsockopt(cfd, SOL_SOCKET, SO_LINGER, &rstLinger, socklen_t(MemoryLayout<Darwin.linger>.size))
                        Darwin.close(cfd)
                    }
                    continue
                }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.clientLoop(clientFD: cfd)
                }
            }
        }

        private func clientLoop(clientFD: Int32) {
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                if n <= 0 { break }
                let str = String(decoding: buf[0..<n], as: UTF8.self)
                let (shouldReply, volToReport): (Bool, Int) = lock.withLock {
                    receivedPayloads.append(str)
                    if let range = str.range(of: "vol_"),
                       let bang = str[range.upperBound...].firstIndex(of: "!"),
                       let parsed = Int(str[range.upperBound..<bang]) {
                        reportedVolume = parsed
                    }
                    return (replyToCommands, reportedVolume)
                }
                if shouldReply {
                    let resp = String(format: "power=on$volume=%02d$mute=off$", volToReport)
                    let bytes = Array(resp.utf8)
                    _ = bytes.withUnsafeBytes { raw in
                        Darwin.send(clientFD, raw.baseAddress!, raw.count, 0)
                    }
                }
            }
            let shouldClose = lock.withLock { clientFDs.remove(clientFD) != nil }
            if shouldClose {
                Darwin.close(clientFD)
            }
        }

        func dropAllClientsAndStopListener() {
            let (lfd, clients): (Int32, [Int32]) = lock.withLock {
                running = false
                let l = listenFD
                listenFD = -1
                let c = Array(clientFDs)
                clientFDs.removeAll()
                return (l, c)
            }
            if lfd >= 0 {
                Darwin.shutdown(lfd, SHUT_RDWR)
                Darwin.close(lfd)
            }
            for c in clients {
                Darwin.shutdown(c, SHUT_RDWR)
                Darwin.close(c)
            }
        }

        func snapshot() -> (accepted: Int, payloads: [String]) {
            lock.withLock { (acceptedCount, receivedPayloads) }
        }
    }

    func testAutomaticReconnectRetriesFromRefusedSocketPeerDropAndSilentWatchdog() async {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        let ctrl = ExternalAmpTCPController.shared
        let testPort = MockLoopbackRotelServer.reserveEphemeralPort()
        let mockServer = MockLoopbackRotelServer(port: testPort)
        defer {
            mockServer.dropAllClientsAndStopListener()
            ctrl.disconnectForAppTermination()
        }

        ctrl.lock.withLock {
            ctrl.customReconnectBackoffScheduleForTesting = [0.10, 0.14, 0.18]
            ctrl.connectAttemptTimeoutForTesting = 0.35
            ctrl.pollIntervalForTesting = 0.09
            ctrl.pollWatchdogTimeoutForTesting = 0.24
        }

        // 1. Start controller while amplifier port is REFUSED (NWConnection enters `.waiting(ECONNREFUSED)`)
        ctrl.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: testPort,
            maxVolumeCap: 85,
            isEnabled: true
        )
        ctrl.setVolume(38)

        // Wait briefly so at least 1 failed/waiting attempt schedules an active retry
        try? await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertFalse(ctrl.isConnected)
        XCTAssertGreaterThanOrEqual(ctrl.reconnectAttemptCount, 1, "NWConnection .waiting(ECONNREFUSED) must actively schedule reconnect retries")

        // 2. Amplifier comes online on the same LAN port -> controller must auto-connect and flush pending vol_38!
        XCTAssertTrue(mockServer.start())
        var connectedPhase1 = false
        for _ in 0..<30 {
            if ctrl.isConnected {
                connectedPhase1 = true
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertTrue(connectedPhase1, "Controller must automatically reconnect once amplifier TCP port opens")

        // Allow initial command & response exchange
        try? await Task.sleep(nanoseconds: 120_000_000)
        let snap1 = mockServer.snapshot()
        XCTAssertTrue(snap1.payloads.joined().contains("vol_38!"), "Pending volume command issued while offline must be delivered on reconnect")
        XCTAssertEqual(ctrl.reconnectAttemptCount, 0, "Inbound wire response from amplifier must reset retry counter to 0")
        XCTAssertFalse(ctrl.isReconnecting)

        // 3. Amplifier drops TCP connection (reboot/NIC reset) and comes back 120 ms later -> controller must auto-reconnect
        mockServer.dropAllClientsAndStopListener()
        try? await Task.sleep(nanoseconds: 130_000_000)
        XCTAssertFalse(ctrl.isConnected)
        XCTAssertTrue(mockServer.start())

        var connectedPhase2 = false
        for _ in 0..<30 {
            if ctrl.isConnected && mockServer.snapshot().accepted >= 2 {
                connectedPhase2 = true
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertTrue(connectedPhase2, "Controller must automatically reconnect after remote TCP peer disconnect")

        // 4. Silent half-open zombie socket (amplifier stops replying to polls without closing TCP) -> poll watchdog must tear down & reconnect!
        let acceptedBeforeSilence = mockServer.snapshot().accepted
        mockServer.replyToCommands = false
        try? await Task.sleep(nanoseconds: 340_000_000)
        mockServer.replyToCommands = true

        var recoveredFromZombie = false
        for _ in 0..<30 {
            if ctrl.isConnected && mockServer.snapshot().accepted > acceptedBeforeSilence {
                recoveredFromZombie = true
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertTrue(recoveredFromZombie, "Poll liveness watchdog must detect silent half-open TCP socket and reconnect automatically")
    }

    func testTestConnectionRetriesAutomaticallyWhenAmplifierWakesOnSecondAttempt() async {
        let probePort = MockLoopbackRotelServer.reserveEphemeralPort()
        let mockServer = MockLoopbackRotelServer(port: probePort)
        mockServer.reportedVolume = 44
        defer {
            mockServer.dropAllClientsAndStopListener()
        }

        // Open the TCP server 90 ms AFTER testConnection starts, so Attempt #1 hits ECONNREFUSED and Attempt #2 succeeds!
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.09) {
            _ = mockServer.start()
        }

        let exp = expectation(description: "testConnection succeeds on retry")
        final class ProbeResultBox: @unchecked Sendable {
            private let lock = NSLock()
            var ok: Bool = false
            var msg: String = ""
            func store(ok: Bool, msg: String) {
                lock.withLock {
                    self.ok = ok
                    self.msg = msg
                }
            }
            func load() -> (Bool, String) {
                lock.withLock { (ok, msg) }
            }
        }
        let resultBox = ProbeResultBox()
        ExternalAmpTCPController.shared.testConnection(
            profile: .rotel,
            host: "127.0.0.1",
            port: probePort,
            maxAttempts: 3,
            retryDelaySec: 0.14
        ) { ok, msg in
            resultBox.store(ok: ok, msg: msg)
            exp.fulfill()
        }

        await fulfillment(of: [exp], timeout: 4.0)
        let (probeOK, probeMsg) = resultBox.load()
        XCTAssertTrue(probeOK, "testConnection must succeed on retry when amplifier wakes after initial ECONNREFUSED (msg: \(probeMsg))")
        XCTAssertTrue(probeMsg.contains("44%"), "testConnection retry must parse amplifier volume response (got: \(probeMsg))")
    }

    func testSynAckImmediateRstStormDoesNotFlickerConnectedOrDropPendingCommandsAndExposesOfflineBanner() async {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        let ctrl = ExternalAmpTCPController.shared
        let rstPort = MockLoopbackRotelServer.reserveEphemeralPort()
        let mockServer = MockLoopbackRotelServer(port: rstPort)
        mockServer.dropWithRstImmediatelyOnAccept = true
        mockServer.reportedVolume = 25

        final class ConnectedFlickerTracker: @unchecked Sendable {
            private let lock = NSLock()
            var sawConnectedTrueWhileWedged = false
            func record(connected: Bool, isWedged: Bool) {
                lock.withLock {
                    if isWedged && connected {
                        sawConnectedTrueWhileWedged = true
                    }
                }
            }
        }
        let tracker = ConnectedFlickerTracker()
        let prevCallback = ctrl.onStateChanged
        defer {
            ctrl.onStateChanged = prevCallback
            mockServer.dropAllClientsAndStopListener()
            ctrl.lock.withLock {
                ctrl.connectionVerifyGraceForTesting = nil
            }
            ctrl.disconnectForAppTermination()
        }

        ctrl.lock.withLock {
            ctrl.customReconnectBackoffScheduleForTesting = [0.09, 0.12, 0.16]
            ctrl.connectAttemptTimeoutForTesting = 0.35
            ctrl.connectionVerifyGraceForTesting = 0.22
            ctrl.pollIntervalForTesting = 0.25
            ctrl.pollWatchdogTimeoutForTesting = 1.0
        }

        XCTAssertTrue(mockServer.start())
        ctrl.onStateChanged = { [weak mockServer] in
            let wedged = mockServer?.dropWithRstImmediatelyOnAccept ?? false
            tracker.record(connected: ExternalAmpTCPController.shared.isConnected, isWedged: wedged)
        }

        ctrl.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: rstPort,
            maxVolumeCap: 85,
            isEnabled: true
        )
        ctrl.setVolume(42)

        // Let 2+ SYN-ACK -> 2ms RST cycles occur while Rotel's single-client TCP slot is wedged
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertGreaterThanOrEqual(mockServer.snapshot().accepted, 2, "Server must have accepted and immediately RST multiple attempts")
        XCTAssertFalse(ctrl.isConnected, "Controller must remain disconnected during SYN-ACK -> immediate RST storm")
        XCTAssertFalse(tracker.sawConnectedTrueWhileWedged, "isConnected must NEVER flicker true during SYN-ACK -> immediate RST storm")
        XCTAssertGreaterThanOrEqual(ctrl.reconnectAttemptCount, 2)

        // Verify PlayerStatus pipeline overlay exposes offline banner telemetry for Web UI (#home-amp-offline-banner)
        var status = PlayerStatus(playerState: "paused", volume: 100)
        _ = PlayerStatusEngine.shared.applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: false)
        XCTAssertEqual(status.ampVolumeControlEnabled, true)
        XCTAssertEqual(status.ampConnected, false)
        XCTAssertEqual(status.ampEndpoint, "127.0.0.1:\(rstPort)")
        XCTAssertEqual(status.ampReconnecting, true)
        XCTAssertGreaterThanOrEqual(status.ampReconnectAttempt ?? 0, 2)
        XCTAssertNotNil(status.ampLastError)

        // Now Rotel's TCP slot frees up -> manual reconnectNow (or next timer) connects cleanly and delivers pending vol_42!
        mockServer.dropWithRstImmediatelyOnAccept = false
        ctrl.reconnectNow(reason: "unit-test-banner")

        var connectedAfterSlotFreed = false
        for _ in 0..<30 {
            if ctrl.isConnected {
                connectedAfterSlotFreed = true
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertTrue(connectedAfterSlotFreed, "Controller must connect as soon as single-client TCP slot stops sending RST")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(mockServer.snapshot().payloads.joined().contains("vol_42!"), "Pending vol_42! must survive prior SYN-ACK -> RST attempts and flush once verified")
        XCTAssertEqual(ctrl.currentVolume, 42, "Stale pre-flush status query must never overwrite pending user volume 42%")

        // Verify Web UI & Settings multi-line status wrapping wiring
        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"home-amp-offline-banner\""))
        XCTAssertTrue(WebUIContent.appJS.contains("reconnect_amp"))
        await MainActor.run {
            let settings = SettingsWindow.shared
            settings.refreshAmpStatusLabel()
            XCTAssertFalse(settings.extAmpStatusLabel.usesSingleLineMode, "Status captions in SettingsWindow must wrap onto multiple lines")
            XCTAssertEqual(settings.extAmpStatusLabel.maximumNumberOfLines, 0)
            XCTAssertTrue(settings.extAmpStatusLabel.stringValue.contains("\n"), "Multi-part amplifier status must split onto multiple lines")
            XCTAssertFalse(settings.dspStatusLabel.usesSingleLineMode)
            XCTAssertEqual(settings.dspStatusLabel.maximumNumberOfLines, 0)
        }
    }

    func testRotelCorruptedOrDbTokensNeverConcatenateToMaxVolumeAndSpikeGuardBlocksSingleFrameJump() {
        let rotel = ExternalAmpProfile.rotel
        // Corrupted / missing-delimiter / dB tokens must NEVER strip non-digits and concatenate into max volume (96)!
        XCTAssertNil(rotel.parseStatusToken("volume=08freq=48k").volume)
        XCTAssertNil(rotel.parseStatusToken("volume=08source=usb2.0").volume)
        XCTAssertNil(rotel.parseStatusToken("volume=-65.5dB").volume)
        XCTAssertNil(rotel.parseStatusToken("vol=12mute=0").volume)
        XCTAssertNil(ExternalAmpProfile.hegel.parseStatusToken("-v.12err9").volume)
        XCTAssertNil(ExternalAmpProfile.mcintosh.parseStatusToken("(VOL 15X9)").volume)
        XCTAssertNil(ExternalAmpProfile.cambridge.parseStatusToken("#02,04,08err9").volume)

        // Valid clean Rotel volume tokens (including leading zero and semicolon delimiter) still parse accurately
        XCTAssertEqual(rotel.parseStatusToken("volume=08").volume, 8)
        XCTAssertEqual(rotel.parseStatusToken("vol=45").volume, 45)
        XCTAssertEqual(rotel.parseStatusToken("volume=min").volume, 0)
        XCTAssertEqual(rotel.parseStatusToken("volume=max").volume, 96)

        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        let ctrl = ExternalAmpTCPController.shared
        ctrl.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: 59599,
            maxVolumeCap: 80,
            isEnabled: true
        )
        ctrl.isSoundCheckEnabled = false
        ctrl.resetSyncStateForTesting(baseVolume: 8, lastPersistedAmpVolume: 8)

        // Semicolon-delimited status frame syncs cleanly at quiet listening volume (8)
        ctrl.processIncomingChunkForTesting("power=on;volume=08;mute=off;")
        XCTAssertEqual(ctrl.currentVolume, 8)
        XCTAssertEqual(ctrl.baseListeningVolume, 8)

        // Single uncommanded spike token (`volume=80$`) must be HELD by spike guard and NEVER jump `baseListeningVolume` to 80!
        ctrl.processIncomingChunkForTesting("volume=80$")
        XCTAssertEqual(ctrl.currentVolume, 8, "Single unconfirmed +72 step volume spike must be blocked")
        XCTAssertEqual(ctrl.baseListeningVolume, 8)

        // Verification query replies with real hardware volume (`volume=08$`), clearing the false spike candidate
        ctrl.processIncomingChunkForTesting("volume=08$")
        XCTAssertEqual(ctrl.currentVolume, 8)
        XCTAssertEqual(ctrl.baseListeningVolume, 8)

        // Genuine sustained preset jump confirmed by two consecutive identical tokens (`volume=55$volume=55$`) IS accepted
        ctrl.processIncomingChunkForTesting("volume=55$")
        XCTAssertEqual(ctrl.currentVolume, 8)
        ctrl.processIncomingChunkForTesting("volume=55$")
        XCTAssertEqual(ctrl.currentVolume, 55)
        XCTAssertEqual(ctrl.baseListeningVolume, 55)
    }

    func testOngoingPlaybackStatusPollsDoNotSpamFastReconnectOrTearDownHealthySocketOnSettingsSave() async {
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        let ctrl = ExternalAmpTCPController.shared
        let port = MockLoopbackRotelServer.reserveEphemeralPort()
        let mockServer = MockLoopbackRotelServer(port: port)
        mockServer.reportedVolume = 12
        defer {
            mockServer.dropAllClientsAndStopListener()
            ctrl.disconnectForAppTermination()
        }

        XCTAssertTrue(mockServer.start())
        ctrl.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: port,
            maxVolumeCap: 80,
            isEnabled: true
        )

        var connected = false
        for _ in 0..<30 {
            if ctrl.isConnected {
                connected = true
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertTrue(connected)
        let acceptedInitial = mockServer.snapshot().accepted
        XCTAssertEqual(acceptedInitial, 1)

        // 1. Saving Settings with unchanged host/port/profile (e.g. adjusting maxVolumeCap) must NOT tear down the live TCP socket
        ctrl.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: port,
            maxVolumeCap: 75,
            isEnabled: true
        )
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(ctrl.isConnected)
        XCTAssertEqual(mockServer.snapshot().accepted, 1, "No-op endpoint updateConfiguration must preserve active TCP connection")

        // 2. While playback is ALREADY active (`isPlaying: true`), a peer disconnect must honor its backoff delay
        // rather than having routine 1s `notifyPlaybackState(isPlaying: true)` status polls trigger instant 0 ms reconnect storms!
        ctrl.notifyPlaybackState(isPlaying: true)
        ctrl.lock.withLock {
            ctrl.customReconnectBackoffScheduleForTesting = [2.5]
        }
        mockServer.dropAllClientsAndStopListener()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(ctrl.isConnected)
        XCTAssertTrue(ctrl.isReconnecting)

        // Re-open listener and simulate 3 periodic `PlayerStatusEngine` polls calling `notifyPlaybackState(isPlaying: true)` during the 2.5s backoff
        XCTAssertTrue(mockServer.start())
        let acceptedBeforePolls = mockServer.snapshot().accepted
        ctrl.notifyPlaybackState(isPlaying: true)
        ctrl.notifyPlaybackState(isPlaying: true)
        ctrl.notifyPlaybackState(isPlaying: true)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(
            mockServer.snapshot().accepted,
            acceptedBeforePolls,
            "Periodic notifyPlaybackState(isPlaying: true) polls during ongoing playback must not bypass reconnect backoff"
        )
    }

    func testDigitalSoundCheckEvaluationNeverFalseTriggersOnQuietRockIntros() {
        // 1. Authoritative Music.app `optimizeSongVolume == false` (or Stereo Master Enforcement ON):
        // quiet 2s acoustic/piano intro of a loud -10.45 dB rock track (`Wonder`, `Californication`, `Renegades`)
        // must NEVER trigger `digitalSC=1` (+3..+4 volume jump)!
        XCTAssertFalse(
            SpectralIntegrityAnalyzer.evaluateDigitalSoundCheckActive(
                musicAppSoundCheckPreference: false,
                hasFinalizedMeta: true,
                cachedMetaGain: -10.45,
                isVolumeLockedTo100: true,
                isDucked: false,
                gatedBlockCount: 20,
                measuredLufsDb: -22.4,
                peakSnapDb: -11.2
            )
        )
        XCTAssertFalse(
            SpectralIntegrityAnalyzer.evaluateDigitalSoundCheckActive(
                musicAppSoundCheckPreference: false,
                hasFinalizedMeta: true,
                cachedMetaGain: -8.33,
                isVolumeLockedTo100: true,
                isDucked: false,
                gatedBlockCount: 80,
                measuredLufsDb: -17.0,
                peakSnapDb: -8.0
            )
        )

        // 2. Authoritative Music.app `optimizeSongVolume == true`: double-attenuation guard DOES engage cleanly
        XCTAssertTrue(
            SpectralIntegrityAnalyzer.evaluateDigitalSoundCheckActive(
                musicAppSoundCheckPreference: true,
                hasFinalizedMeta: true,
                cachedMetaGain: -9.50,
                isVolumeLockedTo100: true,
                isDucked: false,
                gatedBlockCount: 20,
                measuredLufsDb: -16.8,
                peakSnapDb: -9.2
            )
        )

        // 3. Fallback when `optimizeSongVolume` plist key is nil: early 2s quiet intro (`count = 20`) or quiet -24 LUFS intro never triggers
        XCTAssertFalse(
            SpectralIntegrityAnalyzer.evaluateDigitalSoundCheckActive(
                musicAppSoundCheckPreference: nil,
                hasFinalizedMeta: true,
                cachedMetaGain: -10.45,
                isVolumeLockedTo100: true,
                isDucked: false,
                gatedBlockCount: 20,
                measuredLufsDb: -18.0,
                peakSnapDb: -10.0
            )
        )
        XCTAssertFalse(
            SpectralIntegrityAnalyzer.evaluateDigitalSoundCheckActive(
                musicAppSoundCheckPreference: nil,
                hasFinalizedMeta: true,
                cachedMetaGain: -10.45,
                isVolumeLockedTo100: true,
                isDucked: false,
                gatedBlockCount: 80,
                measuredLufsDb: -24.0,
                peakSnapDb: -12.0
            )
        )
    }
}
