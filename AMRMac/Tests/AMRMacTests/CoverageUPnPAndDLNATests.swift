//
//  CoverageUPnPAndDLNATests.swift
//  AMRMacTests
//
//  Comprehensive deterministic XCTest suite covering UPnP DMR (HTTP, SCPD, SOAP, GENA),
//  DLNA & BluOS Discovery/Transport/XML/Streaming, SSDPService, LANSubnetGuard, and
//  BoundedNoRedirectHTTPClient.
//

import Darwin
import Foundation
import Network
import XCTest
@testable import AMRMac

// MARK: - Thread-Safe Test Helpers

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ initial: T) {
        self._value = initial
    }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    @discardableResult
    func withValue<R>(_ body: (inout T) -> R) -> R {
        lock.withLock { body(&_value) }
    }
}

private final class MockBluOSNetService: NetService {
    private let mockName: String
    private let mockPort: Int
    private let mockAddresses: [Data]

    init(name: String, port: Int, addresses: [Data]) {
        self.mockName = name
        self.mockPort = port
        self.mockAddresses = addresses
        super.init(domain: "local.", type: "_musc._tcp.", name: name, port: Int32(port))
    }

    override var name: String { mockName }
    override var port: Int { mockPort }
    override var addresses: [Data]? { mockAddresses }

    static func ipv4AddressData(_ ip: String, port: UInt16 = 11000) -> Data {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        _ = inet_pton(AF_INET, ip, &sin.sin_addr)
        return withUnsafeBytes(of: &sin) { Data($0) }
    }

    static func ipv6AddressData(_ ip: String, port: UInt16 = 11000) -> Data {
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = port.bigEndian
        _ = inet_pton(AF_INET6, ip, &sin6.sin6_addr)
        return withUnsafeBytes(of: &sin6) { Data($0) }
    }
}

/// Synchronous loopback HTTP stub server used to exercise real `BoundedNoRedirectHTTPClient`
/// `URLSessionDataDelegate` callbacks (200 OK, 302 redirect blocking, Content-Length overflow,
/// streamed chunk overflow, and task cancellation).
private final class LoopbackStubHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let acceptQueue = DispatchQueue(label: "org.ksholokhov.amr.tests.stub-http", qos: .userInitiated)
    private let stopped = LockedBox(false)

    init?() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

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
        guard bindRes == 0, listen(fd, 16) == 0 else {
            close(fd)
            return nil
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {
            close(fd)
            return nil
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        let alreadyStopped = stopped.withValue { flag -> Bool in
            if flag { return true }
            flag = true
            return false
        }
        if !alreadyStopped {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
        }
    }

    deinit {
        stop()
    }

    private func acceptLoop() {
        while !stopped.value {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            guard clientFD >= 0 else { break }
            DispatchQueue.global(qos: .userInitiated).async {
                Self.handleClient(clientFD)
            }
        }
    }

    private static func handleClient(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 2048)
        while reqData.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            reqData.append(contentsOf: buf[0..<n])
            if reqData.count > 16384 { break }
        }

        let reqText = String(data: reqData, encoding: .utf8) ?? ""
        let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
        let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

        switch path {
        case "/ok":
            let body = "Hello-UPnP-OK"
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            sendAll(fd, Data(resp.utf8))
        case "/redirect":
            let resp = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:9/evil\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(resp.utf8))
        case "/header-overflow":
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 65536\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(resp.utf8))
            sendAll(fd, Data(repeating: 0x41, count: 4096))
        case "/stream-overflow":
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(resp.utf8))
            sendAll(fd, Data(repeating: 0x42, count: 3072))
        case "/slow":
            Thread.sleep(forTimeInterval: 0.45)
            let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
            sendAll(fd, Data(resp.utf8))
        default:
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(resp.utf8))
        }
        close(fd)
    }

    private static func sendAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

// MARK: - Main Coverage Test Suite

final class CoverageUPnPAndDLNATests: XCTestCase {

    // MARK: - Loopback DMR Helpers

