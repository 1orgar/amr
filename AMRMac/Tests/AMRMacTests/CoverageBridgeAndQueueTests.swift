//
//  CoverageBridgeAndQueueTests.swift
//  AMRMacTests
//
//  Comprehensive deterministic coverage suite for Bridge, LibraryService, PlayerStatusEngine,
//  QueueManager, PlaybackRouter, PlaybackTransportController, SystemMusicPlayerBridge,
//  DigitalBookletService, ArtworkService (+VisionPalette), AccountHealthService, and MusicBridge.
//  Runs 100% in-process against mocked AppleScript / ScriptingBridge / URLProtocol / ObjC player hooks
//  with zero interaction with the real macOS Music.app or user Media Library.
//

import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import PDFKit
import ScriptingBridge
import XCTest
@testable import AMRMac

// MARK: - Isolated URLProtocol for Bridge / Booklet / MusicKit HTTP Mocking

private final class BridgeMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data, [String: String]?))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (code, data, headers) = Self.handler?(request) ?? (404, Data("{}".utf8), nil)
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

// MARK: - Mock ScriptingBridge MusicApplicationProtocol

@objc private final class BridgeMockMusicApp: NSObject, MusicApplicationProtocol {
    var playerState: MusicEPlS = .playing
    var playerPosition: Double = 18.5
    var soundVolume: Int = 85
    var shuffleEnabled: Bool = false
    var songRepeat: MusicERpt = .off
    var EQEnabled: Bool = false
    var currentTrack: SBObject? = nil
    var currentPlaylist: SBObject? = nil

    var playPauseCalls = 0
    var playOnceCalls = 0
    var pauseCalls = 0
    var stopCalls = 0
    var nextTrackCalls = 0
    var previousTrackCalls = 0
    var backTrackCalls = 0

    func playlists() -> SBElementArray { SBElementArray() }
    func tracks() -> SBElementArray { SBElementArray() }
    func playpause() {
        playPauseCalls += 1
        playerState = (playerState == .playing) ? .paused : .playing
    }
    func playOnce(_ once: Bool) {
        playOnceCalls += 1
        playerState = .playing
    }
    func pause() {
        pauseCalls += 1
        playerState = .paused
    }
    func stop() {
        stopCalls += 1
        playerState = .stopped
    }
    func nextTrack() { nextTrackCalls += 1 }
    func previousTrack() { previousTrackCalls += 1 }
    func backTrack() { backTrackCalls += 1 }
}

// MARK: - Mock MPMusicPlayerController & MPMusicPlayerStoreQueueDescriptor ObjC Runtime Classes

@objc(AMRMockStoreQueueDescriptor)
private final class AMRMockStoreQueueDescriptor: NSObject {
    var storeIDs: [String] = []
    var startItemID: String = ""
    var storefronts: [String: String] = [:]

    @objc(initWithStoreIDs:)
    init(storeIDs: NSArray) {
        self.storeIDs = (storeIDs as? [String]) ?? []
        super.init()
    }

    @objc(setStartItemID:)
    func setStartItemID(_ itemID: NSString) {
        self.startItemID = itemID as String
    }

    @objc(setSourceStorefront:forItemWithStoreID:)
    func setSourceStorefront(_ sf: NSString, forItemWithStoreID sid: NSString) {
        self.storefronts[sid as String] = sf as String
    }
}

@objc(AMRMockSystemMusicPlayer)
private final class AMRMockSystemMusicPlayer: NSObject {
    var stopCount = 0
    var playCount = 0
    var lastShuffleMode = 0
    var lastRepeatMode = 0
    var lastDescriptor: AMRMockStoreQueueDescriptor?
    var onPlay: ((AMRMockStoreQueueDescriptor?) -> Void)?

    @objc var playbackState: Int { 1 }

    @objc(setQueueWithDescriptor:)
    func setQueueWithDescriptor(_ desc: AnyObject) {
        lastDescriptor = desc as? AMRMockStoreQueueDescriptor
    }

    @objc(setShuffleMode:)
    func setShuffleMode(_ mode: Int) {
        lastShuffleMode = mode
    }

    @objc(setRepeatMode:)
    func setRepeatMode(_ mode: Int) {
        lastRepeatMode = mode
    }

    @objc(prepareToPlayWithCompletionHandler:)
    func prepareToPlayWithCompletionHandler(_ handler: @escaping @convention(block) (NSError?) -> Void) {
        handler(nil)
    }

    @objc func play() {
        playCount += 1
        onPlay?(lastDescriptor)
    }

    @objc func stop() {
        stopCount += 1
    }
}

// MARK: - Test Suite

final class CoverageBridgeAndQueueTests: XCTestCase {

    private var savedMusicKitSession: URLSession!
    private var savedBookletSession: URLSession!
    private var savedUrlOpener: ((URL) -> Bool)?

    override func setUp() {
        super.setUp()
        savedMusicKitSession = MusicKitManager.shared.session
        savedBookletSession = DigitalBookletService.shared.session
        savedUrlOpener = PlaybackRouter.shared.urlOpener
        LibraryDeletionTombstoneStore.shared.resetForTesting()
        MusicAppLifecycleManager.shared.resetForTesting(state: .running, clearTimestamps: true)
    }

