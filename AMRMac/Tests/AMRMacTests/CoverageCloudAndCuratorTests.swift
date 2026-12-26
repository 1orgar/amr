import CryptoKit
import Foundation
import XCTest
@testable import AMRMac

// MARK: - Mock URLProtocol for MusicKit, Apple Music Catalog, Motion Video & iTunes Store APIs

private final class MockCloudURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data, [String: String]?))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, body, extraHeaders) = Self.handler?(request) ?? (404, Data("{}".utf8), nil)
        var headers = extraHeaders ?? ["Content-Type": "application/json"]
        if headers["Content-Type"] == nil {
            headers["Content-Type"] = "application/json"
        }
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class CoverageCloudAndCuratorTests: XCTestCase {

    override func setUp() {
        super.setUp()
        LibraryDeletionTombstoneStore.shared.resetForTesting()
        MusicKitManager.shared.clearRecentlyAddedAlbumsForTesting()
    }

    override func tearDown() {
        LibraryDeletionTombstoneStore.shared.resetForTesting()
        super.tearDown()
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockCloudURLProtocol.self]
        cfg.timeoutIntervalForRequest = 3.0
        return URLSession(configuration: cfg)
    }

    private func jsonBytes(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    // MARK: - 1. MusicKitManager Auth, Storefront, Catalog, Albums, Playlists, Stations, Motion & Additions

    func testMusicKitManagerFullCatalogLibraryPlaylistsStationsAndMotionCoverage() async throws {
        let mk = MusicKitManager.shared
        let catalog = CloudCatalogService.shared

        let origMKSession = mk.session
        let origCatalogSession = catalog.session
        let origStorefrontSnap = mk.storefrontMetadataSnapshot()
        let origUserToken = mk.getUserToken()

        let mockSession = makeMockSession()
        mk.session = mockSession
        catalog.session = mockSession

        let testKey = P256.Signing.PrivateKey()
        mk.setPrivateKeyForTesting(testKey)
        mk.setUserToken("mock_user_music_token_v1")
        mk.configureStorefrontMetadataForTesting(
            storefront: "ru",
            supportedLanguages: ["ru", "en-US"],
            defaultLanguage: "ru"
        )
        mk.invalidateUserLibraryAlbumsCache()
        mk.invalidatePlaylistTracksCache()
        mk.invalidateCloudLibraryPlaylistsCache()
        mk.clearUnstageableCatalogIdsForTesting()
        MusicKitManager.directInspectionCacheLock.withLock {
            MusicKitManager.directInspectionCache.removeAll()
        }
        catalog.invalidateExploreFeedCache()

        let flagLock = NSLock()
        nonisolated(unsafe) var failFirstLibAlbumsInclude = true
        nonisolated(unsafe) var failDirectAlbumAddOnce = false
        nonisolated(unsafe) var failDirectPlaylistAddOnce = false
        nonisolated(unsafe) var emptyChartsMode = false

        defer {
            MockCloudURLProtocol.handler = nil
            PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
            AppleScriptExecutor.shared.mockDescriptorProviderForTesting = nil
            mk.session = origMKSession
            catalog.session = origCatalogSession
            mk.reloadKeyForTesting()
            if let prevTok = origUserToken, !prevTok.isEmpty {
                mk.setUserToken(prevTok)
            } else {
                mk.clearUserToken()
            }
            mk.configureStorefrontMetadataForTesting(
                storefront: origStorefrontSnap.storefront,
                supportedLanguages: origStorefrontSnap.supportedLanguages,
                defaultLanguage: origStorefrontSnap.defaultLanguage
            )
            mk.clearRecentlyAddedAlbumsForTesting()
            mk.invalidatePlaylistTracksCache()
            mk.invalidateCloudLibraryPlaylistsCache()
            mk.clearUnstageableCatalogIdsForTesting()
            catalog.invalidateExploreFeedCache()
        }

        let sampleSongItem: (String, String, String, String, [String]) -> [String: Any] = { id, name, artist, album, variants in
            [
                "id": id,
                "type": "songs",
                "attributes": [
                    "name": name,
                    "artistName": artist,
                    "albumName": album,
                    "durationInMillis": 238_000.0,
                    "isrc": "JPR502200123",
                    "url": "https://music.apple.com/ru/album/1640000111?i=\(id)",
                    "playParams": ["id": id, "kind": "song"],
                    "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/aa/bb/\(id)/{w}x{h}bb.{f}"],
                    "previews": [["url": "https://audio-ssl.itunes.apple.com/itunes-assets/\(id).m4a"]],
                    "audioVariants": variants,
                    "isAppleDigitalMaster": true
                ],
                "relationships": [
                    "station": ["data": [["id": "ra.\(id)", "type": "stations"]]]
                ]
            ]
        }

        let sampleAlbumItem: (String, String, String) -> [String: Any] = { id, name, artist in
            [
                "id": id,
                "type": "albums",
                "attributes": [
                    "name": name,
                    "artistName": artist,
                    "releaseDate": "2022-09-09",
                    "trackCount": 2,
                    "genreNames": ["Rock", "Music"],
                    "url": "https://music.apple.com/ru/album/\(id)",
                    "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/cc/dd/\(id)/{w}x{h}bb.{f}"],
                    "audioVariants": ["hi-res-lossless", "lossless"],
                    "isAppleDigitalMaster": true
                ]
            ]
        }

        MockCloudURLProtocol.handler = { [self] req in
            guard let url = req.url else { return (404, Data(), nil) }
            let host = url.host?.lowercased() ?? ""
            let path = url.path
            let query = url.query ?? ""
            let method = req.httpMethod ?? "GET"

            if host == "music.apple.com" && path.contains("/album/_/") {
                let html = """
                <html><body>
                <script>{"editorialVideo":"https://mvod.itunes.apple.com/itunes-assets/Music126/v4/11/22/33/motion_default.m3u8"}</script>
                </body></html>
                """
                return (200, Data(html.utf8), ["Content-Type": "text/html"])
            }

            if host == "mvod.itunes.apple.com" && path.hasSuffix("_default.m3u8") {
                let m3u8 = "#EXTM3U\nclip_Anull_video_avc_sdr_768x768_master.m3u8\n"
                return (200, Data(m3u8.utf8), ["Content-Type": "application/vnd.apple.mpegurl"])
            }

            if host == "itunes.apple.com" {
                if path.contains("/rss/topsongs/") {
                    return (200, self.jsonBytes([
                        "feed": [
                            "entry": [[
                                "im:name": ["label": "Prove"],
                                "im:artist": ["label": "ONE OK ROCK"],
                                "im:image": [["label": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg"]],
                                "link": [
                                    ["attributes": ["href": "https://music.apple.com/album/1640000111?i=1640000112"]],
                                    ["attributes": ["rel": "enclosure", "type": "audio/x-m4a", "href": "https://audio-ssl.itunes.apple.com/prev.m4a"]]
                                ],
                                "id": ["attributes": ["im:id": "1640000112"]]
                            ]]
                        ]
                    ]), nil)
                }
                if path.contains("/rss/topalbums/") {
                    return (200, self.jsonBytes([
                        "feed": [
                            "entry": [[
                                "im:name": ["label": "Luxury Disease"],
                                "im:artist": ["label": "ONE OK ROCK"],
                                "im:image": [["label": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg"]],
                                "link": ["attributes": ["href": "https://music.apple.com/album/1640000111"]],
                                "id": ["attributes": ["im:id": "1640000111"]]
                            ]]
                        ]
                    ]), nil)
                }
                if path == "/search" {
                    if query.contains("entity=musicArtist") {
                        return (200, self.jsonBytes([
                            "results": [[
                                "artistId": 254938840,
                                "artistName": "ONE OK ROCK",
                                "primaryGenreName": "Rock",
                                "artistLinkUrl": "https://music.apple.com/artist/254938840"
                            ]]
                        ]), nil)
                    }
                    if query.contains("entity=album") {
                        return (200, self.jsonBytes([
                            "results": [[
                                "collectionId": 1640000111,
                                "collectionName": "Luxury Disease",
                                "artistName": "ONE OK ROCK",
                                "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
                                "releaseDate": "2022-09-09",
                                "trackCount": 2,
                                "collectionViewUrl": "https://music.apple.com/album/1640000111"
                            ]]
                        ]), nil)
                    }
                    return (200, self.jsonBytes([
                        "results": [[
                            "trackId": 1640000112,
                            "trackName": "Prove",
                            "artistName": "ONE OK ROCK",
                            "collectionName": "Luxury Disease",
                            "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
                            "trackTimeMillis": 238_000.0,
                            "trackViewUrl": "https://music.apple.com/album/1640000111?i=1640000112",
                            "previewUrl": "https://audio-ssl.itunes.apple.com/prev.m4a"
                        ]]
                    ]), nil)
                }
                if path == "/lookup" {
                    return (200, self.jsonBytes([
                        "results": [
                            [
                                "wrapperType": "artist",
                                "artistId": 254938840,
                                "artistName": "ONE OK ROCK",
                                "primaryGenreName": "Rock",
                                "artistLinkUrl": "https://music.apple.com/artist/254938840",
                                "collectionName": "Luxury Disease",
                                "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
                                "releaseDate": "2022-09-09",
                                "trackCount": 1
                            ],
                            [
                                "wrapperType": "collection",
                                "collectionId": 1640000111,
                                "collectionName": "Luxury Disease",
                                "artistName": "ONE OK ROCK",
                                "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
                                "releaseDate": "2022-09-09",
                                "trackCount": 1,
                                "primaryGenreName": "Rock",
                                "collectionViewUrl": "https://music.apple.com/album/1640000111"
                            ],
                            [
                                "wrapperType": "track",
                                "trackId": 1640000112,
                                "trackName": "Prove",
                                "artistName": "ONE OK ROCK",
                                "collectionName": "Luxury Disease",
                                "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
                                "trackTimeMillis": 238_000.0,
                                "trackViewUrl": "https://music.apple.com/album/1640000111?i=1640000112"
                            ]
                        ]
                    ]), nil)
                }
            }

            // api.music.apple.com routes
            if path == "/v1/me/storefront" {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "ru",
                        "attributes": [
                            "defaultLanguageTag": "ru",
                            "supportedLanguageTags": ["ru", "en-US"]
                        ]
                    ]]
                ]), nil)
            }

            if path == "/v1/me/stations/personal" {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "ra.u-kirill1",
                        "type": "stations",
                        "attributes": [
                            "name": "Kirill’s Station",
                            "url": "https://music.apple.com/ru/station/personal/ra.u-kirill1",
                            "isLive": false,
                            "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/Features/{w}x{h}bb.{f}"]
                        ]
                    ]]
                ]), nil)
            }

            if path == "/v1/me/recommendations" {
                return (200, self.jsonBytes([
                    "data": [
                        [
                            "id": "rec-made-for-you",
                            "attributes": ["title": ["stringForDisplay": "Для вас"]],
                            "relationships": [
                                "contents": [
                                    "data": [
                                        [
                                            "id": "pl.pm-fav1",
                                            "type": "playlists",
                                            "attributes": [
                                                "name": "В моём вкусе",
                                                "curatorName": "Apple Music for Kirill",
                                                "url": "https://music.apple.com/playlist/pl.pm-fav1",
                                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                            ]
                                        ],
                                        [
                                            "id": "pl.pm-hr1",
                                            "type": "playlists",
                                            "attributes": [
                                                "name": "Сейчас на повторе",
                                                "curatorName": "Apple Music",
                                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                            ]
                                        ],
                                        [
                                            "id": "pl.rp-2026",
                                            "type": "playlists",
                                            "attributes": [
                                                "name": "Replay 2026",
                                                "curatorName": "Apple Music",
                                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ],
                        [
                            "id": "rec-stations",
                            "attributes": ["title": "Станции по артистам"],
                            "relationships": [
                                "contents": [
                                    "data": [
                                        [
                                            "id": "ra.q-disc1",
                                            "type": "stations",
                                            "attributes": [
                                                "name": "Станция открытий",
                                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                            ]
                                        ],
                                        [
                                            "id": "ra.artist999",
                                            "type": "stations",
                                            "attributes": [
                                                "name": "ONE OK ROCK & Similar Artists Station",
                                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]), nil)
            }

            if path == "/v1/me/library/albums" {
                let shouldFailFirst = flagLock.withLock { () -> Bool in
                    if failFirstLibAlbumsInclude && query.contains("include=catalog") {
                        failFirstLibAlbumsInclude = false
                        return true
                    }
                    return false
                }
                if shouldFailFirst {
                    return (500, Data("{}".utf8), nil)
                }
                return (200, self.jsonBytes([
                    "data": [
                        [
                            "id": "l.alb1",
                            "attributes": [
                                "name": "Luxury Disease",
                                "artistName": "ONE OK ROCK",
                                "releaseDate": "2022-09-09",
                                "trackCount": 15,
                                "genreNames": ["Rock"],
                                "dateAdded": "2026-12-01T10:20:30.123Z",
                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                            ],
                            "relationships": [
                                "catalog": [
                                    "data": [[
                                        "id": "1640000111",
                                        "attributes": [
                                            "trackCount": 15,
                                            "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                        ]
                                    ]]
                                ]
                            ]
                        ],
                        [
                            "id": "l.alb2",
                            "attributes": [
                                "name": "OK Computer",
                                "artistName": "Radiohead",
                                "trackCount": 12,
                                "dateAdded": "2026-11-15T08:00:00Z",
                                "playParams": ["id": "l.alb2", "catalogId": "1097861387"],
                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                            ]
                        ]
                    ]
                ]), nil)
            }

            if path == "/v1/me/library/playlists" && method == "GET" {
                return (200, self.jsonBytes([
                    "data": [
                        [
                            "id": "p.libMetal1",
                            "attributes": [
                                "name": "Метал 2010-х: главное",
                                "playParams": ["id": "p.libMetal1", "globalId": "pl.metal2010"],
                                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                            ],
                            "relationships": [
                                "catalog": ["data": [["id": "pl.metal2010"]]]
                            ]
                        ],
                        [
                            "id": "p.libRp2026",
                            "attributes": [
                                "name": "Replay 2026",
                                "playParams": ["id": "p.libRp2026", "globalId": "pl.rp-2026"]
                            ]
                        ]
                    ]
                ]), nil)
            }

            if path == "/v1/me/library/playlists" && method == "POST" {
                return (201, self.jsonBytes(["data": [["id": "p.createdCustom1"]]]), nil)
            }

            if path.hasPrefix("/v1/me/library/playlists/") && method == "DELETE" {
                return (204, Data(), nil)
            }

            if path.hasPrefix("/v1/me/library/playlists/") && path.hasSuffix("/tracks") {
                return (200, self.jsonBytes([
                    "data": [
                        sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless", "lossless"])
                    ]
                ]), nil)
            }

            if path == "/v1/me/library" && method == "POST" {
                if query.contains("ids%5Balbums%5D") || query.contains("ids[albums]") {
                    let failAlb = flagLock.withLock { () -> Bool in
                        if failDirectAlbumAddOnce {
                            failDirectAlbumAddOnce = false
                            return true
                        }
                        return false
                    }
                    if failAlb { return (500, Data(), nil) }
                    return (202, Data(), nil)
                }
                if query.contains("ids%5Bplaylists%5D") || query.contains("ids[playlists]") {
                    let failPl = flagLock.withLock { () -> Bool in
                        if failDirectPlaylistAddOnce {
                            failDirectPlaylistAddOnce = false
                            return true
                        }
                        return false
                    }
                    if failPl { return (500, Data(), nil) }
                    return (202, Data(), nil)
                }
                return (202, Data(), nil)
            }

            if path.hasSuffix("/charts") {
                if flagLock.withLock({ emptyChartsMode }) {
                    return (200, self.jsonBytes(["results": [:]]), nil)
                }
                return (200, self.jsonBytes([
                    "results": [
                        "songs": [["data": [
                            sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless", "lossless"]),
                            sampleSongItem("1097862001", "Paranoid Android", "Radiohead", "OK Computer", ["lossless"])
                        ]]],
                        "albums": [["data": [
                            sampleAlbumItem("1640000111", "Luxury Disease", "ONE OK ROCK")
                        ]]]
                    ]
                ]), nil)
            }

            if path.hasSuffix("/search") {
                return (200, self.jsonBytes([
                    "results": [
                        "songs": [
                            "data": [
                                sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless", "lossless"]),
                                sampleSongItem("1097862001", "Paranoid Android", "Radiohead", "OK Computer", ["hi-res-lossless"]),
                                sampleSongItem("1440873001", "Instant Crush", "Daft Punk", "Random Access Memories", ["hi-res-lossless"]),
                                sampleSongItem("1550000001", "Lost in Wave", "Novelists", "Deja Vu", ["lossless"]),
                                sampleSongItem("1550000002", "Smoke Signals", "Architects", "For Those That Wish to Exist", ["hi-res-lossless"]),
                                sampleSongItem("1550000003", " Vandalize", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"]),
                                sampleSongItem("1550000004", "Teardrop", "Massive Attack", "Mezzanine", ["lossless"]),
                                sampleSongItem("1550000005", "Starlight", "Muse", "Black Holes and Revelations", ["hi-res-lossless"])
                            ]
                        ],
                        "albums": [
                            "data": [
                                sampleAlbumItem("1640000111", "Luxury Disease", "ONE OK ROCK"),
                                sampleAlbumItem("1550000100", "Deja Vu", "Novelists")
                            ]
                        ],
                        "artists": [
                            "data": [
                                [
                                    "id": "254938840",
                                    "type": "artists",
                                    "attributes": [
                                        "name": "ONE OK ROCK",
                                        "genreNames": ["Rock", "Music"],
                                        "url": "https://music.apple.com/artist/254938840",
                                        "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                    ]
                                ],
                                [
                                    "id": "999111222",
                                    "type": "artists",
                                    "attributes": [
                                        "name": "Novelists",
                                        "genreNames": ["Metal", "Rock"],
                                        "url": "https://music.apple.com/artist/999111222",
                                        "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                    ]
                                ]
                            ]
                        ],
                        "playlists": [
                            "data": [[
                                "id": "pl.metal2010",
                                "type": "playlists",
                                "attributes": [
                                    "name": "2010s Metal Essentials",
                                    "curatorName": "Apple Music Metal",
                                    "description": ["short": "Defining metal tracks"],
                                    "url": "https://music.apple.com/playlist/pl.metal2010",
                                    "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                                ]
                            ]]
                        ]
                    ]
                ]), nil)
            }

            if path.contains("/artists/") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "254938840",
                        "type": "artists",
                        "attributes": [
                            "name": "ONE OK ROCK",
                            "genreNames": ["Rock", "Music"],
                            "url": "https://music.apple.com/artist/254938840",
                            "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                        ],
                        "views": [
                            "top-songs": ["data": [
                                sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"])
                            ]],
                            "full-albums": ["data": [
                                sampleAlbumItem("1640000111", "Luxury Disease", "ONE OK ROCK")
                            ]]
                        ],
                        "relationships": [
                            "albums": ["data": [
                                sampleAlbumItem("1450000111", "Eye of the Storm", "ONE OK ROCK")
                            ]]
                        ]
                    ]]
                ]), nil)
            }

            if path.contains("/albums/") && path.hasSuffix("/tracks") {
                return (200, self.jsonBytes([
                    "data": [
                        sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"]),
                        sampleSongItem("1640000113", "Mad World", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"])
                    ]
                ]), nil)
            }

            if path.contains("/albums/") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "1640000111",
                        "type": "albums",
                        "attributes": [
                            "name": "Luxury Disease",
                            "artistName": "ONE OK ROCK",
                            "releaseDate": "2022-09-09",
                            "trackCount": 2,
                            "genreNames": ["Rock"],
                            "url": "https://music.apple.com/album/1640000111",
                            "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"]
                        ],
                        "relationships": [
                            "tracks": [
                                "data": [
                                    sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"])
                                ]
                            ]
                        ]
                    ]]
                ]), nil)
            }

            if path.hasSuffix("/playlists") && query.contains("ids=") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "pl.metal2010",
                        "attributes": ["name": "2010s Metal Essentials"]
                    ]]
                ]), nil)
            }

            if path.contains("/playlists/") && path.hasSuffix("/tracks") {
                if path.contains("pl.relonly") || path.contains("p.libonly") {
                    return (404, Data("{}".utf8), nil)
                }
                return (200, self.jsonBytes([
                    "data": [
                        sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"])
                    ]
                ]), nil)
            }

            if path.contains("/playlists/") {
                if path.contains("p.libonly") {
                    return (404, Data("{}".utf8), nil)
                }
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "pl.relonly",
                        "relationships": [
                            "tracks": [
                                "data": [
                                    sampleSongItem("1097862001", "Paranoid Android", "Radiohead", "OK Computer", ["lossless"])
                                ]
                            ]
                        ]
                    ]]
                ]), nil)
            }

            if path.hasSuffix("/songs") && (query.contains("filter%5Bisrc%5D") || query.contains("filter[isrc]")) {
                return (200, self.jsonBytes([
                    "data": [
                        sampleSongItem("1640000112", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"]),
                        sampleSongItem("1649999888", "Prove", "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless"])
                    ]
                ]), nil)
            }

            if path.contains("/songs/") && path.hasSuffix("/station") {
                return (200, self.jsonBytes([
                    "data": [[
                        "id": "ra.1640000112",
                        "type": "stations",
                        "attributes": [
                            "name": "Prove & Similar Songs",
                            "url": "https://music.apple.com/ru/station/prove/ra.1640000112"
                        ]
                    ]]
                ]), nil)
            }

            if path.contains("/songs/") {
                if path.hasSuffix("/40499999") {
                    return (404, Data("{}".utf8), nil)
                }
                let langTitle = query.contains("l=en") ? "Prove" : "Prove"
                return (200, self.jsonBytes([
                    "data": [
                        sampleSongItem("1640000112", langTitle, "ONE OK ROCK", "Luxury Disease", ["hi-res-lossless", "lossless"])
                    ]
                ]), nil)
            }

            return (200, self.jsonBytes(["data": []]), nil)
        }

        // 1a. Storefront, developer token, language tags & recommendations
        let sf = await mk.fetchUserStorefront()
        XCTAssertEqual(sf, "ru")
        XCTAssertNotNil(mk.getDeveloperToken())
        _ = mk.getPreferredLanguageTag(preferredLanguagesOverride: ["ru_RU", "en-US"])
        _ = mk.getSystemStorefrontAlternateLanguageTag()

        let (pStation, dStation) = await mk.fetchPersonalStations()
        XCTAssertEqual(pStation?.id, "ra.u-kirill1")
        XCTAssertEqual(dStation?.id, "ra.q-disc1")
        let mixes = await mk.fetchPersonalMixes()
        XCTAssertGreaterThanOrEqual(mixes.count, 2)

        // 1b. Catalog search, top charts, playlist artwork, track artwork, motion artwork
        let searchRes = await mk.searchAppleMusic(query: "ONE OK ROCK", storefront: "ru", limit: 10, offset: 5)
        XCTAssertNotNil(searchRes)
        let charts = await mk.getTopCharts(storefront: "ru", limit: 10)
        XCTAssertEqual(charts.count, 2)
        let plArt = await mk.searchPlaylistArtwork(name: "2010s Metal Essentials | Rock", storefront: "ru")
        XCTAssertTrue(plArt?.contains("600x600") == true)

        // Clear track artwork cache so searchTrackArtwork executes full performSearchTrackArtwork network flow
        mk.withLock {
            mk.trackArtworkCache.removeAll()
            mk.albumArtworkCacheByNormTitle.removeAll()
            mk.trackArtworkNegativeCache.removeAll()
        }
        let trkArt = await mk.searchTrackArtwork(name: "New Uncached Song (Remastered)", artist: "ONE OK ROCK feat. Guest", album: "Luxury Disease (Deluxe)", storefront: "ru")
        XCTAssertTrue(trkArt?.hasPrefix("https://") == true)

        let motionUrl = await mk.resolveMotionArtworkUrl(
            albumId: nil,
            trackName: "Prove",
            artist: "ONE OK ROCK",
            albumName: "Luxury Disease \(UUID().uuidString.prefix(6))"
        )
        XCTAssertTrue(motionUrl?.contains("768x768") == true)

        // 1c. Catalog artist detail, album tracks, album details by ID, album summary
        let artistDetail = await mk.getCatalogArtistDetail(artistId: nil, artistName: "ONE OK ROCK feat. Someone", storefront: "ru")
        XCTAssertEqual(artistDetail?.id, "254938840")
        XCTAssertEqual(artistDetail?.songs.count, 1)
        XCTAssertEqual(artistDetail?.albums.count, 2)

        let albTracks = await mk.getAlbumTracks(album: "Luxury Disease (Deluxe Edition)", artist: "ONE OK ROCK", storefront: "ru")
        XCTAssertEqual(albTracks.count, 2)
        let albDetail = await mk.getAlbumDetailsById(albumId: "1640000111", storefront: "ru")
        XCTAssertEqual(albDetail?.tracks?.count, 2)
        let albSummary = await mk.searchCatalogAlbumSummary(name: "Luxury Disease", artist: "ONE OK ROCK", storefront: "ru")
        XCTAssertEqual(albSummary?.catalogAlbumId, "1640000111")

        // 1d. Playlist tracks by ID (direct /tracks, relationships fallback, library /v1/me/library fallback, Replay)
        let plDirect = await mk.getPlaylistTracksById(playlistId: "pl.metal2010", storefront: "ru")
        XCTAssertEqual(plDirect.count, 1)
        let plRel = await mk.getPlaylistTracksById(playlistId: "pl.relonly", storefront: "ru")
        XCTAssertEqual(plRel.count, 1)
        let plLib = await mk.getPlaylistTracksById(playlistId: "p.libonly", storefront: "ru")
        XCTAssertEqual(plLib.count, 1)
        let replayTracks = await mk.getPlaylistTracksById(playlistId: "replay_playlist", storefront: "ru")
        XCTAssertFalse(replayTracks.isEmpty)

        // 1e. Artist & Track station resolution (MusicKit + iTunes fallback when dev key is nil)
        let artStation = await mk.resolveArtistStation(artist: "ONE OK ROCK & Friends", storefront: "ru")
        XCTAssertEqual(artStation?.artistId, 254938840)
        let trkStation = await mk.resolveTrackStation(title: "Prove (Live)", artist: "ONE OK ROCK", storefront: "ru")
        XCTAssertTrue(trkStation?.contains("ra.") == true)

        // 1f. Library additions (addAlbumToLibrary direct + chunked song fallback; addPlaylistToLibrary direct + custom creation)
        let sampleTrack = TrackInfo(
            id: "1640000112", numericId: 1640000112, name: "Prove", artist: "ONE OK ROCK",
            album: "Luxury Disease", duration: 238, hasArtwork: true,
            artworkUrl: "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg",
            url: "https://music.apple.com/ru/album/1640000111?i=1640000112", catalogId: "1640000112"
        )
        let addedAlbDirect = await mk.addAlbumToLibrary(albumId: "", name: "Luxury Disease", artist: "ONE OK ROCK", tracks: [])
        XCTAssertTrue(addedAlbDirect)
        XCTAssertTrue(mk.isAlbumInLibraryOrRecentlyAdded(albumId: "1640000111", name: "Luxury Disease", artist: "ONE OK ROCK"))

        flagLock.withLock { failDirectAlbumAddOnce = true }
        let addedAlbChunked = await mk.addAlbumToLibrary(albumId: "", name: "Luxury Disease", artist: "ONE OK ROCK", tracks: [sampleTrack])
        XCTAssertTrue(addedAlbChunked)

        let addedPlDirect = await mk.addPlaylistToLibrary(playlistId: "", name: "2010s Metal Essentials", tracks: [])
        XCTAssertTrue(addedPlDirect)
        flagLock.withLock { failDirectPlaylistAddOnce = true }
        let addedPlCustom = await mk.addPlaylistToLibrary(playlistId: "ai_queue", name: "AMR AI Session", tracks: [sampleTrack])
        XCTAssertTrue(addedPlCustom)

        // 1g. Enable non-testing paths safely (with mock AppleScript provider!) to cover LocalTrackLookup, LibraryAlbums, LibraryPlaylistsSync, CatalogResolution & CloudStagingOrchestrator
        AppleScriptExecutor.shared.mockDescriptorProviderForTesting = { script in
            if script.contains("cutoffDate") {
                let outer = NSAppleEventDescriptor.list()
                let row = NSAppleEventDescriptor.list()
                row.insert(NSAppleEventDescriptor(int32: 777), at: 1)
                row.insert(NSAppleEventDescriptor(string: "Prove"), at: 2)
                row.insert(NSAppleEventDescriptor(string: "ONE OK ROCK"), at: 3)
                row.insert(NSAppleEventDescriptor(string: "Luxury Disease"), at: 4)
                row.insert(NSAppleEventDescriptor(double: 238.0), at: 5)
                outer.insert(row, at: 1)
                return outer
            }
            if script.contains("||AMR||") {
                return NSAppleEventDescriptor(string: "lib_file||AMR||777||AMR||Prove||AMR||ONE OK ROCK||AMR||Luxury Disease")
            }
            return NSAppleEventDescriptor(string: "ok")
        }
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        let libAlbums = await mk.fetchUserLibraryAlbums(forceRefresh: true)
        XCTAssertEqual(libAlbums.count, 2)
        XCTAssertNotNil(mk.getCachedUserLibraryAlbumMatch(albumId: "1640000111", name: "Luxury Disease", artist: "ONE OK ROCK"))
        _ = mk.removeRecordedAlbumFromLibrary(albumId: "1640000111", name: "Luxury Disease", artist: "ONE OK ROCK")

        let cloudPlMeta = await mk.fetchCloudLibraryPlaylistsMetadata(forceRefresh: true)
        XCTAssertGreaterThanOrEqual(cloudPlMeta.count, 2)
        let delPl = await mk.deleteUserLibraryPlaylist(playlistId: "pl.metal2010", name: "2010s Metal Essentials")
        XCTAssertTrue(delPl)

        let elig200 = await mk.inspectCatalogSongDirectCloudEligibility(catalogId: "1640000112")
        XCTAssertEqual(elig200?.isHiResLossless, true)
        XCTAssertEqual(elig200?.hasStationSeed, true)
        let elig404 = await mk.inspectCatalogSongDirectCloudEligibility(catalogId: "40499999")
        XCTAssertEqual(elig404?.isLossless, false)
        let dur = await mk.resolveCatalogSongDuration(catalogId: "1640000112")
        XCTAssertEqual(dur ?? 0, 238.0, accuracy: 0.1)

        let titleVars = await mk.resolveCatalogSongTitleVariants(catalogId: "1640000112")
        XCTAssertFalse(titleVars.isEmpty)
        _ = await mk.resolveLocalizedCatalogSongTitle(catalogId: "1640000112")

        let altByIsrc = await mk.resolveAlternateCatalogSongs(catalogId: "1640000112", name: "Prove", artist: "ONE OK ROCK", excludingIds: [])
        XCTAssertEqual(altByIsrc.first?.id, "1649999888")
        let altBySearch = await mk.resolveCatalogSongIdInUserStorefront(name: "Prove", artist: "ONE OK ROCK")
        XCTAssertNotNil(altBySearch)
        let fastIsrc = await mk.resolveFastIsrcBackupCatalogSong(catalogId: "1640000112", name: "Prove", artist: "ONE OK ROCK", excludingIds: [])
        XCTAssertEqual(fastIsrc?.id, "1649999888")

        mk.recordPreferredAlternateCatalogSong(for: "1640000112", alternate: (id: "1649999888", name: "Prove", artist: "ONE OK ROCK"))
        XCTAssertEqual(mk.preferredAlternateCatalogSong(for: "1640000112")?.id, "1649999888")
        mk.markUnstageableCatalogId("1649999888")
        XCTAssertTrue(mk.isUnstageableCatalogId("1649999888"))
        XCTAssertNil(mk.preferredAlternateCatalogSong(for: "1640000112"))
        mk.unmarkUnstageableCatalogId("1649999888")
        MusicKitManager.recordConfirmedStagedCatalogIds(["1640000112"])
        XCTAssertEqual(MusicKitManager.extractNumericCatalogId(from: sampleTrack), "1640000112")

        // LocalTrackLookup + tail harvest
        let foundLocalId = mk.findTrackDatabaseIdInMusicApp(
            name: "Prove (Remastered)",
            artist: "ONE OK ROCK",
            preferredDbId: 777,
            checkSubscriptionPlaylists: true,
            alternateTitles: ["Prove"],
            alternateArtists: ["OOR"]
        )
        XCTAssertEqual(foundLocalId, 777)
        let stagedResolved = mk.stageAndResolveCloudTrackInLibrarySync(
            id: "777", url: sampleTrack.url, name: "Prove", artist: "ONE OK ROCK"
        )
        XCTAssertEqual(stagedResolved, 777)

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.activeCustomQueue = [
                TrackInfo(id: "1640000112", numericId: nil, name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", duration: 238, catalogId: "1640000112")
            ]
        }
        let harvested = mk.harvestStagedQueueTrackDbIdsFromLibraryTailSync()
        XCTAssertEqual(harvested, 1)

        // 1h. CloudCatalogService ExploreFeed (charts + RSS fallback) & search + iTunes fallbacks
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
        catalog.invalidateExploreFeedCache()
        let feed1 = await catalog.getExploreFeed(country: "ru")
        XCTAssertNotNil(feed1["hero_cards"] ?? feed1["stations"])

        flagLock.withLock { emptyChartsMode = true }
        catalog.invalidateExploreFeedCache()
        let feedRSS = await catalog.getExploreFeed(country: "us")
        XCTAssertFalse(feedRSS.isEmpty)

        _ = await catalog.getCuratedStationsAsync(country: "ru")
        let cloudSearch = await catalog.search(query: "ONE OK ROCK", country: "ru", source: "cloud", limit: 15, offset: 0)
        XCTAssertNotNil(cloudSearch["songs"])
        let libOnlySearch = await catalog.search(query: "ONE OK ROCK", country: "ru", source: "library", limit: 15, offset: 0)
        XCTAssertNotNil(libOnlySearch["songs"])

        // Force iTunes fallback in CloudCatalogService by temporarily clearing developer token
        mk.withLock {
            mk.privateKey = nil
            mk.cachedToken = nil
            mk.tokenExpiry = nil
        }
        let itunesAlbum = await catalog.getAlbumDetails(albumId: "1640000111", country: "us")
        XCTAssertEqual(itunesAlbum?.name, "Luxury Disease")
        let itunesArtist = await catalog.getArtistDetails(artistId: nil, artistName: "ONE OK ROCK", country: "us")
        XCTAssertEqual(itunesArtist?.name, "ONE OK ROCK")
        let itunesArtSt = await mk.resolveArtistStation(artist: "ONE OK ROCK и другие", storefront: "us")
        XCTAssertEqual(itunesArtSt?.artistId, 254938840)
        let itunesTrkSt = await mk.resolveTrackStation(title: "Prove [Remaster]", artist: "ONE OK ROCK", storefront: "us")
        XCTAssertTrue(itunesTrkSt?.contains("ra.") == true)
        mk.setPrivateKeyForTesting(testKey)

        // 1i. NativeMusicCuratorService: curateMusicSession (including dynamic artist resolution), curateSessionFromTrack, curateNextWaveTracks, buildSonicBridge
        let curator = NativeMusicCuratorService.shared
        let prevCuratorEnabled = curator.isEnabled
        curator.isEnabled = true
        defer { curator.isEnabled = prevCuratorEnabled }

        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false
        let dynamicStyleSession = await curator.curateMusicSession(prompt: "в стиле Novelists", storefront: "ru")
        XCTAssertEqual(dynamicStyleSession["status"] as? String, "ok")
        XCTAssertFalse(((dynamicStyleSession["songs"] as? [[String: Any]]) ?? []).isEmpty)

        let fromTrackSession = await curator.curateSessionFromTrack(
            name: "Prove", artist: "ONE OK ROCK", album: "Luxury Disease", storefront: "ru"
        )
        XCTAssertEqual(fromTrackSession["status"] as? String, "ok")

        let nextWave = await curator.curateNextWaveTracks(
            prompt: "Audiophile Hi-Res Rock",
            storefront: "ru",
            excluding: [sampleTrack]
        )
        XCTAssertFalse(nextWave.contains(where: { $0.id == "1640000112" }))

        let bridgeOk = await curator.buildSonicBridge(
            fromQuery: "Radiohead Paranoid Android",
            toQuery: "Daft Punk Instant Crush",
            stepCount: 8,
            storefront: "ru"
        )
        XCTAssertEqual(bridgeOk["status"] as? String, "ok")
        XCTAssertEqual(bridgeOk["mode"] as? String, "sonic_bridge")

        let bridgeEmptyErr = await curator.buildSonicBridge(fromQuery: "", toQuery: "Daft Punk", stepCount: 8, storefront: "ru")
        XCTAssertEqual(bridgeEmptyErr["status"] as? String, "error")

        curator.isEnabled = false
        let bridgeDisabled = await curator.buildSonicBridge(fromQuery: "Radiohead", toQuery: "Daft Punk")
        XCTAssertEqual(bridgeDisabled["status"] as? String, "disabled")
        curator.isEnabled = prevCuratorEnabled
    }

    // MARK: - 2. CloudSettingsSyncService Status, Export/Import, Error Guards & syncNow

    func testCloudSettingsSyncServiceLifecycleExportImportAndErrorBranches() throws {
        let sync = CloudSettingsSyncService.shared
        let origCustomPath = sync.customFolderPath
        let origEnabled = sync.isEnabled

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("amr_cloudsync_cov_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer {
            sync.isEnabled = origEnabled
            sync.customFolderPath = origCustomPath
            sync.stopMonitoring()
            try? FileManager.default.removeItem(at: tmpDir)
        }

        sync.customFolderPath = tmpDir.path
        sync.isEnabled = false
        _ = sync.statusSummaryDictionary()
        _ = sync.statusDescription(isEn: true)
        _ = sync.statusDescription(isEn: false)

        sync.isEnabled = true
        _ = sync.statusDescription(isEn: true)
        _ = sync.statusDescription(isEn: false)

        let expSync = expectation(description: "syncNow completion")
        sync.syncNow(reason: "unit_test") { result in
            if case .failure(let err) = result {
                XCTFail("Unexpected syncNow failure: \(err)")
            }
            expSync.fulfill()
        }
        wait(for: [expSync], timeout: 5.0)
        _ = sync.statusSummaryDictionary()
        _ = sync.statusDescription(isEn: true)
        _ = sync.statusDescription(isEn: false)

        // Manual export & import round-trip
        let exportURL = tmpDir.appendingPathComponent("manual_backup.json")
        let exported = try sync.exportSnapshot(to: exportURL)
        XCTAssertEqual(exported.schemaVersion, CloudSyncPayload.currentSchemaVersion)
        let importedSummary = try sync.importSnapshot(from: exportURL)
        XCTAssertGreaterThanOrEqual(importedSummary.totalSyncedPresets, 0)

        // Ubiquitous .icloud placeholder guard throws waitingForICloudDownload
        let evictedTarget = tmpDir.appendingPathComponent("evicted_snapshot.json")
        let placeholder = tmpDir.appendingPathComponent(".evicted_snapshot.json.icloud")
        try Data("placeholder".utf8).write(to: placeholder)
        XCTAssertThrowsError(try CloudSettingsSyncService.ensureUbiquitousFileDownloaded(at: evictedTarget))
    }
}
