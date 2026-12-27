//
//  CoverageServerAndHTTPTests.swift
//  AMRMacTests
//
//  Comprehensive, deterministic unit & loopback integration test suite driving >90% coverage
//  across AMRMac/Sources/AMRMac/Server/*, Server/Actions/*, and Server/HTTP/*.
//

import AppKit
import CoreAudio
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Network
import PDFKit
import XCTest
import zlib
@testable import AMRMac

// MARK: - Private Deterministic URLProtocol & Server Delegate Stubs

private final class ServerCoverageMockURLProtocol: URLProtocol {
    private static let handlerLock = NSLock()
    private static var _customHandler: (@Sendable (URLRequest) -> (Int, [String: String], Data)?)?

    static var customHandler: (@Sendable (URLRequest) -> (Int, [String: String], Data)?)? {
        get { handlerLock.withLock { _customHandler } }
        set { handlerLock.withLock { _customHandler = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let (status, headers, body) = Self.resolveResponse(for: request)
        let url = request.url ?? URL(string: "https://api.music.apple.com/")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func resolveResponse(for request: URLRequest) -> (Int, [String: String], Data) {
        if let custom = customHandler?(request) {
            return custom
        }

        let urlStr = request.url?.absoluteString ?? ""
        let path = request.url?.path ?? ""
        let method = (request.httpMethod ?? "GET").uppercased()
        let jsonHeaders = ["Content-Type": "application/json; charset=utf-8"]

        if urlStr.contains("999999999") || urlStr.contains("missing_not_found") {
            return (404, jsonHeaders, Data("{\"errors\":[{\"status\":\"404\"}]}".utf8))
        }

        let sampleSong: [String: Any] = [
            "id": "1440857781",
            "type": "songs",
            "attributes": [
                "name": "Get Lucky",
                "artistName": "Daft Punk",
                "albumName": "Random Access Memories",
                "durationInMillis": 369_000,
                "trackNumber": 8,
                "discNumber": 1,
                "url": "https://music.apple.com/us/album/random-access-memories/1440857780?i=1440857781",
                "audioVariants": ["hi-res-lossless", "lossless"],
                "isMasteredForItunes": true,
                "previews": [["url": "https://audio-ssl.itunes.apple.com/itunes-assets/Music/preview.m4a"]],
                "artwork": [
                    "url": "https://is1-ssl.mzstatic.com/image/thumb/Music/{w}x{h}bb.{f}",
                    "width": 1400,
                    "height": 1400
                ]
            ] as [String: Any]
        ]

        let sampleSong2: [String: Any] = [
            "id": "1440857782",
            "type": "songs",
            "attributes": [
                "name": "Instant Crush",
                "artistName": "Daft Punk",
                "albumName": "Random Access Memories",
                "durationInMillis": 337_000,
                "trackNumber": 5,
                "discNumber": 1,
                "url": "https://music.apple.com/us/album/random-access-memories/1440857780?i=1440857782",
                "audioVariants": ["lossless"],
                "artwork": [
                    "url": "https://is1-ssl.mzstatic.com/image/thumb/Music/{w}x{h}bb.{f}"
                ]
            ] as [String: Any]
        ]

        let sampleAlbum: [String: Any] = [
            "id": "1440857780",
            "type": "albums",
            "attributes": [
                "name": "Random Access Memories",
                "artistName": "Daft Punk",
                "releaseDate": "2013-05-17",
                "trackCount": 2,
                "genreNames": ["Electronic"],
                "url": "https://music.apple.com/us/album/random-access-memories/1440857780",
                "audioVariants": ["hi-res-lossless", "lossless"],
                "isMasteredForItunes": true,
                "artwork": [
                    "url": "https://is1-ssl.mzstatic.com/image/thumb/Music/{w}x{h}bb.{f}"
                ],
                "editorialVideo": [
                    "motionDetailSquare": [
                        "video": "https://mvod.itunes.apple.com/itunes-assets/HLSVideo/motion.m3u8"
                    ]
                ]
            ] as [String: Any],
            "relationships": [
                "tracks": [
                    "data": [sampleSong, sampleSong2]
                ]
            ] as [String: Any]
        ]

        let sampleArtist: [String: Any] = [
            "id": "5468295",
            "type": "artists",
            "attributes": [
                "name": "Daft Punk",
                "genreNames": ["Electronic"],
                "url": "https://music.apple.com/us/artist/daft-punk/5468295",
                "artwork": [
                    "url": "https://is1-ssl.mzstatic.com/image/thumb/Music/{w}x{h}bb.{f}"
                ]
            ] as [String: Any],
            "views": [
                "top-songs": ["data": [sampleSong, sampleSong2]],
                "full-albums": ["data": [sampleAlbum]]
            ] as [String: Any],
            "relationships": [
                "albums": ["data": [sampleAlbum]]
            ] as [String: Any]
        ]

        let samplePlaylist: [String: Any] = [
            "id": "pl.covtest123",
            "type": "playlists",
            "attributes": [
                "name": "Daft Punk Essentials",
                "curatorName": "Apple Music",
                "url": "https://music.apple.com/us/playlist/daft-punk-essentials/pl.covtest123",
                "artwork": [
                    "url": "https://is1-ssl.mzstatic.com/image/thumb/Music/{w}x{h}bb.{f}"
                ]
            ] as [String: Any],
            "relationships": [
                "tracks": [
                    "data": [sampleSong, sampleSong2]
                ]
            ] as [String: Any]
        ]

        if method == "POST" && path.contains("/v1/me/library/playlists") {
            let payload: [String: Any] = ["data": [["id": "p.covCreated1", "type": "library-playlists"]]]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (201, jsonHeaders, data)
        }

        if method == "POST" && path.contains("/v1/me/library") {
            return (202, jsonHeaders, Data("{}".utf8))
        }

        if path.contains("/v1/me/storefront") {
            let payload: [String: Any] = [
                "data": [[
                    "id": "us",
                    "type": "storefronts",
                    "attributes": ["defaultLanguageTag": "en-US"]
                ]]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/v1/me/recommendations") {
            let payload: [String: Any] = [
                "data": [[
                    "id": "rec-group-1",
                    "type": "personal-recommendation",
                    "attributes": ["title": ["stringForDisplay": "Made for You"]],
                    "relationships": [
                        "contents": [
                            "data": [samplePlaylist, sampleAlbum]
                        ]
                    ]
                ]]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/v1/me/stations") || path.contains("/radio-stations") {
            let payload: [String: Any] = [
                "data": [[
                    "id": "ra.u-cov1",
                    "type": "stations",
                    "attributes": [
                        "name": "My Coverage Station",
                        "url": "https://music.apple.com/us/station/my-station/ra.u-cov1",
                        "isLive": false,
                        "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/Music/{w}x{h}bb.{f}"]
                    ] as [String: Any]
                ]]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/v1/me/library/albums/") && path.hasSuffix("/tracks") {
            let payload: [String: Any] = ["data": [sampleSong, sampleSong2]]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/v1/me/library/playlists") && path.hasSuffix("/tracks") {
            let payload: [String: Any] = ["data": [sampleSong, sampleSong2]]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/charts") {
            let payload: [String: Any] = [
                "results": [
                    "songs": [[
                        "chart": "most-played",
                        "data": [sampleSong, sampleSong2]
                    ]],
                    "albums": [[
                        "chart": "most-played",
                        "data": [sampleAlbum]
                    ]]
                ]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/search") && urlStr.contains("itunes.apple.com") {
            let payload: [String: Any] = [
                "resultCount": 2,
                "results": [
                    [
                        "wrapperType": "track",
                        "kind": "song",
                        "trackId": 1440857781,
                        "collectionId": 1440857780,
                        "artistId": 5468295,
                        "trackName": "Get Lucky",
                        "artistName": "Daft Punk",
                        "collectionName": "Random Access Memories",
                        "trackTimeMillis": 369_000,
                        "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/Music/100x100bb.jpg",
                        "trackViewUrl": "https://music.apple.com/us/album/random-access-memories/1440857780?i=1440857781",
                        "previewUrl": "https://audio-ssl.itunes.apple.com/itunes-assets/Music/preview.m4a"
                    ] as [String: Any],
                    [
                        "wrapperType": "collection",
                        "collectionType": "Album",
                        "collectionId": 1440857780,
                        "artistId": 5468295,
                        "collectionName": "Random Access Memories",
                        "artistName": "Daft Punk",
                        "trackCount": 2,
                        "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/Music/100x100bb.jpg",
                        "collectionViewUrl": "https://music.apple.com/us/album/random-access-memories/1440857780"
                    ] as [String: Any]
                ]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/lookup") && urlStr.contains("itunes.apple.com") {
            let payload: [String: Any] = [
                "resultCount": 2,
                "results": [
                    [
                        "wrapperType": "collection",
                        "collectionType": "Album",
                        "collectionId": 1440857780,
                        "artistId": 5468295,
                        "collectionName": "Random Access Memories",
                        "artistName": "Daft Punk",
                        "trackCount": 2,
                        "primaryGenreName": "Electronic",
                        "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/Music/100x100bb.jpg"
                    ] as [String: Any],
                    [
                        "wrapperType": "track",
                        "kind": "song",
                        "trackId": 1440857781,
                        "collectionId": 1440857780,
                        "trackName": "Get Lucky",
                        "artistName": "Daft Punk",
                        "collectionName": "Random Access Memories",
                        "trackTimeMillis": 369_000,
                        "trackNumber": 8,
                        "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/Music/100x100bb.jpg"
                    ] as [String: Any]
                ]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/search") {
            let payload: [String: Any] = [
                "results": [
                    "songs": ["data": [sampleSong, sampleSong2]],
                    "albums": ["data": [sampleAlbum]],
                    "artists": ["data": [sampleArtist]],
                    "playlists": ["data": [samplePlaylist]]
                ]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/albums/") {
            let payload: [String: Any] = ["data": [sampleAlbum]]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/artists/") {
            let payload: [String: Any] = ["data": [sampleArtist]]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/playlists/") {
            let payload: [String: Any] = ["data": [samplePlaylist]]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        if path.contains("/songs/") {
            let payload: [String: Any] = ["data": [sampleSong]]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return (200, jsonHeaders, data)
        }

        return (200, jsonHeaders, Data("{\"data\":[]}".utf8))
    }
}

private final class ServerCoverageDelegateSpy: WebSocketServerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var clientCounts: [Int] = []
    private(set) var states: [NWListener.State] = []

    func webSocketServer(_ server: WebSocketServer, didUpdateClientCount count: Int) {
        lock.withLock { clientCounts.append(count) }
    }

    func webSocketServer(_ server: WebSocketServer, didChangeState state: NWListener.State) {
        lock.withLock { states.append(state) }
    }

    var latestCount: Int? {
        lock.withLock { clientCounts.last }
    }

    var stateCount: Int {
        lock.withLock { states.count }
    }
}

// MARK: - Main Coverage Test Suite

final class CoverageServerAndHTTPTests: XCTestCase {

    private var savedMusicKitSession: URLSession!
    private var savedCloudCatalogSession: URLSession!

    override func setUp() {
        super.setUp()
        ServerCoverageMockURLProtocol.customHandler = nil
        savedMusicKitSession = MusicKitManager.shared.session
        savedCloudCatalogSession = CloudCatalogService.shared.session

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ServerCoverageMockURLProtocol.self]
        let mockSession = URLSession(configuration: config)
        MusicKitManager.shared.session = mockSession
        CloudCatalogService.shared.session = mockSession
    }

    override func tearDown() {
        ServerCoverageMockURLProtocol.customHandler = nil
        if let mk = savedMusicKitSession {
            MusicKitManager.shared.session = mk
        }
        if let cc = savedCloudCatalogSession {
            CloudCatalogService.shared.session = cc
        }
        super.tearDown()
    }

    // MARK: - Loopback TCP & WebSocket Frame Helpers

    private static func allocateFreeLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw NSError(domain: "CoverageServerAndHTTPTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }
        defer { Darwin.close(fd) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            throw NSError(domain: "CoverageServerAndHTTPTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "bind() failed"])
        }

        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {
            throw NSError(domain: "CoverageServerAndHTTPTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "getsockname() failed"])
        }
        return Int(UInt16(bigEndian: assigned.sin_port))
    }

    private static func connectLoopbackSocket(port: Int, timeoutSec: Int = 2) throws -> Int32 {
        for attempt in 0..<25 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                throw NSError(domain: "CoverageServerAndHTTPTests", code: 4)
            }
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 {
                return fd
            }
            Darwin.close(fd)
            if attempt < 24 {
                usleep(10_000)
            }
        }
        throw NSError(domain: "CoverageServerAndHTTPTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to connect to loopback port \(port)"])
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base + sent, data.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private static func readHTTPResponse(
        from fd: Int32,
        expectBody: Bool = true,
        streamingMaxBodyBytes: Int? = nil
    ) -> (statusLine: String, headers: String, body: Data, trailing: Data) {
        var acc = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        var delimRange: Range<Data.Index>? = nil

        while delimRange == nil {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            acc.append(buf, count: n)
            delimRange = acc.range(of: Data("\r\n\r\n".utf8))
            if acc.count > 2_000_000 { break }
        }

        guard let delim = delimRange else {
            let raw = String(data: acc, encoding: .utf8) ?? ""
            return (raw, raw, Data(), Data())
        }

        let headerData = acc.subdata(in: acc.startIndex..<delim.lowerBound)
        let headerStr = String(data: headerData, encoding: .utf8) ?? ""
        let statusLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        var remainder = acc.subdata(in: delim.upperBound..<acc.endIndex)

        if !expectBody || statusLine.contains(" 204 ") || statusLine.contains(" 304 ") || statusLine.contains(" 101 ") {
            return (statusLine, headerStr, Data(), remainder)
        }

        if let maxStream = streamingMaxBodyBytes {
            while remainder.count < maxStream {
                let n = Darwin.recv(fd, &buf, min(buf.count, maxStream - remainder.count), 0)
                if n <= 0 { break }
                remainder.append(buf, count: n)
            }
            return (statusLine, headerStr, Data(remainder.prefix(maxStream)), Data())
        }

        var contentLength: Int? = nil
        for line in headerStr.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                contentLength = Int(val)
                break
            }
        }

        if let cl = contentLength {
            while remainder.count < cl {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                remainder.append(buf, count: n)
            }
            let body = Data(remainder.prefix(cl))
            let trailing = remainder.count > cl ? Data(remainder.dropFirst(cl)) : Data()
            return (statusLine, headerStr, body, trailing)
        } else {
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                remainder.append(buf, count: n)
                if remainder.count > 4_000_000 { break }
            }
            return (statusLine, headerStr, remainder, Data())
        }
    }

    private static func sendSingleHTTP(
        port: Int,
        request: String,
        body: Data = Data(),
        expectBody: Bool = true,
        streamingMaxBodyBytes: Int? = nil
    ) throws -> (statusLine: String, headers: String, body: Data) {
        let fd = try connectLoopbackSocket(port: port)
        defer { Darwin.close(fd) }
        var payload = Data(request.utf8)
        if !body.isEmpty {
            payload.append(body)
        }
        writeAll(fd: fd, data: payload)
        let res = readHTTPResponse(from: fd, expectBody: expectBody, streamingMaxBodyBytes: streamingMaxBodyBytes)
        return (res.statusLine, res.headers, res.body)
    }

    private static func makeMaskedClientFrame(
        opcode: UInt8,
        payload: Data,
        fin: Bool = true,
        rsv: UInt8 = 0,
        maskKey: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
    ) -> Data {
        var frame = Data()
        let firstByte: UInt8 = (fin ? 0x80 : 0x00) | (rsv & 0x70) | (opcode & 0x0F)
        frame.append(firstByte)
        let len = payload.count
        if len <= 125 {
            frame.append(0x80 | UInt8(len))
        } else if len <= 65_535 {
            frame.append(0x80 | 126)
            var len16 = UInt16(len).bigEndian
            withUnsafeBytes(of: &len16) { frame.append(contentsOf: $0) }
        } else {
            frame.append(0x80 | 127)
            var len64 = UInt64(len).bigEndian
            withUnsafeBytes(of: &len64) { frame.append(contentsOf: $0) }
        }
        frame.append(contentsOf: maskKey)
        var masked = [UInt8](repeating: 0, count: len)
        for (idx, b) in payload.enumerated() {
            masked[idx] = b ^ maskKey[idx % 4]
        }
        frame.append(contentsOf: masked)
        return frame
    }

    private static func makeSampleOnePagePDF() -> Data {
        let out = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 400, height: 400)
        guard let consumer = CGDataConsumer(data: out as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(red: 0.15, green: 0.25, blue: 0.45, alpha: 1.0)
        ctx.fill(mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
        return out as Data
    }

    private static func makeValidMono48kWAVData(sampleCount: Int = 28_000) -> Data {
        let pcmByteLen = sampleCount * 2
        var wav = WebSocketServer.shared.makeWAVHeader(
            sampleRate: 48_000,
            bitDepth: 16,
            channels: 1,
            dataSize: pcmByteLen
        )
        var pcm = [Int16](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let t = Double(i) / 48_000.0
            let val = 0.35 * sin(2.0 * Double.pi * 120.0 * t) + 0.25 * sin(2.0 * Double.pi * 1_000.0 * t)
            pcm[i] = Int16(max(-32_000.0, min(32_000.0, val * 24_000.0))).littleEndian
        }
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }
        return wav
    }

    // MARK: - 1. BonjourAdvertiser, TVLibraryConfigurationStore, ClientDeviceRecord & ClientDeviceManager

    func testBonjourAdvertiserLifecycleAndDelegateCallbacks() {
        let advertiser = BonjourAdvertiser.shared
        let savedPort = advertiser.advertisedPort
        defer {
            advertiser.stopAdvertising()
            _ = savedPort
        }

        advertiser.startAdvertising(port: 58_191, name: "AMR Unit Coverage Service")
        XCTAssertEqual(advertiser.advertisedPort, 58_191)

        advertiser.startAdvertising(port: 58_192, name: nil)
        XCTAssertEqual(advertiser.advertisedPort, 58_192)

        let dummyService = NetService(domain: "local.", type: "_amr._tcp.", name: "Dummy", port: 58_192)
        advertiser.netServiceDidPublish(dummyService)
        advertiser.netService(dummyService, didNotPublish: [NetService.errorCode: NSNumber(value: -72000)])
        advertiser.netServiceDidStop(dummyService)
        advertiser.stopAdvertising()
    }

    func testTVLibraryConfigurationStoreExhaustiveSerializationAndParsing() throws {
        let suiteName = "org.ksholokhov.amr.cov.tvstore.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            isolatedDefaults.removePersistentDomain(forName: suiteName)
        }

        // Empty key auto-derives normalized key; explicit key is preserved
        let selAuto = TVLibraryAlbumSelection(key: "   ", id: " 123 ", name: "  Discovery  ", artist: " Daft Punk ")
        XCTAssertFalse(selAuto.key.isEmpty)
        XCTAssertEqual(selAuto.id, "123")
        XCTAssertEqual(selAuto.name, "Discovery")
        XCTAssertEqual(selAuto.artist, "Daft Punk")

        // Decode minimal JSON with omitted optional fields
        let minimalAlbumJSON = Data("{\"name\":\"Homework\",\"artist\":\"Daft Punk\"}".utf8)
        let decodedSel = try JSONDecoder().decode(TVLibraryAlbumSelection.self, from: minimalAlbumJSON)
        XCTAssertEqual(decodedSel.name, "Homework")
        XCTAssertFalse(decodedSel.key.isEmpty)

        let minimalCfgJSON = Data("{}".utf8)
        let decodedCfg = try JSONDecoder().decode(TVLibraryConfiguration.self, from: minimalCfgJSON)
        XCTAssertTrue(decodedCfg.showMyStation)
        XCTAssertEqual(decodedCfg.playlistsMode, "all")
        XCTAssertEqual(decodedCfg.albumsMode, "recent")

        let key = "CoverageTVKey"
        let store = TVLibraryConfigurationStore(userDefaults: isolatedDefaults, storageKey: key)
        store.current = TVLibraryConfiguration(
            showMyStation: false,
            showDiscoveryStation: true,
            showFavoritesMix: false,
            showHeavyRotation: true,
            playlistsMode: "SELECTED",
            selectedPlaylistNames: ["  Chill  ", "chill", "", "Jazz"],
            albumsMode: "SELECTED",
            selectedAlbums: [
                TVLibraryAlbumSelection(key: "", id: "1", name: "Album A", artist: "Artist A"),
                TVLibraryAlbumSelection(key: "", id: "1", name: "ALBUM A", artist: "artist a"),
                TVLibraryAlbumSelection(key: "", id: "2", name: "   ", artist: "IgnoredEmptyName")
            ]
        )
        XCTAssertFalse(store.current.showMyStation)
        XCTAssertEqual(store.current.playlistsMode, "selected")
        XCTAssertEqual(store.current.selectedPlaylistNames, ["Chill", "Jazz"])
        XCTAssertEqual(store.current.selectedAlbums.count, 1)

        // Reload from disk to cover init decoding + sanitize
        let reloaded = TVLibraryConfigurationStore(userDefaults: isolatedDefaults, storageKey: key)
        XCTAssertEqual(reloaded.current, store.current)

        // Exercise applyDictionary with string/NSNumber/camelCase bools & mixed arrays
        let mutated = reloaded.applyDictionary([
            "showMyStation": "true",
            "showDiscoveryStation": "0",
            "showFavoritesMix": NSNumber(value: 1),
            "showHeavyRotation": "false",
            "playlistsMode": "NONE",
            "selectedPlaylistNames": ["Alpha", 42, "Beta"],
            "albumsMode": "unknown_fallback",
            "selectedAlbums": [
                ["name": "Kind of Blue", "artist": "Miles Davis", "id": 1440, "key": ""],
                ["name": "Time Out", "artist": "Dave Brubeck", "id": NSNull(), "key": "explicit-key"],
                ["name": "   ", "artist": "Skipped"],
                "not-a-dict"
            ]
        ])
        XCTAssertTrue(mutated.showMyStation)
        XCTAssertFalse(mutated.showDiscoveryStation)
        XCTAssertTrue(mutated.showFavoritesMix)
        XCTAssertFalse(mutated.showHeavyRotation)
        XCTAssertEqual(mutated.playlistsMode, "none")
        XCTAssertEqual(mutated.selectedPlaylistNames, ["Alpha", "Beta"])
        XCTAssertEqual(mutated.albumsMode, "recent")
        XCTAssertEqual(mutated.selectedAlbums.count, 2)

        let dict = reloaded.toDictionary()
        XCTAssertEqual((dict["selected_album_keys"] as? [String])?.count, 2)
    }

    func testClientDeviceRecordAndManagerPermissionsAntiSpoofAndEviction() throws {
        let manager = ClientDeviceManager.shared
        var createdDeviceIds: [String] = []
        var createdConnIds: [UUID] = []
        let savedCallback = manager.onDevicesChanged
        defer {
            manager.onDevicesChanged = savedCallback
            for cid in createdConnIds {
                manager.unregisterConnection(connectionId: cid)
            }
            for did in createdDeviceIds {
                manager.removeDevice(deviceId: did)
            }
        }

        // 1. ClientDeviceRecord Codable, shortId (<8 & >=8), dictionary vs dictionaryWithSecret, constantTimeEqual
        let shortRec = ClientDeviceRecord(
            deviceId: "ab-cd",
            deviceName: "Tiny",
            deviceType: "tv",
            isAuthorized: true,
            lockScreenControls: false,
            deviceSecret: "too_short",
            firstSeenAt: 100,
            lastSeenAt: 200,
            lastIPAddress: "192.168.1.10"
        )
        XCTAssertEqual(shortRec.shortId, "ABCD")
        XCTAssertGreaterThanOrEqual(shortRec.deviceSecret.count, 32)
        XCTAssertNil(shortRec.dictionary["device_secret"])
        XCTAssertNotNil(shortRec.dictionaryWithSecret["device_secret"])

        var emptySecretCopy = shortRec
        emptySecretCopy.deviceSecret = ""
        XCTAssertNil(emptySecretCopy.dictionaryWithSecret["device_secret"])
        XCTAssertNotEqual(shortRec, emptySecretCopy)

        let encodedRec = try JSONEncoder().encode(shortRec)
        let decodedRec = try JSONDecoder().decode(ClientDeviceRecord.self, from: encodedRec)
        XCTAssertEqual(decodedRec.deviceId, shortRec.deviceId)

        let minimalRecData = Data("{\"deviceId\":\"1234567890\",\"deviceName\":\"Phone\",\"deviceType\":\"mobile\",\"isAuthorized\":false}".utf8)
        let minimalRec = try JSONDecoder().decode(ClientDeviceRecord.self, from: minimalRecData)
        XCTAssertTrue(minimalRec.lockScreenControls)
        XCTAssertEqual(minimalRec.shortId, "1234-5678")

        XCTAssertTrue(ClientDeviceRecord.constantTimeEqual("abcdef123456", "abcdef123456"))
        XCTAssertFalse(ClientDeviceRecord.constantTimeEqual("abcdef123456", "abcdef123457"))
        XCTAssertFalse(ClientDeviceRecord.constantTimeEqual("abc", "abcd"))
        XCTAssertFalse(ClientDeviceRecord.constantTimeEqual("", ""))

        // 2. Local API Bearer token & defaultLockScreenControls
        XCTAssertFalse(manager.validateLocalAPIToken(nil))
        XCTAssertFalse(manager.validateLocalAPIToken("   "))
        XCTAssertFalse(manager.validateLocalAPIToken("Bearer invalid"))
        XCTAssertTrue(manager.validateLocalAPIToken(manager.localAPIToken))
        XCTAssertTrue(manager.validateLocalAPIToken("Bearer \(manager.localAPIToken)"))

        XCTAssertTrue(ClientDeviceManager.defaultLockScreenControls(for: "android"))
        XCTAssertTrue(ClientDeviceManager.defaultLockScreenControls(for: "phone"))
        XCTAssertFalse(ClientDeviceManager.defaultLockScreenControls(for: "unknown_appliance"))

        // 3. Fallback names across device types, secret confirmation, anti-spoof rejection & HTTP device auth
        for (idx, dtype) in ["mobile", "tablet", "tv", "desktop", "custom"].enumerated() {
            let cid = UUID()
            createdConnIds.append(cid)
            let uid = "cov-type-\(idx)-\(UUID().uuidString.lowercased())"
            createdDeviceIds.append(uid)
            let rec = manager.registerConnection(
                connectionId: cid,
                deviceId: uid,
                deviceName: "",
                deviceType: dtype,
                preferredLockScreen: nil,
                remoteIP: "192.168.10.\(20 + idx)"
            )
            XCTAssertFalse(rec.deviceName.isEmpty)
        }

        // Short deviceId (<8) generates UUID
        let shortConn = UUID()
        createdConnIds.append(shortConn)
        let generatedRec = manager.registerConnection(
            connectionId: shortConn,
            deviceId: "tiny",
            deviceName: "",
            deviceType: "tv",
            preferredLockScreen: nil,
            remoteIP: "192.168.10.50"
        )
        createdDeviceIds.append(generatedRec.deviceId)
        XCTAssertGreaterThanOrEqual(generatedRec.deviceId.count, 8)

        // Invite token creation, reuse, timestamp validation, and auto-upgrade of existing unauthorized device
        let tokLong1 = manager.createInviteToken(ttlSeconds: 900)
        let tokLong2 = manager.createInviteToken(ttlSeconds: 900)
        XCTAssertEqual(tokLong1, tokLong2, "Active share token with >50% TTL remaining must be reused")
        let tokShort = manager.createInviteToken(ttlSeconds: 10)
        XCTAssertTrue(manager.validateInviteToken(tokShort))
        XCTAssertFalse(manager.validateInviteToken(""))
        XCTAssertFalse(manager.validateInviteToken("nonexistent"))
        XCTAssertFalse(manager.validateInviteToken(tokShort, afterTimestamp: Date().timeIntervalSince1970 + 60))

        let mainUid = "cov-main-\(UUID().uuidString.lowercased())"
        let mainConn = UUID()
        createdDeviceIds.append(mainUid)
        createdConnIds.append(mainConn)

        let customSecret = String(repeating: "a1b2", count: 16) // 64 hex chars
        let initialRec = manager.registerConnection(
            connectionId: mainConn,
            deviceId: mainUid,
            deviceName: "Studio iPad",
            deviceType: "tablet",
            preferredLockScreen: false,
            remoteIP: "192.168.55.10"
        )
        XCTAssertFalse(initialRec.isAuthorized)

        // Same-IP upgrade binds customSecret & confirms it, plus inviteToken auto-authorizes existing device
        let upgradedRec = manager.registerConnection(
            connectionId: mainConn,
            deviceId: mainUid,
            deviceName: "Studio iPad Pro",
            deviceType: "mobile",
            preferredLockScreen: nil,
            remoteIP: "192.168.55.10",
            inviteToken: tokShort,
            deviceSecret: customSecret
        )
        XCTAssertTrue(upgradedRec.isAuthorized)
        XCTAssertTrue(upgradedRec.hasConfirmedSecret)
        XCTAssertEqual(upgradedRec.deviceSecret, customSecret)

        // Spoof attempt from another connection without valid secret must be rejected!
        let spoofConn = UUID()
        createdConnIds.append(spoofConn)
        let spoofed = manager.registerConnection(
            connectionId: spoofConn,
            deviceId: mainUid,
            deviceName: "Attacker",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "192.168.55.99",
            inviteToken: nil,
            deviceSecret: "wrong_secret"
        )
        XCTAssertFalse(spoofed.isAuthorized)
        XCTAssertEqual(spoofed.deviceSecret, "")
        XCTAssertFalse(manager.isConnectionAuthorized(connectionId: spoofConn))

        // HTTP Device Authorization checks (confirmed secret requires matching secret)
        XCTAssertFalse(manager.isHTTPDeviceAuthorized(deviceId: "short", providedSecret: customSecret, remoteIP: "192.168.55.10"))
        XCTAssertFalse(manager.isHTTPDeviceAuthorized(deviceId: mainUid, providedSecret: nil, remoteIP: "192.168.55.10"))
        XCTAssertFalse(manager.isHTTPDeviceAuthorized(deviceId: mainUid, providedSecret: "bad_secret_000000000000000000000000", remoteIP: "192.168.55.10"))
        XCTAssertTrue(manager.isHTTPDeviceAuthorized(deviceId: mainUid, providedSecret: customSecret, remoteIP: "192.168.55.99"))

        // All lookup & permission mutations
        XCTAssertEqual(manager.getDeviceId(for: mainConn), mainUid)
        XCTAssertEqual(manager.getDeviceId(forConnection: mainConn), mainUid)
        XCTAssertEqual(manager.device(for: mainUid)?.deviceId, mainUid)
        XCTAssertTrue(manager.getAuthorizedConnectionIds().contains(mainConn))
        XCTAssertTrue(manager.getConnectionIds(forDeviceId: mainUid).contains(mainConn))
        XCTAssertGreaterThanOrEqual(manager.getAllDevices().count, 1)
        _ = manager.pendingCount

        manager.setAllowDACSelection(deviceId: mainUid, enabled: false)
        manager.setAllowDSPPresetSelection(deviceId: mainUid, enabled: false)
        manager.setAllowRoomMeasurement(deviceId: mainUid, enabled: false)
        manager.setAllowLateNightMode(deviceId: mainUid, enabled: false)
        manager.setAllowLibraryModification(deviceId: mainUid, enabled: false)
        manager.setLockScreenControls(deviceId: mainUid, enabled: true)

        XCTAssertFalse(manager.canConnectionSelectDAC(connectionId: mainConn))
        XCTAssertFalse(manager.canConnectionSelectDSPPreset(connectionId: mainConn))
        XCTAssertFalse(manager.canConnectionMeasureRoom(connectionId: mainConn))
        XCTAssertFalse(manager.canDeviceMeasureRoom(deviceId: mainUid))
        XCTAssertFalse(manager.canDeviceMeasureRoom(deviceId: "short"))
        XCTAssertFalse(manager.canConnectionControlLateNight(connectionId: mainConn))
        XCTAssertFalse(manager.canConnectionModifyLibrary(connectionId: mainConn))
        XCTAssertFalse(manager.canDeviceModifyLibrary(deviceId: mainUid))
        XCTAssertFalse(manager.canDeviceModifyLibrary(deviceId: "short"))

        // Pending browser connection capability denials & unbound headless connection defaults
        let pendingConn = UUID()
        createdConnIds.append(pendingConn)
        manager.markBrowserConnectionPending(connectionId: pendingConn)
        XCTAssertFalse(manager.canConnectionSelectDAC(connectionId: pendingConn))
        XCTAssertFalse(manager.canConnectionSelectDSPPreset(connectionId: pendingConn))
        XCTAssertFalse(manager.canConnectionMeasureRoom(connectionId: pendingConn))
        XCTAssertFalse(manager.canConnectionControlLateNight(connectionId: pendingConn))
        XCTAssertFalse(manager.canConnectionModifyLibrary(connectionId: pendingConn))

        let headlessConn = UUID()
        XCTAssertTrue(manager.canConnectionMeasureRoom(connectionId: headlessConn))
        XCTAssertTrue(manager.canConnectionControlLateNight(connectionId: headlessConn))
        XCTAssertTrue(manager.canConnectionModifyLibrary(connectionId: headlessConn))

        // Unknown device mutations safely no-op
        manager.setAuthorized(deviceId: "unknown-device-xyz", authorized: true)
        manager.setLockScreenControls(deviceId: "unknown-device-xyz", enabled: true)
        manager.updateDeviceName(deviceId: "unknown-device-xyz", name: "Nope")
        manager.updateDeviceName(deviceId: mainUid, name: "   ")

        // Revoking authorization purges invite tokens & blocks capability checks
        manager.setAuthorized(deviceId: mainUid, authorized: false)
        XCTAssertFalse(manager.isDeviceAuthorized(deviceId: mainUid))
        XCTAssertFalse(manager.isDeviceAuthorized(deviceId: "short"))
        XCTAssertFalse(manager.validateInviteToken(tokShort))

        // 4. Exercise >= 64 unauthorized device eviction cap
        for i in 0..<66 {
            let cid = UUID()
            let uid = String(format: "cov-evict-%03d-%@", i, UUID().uuidString.lowercased())
            createdConnIds.append(cid)
            createdDeviceIds.append(uid)
            _ = manager.registerConnection(
                connectionId: cid,
                deviceId: uid,
                deviceName: "Temp \(i)",
                deviceType: "mobile",
                preferredLockScreen: true,
                remoteIP: "10.20.30.\((i % 200) + 1)"
            )
        }
        XCTAssertLessThanOrEqual(manager.pendingCount, 64)
    }

    // MARK: - 2. WebSocketServer+Frames & WebSocketServer+Broadcast

    func testWebSocketFramingHostOriginSecurityAndBroadcastSanitizer() async {
        let server = WebSocketServer.shared

        // 1. RFC 6455 Decoder edge cases: RSV bits, unmasked client frames, fragmented/oversized control frames, 16-bit & 64-bit lengths
        var rsvBuf = Data([0x91, 0x80, 0x01, 0x02, 0x03, 0x04]) // RSV3 != 0
        var errCode: UInt16? = nil
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &rsvBuf, requireMask: true, closeErrorCode: &errCode).isEmpty)
        XCTAssertEqual(errCode, 1002)

        var unmaskedClientBuf = server.makeWebSocketFrame(payload: Data("hi".utf8), opcode: 0x01)
        errCode = nil
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &unmaskedClientBuf, requireMask: true, closeErrorCode: &errCode).isEmpty)
        XCTAssertEqual(errCode, 1002)

        var fragControlBuf = Self.makeMaskedClientFrame(opcode: 0x09, payload: Data("p".utf8), fin: false)
        errCode = nil
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &fragControlBuf, requireMask: true, closeErrorCode: &errCode).isEmpty)
        XCTAssertEqual(errCode, 1002)

        var bigControlBuf = Self.makeMaskedClientFrame(opcode: 0x09, payload: Data(repeating: 0x41, count: 130), fin: true)
        errCode = nil
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &bigControlBuf, requireMask: true, closeErrorCode: &errCode).isEmpty)
        XCTAssertEqual(errCode, 1002)

        // Incomplete 16-bit & 64-bit headers and incomplete mask key
        var inc16 = Data([0x81, 0xFE, 0x01])
        errCode = nil
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &inc16, requireMask: true, closeErrorCode: &errCode).isEmpty)
        XCTAssertNil(errCode)

        var inc64 = Data([0x81, 0xFF, 0x00, 0x00, 0x00])
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &inc64, requireMask: true, closeErrorCode: &errCode).isEmpty)

        var incMask = Data([0x81, 0x82, 0x11, 0x22])
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &incMask, requireMask: true, closeErrorCode: &errCode).isEmpty)

        // Oversized >16 MB 64-bit frame triggers 1009
        var huge64 = Data([0x82, 0xFF, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00]) // 32 MB
        errCode = nil
        XCTAssertTrue(server.decodeWebSocketFrames(buffer: &huge64, requireMask: true, closeErrorCode: &errCode).isEmpty)
        XCTAssertEqual(errCode, 1009)

        // Valid 16-bit (300 B) and 64-bit (66,000 B) masked frames + empty masked payload
        let payload300 = Data(repeating: 0x5A, count: 300)
        var frame16 = Self.makeMaskedClientFrame(opcode: 0x02, payload: payload300)
        errCode = nil
        let dec16 = server.decodeWebSocketFrames(buffer: &frame16, requireMask: true, closeErrorCode: &errCode)
        XCTAssertNil(errCode)
        XCTAssertEqual(dec16.first?.payload, payload300)

        let payload66k = Data(repeating: 0x3C, count: 66_000)
        var frame64 = Self.makeMaskedClientFrame(opcode: 0x02, payload: payload66k)
        let dec64 = server.decodeWebSocketFrames(buffer: &frame64, requireMask: true, closeErrorCode: &errCode)
        XCTAssertNil(errCode)
        XCTAssertEqual(dec64.first?.payload.count, 66_000)

        var emptyMasked = Self.makeMaskedClientFrame(opcode: 0x0A, payload: Data())
        let decEmpty = server.decodeWebSocketFrames(buffer: &emptyMasked, requireMask: true, closeErrorCode: &errCode)
        XCTAssertEqual(decEmpty.count, 1)
        XCTAssertTrue(decEmpty[0].payload.isEmpty)

        // 2. Host, Cookie, IPv4/IPv6 & WebSocket Origin validation
        let cookieHdr = "GET / HTTP/1.1\r\nHost: localhost:8080\r\nCookie: theme=oled; amr_device_uid=dev-12345678; amr_device_secret=sec99\r\n\r\n"
        XCTAssertEqual(server.extractCookie(named: "amr_device_uid", from: cookieHdr), "dev-12345678")
        XCTAssertEqual(server.extractCookie(named: "amr_device_secret", from: cookieHdr), "sec99")
        XCTAssertNil(server.extractCookie(named: "missing", from: cookieHdr))
        XCTAssertNil(server.extractCookie(named: "amr_device_uid", from: "GET / HTTP/1.1\r\n\r\n"))

        let v6ZoneConn = NWConnection(host: "fe80::1234%en0", port: 8080, using: .tcp)
        XCTAssertEqual(server.extractRemoteIP(from: v6ZoneConn), "fe80::1234")

        XCTAssertNil(WebSocketServer.splitHostAndPort("   "))
        XCTAssertNil(WebSocketServer.splitHostAndPort("[::1"))
        XCTAssertNil(WebSocketServer.splitHostAndPort("[::1]extra"))
        XCTAssertNil(WebSocketServer.splitHostAndPort("[::1]:99999"))
        XCTAssertNil(WebSocketServer.splitHostAndPort("localhost:0"))
        XCTAssertEqual(WebSocketServer.splitHostAndPort("[fe80::1%en0]:8080")?.host, "fe80::1")
        XCTAssertEqual(WebSocketServer.splitHostAndPort("[fe80::1%en0]:8080")?.port, 8080)
        XCTAssertEqual(WebSocketServer.splitHostAndPort("macmini.local.")?.host, "macmini.local")

        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("127.0.0.1"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("::1"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("::ffff:127.0.0.1"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("10.1.2.3"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("192.168.4.5"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("172.20.0.5"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("169.254.12.34"))
        XCTAssertFalse(server.isLiteralPrivateOrLoopbackIP("169.254.169.254")) // Cloud IMDS SSRF blocked
        XCTAssertFalse(server.isLiteralPrivateOrLoopbackIP("8.8.8.8"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("fd12:3456::1"))
        XCTAssertTrue(server.isLiteralPrivateOrLoopbackIP("fe80::abcd"))
        XCTAssertFalse(server.isLiteralPrivateOrLoopbackIP("2001:4860:4860::8888"))

        XCTAssertTrue(server.isValidHostHeader("localhost:8080"))
        XCTAssertTrue(server.isValidHostHeader("[::1]:8080"))
        XCTAssertTrue(server.isValidHostHeader("192.168.1.44:8080"))
        XCTAssertFalse(server.isValidHostHeader(nil))
        XCTAssertFalse(server.isValidHostHeader("attacker.example.com"))

        XCTAssertTrue(server.isPrivateOrLocalHost("macbook.local."))
        XCTAssertFalse(server.isPrivateOrLocalHost("a.b.local"))
        XCTAssertFalse(server.isPrivateOrLocalHost("router.lan"))
        XCTAssertFalse(server.isPrivateOrLocalHost(""))

        XCTAssertFalse(server.isAllowedWebSocketOrigin(""))
        XCTAssertFalse(server.isAllowedWebSocketOrigin("null"))
        XCTAssertFalse(server.isAllowedWebSocketOrigin("file:///Users/test/index.html"))
        XCTAssertTrue(server.isAllowedWebSocketOrigin("capacitor://localhost", requestHost: "192.168.1.5:8080"))
        XCTAssertFalse(server.isAllowedWebSocketOrigin("ionic://localhost", requestHost: "evil.com"))
        XCTAssertFalse(server.isAllowedWebSocketOrigin("ftp://192.168.1.5:8080"))
        XCTAssertFalse(server.isAllowedWebSocketOrigin("http://evil.com:8080", requestHost: "192.168.1.5:8080"))
        XCTAssertTrue(server.isAllowedWebSocketOrigin("http://192.168.1.5:8080", requestHost: "192.168.1.5:8080"))
        XCTAssertFalse(server.isAllowedWebSocketOrigin("http://192.168.1.5:8080", requestHost: "192.168.1.5:9090"))
        XCTAssertFalse(server.isAllowedWebSocketOrigin("http://192.168.1.5:8080", requestHost: "192.168.1.6:8080"))
        XCTAssertTrue(server.isAllowedWebSocketOrigin("http://localhost:8080", requestHost: "127.0.0.1:8080"))
        XCTAssertTrue(server.isAllowedWebSocketOrigin("http://192.168.1.5:8080", requestHost: nil))

        XCTAssertFalse(server.preferredLANIPAddress(forPeerHost: nil).isEmpty)
        XCTAssertFalse(server.preferredLANIPAddress(forPeerHost: "192.168.1.50").isEmpty)
        XCTAssertFalse(server.preferredLANIPAddress(forPeerHost: "[not-an-ip]").isEmpty)

        // 3. Per-client FIFO queue cap & worker cancellation
        let dummyConn = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)
        let qClientId = UUID()
        server.clientQueueLock.withLock {
            server.clientMessageQueues[qClientId] = Array(repeating: "{\"action\":\"ping\"}", count: WebSocketServer.maxQueuedClientMessages)
        }
        server.enqueueClientTextMessage("{\"action\":\"ping\"}", clientId: qClientId, connection: dummyConn) // dropped
        server.cancelClientWorker(for: qClientId)
        server.cancelAllClientWorkers()

        // 4. Broadcast sanitizer, envelopes, backpressure disconnect, device auth push, status & audio devices
        let station = StationInfo(id: "st.1", name: "Test Radio", subtitle: "Live", artwork: "", url: "https://music.apple.com", isLive: true, color: "#000")
        let track = TrackInfo(id: "101", name: "Track", artist: "Artist", album: "Album", duration: 180)
        let tvSel = TVLibraryAlbumSelection(key: "k1", id: "1", name: "Alb", artist: "Art")
        let complexDict: [String: Any] = [
            "any_str": AnyCodable("hi"),
            "any_null": AnyCodable(nil),
            "nested": ["arr": [1, true, Double.nan, Float.infinity, NSNumber(value: true), NSNumber(value: Double.infinity)] as [Any]],
            "station": station,
            "track": track,
            "tv_sel": tvSel,
            "null": NSNull(),
            "fallback": URL(string: "https://music.apple.com")!
        ]
        let sanitized = server.sanitizeForJSON(complexDict)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(sanitized))

        server.sendSuccess(action: "enc_test", data: station, id: "id-1", to: dummyConn)
        server.sendSuccess(action: "dict_test", data: complexDict, id: "id-2", to: dummyConn)
        server.sendError(action: "err_test", error: "Something failed", id: "id-3", to: dummyConn)
        server.sendEvent("evt_enc", data: track, to: dummyConn)
        server.sendEvent(name: "evt_dict", data: complexDict, to: dummyConn)
        server.sendBinary(Data([0x01, 0x02, 0x03]), to: dummyConn)
        server.broadcastEvent("bcast_enc", data: station)
        server.broadcastEvent(name: "bcast_dict", data: ["ok": true])

        // Outbound backpressure disconnect (> 64 pending frames) + pushDeviceAuthStatus / pushDeviceRemoved
        let bpClientId = UUID()
        let bpDeviceUid = "cov-bp-\(UUID().uuidString.lowercased())"
        let bpInvite = ClientDeviceManager.shared.createInviteToken(ttlSeconds: 60)
        let bpRecord = ClientDeviceManager.shared.registerConnection(
            connectionId: bpClientId,
            deviceId: bpDeviceUid,
            deviceName: "Backpressure Client",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "192.168.1.88",
            inviteToken: bpInvite
        )
        server.clientLock.withLock {
            server.clients[bpClientId] = dummyConn
        }
        defer {
            server.removeClient(clientId: bpClientId, connection: dummyConn)
            ClientDeviceManager.shared.removeDevice(deviceId: bpDeviceUid)
        }

        server.pushDeviceAuthStatus(for: bpRecord, newlyAuthorized: true)
        try? await Task.sleep(nanoseconds: 40_000_000)
        server.pushDeviceRemoved(for: bpRecord, connectionIds: [bpClientId])

        let objId = ObjectIdentifier(dummyConn)
        server.sendLock.withLock {
            server.pendingOutboundFrames[objId] = WebSocketServer.maxPendingOutboundFrames
        }
        server.sendText("{\"overflow\":true}", to: dummyConn) // triggers > maxPendingOutboundFrames disconnect

        server.broadcastStatus(includeQueue: true)
        server.broadcastAudioDevices()
        try? await Task.sleep(nanoseconds: 40_000_000)
    }

    // MARK: - 3. Real Ephemeral-Port WebSocketServer Lifecycle, Loopback HTTP & RFC 6455 Upgrade

    func testRealLoopbackServerLifecycleHTTPKeepAliveStaticAssetsAndWebSocketFrames() async throws {
        let server = WebSocketServer.shared
        let wasRunning = server.isRunning
        let prevPort = server.port
        let prevDelegate = server.delegate
        let spy = ServerCoverageDelegateSpy()
        server.delegate = spy

        // Ephemeral port 0 binds NWEndpoint.Port.any cleanly and stops before binding explicit port
        XCTAssertTrue(server.start(port: 0))
        server.stop()

        let port = try Self.allocateFreeLoopbackPort()
        XCTAssertTrue(server.start(port: port))
        defer {
            server.stop()
            server.port = prevPort
            server.delegate = prevDelegate
            if wasRunning {
                _ = server.start(port: prevPort)
            }
        }

        try await Task.sleep(nanoseconds: 35_000_000)
        XCTAssertTrue(server.isRunning)
        XCTAssertEqual(server.port, port)

        // 1. Disallowed Host header rejected in readInitialConnection with 403 Forbidden
        let badHostRes = try Self.sendSingleHTTP(
            port: port,
            request: "GET / HTTP/1.1\r\nHost: evil-rebind.attacker.com\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(badHostRes.statusLine.contains("403"))

        // 2. Untrusted Origin on HTTP & OPTIONS CORS preflight
        let badOriginHTTP = try Self.sendSingleHTTP(
            port: port,
            request: "GET /manifest.json HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://evil.com\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(badOriginHTTP.statusLine.contains("403"))

        let optionsRes = try Self.sendSingleHTTP(
            port: port,
            request: "OPTIONS /api/media HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nConnection: close\r\n\r\n",
            expectBody: false
        )
        XCTAssertTrue(optionsRes.statusLine.contains("204"))

        // 3. Static asset routes (/ , /index.html, /style.css, /app.js, /manifest.json, /sw.js, icons, /assets/silence.wav)
        //    with gzip compression, HEAD, ETag & If-None-Match 304 Not Modified, Range 206, Range 416, and 404
        for route in ["/", "/index.html", "/style.css", "/app.js", "/manifest.json", "/sw.js", "/apple-touch-icon.svg", "/apple-touch-icon-180.png", "/apple-touch-icon-precomposed.png", "/favicon.ico"] {
            let getRes = try Self.sendSingleHTTP(
                port: port,
                request: "GET \(route) HTTP/1.1\r\nHost: localhost:\(port)\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n"
            )
            XCTAssertTrue(getRes.statusLine.contains("200") || getRes.statusLine.contains("404"), "Unexpected status for \(route): \(getRes.statusLine)")
            if getRes.statusLine.contains("200"),
               let etag = server.extractHeader(named: "ETag", from: getRes.headers) {
                let notMod = try Self.sendSingleHTTP(
                    port: port,
                    request: "GET \(route) HTTP/1.1\r\nHost: localhost:\(port)\r\nAccept-Encoding: gzip\r\nIf-None-Match: \(etag)\r\nConnection: close\r\n\r\n",
                    expectBody: false
                )
                XCTAssertTrue(notMod.statusLine.contains("304"), "Expected 304 Not Modified for \(route) with ETag \(etag)")
            }
        }

        let headIndex = try Self.sendSingleHTTP(
            port: port,
            request: "HEAD /index.html HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n",
            expectBody: false
        )
        XCTAssertTrue(headIndex.statusLine.contains("200"))
        XCTAssertTrue(headIndex.body.isEmpty)

        // /assets/silence.wav: full 200, ETag 304, Byte-Range 206, Invalid Range 416, and missing asset 404
        let silenceFull = try Self.sendSingleHTTP(
            port: port,
            request: "GET /assets/silence.wav HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(silenceFull.statusLine.contains("200"))
        XCTAssertGreaterThan(silenceFull.body.count, 44)
        if let wavETag = server.extractHeader(named: "ETag", from: silenceFull.headers) {
            let silence304 = try Self.sendSingleHTTP(
                port: port,
                request: "GET /assets/silence.wav HTTP/1.1\r\nHost: localhost:\(port)\r\nIf-None-Match: \(wavETag)\r\nConnection: close\r\n\r\n",
                expectBody: false
            )
            XCTAssertTrue(silence304.statusLine.contains("304"))
        }

        let silenceRange206 = try Self.sendSingleHTTP(
            port: port,
            request: "GET /assets/silence.wav HTTP/1.1\r\nHost: localhost:\(port)\r\nRange: bytes=0-43\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(silenceRange206.statusLine.contains("206"))
        XCTAssertEqual(silenceRange206.body.count, 44)

        let silenceRange416 = try Self.sendSingleHTTP(
            port: port,
            request: "GET /assets/silence.wav HTTP/1.1\r\nHost: localhost:\(port)\r\nRange: bytes=999999999-999999999\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(silenceRange416.statusLine.contains("416"))

        let missingAsset = try Self.sendSingleHTTP(
            port: port,
            request: "GET /assets/does_not_exist.xyz HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(missingAsset.statusLine.contains("404"))

        let missingRoute = try Self.sendSingleHTTP(
            port: port,
            request: "GET /unknown/route HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(missingRoute.statusLine.contains("404"))

        // Path traversal safety
        XCTAssertNil(server.loadDiskOnlyWebAsset(filename: "../Package.swift"))
        XCTAssertNil(server.loadDiskOnlyWebAsset(filename: "/etc/passwd"))
        XCTAssertNil(server.loadWebBinaryAsset(subpath: "../Package.swift"))
        XCTAssertNil(server.loadWebBinaryAsset(subpath: "\\windows"))

        // 4. Split-packet HTTP POST body (exercises readRemainingHTTPBody) + HTTP/1.1 Keep-Alive second request!
        let kaFD = try Self.connectLoopbackSocket(port: port)
        defer { Darwin.close(kaFD) }
        let apiToken = ClientDeviceManager.shared.localAPIToken
        let postJson = Data("{\"reduction\":65,\"timeout\":3}".utf8)
        let postHeaders = "POST /api/duck HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nContent-Type: application/json\r\nContent-Length: \(postJson.count)\r\nConnection: keep-alive\r\n\r\n"
        Self.writeAll(fd: kaFD, data: Data(postHeaders.utf8))
        try await Task.sleep(nanoseconds: 15_000_000)
        Self.writeAll(fd: kaFD, data: postJson)
        let firstResp = Self.readHTTPResponse(from: kaFD)
        XCTAssertTrue(firstResp.statusLine.contains("200"))

        let secondReq = "POST /api/unduck HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        Self.writeAll(fd: kaFD, data: Data(secondReq.utf8))
        let secondResp = Self.readHTTPResponse(from: kaFD)
        XCTAssertTrue(secondResp.statusLine.contains("200"))

        // 5. WebSocket Upgrade: untrusted Origin -> 403, then valid invite upgrade + fragmented frames, ping/pong, binary & close!
        let wsBadOrigin = try Self.sendSingleHTTP(
            port: port,
            request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nOrigin: https://evil.example.com\r\n\r\n"
        )
        XCTAssertTrue(wsBadOrigin.statusLine.contains("403"))

        let wsInvite = ClientDeviceManager.shared.createInviteToken(ttlSeconds: 60)
        let wsUid = "cov-ws-live-\(UUID().uuidString.lowercased())"
        defer {
            ClientDeviceManager.shared.removeDevice(deviceId: wsUid)
        }

        let wsFD = try Self.connectLoopbackSocket(port: port)
        defer { Darwin.close(wsFD) }
        let wsHandshake = "GET /?invite=\(wsInvite) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nCookie: amr_device_uid=\(wsUid)\r\nOrigin: http://127.0.0.1:\(port)\r\n\r\n"
        Self.writeAll(fd: wsFD, data: Data(wsHandshake.utf8))
        let upgradeResp = Self.readHTTPResponse(from: wsFD, expectBody: false)
        XCTAssertTrue(upgradeResp.statusLine.contains("101"))

        // Send Ping (0x09), Pong (0x0A), 3-part fragmented Text message, 2-part fragmented Binary message, and Close (0x08)
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x09, payload: Data("ping!".utf8)))
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x0A, payload: Data("pong!".utf8)))

        let fragPart1 = Data("{\"action\":".utf8)
        let fragPart2 = Data("\"ping\",".utf8)
        let fragPart3 = Data("\"id\":\"f1\"}".utf8)
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x01, payload: fragPart1, fin: false))
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x00, payload: fragPart2, fin: false))
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x00, payload: fragPart3, fin: true))

        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x02, payload: Data([0xAA, 0xBB]), fin: false))
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x00, payload: Data([0xCC, 0xDD]), fin: true))
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x02, payload: Data([0x01, 0x02, 0x03]), fin: true))

        try await Task.sleep(nanoseconds: 50_000_000)
        Self.writeAll(fd: wsFD, data: Self.makeMaskedClientFrame(opcode: 0x08, payload: Data([0x03, 0xE8])))
        try await Task.sleep(nanoseconds: 30_000_000)

        // 6. WebSocket RFC 6455 error closes: invalid UTF-8 (1007), unexpected continuation (1002), unknown opcode (1002), headless Bearer WS upgrade
        let headlessWSFD = try Self.connectLoopbackSocket(port: port)
        defer { Darwin.close(headlessWSFD) }
        let headlessHandshake = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nAuthorization: Bearer \(apiToken)\r\n\r\n"
        Self.writeAll(fd: headlessWSFD, data: Data(headlessHandshake.utf8))
        let hResp = Self.readHTTPResponse(from: headlessWSFD, expectBody: false)
        XCTAssertTrue(hResp.statusLine.contains("101"))
        // Invalid UTF-8 text frame -> server closes with 1007
        Self.writeAll(fd: headlessWSFD, data: Self.makeMaskedClientFrame(opcode: 0x01, payload: Data([0xFF, 0xFE, 0xFD])))
        try await Task.sleep(nanoseconds: 25_000_000)

        let unauthWSFD = try Self.connectLoopbackSocket(port: port)
        defer { Darwin.close(unauthWSFD) }
        let unauthHandshake = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        Self.writeAll(fd: unauthWSFD, data: Data(unauthHandshake.utf8))
        _ = Self.readHTTPResponse(from: unauthWSFD, expectBody: false)
        // Continuation frame without initial fragment -> 1002 close
        Self.writeAll(fd: unauthWSFD, data: Self.makeMaskedClientFrame(opcode: 0x00, payload: Data("orphan".utf8), fin: true))
        try await Task.sleep(nanoseconds: 25_000_000)

        let badOpcodeFD = try Self.connectLoopbackSocket(port: port)
        defer { Darwin.close(badOpcodeFD) }
        Self.writeAll(fd: badOpcodeFD, data: Data(unauthHandshake.utf8))
        _ = Self.readHTTPResponse(from: badOpcodeFD, expectBody: false)
        Self.writeAll(fd: badOpcodeFD, data: Self.makeMaskedClientFrame(opcode: 0x03, payload: Data("bad".utf8), fin: true))
        try await Task.sleep(nanoseconds: 25_000_000)

        // 7. Music playerInfo notification & BitPerfectFormatDidChange notification observer coverage
        // Invoke in-process handler directly rather than OS-global DistributedNotificationCenter.post
        // so parallel xctest worker processes and any running AMR app instance are never cross-polluted.
        server.handleMusicPlayerInfoNotification(
            Notification(
                name: NSNotification.Name("com.apple.Music.playerInfo"),
                object: nil,
                userInfo: [
                    "Name": "Get Lucky",
                    "Artist": "Daft Punk",
                    "Album": "Random Access Memories",
                    "Player State": "Playing"
                ]
            )
        )
        NotificationCenter.default.post(name: .bitPerfectFormatDidChange, object: nil)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertGreaterThanOrEqual(spy.stateCount, 1)
    }

    // MARK: - 4. ActionDispatcher, AudioAndAIActions & DSPAndRoomActions (Authorized & Denied Branches)

    func testActionDispatcherAudioAIAndDSPRoomActionsAuthorizedAndPermissionDenied() async {
        let server = WebSocketServer.shared
        let manager = ClientDeviceManager.shared
        let lanConn = NWConnection(host: "192.168.88.42", port: 8080, using: .tcp)
        let loopConn = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)

        // Snapshot all singletons mutated by Audio, AI, DSP, Room, Late-Night, Mastering, Topology & WLED actions
        let savedTopologyCatalog = SignalPathTopologyStore.shared.catalogSnapshot
        let savedTVConfig = TVLibraryConfigurationStore.shared.current
        let savedDSPCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let savedWLED = WLEDDDPController.shared.getSettingsDictionary()
        let savedLateNightEnabled = LateNightDRCService.shared.isEnabled
        let savedLateNightProfile = LateNightDRCService.shared.selectedProfile
        let savedDeClip = MasteringRestorationService.shared.deClipMode
        let savedDeEsser = MasteringRestorationService.shared.deEsserMode
        let savedRoomProfiles = Set(RoomAcousticService.shared.allProfiles().map(\.id))
        let savedRoomEnabled = RoomAcousticService.shared.isCorrectionEnabled
        let savedRoomActiveId = RoomAcousticService.shared.activeProfile?.id
        let savedDLNAEnabled = DLNADiscoveryManager.shared.isEnabled
        let savedDLNAActiveUID = DLNADiscoveryManager.shared.activeRendererUID
        let savedDMREnabled = UPnPMediaRendererServer.shared.isEnabled
        let savedCloudSyncEnabled = CloudSettingsSyncService.shared.isEnabled
        let savedAIEnabled = NativeMusicCuratorService.shared.isEnabled

        let authConnId = UUID()
        let restrictedConnId = UUID()
        let pendingConnId = UUID()
        let authUid = "cov-auth-dev-\(UUID().uuidString.lowercased())"
        let restrictedUid = "cov-rest-dev-\(UUID().uuidString.lowercased())"
        let pendingUid = "cov-pend-dev-\(UUID().uuidString.lowercased())"
        let mockRendererId = "uuid:cov-mock-renderer-1"

        defer {
            server.cancelAllCurateTasks()
            RoomAcousticService.shared.stopTestSignal()
            for p in RoomAcousticService.shared.allProfiles() where !savedRoomProfiles.contains(p.id) {
                _ = RoomAcousticService.shared.deleteProfile(id: p.id)
            }
            _ = RoomAcousticService.shared.selectProfile(id: savedRoomActiveId, notifyCloudSync: false)
            RoomAcousticService.shared.setCorrectionEnabled(savedRoomEnabled, notifyCloudSync: false)

            LateNightDRCService.shared.updateState(enabled: savedLateNightEnabled, profile: savedLateNightProfile, notifyCloudSync: false)
            MasteringRestorationService.shared.updateModes(deClipMode: savedDeClip, deEsserMode: savedDeEsser, notifyCloudSync: false)
            _ = SignalPathTopologyStore.shared.replaceCatalog(savedTopologyCatalog)
            TVLibraryConfigurationStore.shared.current = savedTVConfig
            _ = WLEDDDPController.shared.updateSettings(
                enabled: savedWLED["enabled"] as? Bool,
                ip: savedWLED["ip"] as? String,
                mode: savedWLED["mode"] as? String,
                ledCount: savedWLED["led_count"] as? Int,
                brightness: savedWLED["brightness"] as? Double,
                defaultTVMode: savedWLED["default_tv_mode"] as? Bool,
                idleAutoOffSeconds: savedWLED["idle_auto_off_seconds"] as? Int
            )
            DLNADiscoveryManager.shared.lock.withLock {
                _ = DLNADiscoveryManager.shared.discoveredRenderers.removeValue(forKey: mockRendererId)
            }
            DLNADiscoveryManager.shared.activeRendererUID = savedDLNAActiveUID
            DLNADiscoveryManager.shared.setEnabled(savedDLNAEnabled)
            DLNADiscoveryManager.shared.stop()
            UPnPMediaRendererServer.shared.setEnabled(savedDMREnabled)
            CloudSettingsSyncService.shared.isEnabled = savedCloudSyncEnabled
            NativeMusicCuratorService.shared.isEnabled = savedAIEnabled
            PlaybackStateStore.shared.resetPlaybackState()

            manager.unregisterConnection(connectionId: authConnId)
            manager.unregisterConnection(connectionId: restrictedConnId)
            manager.unregisterConnection(connectionId: pendingConnId)
            manager.removeDevice(deviceId: authUid)
            manager.removeDevice(deviceId: restrictedUid)
            manager.removeDevice(deviceId: pendingUid)

            Task {
                await AudioEngineController.shared.updateConfiguration(savedDSPCfg)
            }
        }

        // Register 3 connections: (1) fully authorized, (2) authorized with all sub-permissions OFF, (3) pending unauthorized
        let invite = manager.createInviteToken(ttlSeconds: 120)
        _ = manager.registerConnection(
            connectionId: authConnId,
            deviceId: authUid,
            deviceName: "Full Admin iPad",
            deviceType: "tablet",
            preferredLockScreen: false,
            remoteIP: "192.168.88.42",
            inviteToken: invite
        )
        _ = manager.registerConnection(
            connectionId: restrictedConnId,
            deviceId: restrictedUid,
            deviceName: "Guest iPhone",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "192.168.88.43",
            inviteToken: invite
        )
        manager.setAllowDACSelection(deviceId: restrictedUid, enabled: false)
        manager.setAllowDSPPresetSelection(deviceId: restrictedUid, enabled: false)
        manager.setAllowRoomMeasurement(deviceId: restrictedUid, enabled: false)
        manager.setAllowLateNightMode(deviceId: restrictedUid, enabled: false)
        manager.setAllowLibraryModification(deviceId: restrictedUid, enabled: false)

        _ = manager.registerConnection(
            connectionId: pendingConnId,
            deviceId: pendingUid,
            deviceName: "Pending Browser",
            deviceType: "desktop",
            preferredLockScreen: false,
            remoteIP: "192.168.88.44"
        )

        func sendJSON(_ obj: [String: Any], clientId: UUID = authConnId, conn: NWConnection = lanConn) async {
            guard let data = try? JSONSerialization.data(withJSONObject: obj),
                  let text = String(data: data, encoding: .utf8) else { return }
            await server.processClientTextMessage(text, clientId: clientId, connection: conn)
        }

        // 1. ActionDispatcher core branches
        await server.processClientTextMessage("<<<invalid json>>>", clientId: authConnId, connection: lanConn)
        for i in 0..<12 {
            await sendJSON(["action": "client_log", "params": ["message": "unauth log \(i)\r\nline2", "level": "warn\n"]], clientId: pendingConnId)
        }
        await sendJSON(["action": "client_log", "params": ["message": "auth log ok", "level": "info"]], clientId: authConnId)

        // Synchronous fast-paths in dispatchClientTextMessage
        server.dispatchClientTextMessage("{\"action\":\"get_spectral_rta\",\"id\":\"s1\"}", clientId: authConnId, connection: lanConn)
        server.dispatchClientTextMessage("{\"action\":\"get_spectral_analysis\",\"id\":\"s2\"}", clientId: authConnId, connection: lanConn)

        await sendJSON(["action": "register_device", "params": ["device_id": authUid, "device_name": "Full Admin iPad", "device_type": "tablet"]], clientId: authConnId)
        await sendJSON(["action": "get_device_status"], clientId: authConnId)
        await sendJSON(["action": "get_device_status"], clientId: UUID()) // unregistered
        await sendJSON(["action": "ping", "id": "p1"], clientId: pendingConnId)
        await sendJSON(["action": "play"], clientId: pendingConnId) // rejected pending authorization

        // update_device_settings branches
        await sendJSON(["action": "update_device_settings", "params": [:]], clientId: UUID()) // missing device_id
        await sendJSON(["action": "update_device_settings", "params": ["device_id": authUid, "device_name": "Hack"]], clientId: restrictedConnId) // cross-device denied
        await sendJSON(["action": "update_device_settings", "params": ["device_name": "Pending Renamed"]], clientId: pendingConnId) // own pending rename allowed
        XCTAssertEqual(manager.getDevice(deviceId: pendingUid)?.deviceName, "Pending Renamed")
        await sendJSON(["action": "update_device_settings", "params": ["device_name": "Admin Renamed", "lock_screen_controls": true]], clientId: authConnId)
        XCTAssertEqual(manager.getDevice(deviceId: authUid)?.deviceName, "Admin Renamed")
        XCTAssertEqual(manager.getDevice(deviceId: authUid)?.lockScreenControls, true)
        await sendJSON(["action": "update_device_settings", "params": ["device_id": authUid, "lock_screen_controls": false]], clientId: UUID(), conn: loopConn)
        await sendJSON(["action": "update_device_settings", "params": ["device_id": "nonexistent-device-id"]], clientId: UUID(), conn: loopConn)

        // get_share_access_qr denied vs authorized
        await sendJSON(["action": "get_share_access_qr"], clientId: restrictedConnId)
        await sendJSON(["action": "get_share_access_qr"], clientId: authConnId)

        // Binary messages & unknown action & cancelled curate helper
        await server.processClientBinaryMessage(Data([1, 2, 3]), clientId: pendingConnId, connection: lanConn)
        await server.processClientBinaryMessage(Data([1, 2, 3, 4]), clientId: authConnId, connection: lanConn)
        server.sendCancelledCurateResponse(action: "ai_curate", id: "c1", requestId: 77, to: lanConn)
        await sendJSON(["action": "completely_unsupported_xyz"], clientId: authConnId)

        // 2. Audio, DLNA, DMR, WLED, Spectral, AI Curator, TV Config & Signal Path Topology actions
        let mockRenderer = DiscoveredDLNARenderer(
            id: mockRendererId,
            friendlyName: "Coverage UPnP Streamer",
            manufacturer: "AMR",
            modelName: "Bridge-1",
            locationURL: URL(string: "http://192.168.88.200:8200/desc.xml")!,
            isBluOS: false,
            supportsNativeDSD: false
        )
        DLNADiscoveryManager.shared.lock.withLock {
            DLNADiscoveryManager.shared.discoveredRenderers[mockRendererId] = mockRenderer
        }

        await sendJSON(["action": "get_audio_devices"], clientId: authConnId)
        await sendJSON(["action": "get_dlna_discovery_status"], clientId: authConnId)
        await sendJSON(["action": "set_dlna_discovery", "params": ["enabled": true]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_dlna_discovery", "params": ["enabled": false]], clientId: authConnId)
        DLNADiscoveryManager.shared.queue.sync {}
        DLNADiscoveryManager.shared.lock.withLock {
            DLNADiscoveryManager.shared.discoveredRenderers[mockRendererId] = mockRenderer
        }

        await sendJSON(["action": "set_audio_device", "params": ["uid": "dlna:\(mockRendererId)"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_audio_device", "params": ["uid": "dlna:missing-renderer"]], clientId: authConnId) // not found
        await sendJSON(["action": "set_audio_device", "params": ["uid": "dlna:\(mockRendererId)"]], clientId: authConnId) // selects mock DLNA
        XCTAssertEqual(DLNADiscoveryManager.shared.activeRendererUID, "dlna:\(mockRendererId)")
        await sendJSON(["action": "get_audio_devices"], clientId: authConnId) // while DLNA active

        // Blocked DSP preset selection while PCM-only DLNA renderer is active!
        await sendJSON(["action": "select_dsp_preset", "params": ["preset_id": "builtin_passthrough"]], clientId: authConnId)
        await sendJSON(["action": "set_dsp_settings", "params": ["mode": "passthrough"]], clientId: authConnId)

        // Deselect DLNA renderer (denied & authorized with isDLNAMuted restoration path)
        await sendJSON(["action": "deselect_dlna_renderer"], clientId: restrictedConnId)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isDLNAMuted = true
            PlaybackStateStore.shared.preDLNAVolume = 75
        }
        await sendJSON(["action": "deselect_dlna_renderer"], clientId: authConnId)
        XCTAssertNil(DLNADiscoveryManager.shared.activeRendererUID)

        await sendJSON(["action": "set_audio_device", "params": ["id": 999_999_999]], clientId: authConnId) // invalid CoreAudio device
        await sendJSON(["action": "get_local_dmr_status"], clientId: authConnId)
        await sendJSON(["action": "set_local_dmr", "params": ["enabled": false]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_local_dmr", "params": ["enabled": false]], clientId: authConnId)

        await sendJSON(["action": "get_wled_settings"], clientId: authConnId)
        await sendJSON(["action": "set_wled_settings", "params": ["enabled": false]], clientId: restrictedConnId) // denied
        await sendJSON([
            "action": "set_wled_settings",
            "params": [
                "enabled": false,
                "ip": "",
                "mode": "spectrum",
                "led_count": 96,
                "brightness": 0.75,
                "default_tv_mode": true,
                "idle_auto_off_seconds": 120
            ] as [String: Any]
        ], clientId: authConnId)
        await sendJSON(["action": "update_wled_palette", "params": ["colors": [[255, 60, 80], [20, 140, 255], [1, 2]]]], clientId: authConnId)

        await sendJSON(["action": "get_spectral_rta"], clientId: authConnId)
        await sendJSON(["action": "get_spectral_analysis"], clientId: authConnId)

        await sendJSON(["action": "get_ai_curator_settings", "params": ["exclude_prompts": ["jazz"]]], clientId: authConnId)
        await sendJSON(["action": "refresh_ai_prompts"], clientId: authConnId)
        let pinPromptText = "Coverage Test Noir Prompt \(UUID().uuidString.prefix(6))"
        await sendJSON(["action": "pin_ai_prompt", "params": ["prompt": pinPromptText, "label": "Noir"]], clientId: authConnId)
        await sendJSON(["action": "pin_ai_prompt", "params": ["prompt": pinPromptText, "label": "Noir"]], clientId: authConnId) // unpin

        await sendJSON(["action": "ai_curate", "request_id": 11, "params": ["prompt": "late night jazz", "auto_play": true]], clientId: authConnId)
        try? await Task.sleep(nanoseconds: 70_000_000)
        await sendJSON(["action": "ai_curate_from_track", "request_id": 12, "params": ["name": "Get Lucky", "artist": "Daft Punk", "album": "Random Access Memories", "auto_play": true]], clientId: authConnId)
        try? await Task.sleep(nanoseconds: 70_000_000)
        await sendJSON(["action": "build_sonic_bridge", "request_id": 13, "params": ["from_query": "Miles Davis", "to_query": "Daft Punk", "step_count": 4, "auto_play": true]], clientId: authConnId)
        try? await Task.sleep(nanoseconds: 70_000_000)

        await sendJSON(["action": "get_artwork_palette", "params": ["url": ""]], clientId: authConnId)
        await sendJSON(["action": "get_tv_library_config"], clientId: authConnId)
        await sendJSON(["action": "set_tv_library_config", "params": ["show_my_station": false, "playlists_mode": "none"]], clientId: authConnId)
        XCTAssertFalse(TVLibraryConfigurationStore.shared.current.showMyStation)

        SignalPathTopologyStore.shared.replace(
            SignalPathTopologyConfig(dacNameOverride: "Mac Settings Configured DAC")
        )
        await sendJSON(["action": "get_signal_path_topology"], clientId: authConnId)
        await sendJSON(["action": "set_signal_path_topology", "params": ["dac_name_override": "Blocked"]], clientId: restrictedConnId)
        await sendJSON([
            "action": "set_signal_path_topology",
            "params": ["dac_name_override": "Web Mutation Must Be Rejected"] as [String: Any]
        ], clientId: authConnId)
        XCTAssertEqual(SignalPathTopologyStore.shared.current.dacNameOverride, "Mac Settings Configured DAC")
        await sendJSON(["action": "get_info"], clientId: authConnId)

        // 3. DSP, Room Acoustic EQ, Late-Night DRC, Mastering Restoration & Cloud Sync actions
        await sendJSON(["action": "get_dsp_settings"], clientId: authConnId)
        await sendJSON(["action": "select_dsp_preset", "params": ["preset_id": "builtin_passthrough"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "select_dsp_preset", "params": ["preset_id": "missing_preset_xyz"]], clientId: authConnId)
        await sendJSON(["action": "select_dsp_preset", "params": ["preset_id": "builtin_dsd256_sacd"]], clientId: authConnId)
        await sendJSON(["action": "select_dsp_preset", "params": ["preset_id": "builtin_passthrough"]], clientId: authConnId)

        await sendJSON(["action": "set_dsp_settings", "params": ["mode": "passthrough"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_dsp_settings", "params": ["preset_id": "missing_preset_xyz"]], clientId: authConnId)
        await sendJSON(["action": "set_dsp_settings", "params": ["preset_id": "builtin_passthrough"]], clientId: authConnId)
        await sendJSON(["action": "set_dsp_settings", "params": ["dsd_rate": 512]], clientId: authConnId)
        await sendJSON([
            "action": "set_dsp_settings",
            "params": [
                "mode": "passthrough",
                "profile": "superwide",
                "clock_policy": "strict_sacd_44k1",
                "oversampler_backend": "metal:min",
                "phase_mode": "minimumPhase",
                "trellis_order": 8,
                "isi_regularizer": true,
                "headroom_db": -4.0,
                "isp_protection": true,
                "nos_dither_mode": "tpdf",
                "zoh_compensation": true,
                "hog_mode": false,
                "chunk_duration_ms": 20,
                "max_nos_pcm_rate": 384_000,
                "target_device_uid": ""
            ] as [String: Any]
        ], clientId: authConnId)
        await sendJSON([
            "action": "set_dsp_settings",
            "params": [
                "mode": "passthrough",
                "profile": "transient",
                "clock_policy": "force_dual_grid_dop",
                "oversampler_backend": "amx:lin"
            ]
        ], clientId: authConnId)
        await sendJSON([
            "action": "set_dsp_settings",
            "params": [
                "mode": "passthrough",
                "clock_policy": "hybrid_48k_pcm"
            ]
        ], clientId: authConnId)

        // Room Acoustic actions (denied + authorized lifecycle: test signal, submit 31 bands, toggle, select, rename, delete)
        await sendJSON(["action": "get_room_acoustic_settings"], clientId: authConnId)
        await sendJSON(["action": "start_room_test_signal", "params": ["duration": 1.0]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "stop_room_test_signal"], clientId: restrictedConnId) // denied
        await sendJSON(["action": "start_room_test_signal", "params": ["duration": 0.5]], clientId: authConnId)
        await sendJSON(["action": "stop_room_test_signal"], clientId: authConnId)

        await sendJSON(["action": "submit_room_measurement", "params": ["bands_db": [0.0]]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "submit_room_measurement", "params": ["bands_db": [0.0, 1.0]]], clientId: authConnId) // invalid band count
        var bands31 = [Double](repeating: 0.0, count: 31)
        bands31[6] = 6.0
        await sendJSON([
            "action": "submit_room_measurement",
            "params": [
                "bands_db": bands31,
                "name": "Coverage Listening Room",
                "mems_compensation": true
            ] as [String: Any]
        ], clientId: authConnId)

        let createdProfId = RoomAcousticService.shared.allProfiles().first(where: { !savedRoomProfiles.contains($0.id) })?.id ?? ""
        XCTAssertFalse(createdProfId.isEmpty)

        await sendJSON(["action": "set_room_correction_enabled", "params": ["enabled": false]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_room_correction_enabled", "params": ["enabled": true]], clientId: authConnId)
        await sendJSON(["action": "select_room_profile", "params": ["profile_id": createdProfId]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "select_room_profile", "params": ["profile_id": createdProfId]], clientId: authConnId)
        await sendJSON(["action": "rename_room_profile", "params": ["profile_id": createdProfId, "name": "Renamed"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "rename_room_profile", "params": ["profile_id": "missing", "name": "Renamed"]], clientId: authConnId)
        await sendJSON(["action": "rename_room_profile", "params": ["profile_id": createdProfId, "name": "Coverage Room v2"]], clientId: authConnId)
        await sendJSON(["action": "delete_room_profile", "params": ["profile_id": createdProfId]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "delete_room_profile", "params": ["profile_id": "missing"]], clientId: authConnId)
        await sendJSON(["action": "delete_room_profile", "params": ["profile_id": createdProfId]], clientId: authConnId)

        // Late-Night DRC actions
        await sendJSON(["action": "get_late_night_drc_settings"], clientId: authConnId)
        await sendJSON(["action": "set_late_night_drc_mode", "params": ["mode": "gentle"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_late_night_drc_mode", "params": ["mode": "unknown_mode"]], clientId: authConnId)
        await sendJSON(["action": "set_late_night_drc_mode", "params": ["mode": "concert"]], clientId: authConnId)
        XCTAssertEqual(LateNightDRCService.shared.mode, .concert)
        await sendJSON(["action": "set_late_night_drc", "params": ["profile": "invalid_prof"]], clientId: authConnId)
        await sendJSON(["action": "set_late_night_drc", "params": ["enabled": true, "profile": "gentle"]], clientId: authConnId)
        XCTAssertEqual(LateNightDRCService.shared.mode, .gentle)
        await sendJSON(["action": "set_late_night_drc", "params": ["profile": "off"]], clientId: authConnId)
        XCTAssertEqual(LateNightDRCService.shared.mode, .off)
        await sendJSON(["action": "set_late_night_drc", "params": [:]], clientId: authConnId)

        // Mastering Restoration actions
        await sendJSON(["action": "get_mastering_restoration_settings"], clientId: authConnId)
        await sendJSON(["action": "set_mastering_declip_mode", "params": ["mode": "gentle"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_mastering_restoration", "params": ["declip_mode": "bad"]], clientId: authConnId)
        await sendJSON(["action": "set_mastering_restoration", "params": ["deesser_mode": "bad"]], clientId: authConnId)
        await sendJSON(["action": "set_mastering_restoration", "params": ["declip_mode": "gentle", "deesser_mode": "vocal"]], clientId: authConnId)
        XCTAssertEqual(MasteringRestorationService.shared.deClipMode, .gentle)
        XCTAssertEqual(MasteringRestorationService.shared.deEsserMode, .vocal)
        await sendJSON(["action": "set_mastering_declip_mode", "params": ["mode": "studio"]], clientId: authConnId)
        await sendJSON(["action": "set_mastering_deesser_mode", "params": ["mode": "off"]], clientId: authConnId)
        XCTAssertEqual(MasteringRestorationService.shared.deClipMode, .studio)
        XCTAssertEqual(MasteringRestorationService.shared.deEsserMode, .off)

        // Cloud Sync actions
        CloudSettingsSyncService.shared.isEnabled = false
        await sendJSON(["action": "get_cloud_sync_status"], clientId: authConnId)
        await sendJSON(["action": "trigger_cloud_sync"], clientId: restrictedConnId) // denied
        await sendJSON(["action": "trigger_cloud_sync"], clientId: authConnId) // disabled error
    }

    // MARK: - 5. TransportActions, PlaybackActions, LibraryActions & CatalogAndMediaActions

    func testTransportPlaybackLibraryAndCatalogActionsEndToEnd() async {
        let server = WebSocketServer.shared
        let manager = ClientDeviceManager.shared
        let conn = NWConnection(host: "192.168.88.50", port: 8080, using: .tcp)

        let savedLock100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let savedMutingGuard = CoreAudioDeviceManager.shared.isMutingGuardEnabled
        let savedMutingGuardMs = CoreAudioDeviceManager.shared.mutingGuardDurationMs
        let savedStereoEnforced = BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled
        let savedUserToken = MusicKitManager.shared.getUserToken()
        let savedAmpEnabled = ExternalAmpTCPController.shared.isEnabled
        let savedAmpProfile = ExternalAmpTCPController.shared.profile
        let savedAmpHost = ExternalAmpTCPController.shared.host
        let savedAmpPort = ExternalAmpTCPController.shared.port
        let savedAmpCap = ExternalAmpTCPController.shared.maxVolumeCap
        let savedMockScript = AppleScriptExecutor.shared.mockDescriptorProviderForTesting
        let savedMockApp = MusicAppProvider.shared.mockMusicAppForTesting

        let authConnId = UUID()
        let restrictedConnId = UUID()
        let authUid = "cov-trans-auth-\(UUID().uuidString.lowercased())"
        let restrictedUid = "cov-trans-rest-\(UUID().uuidString.lowercased())"
        let fakeArtBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        let syntheticTrackId = ITLibraryReader.shared.registerSyntheticMappingForTesting(
            persistentIDHex: "9b4e11c2d3e4f501",
            artworkData: fakeArtBytes
        )

        defer {
            _ = MusicBridge.shared.deactivateDucking()
            PlaybackStateStore.shared.isVolumeLockedTo100 = savedLock100
            PlaybackStateStore.shared.resetPlaybackState()
            CoreAudioDeviceManager.shared.isMutingGuardEnabled = savedMutingGuard
            CoreAudioDeviceManager.shared.mutingGuardDurationMs = savedMutingGuardMs
            BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled = savedStereoEnforced
            AppleScriptExecutor.shared.mockDescriptorProviderForTesting = savedMockScript
            MusicAppProvider.shared.mockMusicAppForTesting = savedMockApp
            ExternalAmpTCPController.shared.updateConfiguration(
                profile: savedAmpProfile,
                host: savedAmpHost,
                port: savedAmpPort,
                maxVolumeCap: savedAmpCap,
                isEnabled: savedAmpEnabled
            )
            if let tok = savedUserToken, !tok.isEmpty {
                MusicKitManager.shared.setUserToken(tok)
            } else {
                MusicKitManager.shared.clearUserToken()
            }
            MusicKitManager.shared.clearRecentlyAddedAlbumsForTesting()
            LibraryService.shared.removeRecentlyAddedPlaylist(id: "pl.covtest123", name: "Daft Punk Essentials")
            LibraryService.shared.removeRecentlyAddedPlaylist(id: "custom_queue", name: "Coverage Saved Queue")
            ArtworkService.shared.clearTrackArtworkCache(id: syntheticTrackId)
            manager.unregisterConnection(connectionId: authConnId)
            manager.unregisterConnection(connectionId: restrictedConnId)
            manager.removeDevice(deviceId: authUid)
            manager.removeDevice(deviceId: restrictedUid)
        }

        let invite = manager.createInviteToken(ttlSeconds: 120)
        _ = manager.registerConnection(
            connectionId: authConnId,
            deviceId: authUid,
            deviceName: "Transport Admin",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "192.168.88.50",
            inviteToken: invite
        )
        _ = manager.registerConnection(
            connectionId: restrictedConnId,
            deviceId: restrictedUid,
            deviceName: "Transport Guest",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "192.168.88.51",
            inviteToken: invite
        )
        manager.setAllowDACSelection(deviceId: restrictedUid, enabled: false)
        manager.setAllowLibraryModification(deviceId: restrictedUid, enabled: false)

        func sendJSON(_ obj: [String: Any], clientId: UUID = authConnId) async {
            guard let data = try? JSONSerialization.data(withJSONObject: obj),
                  let text = String(data: data, encoding: .utf8) else { return }
            await server.processClientTextMessage(text, clientId: clientId, connection: conn)
        }

        // 1. Transport & Queue actions
        PlaybackStateStore.shared.isVolumeLockedTo100 = false
        await sendJSON(["action": "play"])
        await sendJSON(["action": "toggle_play_pause"]) // playing -> pause
        await sendJSON(["action": "toggle_play_pause"]) // paused -> play
        await sendJSON(["action": "pause"])
        await sendJSON(["action": "stop"])
        await sendJSON(["action": "next"])
        await sendJSON(["action": "previous"])
        await sendJSON(["action": "seek", "params": ["position": 24.5]])

        await sendJSON(["action": "set_volume", "params": ["volume": 40]])
        await sendJSON(["action": "set_volume", "params": ["vol": 45.0]])
        await sendJSON(["action": "set_volume", "params": ["volume": "50"]])
        await sendJSON(["action": "set_volume", "params": ["volume": "not_a_number"]])
        await sendJSON(["action": "step_volume", "params": ["delta": 3]])

        await sendJSON(["action": "set_amp_power", "params": ["power": true]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_amp_power", "params": ["power": true]], clientId: authConnId)
        await sendJSON(["action": "toggle_amp_mute", "params": ["muted": false]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "toggle_amp_mute", "params": ["muted": false]], clientId: authConnId)
        await sendJSON(["action": "reconnect_amp"], clientId: authConnId)

        await sendJSON(["action": "duck", "params": ["reduction": 70.0, "timeout": 5.0]])
        await sendJSON(["action": "unduck"])
        await sendJSON(["action": "set_ducking", "params": ["enabled": true, "percent": 60.0]])
        await sendJSON(["action": "set_ducking", "params": ["enabled": false]])

        await sendJSON(["action": "set_shuffle", "params": ["enabled": true]])
        await sendJSON(["action": "set_repeat", "params": ["mode": "all", "req_seq": 12]])
        await sendJSON(["action": "favorite", "params": ["favorited": true]])
        await sendJSON(["action": "favorite", "params": [:]])

        await sendJSON(["action": "set_lock_volume_100", "params": ["enabled": true]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_lock_volume_100", "params": ["enabled": false]], clientId: authConnId)
        await sendJSON(["action": "set_dac_muting_guard", "params": ["enabled": true]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_dac_muting_guard", "params": ["enabled": true, "duration_ms": 110]], clientId: authConnId)
        await sendJSON(["action": "get_dac_muting_guard"], clientId: authConnId)
        await sendJSON(["action": "set_stereo_master_enforcement", "params": ["enabled": true]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "set_stereo_master_enforcement", "params": ["enabled": false]], clientId: authConnId)
        await sendJSON(["action": "get_stereo_master_enforcement"], clientId: authConnId)

        await sendJSON(["action": "get_digital_booklet", "params": ["album": "Unknown Coverage Album", "artist": "Nobody"]])
        await sendJSON(["action": "search_and_play", "params": ["query": "Daft Punk"]])
        await sendJSON(["action": "get_status"])
        await sendJSON(["action": "set_stop_after_current", "params": ["enabled": true, "client_mutation_id": 1]])
        await sendJSON(["action": "toggle_stop_after_current", "params": ["client_mutation_id": 2]])

        let sampleTrackDict1: [String: Any] = [
            "id": "1440857781",
            "name": "Get Lucky",
            "artist": "Daft Punk",
            "album": "Random Access Memories",
            "duration": 369.0,
            "artwork_url": "https://is1-ssl.mzstatic.com/image/thumb/Music/600x600bb.jpg"
        ]
        let sampleTrackDict2: [String: Any] = [
            "id": "1440857782",
            "name": "Instant Crush",
            "artist": "Daft Punk",
            "album": "Random Access Memories",
            "duration": 337.0
        ]

        await sendJSON(["action": "queue_add", "params": ["track": sampleTrackDict1, "client_mutation_id": 3]])
        await sendJSON(["action": "queue_add", "params": ["tracks": [sampleTrackDict2], "client_mutation_id": 4]])
        await sendJSON(["action": "queue_play_next", "params": ["track": sampleTrackDict1, "client_mutation_id": 5]])
        await sendJSON(["action": "queue_play_next", "params": ["tracks": [sampleTrackDict2], "client_mutation_id": 6]])
        await sendJSON(["action": "queue_move", "params": ["from": 0, "to": 1, "client_mutation_id": 7]])
        await sendJSON(["action": "queue_play_index", "params": ["index": 0]])
        await sendJSON(["action": "get_queue"])
        await sendJSON(["action": "queue_remove", "params": ["index": 0, "client_mutation_id": 8]])
        await sendJSON(["action": "queue_clear", "params": ["client_mutation_id": 9]])

        // 2. Playback initiation actions & matchesPersonalMix matrix
        XCTAssertTrue(WebSocketServer.matchesPersonalMix(queryLower: "heavy rotation mix", candidateLower: "сейчас на повторе"))
        XCTAssertTrue(WebSocketServer.matchesPersonalMix(queryLower: "favorites mix", candidateLower: "в моём вкусе"))
        XCTAssertTrue(WebSocketServer.matchesPersonalMix(queryLower: "chill mix", candidateLower: "чилл-микс"))
        XCTAssertTrue(WebSocketServer.matchesPersonalMix(queryLower: "new music mix", candidateLower: "микс новинок"))
        XCTAssertTrue(WebSocketServer.matchesPersonalMix(queryLower: "get up! mix", candidateLower: "на старт!"))
        XCTAssertTrue(WebSocketServer.matchesPersonalMix(queryLower: "friends mix", candidateLower: "микс друзей"))
        XCTAssertFalse(WebSocketServer.matchesPersonalMix(queryLower: "rock classics", candidateLower: "jazz essentials"))

        await sendJSON(["action": "play_station", "params": ["url": "https://music.apple.com/us/station/pure-chill/ra.985484943", "name": "Pure Chill"]])
        await sendJSON(["action": "play_hero_card", "params": ["index": 1, "name": "My Station", "artist": "Apple Music", "type": "station"]])
        await sendJSON(["action": "play_playlist", "params": ["name": "Custom Mix", "tracks": [sampleTrackDict1, sampleTrackDict2], "shuffle": false]])
        await sendJSON(["action": "play_playlist", "params": ["name": "LocalNonExistent", "is_local": true]])
        await sendJSON(["action": "play_playlist", "params": ["url": "https://music.apple.com/us/playlist/daft/pl.covtest123", "name": "Daft Punk Essentials"]])
        await sendJSON(["action": "play_playlist", "params": ["name": "Replay 2026", "id": "replay_playlist"]])
        await sendJSON(["action": "play_playlist", "params": ["name": "Heavy Rotation Mix"]])
        await sendJSON(["action": "play_playlist", "params": ["name": "В моём вкусе"]])

        await sendJSON(["action": "play_history_index", "params": ["index": 0]])
        await sendJSON(["action": "play_history_track", "params": ["name": "Get Lucky", "artist": "Daft Punk"]])
        await sendJSON(["action": "play_album", "params": ["id": "1440857780", "name": "Random Access Memories", "artist": "Daft Punk", "shuffle": true]])
        await sendJSON(["action": "play_album_tracks", "params": ["name": "Random Access Memories", "artist": "Daft Punk", "tracks": [sampleTrackDict1, sampleTrackDict2], "track_index": 1]])
        await sendJSON(["action": "play_recent", "params": ["shuffle": false]])
        await sendJSON(["action": "play_cloud", "params": ["id": "1440857781", "name": "Get Lucky", "artist": "Daft Punk"]])
        await sendJSON(["action": "play_cloud", "params": ["url": "https://music.apple.com/us/album/random-access-memories/1440857780", "name": "Random Access Memories", "artist": "Daft Punk", "track_index": 1]])
        await sendJSON(["action": "play_search_results", "params": ["tracks": [sampleTrackDict1, sampleTrackDict2], "shuffle": true, "pin_start_track": true, "start_index": 0, "queue_name": "Daft Queue", "query": "Daft Punk", "curator_prompt": "French house"]])
        await sendJSON(["action": "append_search_results", "params": ["tracks": [sampleTrackDict2]]])

        // 3. Library & Catalog actions (with mocked MusicKit user token active for cloud paths)
        MusicKitManager.shared.setUserToken("cov_valid_music_user_token_1234567890")

        await sendJSON(["action": "get_playlists", "params": ["refresh": false]])
        await sendJSON(["action": "get_playlist_tracks", "params": ["url": "https://music.apple.com/us/playlist/daft/pl.covtest123", "name": "Daft Punk Essentials"]])
        await sendJSON(["action": "get_playlist_tracks", "params": ["name": "replay_playlist"]])
        await sendJSON(["action": "get_playlist_tracks", "params": ["name": "Heavy Rotation"]])
        await sendJSON(["action": "get_playlist_tracks", "params": ["name": "Favorites"]])
        await sendJSON(["action": "get_library_artists", "params": ["refresh": false]])
        await sendJSON(["action": "get_library_albums", "params": ["refresh": false]])
        await sendJSON(["action": "get_library_songs", "params": ["refresh": false]])
        await sendJSON(["action": "get_library_recent", "params": ["refresh": false]])
        await sendJSON(["action": "get_library_artist_detail", "params": ["artist": "Daft Punk"]])

        await sendJSON(["action": "add_to_library", "params": ["id": "1440857781", "name": "Get Lucky", "artist": "Daft Punk"]])
        await sendJSON(["action": "add_playlist_to_library", "params": ["is_single_track": true, "tracks": [sampleTrackDict1]]])
        await sendJSON(["action": "add_playlist_to_library", "params": ["id": "pl.covtest123", "name": "Daft Punk Essentials", "tracks": [sampleTrackDict1]]])
        await sendJSON(["action": "add_album_to_library", "params": ["id": "1440857780", "name": "Random Access Memories", "artist": "Daft Punk", "tracks": [sampleTrackDict1]]])
        await sendJSON(["action": "save_queue_to_playlist", "params": ["name": "Coverage Saved Queue", "tracks": [sampleTrackDict1, sampleTrackDict2]]])

        // Library deletion permissions & protected system playlist guard
        await sendJSON(["action": "remove_from_library", "params": ["id": "1440857781"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "remove_playlist_from_library", "params": ["name": "Музыка"]]) // protected system playlist
        await sendJSON(["action": "remove_playlist_from_library", "params": ["id": "p.nonexistent", "name": "TempCovPlaylist"]])
        await sendJSON(["action": "remove_album_from_library", "params": ["id": "1440857780", "name": "Random Access Memories", "artist": "Daft Punk"]])
        await sendJSON(["action": "remove_artist_from_library", "params": ["artist": "NonExistentCoverageArtist"]])
        await sendJSON(["action": "remove_from_library", "params": ["type": "track", "id": "1440857781", "name": "Get Lucky", "artist": "Daft Punk"]])

        // Catalog, Search, Tokens, Recommendations, Album/Artist detail, Artwork & Motion Artwork
        await sendJSON(["action": "get_stations", "params": ["country": "us"]])
        await sendJSON(["action": "search", "request_id": 88, "params": ["query": "Daft Punk", "country": "us", "limit": 10, "offset": 0]])
        await sendJSON(["action": "get_developer_token"])
        await sendJSON(["action": "prepare_apple_auth_redirect"], clientId: restrictedConnId) // denied
        await sendJSON(["action": "prepare_apple_auth_redirect"], clientId: authConnId)
        await sendJSON(["action": "set_user_token", "params": ["token": "blocked"]], clientId: restrictedConnId) // denied
        await sendJSON(["action": "get_user_token_status"])
        await sendJSON(["action": "get_catalog_charts", "params": ["country": "us"]])
        await sendJSON(["action": "get_explore", "params": ["country": "us"]])
        await sendJSON(["action": "get_personal_mixes"])
        await sendJSON(["action": "get_personal_recommendations", "params": ["limit": 5]])

        await sendJSON(["action": "get_album", "params": ["id": "1440857780", "country": "us"]])
        await sendJSON(["action": "get_album", "params": ["id": "l.covtest1", "source": "library"]])
        await sendJSON(["action": "get_album", "params": ["name": "Random Access Memories", "artist": "Daft Punk"]])
        await sendJSON(["action": "get_album", "params": ["id": "999999999"]]) // 404 -> Album not found

        await sendJSON(["action": "get_artist_detail", "params": ["id": "5468295", "artist": "Daft Punk", "source": "catalog"]])
        await sendJSON(["action": "get_artist_detail", "params": ["artist": "Daft Punk", "source": "library"]])

        await sendJSON(["action": "get_artwork", "params": ["current": true]])
        await sendJSON(["action": "get_artwork", "params": ["track_id": syntheticTrackId]])
        await sendJSON(["action": "get_artwork", "params": ["track_id": 987_654_321]])
        await sendJSON(["action": "get_artwork", "params": ["playlist": "NonExistentPlaylist"]])
        await sendJSON(["action": "get_artwork", "params": [:]])

        await sendJSON(["action": "get_account_status", "params": ["refresh": true]])
        await sendJSON(["action": "get_motion_artwork", "params": ["album_id": "1440857780", "track": "Get Lucky", "artist": "Daft Punk", "album": "Random Access Memories"]])

        // set_user_token non-empty & empty (clearing) branches
        await sendJSON(["action": "set_user_token", "params": ["token": "cov_token_updated_12345"]])
        await sendJSON(["action": "set_user_token", "params": ["token": ""]])
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    // MARK: - 6. HTTP Auth, Media API, Artwork/Booklet/Motion/Room Upload & Live WAV/PCM/DSD Streams

    func testHTTPAuthMediaAPIArtworkBookletMotionRoomAndLiveStreams() async throws {
        let server = WebSocketServer.shared
        let manager = ClientDeviceManager.shared
        let wasRunning = server.isRunning
        let prevPort = server.port
        let port = try Self.allocateFreeLoopbackPort()
        XCTAssertTrue(server.start(port: port))

        let savedLock100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let savedBookletDirs = DigitalBookletService.shared.additionalSearchDirectories
        let savedRoomProfiles = Set(RoomAcousticService.shared.allProfiles().map(\.id))
        let savedRoomEnabled = RoomAcousticService.shared.isCorrectionEnabled
        let savedRoomActiveId = RoomAcousticService.shared.activeProfile?.id
        let savedDLNAActiveUID = DLNADiscoveryManager.shared.activeRendererUID
        let savedDMREnabled = UPnPMediaRendererServer.shared.isEnabled

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("amr-http-cov-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let motionDir = (AppStorageProvider.testCachesRootDirectory ?? AMRDataDirectory.caches)
            .appendingPathComponent("MotionArtworks", isDirectory: true)
        try FileManager.default.createDirectory(at: motionDir, withIntermediateDirectories: true)
        let motionHash = String(repeating: "ab12cd34", count: 8) // 64 hex chars
        let motionFileURL = motionDir.appendingPathComponent("\(motionHash).mp4")
        let fakeMP4Data = Data(repeating: 0x66, count: 12_288)
        try fakeMP4Data.write(to: motionFileURL)

        let devConnId = UUID()
        let devUid = "cov-http-dev-\(UUID().uuidString.lowercased())"
        let noDacConnId = UUID()
        let noDacUid = "cov-http-nodac-\(UUID().uuidString.lowercased())"
        let dlnaRendererId = "uuid:cov-stream-dlna-1"
        let cachedArtKey = "https://is1-ssl.mzstatic.com/image/thumb/Music/cov_cached_600x600bb.jpg"
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xDB, 0x00, 0x43, 0x00, 0xFF, 0xD9])

        defer {
            server.closeLiveStreamConnections()
            server.stop()
            server.port = prevPort
            if wasRunning {
                _ = server.start(port: prevPort)
            }
            _ = MusicBridge.shared.deactivateDucking()
            PlaybackStateStore.shared.isVolumeLockedTo100 = savedLock100
            PlaybackStateStore.shared.resetPlaybackState()
            DigitalBookletService.shared.additionalSearchDirectories = savedBookletDirs
            DigitalBookletService.shared.clearCache()
            for p in RoomAcousticService.shared.allProfiles() where !savedRoomProfiles.contains(p.id) {
                _ = RoomAcousticService.shared.deleteProfile(id: p.id)
            }
            _ = RoomAcousticService.shared.selectProfile(id: savedRoomActiveId, notifyCloudSync: false)
            RoomAcousticService.shared.setCorrectionEnabled(savedRoomEnabled, notifyCloudSync: false)
            DLNADiscoveryManager.shared.lock.withLock {
                _ = DLNADiscoveryManager.shared.discoveredRenderers.removeValue(forKey: dlnaRendererId)
            }
            DLNADiscoveryManager.shared.activeRendererUID = savedDLNAActiveUID
            DLNADiscoveryManager.shared.stop()
            UPnPMediaRendererServer.shared.setEnabled(savedDMREnabled)
            ArtworkDiskCache.shared.remove(key: cachedArtKey)
            ArtworkDiskCache.shared.remove(key: "track_776655")
            try? FileManager.default.removeItem(at: motionFileURL)
            try? FileManager.default.removeItem(at: tempRoot)
            manager.unregisterConnection(connectionId: devConnId)
            manager.unregisterConnection(connectionId: noDacConnId)
            manager.removeDevice(deviceId: devUid)
            manager.removeDevice(deviceId: noDacUid)
        }

        try await Task.sleep(nanoseconds: 30_000_000)

        let invite = manager.createInviteToken(ttlSeconds: 120)
        let devRec = manager.registerConnection(
            connectionId: devConnId,
            deviceId: devUid,
            deviceName: "HTTP Full Device",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "127.0.0.1",
            inviteToken: invite
        )
        let noDacRec = manager.registerConnection(
            connectionId: noDacConnId,
            deviceId: noDacUid,
            deviceName: "HTTP Restricted Device",
            deviceType: "tablet",
            preferredLockScreen: false,
            remoteIP: "127.0.0.1",
            inviteToken: invite
        )
        manager.setAllowDACSelection(deviceId: noDacUid, enabled: false)
        manager.setAllowRoomMeasurement(deviceId: noDacUid, enabled: false)

        // 1. HTTPAuth helpers: Apple ID / DSID masking, query extraction, DLNA stream token & LAN artwork guards
        XCTAssertNil(WebSocketServer.maskAppleId(nil))
        XCTAssertNil(WebSocketServer.maskAppleId("   "))
        XCTAssertEqual(WebSocketServer.maskAppleId("kirill@example.com"), "k***@example.com")
        XCTAssertEqual(WebSocketServer.maskAppleId("k***@example.com"), "k***@example.com")
        XCTAssertEqual(WebSocketServer.maskAppleId("localaccount"), "l***")

        XCTAssertNil(WebSocketServer.maskDsid(nil))
        XCTAssertEqual(WebSocketServer.maskDsid("123456789"), "***6789")
        XCTAssertEqual(WebSocketServer.maskDsid("123"), "***")
        XCTAssertEqual(WebSocketServer.maskDsid("***6789"), "***6789")

        let rawHealth = AccountHealthStatus(
            status: "synchronized",
            macAppleId: "kirill@example.com",
            macDsid: "987654321",
            isSubscriptionActive: true,
            macStorefront: "143441",
            macCountryCode: "us",
            webStorefront: "us",
            isTokenValid: true,
            isTokenExpired: false,
            isAccountsMatched: true,
            message: "Signed in as kirill@example.com (DSID 987654321)",
            checkedAt: Date()
        )
        let masked = WebSocketServer.maskedAccountHealth(rawHealth)
        XCTAssertEqual(masked.macAppleId, "k***@example.com")
        XCTAssertEqual(masked.macDsid, "***4321")
        XCTAssertFalse(masked.message.contains("kirill@example.com"))
        XCTAssertFalse(masked.message.contains("987654321"))

        XCTAssertEqual(server.extractQueryParameter(named: "name", from: "/api/artwork/search?name=Daft+Punk&album=RAM%20Deluxe"), "Daft Punk")
        XCTAssertEqual(server.extractQueryParameter(named: "album", from: "/api/artwork/search?name=Daft+Punk&album=RAM%20Deluxe"), "RAM Deluxe")
        XCTAssertNil(server.extractQueryParameter(named: "missing", from: "/api/status"))

        // Register & select mock DLNA renderer at 192.168.77.25 to test stream_token validation
        let dlnaRenderer = DiscoveredDLNARenderer(
            id: dlnaRendererId,
            friendlyName: "Renderer 77.25",
            manufacturer: "AMR",
            modelName: "DSD-Net",
            locationURL: URL(string: "http://192.168.77.25:9100/desc.xml")!,
            isBluOS: false,
            supportsNativeDSD: true
        )
        DLNADiscoveryManager.shared.lock.withLock {
            DLNADiscoveryManager.shared.discoveredRenderers[dlnaRendererId] = dlnaRenderer
        }
        _ = DLNADiscoveryManager.shared.selectRenderer(uid: "dlna:\(dlnaRendererId)")
        let validStreamToken = DLNADiscoveryManager.shared.currentStreamSessionToken

        let dlnaPeerConn = NWConnection(host: "192.168.77.25", port: 8080, using: .tcp)
        let otherLanConn = NWConnection(host: "192.168.77.99", port: 8080, using: .tcp)
        let wanPeerConn = NWConnection(host: "8.8.8.8", port: 8080, using: .tcp)

        XCTAssertTrue(server.isAllowedDLNAStreamRequest(connection: dlnaPeerConn, fullPath: "/stream/live.wav?stream_token=\(validStreamToken)"))
        XCTAssertFalse(server.isAllowedDLNAStreamRequest(connection: dlnaPeerConn, fullPath: "/stream/live.wav?stream_token=invalid_short"))
        XCTAssertFalse(server.isAllowedDLNAStreamRequest(connection: otherLanConn, fullPath: "/stream/live.wav?stream_token=\(validStreamToken)"))

        XCTAssertFalse(server.isAllowedLANArtworkRequest(headerString: "GET /api/artwork HTTP/1.1\r\n\r\n", fullPath: "/api/artwork?stream_token=\(validStreamToken)", connection: wanPeerConn))
        XCTAssertTrue(server.isAllowedLANArtworkRequest(headerString: "GET /api/artwork HTTP/1.1\r\n\r\n", fullPath: "/api/artwork?stream_token=\(validStreamToken)", connection: otherLanConn))

        UPnPMediaRendererServer.shared.setEnabled(false)
        XCTAssertFalse(server.isAllowedLANArtworkRequest(headerString: "GET /api/artwork HTTP/1.1\r\nUser-Agent: BubbleUPnP\r\n\r\n", fullPath: "/api/artwork", connection: otherLanConn))

        // Browser CSRF & Ducking GET guards
        XCTAssertFalse(server.isDuckingGETRequestAuthorized(
            headerString: "GET /api/duck HTTP/1.1\r\nHost: localhost:\(port)\r\nSec-Fetch-Site: cross-site\r\nAuthorization: Bearer \(manager.localAPIToken)\r\n\r\n",
            fullPath: "/api/duck",
            connection: otherLanConn
        ))
        XCTAssertFalse(server.isDuckingGETRequestAuthorized(
            headerString: "GET /api/duck HTTP/1.1\r\nHost: localhost:\(port)\r\nCookie: amr_device_uid=\(devUid)\r\n\r\n",
            fullPath: "/api/duck",
            connection: otherLanConn
        ))
        XCTAssertTrue(server.isDuckingGETRequestAuthorized(
            headerString: "GET /api/duck HTTP/1.1\r\nHost: localhost:\(port)\r\nX-AMR-Device-ID: \(devUid)\r\nX-AMR-Device-Secret: \(devRec.deviceSecret)\r\n\r\n",
            fullPath: "/api/duck",
            connection: otherLanConn
        ))

        // Unauthenticated browser on loopback must fail isHTTPRequestAuthorized
        let browserLoopHeader = "GET /api/status HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nOrigin: http://localhost:\(port)\r\n\r\n"
        let loopNW = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)
        XCTAssertFalse(server.isHTTPRequestAuthorized(headerString: browserLoopHeader, fullPath: "/api/status", bodyData: Data(), connection: loopNW))

        // JSON body device_id extraction in isHTTPRequestAuthorized
        let bodyAuthData = Data("{\"params\":{\"deviceId\":\"\(devUid)\"}}".utf8)
        let bodyAuthHdr = "POST /api/media HTTP/1.1\r\nHost: 192.168.77.1:\(port)\r\nX-AMR-Device-Secret: \(devRec.deviceSecret)\r\n\r\n"
        XCTAssertTrue(server.isHTTPRequestAuthorized(headerString: bodyAuthHdr, fullPath: "/api/media", bodyData: bodyAuthData, connection: otherLanConn))

        // 2. /api/status, /api/duck & /api/unduck (GET/HEAD/POST) over real loopback HTTP
        let apiToken = manager.localAPIToken

        let unauthStatus = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/status HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(unauthStatus.statusLine.contains("403"))

        let authStatus = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/status HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(authStatus.statusLine.contains("200"))

        let headDuck = try Self.sendSingleHTTP(
            port: port,
            request: "HEAD /api/duck HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n",
            expectBody: false
        )
        XCTAssertTrue(headDuck.statusLine.contains("405"))

        let unauthGetDuck = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/duck HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(unauthGetDuck.statusLine.contains("403"))

        let authGetDuck = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/duck?reduction=75&timeout=4 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(authGetDuck.statusLine.contains("200"))

        let authGetUnduck = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/unduck HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(authGetUnduck.statusLine.contains("200"))

        let unauthPostDuck = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/duck HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
            body: Data("{}".utf8)
        )
        XCTAssertTrue(unauthPostDuck.statusLine.contains("403"))

        // 3. POST /api/media exhaustive endpoint coverage
        let unauthMedia = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/media HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
            body: Data("{}".utf8)
        )
        XCTAssertTrue(unauthMedia.statusLine.contains("403"))

        let missingEndpointMedia = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/media HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
            body: Data("{}".utf8)
        )
        XCTAssertTrue(missingEndpointMedia.statusLine.contains("400"))

        let mediaPayloads: [[String: Any]] = [
            ["endpoint": "play"],
            ["endpoint": "pause"],
            ["endpoint": "play_pause"],
            ["endpoint": "next"],
            ["endpoint": "previous"],
            ["endpoint": "stop"],
            ["endpoint": "set_volume", "params": ["volume": 35]],
            ["endpoint": "set_volume", "params": ["vol": 40]],
            ["endpoint": "set_volume", "params": ["volume": "45"]],
            ["endpoint": "set_volume", "params": [:]],
            ["endpoint": "set_lock_volume_100", "device_id": devUid, "params": ["enabled": false]],
            ["endpoint": "duck", "params": ["reduction": 70, "timeout": 5]],
            ["endpoint": "unduck"],
            ["endpoint": "set_ducking", "params": ["enabled": true, "percent": 60]],
            ["endpoint": "set_ducking", "params": ["enabled": false]],
            ["endpoint": "search_and_play", "params": ["query": "Daft Punk"]],
            ["endpoint": "status"],
            ["endpoint": "play_playlist", "params": ["playlist": "Daft Punk", "shuffle": false]],
            ["endpoint": "play_queue_index", "params": ["index": 0]],
            ["endpoint": "play_history_index", "params": ["index": 0]],
            ["endpoint": "queue"],
            ["endpoint": "search", "params": ["query": "Daft Punk", "country": "us"]],
            ["endpoint": "play_cloud", "params": ["id": "1440857781", "name": "Get Lucky", "artist": "Daft Punk"]],
            ["endpoint": "play_cloud", "params": ["url": "https://music.apple.com/us/album/random-access-memories/1440857780", "name": "RAM", "artist": "Daft Punk", "track_index": 1]],
            ["endpoint": "play_station", "params": ["name": "Pure Chill", "url": "https://music.apple.com/us/station/pure-chill/ra.985484943"]],
            ["endpoint": "get_account_status", "params": ["refresh": false]],
            ["endpoint": "unknown_media_endpoint"]
        ]
        for mp in mediaPayloads {
            let body = try JSONSerialization.data(withJSONObject: mp)
            let res = try Self.sendSingleHTTP(
                port: port,
                request: "POST /api/media HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n",
                body: body
            )
            XCTAssertTrue(res.statusLine.contains("200"), "Expected 200 OK for /api/media payload \(mp), got \(res.statusLine)")
        }

        // DAC-restricted device denied on set_lock_volume_100 in /api/media
        let deniedLockBody = try JSONSerialization.data(withJSONObject: ["endpoint": "set_lock_volume_100", "params": ["enabled": true]])
        let deniedLockRes = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/media HTTP/1.1\r\nHost: localhost:\(port)\r\nX-AMR-Device-ID: \(noDacUid)\r\nX-AMR-Device-Secret: \(noDacRec.deviceSecret)\r\nContent-Type: application/json\r\nContent-Length: \(deniedLockBody.count)\r\nConnection: close\r\n\r\n",
            body: deniedLockBody
        )
        XCTAssertTrue(deniedLockRes.statusLine.contains("403"))

        // 4. HTTP Artwork endpoints (/api/artwork, /api/artwork/search, /api/artwork/track, /api/artwork/playlist)
        ArtworkDiskCache.shared.set(key: cachedArtKey, data: fakeJPEG)
        ArtworkDiskCache.shared.set(key: "track_776655", data: fakeJPEG)
        ArtworkService.shared.setPlaylistArtworkUrl(name: "CoverageCachedPlaylist", url: cachedArtKey)
        try await Task.sleep(nanoseconds: 25_000_000)

        for artPath in [
            "/api/artwork",
            "/api/artwork/search?name=My%20Station",
            "/api/artwork/search?name=Discovery%20Station",
            "/api/artwork/search?name=Heavy%20Rotation",
            "/api/artwork/search?name=Apple%20Music%201",
            "/api/artwork/search?name=Get%20Lucky&artist=Daft%20Punk&album=Random%20Access%20Memories",
            "/api/artwork/track?name=My%20Station",
            "/api/artwork/track?name=Discovery%20Station",
            "/api/artwork/track?name=Heavy%20Rotation",
            "/api/artwork/track?id=776655",
            "/api/artwork/track?id=99887766&name=Get%20Lucky&artist=Daft%20Punk",
            "/api/artwork/playlist?name=",
            "/api/artwork/playlist?name=CoverageCachedPlaylist",
            "/api/artwork/playlist?name=UncachedPlaylistName"
        ] {
            let res = try Self.sendSingleHTTP(
                port: port,
                request: "GET \(artPath) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
            )
            XCTAssertTrue(res.statusLine.contains("200") || res.statusLine.contains("302"), "Unexpected artwork status for \(artPath): \(res.statusLine)")
        }

        // Direct bytes mode via stream_token (UPnP/DLNA peer without app token; Mozilla UA forces isHTTPRequestAuthorized=false while stream_token passes isAllowedLANArtworkRequest)
        let directStationArt = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/artwork/search?name=My%20Station&stream_token=\(validStreamToken) HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0 (BubbleUPnP)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(directStationArt.statusLine.contains("200"))

        // 5. HTTP Motion Artwork (/api/artwork/motion.mp4): 403, 404, HEAD, ETag 304, Range 206, Range 416 & Full 200 stream
        let unauthMotion = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/artwork/motion.mp4?hash=\(motionHash) HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(unauthMotion.statusLine.contains("403"))

        let missingMotion = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/artwork/motion.mp4?hash=0000 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(missingMotion.statusLine.contains("404"))

        let headMotion = try Self.sendSingleHTTP(
            port: port,
            request: "HEAD /api/artwork/motion.mp4?hash=\(motionHash) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n",
            expectBody: false
        )
        XCTAssertTrue(headMotion.statusLine.contains("200"))

        if let motionETag = server.extractHeader(named: "ETag", from: headMotion.headers) {
            let motion304 = try Self.sendSingleHTTP(
                port: port,
                request: "GET /api/artwork/motion.mp4?hash=\(motionHash) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nIf-None-Match: \(motionETag)\r\nConnection: close\r\n\r\n",
                expectBody: false
            )
            XCTAssertTrue(motion304.statusLine.contains("304"))
        }

        let motion206 = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/artwork/motion.mp4?hash=\(motionHash) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nRange: bytes=0-1023\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(motion206.statusLine.contains("206"))
        XCTAssertEqual(motion206.body.count, 1024)

        let motion416 = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/artwork/motion.mp4?hash=\(motionHash) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nRange: bytes=9999999-99999999\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(motion416.statusLine.contains("416"))

        let motionFull = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/artwork/motion.mp4?hash=\(motionHash) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(motionFull.statusLine.contains("200"))
        XCTAssertEqual(motionFull.body.count, fakeMP4Data.count)

        // 6. HTTP Digital Booklet endpoints (/api/booklet/info, /api/booklet/page, /api/booklet/pdf)
        let bookletAlbumDir = tempRoot
            .appendingPathComponent("CoverageArtist", isDirectory: true)
            .appendingPathComponent("CoverageBookletAlbum", isDirectory: true)
        try FileManager.default.createDirectory(at: bookletAlbumDir, withIntermediateDirectories: true)
        let pdfData = Self.makeSampleOnePagePDF()
        try pdfData.write(to: bookletAlbumDir.appendingPathComponent("Digital Booklet - Coverage.pdf"))
        DigitalBookletService.shared.additionalSearchDirectories = [tempRoot]
        DigitalBookletService.shared.clearCache()

        let unauthBooklet = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/booklet/info?album=CoverageBookletAlbum&artist=CoverageArtist HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(unauthBooklet.statusLine.contains("403"))

        let bookletInfoRes = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/booklet/info?album=CoverageBookletAlbum&artist=CoverageArtist&refresh=1 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(bookletInfoRes.statusLine.contains("200"))
        let decodedBooklet = try JSONDecoder().decode(BookletInfo.self, from: bookletInfoRes.body)
        XCTAssertTrue(decodedBooklet.available)

        let bookletPageOK = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/booklet/page?id=\(decodedBooklet.bookletId)&page=0&scale=600 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(bookletPageOK.statusLine.contains("200"))
        XCTAssertGreaterThan(bookletPageOK.body.count, 100)

        let bookletPage404 = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/booklet/page?id=missing_id&page=9 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(bookletPage404.statusLine.contains("404"))

        let bookletPdfOK = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/booklet/pdf?id=\(decodedBooklet.bookletId) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(bookletPdfOK.statusLine.contains("200"))
        XCTAssertEqual(bookletPdfOK.body.count, pdfData.count)

        let bookletPdf404 = try Self.sendSingleHTTP(
            port: port,
            request: "GET /api/booklet/pdf?id=missing_id HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(bookletPdf404.statusLine.contains("404"))

        // 7. POST /api/room-measurement/analyze (403 unauth, 403 disabled permission, 400 short audio, 200 valid 48k WAV!)
        let unauthRoom = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/room-measurement/analyze HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nContent-Length: 4\r\nConnection: close\r\n\r\n",
            body: Data([1, 2, 3, 4])
        )
        XCTAssertTrue(unauthRoom.statusLine.contains("403"))

        let deniedRoom = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/room-measurement/analyze HTTP/1.1\r\nHost: localhost:\(port)\r\nX-AMR-Device-ID: \(noDacUid)\r\nX-AMR-Device-Secret: \(noDacRec.deviceSecret)\r\nContent-Type: audio/wav\r\nContent-Length: 4\r\nConnection: close\r\n\r\n",
            body: Data([1, 2, 3, 4])
        )
        XCTAssertTrue(deniedRoom.statusLine.contains("403"))

        let shortRoom = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/room-measurement/analyze HTTP/1.1\r\nHost: localhost:\(port)\r\nX-AMR-Device-ID: \(devUid)\r\nX-AMR-Device-Secret: \(devRec.deviceSecret)\r\nContent-Type: audio/wav\r\nContent-Length: 8\r\nConnection: close\r\n\r\n",
            body: Data(repeating: 0, count: 8)
        )
        XCTAssertTrue(shortRoom.statusLine.contains("400"))

        let validRoomWAV = Self.makeValidMono48kWAVData(sampleCount: 28_000)
        let okRoom = try Self.sendSingleHTTP(
            port: port,
            request: "POST /api/room-measurement/analyze?name=HTTP+Room+Test HTTP/1.1\r\nHost: localhost:\(port)\r\nX-AMR-Device-ID: \(devUid)\r\nX-AMR-Device-Secret: \(devRec.deviceSecret)\r\nContent-Type: audio/wav\r\nContent-Length: \(validRoomWAV.count)\r\nConnection: close\r\n\r\n",
            body: validRoomWAV
        )
        XCTAssertTrue(okRoom.statusLine.contains("200"))

        // 8. Live audio stream endpoints (/stream/live.wav, /stream/live.pcm, /stream/live.dff, /stream/live.dsf, /stream/live-dsp.wav)
        XCTAssertEqual(WebSocketServer.resolveValidatedNetworkDSPMime(path: "/stream/live.dff", requestedMime: nil, userAgent: "Music Player Daemon 0.23.15"), "application/x-dff")
        XCTAssertEqual(WebSocketServer.resolveValidatedNetworkDSPMime(path: "/stream/live.dsf", requestedMime: nil, userAgent: "Music Player Daemon 0.23.15"), "application/x-dsf")
        XCTAssertEqual(WebSocketServer.resolveValidatedNetworkDSPMime(path: "/stream/live.dff", requestedMime: "audio/dff", userAgent: "UPnP/1.0"), "audio/dff")
        XCTAssertEqual(WebSocketServer.resolveValidatedNetworkDSPMime(path: "/stream/live.dsf", requestedMime: "invalid/mime", userAgent: "UPnP/1.0"), "audio/x-dsf")
        XCTAssertEqual(WebSocketServer.resolveValidatedNetworkDSPMime(path: "/stream/live-dsp.wav", requestedMime: "audio/x-wav", userAgent: nil), "audio/x-wav")

        // Odd-byte tail coverage in convertLittleEndianPCMToNetworkByteOrder
        XCTAssertEqual(WebSocketServer.convertLittleEndianPCMToNetworkByteOrder(Data(), bitDepth: 24), Data())
        XCTAssertEqual(WebSocketServer.convertLittleEndianPCMToNetworkByteOrder(Data([0x01, 0x02, 0x03, 0xFF]), bitDepth: 24), Data([0x03, 0x02, 0x01, 0xFF]))
        XCTAssertEqual(WebSocketServer.convertLittleEndianPCMToNetworkByteOrder(Data([0x01, 0x02, 0xEE]), bitDepth: 16), Data([0x02, 0x01, 0xEE]))

        let unauthStream = try Self.sendSingleHTTP(
            port: port,
            request: "GET /stream/live.wav?stream_token=invalid HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(unauthStream.statusLine.contains("403"))

        let unauthDSDStream = try Self.sendSingleHTTP(
            port: port,
            request: "GET /stream/live.dff?stream_token=invalid HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(unauthDSDStream.statusLine.contains("403"))

        for headStreamPath in ["/stream/live.wav", "/stream/live.pcm", "/stream/live.dff", "/stream/live.dsf", "/stream/live-dsp.wav"] {
            let headRes = try Self.sendSingleHTTP(
                port: port,
                request: "HEAD \(headStreamPath) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\nUser-Agent: Music Player Daemon 0.23.15\r\nConnection: close\r\n\r\n",
                expectBody: false
            )
            XCTAssertTrue(headRes.statusLine.contains("200"), "Expected 200 OK for HEAD \(headStreamPath)")
        }

        // Open real GET streams and verify WAV ("RIFF"), DSDIFF ("FRM8"), and DSF ("DSD ") container headers!
        let wavStream = try Self.sendSingleHTTP(
            port: port,
            request: "GET /stream/live.wav?rate=48000&bits=24 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\n\r\n",
            streamingMaxBodyBytes: 44
        )
        XCTAssertTrue(wavStream.statusLine.contains("200"))
        XCTAssertEqual(String(data: wavStream.body.prefix(4), encoding: .ascii), "RIFF")

        let dffStream = try Self.sendSingleHTTP(
            port: port,
            request: "GET /stream/live.dff?in_rate=44100&rate=2822400 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\n\r\n",
            streamingMaxBodyBytes: 16
        )
        XCTAssertTrue(dffStream.statusLine.contains("200"))
        XCTAssertEqual(String(data: dffStream.body.prefix(4), encoding: .ascii), "FRM8")

        let dsfStream = try Self.sendSingleHTTP(
            port: port,
            request: "GET /stream/live.dsf?in_rate=48000&rate=3072000 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\n\r\n",
            streamingMaxBodyBytes: 16
        )
        XCTAssertTrue(dsfStream.statusLine.contains("200"))
        XCTAssertEqual(String(data: dsfStream.body.prefix(4), encoding: .ascii), "DSD ")

        let dspWavStream = try Self.sendSingleHTTP(
            port: port,
            request: "GET /stream/live-dsp.wav?in_rate=44100&rate=176400 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\n\r\n",
            streamingMaxBodyBytes: 44
        )
        XCTAssertTrue(dspWavStream.statusLine.contains("200"))
        XCTAssertEqual(String(data: dspWavStream.body.prefix(4), encoding: .ascii), "RIFF")

        // Keep an active /stream/live.pcm socket open briefly to verify hasActiveLiveStreamConnections & closeLiveStreamConnections()
        let pcmFD = try Self.connectLoopbackSocket(port: port)
        defer { Darwin.close(pcmFD) }
        Self.writeAll(
            fd: pcmFD,
            data: Data("GET /stream/live.pcm?rate=44100&bits=16 HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(apiToken)\r\n\r\n".utf8)
        )
        let pcmHdr = Self.readHTTPResponse(from: pcmFD, expectBody: false)
        XCTAssertTrue(pcmHdr.statusLine.contains("200"))
        XCTAssertTrue(pcmHdr.headers.contains("audio/L16;rate=44100;channels=2"))
        XCTAssertTrue(server.hasActiveLiveStreamConnections)
        server.closeLiveStreamConnections()
        XCTAssertFalse(server.hasActiveLiveStreamConnections)
    }
}
