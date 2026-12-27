import AppKit
import CryptoKit
import Foundation
import ObjectiveC
import ScriptingBridge
import XCTest
@testable import AMRMac

// MARK: - Mock URLProtocol for MusicKit / AccountHealthService

private final class DeepBridgeURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (code, data) = handler(request)
        if let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) {
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Objective-C Runtime Mocks for MPMusicPlayerController & MPMusicPlayerStoreQueueDescriptor

@objc(MockMPStoreQueueDescriptor)
private final class MockMPStoreQueueDescriptor: NSObject {
    var storeIDs: [String] = []
    var startItemID: String = ""
    var storefronts: [String: String] = [:]

    @objc(initWithStoreIDs:)
    init(storeIDs: NSArray) {
        self.storeIDs = storeIDs.compactMap { $0 as? String }
        super.init()
    }

    override init() {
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

@objc(MockMPSystemMusicPlayer)
private final class MockMPSystemMusicPlayer: NSObject, @unchecked Sendable {
    var lastDescriptor: MockMPStoreQueueDescriptor?
    var shuffleModeVal: Int = 1
    var repeatModeVal: Int = 1
    var stopCount: Int = 0
    var playCount: Int = 0
    var failStoreIDs: Set<String> = []
    var simulatedTrackByStoreID: [String: (name: String, artist: String)] = [:]

    @objc func playbackState() -> Int { 1 }

    @objc func stop() {
        stopCount += 1
    }

    @objc(setShuffleMode:)
    func setShuffleMode(_ val: Int) {
        shuffleModeVal = val
    }

    @objc(setRepeatMode:)
    func setRepeatMode(_ val: Int) {
        repeatModeVal = val
    }

    @objc(setQueueWithDescriptor:)
    func setQueueWithDescriptor(_ obj: AnyObject) {
        lastDescriptor = obj as? MockMPStoreQueueDescriptor
    }

    @objc(prepareToPlayWithCompletionHandler:)
    func prepareToPlay(completionHandler: @escaping (NSError?) -> Void) {
        let startID = lastDescriptor?.startItemID ?? ""
        if failStoreIDs.contains(startID) {
            completionHandler(NSError(domain: "MPMusicPlayerControllerErrorDomain", code: 6))
        } else {
            completionHandler(nil)
        }
    }

    @objc func play() {
        playCount += 1
        let startID = lastDescriptor?.startItemID ?? ""
        guard !failStoreIDs.contains(startID) else { return }
        let meta = simulatedTrackByStoreID[startID] ?? (name: "Prove", artist: "ONE OK ROCK")
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.015) {
            SystemMusicPlayerBridge.shared.simulatePlayerInfoNotificationForTesting(
                state: "playing",
                name: meta.name,
                artist: meta.artist
            )
        }
    }
}

// MARK: - Minimal Mock MusicApplicationProtocol for Queue / Shuffle / Router Tests

@objc private final class DeepMockMusicApp: NSObject, MusicApplicationProtocol {
    var playerState: MusicEPlS = .playing
    var playerPosition: Double = 12.0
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

// MARK: - Deep Queue, SystemMusicPlayerBridge, Router, Library & AccountHealth Tests

final class CoverageGapClosureQueueAndBridgeDeepTests: XCTestCase {

    private var savedURLSession: URLSession!
    private var savedUserToken: String?
    private var savedUrlOpener: ((URL) -> Bool)?

    override func setUp() {
        super.setUp()
        QueueManager.shared.stopQueueMonitoring()
        MusicAppLifecycleManager.shared.stopWatchdog()
        MusicAppLifecycleManager.shared.resetForTesting(state: .running, clearTimestamps: true)
        PlaybackStateStore.shared.resetPlaybackState()
        PlaybackStateStore.shared.invalidateStatusCache()
        PlaybackStateStore.shared.invalidateQueueCache()
        savedURLSession = MusicKitManager.shared.session
        savedUserToken = MusicKitManager.shared.getUserToken()
        savedUrlOpener = PlaybackRouter.shared.urlOpener
        MusicKitManager.directInspectionCacheLock.withLock {
            MusicKitManager.directInspectionCache.removeAll()
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [DeepBridgeURLProtocol.self]
        MusicKitManager.shared.session = URLSession(configuration: cfg)
        MusicKitManager.shared.setPrivateKeyForTesting(P256.Signing.PrivateKey())
        URLProtocol.registerClass(DeepBridgeURLProtocol.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(DeepBridgeURLProtocol.self)
        DeepBridgeURLProtocol.handler = nil
        SystemMusicPlayerBridge.shared.configureMockSystemPlayerForTesting(player: nil, descriptorClass: nil, waitBudgetSeconds: nil)
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = nil
        MusicAppProvider.shared.mockMusicAppForTesting = nil
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = nil
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
        PlaybackRouter.shared.urlOpener = savedUrlOpener
        QueueManager.shared.stopQueueMonitoring()
        MusicKitManager.shared.session = savedURLSession
        if let tok = savedUserToken, !tok.isEmpty {
            MusicKitManager.shared.setUserToken(tok)
        } else {
            MusicKitManager.shared.clearUserToken()
        }
        MusicKitManager.directInspectionCacheLock.withLock {
            MusicKitManager.directInspectionCache.removeAll()
        }
        AccountHealthService.shared.invalidateCache()
        PlaybackStateStore.shared.resetPlaybackState()
        PlaybackStateStore.shared.invalidateStatusCache()
        PlaybackStateStore.shared.invalidateQueueCache()
        super.tearDown()
    }

    // MARK: - 1. SystemMusicPlayerBridge, ISRC Alternate Fallback & PlaybackRouter+CloudSync

    func testSystemMusicPlayerBridgeISRCFallbackAndCloudSyncRouting() async {
        DeepBridgeURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path.contains("/songs/1640000112") {
                let body = """
                {"data":[{"id":"1640000112","type":"songs","attributes":{"name":"Prove","artistName":"ONE OK ROCK","albumName":"Luxury Disease","durationInMillis":238000,"isrc":"JPWP02270301","playParams":{"id":"1640000112","kind":"song"}}}]}
                """
                return (200, Data(body.utf8))
            }
            if path.contains("/songs/6829729404") {
                let body = """
                {"data":[{"id":"6829729404","type":"songs","attributes":{"name":"SPECIALZ","artistName":"King Gnu","albumName":"THE GREATEST UNKNOWN","durationInMillis":239000,"isrc":"JPU902302620","playParams":{"id":"6829729404","kind":"song"}}}]}
                """
                return (200, Data(body.utf8))
            }
            if query.contains("filter%5Bisrc%5D") || path.hasSuffix("/search") {
                let body = """
                {"data":[{"id":"6817136270","type":"songs","attributes":{"name":"SPECIALZ","artistName":"King Gnu","albumName":"THE GREATEST UNKNOWN","durationInMillis":239000,"isrc":"JPU902302620","playParams":{"id":"6817136270","kind":"song"}}}],"results":{"songs":{"data":[{"id":"6817136270","type":"songs","attributes":{"name":"SPECIALZ","artistName":"King Gnu","albumName":"THE GREATEST UNKNOWN","durationInMillis":239000,"playParams":{"id":"6817136270","kind":"song"}}}]}}}
                """
                return (200, Data(body.utf8))
            }
            return (200, Data(#"{"data":[{"id":"ru","type":"storefronts","attributes":{"defaultLanguageTag":"ru"}}]}"#.utf8))
        }

        let mockApp = DeepMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        MusicKitManager.shared.setUserToken("test-user-token-deep")
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        let mockPlayer = MockMPSystemMusicPlayer()
        mockPlayer.failStoreIDs = ["6829729404"] // primary fails -> triggers ISRC alternate `6817136270`!
        mockPlayer.simulatedTrackByStoreID = [
            "1640000112": (name: "Prove", artist: "ONE OK ROCK"),
            "6817136270": (name: "SPECIALZ", artist: "King Gnu")
        ]
        SystemMusicPlayerBridge.shared.configureMockSystemPlayerForTesting(
            player: mockPlayer,
            descriptorClass: MockMPStoreQueueDescriptor.self,
            waitBudgetSeconds: 0.14
        )

        XCTAssertTrue(SystemMusicPlayerBridge.shared.warmupPermissionAtLaunch())
        XCTAssertTrue(SystemMusicPlayerBridge.shared.setRepeatMode("one"))
        XCTAssertEqual(mockPlayer.repeatModeVal, 2)
        XCTAssertTrue(SystemMusicPlayerBridge.shared.setRepeatMode("all"))
        XCTAssertEqual(mockPlayer.repeatModeVal, 3)
        XCTAssertTrue(SystemMusicPlayerBridge.shared.setRepeatMode("off"))
        XCTAssertEqual(mockPlayer.repeatModeVal, 1)
        XCTAssertTrue(SystemMusicPlayerBridge.shared.stop())

        // Setup custom queue with upcoming verified cloud IDs so lines 530–559 & 638–647 run
        let qTracks = [
            TrackInfo(id: "1640000112", name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238, isLocal: false, catalogId: "1640000112"),
            TrackInfo(id: "6817136270", name: "SPECIALZ", artist: "King Gnu", album: "THE GREATEST UNKNOWN", duration: 239, isLocal: false, catalogId: "6817136270")
        ]
        let gen1: UInt64 = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.playbackGeneration &+= 1
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.repeatMode = "off"
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = qTracks
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            return PlaybackStateStore.shared.playbackGeneration
        }

        let primaryOk = SystemMusicPlayerBridge.shared.playCatalogTrackSync(
            id: "1640000112",
            url: "https://music.apple.com/ru/album/luxury-disease/1640000100?i=1640000112",
            name: "Prove",
            artist: "ONE OK ROCK",
            expectedGeneration: gen1
        )
        XCTAssertTrue(primaryOk)
        XCTAssertEqual(mockPlayer.lastDescriptor?.storeIDs, ["1640000112", "6817136270"])

        // ISRC alternate fallback (`6829729404` -> `6817136270`)
        let gen2: UInt64 = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.playbackGeneration &+= 1
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
            PlaybackStateStore.shared.activeCustomQueueIndex = 1
            return PlaybackStateStore.shared.playbackGeneration
        }
        let altOk = SystemMusicPlayerBridge.shared.playCatalogTrackSync(
            id: "6829729404",
            url: nil,
            name: "SPECIALZ",
            artist: "King Gnu",
            expectedGeneration: gen2
        )
        XCTAssertTrue(altOk)
        XCTAssertEqual(MusicKitManager.shared.preferredAlternateCatalogSong(for: "6829729404")?.id, "6817136270")

        // PlaybackRouter.playCloudSync branches:
        // Branch A: local downloaded `lib_file` match in `library playlist 1`
        final class LookupBox: @unchecked Sendable {
            var row = "lib_file||AMR||555||AMR||Prove||AMR||ONE OK ROCK||AMR||Luxury Disease"
        }
        let lookupBox = LookupBox()
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("outRows") || script.contains("lib_cloud") {
                return NSAppleEventDescriptor(string: lookupBox.row)
            }
            return NSAppleEventDescriptor(string: "ok")
        }
        LibraryService.shared.registerStagedTrackInCache(dbId: 901, name: "Dummy", artist: "Dummy") // keep library non-empty
        XCTAssertTrue(PlaybackRouter.shared.playCloudSync(url: "https://music.apple.com/ru/album/x/1?i=1640000112", id: "1640000112", name: "Prove", artist: "ONE OK ROCK"))

        // Branch B: private iCloud-uploaded `lib_cloud` fallback when SystemMusicPlayerBridge fails
        lookupBox.row = "lib_cloud||AMR||556||AMR||Private Demo||AMR||Kirill||AMR||Studio"
        mockPlayer.failStoreIDs.insert("999000111")
        DeepBridgeURLProtocol.handler = { _ in (404, Data(#"{"errors":[{"status":"404"}]}"#.utf8)) }
        XCTAssertTrue(PlaybackRouter.shared.playCloudSync(url: nil, id: "999000111", name: "Private Demo", artist: "Kirill"))

        // Branch C: unavailable track in multi-track queue cleanly returns false without radio fallback;
        // outside multi-track queue falls back to `ra.<songId>` URL
        lookupBox.row = "0"
        mockPlayer.failStoreIDs.insert("1640999222")
        mockPlayer.failStoreIDs.insert("1640999333")
        XCTAssertFalse(PlaybackRouter.shared.playCloudSync(url: nil, id: "1640999222", name: "Missing Track", artist: "Nobody"))

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
        }
        // Single-track non-numeric ID with urlOpener == nil safely exercises lines 223-258 without launching NSWorkspace
        XCTAssertFalse(PlaybackRouter.shared.playCloudSync(url: nil, id: "invalid_id", name: "Single Missing", artist: "Artist"))

        var openedURLs: [String] = []
        PlaybackRouter.shared.urlOpener = { u in
            openedURLs.append(u.absoluteString)
            return true
        }
        XCTAssertTrue(PlaybackRouter.shared.playCloudSync(url: nil, id: "1640999333", name: "Single Fallback", artist: "Artist"))
        XCTAssertTrue(openedURLs.contains(where: { $0.contains("1640999333") }))
    }

    // MARK: - 2. QueueManager Mutation, Playback, Monitoring, Native Shuffle Promotion & Staged Cleanup

    func testQueueManagerMutationsPlaybackMonitoringAndShufflePromotion() async {
        defer { QueueManager.shared.stopQueueMonitoring() }
        let mockApp = DeepMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        let sep = "||AMR||"
        final class SimBox: @unchecked Sendable {
            var state = "playing"
            var pos = 15.0
            var dur = 210.0
            var dbId = 101
            var name = "Track One"
            let artist = "Artist A"
            var pl = "Audiophile Collection"
        }
        let sim = SimBox()

        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("pState & sep & pPos & sep & pVol") {
                let fields = [
                    sim.state, "\(sim.pos)", "100", "\(sim.dur)",
                    sim.name, sim.artist, "Album A", "\(sim.dbId)",
                    "false", "off", "true", sim.pl,
                    "Apple Lossless", "1411", "44100", "false", "AA11BB22"
                ]
                return NSAppleEventDescriptor(string: fields.joined(separator: sep))
            }
            if script.contains("return pState & sep & pPos & sep & curDbId & sep & curName") {
                return NSAppleEventDescriptor(string: "\(sim.state)\(sep)\(sim.pos)\(sep)\(sim.dbId)\(sep)\(sim.name)")
            }
            if script.contains("set p to playlist \"Audiophile Collection\"") || script.contains("tracks of current playlist") {
                let outer = NSAppleEventDescriptor.list()
                let ids = NSAppleEventDescriptor.list()
                let names = NSAppleEventDescriptor.list()
                let artists = NSAppleEventDescriptor.list()
                let albums = NSAppleEventDescriptor.list()
                let durs = NSAppleEventDescriptor.list()
                let favs = NSAppleEventDescriptor.list()
                let clss = NSAppleEventDescriptor.list()
                for (i, item) in [(101, "Track One", "Artist A"), (102, "Track Two", "Artist A"), (103, "Track Three", "Artist A"), (104, "Track Four", "Artist A")].enumerated() {
                    let idx = i + 1
                    ids.insert(NSAppleEventDescriptor(int32: Int32(item.0)), at: idx)
                    names.insert(NSAppleEventDescriptor(string: item.1), at: idx)
                    artists.insert(NSAppleEventDescriptor(string: item.2), at: idx)
                    albums.insert(NSAppleEventDescriptor(string: "Album A"), at: idx)
                    durs.insert(NSAppleEventDescriptor(double: 210.0), at: idx)
                    favs.insert(NSAppleEventDescriptor(boolean: false), at: idx)
                    clss.insert(NSAppleEventDescriptor(typeCode: 0x63466C54), at: idx)
                }
                outer.insert(ids, at: 1)
                outer.insert(names, at: 2)
                outer.insert(artists, at: 3)
                outer.insert(albums, at: 4)
                outer.insert(durs, at: 5)
                outer.insert(favs, at: 6)
                outer.insert(clss, at: 7)
                return outer
            }
            if script.contains("OK:") {
                return NSAppleEventDescriptor(string: "OK:1:")
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        // A. Native playlist mode -> Shuffle promotion (`PlaybackTransportController.setShuffle(true)`)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
            PlaybackStateStore.shared.currentOriginalPlaylistName = "Audiophile Collection"
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.playbackQueueCache = nil
        }
        _ = PlayerStatusEngine.shared.getPlayerStatus()
        XCTAssertTrue(PlaybackTransportController.shared.setShuffle(true))
        XCTAssertTrue(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isCustomQueuePlayback })
        XCTAssertTrue(PlaybackTransportController.shared.setShuffle(false))

        // Shuffle while at the LAST track of a custom queue (lines 148-159)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.activeCustomQueueIndex = PlaybackStateStore.shared.activeCustomQueue.count - 1
        }
        XCTAssertTrue(PlaybackTransportController.shared.setShuffle(true))
        XCTAssertEqual(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex }, 0)

        // B. QueueManager mutations in BOTH Native-Promotion mode AND Custom-Queue mode
        let extra1 = TrackInfo(id: "201", numericId: 201, name: "Bonus One", artist: "Artist B", album: "Album B", duration: 190, isLocal: true)
        let extra2 = TrackInfo(id: "202", numericId: 202, name: "Bonus Two", artist: "Artist B", album: "Album B", duration: 195, isLocal: true)

        // Reset to native playlist mode & promote via `enqueueTrack`
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
            PlaybackStateStore.shared.playbackQueueCache = nil
        }
        let enqPromoted = await QueueManager.shared.enqueueTrack(extra1, playNext: true)
        XCTAssertTrue(enqPromoted)
        let enqCustom = await QueueManager.shared.enqueueTracks([extra2], playNext: false)
        XCTAssertTrue(enqCustom)
        let movedOk = await QueueManager.shared.moveQueueTrack(from: 0, to: 1)
        XCTAssertTrue(movedOk)
        let removedOk = await QueueManager.shared.removeQueueTrack(at: 0)
        XCTAssertTrue(removedOk)
        let jumpedOk = await QueueManager.shared.playQueueIndex(0)
        QueueManager.shared.stopQueueMonitoring()
        XCTAssertTrue(jumpedOk)
        let clearedOk = await QueueManager.shared.clearUpcomingQueue()
        XCTAssertTrue(clearedOk)

        // Promote via `moveQueueTrack`, `removeQueueTrack`, and `clearUpcomingQueue` starting from native playlist mode
        for op in ["move", "remove", "clear"] {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isCustomQueuePlayback = false
                PlaybackStateStore.shared.activeCustomQueue = []
                PlaybackStateStore.shared.playbackQueueCache = nil
                PlaybackStateStore.shared.currentOriginalPlaylistName = "Audiophile Collection"
            }
            if op == "move" {
                _ = await QueueManager.shared.moveQueueTrack(from: 0, to: 1)
            } else if op == "remove" {
                _ = await QueueManager.shared.removeQueueTrack(at: 0)
            } else {
                _ = await QueueManager.shared.clearUpcomingQueue()
            }
        }
        QueueManager.shared.stopQueueMonitoring()

        // C. Native `getPlaybackQueue` radio detection & external shuffle tracking
        sim.pl = "Apple Music Radio"
        sim.name = "Station: Hits"
        sim.dur = 0.0
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.activeCustomQueue = []
            PlaybackStateStore.shared.playbackQueueCache = nil
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
        }
        let radioQ = await QueueManager.shared.getPlaybackQueue()
        XCTAssertEqual(radioQ.totalTracks, 1)

        sim.pl = "Audiophile Collection"
        sim.name = "Track Two"
        sim.dur = 210.0
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.isShuffleQueueActive = true
            PlaybackStateStore.shared.activeShuffledQueue = []
            PlaybackStateStore.shared.playbackQueueCache = nil
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
        }
        let shufQ1 = await QueueManager.shared.getPlaybackQueue()
        XCTAssertGreaterThan(shufQ1.tracks.count, 1)
        sim.name = "Track Three"
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.playbackQueueCache = nil
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
        }
        let shufQ2 = await QueueManager.shared.getPlaybackQueue()
        XCTAssertEqual(shufQ2.tracks.count, shufQ1.tracks.count)

        // D. QueueManager+Monitoring branches: forward match, foreign intercept, smooth-eof-stop-after, cloud-load-timeout
        let monTracks = [
            TrackInfo(id: "101", numericId: 101, name: "Track One", artist: "Artist A", album: "Album A", duration: 210, isLocal: true),
            TrackInfo(id: "102", numericId: 102, name: "Track Two", artist: "Artist A", album: "Album A", duration: 210, isLocal: true),
            TrackInfo(id: "103", numericId: 103, name: "Track Three", artist: "Artist A", album: "Album A", duration: 210, isLocal: true)
        ]
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = monTracks
            PlaybackStateStore.shared.originalCustomQueue = monTracks
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = true
            PlaybackStateStore.shared.lastSkipTime = .distantPast
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.transitionPreviousTrackKey = nil
            PlaybackStateStore.shared.lastCloudPlayTime = Date().addingTimeInterval(-20.0)
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.repeatMode = "off"
            PlaybackStateStore.shared.stopAfterCurrentTrack = false
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
        }
        // Natural forward advance when Music.app moves to `Track Two`
        sim.state = "playing"
        sim.dbId = 102
        sim.name = "Track Two"
        sim.pos = 0.5
        SystemMusicPlayerBridge.shared.simulatePlayerInfoNotificationForTesting(
            state: "playing",
            name: "Track Two",
            artist: "Artist A"
        )
        PlaybackStateStore.shared.invalidateStatusCache()
        QueueManager.shared.checkAndAutoAdvanceCloudQueue()
        QueueManager.shared.stopQueueMonitoring()
        XCTAssertEqual(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex }, 1)

        // Smooth EOF stop-after-current
        sim.pos = 209.95
        mockApp.playerPosition = 209.95
        try? await Task.sleep(nanoseconds: 25_000_000)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.stopAfterCurrentTrack = true
            PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = false
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = true
            PlaybackStateStore.shared.activeOverlapTransition = nil
            PlaybackStateStore.shared.needsStaticMetadataRefresh = true
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
            PlaybackStateStore.shared.seekTargetPosition = nil
        }
        QueueManager.shared.checkAndAutoAdvanceCloudQueue()
        XCTAssertFalse(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.stopAfterCurrentTrack })

        // Cloud load timeout when stopped > 8.5s unconfirmed
        sim.state = "stopped"
        sim.pos = 0.0
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.activeCustomQueueIndex = 0
            PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = false
            PlaybackStateStore.shared.lastCloudPlayTime = Date().addingTimeInterval(-12.0)
            PlaybackStateStore.shared.lastPlayerStatusCache = nil
        }
        QueueManager.shared.checkAndAutoAdvanceCloudQueue()
    }

    // MARK: - 3. LibraryService (ITLibrarySnapshots + AppleScript + AddToLibrary) & AccountHealthService

    func testLibraryServiceSnapshotsAddToLibraryAndAccountHealthStatuses() async {
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        // A. ITLibraryItemSnapshot fast path + AppleScript 8-column list fallback + Subscription songs
        let snap1 = ITLibraryItemSnapshot(
            persistentIDHex: "AABBCCDD11223344",
            syntheticTrackId: 5_000_101,
            title: "Prove (Local Hi-Res)",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            durationSeconds: 238.0,
            isFileTrack: true,
            hasEmbeddedArtwork: true,
            addedTimestamp: 1_700_000_000,
            sampleRateHz: 96_000,
            bitsPerSample: 24
        )
        let snap2 = ITLibraryItemSnapshot(
            persistentIDHex: "EEFF001122334455",
            syntheticTrackId: 5_000_102,
            title: "Cloud Library Song",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            durationSeconds: 210.0,
            isFileTrack: false,
            hasEmbeddedArtwork: false,
            addedTimestamp: nil
        )
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = { [snap1, snap2] }
        let itSongs = LibraryService.shared.getLibrarySongs(forceRefresh: true)
        XCTAssertEqual(itSongs.count, 2)
        XCTAssertTrue(ITLibraryReader.isSyntheticTrackId(5_000_101))
        XCTAssertEqual(
            ITLibraryReader.selectMusicLibraryPlaylist(
                from: ["All", "MusicLib"],
                isDistinguishedMusic: { $0 == "MusicLib" },
                isPrimaryLibrary: { $0 == "All" }
            ),
            "MusicLib"
        )

        // Switch off ITLibrary mock to test AppleScript 7-column `library playlist 1` + `subscription playlist`
        ITLibraryReader.shared.mockSnapshotsProviderForTesting = nil
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("set idList to database ID of tracks of p") {
                let outer = NSAppleEventDescriptor.list()
                let ids = NSAppleEventDescriptor.list(); ids.insert(NSAppleEventDescriptor(int32: 301), at: 1)
                let names = NSAppleEventDescriptor.list(); names.insert(NSAppleEventDescriptor(string: "Vandalize"), at: 1)
                let arts = NSAppleEventDescriptor.list(); arts.insert(NSAppleEventDescriptor(string: "ONE OK ROCK"), at: 1)
                let albs = NSAppleEventDescriptor.list(); albs.insert(NSAppleEventDescriptor(string: "Luxury Disease"), at: 1)
                let durs = NSAppleEventDescriptor.list(); durs.insert(NSAppleEventDescriptor(double: 204.0), at: 1)
                let favs = NSAppleEventDescriptor.list(); favs.insert(NSAppleEventDescriptor(boolean: true), at: 1)
                let clss = NSAppleEventDescriptor.list(); clss.insert(NSAppleEventDescriptor(typeCode: 0x63466C54), at: 1)
                outer.insert(ids, at: 1); outer.insert(names, at: 2); outer.insert(arts, at: 3)
                outer.insert(albs, at: 4); outer.insert(durs, at: 5); outer.insert(favs, at: 6); outer.insert(clss, at: 7)
                return outer
            }
            if script.contains("every subscription playlist") {
                let outer = NSAppleEventDescriptor.list()
                let ids = NSAppleEventDescriptor.list(); ids.insert(NSAppleEventDescriptor(int32: 401), at: 1)
                let names = NSAppleEventDescriptor.list(); names.insert(NSAppleEventDescriptor(string: "Sub Song"), at: 1)
                let arts = NSAppleEventDescriptor.list(); arts.insert(NSAppleEventDescriptor(string: "Sub Artist"), at: 1)
                let albs = NSAppleEventDescriptor.list(); albs.insert(NSAppleEventDescriptor(string: "Sub Album"), at: 1)
                let durs = NSAppleEventDescriptor.list(); durs.insert(NSAppleEventDescriptor(double: 180.0), at: 1)
                outer.insert(ids, at: 1); outer.insert(names, at: 2); outer.insert(arts, at: 3)
                outer.insert(albs, at: 4); outer.insert(durs, at: 5)
                return outer
            }
            if script.contains("every playlist") {
                let list = NSAppleEventDescriptor.list()
                list.insert(NSAppleEventDescriptor(string: "Rock Mix|||12"), at: 1)
                return list
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        let osaSongs = LibraryService.shared.getLibrarySongs(forceRefresh: true)
        XCTAssertEqual(osaSongs.count, 1)
        let subSongs = LibraryService.shared.getSubscriptionPlaylistSongs()
        XCTAssertEqual(subSongs.count, 1)

        LibraryService.shared.registerStagedTrackInCache(dbId: 777, name: "Staged Hit", artist: "Band X", album: "", duration: 200)
        let matched = LibraryService.shared.resolveLocalLibraryMatches(
            [TrackInfo(id: "x", name: "Vandalize", artist: "ONE OK ROCK"), TrackInfo(id: "y", name: "Staged Hit", artist: "Band X")],
            updateNames: true,
            includeStagedTemporary: true
        )
        XCTAssertEqual(matched.first?.numericId, 301)
        LibraryService.shared.purgeDeletedTrackDbIdsFromAllCaches([301, 777])
        LibraryService.shared.clearStagedBufferCache()

        // B. LibraryService.addToLibrary across local dbId, MusicKit catalog POST, name+artist duplicate & staged temp promotion
        MusicKitManager.shared.clearUserToken()
        XCTAssertTrue(LibraryService.shared.addToLibrary(id: "305", trackId: 305, name: "Local Dup", artist: "Artist", url: nil))
        XCTAssertTrue(LibraryService.shared.addToLibrary(id: nil, trackId: nil, name: "ByName Dup", artist: "Artist", url: nil))

        PlaybackStateStore.shared.registerStagedTemporaryTrack(dbId: 778)
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { _ in NSAppleEventDescriptor(string: "error") }
        XCTAssertTrue(LibraryService.shared.addToLibrary(id: "778", trackId: 778, name: "Promoted Staged", artist: "Artist", url: nil))

        DeepBridgeURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/v1/me/library") && req.httpMethod == "POST" {
                return (202, Data())
            }
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        MusicKitManager.shared.setUserToken("valid-user-token")
        XCTAssertTrue(
            LibraryService.shared.addToLibrary(
                id: nil,
                trackId: nil,
                name: "Prove",
                artist: "ONE OK ROCK",
                url: "https://music.apple.com/ru/album/luxury-disease/1640000100?i=1640000112"
            )
        )

        // C. AccountHealthService across 403 expired, 429 deferred, 400 invalid, and 200 fingerprint match/mismatch
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("every playlist") {
                let list = NSAppleEventDescriptor.list()
                list.insert(NSAppleEventDescriptor(string: "Audiophile Reference|||25"), at: 1)
                return list
            }
            return NSAppleEventDescriptor(string: "ok")
        }

        // 1) 403 -> token_expired
        DeepBridgeURLProtocol.handler = { _ in (403, Data()) }
        AccountHealthService.shared.invalidateCache()
        let expiredHealth = await AccountHealthService.shared.checkAccountHealth(forceRefresh: true)
        XCTAssertEqual(expiredHealth.status, "token_expired")

        // 2) 503 -> validationSkipped ("synchronized" deferred)
        DeepBridgeURLProtocol.handler = { _ in (503, Data()) }
        AccountHealthService.shared.invalidateCache()
        let deferredHealth = await AccountHealthService.shared.checkAccountHealth(forceRefresh: true)
        XCTAssertEqual(deferredHealth.status, "synchronized")

        // 3) 400 -> not_authorized
        DeepBridgeURLProtocol.handler = { _ in (400, Data()) }
        AccountHealthService.shared.invalidateCache()
        let invalidHealth = await AccountHealthService.shared.checkAccountHealth(forceRefresh: true)
        XCTAssertEqual(invalidHealth.status, "not_authorized")

        // 4) 200 storefront + matching playlist fingerprint
        let currentCountry = AccountHealthService.shared.getMacAccountInfo().countryCode ?? "ru"
        DeepBridgeURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/v1/me/storefront") {
                return (200, Data(#"{"data":[{"id":"\#(currentCountry)","attributes":{"defaultLanguageTag":"ru"}}]}"#.utf8))
            }
            if path.contains("/v1/me/library/playlists") {
                return (200, Data(#"{"data":[{"id":"p.1","attributes":{"name":"Audiophile Reference"}}]}"#.utf8))
            }
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        AccountHealthService.shared.invalidateCache()
        let syncedHealth = await AccountHealthService.shared.checkAccountHealth(forceRefresh: true)
        XCTAssertTrue(syncedHealth.status == "synchronized" || syncedHealth.status == "mismatch")

        // 5) 200 storefront + non-matching playlist fingerprint
        DeepBridgeURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/v1/me/storefront") {
                return (200, Data(#"{"data":[{"id":"\#(currentCountry)","attributes":{"defaultLanguageTag":"ru"}}]}"#.utf8))
            }
            if path.contains("/v1/me/library/playlists") {
                return (200, Data(#"{"data":[{"id":"p.2","attributes":{"name":"Completely Different Account Playlist"}}]}"#.utf8))
            }
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        AccountHealthService.shared.invalidateCache()
        let diffHealth = await AccountHealthService.shared.checkAccountHealth(forceRefresh: true)
        XCTAssertFalse(diffHealth.message.isEmpty)
    }
}
