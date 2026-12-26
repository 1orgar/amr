//
//  CoverageGapClosureCloudAndCuratorDeepTests.swift
//  AMRMacTests
//
//  Deep unit tests for NativeMusicCuratorService (+TrackMixAndLLM, +SessionCuration, +SemanticPlanner),
//  CloudSettingsSyncService, CloudCatalogService (+ExploreFeed), MusicKitManager (+LocalTrackLookup,
//  +LibraryAlbums, +CatalogResolution, +StagingState), QueueManager+TrackMatching, ArtworkService,
//  LibraryService (+ArtistsAndAlbums, +Removals, +CloudPlaylistSync), PlaybackRouter (+AlbumsAndCards,
//  +Cloud, +Stations, +SearchResults), and MusicBridge.
//

import AppKit
import CryptoKit
import Foundation
import ScriptingBridge
import XCTest
@testable import AMRMac

private final class DeepCloudCuratorURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data, [String: String]?))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (code, data, headers) = Self.handler?(request) ?? (200, Data("{\"data\":[]}".utf8), nil)
        let url = request.url ?? URL(string: "https://api.music.apple.com")!
        if let resp = HTTPURLResponse(
            url: url,
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: headers ?? ["Content-Type": "application/json"]
        ) {
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@objc private final class CuratorMockMusicApp: NSObject, MusicApplicationProtocol {
    var playerState: MusicEPlS = .playing
    var playerPosition: Double = 42.0
    var soundVolume: Int = 100
    var shuffleEnabled: Bool = false
    var songRepeat: MusicERpt = .off
    var EQEnabled: Bool = false
    var currentTrack: SBObject? = nil
    var currentPlaylist: SBObject? = nil

    func playlists() -> SBElementArray { SBElementArray() }
    func tracks() -> SBElementArray { SBElementArray() }
    func playpause() {}
    func playOnce(_ once: Bool) { playerState = .playing }
    func pause() { playerState = .paused }
    func stop() { playerState = .stopped }
    func nextTrack() {}
    func previousTrack() {}
    func backTrack() {}
}

final class CoverageGapClosureCloudAndCuratorDeepTests: XCTestCase {

    private var savedMKSession: URLSession!
    private var savedCatalogSession: URLSession!
    private var savedUserToken: String?
    private var savedUrlOpener: ((URL) -> Bool)?

    override func setUp() {
        super.setUp()
        savedMKSession = MusicKitManager.shared.session
        savedCatalogSession = CloudCatalogService.shared.session
        savedUserToken = MusicKitManager.shared.getUserToken()
        savedUrlOpener = PlaybackRouter.shared.urlOpener

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [DeepCloudCuratorURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        MusicKitManager.shared.session = mockSession
        CloudCatalogService.shared.session = mockSession
        MusicKitManager.shared.setPrivateKeyForTesting(P256.Signing.PrivateKey())
    }

    override func tearDown() {
        QueueManager.shared.stopQueueMonitoring()
        DeepCloudCuratorURLProtocol.handler = nil
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
        PlaybackRouter.shared.urlOpener = savedUrlOpener
        PlaybackRouter.clearDirectSeedMismatchesForTesting()
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = nil
        MusicAppProvider.shared.mockMusicAppForTesting = nil
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = nil
        ArtworkService.shared.safeArtworkFetcher.mockFetchHandlerForTesting = nil
        MusicKitManager.shared.session = savedMKSession
        CloudCatalogService.shared.session = savedCatalogSession
        if let tok = savedUserToken, !tok.isEmpty {
            MusicKitManager.shared.setUserToken(tok)
        } else {
            MusicKitManager.shared.clearUserToken()
        }
        MusicKitManager.shared.clearUnstageableCatalogIdsForTesting()
        MusicKitManager.shared.clearRecentlyAddedAlbumsForTesting()
        MusicKitManager.directInspectionCacheLock.withLock {
            MusicKitManager.directInspectionCache.removeAll()
        }
        MusicKitManager.localizedTitlesCacheLock.withLock {
            MusicKitManager.localizedTitlesCache.removeAll()
        }
        CloudCatalogService.shared.invalidateExploreFeedCache()
        PlaybackStateStore.shared.resetPlaybackState()
        PlaybackStateStore.shared.invalidateStatusCache()
        PlaybackStateStore.shared.invalidateQueueCache()
        super.tearDown()
    }

    private func jsonData(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
    }

    private func makeTinyJPEG() -> Data {
        let img = NSImage(size: NSSize(width: 8, height: 8))
        img.lockFocus()
        NSColor.systemTeal.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 8, height: 8)).fill()
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [:]) else {
            return Data([0xFF, 0xD8, 0xFF, 0xD9])
        }
        return jpeg
    }

    // MARK: - 1. NativeMusicCuratorService (+SemanticPlanner, +SessionCuration, +TrackMixAndLLM) & CloudSettingsSyncService

    func testCuratorSemanticPlannerTrackMixFallbacksAndCloudSettingsSync() async throws {
        MusicAppProvider.shared.mockMusicAppForTesting = CuratorMockMusicApp()
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        // A. SemanticPlanner branches: incomplete prefix, known artist profile, unknown artist, blended primary × secondary, low-score custom
        let incompletePlan = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(for: "в стиле гуппы", preferEnglish: false)
        XCTAssertGreaterThanOrEqual(incompletePlan.confidenceScore, 0.85)
        let incompleteEnPlan = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(for: "in the style of", preferEnglish: true)
        XCTAssertTrue(incompleteEnPlan.title.contains("AI"))

        let knownArtistPlan = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(for: "в стиле группы tool", preferEnglish: false)
        XCTAssertGreaterThanOrEqual(knownArtistPlan.confidenceScore, 0.90)
        let knownArtistEnPlan = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(for: "sounds like daft punk", preferEnglish: true)
        XCTAssertFalse(knownArtistEnPlan.seedQueries.isEmpty)

        let unknownArtistPlan = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(for: "в стиле группы zzzxxyyband", preferEnglish: false)
        XCTAssertTrue(unknownArtistPlan.title.contains("Zzzxxyyband"))
        let unknownArtistEnPlan = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(for: "in the style of zzzxxyyband", preferEnglish: true)
        XCTAssertTrue(unknownArtistEnPlan.title.contains("Zzzxxyyband"))

        let blendedPlanRu = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(
            for: "ночной джаз саксофон фортепиано и космический эмбиент электроника синтезатор",
            preferEnglish: false
        )
        XCTAssertFalse(blendedPlanRu.seedQueries.isEmpty)
        let blendedPlanEn = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(
            for: "midnight jazz saxophone piano ambient space synth",
            preferEnglish: true
        )
        XCTAssertFalse(blendedPlanEn.tags.isEmpty)

        let customLowScore = NativeMusicCuratorService.shared.buildNaturalLanguagePlan(
            for: "qwertypoiuy12345",
            preferEnglish: true
        )
        XCTAssertFalse(customLowScore.seedQueries.isEmpty)

        let emptyCurated = await NativeMusicCuratorService.shared.buildCuratedPlan(for: "   ", preferEnglish: true, allowFoundationModels: false)
        XCTAssertEqual(emptyCurated.confidenceScore, 1.0)

        // B. Quality tier sorting & wave interleaving + semantic cosine flow ordering
        let rawBucketSongs: [[String: Any]] = [
            ["id": "1001", "name": "Song Alpha", "artist": "Artist One", "audio_variants": ["lossy-stereo"]],
            ["id": "1002", "name": "Song Beta (Remastered)", "artist": "Artist Two", "audio_variants": ["hi-res-lossless"], "is_apple_digital_master": true],
            ["id": "1003", "name": "Song Gamma", "artist": "Artist Three", "audio_variants": ["lossless"]],
            ["id": "1004", "name": "Song Delta", "artist": "Artist Four"],
            ["id": "1005", "name": "SongBetaEdition", "artist": "Artist Two", "audio_variants": ["lossless"]]
        ]
        let prioritized = NativeMusicCuratorService.prioritizeBucketSongsByQuality(rawBucketSongs, shuffleWithinTiers: true)
        XCTAssertEqual(prioritized.first?["id"] as? String, "1002")

        let wave = NativeMusicCuratorService.shared.filterAndInterleaveWaveSongs(
            queryBuckets: [(0, rawBucketSongs, []), (1, rawBucketSongs, [])],
            excluding: [TrackInfo(id: "1001", name: "Song Alpha", artist: "Artist One")],
            maxCount: 10
        )
        XCTAssertFalse(wave.contains(where: { ($0["id"] as? String) == "1001" }))

        // C. curateMusicSession & curateSessionFromTrack — both rich catalog response AND offline local-library fallback
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = {
            [
                ITLibraryItemSnapshot(
                    persistentIDHex: "1122334455667788",
                    syntheticTrackId: 5_000_501,
                    title: "Local Audiophile Jazz",
                    artist: "Miles Davis",
                    album: "Kind of Blue",
                    durationSeconds: 320.0,
                    isFileTrack: true,
                    hasEmbeddedArtwork: false,
                    addedTimestamp: 1_700_000_100
                ),
                ITLibraryItemSnapshot(
                    persistentIDHex: "8877665544332211",
                    syntheticTrackId: 5_000_502,
                    title: "Local Ambient Drift",
                    artist: "Brian Eno",
                    album: "Apollo",
                    durationSeconds: 290.0,
                    isFileTrack: true,
                    hasEmbeddedArtwork: false,
                    addedTimestamp: 1_700_000_200
                )
            ]
        }
        _ = LibraryService.shared.getLibrarySongs(forceRefresh: true)

        // First: catalog returns 0 songs -> exercises Fallback 1 (alternate storefront) & Fallback 2 (local library fallback!)
        DeepCloudCuratorURLProtocol.handler = { _ in
            (200, Data(#"{"results":{}}"#.utf8), nil)
        }
        let offlineSession = await NativeMusicCuratorService.shared.curateMusicSession(prompt: "ночной джаз", storefront: "ru")
        XCTAssertEqual(offlineSession["status"] as? String, "ok")
        XCTAssertEqual((offlineSession["songs"] as? [[String: Any]])?.count, 2)

        let offlineTrackMix = await NativeMusicCuratorService.shared.curateSessionFromTrack(
            name: "So What",
            artist: "Miles Davis",
            album: "Kind of Blue",
            storefront: "ru"
        )
        XCTAssertEqual(offlineTrackMix["status"] as? String, "ok")
        XCTAssertEqual((offlineTrackMix["songs"] as? [[String: Any]])?.count, 2)

        // Second: catalog returns artists (genre), albums (releaseDate + traits), and songs -> exercises full enrichment & album dedup
        DeepCloudCuratorURLProtocol.handler = { [weak self] _ in
            guard let self else { return (200, Data("{}".utf8), nil) }
            let payload: [String: Any] = [
                "results": [
                    "artists": [
                        "data": [[
                            "id": "a1",
                            "type": "artists",
                            "attributes": ["name": "Miles Davis", "genreNames": ["Jazz"]]
                        ]]
                    ],
                    "albums": [
                        "data": [
                            [
                                "id": "1440701",
                                "type": "albums",
                                "attributes": [
                                    "name": "Kind of Blue",
                                    "artistName": "Miles Davis",
                                    "releaseDate": "1959-08-17",
                                    "audioTraits": ["lossless"],
                                    "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/a/{w}x{h}bb.jpg"]
                                ]
                            ],
                            [
                                "id": "1440702",
                                "type": "albums",
                                "attributes": [
                                    "name": "Kind of Blue",
                                    "artistName": "Miles Davis",
                                    "releaseDate": "1959-08-17",
                                    "audioTraits": ["hi-res-lossless", "digital-master"],
                                    "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/b/{w}x{h}bb.jpg"]
                                ]
                            ]
                        ]
                    ],
                    "songs": [
                        "data": (1...8).map { i in
                            [
                                "id": "164080\(i)",
                                "type": "songs",
                                "attributes": [
                                    "name": "Jazz Piece \(i)",
                                    "artistName": "Artist \(i)",
                                    "albumName": "Session \(i)",
                                    "durationInMillis": 240_000,
                                    "audioTraits": i % 2 == 0 ? ["hi-res-lossless"] : ["lossless"],
                                    "playParams": ["id": "164080\(i)", "kind": "song"]
                                ]
                            ] as [String: Any]
                        }
                    ]
                ]
            ]
            return (200, self.jsonData(payload), nil)
        }
        let onlineTrackMix = await NativeMusicCuratorService.shared.curateSessionFromTrack(
            name: "So What",
            artist: "Miles Davis",
            album: "Kind of Blue",
            storefront: "us"
        )
        XCTAssertGreaterThanOrEqual((onlineTrackMix["songs"] as? [[String: Any]])?.count ?? 0, 6)
        XCTAssertEqual((onlineTrackMix["albums"] as? [[String: Any]])?.count, 1)

        // D. CloudSettingsSyncService two-way folder sync, status descriptions & local state refresh
        let syncSvc = CloudSettingsSyncService.shared
        let prevEnabled = syncSvc.isEnabled
        let prevCustomFolder = syncSvc.customFolderPath
        let tempSyncDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amr_cloud_sync_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempSyncDir, withIntermediateDirectories: true)
        defer {
            syncSvc.isEnabled = prevEnabled
            syncSvc.customFolderPath = prevCustomFolder
            try? FileManager.default.removeItem(at: tempSyncDir)
        }

        syncSvc.customFolderPath = tempSyncDir.path
        syncSvc.isEnabled = false
        _ = syncSvc.statusDescription(isEn: true)
        _ = syncSvc.statusDescription(isEn: false)

        let syncExp = expectation(description: "CloudSettingsSyncService.syncNow")
        syncSvc.syncNow(reason: "unit_test") { result in
            if case .failure(let err) = result {
                XCTFail("Expected syncNow success, got \(err)")
            }
            syncExp.fulfill()
        }
        await fulfillment(of: [syncExp], timeout: 5.0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: syncSvc.resolvedSyncFileURL().path))

        syncSvc.isEnabled = true
        let summaryDict = syncSvc.statusSummaryDictionary()
        XCTAssertEqual(summaryDict["provider"] as? String, "custom_folder")
        _ = syncSvc.statusDescription(isEn: true)
        _ = syncSvc.statusDescription(isEn: false)
        syncSvc.broadcastLocalStateRefresh(dspChanged: true, roomChanged: true, normalizationPolicyChanged: true)

        // Corrupt remote file -> exercises error catch branch & warning statusDescription
        try Data("NOT_VALID_JSON{{{".utf8).write(to: syncSvc.resolvedSyncFileURL())
        let errExp = expectation(description: "CloudSettingsSyncService.syncNow corrupt")
        syncSvc.syncNow(reason: "corrupt_test") { _ in
            errExp.fulfill()
        }
        await fulfillment(of: [errExp], timeout: 5.0)
        XCTAssertTrue(syncSvc.statusDescription(isEn: true).hasWarning)
        XCTAssertTrue(syncSvc.statusDescription(isEn: false).hasWarning)
    }

    // MARK: - 2. MusicKitManager (+LocalTrackLookup, +LibraryAlbums, +CatalogResolution, +StagingState) & ExploreFeed

    func testMusicKitLocalLookupLibraryAlbumsCatalogResolutionAndExploreFeed() async {
        MusicAppProvider.shared.mockMusicAppForTesting = CuratorMockMusicApp()
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false
        MusicKitManager.shared.setUserToken("mk-deep-token")

        // A. MusicKitManager+LocalTrackLookup: findTrackDatabaseIdDetailedInMusicApp & harvestStagedQueueTrackDbIdsFromLibraryTailSync
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("set cutoffDate to (current date)") {
                let outer = NSAppleEventDescriptor.list()
                let r1 = NSAppleEventDescriptor.list()
                r1.insert(NSAppleEventDescriptor(int32: 611), at: 1)
                r1.insert(NSAppleEventDescriptor(string: "Prove"), at: 2)
                r1.insert(NSAppleEventDescriptor(string: "ONE OK ROCK"), at: 3)
                r1.insert(NSAppleEventDescriptor(string: "Luxury Disease"), at: 4)
                r1.insert(NSAppleEventDescriptor(double: 238.0), at: 5)
                outer.insert(r1, at: 1)

                let r2 = NSAppleEventDescriptor.list()
                r2.insert(NSAppleEventDescriptor(int32: 612), at: 1)
                r2.insert(NSAppleEventDescriptor(string: "Pending Head Song"), at: 2)
                r2.insert(NSAppleEventDescriptor(string: "Head Artist"), at: 3)
                r2.insert(NSAppleEventDescriptor(string: "Head Album"), at: 4)
                r2.insert(NSAppleEventDescriptor(double: 195.0), at: 5)
                outer.insert(r2, at: 2)
                return outer
            }
            if script.contains("set outRows to {}") {
                let rows = [
                    "lib_cloud||AMR||609||AMR||Prove (Live)||AMR||ONE OK ROCK||AMR||Live Tour",
                    "lib_file||AMR||610||AMR||Prove||AMR||ONE OK ROCK & Friends||AMR||Luxury Disease"
                ]
                return NSAppleEventDescriptor(string: rows.joined(separator: "\n"))
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        let foundDetailed = MusicKitManager.shared.findTrackDatabaseIdDetailedInMusicApp(
            name: "Prove",
            artist: "ONE OK ROCK",
            preferredDbId: 610,
            checkSubscriptionPlaylists: true,
            alternateTitles: ["プルーブ"],
            alternateArtists: ["ワンオクロック"]
        )
        XCTAssertEqual(foundDetailed?.dbId, 610)
        XCTAssertEqual(foundDetailed?.isDownloadedFile, true)

        PlaybackStateStore.shared.recordPendingStagedCatalogTrack(
            catalogId: "1640099612",
            name: "Pending Head Song",
            artist: "Head Artist",
            album: "Head Album"
        )
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [
                TrackInfo(id: "1640099611", numericId: nil, name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238, isLocal: false, catalogId: "1640099611")
            ]
        }
        let harvested = MusicKitManager.shared.harvestStagedQueueTrackDbIdsFromLibraryTailSync()
        XCTAssertGreaterThanOrEqual(harvested, 1)

        // B. MusicKitManager+LibraryAlbums: 500 on include=catalog -> retry without include -> 200 + pagination + mergeRecentlyAdded
        MusicKitManager.shared.recordAddedAlbumToLibrary(
            albumId: "1640000900",
            name: "Luxury Disease",
            artist: "ONE OK ROCK",
            artwork: "https://is1-ssl.mzstatic.com/image/thumb/Music112/v4/cover.jpg",
            trackCount: 15
        )
        XCTAssertTrue(MusicKitManager.shared.isExplicitlyAddedAlbumInSession(albumId: "1640000900", name: "Luxury Disease", artist: "ONE OK ROCK"))
        XCTAssertTrue(MusicKitManager.shared.isAlbumInLibraryOrRecentlyAdded(albumId: "", name: "Luxury Disease - Single", artist: "ONE OK ROCK"))

        final class AlbumAttemptBox: @unchecked Sendable { var count = 0 }
        let albBox = AlbumAttemptBox()
        DeepCloudCuratorURLProtocol.handler = { [weak self] req in
            guard let self else { return (200, Data("{}".utf8), nil) }
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path.contains("/v1/me/library/albums") {
                albBox.count += 1
                if albBox.count == 1 && query.contains("include=catalog") {
                    return (500, Data(), nil) // triggers retry without include=catalog!
                }
                let body: [String: Any] = [
                    "data": [
                        [
                            "id": "l.alb01",
                            "type": "library-albums",
                            "attributes": [
                                "name": "Ambitions",
                                "artistName": "ONE OK ROCK",
                                "releaseDate": "2017-01-13",
                                "trackCount": 14,
                                "genreNames": ["Rock"],
                                "dateAdded": "2025-05-01T10:20:30.123Z",
                                "playParams": ["id": "l.alb01", "isLibrary": true, "catalogId": "1191659001"],
                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/Music111/v4/{w}x{h}bb.jpg"]
                            ],
                            "relationships": [
                                "catalog": [
                                    "data": [[
                                        "id": "1191659001",
                                        "attributes": [
                                            "trackCount": 14,
                                            "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/Music111/v4/{w}x{h}bb.jpg"]
                                        ]
                                    ]]
                                ]
                            ]
                        ]
                    ]
                ]
                return (200, self.jsonData(body), nil)
            }
            if path.contains("/songs/1640777001") {
                let lang = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "l" })?.value ?? "en-US"
                let locTitle = lang.lowercased().hasPrefix("ja") ? "閃光" : "Senkou"
                let body: [String: Any] = [
                    "data": [[
                        "id": "1640777001",
                        "type": "songs",
                        "attributes": [
                            "name": locTitle,
                            "artistName": "[Alexandros]",
                            "playParams": ["id": "1640777001", "kind": "song"]
                        ]
                    ]]
                ]
                return (200, self.jsonData(body), nil)
            }
            if path.hasSuffix("/search") && query.contains("Senkou") {
                // Returns CJK title so crossScriptCandidates -> resolveCatalogSongTitleVariants wins!
                let body: [String: Any] = [
                    "results": [
                        "songs": [
                            "data": [[
                                "id": "1640777001",
                                "type": "songs",
                                "attributes": [
                                    "name": "閃光",
                                    "artistName": "[Alexandros]",
                                    "playParams": ["id": "1640777001", "kind": "song"]
                                ]
                            ]]
                        ]
                    ]
                ]
                return (200, self.jsonData(body), nil)
            }
            if path.contains("/rss/") || req.url?.host?.contains("applemarketingtools") == true {
                let rss: [String: Any] = [
                    "feed": [
                        "results": [[
                            "id": "1640000112",
                            "name": "Prove",
                            "artistName": "ONE OK ROCK",
                            "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/a/100x100bb.jpg",
                            "url": "https://music.apple.com/us/album/1640000100?i=1640000112"
                        ]]
                    ]
                ]
                return (200, self.jsonData(rss), nil)
            }
            return (200, Data(#"{"data":[]}"#.utf8), nil)
        }

        MusicKitManager.shared.invalidateUserLibraryAlbumsCache()
        let userAlbums = await MusicKitManager.shared.fetchUserLibraryAlbums(forceRefresh: true)
        XCTAssertGreaterThanOrEqual(userAlbums.count, 2)
        XCTAssertNotNil(MusicKitManager.shared.getCachedUserLibraryAlbumMatch(albumId: "1191659001", name: "Ambitions", artist: "ONE OK ROCK"))

        // C. MusicKitManager+CatalogResolution cross-script candidate resolution & StagingState helpers
        let crossResolved = await MusicKitManager.shared.resolveAlternateCatalogSongs(
            catalogId: nil,
            name: "Senkou",
            artist: "[Alexandros]",
            excludingIds: []
        )
        XCTAssertEqual(crossResolved.first?.id, "1640777001")

        MusicKitManager.shared.markUnstageableCatalogId("1640999000")
        XCTAssertTrue(MusicKitManager.shared.isUnstageableCatalogId("1640999000"))
        MusicKitManager.shared.recordPreferredAlternateCatalogSong(
            for: "1640999001",
            alternate: (id: "1640999000", name: "Bad Alt", artist: "Artist")
        )
        // Because `1640999000` is marked unstageable, `preferredAlternateCatalogSong` evicts it!
        XCTAssertNil(MusicKitManager.shared.preferredAlternateCatalogSong(for: "1640999001"))
        MusicKitManager.shared.unmarkUnstageableCatalogId("1640999000")
        XCTAssertFalse(MusicKitManager.shared.isUnstageableCatalogId("1640999000"))
        MusicKitManager.recordConfirmedStagedCatalogIds(["1640000112"])
        MusicKitManager.clearRecentlyStagedCatalogIds()

        // D. CloudCatalogService.getExploreFeed (signed-in + cached hit + signed-out fallback)
        CloudCatalogService.shared.invalidateExploreFeedCache()
        let feedSignedIn = await CloudCatalogService.shared.getExploreFeed(country: "ru")
        XCTAssertNotNil(feedSignedIn["hero_cards"])
        let feedCached = await CloudCatalogService.shared.getExploreFeed(country: "ru")
        XCTAssertNotNil(feedCached["genres"])

        MusicKitManager.shared.clearUserToken()
        CloudCatalogService.shared.invalidateExploreFeedCache()
        let feedSignedOut = await CloudCatalogService.shared.getExploreFeed(country: "us")
        XCTAssertNotNil(feedSignedOut["top_albums"])
    }

    // MARK: - 3. ArtworkService, LibraryService (+ArtistsAndAlbums, +Removals, +CloudPlaylistSync), Routing & TrackMatching

    func testArtworkLibraryArtistsAlbumsRemovalsRoutingAndSeedRecovery() async {
        MusicAppProvider.shared.mockMusicAppForTesting = CuratorMockMusicApp()
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false
        let jpeg = makeTinyJPEG()

        // A. ArtworkService SSRF guard matrix + Track / LocalAlbum / Playlist artwork caches
        XCTAssertTrue(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/a.jpg")!))
        XCTAssertTrue(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "http://is1.mzstatic.com/image/thumb/a.jpg")!))
        XCTAssertTrue(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://music.apple.com/cover.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "http://music.apple.com/cover.jpg")!)) // http non-mzstatic rejected
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://127.0.0.1/cover.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://localhost/cover.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://user:pass@is1-ssl.mzstatic.com/a.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://is1-ssl.mzstatic.com:8443/a.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "ftp://is1-ssl.mzstatic.com/a.jpg")!))

        ArtworkService.shared.clearTrackArtworkCache()
        final class ArtScriptBox: @unchecked Sendable { var returnBytes = true }
        let artBox = ArtScriptBox()
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("raw data of artwork 1") {
                if artBox.returnBytes {
                    return NSAppleEventDescriptor(descriptorType: 0x74647461, data: jpeg)
                }
                return NSAppleEventDescriptor.null()
            }
            if script.contains("set deletedCount to 0") {
                return NSAppleEventDescriptor(int32: 2)
            }
            if script.contains("foundTrack") {
                return NSAppleEventDescriptor(string: "ok||AMR||701||AMR||Prove||AMR||ONE OK ROCK||AMR||Luxury Disease||AMR||238.0")
            }
            if script.contains("every playlist") {
                let list = NSAppleEventDescriptor.list()
                list.insert(NSAppleEventDescriptor(string: "На старт!|||25"), at: 1)
                list.insert(NSAppleEventDescriptor(string: "Мои любимые треки|||30"), at: 2)
                return list
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        // Fetch track 701 artwork -> populates track_701 & local_alb_luxury disease_one ok rock
        let art701 = ArtworkService.shared.getTrackArtwork(id: 701, album: "Luxury Disease", artist: "ONE OK ROCK & Guest")
        XCTAssertNotNil(art701)
        XCTAssertNotNil(ArtworkService.shared.getCachedLocalAlbumArtwork(album: "Luxury Disease", artist: "ONE OK ROCK feat. Someone"))
        // Track 702 of same album hits Fast Path 1 (local album cache) without AppleScript!
        let art702 = ArtworkService.shared.getTrackArtwork(id: 702, album: "Luxury Disease", artist: "ONE OK ROCK")
        XCTAssertNotNil(art702)
        XCTAssertFalse(ArtworkService.shared.getTrackArtworkDataUri(id: 701).isEmpty)

        // Negative track & negative synthetic track artwork
        artBox.returnBytes = false
        XCTAssertNil(ArtworkService.shared.getTrackArtwork(id: 703, album: "NoCoverAlbum", artist: "Unknown"))
        XCTAssertTrue(ArtworkService.shared.isKnownMissingTrackArtwork(id: 703))
        XCTAssertNil(ArtworkService.shared.getTrackArtwork(id: 5_000_999, album: "SynthNoArt", artist: "Unknown"))

        // Playlist artwork positive & negative cache
        artBox.returnBytes = true
        XCTAssertNotNil(ArtworkService.shared.getPlaylistArtwork(name: "Audiophile Playlist"))
        artBox.returnBytes = false
        XCTAssertNil(ArtworkService.shared.getPlaylistArtwork(name: "Missing Art Playlist"))
        XCTAssertNil(ArtworkService.shared.getPlaylistArtwork(name: "Missing Art Playlist")) // negative cache hit
        ArtworkService.shared.clearTrackArtworkCache(id: 701)

        // B. LibraryService+ArtistsAndAlbums, +CloudPlaylistSync & +Removals (with active queue detachment)
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = {
            [
                ITLibraryItemSnapshot(
                    persistentIDHex: "AA00000000000701",
                    syntheticTrackId: 5_000_701,
                    title: "Prove",
                    artist: "ONE OK ROCK",
                    album: "Luxury Disease",
                    durationSeconds: 238.0,
                    isFileTrack: true,
                    hasEmbeddedArtwork: true,
                    addedTimestamp: 1_700_100_000
                ),
                ITLibraryItemSnapshot(
                    persistentIDHex: "AA00000000000702",
                    syntheticTrackId: 5_000_702,
                    title: "Vandalize",
                    artist: "ONE OK ROCK feat. Brendon Urie",
                    album: "Luxury Disease",
                    durationSeconds: 204.0,
                    isFileTrack: true,
                    hasEmbeddedArtwork: true,
                    addedTimestamp: 1_700_200_000
                )
            ]
        }
        _ = MusicBridge.shared.getLibrarySongs(forceRefresh: true)
        let artists = MusicBridge.shared.getLibraryArtists(forceRefresh: false)
        XCTAssertGreaterThanOrEqual(artists.count, 1)
        XCTAssertFalse(LibraryService.artistMatchesLibraryTarget(trackArtist: "Queens of the Stone Age", targetArtist: "Queen"))
        XCTAssertTrue(LibraryService.artistMatchesLibraryTarget(trackArtist: "ONE OK ROCK feat. Brendon Urie", targetArtist: "Brendon Urie"))

        let artistDetail = MusicBridge.shared.getLibraryArtistDetail(artist: "ONE OK ROCK")
        XCTAssertEqual(artistDetail.trackCount, 2)
        let libAlbums = MusicBridge.shared.getLibraryAlbums(forceRefresh: false)
        XCTAssertEqual(libAlbums.count, 1)
        let albTracks = MusicBridge.shared.getLibraryAlbumTracks(album: "Luxury Disease", artist: "ONE OK ROCK")
        XCTAssertEqual(albTracks.count, 2)

        MusicKitManager.shared.recordAddedAlbumToLibrary(
            albumId: "1640000100",
            name: "Luxury Disease",
            artist: "ONE OK ROCK",
            artwork: "https://is1-ssl.mzstatic.com/image/thumb/cover/600x600bb.jpg",
            trackCount: 15
        )
        let recentLib = MusicBridge.shared.getLibraryRecent(limitAlbums: 10, limitSongs: 10, forceRefresh: false)
        XCTAssertGreaterThanOrEqual(recentLib.albums.count, 1)

        // CloudPlaylistSync aliases
        XCTAssertTrue(LibraryService.playlistsSharePersonalMixAlias("Get Up! Mix", "На старт!"))
        XCTAssertFalse(LibraryService.canonicalPersonalMixAliases(for: "Chill Mix").isEmpty)
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = nil
        LibraryService.shared.invalidatePlaylistsCache()
        let matchedMix = LibraryService.shared.findMatchingLocalPlaylist(id: nil, name: "Get Up! Mix")
        XCTAssertEqual(matchedMix?.name, "На старт!")

        // Removals while tracks are in `activeCustomQueue`
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.isUserPaused = true
            PlaybackStateStore.shared.activeCustomQueueIndex = 1
            PlaybackStateStore.shared.activeCustomQueue = [
                TrackInfo(id: "5000701", numericId: 5_000_701, name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238, isLocal: true),
                TrackInfo(id: "5000702", numericId: 5_000_702, name: "Vandalize", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 204, isLocal: true)
            ]
        }
        let deletedCount = MusicBridge.shared.removeAlbumFromLibrary(albumId: "1640000100", name: "Luxury Disease", artist: "ONE OK ROCK")
        XCTAssertGreaterThanOrEqual(deletedCount, 1)

        // C. PlaybackRouter URL Security Matrix, Albums, HeroCards, Stations, Cloud & QueueManager+TrackMatching cold variant recovery
        XCTAssertTrue(PlaybackRouter.isAllowedMusicAppURL(URL(string: "music://music.apple.com/ru/album/1640000100")!))
        XCTAssertTrue(PlaybackRouter.isAllowedMusicAppURL(URL(string: "itmss://itunes.apple.com/album/123")!))
        XCTAssertTrue(PlaybackRouter.isAllowedMusicAppURL(URL(string: "music://ra.1640000112")!))
        XCTAssertTrue(PlaybackRouter.isAllowedMusicAppURL(URL(string: "music:///station/ra.123")!))
        XCTAssertFalse(PlaybackRouter.isAllowedMusicAppURL(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(PlaybackRouter.isAllowedMusicAppURL(URL(string: "ssh://root@192.168.1.1")!))
        XCTAssertFalse(PlaybackRouter.isAllowedMusicAppURL(URL(string: "https://evil.example.com/album/1")!))
        XCTAssertFalse(PlaybackRouter.isAllowedMusicAppURL(URL(string: "music://music.apple.com:8080/album/1")!))

        var openedURLs: [String] = []
        PlaybackRouter.shared.urlOpener = { u in
            openedURLs.append(u.absoluteString)
            return true
        }
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("https://music.apple.com/us/album/1640000100"))
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("ra.1640000112"))
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("/station/ra.985480047"))
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("album/1640000100"))
        XCTAssertFalse(PlaybackRouter.shared.openMusicUrl("javascript:alert(1)"))
        XCTAssertFalse(PlaybackRouter.shared.openMusicUrl("https://attacker.com/x"))

        // Queue label formatting helpers
        XCTAssertEqual(PlaybackRouter.formatSearchQueuePlaylistName(query: "Tool", explicitQueueName: "Очередь", preferEnglish: true), "Search: Tool")
        XCTAssertEqual(PlaybackRouter.formatSearchQueuePlaylistName(query: nil, curatorPrompt: "Ночной джаз", preferEnglish: false), "✨ Ночной джаз")
        XCTAssertTrue(PlaybackRouter.resolveSavedQueuePlaylistName(explicitName: nil, activeQueueName: "AMR Queue", activeSearchQuery: nil, activeCuratorPrompt: nil, preferEnglish: true).contains("AMR Queue"))

        // PlaybackRouter.playCloud local track fast path (lines 69-173)
        let localCloudOk = await PlaybackRouter.shared.playCloud(
            url: nil,
            id: "701",
            name: "Prove",
            artist: "ONE OK ROCK",
            numericId: 701,
            isLocal: true
        )
        XCTAssertTrue(localCloudOk)

        // PlaybackRouter.playStation & playHeroCard branches
        MusicKitManager.shared.setUserToken("station-token")
        DeepCloudCuratorURLProtocol.handler = { [weak self] req in
            guard let self else { return (200, Data("{}".utf8), nil) }
            let path = req.url?.path ?? ""
            if path.contains("/stations") || path.contains("/recommendations") {
                let body: [String: Any] = [
                    "data": [
                        [
                            "id": "ra.u-12345",
                            "type": "stations",
                            "attributes": [
                                "name": "Kirill's Station",
                                "url": "https://music.apple.com/ru/station/kirill/ra.u-12345"
                            ]
                        ],
                        [
                            "id": "ra.u-67890",
                            "type": "stations",
                            "attributes": [
                                "name": "Discovery Station",
                                "url": "https://music.apple.com/ru/station/discovery/ra.u-67890"
                            ]
                        ]
                    ]
                ]
                return (200, self.jsonData(body), nil)
            }
            if path.hasSuffix("/playlists/pl.favorites123/tracks") {
                let body: [String: Any] = [
                    "data": [[
                        "id": "1640555001",
                        "type": "songs",
                        "attributes": [
                            "name": "Prove",
                            "artistName": "ONE OK ROCK",
                            "albumName": "Luxury Disease",
                            "durationInMillis": 238_000,
                            "playParams": ["id": "1640555001", "kind": "song"]
                        ]
                    ]]
                ]
                return (200, self.jsonData(body), nil)
            }
            if path.contains("/playlists/pl.favorites123") {
                let body: [String: Any] = [
                    "data": [[
                        "id": "pl.favorites123",
                        "type": "playlists",
                        "attributes": ["name": "В моём вкусе"],
                        "relationships": [
                            "tracks": [
                                "data": [[
                                    "id": "1640555001",
                                    "type": "songs",
                                    "attributes": [
                                        "name": "Prove",
                                        "artistName": "ONE OK ROCK",
                                        "albumName": "Luxury Disease",
                                        "durationInMillis": 238_000,
                                        "playParams": ["id": "1640555001", "kind": "song"]
                                    ]
                                ]]
                            ]
                        ]
                    ]]
                ]
                return (200, self.jsonData(body), nil)
            }
            if path.contains("/songs/1640555001") {
                let body: [String: Any] = [
                    "data": [[
                        "id": "1640555001",
                        "type": "songs",
                        "attributes": [
                            "name": "紅蓮華",
                            "artistName": "LiSA",
                            "playParams": ["id": "1640555001", "kind": "song"]
                        ]
                    ]]
                ]
                return (200, self.jsonData(body), nil)
            }
            return (200, Data(#"{"data":[]}"#.utf8), nil)
        }

        let repeatStationOk = await PlaybackRouter.shared.playStation(
            url: "https://music.apple.com/ru/playlist/pl.repeat123",
            name: "Сейчас на повторе"
        )
        XCTAssertTrue(repeatStationOk)

        MusicKitManager.shared.setCachedPersonalData(
            MusicKitManager.PersonalDataCache(
                personalStation: StationInfo(id: "ra.u-12345", name: "Kirill's Station", subtitle: "", artwork: "", url: "https://music.apple.com/ru/station/kirill/ra.u-12345", isLive: false, color: "#fa2d48"),
                discoveryStation: StationInfo(id: "ra.u-67890", name: "Discovery Station", subtitle: "", artwork: "", url: "https://music.apple.com/ru/station/discovery/ra.u-67890", isLive: false, color: "#fa2d48")
            )
        )
        let heroDiscoveryOk = await PlaybackRouter.shared.playHeroCard(
            index: 2,
            name: "Станция открытий",
            artist: "Apple Music",
            cardId: "station_discovery",
            url: nil,
            type: "station"
        )
        XCTAssertTrue(heroDiscoveryOk)

        let heroPlaylistOk = await PlaybackRouter.shared.playHeroCard(
            index: 3,
            name: "Chill Mix",
            artist: "Apple Music",
            cardId: "pl.favorites123",
            url: nil,
            type: "playlist"
        )
        XCTAssertTrue(heroPlaylistOk)

        // D. QueueManager+TrackMatching cold CJK variant confirmation inside `tryRecoverMismatchedCloudSeedIfNeeded`
        // Set urlOpener = nil safely because `resolveCatalogSongTitleVariants` returns "紅蓮華", which matches `candidateName` and confirms at line 325 BEFORE stopping or opening any URL!
        PlaybackRouter.shared.urlOpener = nil
        let lisaTrack = TrackInfo(id: "1640555000", name: "Gurenge", artist: "LiSA", album: "LEO-NiNE", duration: 238, isLocal: false, catalogId: "1640555001")
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [lisaTrack]
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.activeTrackTitleVariants = []
            PlaybackStateStore.shared.triedAlternateCloudSeedForCurrentTrack = false
            PlaybackStateStore.shared.alternateCloudSeedAttemptCount = 0
        }
        let recoveryTriggered = QueueManager.shared.tryRecoverMismatchedCloudSeedIfNeeded(
            expected: lisaTrack,
            activeIdx: 0,
            candidateName: "紅蓮華",
            candidateArtist: "LiSA"
        )
        XCTAssertTrue(recoveryTriggered)
        for _ in 0..<25 {
            if PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.currentTrackPlaybackConfirmed }) {
                break
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.currentTrackPlaybackConfirmed })
        XCTAssertEqual(MusicKitManager.shared.preferredAlternateCatalogSong(for: "1640555000")?.id, "1640555001")
    }
}
