//
//  CoverageGapClosureBridgeCloudTests.swift
//  AMRMacTests
//
//  Targeted gap-closure unit tests for Bridge, QueueManager (+Advance/+TrackMatching/+Monitoring/+Playback/+Mutation),
//  PlaybackStateStore+StagedTracks, PlaybackRouter (+AlbumsAndCards/+Cloud/+CloudSync/+Prestaging/+SearchResults),
//  PlaybackTransportController+ShuffleRepeat, AppleSoundCheckService (+ResolutionAndCloud), ArtworkService/SafeArtworkFetcher,
//  ArtworkDiskCache/MotionArtworkDiskCache/ArtworkUrlDiskCache LRU, MusicAppLifecycleManager, MusicKitManager, and CloudSettingsSyncService.
//

import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ScriptingBridge
import XCTest
@testable import AMRMac

private final class GapBridgeURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data, [String: String]?))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (code, data, headers) = Self.handler?(request) ?? (200, Data("{}".utf8), nil)
        let url = request.url ?? URL(string: "https://api.music.apple.com")!
        let resp = HTTPURLResponse(
            url: url,
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: headers ?? ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@objc private final class GapMockMusicApp: NSObject, MusicApplicationProtocol {
    var playerState: MusicEPlS = .playing
    var playerPosition: Double = 236.8
    var soundVolume: Int = 90
    var shuffleEnabled: Bool = false
    var songRepeat: MusicERpt = .off
    var refuseRepeatOne = false
    var EQEnabled: Bool = false
    var currentTrack: SBObject? = nil
    var currentPlaylist: SBObject? = nil

    var playPauseCalls = 0
    var previousTrackCalls = 0
    var stopCalls = 0

    func playlists() -> SBElementArray { SBElementArray() }
    func tracks() -> SBElementArray { SBElementArray() }
    func playpause() { playPauseCalls += 1 }
    func playOnce(_ once: Bool) { playerState = .playing }
    func pause() { playerState = .paused }
    func stop() { stopCalls += 1; playerState = .stopped }
    func nextTrack() {}
    func previousTrack() { previousTrackCalls += 1 }
    func backTrack() {}
}

final class CoverageGapClosureBridgeCloudTests: XCTestCase {

    private var savedMKSession: URLSession!
    private var savedCatalogSession: URLSession!
    private var savedSoundCheckSession: URLSession!
    private var savedUrlOpener: ((URL) -> Bool)?

    override func setUp() {
        super.setUp()
        savedMKSession = MusicKitManager.shared.session
        savedCatalogSession = CloudCatalogService.shared.session
        savedSoundCheckSession = AppleSoundCheckService.shared.urlSession
        savedUrlOpener = PlaybackRouter.shared.urlOpener
        MusicAppLifecycleManager.shared.resetForTesting(state: .running, clearTimestamps: true)
    }

    override func tearDown() {
        QueueManager.shared.stopQueueMonitoring()
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
        PlaybackRouter.shared.urlOpener = savedUrlOpener
        PlaybackRouter.clearDirectSeedMismatchesForTesting()
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = nil
        MusicAppProvider.shared.mockMusicAppForTesting = nil
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = nil
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = nil
        SystemMusicPlayerBridge.shared.configureMockSystemPlayerForTesting(player: nil, descriptorClass: nil, waitBudgetSeconds: nil)
        ArtworkService.shared.safeArtworkFetcher.mockFetchHandlerForTesting = nil
        MusicKitManager.shared.session = savedMKSession
        CloudCatalogService.shared.session = savedCatalogSession
        AppleSoundCheckService.shared.urlSession = savedSoundCheckSession
        MusicKitManager.shared.clearUnstageableCatalogIdsForTesting()
        MusicKitManager.directInspectionCacheLock.withLock {
            MusicKitManager.directInspectionCache.removeAll()
        }
        GapBridgeURLProtocol.handler = nil
        MusicAppLifecycleManager.shared.stopWatchdog()
        MusicAppLifecycleManager.shared.resetForTesting(state: .running, clearTimestamps: true)
        MusicAppLifecycleManager.shared.probeHandler = nil
        MusicAppLifecycleManager.shared.processChecker = nil
        MusicAppLifecycleManager.shared.processLauncher = nil
        MusicAppLifecycleManager.shared.processTerminator = nil
        PlaybackStateStore.shared.resetPlaybackState()
        PlaybackStateStore.shared.invalidateStatusCache()
        PlaybackStateStore.shared.invalidateQueueCache()
        super.tearDown()
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [GapBridgeURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func jsonBytes(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
    }

    // MARK: - 1. QueueManager (+Advance, +TrackMatching, +Monitoring, +Playback, +Mutation) & PlaybackStateStore+StagedTracks

    func testQueueAdvanceRepeatOneStopAfterCurrentTrackMatchingAndStagedCleanup() async {
        let mockApp = GapMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackRouter.shared.urlOpener = { _ in true }

        let mockSession = makeMockSession()
        MusicKitManager.shared.session = mockSession
        CloudCatalogService.shared.session = mockSession
        let origToken = MusicKitManager.shared.getUserToken()
        let testKey = P256.Signing.PrivateKey()
        MusicKitManager.shared.setPrivateKeyForTesting(testKey)
        MusicKitManager.shared.setUserToken("gap-bridge-token")
        defer {
            if let origToken, !origToken.isEmpty {
                MusicKitManager.shared.setUserToken(origToken)
            } else {
                MusicKitManager.shared.clearUserToken()
            }
        }

        GapBridgeURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/songs/") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "1640000112",
                        "type": "songs",
                        "attributes": [
                            "name": "Prove",
                            "artistName": "ONE OK ROCK",
                            "albumName": "Luxury Disease",
                            "durationInMillis": 238_000.0,
                            "isrc": "JPAM02200112",
                            "audioTraits": ["hi-res-lossless"]
                        ],
                        "relationships": ["station": ["data": ["id": "ra.1640000112"]]]
                    ]]
                ]), nil)
            }
            if path.hasSuffix("/search") {
                return (200, self.jsonBytes([
                    "results": [
                        "songs": [
                            "data": [[
                                "id": "1640000112",
                                "type": "songs",
                                "attributes": [
                                    "name": "Prove",
                                    "artistName": "ONE OK ROCK",
                                    "albumName": "Luxury Disease",
                                    "durationInMillis": 238_000.0,
                                    "url": "https://music.apple.com/ru/album/1640000111?i=1640000112"
                                ]
                            ]]
                        ]
                    ]
                ]), nil)
            }
            return (200, self.jsonBytes(["data": []]), nil)
        }

        let sep = "||AMR||"
        nonisolated(unsafe) var simState = "playing"
        nonisolated(unsafe) var simPos = 236.9
        nonisolated(unsafe) var simDur = 238.0
        nonisolated(unsafe) var simName = "Prove"
        nonisolated(unsafe) var simArtist = "ONE OK ROCK"
        nonisolated(unsafe) var simPl = "Rock Reference"
        nonisolated(unsafe) var simHasLoc = "true"

        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("OK:") {
                return NSAppleEventDescriptor(string: "OK:2:999")
            }
            if script.contains("cutoffDate") {
                let outer = NSAppleEventDescriptor.list()
                let row = NSAppleEventDescriptor.list()
                row.insert(NSAppleEventDescriptor(int32: 801), at: 1)
                row.insert(NSAppleEventDescriptor(string: "Ephemeral Staging Song"), at: 2)
                row.insert(NSAppleEventDescriptor(string: "Staging Artist"), at: 3)
                row.insert(NSAppleEventDescriptor(string: "Staging Album"), at: 4)
                row.insert(NSAppleEventDescriptor(double: 238.0), at: 5)
                outer.insert(row, at: 1)
                return outer
            }
            if script.contains("return pState & sep & pPos & sep & curDbId & sep & curName") {
                return NSAppleEventDescriptor(string: "\(simState)\(sep)\(simPos)\(sep)101\(sep)\(simName)")
            }
            if script.contains("pState & sep & pPos & sep & pVol") {
                let fields = [
                    simState, "\(simPos)", "90", "\(simDur)",
                    simName, simArtist, "Luxury Disease", "101",
                    "false", "one", simHasLoc, simPl,
                    "Аудиофайл Apple Lossless", "1411", "48000", "true", "AABB1122"
                ]
                return NSAppleEventDescriptor(string: fields.joined(separator: sep))
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        // 1a. Radio Repeat-One duration resolution + near-EOF seek rewind
        let pinned = TrackInfo(id: "radio_pinned", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238.0)
        simPl = "Apple Music Radio"
        simHasLoc = "false"
        simDur = 238.0
        simPos = 237.2
        mockApp.playerPosition = 237.2
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
            PlaybackStateStore.shared.isRadioPlayback = true
            PlaybackStateStore.shared.activeStationName = "ONE OK ROCK Station"
            PlaybackStateStore.shared.repeatMode = "one"
            PlaybackStateStore.shared.repeatOnePinnedTrack = pinned
            PlaybackStateStore.shared.lastRepeatOneRewindTime = .distantPast
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        QueueManager.shared.checkAndAutoAdvanceCloudQueue()

        // Radio Repeat-One with duration == 0 triggers resolveRadioPinnedTrackDurationIfNeeded
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.repeatOnePinnedTrack = TrackInfo(id: "radio_0", name: "Prove", artist: "ONE OK ROCK", duration: 0)
            PlaybackStateStore.shared.resolvingRadioDurationTrackKey = nil
        }
        QueueManager.shared.resolveRadioPinnedTrackDurationIfNeeded(name: "Prove", artist: "ONE OK ROCK")
        try? await Task.sleep(nanoseconds: 60_000_000)

        // 1b. Native playlist Repeat-One: pre-buffered unexpected jump -> steps back via previousTrack()
        simPl = "Rock Reference"
        simHasLoc = "true"
        simName = "Mad World"
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.activeStationName = nil
            PlaybackStateStore.shared.repeatMode = "one"
            PlaybackStateStore.shared.repeatOnePinnedTrack = pinned
            PlaybackStateStore.shared.lastRepeatOneRewindTime = .distantPast
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        QueueManager.shared.enforceRadioRepeatOneLocked(triggerTrackName: "Mad World", triggerArtistName: "ONE OK ROCK")
        XCTAssertGreaterThanOrEqual(mockApp.previousTrackCalls, 1)

        // Native playlist Repeat-One: stopped at EOF -> restarts pinned track
        simState = "stopped"
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastRepeatOneRewindTime = .distantPast
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        QueueManager.shared.enforceRadioRepeatOneLocked()

        // 1c. Native Stop-After-Current: EOF stopped + track transition both trigger completeStopAfterCurrentTrack
        simState = "stopped"
        simName = "Prove"
        simPos = 0.0
        mockApp.playerPosition = 0.0
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.repeatMode = "off"
            PlaybackStateStore.shared.stopAfterCurrentTrack = true
            PlaybackStateStore.shared.stopAfterCurrentPinnedTrack = pinned
            PlaybackStateStore.shared.lastSkipTime = .distantPast
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        QueueManager.shared.enforceNativeStopAfterCurrentLocked()
        XCTAssertFalse(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.stopAfterCurrentTrack })

        // Native Stop-After-Current via track transition
        simState = "playing"
        simName = "Vandalize"
        simPos = 1.0
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.stopAfterCurrentTrack = true
            PlaybackStateStore.shared.stopAfterCurrentPinnedTrack = pinned
            PlaybackStateStore.shared.lastSkipTime = .distantPast
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        QueueManager.shared.enforceNativeStopAfterCurrentLocked(triggerTrackName: "Vandalize", triggerArtistName: "ONE OK ROCK")
        XCTAssertFalse(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.stopAfterCurrentTrack })

        // 1d. Custom queue advance branches: Repeat-One, Repeat-All wraparound, Stop-After-Current, End-of-Queue
        let qt1 = TrackInfo(id: "101", numericId: 101, name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238, isLocal: true)
        let qt2 = TrackInfo(id: "102", numericId: 102, name: "Mad World", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 182, isLocal: true)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [qt1, qt2]
            PlaybackStateStore.shared.activeCustomQueueIndex = 1
            PlaybackStateStore.shared.repeatMode = "all"
            PlaybackStateStore.shared.stopAfterCurrentTrack = false
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = false
        }
        QueueManager.shared.advanceOrEndCustomQueueUnlocked(reason: "test-wrap-all")
        XCTAssertEqual(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex }, 0)

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.repeatMode = "one"
            PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = false
        }
        QueueManager.shared.advanceOrEndCustomQueueUnlocked(reason: "test-repeat-one")

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.repeatMode = "off"
            PlaybackStateStore.shared.stopAfterCurrentTrack = true
            PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = false
        }
        QueueManager.shared.advanceOrEndCustomQueueUnlocked(reason: "test-custom-stop-after")

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [qt1]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            PlaybackStateStore.shared.repeatMode = "off"
            PlaybackStateStore.shared.stopAfterCurrentTrack = false
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = false
        }
        QueueManager.shared.advanceOrEndCustomQueueUnlocked(reason: "test-eof")

        // 1e. computePlaybackQueue in Radio mode and Empty mode
        simState = "stopped"
        simName = ""
        simPl = ""
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.playbackGeneration &+= 1
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
        }
        try? await Task.sleep(nanoseconds: 90_000_000)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
            PlaybackStateStore.shared.currentOriginalPlaylistName = nil
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.playbackQueueCache = nil
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        let emptyQ = await QueueManager.shared.getPlaybackQueue()
        XCTAssertEqual(emptyQ.totalTracks, 0)

        simState = "playing"
        simName = "Prove"
        simPl = "Apple Music Radio"
        simHasLoc = "false"
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isRadioPlayback = true
            PlaybackStateStore.shared.activeStationName = "ONE OK ROCK Radio"
            PlaybackStateStore.shared.playbackQueueCache = nil
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        let radioQ = await QueueManager.shared.getPlaybackQueue()
        XCTAssertEqual(radioQ.totalTracks, 1)

        // 1f. TrackMatching helpers + persistConfirmedAlternateSeedIfNeeded + PlaybackRouter directSeedMismatch
        let altExpected = TrackInfo(id: "1640000112", name: "名前を呼ぶよ", artist: "SUPER BEAVER", album: "Tokyo", duration: 240, catalogId: "1649999888")
        QueueManager.shared.persistConfirmedAlternateSeedIfNeeded(expected: altExpected, confirmedName: "Namae wo Yobuyo", confirmedArtist: "SUPER BEAVER")
        XCTAssertEqual(MusicKitManager.shared.preferredAlternateCatalogSong(for: "1640000112")?.id, "1649999888")

        PlaybackRouter.markDirectSeedMismatch(catalogId: "1640000999")
        XCTAssertTrue(PlaybackRouter.hasDirectSeedMismatch(catalogId: "1640000999"))
        PlaybackRouter.clearDirectSeedMismatchesForTesting()
        XCTAssertFalse(PlaybackRouter.hasDirectSeedMismatch(catalogId: "1640000999"))

        // Warm cached variant recovery in tryRecoverMismatchedCloudSeedIfNeeded (with urlOpener == nil)
        PlaybackRouter.shared.urlOpener = nil
        MusicKitManager.shared.appendCachedTitleVariant(catalogId: "1649999888", name: "Namae wo Yobuyo", artist: "SUPER BEAVER")
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [altExpected]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.activeTrackTitleVariants = []
        }
        let recoveredWarm = QueueManager.shared.tryRecoverMismatchedCloudSeedIfNeeded(
            expected: altExpected,
            activeIdx: 0,
            candidateName: "Namae wo Yobuyo",
            candidateArtist: "SUPER BEAVER"
        )
        XCTAssertTrue(recoveredWarm)
        PlaybackRouter.shared.urlOpener = { _ in true }

        // 1g. PlaybackStateStore+StagedTracks script builder, parser, cleanup & MusicKitManager harvestPendingStaged
        let cleanupScript = PlaybackStateStore.buildVerifiedStagedCleanupAppleScript(
            idList: "801, 802",
            clearEntireAMRQueue: true,
            wipeStagedBufferPlaylist: true,
            timeoutSeconds: 2.0
        )
        XCTAssertTrue(cleanupScript.contains("801, 802"))
        let parsedRem = PlaybackStateStore.parseVerifiedRemainingIds(from: "OK:2:999,1000")
        XCTAssertEqual(parsedRem?.deletedFromLibrary, 2)
        XCTAssertEqual(parsedRem?.remaining.count, 2)
        XCTAssertEqual(PlaybackStateStore.parseVerifiedRemainingIds(from: "OK:1:")?.remaining.isEmpty, true)
        XCTAssertNil(PlaybackStateStore.parseVerifiedRemainingIds(from: "NOT_READY"))

        PlaybackStateStore.shared.recordPendingStagedCatalogTrack(catalogId: "1640099801", name: "Ephemeral Staging Song", artist: "Staging Artist", album: "Staging Album")
        let harvestedSet = MusicKitManager.shared.harvestPendingStagedCatalogTracksInMusicAppSync()
        XCTAssertTrue(harvestedSet.contains(801))

        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = true
        PlaybackStateStore.shared.cleanupStagedTemporaryTracks(keepingActiveQueue: false)
        PlaybackStateStore.shared.registerStagedTemporaryTrack(dbId: 802)
        PlaybackStateStore.shared.cleanupStagedTemporaryTracksSyncOnTerminate()
    }

    // MARK: - 2. PlaybackRouter (+AlbumsAndCards, +Prestaging, +Cloud, +CloudSync, +SearchResults) & Transport

    func testPlaybackRouterAlbumsHeroCardsPrestagingCloudSearchAndTransportExtensions() async {
        let mockApp = GapMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackRouter.shared.urlOpener = { _ in true }

        let mockSession = makeMockSession()
        MusicKitManager.shared.session = mockSession
        CloudCatalogService.shared.session = mockSession
        let origToken = MusicKitManager.shared.getUserToken()
        let testKey = P256.Signing.PrivateKey()
        MusicKitManager.shared.setPrivateKeyForTesting(testKey)
        MusicKitManager.shared.setUserToken("router-gap-token")
        defer {
            if let origToken, !origToken.isEmpty {
                MusicKitManager.shared.setUserToken(origToken)
            } else {
                MusicKitManager.shared.clearUserToken()
            }
        }

        GapBridgeURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/v1/me/stations/personal" {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "ra.u-kirill",
                        "type": "stations",
                        "attributes": ["name": "Моя станция", "url": "https://music.apple.com/ru/station/personal/ra.u-kirill"]
                    ]]
                ]), nil)
            }
            if path == "/v1/me/recommendations" {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "rec-1",
                        "attributes": ["title": ["stringForDisplay": "Для вас"]],
                        "relationships": [
                            "contents": [
                                "data": [[
                                    "id": "pl.pm-chill1",
                                    "type": "playlists",
                                    "attributes": ["name": "Чилл-микс", "url": "https://music.apple.com/playlist/pl.pm-chill1"]
                                ]]
                            ]
                        ]
                    ]]
                ]), nil)
            }
            if path.contains("/playlists/") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "1640000112",
                        "type": "songs",
                        "attributes": [
                            "name": "Prove",
                            "artistName": "ONE OK ROCK",
                            "albumName": "Luxury Disease",
                            "durationInMillis": 238_000.0,
                            "url": "https://music.apple.com/ru/album/1640000111?i=1640000112"
                        ]
                    ]]
                ]), nil)
            }
            if path.contains("/albums/") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "1640000111",
                        "type": "albums",
                        "attributes": ["name": "Luxury Disease", "artistName": "ONE OK ROCK", "trackCount": 2],
                        "relationships": [
                            "tracks": [
                                "data": [
                                    [
                                        "id": "1640000112",
                                        "type": "songs",
                                        "attributes": ["name": "Prove", "artistName": "ONE OK ROCK", "albumName": "Luxury Disease", "durationInMillis": 238_000.0]
                                    ],
                                    [
                                        "id": "1640000113",
                                        "type": "songs",
                                        "attributes": ["name": "Mad World", "artistName": "ONE OK ROCK", "albumName": "Luxury Disease", "durationInMillis": 182_000.0]
                                    ]
                                ]
                            ]
                        ]
                    ]]
                ]), nil)
            }
            if path.contains("/songs/") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "1640000112",
                        "type": "songs",
                        "attributes": [
                            "name": "Prove",
                            "artistName": "ONE OK ROCK",
                            "albumName": "Luxury Disease",
                            "durationInMillis": 238_000.0,
                            "isrc": "JPAM02200112",
                            "audioTraits": ["hi-res-lossless"]
                        ]
                    ]]
                ]), nil)
            }
            if path.hasSuffix("/search") {
                return (200, self.jsonBytes([
                    "results": [
                        "songs": [
                            "data": [[
                                "id": "1640000112",
                                "type": "songs",
                                "attributes": [
                                    "name": "Prove",
                                    "artistName": "ONE OK ROCK",
                                    "albumName": "Luxury Disease",
                                    "durationInMillis": 238_000.0,
                                    "url": "https://music.apple.com/ru/album/1640000111?i=1640000112"
                                ]
                            ]]
                        ]
                    ]
                ]), nil)
            }
            return (200, self.jsonBytes(["data": []]), nil)
        }

        let sep = "||AMR||"
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("ok\(sep)") || script.contains("set ct to current track") && script.contains("ok") {
                return NSAppleEventDescriptor(string: "ok\(sep)Prove")
            }
            if script.contains("playing\(sep)") {
                return NSAppleEventDescriptor(string: "playing\(sep)Prove\(sep)ONE OK ROCK")
            }
            if script.contains("lib_file") {
                return NSAppleEventDescriptor(string: "lib_file||AMR||101||AMR||Prove||AMR||ONE OK ROCK||AMR||Luxury Disease")
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        // 2a. playTrackByDatabaseIdViaAMRQueue, syncCurrentTrackToAMRQueue, isExpectedCloudTrackAlreadyPlayingInMusicApp
        let gen = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.playbackGeneration }
        XCTAssertTrue(PlaybackRouter.shared.playTrackByDatabaseIdViaAMRQueue(101, generation: gen))
        XCTAssertFalse(PlaybackRouter.shared.playTrackByDatabaseIdViaAMRQueue(101, generation: gen &+ 99))
        XCTAssertTrue(PlaybackRouter.shared.syncCurrentTrackToAMRQueue(clearQueue: true))

        PlaybackRouter.shared.urlOpener = nil
        XCTAssertTrue(PlaybackRouter.shared.isExpectedCloudTrackAlreadyPlayingInMusicApp(name: "Prove", artist: "ONE OK ROCK"))
        PlaybackRouter.shared.urlOpener = { _ in true }

        // 2b. playAlbum (catalog ID & library source), playHeroCard (personal station, playlist card, album card), searchAndPlayDetailed
        let albOk = await MusicBridge.shared.playAlbum(id: "1640000111", name: "Luxury Disease", artist: "ONE OK ROCK", startIndex: 0, shuffle: false, source: "cloud")
        XCTAssertTrue(albOk)

        let heroStationOk = await MusicBridge.shared.playHeroCard(index: 0, name: "Моя станция", artist: "Apple Music", cardId: "ra.u-personal", url: "", type: "station")
        XCTAssertTrue(heroStationOk)

        let heroPlaylistOk = await MusicBridge.shared.playHeroCard(index: 1, name: "Чилл-микс", artist: "Apple Music", cardId: "pl.pm-chill1", url: "", type: "playlist")
        XCTAssertTrue(heroPlaylistOk)

        let heroAlbumOk = await MusicBridge.shared.playHeroCard(index: 2, name: "Luxury Disease", artist: "ONE OK ROCK", cardId: "1640000111", url: "", type: "album")
        XCTAssertTrue(heroAlbumOk)

        let searchPlayRes = await MusicBridge.shared.searchAndPlayDetailed(query: "ONE OK ROCK")
        XCTAssertTrue(searchPlayRes.success)

        // 2c. fetchAndAppendNextSearchResults, fetchAndAppendNextCuratorResults, prewarm & prestage
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeSearchQuery = "ONE OK ROCK"
            PlaybackStateStore.shared.activeCuratorPrompt = "Audiophile Rock"
        }
        await PlaybackRouter.shared.fetchAndAppendNextSearchResults(query: "ONE OK ROCK")
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.activeCuratorPrompt = "Audiophile Rock"
        }
        await PlaybackRouter.shared.fetchAndAppendNextCuratorResults(prompt: "Audiophile Rock")

        let cloudPreviewTrack = TrackInfo(
            id: "1640000112",
            numericId: nil,
            name: "Prove",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            duration: 0,
            isLocal: false,
            url: "https://music.apple.com/us/album/1640000111?i=1640000112",
            catalogId: "1640000112"
        )
        PlaybackRouter.shared.prestagePreviewHeadTracks([cloudPreviewTrack], count: 2)
        PlaybackRouter.shared.prewarmPersonalMixesHeadTracks()
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.activeCustomQueue = [cloudPreviewTrack, cloudPreviewTrack]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
        }
        PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: 1, count: 2, immediate: true)
        try? await Task.sleep(nanoseconds: 180_000_000)

        // 2d. playCloud (with & without user token) + playCloudSync fallback + addCurrentTrackToLibrary
        _ = await PlaybackRouter.shared.playCloud(url: "https://music.apple.com/ru/album/1640000111?i=1640000112", id: "1640000112", name: "Prove", artist: "ONE OK ROCK", numericId: nil)
        MusicKitManager.shared.clearUserToken()
        _ = await PlaybackRouter.shared.playCloud(url: "https://music.apple.com/ru/album/1640000111?i=1640000112", id: "1640000112", name: "Prove", artist: "ONE OK ROCK", numericId: nil)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
        }
        XCTAssertTrue(PlaybackRouter.shared.playCloudSync(url: "https://music.apple.com/ru/album/1640000111?i=1640000112", id: "1640000112", name: "Prove", artist: "ONE OK ROCK"))
        XCTAssertTrue(PlaybackTransportController.shared.addCurrentTrackToLibrary())
    }

    // MARK: - 3. AppleSoundCheckService (+ResolutionAndCloud), Artwork LRU Caches, SafeArtworkFetcher & Lifecycle

    func testAppleSoundCheckLocalAndCloudResolutionArtworkLRUAndLifecycleWatchdog() async throws {
        // 3a. Write a real temporary 64k-frame stereo WAV file so computeLocalFileLoudnessGainDb runs end-to-end via AVAudioFile + vDSP!
        let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("amr_soundcheck_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }
        do {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
            let file = try AVAudioFile(forWriting: tmpWav, settings: fmt.settings)
            let frames: AVAudioFrameCount = 72_000
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
            buf.frameLength = frames
            if let ch = buf.floatChannelData {
                for i in 0..<Int(frames) {
                    let s = Float(0.22 * sin(2.0 * Double.pi * 440.0 * Double(i) / 44_100.0))
                    ch[0][i] = s
                    ch[1][i] = s
                }
            }
            try file.write(from: buf)
        }

        // Build synthetic preview .m4a payload containing an embedded Apple `iTunNORM` ASCII hex block
        var fakePreviewM4ABuf = Data("00000020ftypM4A ".utf8)
        fakePreviewM4ABuf.append(Data("iTunNORM\0\0\0\0 000007D0 000007D0 00001388 00001388 00000000 00000000 00007FFF 00007FFF 00000000 00000000".utf8))
        let fakePreviewM4A = fakePreviewM4ABuf

        let mockSession = makeMockSession()
        AppleSoundCheckService.shared.urlSession = mockSession
        GapBridgeURLProtocol.handler = { req in
            let host = req.url?.host ?? ""
            let path = req.url?.path ?? ""
            if path.hasSuffix(".m4a") {
                return (206, fakePreviewM4A, ["Content-Type": "audio/mp4"])
            }
            if host.contains("itunes.apple.com") {
                if path == "/lookup" {
                    return (200, self.jsonBytes(["results": []]), nil) // force fallback to /search!
                }
                return (200, self.jsonBytes([
                    "results": [[
                        "trackId": 1640000112,
                        "trackName": "Prove",
                        "artistName": "ONE OK ROCK",
                        "collectionName": "Luxury Disease",
                        "previewUrl": "https://audio-ssl.itunes.apple.com/itunes-assets/prove_preview.m4a"
                    ]]
                ]), nil)
            }
            return (404, Data(), nil)
        }

        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("POSIX path of loc") {
                return NSAppleEventDescriptor(string: "LocalSine|||\(tmpWav.path)")
            }
            return NSAppleEventDescriptor(string: "ok")
        }
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        // Local WAV acoustic loudness scan
        let localGain = await AppleSoundCheckService.shared.resolveGainDb(
            canonicalKey: "testartist:localsine",
            trackId: "701",
            catalogId: nil,
            name: "LocalSine",
            artist: "TestArtist",
            album: "TestAlbum",
            isLocal: true
        )
        XCTAssertNotNil(localGain)

        // Cloud preview iTunNORM resolution + syncCurrentTrack + reapplyCurrentTrack + prefetchTrack
        let cloudGain = await AppleSoundCheckService.shared.resolveGainDb(
            canonicalKey: "one ok rock:prove_sc_\(UUID().uuidString.prefix(6))",
            trackId: "",
            catalogId: "1640000112",
            name: "Prove",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            isLocal: false
        )
        XCTAssertNotNil(cloudGain)

        AppleSoundCheckService.shared.syncCurrentTrack(
            trackKey: "testartist:localsine",
            trackId: "701",
            catalogId: nil,
            name: "LocalSine",
            artist: "TestArtist",
            album: "TestAlbum",
            isLocal: true,
            isExplicitTransition: true
        )
        AppleSoundCheckService.shared.reapplyCurrentTrack()
        AppleSoundCheckService.shared.prefetchTrack(
            trackId: "702",
            catalogId: "1640000112",
            name: "Prove Prefetch \(UUID().uuidString.prefix(5))",
            artist: "ONE OK ROCK",
            album: "Luxury Disease"
        )
        try? await Task.sleep(nanoseconds: 70_000_000)

        // 3b. ArtworkDiskCache & MotionArtworkDiskCache 0-MB LRU eviction + ArtworkUrlDiskCache + enrichTracksArtwork
        let zeroImgCache = ArtworkDiskCache(maxSizeMB: 0)
        zeroImgCache.set(key: "lru_k1", data: Data(repeating: 0xAA, count: 2048))
        zeroImgCache.set(key: "lru_k2", data: Data(repeating: 0xBB, count: 2048))
        _ = zeroImgCache.totalCacheSize()

        let fakeMp4 = Data(repeating: 0x55, count: 8192)
        ArtworkService.shared.safeArtworkFetcher.mockFetchHandlerForTesting = { _ in fakeMp4 }
        let zeroMotionCache = MotionArtworkDiskCache(maxSizeMB: 1)
        let motionUrl = "https://is1-ssl.mzstatic.com/image/thumb/Video126/v4/prove_\(UUID().uuidString.prefix(6)).mp4"
        zeroMotionCache.storeUrl(motionUrl, forKeys: ["one ok rock|luxury disease"])
        XCTAssertEqual(zeroMotionCache.lookupUrl(keys: ["one ok rock|luxury disease"]), motionUrl)

        let expMotion = expectation(description: "motion mp4 cached")
        zeroMotionCache.cacheVideoInBackground(remoteUrl: motionUrl) { endpoint in
            XCTAssertNotNil(endpoint)
            expMotion.fulfill()
        }
        await fulfillment(of: [expMotion], timeout: 3.0)
        let vHash = zeroMotionCache.videoHash(for: motionUrl)
        XCTAssertNotNil(zeroMotionCache.localEndpointIfCached(for: motionUrl))
        XCTAssertNotNil(zeroMotionCache.videoFileLocationAndSize(forHash: vHash))
        XCTAssertEqual(zeroMotionCache.getVideoData(forHash: vHash)?.count, 8192)

        // Trigger LRU cleanup with 0-MB MotionArtworkDiskCache
        let evictMotionCache = MotionArtworkDiskCache(maxSizeMB: 0)
        let expEvict = expectation(description: "motion lru evict")
        evictMotionCache.cacheVideoInBackground(remoteUrl: "https://is1-ssl.mzstatic.com/image/thumb/Video126/v4/evict_\(UUID().uuidString.prefix(6)).mp4") { _ in
            expEvict.fulfill()
        }
        await fulfillment(of: [expEvict], timeout: 3.0)

        let enriched = await ArtworkService.shared.enrichTracksArtwork([
            TrackInfo(id: "1", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238, hasArtwork: false, artworkUrl: "")
        ], limit: 1)
        XCTAssertEqual(enriched.count, 1)

        // 3c. CloudSettingsSyncService broadcastLocalStateRefresh & directory monitoring start/stop
        CloudSettingsSyncService.shared.broadcastLocalStateRefresh(
            dspChanged: true,
            roomChanged: true,
            normalizationPolicyChanged: true
        )

        // 3d. MusicAppLifecycleManager watchdog tick + auto-restart + circuit-breaker cooldown
        let lm = MusicAppLifecycleManager.shared
        lm.stopWatchdog()
        lm.resetForTesting(state: .running, clearTimestamps: true)
        defer {
            lm.stopWatchdog()
            lm.resetForTesting(state: .running, clearTimestamps: true)
            lm.probeHandler = nil
            lm.processTerminator = nil
            lm.processLauncher = nil
            lm.processChecker = nil
            lm.nowProvider = { Date() }
            lm.circuitBreakerMaxRestarts = 3
            lm.circuitBreakerWindow = 60.0
            lm.cooldownDuration = 30.0
            lm.autoRestartEnabled = true
        }
        nonisolated(unsafe) var fakeClock = Date()
        lm.nowProvider = { fakeClock }
        lm.autoRestartEnabled = true
        lm.circuitBreakerMaxRestarts = 1
        lm.circuitBreakerWindow = 120.0
        lm.cooldownDuration = 10.0
        nonisolated(unsafe) var runningPids: [pid_t] = []
        nonisolated(unsafe) var launchCount = 0
        lm.processChecker = { runningPids }
        lm.processTerminator = { _, _ in true }
        lm.processLauncher = {
            launchCount += 1
            runningPids = [4242]
            return true
        }
        lm.probeHandler = { true }
        lm.performWatchdogCheck()
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertGreaterThanOrEqual(launchCount, 1)

        // Second termination within circuit-breaker window trips `.cooldown`, then advancing clock exits `.cooldown`
        runningPids = []
        lm.performWatchdogCheck()
        try? await Task.sleep(nanoseconds: 80_000_000)
        fakeClock = fakeClock.addingTimeInterval(25.0)
        runningPids = [4242]
        lm.performWatchdogCheck()
    }
}