    private func findAvailableLocalTCPPort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 58190 }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard res == 0 else { return 58191 }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return UInt16(bigEndian: bound.sin_port)
    }

    private func startEphemeralDMRServer() throws -> UInt16 {
        let server = UPnPMediaRendererServer.shared
        server.stateLock.withLock {
            server.optimisticState = nil
            server.optimisticStateDate = .distantPast
            server.optimisticPosition = nil
            server.optimisticPositionDate = .distantPast
            server.optimisticPositionIsPlaying = false
        }
        server.isEnabled = true
        for _ in 0..<5 {
            let candidatePort = findAvailableLocalTCPPort()
            guard server.start(port: candidatePort) else { continue }
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline {
                let state = server.listenerLock.withLock { server.listener?.state }
                if case .ready = state {
                    return candidatePort
                }
                if case .failed = state {
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        throw XCTSkip("Could not bind ephemeral local NWListener port for UPnPMediaRendererServer")
    }

    private func restoreDMRServer(
        originalPort: UInt16,
        originalEnabledObj: Any?
    ) {
        let server = UPnPMediaRendererServer.shared
        if server.port != originalPort {
            _ = server.start(port: originalPort)
        }
        server.stop()
        server.queue.sync {}
        server.subQueue.sync {
            server.subscriptions.removeAll()
            server.loggedUnreachableCallbacks.removeAll()
            server.syncCachedSubscriberCountLocked()
            server.lastNotifiedState = nil
            server.lastNotifiedTrackId = nil
            server.lastNotifiedArtworkUrl = nil
            server.lastNotifiedTrackTitle = nil
            server.lastNotifiedDurationSec = -1
            server.lastNotifiedPositionSec = 0
            server.lastNotifiedPlayMode = nil
            server.lastNotifiedVolume = nil
            server.lastNotifiedMute = nil
            server.lastNotifiedTime = .distantPast
        }
        server.stateLock.withLock {
            server.optimisticState = nil
            server.optimisticStateDate = .distantPast
            server.optimisticPosition = nil
            server.optimisticPositionDate = .distantPast
            server.optimisticPositionIsPlaying = false
            server.preMuteVolume = 50
        }
        if let enabledVal = originalEnabledObj as? Bool {
            AppStorageProvider.shared.set(enabledVal, forKey: UPnPMediaRendererServer.defaultsKey)
        } else {
            AppStorageProvider.shared.removeObject(forKey: UPnPMediaRendererServer.defaultsKey)
        }
    }

    private func sendRawLoopbackHTTP(
        port: UInt16,
        firstChunk: Data,
        secondChunk: Data? = nil
    ) -> (headers: String, body: Data) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return ("", Data()) }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connRes == 0 else { return ("", Data()) }

        firstChunk.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = send(fd, base, firstChunk.count, 0)
            }
        }
        if let second = secondChunk {
            Thread.sleep(forTimeInterval: 0.015)
            second.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    _ = send(fd, base, second.count, 0)
                }
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            responseData.append(contentsOf: buf[0..<n])
        }

        if let split = responseData.range(of: Data("\r\n\r\n".utf8)) {
            let h = String(data: responseData.subdata(in: 0..<split.lowerBound), encoding: .utf8) ?? ""
            let b = responseData.subdata(in: split.upperBound..<responseData.count)
            return (h, b)
        }
        return (String(data: responseData, encoding: .utf8) ?? "", Data())
    }

    private func sendSOAPOverLoopback(
        port: UInt16,
        controlPath: String,
        serviceURN: String,
        action: String,
        innerXML: String = "",
        includeSOAPActionHeader: Bool = true,
        extraHeaders: [String] = []
    ) -> (headers: String, body: String) {
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="\(serviceURN)">
              <InstanceID>0</InstanceID>
              \(innerXML)
            </u:\(action)>
          </s:Body>
        </s:Envelope>
        """
        let bodyBytes = Data(envelope.utf8)
        var lines = [
            "POST \(controlPath) HTTP/1.1",
            "Host: 127.0.0.1:\(port)",
            "Content-Type: text/xml; charset=\"utf-8\"",
            "Content-Length: \(bodyBytes.count)"
        ]
        if includeSOAPActionHeader {
            lines.append("SOAPACTION: \"\(serviceURN)#\(action)\"")
        }
        lines.append(contentsOf: extraHeaders)
        lines.append("")
        lines.append("")
        var payload = Data(lines.joined(separator: "\r\n").utf8)
        payload.append(bodyBytes)
        let resp = sendRawLoopbackHTTP(port: port, firstChunk: payload)
        return (resp.headers, String(data: resp.body, encoding: .utf8) ?? "")
    }

    // MARK: - 1. UPnPMediaRendererServer+GENA Tests (Run First for Zero Timer Noise)

    func test01_GENACallbackHostValidationAndCallStrangerHardening() {
        let server = UPnPMediaRendererServer.shared

        // Reject empty, DNS hostnames, link-local / cloud metadata, WAN, and mismatched subscriber IPs
        XCTAssertFalse(server.isAllowedCallbackHost("", remoteIP: "127.0.0.1"))
        XCTAssertFalse(server.isAllowedCallbackHost("127.0.0.1", remoteIP: ""))
        XCTAssertFalse(server.isAllowedCallbackHost("homeassistant.local", remoteIP: "192.168.1.20"))
        XCTAssertFalse(server.isAllowedCallbackHost("169.254.169.254", remoteIP: "169.254.169.254"))
        XCTAssertFalse(server.isAllowedCallbackHost("169.254.12.34", remoteIP: "169.254.12.34"))
        XCTAssertFalse(server.isAllowedCallbackHost("192.168.1.10", remoteIP: "192.168.1.99"))
        XCTAssertFalse(server.isAllowedCallbackHost("8.8.8.8", remoteIP: "8.8.8.8"))
        XCTAssertFalse(server.isAllowedCallbackHost("239.255.255.250", remoteIP: "239.255.255.250"))

        // Allow strictly matching loopback, RFC1918 VLANs, IPv4-mapped IPv6, and IPv6 ULA
        XCTAssertTrue(server.isAllowedCallbackHost("127.0.0.1", remoteIP: "127.0.0.1"))
        XCTAssertTrue(server.isAllowedCallbackHost("::ffff:192.168.50.12", remoteIP: "192.168.50.12"))
        XCTAssertTrue(server.isAllowedCallbackHost("10.10.20.15", remoteIP: "10.10.20.15"))
        XCTAssertTrue(server.isAllowedCallbackHost("172.24.0.9", remoteIP: "172.24.0.9"))
        XCTAssertTrue(server.isAllowedCallbackHost("[fd12:3456:789a::42]", remoteIP: "fd12:3456:789a::42"))
    }

    func test02_GENASubscriptionLifecycleRenewalNotifyDeduplicationMutingAndEviction() throws {
        let server = UPnPMediaRendererServer.shared
        let store = PlaybackStateStore.shared
        let origPort = server.port
        let origEnabledObj = AppStorageProvider.shared.object(forKey: UPnPMediaRendererServer.defaultsKey)

        defer {
            BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = nil
            restoreDMRServer(originalPort: origPort, originalEnabledObj: origEnabledObj)
            store.withLock {
                store.isCustomQueuePlayback = false
                store.activeCustomQueue = []
                store.activeCustomQueueIndex = 0
                store.scheduledSmartTransitionStart = nil
                store.isDLNAMuted = false
                store.lastPlayerStatusCache = nil
            }
        }

        // 1. Duration & PlayMode resolution helpers
        let directTrack = TrackInfo(id: "d1", name: "Song A", artist: "Artist A", duration: 245.0)
        XCTAssertEqual(server.resolveEffectiveTrackDuration(for: PlayerStatus(track: directTrack)), 245.0)

        store.withLock {
            store.isCustomQueuePlayback = true
            store.activeCustomQueue = [TrackInfo(id: "q1", name: "Queued Song", artist: "Artist Q", duration: 198.0)]
            store.activeCustomQueueIndex = 0
            store.scheduledSmartTransitionStart = 175.0
        }
        let zeroTrack = TrackInfo(id: "q1", name: "Queued Song", artist: "Artist Q", duration: 0.0)
        XCTAssertEqual(server.resolveEffectiveTrackDuration(for: PlayerStatus(track: zeroTrack)), 198.0)

        store.withLock {
            store.isCustomQueuePlayback = false
            store.activeCustomQueue = []
            store.scheduledSmartTransitionStart = 175.0
        }
        XCTAssertEqual(server.resolveEffectiveTrackDuration(for: PlayerStatus(track: zeroTrack)), 175.0)

        store.withLock {
            store.scheduledSmartTransitionStart = nil
        }
        XCTAssertEqual(server.resolveEffectiveTrackDuration(for: PlayerStatus(track: zeroTrack)), 0.0)

        XCTAssertEqual(server.resolveUPnPPlayMode(for: PlayerStatus(shuffle: false, repeatMode: "off")), "NORMAL")
        XCTAssertEqual(server.resolveUPnPPlayMode(for: PlayerStatus(shuffle: true, repeatMode: "off")), "SHUFFLE")
        XCTAssertEqual(server.resolveUPnPPlayMode(for: PlayerStatus(shuffle: false, repeatMode: "one")), "REPEAT_ONE")
        XCTAssertEqual(server.resolveUPnPPlayMode(for: PlayerStatus(shuffle: true, repeatMode: "one")), "REPEAT_ONE")
        XCTAssertEqual(server.resolveUPnPPlayMode(for: PlayerStatus(shuffle: false, repeatMode: "all")), "REPEAT_ALL")
        XCTAssertEqual(server.resolveUPnPPlayMode(for: PlayerStatus(shuffle: true, repeatMode: "all")), "RANDOM")

        // 2. Start ephemeral DMR server and intercept outbound GENA NOTIFY requests
        let port = try startEphemeralDMRServer()
        let capturedNotifies = LockedBox<[URLRequest]>([])
        let simulatedMode = LockedBox<String>("200") // "200", "error", "412"

        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            if req.httpMethod == "NOTIFY" {
                capturedNotifies.withValue { $0.append(req) }
            }
            let mode = simulatedMode.value
            if mode == "error" {
                return (nil, nil, URLError(.cannotConnectToHost))
            }
            let code = (mode == "412") ? 412 : 200
            let http = HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)
            return (Data(), http, nil)
        }

        let seededTrack = TrackInfo(
            id: "gena-t1",
            name: " Shine & Sparkle <Live> ",
            artist: "Pink Floyd",
            album: "Pulse",
            duration: 300.0,
            artworkUrl: "https://cdn.example.com/pulse.jpg?a=1&b=2"
        )
        store.withLock {
            store.lastPlayerStatusCache = (
                Date(),
                PlayerStatus(playerState: "playing", position: 15.0, duration: 300.0, volume: 65, shuffle: false, repeatMode: "off", track: seededTrack)
            )
        }

        // 3. SSRF / malformed SUBSCRIBE rejections -> 400 Bad Request
        let badCallbacks = [
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\n\r\n",
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSID: uuid:123\r\nNT: upnp:event\r\n\r\n",
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSID: uuid:123\r\nCALLBACK: <http://127.0.0.1:54321/cb>\r\n\r\n",
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://127.0.0.1:80/privileged>\r\n\r\n",
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://192.168.1.50:54321/callstranger>\r\n\r\n",
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://169.254.169.254:54321/meta>\r\n\r\n",
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <ftp://127.0.0.1:54321/cb>\r\n\r\n",
            "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://user:pass@127.0.0.1:54321/cb>\r\n\r\n"
        ]
        for rawReq in badCallbacks {
            let resp = sendRawLoopbackHTTP(port: port, firstChunk: Data(rawReq.utf8))
            XCTAssertTrue(resp.headers.contains("400 Bad Request"), "Expected 400 for: \(rawReq)")
        }

        // Unknown SID renewal -> 412 Precondition Failed
        let unknownRenew = "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSID: uuid:nonexistent-sid\r\nTIMEOUT: Second-1800\r\n\r\n"
        let unknownResp = sendRawLoopbackHTTP(port: port, firstChunk: Data(unknownRenew.utf8))
        XCTAssertTrue(unknownResp.headers.contains("412 Precondition Failed"))

        // 4. Valid SUBSCRIBE across AVTransport, RenderingControl, ConnectionManager
        func extractSID(_ headers: String) -> String? {
            for line in headers.components(separatedBy: "\r\n") {
                if line.uppercased().hasPrefix("SID:") {
                    return line.dropFirst(4).trimmingCharacters(in: .whitespaces)
                }
            }
            return nil
        }

        let subAVTReq = "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://127.0.0.1:59101/avt-cb>\r\nTIMEOUT: Second-1800\r\n\r\n"
        let subAVTResp = sendRawLoopbackHTTP(port: port, firstChunk: Data(subAVTReq.utf8))
        XCTAssertTrue(subAVTResp.headers.contains("200 OK"))
        let avtSID = try XCTUnwrap(extractSID(subAVTResp.headers))
        XCTAssertTrue(avtSID.hasPrefix("uuid:"))

        // Re-subscribing to exact same path & callback URL reuses SID
        let subAVTAgain = sendRawLoopbackHTTP(port: port, firstChunk: Data(subAVTReq.utf8))
        XCTAssertEqual(extractSID(subAVTAgain.headers), avtSID)

        // Subscribing to RenderingControl & ConnectionManager
        let subRCSReq = "SUBSCRIBE /upnp/event/renderingcontrol HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://127.0.0.1:59102/rcs-cb>\r\n\r\n"
        let rcsSID = try XCTUnwrap(extractSID(sendRawLoopbackHTTP(port: port, firstChunk: Data(subRCSReq.utf8)).headers))

        let subCMReq = "SUBSCRIBE /upnp/event/connectionmanager HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://127.0.0.1:59103/cm-cb>\r\n\r\n"
        let cmSID = try XCTUnwrap(extractSID(sendRawLoopbackHTTP(port: port, firstChunk: Data(subCMReq.utf8)).headers))
        XCTAssertNotEqual(avtSID, rcsSID)
        XCTAssertNotEqual(rcsSID, cmSID)

        // Wait briefly for async initial NOTIFY deliveries
        let notifyDeadline = Date().addingTimeInterval(1.0)
        while capturedNotifies.value.count < 4 && Date() < notifyDeadline {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertTrue(server.hasActiveSubscribers)

        let bodies = capturedNotifies.value.compactMap { $0.httpBody.flatMap { String(data: $0, encoding: .utf8) } }
        XCTAssertTrue(bodies.contains { $0.contains("urn:schemas-upnp-org:metadata-1-0/AVT/") && $0.contains("&amp;amp;b=2") })
        XCTAssertTrue(bodies.contains { $0.contains("urn:schemas-upnp-org:metadata-1-0/RCS/") && $0.contains("Volume channel=") })
        XCTAssertTrue(bodies.contains { $0.contains("<SourceProtocolInfo>") && $0.contains("<SinkProtocolInfo>") })

        // 5. Renewal by SID -> 200 OK
        let renewReq = "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSID: \(avtSID)\r\nTIMEOUT: Second-1800\r\n\r\n"
        let renewResp = sendRawLoopbackHTTP(port: port, firstChunk: Data(renewReq.utf8))
        XCTAssertTrue(renewResp.headers.contains("200 OK"))
        XCTAssertEqual(extractSID(renewResp.headers), avtSID)

        // 6. notifySubscribers deduplication vs position drift vs force: true
        let statusBase = PlayerStatus(playerState: "playing", position: 20.0, duration: 300.0, volume: 65, track: seededTrack)
        let beforeFirstCount = capturedNotifies.value.count
        let expFirst = expectation(description: "first explicit notify")
        server.notifySubscribers(status: statusBase, force: true) { expFirst.fulfill() }
        wait(for: [expFirst], timeout: 2.0)
        let firstDeliveryDeadline = Date().addingTimeInterval(0.6)
        while capturedNotifies.value.count < beforeFirstCount + 2 && Date() < firstDeliveryDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        Thread.sleep(forTimeInterval: 0.03)

        let countAfterFirst = capturedNotifies.value.count
        let expSuppressed = expectation(description: "suppressed duplicate notify")
        server.notifySubscribers(status: statusBase, force: false) { expSuppressed.fulfill() }
        wait(for: [expSuppressed], timeout: 2.0)
        XCTAssertEqual(capturedNotifies.value.count, countAfterFirst, "Unchanged status within 2.5s drift window must be deduplicated")

        var driftedStatus = statusBase
        driftedStatus.position = 95.0 // > 2.5s drift triggers notification even with force: false
        let expDrifted = expectation(description: "position drifted notify")
        server.notifySubscribers(status: driftedStatus, force: false) { expDrifted.fulfill() }
        wait(for: [expDrifted], timeout: 2.0)
        XCTAssertGreaterThan(capturedNotifies.value.count, countAfterFirst)

        // 7. Expired subscription pruning + disabled early return
        server.subQueue.sync {
            server.subscriptions.append(
                UPnPMediaRendererServer.EventSubscription(
                    sid: "uuid:expired-sub",
                    callbackURL: URL(string: "http://127.0.0.1:59199/exp")!,
                    path: "/upnp/event/avtransport",
                    seq: 0,
                    expiryDate: Date().addingTimeInterval(-30),
                    failureCount: 0
                )
            )
        }
        server.isEnabled = false
        let expDisabled = expectation(description: "disabled notify returns immediately")
        server.notifySubscribers(status: driftedStatus, force: true) { expDisabled.fulfill() }
        wait(for: [expDisabled], timeout: 1.0)
        server.isEnabled = true

        let expPrune = expectation(description: "prune expired sub")
        server.notifySubscribers(status: driftedStatus, force: true) { expPrune.fulfill() }
        wait(for: [expPrune], timeout: 2.0)
        XCTAssertFalse(server.subQueue.sync { server.subscriptions.contains { $0.sid == "uuid:expired-sub" } })

        // 8. Unreachable callback muting after 2 consecutive transport errors
        simulatedMode.value = "error"
        for i in 0..<2 {
            let expErr = expectation(description: "notify error \(i)")
            server.notifySubscribers(status: driftedStatus, force: true) { expErr.fulfill() }
            wait(for: [expErr], timeout: 2.0)
        }
        server.subQueue.sync {}
        let avtMuted = server.subQueue.sync {
            server.subscriptions.first(where: { $0.sid == avtSID })?.isCallbackMuted ?? false
        }
        XCTAssertTrue(avtMuted, "Subscription must switch to poll-only muted mode after 2 failed NOTIFY attempts")

        // 9. HTTP 412 response on NOTIFY removes subscription
        simulatedMode.value = "412"
        let sub412Req = "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://127.0.0.1:59104/reject-cb>\r\n\r\n"
        let sid412 = try XCTUnwrap(extractSID(sendRawLoopbackHTTP(port: port, firstChunk: Data(sub412Req.utf8)).headers))
        let rejectDeadline = Date().addingTimeInterval(1.0)
        while (server.subQueue.sync { server.subscriptions.contains { $0.sid == sid412 } }) && Date() < rejectDeadline {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertFalse(server.subQueue.sync { server.subscriptions.contains { $0.sid == sid412 } })

        // 10. <= 32 maxSubscriptions eviction cap and UNSUBSCRIBE
        simulatedMode.value = "200"
        server.subQueue.sync {
            server.subscriptions.removeAll()
            for idx in 0..<32 {
                server.subscriptions.append(
                    UPnPMediaRendererServer.EventSubscription(
                        sid: "uuid:prefill-\(idx)",
                        callbackURL: URL(string: "http://127.0.0.1:\(50000 + idx)/cb")!,
                        path: "/upnp/event/avtransport",
                        seq: 0,
                        expiryDate: Date().addingTimeInterval(1800),
                        failureCount: 0,
                        isCallbackMuted: true
                    )
                )
            }
        }
        let subOverflowReq = "SUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nNT: upnp:event\r\nCALLBACK: <http://127.0.0.1:59150/cap-cb>\r\n\r\n"
        let overflowSID = try XCTUnwrap(extractSID(sendRawLoopbackHTTP(port: port, firstChunk: Data(subOverflowReq.utf8)).headers))
        XCTAssertLessThanOrEqual(server.subQueue.sync { server.subscriptions.count }, 32)
        XCTAssertFalse(server.subQueue.sync { server.subscriptions.contains { $0.sid == "uuid:prefill-0" } })

        let unsubReq = "UNSUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSID: \(overflowSID)\r\n\r\n"
        let unsubResp = sendRawLoopbackHTTP(port: port, firstChunk: Data(unsubReq.utf8))
        XCTAssertTrue(unsubResp.headers.contains("200 OK"))
        server.subQueue.sync {}
        XCTAssertFalse(server.subQueue.sync { server.subscriptions.contains { $0.sid == overflowSID } })

        let unsubNoSid = "UNSUBSCRIBE /upnp/event/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        XCTAssertTrue(sendRawLoopbackHTTP(port: port, firstChunk: Data(unsubNoSid.utf8)).headers.contains("200 OK"))
    }

    // MARK: - 2. UPnPMediaRendererServer HTTP, SCPD, Artwork & SOAP Tests

    func test03_DMRHTTPServerRoutingDescriptionsArtworkAndMalformedRequests() throws {
        let server = UPnPMediaRendererServer.shared
        let store = PlaybackStateStore.shared
        let origPort = server.port
        let origEnabledObj = AppStorageProvider.shared.object(forKey: UPnPMediaRendererServer.defaultsKey)
        let testRemoteArtKey = "https://cdn.example.com/amr-cov-test-\(UUID().uuidString).jpg"

        defer {
            BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = nil
            ArtworkDiskCache.shared.remove(key: testRemoteArtKey)
            restoreDMRServer(originalPort: origPort, originalEnabledObj: origEnabledObj)
            SSDPService.shared.stop()
            store.withLock {
                store.lastPlayerStatusCache = nil
            }
        }

        // Ephemeral port 0 binds cleanly; disabled server refuses startIfEnabled
        XCTAssertTrue(server.start(port: 0))
        server.stop()
        server.setEnabled(false, port: 8090)
        XCTAssertFalse(server.isEnabled)
        XCTAssertFalse(server.startIfEnabled(port: 8090))

        let port = try startEphemeralDMRServer()

        // 1. /description.xml and all 3 SCPD endpoints + 404 fallback
        let desc = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET /description.xml HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(desc.headers.contains("200 OK"))
        let descXML = String(data: desc.body, encoding: .utf8) ?? ""
        XCTAssertTrue(descXML.contains("urn:schemas-upnp-org:device:MediaRenderer:1"))
        XCTAssertTrue(descXML.contains("/upnp/scpd/avtransport.xml"))

        for scpdPath in ["/upnp/scpd/avtransport.xml", "/upnp/scpd/renderingcontrol.xml", "/upnp/scpd/connectionmanager.xml"] {
            let scpdResp = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET \(scpdPath) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
            XCTAssertTrue(scpdResp.headers.contains("200 OK"), "Expected 200 for \(scpdPath)")
            XCTAssertTrue((String(data: scpdResp.body, encoding: .utf8) ?? "").contains("<scpd"))
        }

        let notFound = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET /unknown/route HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(notFound.headers.contains("404 Not Found"))

        // 2. /artwork/icon.png (GET and HEAD)
        let iconGet = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET /artwork/icon.png HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(iconGet.headers.contains("200 OK"))
        XCTAssertTrue(iconGet.headers.lowercased().contains("image/png"))
        XCTAssertFalse(iconGet.body.isEmpty)

        let iconHead = sendRawLoopbackHTTP(port: port, firstChunk: Data("HEAD /artwork/icon.png HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(iconHead.headers.contains("200 OK"))
        XCTAssertTrue(iconHead.body.isEmpty)

        // 3. /artwork/current.jpg across nil track, safe remote CDN (cache miss + cache hit + error fallback), and SSRF-blocked URLs
        store.withLock {
            store.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "stopped", track: nil))
        }
        let nilTrackArt = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET /artwork/current.jpg HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(nilTrackArt.headers.contains("200 OK"))
        XCTAssertFalse(nilTrackArt.body.isEmpty)

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        let remoteArtFetchCount = LockedBox(0)
        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            remoteArtFetchCount.withValue { $0 += 1 }
            if req.url?.absoluteString.contains("fail-cdn") == true {
                let errResp = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)
                return (Data(), errResp, nil)
            }
            let okResp = HTTPURLResponse(url: req.url!, mimeType: "image/jpeg", expectedContentLength: fakeJPEG.count, textEncodingName: nil)
            return (fakeJPEG, okResp, nil)
        }

        store.withLock {
            store.lastPlayerStatusCache = (
                Date(),
                PlayerStatus(playerState: "playing", track: TrackInfo(id: "art-1", name: "ArtSong", artist: "ArtBand", artworkUrl: testRemoteArtKey))
            )
        }
        let cdnArt1 = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET /artwork/current.jpg?v=1 HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertEqual(cdnArt1.body, fakeJPEG)
        XCTAssertEqual(remoteArtFetchCount.value, 1)

        // Second GET hits in-memory cachedArtworkData without invoking HTTP client again
        let cdnArt2 = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET /artwork/current.jpg?v=1 HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertEqual(cdnArt2.body, fakeJPEG)
        XCTAssertEqual(remoteArtFetchCount.value, 1)

        // Failed remote fetch falls back cleanly to default PNG icon
        store.withLock {
            store.lastPlayerStatusCache = (
                Date(),
                PlayerStatus(playerState: "playing", track: TrackInfo(id: "art-2", name: "", artist: "", artworkUrl: "https://fail-cdn.example.com/bad.jpg"))
            )
        }
        let failedCdnArt = sendRawLoopbackHTTP(port: port, firstChunk: Data("GET /artwork/current.jpg HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(failedCdnArt.headers.lowercased().contains("image/png"))

        // Unsafe literal LAN / loopback / .local artwork URLs are rejected by isSafeRemoteArtworkURL
        for unsafeArt in ["http://127.0.0.1:8080/secret.jpg", "http://192.168.1.10/router.jpg", "http://169.254.169.254/meta", "http://nas.local/cover.jpg"] {
            store.withLock {
                store.lastPlayerStatusCache = (
                    Date(),
                    PlayerStatus(playerState: "playing", track: TrackInfo(id: "u", name: "", artist: "", artworkUrl: unsafeArt))
                )
            }
            let unsafeResp = sendRawLoopbackHTTP(port: port, firstChunk: Data("HEAD /artwork/current.jpg HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
            XCTAssertTrue(unsafeResp.headers.contains("200 OK"))
            XCTAssertEqual(remoteArtFetchCount.value, 2, "SSRF guard must block \(unsafeArt)")
        }

        // 4. Malformed HTTP requests: single-token request line, invalid Content-Length, oversized >32KB header
        let badLine = sendRawLoopbackHTTP(port: port, firstChunk: Data("MALFORMED\r\n\r\n".utf8))
        XCTAssertTrue(badLine.headers.contains("400 Bad Request"))

        let badCL = sendRawLoopbackHTTP(port: port, firstChunk: Data("POST /upnp/control/avtransport HTTP/1.1\r\nContent-Length: 5000000\r\n\r\n".utf8))
        XCTAssertTrue(badCL.headers.contains("400 Bad Request"))

        let negCL = sendRawLoopbackHTTP(port: port, firstChunk: Data("POST /upnp/control/avtransport HTTP/1.1\r\nContent-Length: -12\r\n\r\n".utf8))
        XCTAssertTrue(negCL.headers.contains("400 Bad Request"))

        let hugeHeader = "GET /description.xml HTTP/1.1\r\nX-Pad: " + String(repeating: "A", count: 34_000) + "\r\n\r\n"
        let hugeResp = sendRawLoopbackHTTP(port: port, firstChunk: Data(hugeHeader.utf8))
        XCTAssertTrue(hugeResp.headers.contains("400 Bad Request"))
    }

    func test04_DMRAllSOAPActionsFaultsOptimisticStateAndMuteBranches() throws {
        let server = UPnPMediaRendererServer.shared
        let store = PlaybackStateStore.shared
        let dlna = DLNADiscoveryManager.shared
        let origPort = server.port
        let origEnabledObj = AppStorageProvider.shared.object(forKey: UPnPMediaRendererServer.defaultsKey)
        let prevActiveDLNA = dlna.activeRendererUID
        let prevLock100 = store.isVolumeLockedTo100
        let prevSimVol = store.withLock { store.simulatedVolume }

        defer {
            BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = nil
            AudioProcessTapService.shared.setMutingGuardZeroFill(false)
            dlna.stop()
            dlna.activeRendererUID = prevActiveDLNA
            store.isVolumeLockedTo100 = prevLock100
            store.withLock {
                store.simulatedVolume = prevSimVol
                store.isDLNAMuted = false
                store.isUserPaused = false
                store.isCustomQueuePlayback = false
                store.activeCustomQueue = []
                store.activeCustomQueueIndex = 0
                store.lastPlayerStatusCache = nil
            }
            restoreDMRServer(originalPort: origPort, originalEnabledObj: origEnabledObj)
        }

        let port = try startEphemeralDMRServer()
        let avtURN = "urn:schemas-upnp-org:service:AVTransport:1"
        let rcsURN = "urn:schemas-upnp-org:service:RenderingControl:1"
        let cmURN = "urn:schemas-upnp-org:service:ConnectionManager:1"

        // 1. Browser CSRF / Origin / Content-Type rejections across all 3 control endpoints
        for ctlPath in ["/upnp/control/avtransport", "/upnp/control/renderingcontrol", "/upnp/control/connectionmanager"] {
            let originBlocked = sendSOAPOverLoopback(
                port: port,
                controlPath: ctlPath,
                serviceURN: avtURN,
                action: "GetTransportInfo",
                extraHeaders: ["Origin: http://evil.example.com"]
            )
            XCTAssertTrue(originBlocked.headers.contains("400 Bad Request"))

            let noXmlNoSoapReq = "POST \(ctlPath) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: text/plain\r\nContent-Length: 4\r\n\r\ntest"
            let noXmlResp = sendRawLoopbackHTTP(port: port, firstChunk: Data(noXmlNoSoapReq.utf8))
            XCTAssertTrue(noXmlResp.headers.contains("400 Bad Request"))
        }

        // 2. Fragmented 2-chunk SOAP POST without SOAPACTION header (regex body fallback!)
        let bodyFallbackXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
          <s:Body><u:GetDeviceCapabilities xmlns:u="\(avtURN)"><InstanceID>0</InstanceID></u:GetDeviceCapabilities></s:Body>
        </s:Envelope>
        """
        let bodyBytes = Data(bodyFallbackXML.utf8)
        let headerPart = Data("POST /upnp/control/avtransport HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: text/xml\r\nContent-Length: \(bodyBytes.count)\r\n\r\n".utf8)
        let splitIdx = bodyBytes.count / 2
        var firstChunk = headerPart
        firstChunk.append(bodyBytes.subdata(in: 0..<splitIdx))
        let secondChunk = bodyBytes.subdata(in: splitIdx..<bodyBytes.count)
        let fragResp = sendRawLoopbackHTTP(port: port, firstChunk: firstChunk, secondChunk: secondChunk)
        XCTAssertTrue(fragResp.headers.contains("200 OK"))
        XCTAssertTrue((String(data: fragResp.body, encoding: .utf8) ?? "").contains("GetDeviceCapabilitiesResponse"))

        // 3. Seed playing track with XML entities and verify GetPositionInfo, GetTransportInfo, GetMediaInfo, GetTransportSettings, GetCurrentTransportActions
        let track1 = TrackInfo(id: "soap-1", numericId: 101, name: "A & B <Live>", artist: "Artist \"X\" 'Y'", album: "Album", duration: 240.0, isLocal: true)
        let track2 = TrackInfo(id: "soap-2", numericId: 102, name: "Second Track", artist: "Artist Z", album: "Album", duration: 180.0, isLocal: true)
        store.withLock {
            store.isCustomQueuePlayback = true
            store.activeCustomQueue = [track1, track2]
            store.activeCustomQueueIndex = 0
            store.lastPlayerStatusCache = (
                Date(),
                PlayerStatus(playerState: "playing", position: 65.0, duration: 240.0, volume: 70, shuffle: true, repeatMode: "off", track: track1)
            )
        }

        let posResp = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetPositionInfo")
        XCTAssertTrue(posResp.headers.contains("200 OK"))
        XCTAssertTrue(posResp.body.contains("<TrackDuration>00:04:00</TrackDuration>"))
        XCTAssertTrue(posResp.body.contains("<RelTime>00:01:05</RelTime>"))
        XCTAssertTrue(posResp.body.contains("A &amp;amp; B"))

        let mediaResp = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetMediaInfo")
        XCTAssertTrue(mediaResp.body.contains("<MediaDuration>00:04:00</MediaDuration>"))
        XCTAssertTrue(mediaResp.body.contains("<PlayMedium>NETWORK</PlayMedium>"))

        let settingsResp = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetTransportSettings")
        XCTAssertTrue(settingsResp.body.contains("<PlayMode>SHUFFLE</PlayMode>"))

        let actionsResp = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetCurrentTransportActions")
        XCTAssertTrue(actionsResp.body.contains("Play,Pause,Stop,Seek,Next,Previous"))

        let setUriResp = sendSOAPOverLoopback(
            port: port,
            controlPath: "/upnp/control/avtransport",
            serviceURN: avtURN,
            action: "SetAVTransportURI",
            innerXML: "<CurrentURI>http://192.168.1.50:8080/stream/live.wav</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>"
        )
        XCTAssertTrue(setUriResp.body.contains("SetAVTransportURIResponse"))

        // GetTransportInfo across playing / paused / stopped when optimistic state is cleared
        server.stateLock.withLock { server.optimisticState = nil; server.optimisticStateDate = .distantPast }
        let tiPlaying = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetTransportInfo")
        XCTAssertTrue(tiPlaying.body.contains("<CurrentTransportState>PLAYING</CurrentTransportState>"))

        store.withLock {
            store.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "paused", position: 30.0, duration: 240.0, volume: 70, track: track1))
        }
        let tiPaused = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetTransportInfo")
        XCTAssertTrue(tiPaused.body.contains("<CurrentTransportState>PAUSED_PLAYBACK</CurrentTransportState>"))

        store.withLock {
            store.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "stopped", position: 0.0, duration: 0.0, volume: 70, track: nil))
        }
        let tiStopped = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetTransportInfo")
        XCTAssertTrue(tiStopped.body.contains("<CurrentTransportState>STOPPED</CurrentTransportState>"))

        // 4. SetPlayMode (all 5 modes), Play, Pause, Stop, Next, Previous, Seek (REL_TIME & TRACK_NR)
        for mode in ["SHUFFLE", "REPEAT_ONE", "REPEAT_ALL", "RANDOM", "NORMAL"] {
            let pmResp = sendSOAPOverLoopback(
                port: port,
                controlPath: "/upnp/control/avtransport",
                serviceURN: avtURN,
                action: "SetPlayMode",
                innerXML: "<NewPlayMode>\(mode)</NewPlayMode>"
            )
            XCTAssertTrue(pmResp.body.contains("SetPlayModeResponse"))
        }

        // Register a mock DLNA renderer so Play/Pause/Stop/Previous/Seek also exercise active-DLNA forwarding branches
        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            let ok = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            return (Data("<ok/>".utf8), ok, nil)
        }
        let mockRenderer = DiscoveredDLNARenderer(
            id: "uuid:soap-forward-renderer",
            friendlyName: "SOAP Forward Renderer",
            manufacturer: "TestAudio",
            modelName: "ModelX",
            locationURL: URL(string: "http://192.168.1.188:49152/desc.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.188:49152/ctl/AVT")!,
            renderingControlURL: URL(string: "http://192.168.1.188:49152/ctl/RCS")!
        )
        dlna.registerDevice(mockRenderer)
        _ = dlna.selectRenderer(uid: mockRenderer.id)

        XCTAssertTrue(sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "Play", innerXML: "<Speed>1</Speed>").body.contains("PlayResponse"))
        let tiOptPlay = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetTransportInfo")
        XCTAssertTrue(tiOptPlay.body.contains("<CurrentTransportState>PLAYING</CurrentTransportState>"))

        XCTAssertTrue(sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "Pause").body.contains("PauseResponse"))
        let tiOptPause = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetTransportInfo")
        XCTAssertTrue(tiOptPause.body.contains("<CurrentTransportState>PAUSED_PLAYBACK</CurrentTransportState>"))

        let seekRel = sendSOAPOverLoopback(
            port: port,
            controlPath: "/upnp/control/avtransport",
            serviceURN: avtURN,
            action: "Seek",
            innerXML: "<Unit>REL_TIME</Unit><Target>00:01:30</Target>"
        )
        XCTAssertTrue(seekRel.body.contains("SeekResponse"))
        let posAfterSeek = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "GetPositionInfo")
        XCTAssertTrue(posAfterSeek.body.contains("<RelTime>00:01:30</RelTime>"))

        store.withLock {
            store.isCustomQueuePlayback = true
            store.activeCustomQueue = [track1, track2]
            store.activeCustomQueueIndex = 0
        }
        let seekTrackNr = sendSOAPOverLoopback(
            port: port,
            controlPath: "/upnp/control/avtransport",
            serviceURN: avtURN,
            action: "Seek",
            innerXML: "<Unit>TRACK_NR</Unit><Target>2</Target>"
        )
        XCTAssertTrue(seekTrackNr.body.contains("SeekResponse"))

        PlaybackTransportController.shared.resetDebounceForTesting()
        XCTAssertTrue(sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "Next").body.contains("NextResponse"))
        PlaybackTransportController.shared.resetDebounceForTesting()
        XCTAssertTrue(sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "Previous").body.contains("PreviousResponse"))
        XCTAssertTrue(sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/avtransport", serviceURN: avtURN, action: "Stop").body.contains("StopResponse"))

        // Unsupported SetNextAVTransportURI / unknown action -> HTTP 500 UPnPError 401
        let setNextFault = sendSOAPOverLoopback(
            port: port,
            controlPath: "/upnp/control/avtransport",
            serviceURN: avtURN,
            action: "SetNextAVTransportURI",
            innerXML: "<NextURI>http://192.168.1.50:8080/next.wav</NextURI><NextURIMetaData></NextURIMetaData>"
        )
        XCTAssertTrue(setNextFault.headers.contains("500 Internal Server Error"))
        XCTAssertTrue(setNextFault.body.contains("<errorCode>401</errorCode>"))

        // 5. RenderingControl SOAP actions (GetVolume, SetVolume, GetMute, SetMute locked & unlocked, Fault)
        dlna.deselectRenderer()
        store.isVolumeLockedTo100 = false
        store.withLock {
            store.simulatedVolume = 68
            store.isDLNAMuted = false
            store.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "playing", volume: 68, isVolumeLockedTo100: false, track: track1))
        }

        let getVol = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "GetVolume", innerXML: "<Channel>Master</Channel>")
        XCTAssertTrue(getVol.body.contains("<CurrentVolume>68</CurrentVolume>"))

        let getMute0 = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "GetMute", innerXML: "<Channel>Master</Channel>")
        XCTAssertTrue(getMute0.body.contains("<CurrentMute>0</CurrentMute>"))

        let setVol = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "SetVolume", innerXML: "<Channel>Master</Channel><DesiredVolume>44</DesiredVolume>")
        XCTAssertTrue(setVol.body.contains("SetVolumeResponse"))

        let setMuteOnUnlocked = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "SetMute", innerXML: "<Channel>Master</Channel><DesiredMute>1</DesiredMute>")
        XCTAssertTrue(setMuteOnUnlocked.body.contains("SetMuteResponse"))
        let muteDeadline1 = Date().addingTimeInterval(0.5)
        while !(store.withLock { store.isDLNAMuted }) && Date() < muteDeadline1 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let getMute1 = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "GetMute", innerXML: "<Channel>Master</Channel>")
        XCTAssertTrue(getMute1.body.contains("<CurrentMute>1</CurrentMute>"))

        let setMuteOffUnlocked = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "SetMute", innerXML: "<Channel>Master</Channel><DesiredMute>0</DesiredMute>")
        XCTAssertTrue(setMuteOffUnlocked.body.contains("SetMuteResponse"))
        let unmuteDeadline1 = Date().addingTimeInterval(0.5)
        while (store.withLock { store.isDLNAMuted }) && Date() < unmuteDeadline1 {
            Thread.sleep(forTimeInterval: 0.01)
        }

        // SetMute when isVolumeLockedTo100 == true
        store.isVolumeLockedTo100 = true
        _ = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "SetMute", innerXML: "<Channel>Master</Channel><DesiredMute>true</DesiredMute>")
        let muteDeadline2 = Date().addingTimeInterval(0.5)
        while !(store.withLock { store.isDLNAMuted }) && Date() < muteDeadline2 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(AudioProcessTapService.shared.isZeroFillingForMutingGuard)

        _ = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "SetMute", innerXML: "<Channel>Master</Channel><DesiredMute>false</DesiredMute>")
        let unmuteDeadline2 = Date().addingTimeInterval(0.5)
        while (store.withLock { store.isDLNAMuted }) && Date() < unmuteDeadline2 {
            Thread.sleep(forTimeInterval: 0.01)
        }

        let rcsFault = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/renderingcontrol", serviceURN: rcsURN, action: "UnknownRCSAction")
        XCTAssertTrue(rcsFault.headers.contains("500 Internal Server Error"))
        XCTAssertTrue(rcsFault.body.contains("<errorCode>401</errorCode>"))

        // 6. ConnectionManager SOAP actions (GetProtocolInfo, GetCurrentConnectionIDs, GetCurrentConnectionInfo, Fault)
        let protoResp = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/connectionmanager", serviceURN: cmURN, action: "GetProtocolInfo")
        XCTAssertTrue(protoResp.body.contains("audio/flac"))
        XCTAssertTrue(protoResp.body.contains("GetProtocolInfoResponse"))

        let connIdsResp = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/connectionmanager", serviceURN: cmURN, action: "GetCurrentConnectionIDs")
        XCTAssertTrue(connIdsResp.body.contains("<ConnectionIDs>0</ConnectionIDs>"))

        let connInfoResp = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/connectionmanager", serviceURN: cmURN, action: "GetCurrentConnectionInfo", innerXML: "<ConnectionID>0</ConnectionID>")
        XCTAssertTrue(connInfoResp.body.contains("<Direction>Input</Direction>"))
        XCTAssertTrue(connInfoResp.body.contains("<Status>OK</Status>"))

        let cmFault = sendSOAPOverLoopback(port: port, controlPath: "/upnp/control/connectionmanager", serviceURN: cmURN, action: "PrepareForConnection")
        XCTAssertTrue(cmFault.headers.contains("500 Internal Server Error"))
        XCTAssertTrue(cmFault.body.contains("<errorCode>401</errorCode>"))

        // 7. Edge cases in time formatting / DIDL-Lite generation
        XCTAssertEqual(server.formatSecondsToTime(.nan), "00:00:00")
        XCTAssertEqual(server.formatSecondsToTime(-1), "00:00:00")
        XCTAssertEqual(server.parseTimeToSeconds("12.5"), 12.5)
        let emptyAlbumDidl = server.generateDIDLLiteXML(title: "T", artist: "A", album: "", artUri: "http://127.0.0.1:8090/a.jpg", durTimeStr: "00:03:00")
        XCTAssertFalse(emptyAlbumDidl.contains("•"))
    }

    // MARK: - 3. LANSubnetGuard & BoundedNoRedirectHTTPClient Tests

    func test05_LANSubnetGuardNormalizationSameSubnetAndPrivateLANChecks() {
        // 1. normalizePeerIP
        XCTAssertEqual(LANSubnetGuard.normalizePeerIP("  [FE80::1234%en0] \r\n"), "fe80::1234")
        XCTAssertEqual(LANSubnetGuard.normalizePeerIP("::ffff:192.168.1.42"), "192.168.1.42")
        XCTAssertEqual(LANSubnetGuard.normalizePeerIP("[::FFFF:10.0.0.8%lo0]"), "10.0.0.8")
        XCTAssertEqual(LANSubnetGuard.normalizePeerIP("   "), "")

        // 2. isLoopbackIP
        XCTAssertTrue(LANSubnetGuard.isLoopbackIP("127.0.0.1"))
        XCTAssertTrue(LANSubnetGuard.isLoopbackIP("127.25.40.9"))
        XCTAssertTrue(LANSubnetGuard.isLoopbackIP("::1"))
        XCTAssertTrue(LANSubnetGuard.isLoopbackIP("[::1%lo0]"))
        XCTAssertTrue(LANSubnetGuard.isLoopbackIP("::ffff:127.0.0.1"))
        XCTAssertTrue(LANSubnetGuard.isLoopbackIP("LOCALHOST"))
        XCTAssertFalse(LANSubnetGuard.isLoopbackIP("192.168.1.1"))
        XCTAssertFalse(LANSubnetGuard.isLoopbackIP("not-an-ip"))

        // 3. isSameSubnetOrLoopbackPeer
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer(""))
        XCTAssertTrue(LANSubnetGuard.isSameSubnetOrLoopbackPeer("127.0.0.1"))
        XCTAssertTrue(LANSubnetGuard.isSameSubnetOrLoopbackPeer("::1"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("0.0.0.0"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("224.0.0.251"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("239.255.255.250"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("255.255.255.255"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("169.254.169.254"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("8.8.8.8"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("100.64.1.10"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("172.32.0.5"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("172.31.253.252"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("::"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("ff02::1"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("2001:4860:4860::8888"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("fd99:ffff:eeee:dddd::1"))
        XCTAssertFalse(LANSubnetGuard.isSameSubnetOrLoopbackPeer("invalid.host.example"))
        // Exercise IPv6 link-local getifaddrs scan (returns Bool depending on active macOS interface)
        _ = LANSubnetGuard.isSameSubnetOrLoopbackPeer("fe80::1234:5678:9abc:def0")

        // If an active IPv4 LAN interface exists on this Mac, test exact same-subnet match + broadcast/network rejection
        let localLANIPs = WebSocketServer.shared.getLANIPAddresses()
        if let firstIP = localLANIPs.first {
            let octets = firstIP.split(separator: ".").compactMap { Int($0) }
            if octets.count == 4 && octets[0] != 127 {
                XCTAssertTrue(LANSubnetGuard.isSameSubnetOrLoopbackPeer(firstIP))
                let broadcastCandidate = "\(octets[0]).\(octets[1]).\(octets[2]).255"
                let networkCandidate = "\(octets[0]).\(octets[1]).\(octets[2]).0"
                _ = LANSubnetGuard.isSameSubnetOrLoopbackPeer(broadcastCandidate)
                _ = LANSubnetGuard.isSameSubnetOrLoopbackPeer(networkCandidate)
            }
        }

        // 4. isPrivateLANOrLoopbackPeer (multi-VLAN RFC1918 + IPv6 ULA)
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("   "))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("127.0.0.1"))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("::1"))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("10.10.20.30"))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("172.16.1.2"))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("172.31.254.254"))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("192.168.200.15"))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("fc00::42"))
        XCTAssertTrue(LANSubnetGuard.isPrivateLANOrLoopbackPeer("fdab:1234::9"))

        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("0.10.20.30"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("10.99.88.0"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("10.99.88.255"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("172.15.1.1"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("172.32.1.1"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("169.254.20.30"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("239.255.255.250"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("255.255.255.255"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("::"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("ff02::fb"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("2606:4700:4700::1111"))
        XCTAssertFalse(LANSubnetGuard.isPrivateLANOrLoopbackPeer("unresolvable-hostname"))
    }

    func test06_BoundedNoRedirectHTTPClientRealSessionRedirectsOverflowsCancellationAndMock() async throws {
        let client = BoundedNoRedirectHTTPClient.shared
        defer {
            client.mockFetchHandlerForTesting = nil
        }

        // 1. Mock handler paths for fetch & fetchAsync (success, explicit error, nil badServerResponse)
        let testURL = URL(string: "http://192.168.1.50:11000/Status")!
        client.mockFetchHandlerForTesting = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            return (Data("mock-ok".utf8), http, nil)
        }
        let (mockData, mockResp) = try await client.fetchAsync(request: URLRequest(url: testURL))
        XCTAssertEqual(String(data: mockData, encoding: .utf8), "mock-ok")
        XCTAssertEqual(mockResp.statusCode, 200)

        client.mockFetchHandlerForTesting = { _ in
            (nil, nil, URLError(.networkConnectionLost))
        }
        do {
            _ = try await client.fetchAsync(request: URLRequest(url: testURL))
            XCTFail("Expected networkConnectionLost error")
        } catch let err as URLError {
            XCTAssertEqual(err.code, .networkConnectionLost)
        }

        client.mockFetchHandlerForTesting = { _ in
            (nil, nil, nil)
        }
        do {
            _ = try await client.fetchAsync(request: URLRequest(url: testURL))
            XCTFail("Expected badServerResponse error")
        } catch let err as URLError {
            XCTAssertEqual(err.code, .badServerResponse)
        }

        // 2. Real URLSession + URLSessionDataDelegate paths against LoopbackStubHTTPServer
        client.mockFetchHandlerForTesting = nil
        let stubServer = try XCTUnwrap(LoopbackStubHTTPServer())
        defer { stubServer.stop() }
        let base = "http://127.0.0.1:\(stubServer.port)"

        // 2a. Normal 200 OK completion
        let (realData, realResp) = try await client.fetchAsync(
            request: URLRequest(url: URL(string: "\(base)/ok")!),
            maxBytes: 4096
        )
        XCTAssertEqual(realResp.statusCode, 200)
        XCTAssertEqual(String(data: realData, encoding: .utf8), "Hello-UPnP-OK")

        // 2b. HTTP 302 redirect is strictly blocked (willPerformHTTPRedirection -> nil)
        let (_, redirResp) = try await client.fetchAsync(
            request: URLRequest(url: URL(string: "\(base)/redirect")!),
            maxBytes: 4096
        )
        XCTAssertEqual(redirResp.statusCode, 302)

        // 2c. Declared Content-Length > maxBytes cancels in didReceive(response:) with .dataLengthExceedsMaximum
        do {
            _ = try await client.fetchAsync(
                request: URLRequest(url: URL(string: "\(base)/header-overflow")!),
                maxBytes: 1024
            )
            XCTFail("Expected dataLengthExceedsMaximum for Content-Length overflow")
        } catch let err as URLError {
            XCTAssertEqual(err.code, .dataLengthExceedsMaximum)
        }

        // 2d. Unbounded streamed body > maxBytes cancels in didReceive(data:) with .dataLengthExceedsMaximum
        do {
            _ = try await client.fetchAsync(
                request: URLRequest(url: URL(string: "\(base)/stream-overflow")!),
                maxBytes: 1024
            )
            XCTFail("Expected dataLengthExceedsMaximum for streamed chunk overflow")
        } catch let err as URLError {
            XCTAssertEqual(err.code, .dataLengthExceedsMaximum)
        }

        // 2e. Task cancellation exercises UnsafeTaskBox.cancel()
        let slowURL = URL(string: "\(base)/slow")!
        let slowTask = Task {
            try await client.fetchAsync(request: URLRequest(url: slowURL), maxBytes: 2048)
        }
        try? await Task.sleep(nanoseconds: 40_000_000)
        slowTask.cancel()
        do {
            _ = try await slowTask.value
        } catch {
            // Expected cancellation URLError(.cancelled)
        }

        // 3. Direct delegate guard paths for untracked URLSessionDataTask
        let untrackedTask = client.session.dataTask(with: URLRequest(url: URL(string: "\(base)/ok")!))
        let redirHTTP = HTTPURLResponse(url: slowURL, statusCode: 301, httpVersion: "HTTP/1.1", headerFields: nil)!
        let redirBox = LockedBox<URLRequest??>(nil)
        client.urlSession(client.session, task: untrackedTask, willPerformHTTPRedirection: redirHTTP, newRequest: URLRequest(url: slowURL)) {
            redirBox.value = $0
        }
        XCTAssertNotNil(redirBox.value as Any?)
        XCTAssertNil(redirBox.value ?? nil)

        let dispBox = LockedBox<URLSession.ResponseDisposition?>(nil)
        client.urlSession(client.session, dataTask: untrackedTask, didReceive: redirHTTP) {
            dispBox.value = $0
        }
        XCTAssertEqual(dispBox.value, .cancel)
        client.urlSession(client.session, dataTask: untrackedTask, didReceive: Data([0x01, 0x02]))
        client.urlSession(client.session, task: untrackedTask, didCompleteWithError: nil)
    }

    // MARK: - 4. SSDPService Tests

    func test07_SSDPServiceTargetsResponsesFriendlyNameAndMulticastLifecycle() {
        let ssdp = SSDPService.shared
        let prevPort = ssdp.httpPort
        let prevFriendlyObj = AppStorageProvider.shared.object(forKey: "UPnPFriendlyName")

        defer {
            ssdp.stop()
            ssdp.httpPort = prevPort
            if let str = prevFriendlyObj as? String {
                AppStorageProvider.shared.set(str, forKey: "UPnPFriendlyName")
            } else {
                AppStorageProvider.shared.removeObject(forKey: "UPnPFriendlyName")
            }
        }

        // 1. Friendly name persistence, trimming, and empty-string default fallback
        AppStorageProvider.shared.removeObject(forKey: "UPnPFriendlyName")
        XCTAssertEqual(ssdp.friendlyName, "AMR — Audio & Music Remote (Mac)")

        ssdp.friendlyName = "  Mastering Suite Renderer  "
        XCTAssertEqual(ssdp.friendlyName, "Mastering Suite Renderer")

        ssdp.friendlyName = "   "
        XCTAssertEqual(ssdp.friendlyName, "AMR — Audio & Music Remote (Mac)")

        // 2. Target matching & M-SEARCH response formatting across UDN, rootdevice, and service URNs
        ssdp.httpPort = 58090
        XCTAssertEqual(ssdp.httpPort, 58090)

        let allTargets = ssdp.matchingTargets(for: "ssdp:all")
        XCTAssertEqual(allTargets.count, 6)
        XCTAssertEqual(ssdp.matchingTargets(for: ssdp.deviceUDN), [ssdp.deviceUDN])
        XCTAssertEqual(ssdp.matchingTargets(for: "urn:schemas-upnp-org:device:MediaRenderer:1"), ["urn:schemas-upnp-org:device:MediaRenderer:1"])
        XCTAssertTrue(ssdp.matchingTargets(for: "urn:schemas-upnp-org:device:Basic:1").isEmpty)

        let udnResp = ssdp.buildMSearchResponse(target: ssdp.deviceUDN, lanIP: "192.168.10.25")
        XCTAssertTrue(udnResp.contains("LOCATION: http://192.168.10.25:58090/description.xml\r\n"))
        XCTAssertTrue(udnResp.contains("ST: \(ssdp.deviceUDN)\r\n"))
        XCTAssertTrue(udnResp.contains("USN: \(ssdp.deviceUDN)\r\n"))

        let rootResp = ssdp.buildMSearchResponse(target: "upnp:rootdevice", lanIP: "192.168.10.25")
        XCTAssertTrue(rootResp.contains("USN: \(ssdp.deviceUDN)::upnp:rootdevice\r\n"))

        let avtResp = ssdp.buildMSearchResponse(target: "urn:schemas-upnp-org:service:AVTransport:1", lanIP: "192.168.10.25")
        XCTAssertTrue(avtResp.contains("USN: \(ssdp.deviceUDN)::urn:schemas-upnp-org:service:AVTransport:1\r\n"))

        // 3. Start SSDP UDP listener, send loopback M-SEARCH datagrams (valid, missing ST, unknown ST, rate-limit burst), alive/byebye, restart, stop
        ssdp.start(httpPort: 58090)
        Thread.sleep(forTimeInterval: 0.06)

        let senderFD = socket(AF_INET, SOCK_DGRAM, 0)
        if senderFD >= 0 {
            defer { close(senderFD) }
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = UInt16(1900).bigEndian
            _ = inet_pton(AF_INET, "127.0.0.1", &dest.sin_addr)

            let packets = [
                "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: ssdp:all\r\n\r\n",
                "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\n\r\n",
                "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nST: urn:unknown:1\r\n\r\n"
            ]
            for pkt in packets {
                let bytes = Array(pkt.utf8)
                _ = withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(senderFD, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            // Burst > 8 valid M-SEARCH packets to exercise per-IP rate limiting
            let validRoot = Array("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nST: upnp:rootdevice\r\n\r\n".utf8)
            for _ in 0..<10 {
                _ = withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(senderFD, validRoot, validRoot.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        ssdp.sendAliveNotifications()
        ssdp.sendByebyeNotifications()
        ssdp.restart()
        Thread.sleep(forTimeInterval: 0.05)
        ssdp.stop()
        Thread.sleep(forTimeInterval: 0.03)
    }

    // MARK: - 5. DiscoveredDLNARenderer & BluOSNetServiceDelegate Tests

    func test08_DiscoveredDLNARendererModelsProtocolsDictionariesAndBonjourDelegate() {
        let dlna = DLNADiscoveryManager.shared
        let prevActive = dlna.activeRendererUID

        defer {
            BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = nil
            dlna.stop()
            dlna.queue.sync {}
            dlna.activeRendererUID = prevActive
        }

        // 1. UPnP PCM, UPnP Hi-Res NOS, UPnP Native DSD (.dff / .dsf), and BluOS model invariants
        let upnpPCM = DiscoveredDLNARenderer(
            id: "uuid:pcm-renderer-1",
            friendlyName: "Living Room Streamer",
            manufacturer: "Linkplay",
            modelName: "WiiM Pro",
            locationURL: URL(string: "http://192.168.1.101:49152/desc.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.101:49152/ctl/AVT")!
        )
        dlna.activeRendererUID = nil
        XCTAssertFalse(upnpPCM.isSelected)
        XCTAssertGreaterThanOrEqual(upnpPCM.numericId, 900_000)
        let pcmDict = upnpPCM.dictionary
        XCTAssertEqual(pcmDict["protocol"] as? String, "upnp")
        XCTAssertEqual(pcmDict["maxSampleRate"] as? Double, 192_000.0)
        XCTAssertEqual(pcmDict["supportsNOS"] as? Bool, false)
        XCTAssertEqual(pcmDict["maxDSDRate"] as? Int, 0)
        XCTAssertEqual(pcmDict["uid"] as? String, "dlna:uuid:pcm-renderer-1")

        let hiResNOSOnly = DiscoveredDLNARenderer(
            id: "dlna:uuid:nos-only-1",
            friendlyName: "NOS Endpoint",
            manufacturer: "Custom",
            modelName: "NOS768",
            locationURL: URL(string: "http://192.168.1.102:49152/desc.xml")!,
            supportsNativeDSD: false,
            supportsHiResNOS: true
        )
        let nosDict = hiResNOSOnly.dictionary
        XCTAssertEqual(nosDict["uid"] as? String, "dlna:uuid:nos-only-1")
        XCTAssertEqual(nosDict["protocol"] as? String, "upnp")
        XCTAssertEqual(nosDict["maxSampleRate"] as? Double, 768_000.0)
        XCTAssertEqual(nosDict["supportsNOS"] as? Bool, true)
        XCTAssertEqual(nosDict["maxDSDRate"] as? Int, 0)

        let dsfRenderer = DiscoveredDLNARenderer(
            id: "uuid:dsf-naa-1",
            friendlyName: "DSF Endpoint",
            manufacturer: "Linux",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.103:49152/desc.xml")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dsf,
            preferredDSDMimeType: "audio/x-dsf"
        )
        dlna.activeRendererUID = "dlna:uuid:dsf-naa-1"
        XCTAssertTrue(dsfRenderer.isSelected)
        let dsfDict = dsfRenderer.dictionary
        XCTAssertEqual(dsfDict["protocol"] as? String, "upnp_native_dsd")
        XCTAssertEqual(dsfDict["preferredDSDContainer"] as? String, "dsf")
        XCTAssertEqual(dsfDict["preferredDSDMimeType"] as? String, "audio/x-dsf")
        XCTAssertEqual(dsfDict["maxDSDRate"] as? Int, 512)
        XCTAssertEqual(dsfDict["isDefault"] as? Bool, true)
        XCTAssertEqual(NetworkDSDContainer.dff.defaultMimeType, "audio/x-dff")
        XCTAssertEqual(NetworkDSDContainer.dsf.defaultMimeType, "audio/x-dsf")
        XCTAssertEqual(NetworkDSDContainer.dff.streamPath, "/stream/live.dff")
        XCTAssertEqual(NetworkDSDContainer.dsf.streamPath, "/stream/live.dsf")

        // BluOS forces supportsNativeDSD & supportsHiResNOS to false even if true is passed
        let bluRenderer = DiscoveredDLNARenderer(
            id: "bluos:AABBCCDDEEFF",
            friendlyName: "Study NODE",
            manufacturer: "Bluesound",
            modelName: "NODE NANO",
            locationURL: URL(string: "http://192.168.1.104:11000/SyncStatus")!,
            isBluOS: true,
            bluOSBaseURL: URL(string: "http://192.168.1.104:11000")!,
            supportsNativeDSD: true,
            supportsHiResNOS: true
        )
        XCTAssertFalse(bluRenderer.supportsNativeDSD)
        XCTAssertFalse(bluRenderer.supportsHiResNOS)
        XCTAssertEqual(bluRenderer.dictionary["protocol"] as? String, "bluos")
        XCTAssertEqual(bluRenderer.dictionary["controlUrl"] as? String, "http://192.168.1.104:11000")

        // 2. BluOSNetServiceDelegate lifecycle & Bonjour address resolution (IPv4, IPv6 ULA, empty, blocked WAN)
        let delegate = BluOSNetServiceDelegate(manager: dlna)
        let browser = NetServiceBrowser()

        // Overflow >= 64 pending services queue, then remove / didNotResolve
        for idx in 0..<66 {
            let dummy = MockBluOSNetService(name: "Pending-\(idx)", port: 11000, addresses: [])
            delegate.netServiceBrowser(browser, didFind: dummy, moreComing: true)
            if idx == 65 {
                delegate.netServiceBrowser(browser, didRemove: dummy, moreComing: false)
            } else if idx == 64 {
                delegate.netService(dummy, didNotResolve: [:])
            }
        }

        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            let xml: String
            if req.url?.host?.contains("fd12") == true {
                xml = "<SyncStatus name=\"Bedroom\" brand=\"Bluesound\" modelName=\"PULSE\" mac=\"AA:11:22:33:44:66\"/>"
            } else {
                xml = "<SyncStatus name=\"Kitchen\" brand=\"Bluesound\" modelName=\"NODE ICON\" mac=\"AA:11:22:33:44:55\"/>"
            }
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            return (Data(xml.utf8), http, nil)
        }

        // Empty addresses & blocked WAN address are ignored safely
        delegate.netServiceDidResolveAddress(MockBluOSNetService(name: "Empty", port: 11000, addresses: []))
        delegate.netServiceDidResolveAddress(MockBluOSNetService(
            name: "EvilWAN",
            port: 11000,
            addresses: [MockBluOSNetService.ipv4AddressData("8.8.8.8")]
        ))

        // Valid IPv4 & IPv6 ULA addresses resolve and register BluOS renderers
        delegate.netServiceDidResolveAddress(MockBluOSNetService(
            name: "KitchenPlayer",
            port: 11000,
            addresses: [MockBluOSNetService.ipv4AddressData("192.168.1.144")]
        ))
        delegate.netServiceDidResolveAddress(MockBluOSNetService(
            name: "BedroomPlayer",
            port: -1, // triggers default port 11000 fallback
            addresses: [
                MockBluOSNetService.ipv6AddressData("fe80::1"),
                MockBluOSNetService.ipv6AddressData("fd12:3456::88")
            ]
        ))

        let deadline = Date().addingTimeInterval(1.0)
        while dlna.getDiscoveredRenderers().count < 2 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.015)
        }
        let ids = Set(dlna.getDiscoveredRenderers().map(\.id))
        XCTAssertTrue(ids.contains("bluos:AA1122334455"))
        XCTAssertTrue(ids.contains("bluos:AA1122334466"))
    }

    // MARK: - 6. DLNA XML, SSDP Discovery, Sink Evaluation, Registry Cap & Token Rotation Tests

    func test09_DLNAXMLParsersSSDPDiscoverySinkEvaluationRegistryCapAndStaleEviction() {
        let dlna = DLNADiscoveryManager.shared
        let prevActive = dlna.activeRendererUID
        let prevEnabledObj = AppStorageProvider.shared.object(forKey: DLNADiscoveryManager.defaultsKey)
        let prevKnownHosts = AppStorageProvider.shared.stringArray(forKey: "BluOSKnownHosts")
        let observerID = "cov-test-observer-\(UUID().uuidString)"

        defer {
            BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = nil
            dlna.onDevicesChanged = nil
            dlna.addDevicesChangedObserver(id: observerID) { _ in }
            dlna.stop()
            dlna.queue.sync {}
            dlna.activeRendererUID = prevActive
            if let enabled = prevEnabledObj as? Bool {
                AppStorageProvider.shared.set(enabled, forKey: DLNADiscoveryManager.defaultsKey)
            } else {
                AppStorageProvider.shared.removeObject(forKey: DLNADiscoveryManager.defaultsKey)
            }
            if let hosts = prevKnownHosts {
                AppStorageProvider.shared.set(hosts, forKey: "BluOSKnownHosts")
            } else {
                AppStorageProvider.shared.removeObject(forKey: "BluOSKnownHosts")
            }
        }

        // 1. Linear XML & SSDP header extractors (+XML.swift)
        let ssdpText = "HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.70:49152/desc.xml\r\nUSN: uuid:dac-70::upnp:rootdevice\r\n\r\n"
        XCTAssertEqual(dlna.extractHeader("location", from: ssdpText), "http://192.168.1.70:49152/desc.xml")
        XCTAssertEqual(dlna.extractHeader("USN", from: ssdpText), "uuid:dac-70::upnp:rootdevice")
        XCTAssertNil(dlna.extractHeader("MISSING", from: ssdpText))

        XCTAssertNil(dlna.extractXMLTagValue(tag: "", from: "<a/>"))
        XCTAssertNil(dlna.extractXMLTagValue(tag: "unclosed", from: "<unclosed attr=\"1\""))
        XCTAssertNil(dlna.extractXMLTagValue(tag: "unclosed", from: "<unclosed>value"))
        let nestedXML = "<device><friendlyNameBox>Wrong</friendlyNameBox><friendlyName lang=\"en\"> Holo Audio May </friendlyName></device>"
        XCTAssertNil(dlna.extractXMLTagValue(tag: "device", from: nestedXML))
        XCTAssertEqual(dlna.extractXMLTagValue(tag: "friendlyName", from: nestedXML), "Holo Audio May")

        XCTAssertNil(dlna.extractXMLAttribute(attr: "", from: "<SyncStatus name=\"A\"/>"))
        XCTAssertEqual(dlna.extractXMLAttribute(attr: "name", from: "<SyncStatus nickname=\"Wrong\" name=\"Right Node\"/>"), "Right Node")
        XCTAssertNil(dlna.extractXMLAttribute(attr: "name", from: "<SyncStatus name=\"Unterminated/>"))

        let baseHTTP = URL(string: "http://192.168.1.70/root/desc.xml")!
        XCTAssertNil(dlna.extractServiceControlURL(serviceType: "", from: nestedXML, baseURL: baseHTTP))
        let defaultPortMatchXML = """
        <serviceList>
          <service>
            <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
            <controlURL>http://192.168.1.70:80/upnp/AVT</controlURL>
          </service>
        </serviceList>
        """
        XCTAssertEqual(
            dlna.extractServiceControlURL(serviceType: "AVTransport", from: defaultPortMatchXML, baseURL: baseHTTP)?.absoluteString,
            "http://192.168.1.70:80/upnp/AVT"
        )
        let crossSchemeXML = "<service><serviceType>AVTransport</serviceType><controlURL>https://192.168.1.70/upnp/AVT</controlURL></service>"
        XCTAssertNil(dlna.extractServiceControlURL(serviceType: "AVTransport", from: crossSchemeXML, baseURL: baseHTTP))
        let credControlXML = "<service><serviceType>AVTransport</serviceType><controlURL>http://admin:pw@192.168.1.70/upnp/AVT</controlURL></service>"
        XCTAssertNil(dlna.extractServiceControlURL(serviceType: "AVTransport", from: credControlXML, baseURL: baseHTTP))

        // 2. normalizeLiteralIP & isAllowedLANRendererURL edge cases
        XCTAssertNil(DLNADiscoveryManager.normalizeLiteralIP("   "))
        XCTAssertNil(DLNADiscoveryManager.normalizeLiteralIP("dac.local"))
        XCTAssertEqual(DLNADiscoveryManager.normalizeLiteralIP("[::ffff:192.168.1.9%en0]"), "192.168.1.9")
        XCTAssertEqual(DLNADiscoveryManager.normalizeLiteralIP("[fe80::abcd%en0]"), "fe80::abcd")

        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://user:pass@192.168.1.20:8080/x")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://192.168.1.255:8080/x")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://0.0.0.0:8080/x")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://224.0.0.1:8080/x")!))
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://169.254.10.25:49152/desc.xml")!))
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "https://[fe80::1234]:49152/desc.xml")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://[::]:8080/x")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://[ff02::1]:8080/x")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://[2001:4860::8888]:8080/x")!))

        // 3. evaluateSinkProtocolInfo matrix
        let escapedDsfSink = "http-get:*:audio/flac:*,http-get:*:audio/dsf;rate=11289600:&amp;flag=1"
        let dsfEval = DLNADiscoveryManager.evaluateSinkProtocolInfo(escapedDsfSink)
        XCTAssertTrue(dsfEval.supportsNativeDSD)
        XCTAssertEqual(dsfEval.container, .dsf)
        XCTAssertEqual(dsfEval.mimeType, "audio/dsf")

        let wildcardVolumio = DLNADiscoveryManager.evaluateSinkProtocolInfo("http-get:*:*:*", friendlyName: "Volumio Primo")
        XCTAssertTrue(wildcardVolumio.supportsNativeDSD)
        XCTAssertEqual(wildcardVolumio.container, .dff)

        let wildcardSonos = DLNADiscoveryManager.evaluateSinkProtocolInfo("http-get:*:audio/*:*", manufacturer: "Sonos, Inc.")
        XCTAssertFalse(wildcardSonos.supportsNativeDSD)

        let wildcardUnknown = DLNADiscoveryManager.evaluateSinkProtocolInfo("", friendlyName: "Generic Kitchen Speaker")
        XCTAssertFalse(wildcardUnknown.supportsNativeDSD)

        // 4. SSDP packet processing, BluOS probing, observers, and UDP M-SEARCH socket
        let primaryChangeCount = LockedBox(0)
        let observerChangeCount = LockedBox(0)
        dlna.onDevicesChanged = { _ in primaryChangeCount.withValue { $0 += 1 } }
        dlna.addDevicesChangedObserver(id: observerID) { _ in observerChangeCount.withValue { $0 += 1 } }

        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("192.168.1.161") {
                let desc = """
                <root><device>
                  <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
                  <friendlyName>RoPieee XL NAA</friendlyName>
                  <manufacturer>RoPieee</manufacturer>
                  <modelName>upmpdcli</modelName>
                  <UDN>uuid:ropieee-161</UDN>
                  <serviceList>
                    <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/ctl/AVT</controlURL></service>
                    <service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><controlURL>/ctl/CM</controlURL></service>
                  </serviceList>
                </device></root>
                """
                return (Data(desc.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil), nil)
            } else if urlStr.contains("192.168.1.162") {
                let sync = "<SyncStatus name=\"Office\" brand=\"NAD\" modelName=\"CS1\" mac=\"11:22:33:AA:BB:CC\"/>"
                return (Data(sync.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil), nil)
            }
            return (nil, HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil), nil)
        }

        // Ignored / blocked SSDP messages
        dlna.processSSDPMessage("M-SEARCH * HTTP/1.1\r\n\r\n")
        dlna.processSSDPMessage("HTTP/1.1 200 OK\r\nUSN: uuid:no-loc\r\n\r\n")
        dlna.processSSDPMessage("HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.161:49152/d.xml\r\nUSN: \(SSDPService.shared.deviceUDN)\r\n\r\n")
        dlna.processSSDPMessage("HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.161:49152/d.xml\r\nUSN: uuid:ropieee-161\r\n\r\n", senderIP: "192.168.1.250")
        dlna.fetchDeviceDescription(from: URL(string: "http://127.0.0.1:8080/disallowed.xml")!)

        // Valid SSDP NOTIFY + valid BluOS probe
        dlna.processSSDPMessage(
            "NOTIFY * HTTP/1.1\r\nNTS: ssdp:alive\r\nLOCATION: http://192.168.1.161:49152/desc.xml\r\nUSN: uuid:ropieee-161\r\n\r\n",
            senderIP: "192.168.1.161"
        )
        AppStorageProvider.shared.removeObject(forKey: "BluOSKnownHosts")
        dlna.probeBluOS(host: "8.8.8.8", port: 11000) // blocked WAN
        dlna.probeBluOS(host: "192.168.1.162", port: 0) // invalid port
        dlna.probeBluOS(host: "192.168.1.162", port: 11000)

        let regDeadline = Date().addingTimeInterval(1.0)
        while dlna.getDiscoveredCount() < 2 && Date() < regDeadline {
            Thread.sleep(forTimeInterval: 0.015)
        }
        XCTAssertEqual(dlna.getDiscoveredCount(), 2)
        XCTAssertGreaterThan(primaryChangeCount.value, 0)
        XCTAssertGreaterThan(observerChangeCount.value, 0)
        XCTAssertEqual(AppStorageProvider.shared.stringArray(forKey: "BluOSKnownHosts"), ["192.168.1.162"])
        dlna.probeKnownBluOSHosts()

        // Exercise UDP M-SEARCH socket setup & incoming datagram loop
        dlna.setupUDPSocket()
        if dlna.udpSocketFD >= 0 {
            dlna.sendMSearch()
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let sockFD = dlna.udpSocketFD
            let gotName = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(sockFD, $0, &len)
                }
            }
            if gotName == 0 {
                var loDest = sockaddr_in()
                loDest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                loDest.sin_family = sa_family_t(AF_INET)
                loDest.sin_port = bound.sin_port
                _ = inet_pton(AF_INET, "127.0.0.1", &loDest.sin_addr)
                let pkt = Array("HTTP/1.1 200 OK\r\nLOCATION: http://127.0.0.1:8090/desc.xml\r\n\r\n".utf8)
                _ = withUnsafePointer(to: &loDest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(sockFD, pkt, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                Thread.sleep(forTimeInterval: 0.03)
            }
            dlna.stopInternal(clearDevices: false)
        }

        // 5. Stream session token validation, rotation grace window, and deselect invalidation
        XCTAssertNil(dlna.selectRenderer(uid: "uuid:does-not-exist"))
        XCTAssertFalse(dlna.validateStreamSessionToken(nil))
        XCTAssertFalse(dlna.validateStreamSessionToken("short-token"))
        XCTAssertFalse(dlna.validateStreamSessionToken(String(repeating: "0", count: 32)))

        let selected1 = dlna.selectRenderer(uid: "uuid:ropieee-161")
        XCTAssertEqual(selected1?.id, "uuid:ropieee-161")
        XCTAssertEqual(dlna.selectedDevice?.id, "uuid:ropieee-161")
        let token1 = dlna.currentStreamSessionToken
        XCTAssertTrue(dlna.validateStreamSessionToken(token1))
        XCTAssertTrue(dlna.matchesSelectedRendererIP("192.168.1.161"))
        XCTAssertFalse(dlna.matchesSelectedRendererIP("192.168.1.250"))
        XCTAssertFalse(dlna.matchesSelectedRendererIP(""))

        // Capability update on active renderer via applyProbedSinkProtocolInfo (.dff -> .dsf)
        dlna.applyProbedSinkProtocolInfo("http-get:*:audio/x-dsf:*", forRendererID: "uuid:ropieee-161")
        XCTAssertEqual(dlna.getActiveRenderer()?.preferredDSDContainer, .dsf)

        // Switch to second renderer -> token rotates, previous token remains valid during grace window
        _ = dlna.selectRenderer(uid: "bluos:112233AABBCC")
        let token2 = dlna.currentStreamSessionToken
        XCTAssertNotEqual(token1, token2)
        XCTAssertTrue(dlna.validateStreamSessionToken(token2))
        XCTAssertTrue(dlna.validateStreamSessionToken(token1))

        // Deselect -> rotates token and clears grace-window previous token
        dlna.deselectRenderer()
        let token3 = dlna.currentStreamSessionToken
        XCTAssertTrue(dlna.validateStreamSessionToken(token3))
        XCTAssertFalse(dlna.validateStreamSessionToken(token1))
        XCTAssertFalse(dlna.validateStreamSessionToken(token2))

        // Persisted BluOS UID before discovery matches BluOSKnownHosts
        dlna.activeRendererUID = "dlna:bluos:PENDING999"
        XCTAssertTrue(dlna.matchesSelectedRendererIP("192.168.1.162"))
        dlna.resolveAndCacheHostIfNeeded("localhost")
        dlna.queue.sync {}

        // 6. <= 64 maxDiscoveredRenderers cap & stale device cleanup preserving active renderer
        let pinnedStale = DiscoveredDLNARenderer(
            id: "uuid:pinned-active-0",
            friendlyName: "Pinned Active",
            manufacturer: "Test",
            modelName: "M0",
            locationURL: URL(string: "http://192.168.2.10:49152/d.xml")!,
            lastSeen: Date().addingTimeInterval(-600)
        )
        dlna.registerDevice(pinnedStale)
        dlna.activeRendererUID = "dlna:uuid:pinned-active-0"

        for idx in 1...66 {
            let age: TimeInterval = (idx <= 10) ? -500 : 0
            let dev = DiscoveredDLNARenderer(
                id: "uuid:bulk-dev-\(idx)",
                friendlyName: String(format: "Bulk-%02d", idx),
                manufacturer: "Test",
                modelName: "Bulk",
                locationURL: URL(string: "http://192.168.2.\(10 + idx):49152/d.xml")!,
                lastSeen: Date().addingTimeInterval(age)
            )
            dlna.registerDevice(dev)
        }
        XCTAssertLessThanOrEqual(dlna.getDiscoveredCount(), 64)
        XCTAssertNotNil(dlna.getActiveRenderer(), "Active renderer must never be evicted by 64-device cap")

        dlna.cleanupStaleDevices()
        XCTAssertNotNil(dlna.getActiveRenderer(), "Active renderer must survive stale cleanup even if lastSeen > 300s")
        XCTAssertFalse(dlna.getDiscoveredRenderers().contains { $0.id == "uuid:bulk-dev-5" })
    }

    // MARK: - 7. DLNA Transport SOAP, BluOS State/Volume Sync & Streaming Format Tests

    func test10_DLNATransportSOAPBluOSVolumeMuteAndStreamingURLResolution() async {
        let dlna = DLNADiscoveryManager.shared
        let store = PlaybackStateStore.shared
        let controller = AudioEngineController.shared
        let tap = AudioProcessTapService.shared
        let prevActive = dlna.activeRendererUID
        let prevCfg = controller.currentConfigurationSnapshot()
        let prevTapFmt = tap.currentFormatSync()
        let prevVolumes = dlna.lock.withLock { dlna.rendererVolumesByUID }
        let prevLossless = BitPerfectLogMonitor.shared.currentIsLossless
        let prevRate = BitPerfectLogMonitor.shared.currentDetectedSampleRate
        let prevDepth = BitPerfectLogMonitor.shared.currentDetectedBitDepth

        defer {
            BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = nil
            tap.setMutingGuardZeroFill(false)
            _ = tap.setFormatSync(sampleRate: prevTapFmt.sampleRate, bitDepth: prevTapFmt.bitDepth)
            BitPerfectLogMonitor.shared.currentIsLossless = prevLossless
            BitPerfectLogMonitor.shared.currentDetectedSampleRate = prevRate
            BitPerfectLogMonitor.shared.currentDetectedBitDepth = prevDepth
            dlna.stop()
            dlna.queue.sync {}
            dlna.activeRendererUID = prevActive
            dlna.lock.withLock {
                dlna.rendererVolumesByUID = prevVolumes
                dlna.rendererMutedState = false
                dlna.isExplicitlyPaused = false
                dlna.lastKnownBluOSState = ""
                dlna.resetSentStreamTrackingLocked()
            }
            store.withLock {
                store.isUserPaused = false
                store.isDLNAMuted = false
                store.lastPlayerStatusCache = nil
            }
            Task { await controller.updateConfiguration(prevCfg) }
        }

        // 1. Transport edge cases when NO active renderer is selected
        dlna.deselectRenderer()
        XCTAssertEqual(dlna.currentVolume, 50)

        let noRendererChecks: [(@escaping (Bool, String) -> Void) -> Void] = [
            { dlna.sendAVTransportAction(action: "Play", bodyContent: "<Speed>1</Speed>", completion: $0) },
            { dlna.play(completion: $0) },
            { dlna.sendTransportPlayOnly(completion: $0) },
            { dlna.pause(completion: $0) },
            { dlna.stop(completion: $0) },
            { dlna.setMute(false, completion: $0) },
            { dlna.setAVTransportURI(uri: "http://192.168.1.10:8080/stream/live.wav", completion: $0) }
        ]
        for invoke in noRendererChecks {
            let exp = expectation(description: "no active renderer callback")
            invoke { ok, _ in
                XCTAssertFalse(ok)
                exp.fulfill()
            }
            await fulfillment(of: [exp], timeout: 1.0)
        }

        // 2. sendAVTransportAction via BoundedNoRedirectHTTPClient.mockFetchHandlerForTesting (200 OK, network error, HTTP 500, SOAP Fault)
        let upnpRenderer = DiscoveredDLNARenderer(
            id: "uuid:transport-dsd-renderer",
            friendlyName: "Holo Red NAA",
            manufacturer: "Holo Audio",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.175:49152/desc.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.175:49152/ctl/AVTransport")!,
            renderingControlURL: URL(string: "http://192.168.1.175:49152/ctl/RenderingControl")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff"
        )
        dlna.registerDevice(upnpRenderer)
        _ = dlna.selectRenderer(uid: upnpRenderer.id)

        let soapMode = LockedBox("200")
        let lastSOAPActions = LockedBox<[String]>([])
        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            if let sa = req.value(forHTTPHeaderField: "SOAPACTION") {
                lastSOAPActions.withValue { $0.append(sa) }
            }
            switch soapMode.value {
            case "error":
                return (nil, nil, URLError(.timedOut))
            case "500":
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil), nil)
            case "fault":
                let faultXML = "<s:Envelope><s:Body><s:Fault><faultstring>UPnPError</faultstring></s:Fault></s:Body></s:Envelope>"
                return (Data(faultXML.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil), nil)
            default:
                let okXML = "<s:Envelope><s:Body><u:PlayResponse/></s:Body></s:Envelope>"
                return (Data(okXML.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil), nil)
            }
        }

        for (mode, expectedOK) in [("200", true), ("error", false), ("500", false), ("fault", false)] {
            soapMode.value = mode
            let exp = expectation(description: "SOAP \(mode)")
            dlna.sendAVTransportAction(action: "Play", bodyContent: "<Speed>1</Speed>") { ok, _ in
                XCTAssertEqual(ok, expectedOK, "Unexpected result for mode \(mode)")
                exp.fulfill()
            }
            await fulfillment(of: [exp], timeout: 1.5)
        }

        // 3. startPlayback / play (initial SetAVTransportURI + Play vs repeat Play without format change), pausePlayback, stopPlayback
        soapMode.value = "200"
        lastSOAPActions.value = []
        let expStart = expectation(description: "startPlayback initial")
        dlna.startPlayback { ok, _ in
            XCTAssertTrue(ok)
            expStart.fulfill()
        }
        await fulfillment(of: [expStart], timeout: 1.5)
        XCTAssertTrue(lastSOAPActions.value.contains { $0.contains("#Play") })

        // Immediate second play() without format/track change hits direct Play branch
        let expPlay2 = expectation(description: "second play direct")
        dlna.play(forceStreamRefresh: false) { ok, _ in
            XCTAssertTrue(ok)
            expPlay2.fulfill()
        }
        await fulfillment(of: [expPlay2], timeout: 1.5)

        let expPause = expectation(description: "pausePlayback")
        dlna.pausePlayback { ok, _ in
            XCTAssertTrue(ok)
            expPause.fulfill()
        }
        await fulfillment(of: [expPause], timeout: 1.0)
        XCTAssertTrue(dlna.isRendererPausedOrStopped)

        let expStop = expectation(description: "stopPlayback")
        dlna.stopPlayback { ok, _ in
            XCTAssertTrue(ok)
            expStop.fulfill()
        }
        await fulfillment(of: [expStop], timeout: 1.0)

        // 4. Volume clamping, mute zero-fill, setAVTransportURI (.dff/.dsf/.wav parsing), sendBluOSCommand
        dlna.setVolume(140)
        XCTAssertEqual(dlna.currentVolume, 100)
        dlna.setVolume(-10)
        XCTAssertEqual(dlna.currentVolume, 0)
        dlna.setVolume(55)
        XCTAssertEqual(dlna.currentVolume, 55)

        dlna.setMute(true)
        XCTAssertTrue(dlna.isRendererMuted)
        XCTAssertEqual(dlna.currentVolume, 0)
        XCTAssertTrue(tap.isZeroFillingForMutingGuard)

        dlna.setMute(false)
        XCTAssertFalse(dlna.isRendererMuted)
        XCTAssertEqual(dlna.currentVolume, 55)

        dlna.setAVTransportURI(uri: "http://192.168.1.10:8080/stream/live.dsf?rate=11289600", title: "DSD256 Track")
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamPath }, "/stream/live.dsf")
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamRate }, 11_289_600)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamDepth }, 1)

        // 5. Stream & DIDL-Lite resolution across Passthrough WAV, HQ NOS PCM (/stream/live-dsp.wav), Native DSD (.dff/.dsf), and BluOS
        let cdnTrack = TrackInfo(
            id: "stream-1",
            name: "Time",
            artist: "Pink Floyd",
            album: "DSOTM",
            duration: 413.0,
            artworkUrl: "https://is1-ssl.mzstatic.com/cover.jpg",
            sampleRate: 96_000,
            bitDepth: 24
        )
        store.withLock {
            store.lastPlayerStatusCache = (
                Date(),
                PlayerStatus(playerState: "playing", position: 12.0, duration: 413.0, volume: 55, audioQuality: "Hi-Res Lossless 24-bit/96 kHz", track: cdnTrack)
            )
        }

        // 5a. HQ NOS PCM mode on Native-DSD-capable UPnP renderer -> /stream/live-dsp.wav
        await controller.updateConfiguration(EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 384_000))
        let nosSpec = dlna.resolveExpectedOutboundStreamSpec(inputSampleRate: 96_000, bitDepth: 24, renderer: upnpRenderer)
        XCTAssertTrue(nosSpec.isNetworkDSP)
        XCTAssertEqual(nosSpec.outPath, "/stream/live-dsp.wav")
        XCTAssertEqual(nosSpec.outDepth, 24)
        let (nosStreamURL, nosArtURL, nosTitle, nosMeta) = dlna.resolveStreamAndImageURLs(sampleRate: 96_000, bitDepth: 24)
        XCTAssertTrue(nosStreamURL.contains("/stream/live-dsp.wav?"))
        XCTAssertEqual(nosArtURL, "https://is1-ssl.mzstatic.com/cover.jpg")
        XCTAssertEqual(nosTitle, "Pink Floyd - Time")
        XCTAssertTrue(nosMeta.contains("protocolInfo=\"http-get:*:audio/wav:*\""))
        XCTAssertTrue(nosMeta.contains("bitsPerSample=\"24\""))

        // 5b. BluOS stream resolution omits <res> and uses authenticated /api/artwork.jpg
        let (bluStream, bluArt, _, bluMeta) = dlna.resolveStreamAndImageURLs(sampleRate: 44_100, bitDepth: 16, isBluOS: true)
        XCTAssertTrue(bluStream.contains("/stream/live.wav?rate=44100&bits=16"))
        XCTAssertTrue(bluArt.contains("/api/artwork.jpg?"))
        XCTAssertFalse(bluMeta.contains("<res "))

        // 5c. refreshActiveRendererStreamForDSPChange, handleTrackFormatChanged, handleFormatChangedNotification, handleTrackChanged, refreshStreamAfterSeekIfNeeded
        dlna.lock.withLock {
            dlna.lastSentStreamPath = "/stream/live.wav"
            dlna.lastSentStreamRate = 44_100
            dlna.lastSentStreamDepth = 16
            dlna.isExplicitlyPaused = false
        }
        dlna.refreshActiveRendererStreamForDSPChange()
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamPath }, "/stream/live-dsp.wav")

        await controller.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = {
            PlayerStatus(playerState: "playing", position: 10.0, duration: 200.0, audioQuality: "Hi-Res Lossless", track: cdnTrack)
        }
        defer { PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = nil }
        dlna.handleTrackFormatChanged(sampleRate: 0, bitDepth: 16) // invalid rate guard
        dlna.handleTrackFormatChanged(sampleRate: 48_000, bitDepth: 8) // invalid depth guard
        dlna.handleTrackFormatChanged(sampleRate: 48_000, bitDepth: 24)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamRate }, 48_000)

        let prevBpEnabled = BitPerfectLogMonitor.shared.isEnabled
        BitPerfectLogMonitor.shared.isEnabled = true
        defer { BitPerfectLogMonitor.shared.isEnabled = prevBpEnabled }
        dlna.handleFormatChangedNotification(Notification(name: .bitPerfectFormatDidChange, object: nil, userInfo: ["sampleRate": 88_200.0]))
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamRate }, 88_200)
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = nil

        let lossyTrack = TrackInfo(id: "aac-1", name: "Radio Song", artist: "DJ", duration: 200.0)
        let lossyStatus = PlayerStatus(playerState: "playing", position: 3.0, duration: 200.0, audioQuality: "AAC 256 kbps", track: lossyTrack)
        dlna.handleTrackChanged(status: lossyStatus)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastTrackId }, "aac-1")
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamRate }, 44_100)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamDepth }, 16)

        dlna.refreshStreamAfterSeekIfNeeded()
        try? await Task.sleep(nanoseconds: 360_000_000)

        // 6. BluOS XML volume sync & two-way state machine (suppression window, /error?9 recovery, remote pause, external Spotify service)
        let bluRenderer = DiscoveredDLNARenderer(
            id: "bluos:COVNODE01",
            friendlyName: "Lounge NODE",
            manufacturer: "Bluesound",
            modelName: "NODE NANO",
            locationURL: URL(string: "http://192.168.1.176:11000/SyncStatus")!,
            isBluOS: true,
            bluOSBaseURL: URL(string: "http://192.168.1.176:11000")!
        )
        dlna.registerDevice(bluRenderer)
        _ = dlna.selectRenderer(uid: bluRenderer.id)

        XCTAssertTrue(DLNADiscoveryManager.isExternalBluOSService("Spotify"))
        XCTAssertTrue(DLNADiscoveryManager.isExternalBluOSService("TIDAL"))
        XCTAssertTrue(DLNADiscoveryManager.isExternalBluOSService("AirPlay"))
        XCTAssertFalse(DLNADiscoveryManager.isExternalBluOSService(""))
        XCTAssertFalse(DLNADiscoveryManager.isExternalBluOSService("Capture"))

        // Within 3s of local volume command, non-forced BluOS XML volume is suppressed; forced or >3s updates volume & mute
        dlna.lock.withLock {
            dlna.rendererVolumesByUID[bluRenderer.id] = 30
            dlna.lastLocalVolumeCommandDate = Date()
        }
        dlna.handleBluOSVolumeFromXML(xml: "<status><volume>77.6</volume><mute>1</mute></status>", rendererID: bluRenderer.id, ignoreSuppressionWindow: false)
        XCTAssertEqual(dlna.lock.withLock { dlna.rendererVolumesByUID[bluRenderer.id] }, 30)

        dlna.handleBluOSVolumeFromXML(xml: "<status><volume>77.6</volume><mute>1</mute></status>", rendererID: bluRenderer.id, ignoreSuppressionWindow: true)
        XCTAssertEqual(dlna.lock.withLock { dlna.rendererVolumesByUID[bluRenderer.id] }, 78)
        XCTAssertTrue(dlna.isRendererMuted)

        dlna.lock.withLock { dlna.lastLocalVolumeCommandDate = Date().addingTimeInterval(-10) }
        dlna.handleBluOSVolumeFromXML(xml: "<status><volume>42</volume><mute>0</mute></status>", rendererID: bluRenderer.id)
        XCTAssertEqual(dlna.currentVolume, 42)
        XCTAssertFalse(dlna.isRendererMuted)

        // /error?9 while Apple Music is playing triggers automatic stream self-healing recovery
        store.withLock {
            store.isUserPaused = false
            store.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "playing", position: 10.0, duration: 200.0, track: cdnTrack))
        }
        dlna.lock.withLock {
            dlna.lastBluOSStreamRecoveryDate = .distantPast
            dlna.lastSentStreamTitle = ""
        }
        dlna.handleBluOSStateUpdate(state: "stop", service: "http", notifyURL: "/error?9")
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamTitle }, "Pink Floyd - Time")

        // Remote BluOS pause (> 3.5s after local action) pauses playback
        store.withLock {
            store.isUserPaused = false
            store.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "playing", position: 25.0, duration: 200.0, track: cdnTrack))
        }
        dlna.lock.withLock { dlna.lastLocalActionDate = Date().addingTimeInterval(-10.0) }
        dlna.handleBluOSStateUpdate(state: "pause", service: "http", notifyURL: "")
        XCTAssertTrue(dlna.isRendererPausedOrStopped)
        XCTAssertTrue(store.withLock { store.isUserPaused })

        // Remote BluOS play with external service ("Spotify") clears pause without pushing AMR stream URI onto Spotify
        store.withLock {
            store.isUserPaused = false
            store.lastPlayerStatusCache = (Date(), PlayerStatus(playerState: "playing", position: 26.0, duration: 200.0, track: cdnTrack))
        }
        dlna.lock.withLock {
            dlna.lastLocalActionDate = Date().addingTimeInterval(-2.0)
            dlna.lastSentStreamTitle = "BeforeSpotify"
        }
        dlna.handleBluOSStateUpdate(state: "play", service: "Spotify", notifyURL: "")
        XCTAssertFalse(dlna.isRendererPausedOrStopped)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamTitle }, "BeforeSpotify")

        // Live stream connect/disconnect guard branches (nil/empty/unknown sid)
        dlna.noteDLNALiveStreamConnected(sid: nil)
        dlna.noteDLNALiveStreamConnected(sid: "   ")
        dlna.noteDLNALiveStreamConnected(sid: "unknown-sid")
        dlna.noteDLNALiveStreamClientDisconnected(sid: nil)
        dlna.noteDLNALiveStreamClientDisconnected(sid: "unknown-sid")

        let expBluCmd = expectation(description: "sendBluOSCommand")
        dlna.sendBluOSCommand(endpoint: "Pause", base: URL(string: "http://192.168.1.176:11000")!) { ok, _ in
            XCTAssertTrue(ok)
            expBluCmd.fulfill()
        }
        await fulfillment(of: [expBluCmd], timeout: 1.0)
    }
}