    override func tearDown() {
        QueueManager.shared.stopQueueMonitoring()
        LibraryDeletionTombstoneStore.shared.resetForTesting()
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
        PlaybackRouter.shared.urlOpener = savedUrlOpener
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = nil
        MusicAppProvider.shared.mockMusicAppForTesting = nil
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = nil
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = nil
        ITLibraryReader.shared.invalidate()
        SystemMusicPlayerBridge.shared.configureMockSystemPlayerForTesting(player: nil, descriptorClass: nil, waitBudgetSeconds: nil)
        ArtworkService.shared.safeArtworkFetcher.mockFetchHandlerForTesting = nil
        DigitalBookletService.shared.session = savedBookletSession
        DigitalBookletService.shared.additionalSearchDirectories = []
        DigitalBookletService.shared.clearCache()
        MusicKitManager.shared.clearUnstageableCatalogIdsForTesting()
        MusicKitManager.directInspectionCacheLock.withLock {
            MusicKitManager.directInspectionCache.removeAll()
        }
        MusicKitManager.shared.session = savedMusicKitSession
        BridgeMockURLProtocol.handler = nil
        MusicAppLifecycleManager.shared.resetForTesting(state: .running, clearTimestamps: true)
        PlaybackStateStore.shared.resetPlaybackState()
        PlaybackStateStore.shared.invalidateStatusCache()
        PlaybackStateStore.shared.invalidateQueueCache()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [BridgeMockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func jsonBytes(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
    }

    private static func makeTestPNGData(width: Int = 96, height: Int = 96) -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                pixels[idx + 0] = UInt8((x * 255) / max(1, width - 1))
                pixels[idx + 1] = UInt8((y * 200) / max(1, height - 1))
                pixels[idx + 2] = UInt8(220 - ((x + y) * 100) / max(1, width + height))
                pixels[idx + 3] = 255
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cg = ctx.makeImage() else {
            return Data()
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    private static func makeLibrarySongs8ListDescriptor(
        rows: [(id: Int32, name: String, artist: String, album: String, dur: Double, fav: Bool, isFile: Bool)]
    ) -> NSAppleEventDescriptor {
        let outer = NSAppleEventDescriptor.list()
        let ids = NSAppleEventDescriptor.list()
        let names = NSAppleEventDescriptor.list()
        let artists = NSAppleEventDescriptor.list()
        let albums = NSAppleEventDescriptor.list()
        let durs = NSAppleEventDescriptor.list()
        let favs = NSAppleEventDescriptor.list()
        let classes = NSAppleEventDescriptor.list()
        let dates = NSAppleEventDescriptor.list()

        for (i, r) in rows.enumerated() {
            let idx = i + 1
            ids.insert(NSAppleEventDescriptor(int32: r.id), at: idx)
            names.insert(NSAppleEventDescriptor(string: r.name), at: idx)
            artists.insert(NSAppleEventDescriptor(string: r.artist), at: idx)
            albums.insert(NSAppleEventDescriptor(string: r.album), at: idx)
            durs.insert(NSAppleEventDescriptor(double: r.dur), at: idx)
            favs.insert(NSAppleEventDescriptor(boolean: r.fav), at: idx)
            classes.insert(NSAppleEventDescriptor(typeCode: r.isFile ? 0x63466C54 : 0x63555254), at: idx)
            dates.insert(NSAppleEventDescriptor(date: Date().addingTimeInterval(Double(-idx * 60))), at: idx)
        }

        outer.insert(ids, at: 1)
        outer.insert(names, at: 2)
        outer.insert(artists, at: 3)
        outer.insert(albums, at: 4)
        outer.insert(durs, at: 5)
        outer.insert(favs, at: 6)
        outer.insert(classes, at: 7)
        outer.insert(dates, at: 8)
        return outer
    }

    // MARK: - 1. LibraryService, ITLibraryReader, MusicBridge Merged Facades & Removals

    func testLibraryServiceAppleScriptAndITLibraryPathsRemovalsAndMusicBridgeMerged() async {
        let mockApp = BridgeMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackRouter.shared.urlOpener = { _ in true }

        let mockSession = makeMockSession()
        MusicKitManager.shared.session = mockSession
        let origToken = MusicKitManager.shared.getUserToken()
        let testKey = P256.Signing.PrivateKey()
        MusicKitManager.shared.setPrivateKeyForTesting(testKey)
        MusicKitManager.shared.setUserToken("bridge-test-user-token")
        defer {
            if let origToken, !origToken.isEmpty {
                MusicKitManager.shared.setUserToken(origToken)
            } else {
                MusicKitManager.shared.clearUserToken()
            }
        }

        BridgeMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/v1/me/library/albums" {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "l.albLux",
                        "type": "library-albums",
                        "attributes": [
                            "name": "Luxury Disease",
                            "artistName": "ONE OK ROCK",
                            "trackCount": 2,
                            "dateAdded": "2026-06-01T12:00:00Z",
                            "playParams": ["id": "l.albLux", "catalogId": "1640000111"],
                            "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                        ]
                    ]]
                ]), nil)
            }
            if path == "/v1/me/library/playlists" {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "p.libRock",
                        "type": "library-playlists",
                        "attributes": [
                            "name": "Rock Reference",
                            "canEdit": true,
                            "playParams": ["id": "p.libRock", "globalId": "pl.rockref"]
                        ]
                    ]]
                ]), nil)
            }
            if path == "/v1/me/library" && req.httpMethod == "POST" {
                return (202, Data(), nil)
            }
            if path.contains("/v1/me/library/playlists/") && req.httpMethod == "DELETE" {
                return (204, Data(), nil)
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
                                    "url": "https://music.apple.com/ru/album/1640000111?i=1640000112",
                                    "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                ]
                            ]]
                        ]
                    ]
                ]), nil)
            }
            return (200, self.jsonBytes(["data": []]), nil)
        }

        let sampleRows: [(id: Int32, name: String, artist: String, album: String, dur: Double, fav: Bool, isFile: Bool)] = [
            (101, "Prove", "ONE OK ROCK", "Luxury Disease", 238.0, true, true),
            (102, "Renegades", "ONE OK ROCK & Ed Sheeran", "Luxury Disease", 244.0, false, true),
            (103, "Paranoid Android", "Radiohead", "OK Computer", 383.0, true, false)
        ]

        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("set p to library playlist 1") && script.contains("set idList to database ID of tracks of p") {
                return Self.makeLibrarySongs8ListDescriptor(rows: sampleRows)
            }
            if script.contains("get every subscription playlist") && script.contains("set allIds to {}") {
                let outer = NSAppleEventDescriptor.list()
                let ids = NSAppleEventDescriptor.list(); ids.insert(NSAppleEventDescriptor(int32: 501), at: 1)
                let nms = NSAppleEventDescriptor.list(); nms.insert(NSAppleEventDescriptor(string: "Vandalize"), at: 1)
                let arts = NSAppleEventDescriptor.list(); arts.insert(NSAppleEventDescriptor(string: "ONE OK ROCK"), at: 1)
                let albs = NSAppleEventDescriptor.list(); albs.insert(NSAppleEventDescriptor(string: "Luxury Disease"), at: 1)
                let durs = NSAppleEventDescriptor.list(); durs.insert(NSAppleEventDescriptor(double: 214.0), at: 1)
                outer.insert(ids, at: 1); outer.insert(nms, at: 2); outer.insert(arts, at: 3); outer.insert(albs, at: 4); outer.insert(durs, at: 5)
                return outer
            }
            if script.contains("|||") && script.contains("set pList to (every playlist)") {
                let list = NSAppleEventDescriptor.list()
                list.insert(NSAppleEventDescriptor(string: "Rock Reference|||2"), at: 1)
                list.insert(NSAppleEventDescriptor(string: "Любимые песни|||1"), at: 2)
                return list
            }
            if script.contains("set p to playlist") || script.contains("set p to current playlist") {
                return Self.makeLibrarySongs8ListDescriptor(rows: Array(sampleRows.prefix(2)))
            }
            if script.contains("set deletedCount to 0") {
                return NSAppleEventDescriptor(int32: 1)
            }
            if script.contains("delete") && script.contains("playlist") {
                return NSAppleEventDescriptor(string: "deleted")
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        // 1a. ITLibraryReader fast path first
        let synId = ITLibraryReader.shared.registerSyntheticMappingForTesting(
            persistentIDHex: "AABBCCDDEEFF0011",
            artworkData: Self.makeTestPNGData(width: 32, height: 32)
        )
        XCTAssertTrue(ITLibraryReader.isSyntheticTrackId(synId))
        XCTAssertEqual(ITLibraryReader.shared.persistentIDHex(forTrackId: synId), "AABBCCDDEEFF0011")

        ITLibraryReader.shared.mockSnapshotsProviderForTesting = {
            [
                ITLibraryItemSnapshot(
                    persistentIDHex: "AABBCCDDEEFF0011",
                    syntheticTrackId: synId,
                    title: "Prove",
                    artist: "ONE OK ROCK",
                    album: "Luxury Disease",
                    durationSeconds: 238.0,
                    isFileTrack: true,
                    hasEmbeddedArtwork: true,
                    addedTimestamp: Date().timeIntervalSince1970,
                    sampleRateHz: 48_000,
                    bitsPerSample: 24
                )
            ]
        }
        let itSongs = LibraryService.shared.getLibrarySongs(forceRefresh: true)
        XCTAssertEqual(itSongs.count, 1)
        XCTAssertEqual(itSongs.first?.numericId, synId)

        // 1b. Switch to AppleScript 8-list fetchRawLibrarySongs path
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = nil
        let asSongs = LibraryService.shared.getLibrarySongs(forceRefresh: true)
        XCTAssertEqual(asSongs.count, 3)

        let subSongs = LibraryService.shared.getSubscriptionPlaylistSongs()
        XCTAssertEqual(subSongs.count, 1)

        // 1c. Playlists, playlist tracks, current playlist tracks, artists, albums, recent, home feed
        let playlists = MusicBridge.shared.getPlaylists(forceRefresh: true)
        XCTAssertFalse(playlists.isEmpty)
        let plTracks = MusicBridge.shared.getPlaylistTracks(name: "Rock Reference")
        XCTAssertEqual(plTracks.count, 2)
        let plTracksLimited = LibraryService.shared.getPlaylistTracks(name: "Rock Reference", limit: 1)
        XCTAssertEqual(plTracksLimited.count, 1)

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "playing"))
        }
        let curPlTracks = LibraryService.shared.getCurrentPlaylistTracks()
        XCTAssertEqual(curPlTracks.count, 2)

        let artists = MusicBridge.shared.getLibraryArtists(forceRefresh: false)
        XCTAssertGreaterThanOrEqual(artists.count, 2)
        let artistDetail = MusicBridge.shared.getLibraryArtistDetail(artist: "ONE OK ROCK")
        XCTAssertEqual(artistDetail.trackCount, 2)
        let albums = MusicBridge.shared.getLibraryAlbums(forceRefresh: false)
        XCTAssertGreaterThanOrEqual(albums.count, 2)
        let albTracks = MusicBridge.shared.getLibraryAlbumTracks(album: "Luxury Disease", artist: "ONE OK ROCK")
        XCTAssertEqual(albTracks.count, 2)
        let recent = LibraryService.shared.getLibraryRecent(limitAlbums: 10, limitSongs: 10, forceRefresh: false)
        XCTAssertFalse(recent.songs.isEmpty)

        // MusicBridge merged async facades
        let mergedArtists = await MusicBridge.shared.getLibraryArtistsMerged(forceRefresh: false)
        XCTAssertFalse(mergedArtists.isEmpty)
        let mergedDetail = await MusicBridge.shared.getLibraryArtistDetailMerged(artist: "ONE OK ROCK")
        XCTAssertGreaterThanOrEqual(mergedDetail.albumCount, 1)
        let mergedAlbums = await MusicBridge.shared.getLibraryAlbumsMerged(forceRefresh: false)
        XCTAssertFalse(mergedAlbums.isEmpty)

        let homeFeed = MusicBridge.shared.getPersonalHomeFeed()
        XCTAssertNotNil(homeFeed["top_picks"])
        XCTAssertNotNil(homeFeed["playlists_for_you"])

        // 1d. Staged tracks & PlaybackStateStore+StagedTracks promotion/journal
        LibraryService.shared.registerStagedTrackInCache(dbId: 909, name: "Staged Demo", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 200)
        PlaybackStateStore.shared.recordPendingStagedCatalogTrack(catalogId: "1649990001", name: "Staged Demo", artist: "ONE OK ROCK", album: "Luxury Disease")
        XCTAssertFalse(PlaybackStateStore.shared.stagedAlbumCandidatesSnapshot().isEmpty)
        PlaybackStateStore.shared.promoteStagedTrackForSavedSong(dbId: 909, catalogId: "1649990001", name: "Staged Demo", artist: "ONE OK ROCK")
        PlaybackStateStore.shared.promoteStagedTracksForSavedAlbum(name: "Luxury Disease", artist: "ONE OK ROCK")
        LibraryService.shared.purgeDeletedTrackDbIdsFromAllCaches([909])
        LibraryService.shared.clearStagedBufferCache()

        // 1e. Add & remove from library (track, album, artist, playlist)
        let addedAsync = await MusicBridge.shared.addToLibraryAsync(id: "1640000112", trackId: nil, name: "Prove", artist: "ONE OK ROCK", url: nil)
        XCTAssertTrue(addedAsync)

        // Put track 101 into activeCustomQueue to test queue detachment during deletion
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.isUserPaused = true
            PlaybackStateStore.shared.activeCustomQueue = asSongs
            PlaybackStateStore.shared.originalCustomQueue = asSongs
            PlaybackStateStore.shared.activeCustomQueueIndex = 1
        }
        let removedTrk = MusicBridge.shared.removeTrackFromLibrary(id: "101", trackId: 101, name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease")
        XCTAssertGreaterThanOrEqual(removedTrk, 1)

        _ = LibraryService.shared.getLibrarySongs(forceRefresh: true)
        let removedAlb = MusicBridge.shared.removeAlbumFromLibrary(albumId: nil, name: "OK Computer", artist: "Radiohead")
        XCTAssertGreaterThanOrEqual(removedAlb, 1)

        _ = LibraryService.shared.getLibrarySongs(forceRefresh: true)
        let removedArt = MusicBridge.shared.removeArtistFromLibrary(artist: "ONE OK ROCK")
        XCTAssertGreaterThanOrEqual(removedArt, 1)

        let removedPl = await MusicBridge.shared.removePlaylistFromLibrary(playlistId: "p.libRock", name: "Rock Reference")
        XCTAssertTrue(removedPl)
    }

    // MARK: - 2. PlayerStatusEngine (Tier-2 Full Query, Tier-1 Lightweight Pulse, Radio, Custom Queue & Overlay)

    func testPlayerStatusEngineTier2AndTier1PulseAndOverlays() {
        let mockApp = BridgeMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        let sep = "||AMR||"
        nonisolated(unsafe) var returnPulseMode = false
        nonisolated(unsafe) var returnRadioMode = false

        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            // Tier 1 pulse script has only 4 fields (`return pState & sep & pPos & sep & curDbId & sep & curName`)
            if returnPulseMode && script.contains("return pState & sep & pPos & sep & curDbId & sep & curName") {
                return NSAppleEventDescriptor(string: "playing\(sep)42.5\(sep)101\(sep)Prove")
            }
            // Tier 2 full 17-field query
            let plName = returnRadioMode ? "Apple Music Radio" : "Rock Reference"
            let hasLoc = returnRadioMode ? "false" : "true"
            let kind = returnRadioMode ? "Потоковое аудио Apple Music AAC" : "Аудиофайл Apple Lossless"
            let fields = [
                "playing", "14.2", "88", "238.0",
                "Prove", "ONE OK ROCK", "Luxury Disease", "101",
                "false", "all", hasLoc, plName,
                kind, "1411", "48000", "true", "AABBCCDDEEFF0011"
            ]
            return NSAppleEventDescriptor(string: fields.joined(separator: sep))
        }

        // 2a. Tier 2 full static metadata query
        PlaybackStateStore.shared.invalidateStatusCache()
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        let statusTier2 = PlayerStatusEngine.shared.getPlayerStatus()
        XCTAssertEqual(statusTier2.playerState, "playing")
        XCTAssertEqual(statusTier2.track?.name, "Prove")
        XCTAssertEqual(statusTier2.track?.favorited, true)

        // 2b. Tier 1 lightweight IPC pulse
        returnPulseMode = true
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = false
        }
        let statusTier1 = PlayerStatusEngine.shared.getPlayerStatus()
        XCTAssertEqual(statusTier1.playerState, "playing")
        XCTAssertEqual(statusTier1.position, 42.5, accuracy: 1.0)
        XCTAssertTrue(PlayerStatusEngine.shared.lastPollUsedLightweightPulse)

        // 2c. Radio status assembly
        returnPulseMode = false
        returnRadioMode = true
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
            PlaybackStateStore.shared.isRadioPlayback = true
            PlaybackStateStore.shared.activeStationName = "ONE OK ROCK Station"
        }
        let statusRadio = PlayerStatusEngine.shared.getPlayerStatus()
        XCTAssertTrue(statusRadio.isRadio)

        // 2d. Zero-AppleEvent fast path while actively starting cloud stream in custom queue
        let qTrack = TrackInfo(id: "1640000112", numericId: nil, name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238.0, catalogId: "1640000112")
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [qTrack]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            PlaybackStateStore.shared.activeCustomQueueName = "Luxury Disease"
            PlaybackStateStore.shared.isStagingCloudTrack = true
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
            PlaybackStateStore.shared.isUserPaused = false
        }
        let statusStartingCloud = PlayerStatusEngine.shared.getPlayerStatus()
        XCTAssertEqual(statusStartingCloud.track?.name, "Prove")
    }

    // MARK: - 3. QueueManager, PlaybackRouter, PlaybackTransportController & SystemMusicPlayerBridge

    func testQueueManagerMutationPlaybackAutoAdvanceRouterTransportAndSystemMusicPlayerBridge() async {
        let mockApp = BridgeMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackRouter.shared.urlOpener = { _ in true }

        let sep = "||AMR||"
        nonisolated(unsafe) var simulatedPosition: Double = 10.0
        nonisolated(unsafe) var simulatedTrackName = "Prove"
        nonisolated(unsafe) var simulatedTrackArtist = "ONE OK ROCK"
        nonisolated(unsafe) var simulatedPlayerState = "playing"

        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("set p to library playlist 1") && script.contains("set idList to database ID of tracks of p") {
                return Self.makeLibrarySongs8ListDescriptor(rows: [
                    (101, "Prove", "ONE OK ROCK", "Luxury Disease", 238.0, true, true),
                    (102, "Mad World", "ONE OK ROCK", "Luxury Disease", 182.0, false, true),
                    (103, "Vandalize", "ONE OK ROCK", "Luxury Disease", 214.0, false, true)
                ])
            }
            if script.contains("set p to playlist") || script.contains("set p to current playlist") {
                return Self.makeLibrarySongs8ListDescriptor(rows: [
                    (101, "Prove", "ONE OK ROCK", "Luxury Disease", 238.0, true, true),
                    (102, "Mad World", "ONE OK ROCK", "Luxury Disease", 182.0, false, true)
                ])
            }
            if script.contains("return pState & sep & pPos & sep & curDbId & sep & curName") {
                return NSAppleEventDescriptor(string: "\(simulatedPlayerState)\(sep)\(simulatedPosition)\(sep)101\(sep)\(simulatedTrackName)")
            }
            if script.contains("pState & sep & pPos & sep & pVol") {
                let fields = [
                    simulatedPlayerState, "\(simulatedPosition)", "90", "238.0",
                    simulatedTrackName, simulatedTrackArtist, "Luxury Disease", "101",
                    "false", "off", "true", "Rock Reference",
                    "Аудиофайл Apple Lossless", "1411", "48000", "true", "AABB1122"
                ]
                return NSAppleEventDescriptor(string: fields.joined(separator: sep))
            }
            if script.contains("play foundTrack") {
                return NSAppleEventDescriptor(string: "ok")
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false
        _ = LibraryService.shared.getLibrarySongs(forceRefresh: true)

        let t1 = TrackInfo(id: "101", numericId: 101, name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238.0, isLocal: true)
        let t2 = TrackInfo(id: "102", numericId: 102, name: "Mad World", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 182.0, isLocal: true)
        let t3 = TrackInfo(id: "103", numericId: 103, name: "Vandalize", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 214.0, isLocal: true)
        let t4 = TrackInfo(id: "1640000119", numericId: nil, name: "Save Yourself", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 198.0, isLocal: false, catalogId: "1640000119")

        // 3a. openMusicUrl strict URL validation
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("https://music.apple.com/ru/album/1640000111"))
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("ra.254938840"))
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("/station/ra.254938840"))
        XCTAssertFalse(PlaybackRouter.shared.openMusicUrl("file:///etc/passwd"))
        XCTAssertFalse(PlaybackRouter.shared.openMusicUrl("ssh://example.com"))
        XCTAssertFalse(PlaybackRouter.shared.openMusicUrl("https://evil.example.com/album/1"))

        // 3b. Native playlist playback + native queue snapshot + promotion via enqueueTrack
        XCTAssertTrue(PlaybackRouter.shared.playPlaylist(name: "Rock Reference", trackId: nil, trackIndex: nil, shuffle: false))
        PlaybackStateStore.shared.invalidateStatusCache()
        PlaybackStateStore.shared.invalidateQueueCache()
        let nativeQueue = await QueueManager.shared.getPlaybackQueue()
        XCTAssertGreaterThanOrEqual(nativeQueue.totalTracks, 1)

        let promotedOk = await MusicBridge.shared.enqueueTrack(t3, playNext: true)
        XCTAssertTrue(promotedOk)
        let appendedBatchOk = await MusicBridge.shared.enqueueTracks([t4], playNext: false)
        XCTAssertTrue(appendedBatchOk)

        // 3c. Queue mutations: moveQueueTrack, removeQueueTrack, playQueueIndex, clearUpcomingQueue
        let customQ = await QueueManager.shared.getPlaybackQueue()
        XCTAssertGreaterThanOrEqual(customQ.tracks.count, 3)

        let movedOk = await MusicBridge.shared.moveQueueTrack(from: 2, to: 1)
        XCTAssertTrue(movedOk)

        let playedIdx1 = await MusicBridge.shared.playQueueIndex(1)
        XCTAssertTrue(playedIdx1)

        // History playback (index 0 is now in history!)
        let qAfterMove = await QueueManager.shared.getPlaybackQueue()
        XCTAssertFalse(qAfterMove.historyTracks.isEmpty)
        let histPlayed = await MusicBridge.shared.playHistoryIndex(0)
        XCTAssertTrue(histPlayed)
        _ = await MusicBridge.shared.playHistoryTrack(name: "Prove", artist: "ONE OK ROCK")

        let removedUpcoming = await QueueManager.shared.removeQueueTrack(at: 1)
        XCTAssertTrue(removedUpcoming)
        let clearedUpcoming = await MusicBridge.shared.clearUpcomingQueue()
        XCTAssertTrue(clearedUpcoming)

        // 3d. playSearchResults, appendTracksToAMRQueue, playAlbumWithTracks, playPlaylist (Heavy Rotation & Shuffle)
        let searchPlayed = await MusicBridge.shared.playSearchResults(
            tracks: [t1, t2, t3],
            startIndex: 0,
            shuffle: false,
            queueName: "ONE OK ROCK Mix",
            query: "ONE OK ROCK"
        )
        XCTAssertTrue(searchPlayed)
        let appendedAMR = await MusicBridge.shared.appendTracksToAMRQueue(tracks: [t4])
        XCTAssertTrue(appendedAMR)

        let albPlayed = await MusicBridge.shared.playAlbumWithTracks(
            tracks: [t1, t2, t3],
            name: "Luxury Disease",
            artist: "ONE OK ROCK",
            startIndex: 0,
            shuffle: true
        )
        XCTAssertTrue(albPlayed)

        XCTAssertTrue(PlaybackRouter.shared.playPlaylist(name: "Сейчас на повторе", trackId: 101, trackIndex: nil, shuffle: false))
        XCTAssertTrue(PlaybackRouter.shared.playPlaylist(name: "Rock Reference", trackId: nil, trackIndex: 1, shuffle: true))

        // 3e. PlaybackTransportController: shuffle, repeat, stopAfterCurrent, favorite, playPause, next, prev, volume, seek
        XCTAssertTrue(PlaybackTransportController.shared.setShuffle(false))
        XCTAssertTrue(PlaybackTransportController.shared.setShuffle(true))
        XCTAssertTrue(PlaybackTransportController.shared.setRepeat(mode: "all"))
        XCTAssertTrue(PlaybackTransportController.shared.setRepeat(mode: "one"))
        XCTAssertTrue(PlaybackTransportController.shared.setRepeat(mode: "off"))
        _ = PlaybackTransportController.shared.setStopAfterCurrent(true)
        _ = PlaybackTransportController.shared.setStopAfterCurrent(false)
        _ = MusicBridge.shared.toggleFavorite()
        _ = MusicBridge.shared.setFavorite(true)
        _ = PlaybackTransportController.shared.setVolume(75)
        _ = PlaybackTransportController.shared.seek(to: 35.0)
        PlaybackTransportController.shared.checkAndEnforceVolumeLock()
        _ = PlaybackTransportController.shared.playPause()
        _ = PlaybackTransportController.shared.playPause()
        _ = PlaybackTransportController.shared.nextTrack()
        _ = PlaybackTransportController.shared.previousTrack()

        // 3f. QueueManager auto-advance near track end + TrackMatching cross-script & variants
        _ = await MusicBridge.shared.playSearchResults(tracks: [t1, t2], startIndex: 0, shuffle: false, queueName: "AutoAdvance")
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = true
            PlaybackStateStore.shared.lastCloudPlayTime = Date().addingTimeInterval(-25.0)
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
        }
        simulatedTrackName = "Prove"
        simulatedTrackArtist = "ONE OK ROCK"
        simulatedPosition = 237.4 // within near-end auto-advance window of 238.0s
        QueueManager.shared.checkAndAutoAdvanceCloudQueue()

        XCTAssertTrue(QueueManager.shared.isTrackMatching(
            expected: TrackInfo(id: "1", name: "Prove (Deluxe Remaster)", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238),
            candidateName: "Prove",
            candidateArtist: "ONE OK ROCK feat. Someone"
        ))

        // 3g. playStation, playCloudSync, playRecentTracks, prestage helpers
        _ = await MusicBridge.shared.playStation(
            url: "https://music.apple.com/ru/station/item/ra.254938840",
            name: "ONE OK ROCK Radio",
            type: "artist",
            trackTitle: "",
            artistName: "ONE OK ROCK"
        )
        _ = MusicBridge.shared.playCloudSync(
            url: "https://music.apple.com/ru/album/1640000111?i=1640000112",
            id: "101",
            name: "Prove",
            artist: "ONE OK ROCK"
        )
        _ = await MusicBridge.shared.playRecentTracks(shuffle: false)
        PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: 0, count: 2, immediate: true)

        // 3h. SystemMusicPlayerBridge with mock MPMusicPlayerController & MPMusicPlayerStoreQueueDescriptor!
        PlaybackRouter.shared.urlOpener = nil
        let mockSysPlayer = AMRMockSystemMusicPlayer()
        let mockSession = makeMockSession()
        MusicKitManager.shared.session = mockSession
        let testKey = P256.Signing.PrivateKey()
        MusicKitManager.shared.setPrivateKeyForTesting(testKey)
        BridgeMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path.hasSuffix("/songs") && (query.contains("filter%5Bisrc%5D") || query.contains("filter[isrc]")) {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "1649999777",
                        "type": "songs",
                        "attributes": [
                            "name": "Prove",
                            "artistName": "ONE OK ROCK",
                            "albumName": "Luxury Disease",
                            "isrc": "JPAM02200112",
                            "durationInMillis": 238_000.0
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
                            "isrc": "JPAM02200112",
                            "durationInMillis": 238_000.0,
                            "audioVariants": ["hi-res-lossless", "lossless"]
                        ]
                    ]]
                ]), nil)
            }
            return (200, self.jsonBytes(["data": []]), nil)
        }

        SystemMusicPlayerBridge.shared.configureMockSystemPlayerForTesting(
            player: mockSysPlayer,
            descriptorClass: AMRMockStoreQueueDescriptor.self,
            waitBudgetSeconds: 0.08
        )

        XCTAssertTrue(SystemMusicPlayerBridge.shared.warmupPermissionAtLaunch())
        XCTAssertTrue(SystemMusicPlayerBridge.shared.setRepeatMode("one"))
        XCTAssertEqual(mockSysPlayer.lastRepeatMode, 2)
        XCTAssertTrue(SystemMusicPlayerBridge.shared.setRepeatMode("all"))
        XCTAssertEqual(mockSysPlayer.lastRepeatMode, 3)
        XCTAssertTrue(SystemMusicPlayerBridge.shared.setRepeatMode("off"))
        XCTAssertEqual(mockSysPlayer.lastRepeatMode, 1)
        XCTAssertTrue(SystemMusicPlayerBridge.shared.stop())
        XCTAssertEqual(mockSysPlayer.stopCount, 1)

        // Primary playCatalogTrackSync success when playerInfo notification fires immediately
        mockSysPlayer.onPlay = { desc in
            if desc?.startItemID == "1640000112" {
                SystemMusicPlayerBridge.shared.simulatePlayerInfoNotificationForTesting(
                    state: "playing",
                    name: "Prove",
                    artist: "ONE OK ROCK"
                )
            }
        }
        let gen1 = PlaybackStateStore.shared.withLock { () -> UInt64 in
            PlaybackStateStore.shared.playbackGeneration &+= 1
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
            PlaybackStateStore.shared.activeCustomQueue = [
                TrackInfo(id: "1640000112", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 0, catalogId: "1640000112"),
                t4
            ]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            return PlaybackStateStore.shared.playbackGeneration
        }
        let okPrimary = SystemMusicPlayerBridge.shared.playCatalogTrackSync(
            id: "1640000112",
            url: "https://music.apple.com/ru/album/1640000111?i=1640000112",
            name: "Prove",
            artist: "ONE OK ROCK",
            expectedGeneration: gen1
        )
        XCTAssertTrue(okPrimary)
        XCTAssertEqual(mockSysPlayer.lastDescriptor?.storeIDs.count, 2)

        // ISRC alternate fallback when primary ID fails to emit playing notification, but alternate ID 1649999777 succeeds!
        mockSysPlayer.onPlay = { desc in
            if desc?.startItemID == "1649999777" {
                SystemMusicPlayerBridge.shared.simulatePlayerInfoNotificationForTesting(
                    state: "playing",
                    name: "Prove",
                    artist: "ONE OK ROCK"
                )
            }
        }
        let gen2 = PlaybackStateStore.shared.withLock { () -> UInt64 in
            PlaybackStateStore.shared.playbackGeneration &+= 1
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
            return PlaybackStateStore.shared.playbackGeneration
        }
        let okFallback = SystemMusicPlayerBridge.shared.playCatalogTrackSync(
            id: "1640000112",
            url: nil,
            name: "Prove",
            artist: "ONE OK ROCK",
            expectedGeneration: gen2
        )
        XCTAssertTrue(okFallback)
        MusicKitManager.shared.unmarkUnstageableCatalogId("1640000112")
    }

    // MARK: - 4. DigitalBookletService (Catalog + MusicBrainz + Wikipedia + Multi-Page PDF Synthesis & Page Rasterization)

    func testDigitalBookletServiceFullCatalogMusicBrainzWikipediaPdfSynthesisAndRasterization() async {
        let mockSession = makeMockSession()
        MusicKitManager.shared.session = mockSession
        DigitalBookletService.shared.session = mockSession
        DigitalBookletService.shared.clearCache()

        let testKey = P256.Signing.PrivateKey()
        MusicKitManager.shared.setPrivateKeyForTesting(testKey)
        let coverPng = Self.makeTestPNGData(width: 120, height: 120)

        let longEditorial = """
        Luxury Disease marks a triumphant return to raw, arena-sized rock dynamics recorded with producer Rob Cavallo.
        Across the sessions, the band focused on wide dynamic contrast, live drum rooms, and soaring vocal hooks that reward high-resolution listening.
        Opening anthem "Prove" erupts with driving guitars and an unmistakable chorus about resilience and pushing past every limitation.
        Closing ballad "Mad World" strips back the arrangement to intimate piano and emotional vocals reflecting on youth and change.
        """

        let wikiExtract = """
        Luxury Disease — десятый студийный альбом японской рок-группы ONE OK ROCK, выпущенный в сентябре 2022 года и спродюсированный Робом Кавалло.
        == История ==
        Запись альбома проходила в Лос-Анджелесе с акцентом на живое аналоговое звучание гитар и ударных инструментов в духе классических рок-пластинок.
        Композиция «Prove» стала одним из ключевых синглов релиза и демонстрирует мощный энергетический напор группы на стадионных концертах.
        Песня «Mad World» раскрывает более личную и рефлексивную сторону автора текстов, сочетая мелодичный припев и оркестровые акценты.
        == Список композиций ==
        1. Prove
        2. Mad World
        """

        BridgeMockURLProtocol.handler = { req in
            let host = req.url?.host ?? ""
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""

            if host.contains("mzstatic.com") {
                return (200, coverPng, ["Content-Type": "image/png"])
            }
            if host.contains("wikipedia.org") {
                if query.contains("list=search") {
                    return (200, self.jsonBytes([
                        "query": [
                            "search": [
                                ["title": "ONE OK ROCK"],
                                ["title": "Luxury Disease (альбом)"]
                            ]
                        ]
                    ]), nil)
                }
                return (200, self.jsonBytes([
                    "query": [
                        "pages": [
                            "12345": [
                                "pageid": 12345,
                                "title": "Luxury Disease (альбом)",
                                "extract": wikiExtract
                            ]
                        ]
                    ]
                ]), nil)
            }
            if host.contains("musicbrainz.org") {
                if path == "/ws/2/release" {
                    return (200, self.jsonBytes([
                        "releases": [[
                            "id": "mb-rel-lux-2022",
                            "title": "Luxury Disease",
                            "track-count": 2,
                            "score": 100
                        ]]
                    ]), nil)
                }
                if path.contains("/ws/2/release/mb-rel-lux-2022") {
                    return (200, self.jsonBytes([
                        "id": "mb-rel-lux-2022",
                        "relations": [[
                            "type": "recorded at",
                            "place": ["name": "Ocean Way Recording, Hollywood"]
                        ]],
                        "media": [[
                            "tracks": [
                                [
                                    "position": 1,
                                    "title": "Prove",
                                    "recording": [
                                        "relations": [
                                            ["type": "producer", "artist": ["name": "Rob Cavallo"]],
                                            ["type": "mix", "artist": ["name": "Doug McKean"]],
                                            ["type": "vocal", "attributes": ["lead vocals"], "artist": ["name": "Taka"]],
                                            ["type": "instrument", "attributes": ["electric guitar"], "artist": ["name": "Toru"]],
                                            ["type": "instrument", "attributes": ["bass guitar"], "artist": ["name": "Ryota"]],
                                            ["type": "instrument", "attributes": ["drums"], "artist": ["name": "Tomoya"]],
                                            ["type": "recorded at", "place": ["name": "United Recording Studios"]],
                                            ["type": "performance", "work": [
                                                "relations": [
                                                    ["type": "composer", "artist": ["name": "Taka"]],
                                                    ["type": "lyricist", "artist": ["name": "Toru"]]
                                                ]
                                            ]]
                                        ]
                                    ]
                                ],
                                [
                                    "position": 2,
                                    "title": "Mad World",
                                    "recording": [
                                        "relations": [
                                            ["type": "producer", "artist": ["name": "Rob Cavallo"]],
                                            ["type": "vocal", "attributes": ["lead vocals"], "artist": ["name": "Taka"]],
                                            ["type": "instrument", "attributes": ["piano"], "artist": ["name": "Taka"]]
                                        ]
                                    ]
                                ]
                            ]
                        ]]
                    ]), nil)
                }
            }
            if path.hasSuffix("/search") {
                return (200, self.jsonBytes([
                    "results": [
                        "albums": [
                            "data": [[
                                "id": "1640000111",
                                "type": "albums",
                                "attributes": ["name": "Luxury Disease", "artistName": "ONE OK ROCK"]
                            ]]
                        ]
                    ]
                ]), nil)
            }
            if path.contains("/albums/1640000111") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "1640000111",
                        "type": "albums",
                        "attributes": [
                            "name": "Luxury Disease",
                            "artistName": "ONE OK ROCK",
                            "releaseDate": "2022-09-09",
                            "recordLabel": "Fueled By Ramen",
                            "copyright": "℗ 2022 Fueled By Ramen LLC",
                            "genreNames": ["Rock", "Music"],
                            "isMasteredForItunes": true,
                            "audioTraits": ["hi-res-lossless", "lossless", "atmos"],
                            "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"],
                            "editorialNotes": [
                                "short": "Arena-sized rock dynamics produced by Rob Cavallo.",
                                "standard": longEditorial
                            ]
                        ],
                        "relationships": [
                            "tracks": [
                                "data": [
                                    [
                                        "id": "1640000112",
                                        "type": "songs",
                                        "attributes": [
                                            "name": "Prove",
                                            "artistName": "ONE OK ROCK",
                                            "composerName": "Taka",
                                            "durationInMillis": 238_000.0,
                                            "discNumber": 1,
                                            "isrc": "JPAM02200112",
                                            "isAppleDigitalMaster": true,
                                            "audioVariants": ["hi-res-lossless", "atmos"]
                                        ]
                                    ],
                                    [
                                        "id": "1640000113",
                                        "type": "songs",
                                        "attributes": [
                                            "name": "Mad World",
                                            "artistName": "ONE OK ROCK",
                                            "composerName": "Taka",
                                            "durationInMillis": 182_000.0,
                                            "discNumber": 1,
                                            "isrc": "JPAM02200113",
                                            "isAppleDigitalMaster": true,
                                            "audioVariants": ["lossless"]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]]
                ]), nil)
            }
            return (200, self.jsonBytes(["data": []]), nil)
        }

        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = (
                Date(),
                PlayerStatus(
                    playerState: "playing",
                    audioQuality: "Hi-Res Lossless 24-bit/48 kHz",
                    track: TrackInfo(id: "1640000112", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238)
                )
            )
        }

        let info = await DigitalBookletService.shared.resolveBooklet(
            album: "Luxury Disease",
            artist: "ONE OK ROCK",
            albumId: nil,
            trackName: "Prove",
            forceRefresh: true
        )
        XCTAssertTrue(info.available)
        XCTAssertEqual(info.source, "apple_music_editorial")
        XCTAssertGreaterThanOrEqual(info.pageCount, 3)

        // Cached hit path
        let cachedHit = await DigitalBookletService.shared.resolveBooklet(
            album: "Luxury Disease",
            artist: "ONE OK ROCK",
            forceRefresh: false
        )
        XCTAssertEqual(cachedHit.bookletId, info.bookletId)

        let pdfExport = DigitalBookletService.shared.getPdfData(bookletId: info.bookletId)
        XCTAssertNotNil(pdfExport)
        XCTAssertFalse(pdfExport?.data.isEmpty ?? true)

        // Rasterize cover, editorial, and track-guide pages via PDFKit
        for pageIdx in 0..<min(3, info.pageCount) {
            let jpeg = DigitalBookletService.shared.renderPageImage(bookletId: info.bookletId, pageIndex: pageIdx, maxDimension: 720)
            XCTAssertNotNil(jpeg, "Page \(pageIdx) must rasterize to JPEG")
        }
        // Cached page image hit
        XCTAssertNotNil(DigitalBookletService.shared.renderPageImage(bookletId: info.bookletId, pageIndex: 0, maxDimension: 720))
    }

    // MARK: - 5. ArtworkService (+VisionPalette), ArtworkDiskCache & AccountHealthService

    func testArtworkServiceVisionPaletteDiskCacheAndAccountHealthCoverage() async {
        let pngBytes = Self.makeTestPNGData(width: 80, height: 80)
        ArtworkService.shared.clearTrackArtworkCache()

        let mockApp = BridgeMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("return raw data of artwork 1 of t") || script.contains("return raw data of artwork 1 of p") {
                return NSAppleEventDescriptor(descriptorType: 0x54445441, data: pngBytes)
            }
            return NSAppleEventDescriptor(string: "")
        }

        let trackArt = ArtworkService.shared.getTrackArtwork(id: 301, album: "Luxury Disease", artist: "ONE OK ROCK")
        XCTAssertNotNil(trackArt)
        // Album-level cache hit for sibling track 302 on the same album!
        let siblingArt = ArtworkService.shared.getTrackArtwork(id: 302, album: "Luxury Disease", artist: "ONE OK ROCK")
        XCTAssertNotNil(siblingArt)
        XCTAssertFalse(ArtworkService.shared.getTrackArtworkDataUri(id: 301).isEmpty)

        let plArt = ArtworkService.shared.getPlaylistArtwork(name: "Rock Reference")
        XCTAssertNotNil(plArt)

        // SSRF remote URL allowlist checks
        XCTAssertTrue(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg")!))
        XCTAssertTrue(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "http://a1.mzstatic.com/image/thumb/600x600bb.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "http://127.0.0.1:8080/secret.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://localhost/secret.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://evil.example.com/art.jpg")!))

        // 5b. Vision Saliency Palette (both fast non-neural & ANE neural saliency + remote/data-URI computeArtworkPalette)
        let fastPalette = ArtworkService.shared.extractVisionSaliencyPalette(from: pngBytes, useNeuralSaliency: false)
        XCTAssertNotNil(fastPalette?["ambient_rgb"])
        XCTAssertNotNil(fastPalette?["wled_zones"])

        let neuralPalette = ArtworkService.shared.extractVisionSaliencyPalette(from: pngBytes, useNeuralSaliency: true)
        XCTAssertNotNil(neuralPalette?["ambient_rgb"])

        ArtworkService.shared.safeArtworkFetcher.mockFetchHandlerForTesting = { _ in pngBytes }
        let cdnPalette = await ArtworkService.shared.computeArtworkPalette(
            rawUrl: "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg",
            tid: 0,
            aiEnabled: false,
            cacheKey: "pal_cdn_test"
        )
        XCTAssertNotNil(cdnPalette)

        let dataUri = "data:image/png;base64," + pngBytes.base64EncodedString()
        let uriPalette = await ArtworkService.shared.computeArtworkPalette(
            rawUrl: dataUri,
            tid: 0,
            aiEnabled: false,
            cacheKey: "pal_uri_test"
        )
        XCTAssertNotNil(uriPalette)

        let relPalette = await ArtworkService.shared.computeArtworkPalette(
            rawUrl: "/api/artwork/track?id=301&name=Prove&artist=ONE%20OK%20ROCK&album=Luxury%20Disease",
            tid: 301,
            aiEnabled: false,
            cacheKey: "pal_rel_test"
        )
        XCTAssertNotNil(relPalette)

        // 5c. AccountHealthService across authorized / unauthorized states
        let mockSession = makeMockSession()
        MusicKitManager.shared.session = mockSession
        let origHealthToken = MusicKitManager.shared.getUserToken()
        let testKey = P256.Signing.PrivateKey()
        MusicKitManager.shared.setPrivateKeyForTesting(testKey)
        MusicKitManager.shared.setUserToken("health-user-token")
        defer {
            if let origHealthToken, !origHealthToken.isEmpty {
                MusicKitManager.shared.setUserToken(origHealthToken)
            } else {
                MusicKitManager.shared.clearUserToken()
            }
        }
        BridgeMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/v1/me/storefront" {
                return (200, self.jsonBytes(["data": [["id": "ru", "attributes": ["defaultLanguageTag": "ru"]]]]), nil)
            }
            return (200, self.jsonBytes(["data": []]), nil)
        }

        AccountHealthService.shared.invalidateCache()
        let healthAuth = await AccountHealthService.shared.checkAccountHealth(forceRefresh: true)
        XCTAssertFalse(healthAuth.status.isEmpty)
        XCTAssertNotNil(healthAuth.dictionary["status"])
        // Cached hit
        let healthCached = await AccountHealthService.shared.checkAccountHealth(forceRefresh: false)
        XCTAssertEqual(healthCached.status, healthAuth.status)

        MusicKitManager.shared.clearUserToken()
        AccountHealthService.shared.invalidateCache()
        let healthNoToken = await AccountHealthService.shared.checkAccountHealth(forceRefresh: true)
        XCTAssertEqual(healthNoToken.status, "not_authorized")
    }
}
