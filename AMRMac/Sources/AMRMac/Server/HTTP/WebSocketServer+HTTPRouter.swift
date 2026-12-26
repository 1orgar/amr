//
//  WebSocketServer+HTTPRouter.swift
//  AMRMac
//
//  HTTP static asset serving, gzip compression, security headers (CSP / nosniff),
//  and API route dispatch.
//

import CryptoKit
import Foundation
import Network
import zlib

extension WebSocketServer {
    private static let staticAssetCacheLock = NSLock()
    private static var staticTextAssetCache: [String: (mtime: Date?, raw: Data, gzip: Data?, rawETag: String, gzipETag: String?)] = [:]

    internal static let compileTimeSourceWebDirectory: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 {
            url.deleteLastPathComponent()
        }
        return url.appendingPathComponent("Web", isDirectory: true)
    }()

    internal static func computeETag(for data: Data, variant: String? = nil) -> String {
        let digest = SHA256.hash(data: data)
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        if let v = variant, !v.isEmpty {
            return "\"\(hex)-\(v)\""
        }
        return "\"\(hex)\""
    }

    internal static func matchesIfNoneMatch(_ headerValue: String?, etag: String) -> Bool {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !etag.isEmpty else {
            return false
        }
        if raw == "*" { return true }
        let normalizedTarget = etag.hasPrefix("W/") ? String(etag.dropFirst(2)) : etag
        for token in raw.split(separator: ",") {
            var candidate = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasPrefix("W/") {
                candidate = String(candidate.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if candidate == normalizedTarget {
                return true
            }
        }
        return false
    }

    private static let htmlContentSecurityPolicy =
        "default-src 'self' https://*.apple.com https://*.mzstatic.com data: blob:; " +
        "script-src 'self' https://js-cdn.music.apple.com blob:; " +
        "worker-src 'self' blob:; " +
        "style-src 'self' 'unsafe-inline'; " +
        "img-src 'self' https://*.mzstatic.com https://*.apple.com data: blob:; " +
        "media-src 'self' https://*.mzstatic.com https://*.apple.com blob: data:; " +
        "connect-src 'self' ws: wss: https://*.apple.com https://*.mzstatic.com; " +
        "object-src 'none'; base-uri 'self'; frame-ancestors 'none'"

    private static let roomPCMWorkletJS: String = """
    class AmrRoomPcmCaptureProcessor extends AudioWorkletProcessor {
      constructor() {
        super();
        this._buf = new Float32Array(2048);
        this._writeIdx = 0;
      }
      process(inputs) {
        const input = inputs && inputs[0];
        if (!input || !input[0] || input[0].length === 0) {
          return true;
        }
        const ch0 = input[0];
        const ch1 = input.length > 1 && input[1] ? input[1] : null;
        const n = ch0.length;
        for (let i = 0; i < n; i++) {
          this._buf[this._writeIdx++] = ch1 ? 0.5 * (ch0[i] + ch1[i]) : ch0[i];
          if (this._writeIdx >= this._buf.length) {
            const copy = this._buf.slice(0);
            this.port.postMessage(copy, [copy.buffer]);
            this._writeIdx = 0;
          }
        }
        return true;
      }
    }
    registerProcessor('amr-room-pcm-capture', AmrRoomPcmCaptureProcessor);
    """

    internal static func gzipCompress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        let maxOut = Int(deflateBound(&stream, uLong(data.count)))
        var compressed = Data(count: maxOut)
        let rc: Int32 = data.withUnsafeBytes { srcRaw in
            compressed.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.bindMemory(to: Bytef.self).baseAddress,
                      let dstBase = dstRaw.bindMemory(to: Bytef.self).baseAddress else {
                    return Z_MEM_ERROR
                }
                stream.next_in = UnsafeMutablePointer(mutating: srcBase)
                stream.avail_in = uInt(data.count)
                stream.next_out = dstBase
                stream.avail_out = uInt(maxOut)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard rc == Z_STREAM_END else { return nil }
        compressed.count = Int(stream.total_out)
        return compressed
    }

    internal func candidateWebDirectories() -> [URL] {
        let currentDir = FileManager.default.currentDirectoryPath
        var baseWebDirs: [URL] = []
        if let resourcePath = Bundle.main.resourcePath {
            baseWebDirs.append(URL(fileURLWithPath: resourcePath).appendingPathComponent("Web"))
        }
        baseWebDirs.append(URL(fileURLWithPath: currentDir).appendingPathComponent("AMRMac/Web"))
        baseWebDirs.append(URL(fileURLWithPath: currentDir).appendingPathComponent("Web"))
        baseWebDirs.append(URL(fileURLWithPath: currentDir).deletingLastPathComponent().appendingPathComponent("AMRMac/Web"))
        baseWebDirs.append(URL(fileURLWithPath: currentDir).deletingLastPathComponent().appendingPathComponent("Web"))
        baseWebDirs.append(Self.compileTimeSourceWebDirectory)
        return baseWebDirs
    }

    private func loadCachedWebTextAsset(
        filename: String,
        fallback: String
    ) -> (raw: Data, gzip: Data?, rawETag: String, gzipETag: String?) {
        var diskURL: URL? = nil
        var diskMtime: Date? = nil
        for baseWebURL in candidateWebDirectories() {
            let basePath = baseWebURL.standardizedFileURL.path
            let fileURL = baseWebURL.appendingPathComponent(filename).standardizedFileURL
            guard fileURL.path.hasPrefix(basePath + "/") else { continue }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let mtime = attrs[.modificationDate] as? Date {
                diskURL = fileURL
                diskMtime = mtime
                break
            }
        }

        Self.staticAssetCacheLock.lock()
        if let cached = Self.staticTextAssetCache[filename], cached.mtime == diskMtime {
            Self.staticAssetCacheLock.unlock()
            return (cached.raw, cached.gzip, cached.rawETag, cached.gzipETag)
        }
        Self.staticAssetCacheLock.unlock()

        let rawData: Data
        if let url = diskURL, let d = try? Data(contentsOf: url) {
            rawData = d
        } else {
            rawData = Data(fallback.utf8)
        }
        let gz = rawData.count >= 512 ? Self.gzipCompress(rawData) : nil
        let rTag = Self.computeETag(for: rawData)
        let gTag = gz != nil ? Self.computeETag(for: rawData, variant: "gzip") : nil

        Self.staticAssetCacheLock.lock()
        Self.staticTextAssetCache[filename] = (mtime: diskMtime, raw: rawData, gzip: gz, rawETag: rTag, gzipETag: gTag)
        Self.staticAssetCacheLock.unlock()
        return (rawData, gz, rTag, gTag)
    }

    private func clientAcceptsGzip(_ headerString: String) -> Bool {
        guard let enc = extractHeader(named: "accept-encoding", from: headerString)?.lowercased() else {
            return false
        }
        return enc.contains("gzip")
    }

    // MARK: - HTTP Request Router

    func handleHTTPRequest(headerString: String, bodyData: Data, connection: NWConnection) {
        let firstLine = headerString.components(separatedBy: "\r\n").first ?? headerString.components(separatedBy: "\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendHTTPResponse(status: "400 Bad Request", contentType: "text/plain", body: Data("Bad Request".utf8), connection: connection)
            return
        }
        let method = String(parts[0]).uppercased()
        let fullPath = String(parts[1])
        let path = fullPath.components(separatedBy: "?").first ?? fullPath

        if method == "HEAD" {
            clientLock.lock()
            headRequestConnections.insert(ObjectIdentifier(connection))
            clientLock.unlock()
        }

        let hostHeader = extractHeader(named: "host", from: headerString)
        guard isValidHostHeader(hostHeader) else {
            NSLog("[HTTP] ❌ Rejected HTTP request with disallowed Host header: %@", hostHeader ?? "<missing>")
            sendForbiddenWithoutCORS(connection: connection)
            return
        }

        if let origin = extractHeader(named: "origin", from: headerString), !origin.isEmpty {
            if !isAllowedOrigin(origin, hostHeader: hostHeader) {
                NSLog("[HTTP] ❌ Rejected HTTP request from untrusted Origin: %@", origin)
                sendForbiddenWithoutCORS(connection: connection)
                return
            }
        }

        if method == "OPTIONS" {
            sendCORSPreflight(connection: connection)
            return
        }

        if method == "GET" || method == "HEAD" {
            handleGETOrHEADRequest(method: method, path: path, fullPath: fullPath, headerString: headerString, bodyData: bodyData, connection: connection)
        } else if method == "POST" && (path == "/api/duck" || path == "/api/unduck") {
            handlePOSTDuckingRequest(path: path, fullPath: fullPath, headerString: headerString, bodyData: bodyData, connection: connection)
        } else if method == "POST" && path == "/api/room-measurement/analyze" {
            handleRoomMeasurementAnalyzeHTTP(fullPath: fullPath, headerString: headerString, bodyData: bodyData, connection: connection)
        } else if method == "POST" && path == "/api/room-measurement/pcm" {
            handleRoomMeasurementRawPCMHTTP(fullPath: fullPath, headerString: headerString, bodyData: bodyData, connection: connection)
        } else if method == "POST" && path == "/api/media" {
            guard isHTTPRequestAuthorized(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection) else {
                sendHTTPResponse(status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"status\":\"error\",\"error\":\"Device not authorized\"}".utf8), connection: connection)
                return
            }
            Task {
                await handleMediaAPI(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)
            }
        } else {
            sendHTTPResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), connection: connection)
        }
    }

    private func handleGETOrHEADRequest(
        method: String,
        path: String,
        fullPath: String,
        headerString: String,
        bodyData: Data,
        connection: NWConnection
    ) {
        let acceptsGzip = clientAcceptsGzip(headerString)
        let ifNoneMatch = extractHeader(named: "If-None-Match", from: headerString)
        switch path {
        case "/", "/index.html":
            let asset = loadCachedWebTextAsset(filename: "index.html", fallback: WebUIContent.fallbackDiagnosticHTML)
            let useGzip = acceptsGzip && asset.gzip != nil
            let etag = (useGzip ? asset.gzipETag : nil) ?? asset.rawETag
            if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                sendNotModified(etag: etag, cacheSeconds: 0, varyGzip: true, referrerPolicy: "strict-origin-when-cross-origin", connection: connection)
                return
            }
            let body = (useGzip ? asset.gzip : nil) ?? asset.raw
            sendHTTPResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: body, connection: connection, cacheSeconds: 0, contentEncoding: useGzip ? "gzip" : nil, etag: etag)

        case "/style.css":
            let asset = loadCachedWebTextAsset(filename: "style.css", fallback: "")
            let useGzip = acceptsGzip && asset.gzip != nil
            let etag = (useGzip ? asset.gzipETag : nil) ?? asset.rawETag
            if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                sendNotModified(etag: etag, cacheSeconds: 0, varyGzip: true, connection: connection)
                return
            }
            let body = (useGzip ? asset.gzip : nil) ?? asset.raw
            sendHTTPResponse(status: "200 OK", contentType: "text/css; charset=utf-8", body: body, connection: connection, cacheSeconds: 0, contentEncoding: useGzip ? "gzip" : nil, etag: etag)

        case "/app.js":
            let asset = loadCachedWebTextAsset(filename: "app.js", fallback: "")
            let useGzip = acceptsGzip && asset.gzip != nil
            let etag = (useGzip ? asset.gzipETag : nil) ?? asset.rawETag
            if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                sendNotModified(etag: etag, cacheSeconds: 0, varyGzip: true, connection: connection)
                return
            }
            let body = (useGzip ? asset.gzip : nil) ?? asset.raw
            sendHTTPResponse(status: "200 OK", contentType: "application/javascript; charset=utf-8", body: body, connection: connection, cacheSeconds: 0, contentEncoding: useGzip ? "gzip" : nil, etag: etag)

        case "/manifest.json":
            let asset = loadCachedWebTextAsset(filename: "manifest.json", fallback: WebUIContent.manifestJSON)
            if Self.matchesIfNoneMatch(ifNoneMatch, etag: asset.rawETag) {
                sendNotModified(etag: asset.rawETag, cacheSeconds: 0, varyGzip: false, connection: connection)
                return
            }
            sendHTTPResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: asset.raw, connection: connection, cacheSeconds: 0, etag: asset.rawETag)

        case "/sw.js":
            let asset = loadCachedWebTextAsset(filename: "sw.js", fallback: WebUIContent.swJS)
            let useGzip = acceptsGzip && asset.gzip != nil
            let etag = (useGzip ? asset.gzipETag : nil) ?? asset.rawETag
            if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                sendNotModified(etag: etag, cacheSeconds: 0, varyGzip: true, connection: connection)
                return
            }
            let body = (useGzip ? asset.gzip : nil) ?? asset.raw
            sendHTTPResponse(status: "200 OK", contentType: "application/javascript; charset=utf-8", body: body, connection: connection, cacheSeconds: 0, contentEncoding: useGzip ? "gzip" : nil, etag: etag)

        case "/room-pcm-worklet.js":
            let body = Data(Self.roomPCMWorkletJS.utf8)
            let etag = Self.computeETag(for: body)
            if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                sendNotModified(etag: etag, cacheSeconds: 3600, varyGzip: false, connection: connection)
                return
            }
            sendHTTPResponse(status: "200 OK", contentType: "application/javascript; charset=utf-8", body: body, connection: connection, cacheSeconds: 3600, etag: etag)

        case "/apple-touch-icon.svg":
            let content = loadWebAsset(filename: "apple-touch-icon.svg") ?? WebUIContent.appleTouchIconSVG
            let body = Data(content.utf8)
            let etag = Self.computeETag(for: body)
            if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                sendNotModified(etag: etag, cacheSeconds: 86400, varyGzip: false, connection: connection)
                return
            }
            sendHTTPResponse(status: "200 OK", contentType: "image/svg+xml; charset=utf-8", body: body, connection: connection, cacheSeconds: 86400, etag: etag)

        case "/apple-touch-icon.png", "/apple-touch-icon-180.png", "/apple-touch-icon-192.png", "/apple-touch-icon-512.png", "/apple-touch-icon-precomposed.png":
            let filename = String(path.dropFirst())
            let lookupName = filename == "apple-touch-icon-precomposed.png" ? "apple-touch-icon.png" : filename
            if let data = loadWebBinaryAsset(subpath: lookupName) {
                let etag = Self.computeETag(for: data)
                if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                    sendNotModified(etag: etag, cacheSeconds: 86400 * 7, varyGzip: false, connection: connection)
                    return
                }
                sendHTTPResponse(status: "200 OK", contentType: "image/png", body: data, connection: connection, cacheSeconds: 86400 * 7, etag: etag)
            } else {
                let svg = loadWebAsset(filename: "apple-touch-icon.svg") ?? WebUIContent.appleTouchIconSVG
                sendHTTPResponse(status: "200 OK", contentType: "image/svg+xml; charset=utf-8", body: Data(svg.utf8), connection: connection)
            }

        case "/favicon.ico":
            if let data = loadWebBinaryAsset(subpath: "apple-touch-icon-180.png") ?? loadWebBinaryAsset(subpath: "apple-touch-icon.png") {
                let etag = Self.computeETag(for: data)
                if Self.matchesIfNoneMatch(ifNoneMatch, etag: etag) {
                    sendNotModified(etag: etag, cacheSeconds: 86400 * 7, varyGzip: false, connection: connection)
                    return
                }
                sendHTTPResponse(status: "200 OK", contentType: "image/png", body: data, connection: connection, cacheSeconds: 86400 * 7, etag: etag)
            } else {
                sendHTTPResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), connection: connection)
            }

        case let p where p.hasPrefix("/assets/"):
            handleStaticBinaryAssetHTTP(path: p, headerString: headerString, connection: connection)

        case "/stream/live.wav", "/stream/live", "/stream/live.pcm":
            guard isHTTPRequestAuthorized(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)
                    || isAllowedDLNAStreamRequest(connection: connection, fullPath: fullPath) else {
                sendHTTPResponse(status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"status\":\"error\",\"error\":\"Device not authorized\"}".utf8), connection: connection)
                return
            }
            let isRawPCM = (path == "/stream/live.pcm")
            if method == "HEAD" {
                _ = consumeHeadRequestFlag(for: connection)
                let fmt = AudioProcessTapService.shared.currentFormatSync()
                let headMime = isRawPCM ? "audio/L\(fmt.bitDepth);rate=\(fmt.sampleRate);channels=2" : "audio/wav"
                let headResp = "HTTP/1.1 200 OK\r\nContent-Type: \(headMime)\r\ntransferMode.dlna.org: Streaming\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nAccept-Ranges: none\r\nCache-Control: no-cache, no-store\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(headResp.utf8), completion: .contentProcessed({ [weak self, weak connection] _ in
                    if let c = connection {
                        self?.untrackTCPConnection(c)
                        c.cancel()
                    }
                }))
                return
            }
            handleLiveAudioStream(connection: connection, headerString: headerString, fullPath: fullPath, rawLPCM: isRawPCM)

        case "/stream/live.dff", "/stream/live.dsf", "/stream/live-dsp.wav":
            guard isHTTPRequestAuthorized(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)
                    || isAllowedDLNAStreamRequest(connection: connection, fullPath: fullPath) else {
                sendHTTPResponse(status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"status\":\"error\",\"error\":\"Device not authorized\"}".utf8), connection: connection)
                return
            }
            let headMime = Self.resolveValidatedNetworkDSPMime(
                path: path,
                requestedMime: extractQueryParameter(named: "mime", from: fullPath),
                userAgent: extractHeader(named: "user-agent", from: headerString)
            )
            if method == "HEAD" {
                _ = consumeHeadRequestFlag(for: connection)
                let headResp = "HTTP/1.1 200 OK\r\nContent-Type: \(headMime)\r\ntransferMode.dlna.org: Streaming\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nAccept-Ranges: none\r\nCache-Control: no-cache, no-store\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(headResp.utf8), completion: .contentProcessed({ [weak self, weak connection] _ in
                    if let c = connection {
                        self?.untrackTCPConnection(c)
                        c.cancel()
                    }
                }))
                return
            }
            handleLiveNetworkDSPStream(connection: connection, headerString: headerString, fullPath: fullPath, path: path)

        case let p where p == "/api/artwork" || p == "/api/artwork.jpg" || p == "/artwork.jpg" || p.hasPrefix("/api/artwork.jpg?") || p.hasPrefix("/api/artwork?"):
            handleCurrentArtworkHTTP(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)

        case let p where p.hasPrefix("/api/artwork/search"):
            handleSearchArtworkHTTP(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)

        case let p where p.hasPrefix("/api/artwork/track"):
            handleTrackArtworkHTTP(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)

        case let p where p.hasPrefix("/api/artwork/playlist"):
            handlePlaylistArtworkHTTP(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)

        case let p where p.hasPrefix("/api/artwork/motion.mp4"):
            handleMotionArtworkHTTP(method: method, headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection)

        case "/api/status":
            guard isHTTPRequestAuthorized(headerString: headerString, fullPath: fullPath, bodyData: bodyData, connection: connection) else {
                sendHTTPResponse(status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"status\":\"error\",\"error\":\"Device not authorized\"}".utf8), connection: connection)
                return
            }
            let status = MusicBridge.shared.getPlayerStatus()
            if let data = try? JSONEncoder().encode(status) {
                sendHTTPResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: data, connection: connection)
            } else {
                sendHTTPResponse(status: "500 Internal Server Error", contentType: "text/plain", body: Data("{}".utf8), connection: connection)
            }

        case let p where p == "/api/duck" || p == "/api/unduck" || p.hasPrefix("/api/duck?"):
            guard method == "GET" else {
                sendMethodNotAllowed(allowed: "POST", connection: connection)
                return
            }
            guard isDuckingGETRequestAuthorized(headerString: headerString, fullPath: fullPath, connection: connection) else {
                sendHTTPResponse(status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"status\":\"error\",\"error\":\"POST or explicit API/device header required\"}".utf8), connection: connection)
                return
            }
            if p == "/api/unduck" {
                let res = MusicBridge.shared.deactivateDucking()
                broadcastStatus(includeQueue: false)
                let respObj: [String: Any] = [
                    "status": "ok",
                    "is_ducked": false,
                    "restored_volume": res.restoredVolume,
                    "volume": res.restoredVolume
                ]
                let data = (try? JSONSerialization.data(withJSONObject: respObj)) ?? Data("{}".utf8)
                sendHTTPResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: data, connection: connection)
            } else {
                var reduction = 80.0
                var timeout: Double? = nil
                if let components = URLComponents(string: fullPath) {
                    if let redStr = components.queryItems?.first(where: { $0.name == "reduction" || $0.name == "percent" })?.value, let val = Double(redStr) {
                        reduction = val
                    }
                    if let toStr = components.queryItems?.first(where: { $0.name == "timeout" || $0.name == "duration" })?.value, let val = Double(toStr) {
                        timeout = val
                    }
                }
                let res = MusicBridge.shared.activateDucking(reductionPercent: reduction, timeout: timeout)
                broadcastStatus(includeQueue: false)
                let respObj: [String: Any] = [
                    "status": "ok",
                    "is_ducked": true,
                    "original_volume": res.originalVolume,
                    "ducked_volume": res.duckedVolume,
                    "volume": res.duckedVolume
                ]
                let data = (try? JSONSerialization.data(withJSONObject: respObj)) ?? Data("{}".utf8)
                sendHTTPResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: data, connection: connection)
            }

        case "/api/booklet/info", "/api/booklet/page", "/api/booklet/pdf":
            handleBookletHTTP(path: path, fullPath: fullPath, headerString: headerString, bodyData: bodyData, connection: connection)

        default:
            sendHTTPResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), connection: connection)
        }
    }

    private func handleStaticBinaryAssetHTTP(path p: String, headerString: String, connection: NWConnection) {
        let sub = String(p.dropFirst("/assets/".count))
        var assetData = loadWebBinaryAsset(subpath: "assets/\(sub)")
        var cType: String
        if sub.hasSuffix(".m4a") || sub.hasSuffix(".mp4") {
            cType = "audio/mp4"
        } else if sub.hasSuffix(".wav") {
            cType = "audio/wav"
        } else if sub.hasSuffix(".mp3") {
            cType = "audio/mpeg"
        } else if sub.hasSuffix(".png") {
            cType = "image/png"
        } else if sub.hasSuffix(".jpg") || sub.hasSuffix(".jpeg") {
            cType = "image/jpeg"
        } else if sub.hasSuffix(".svg") {
            cType = "image/svg+xml"
        } else {
            cType = "application/octet-stream"
        }
        if (assetData == nil || assetData?.isEmpty == true) && (p == "/assets/silence.wav" || p == "/assets/silence.m4a") {
            let pcmBytes = 44100 * 2 * 3
            var wav = makeWAVHeader(sampleRate: 44100, bitDepth: 16, channels: 1, dataSize: pcmBytes)
            wav.append(Data(count: pcmBytes))
            assetData = wav
            cType = "audio/wav"
        }
        guard let data = assetData else {
            sendHTTPResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), connection: connection)
            return
        }
        let etag = Self.computeETag(for: data)
        if extractHeader(named: "Range", from: headerString) == nil,
           Self.matchesIfNoneMatch(extractHeader(named: "If-None-Match", from: headerString), etag: etag) {
            sendNotModified(etag: etag, cacheSeconds: 86400 * 7, varyGzip: false, connection: connection)
            return
        }
        serveByteRangeOrFullHTTP(data: data, contentType: cType, headerString: headerString, connection: connection, cacheSeconds: 86400 * 7, etag: etag)
    }

    internal func serveByteRangeOrFullHTTP(
        data: Data,
        contentType: String,
        headerString: String,
        connection: NWConnection,
        cacheSeconds: Int,
        etag: String? = nil
    ) {
        if let rangeHeader = extractHeader(named: "Range", from: headerString),
           rangeHeader.hasPrefix("bytes=") {
            switch Self.parseHTTPByteRange(rangeHeader: rangeHeader, totalLength: data.count) {
            case .satisfiable(let start, let end):
                let chunk = data.subdata(in: start..<(end + 1))
                sendPartialHTTPResponse(
                    contentType: contentType,
                    rangeStart: start,
                    rangeEnd: end,
                    totalLength: data.count,
                    body: chunk,
                    connection: connection,
                    cacheSeconds: cacheSeconds,
                    etag: etag
                )
                return
            case .notSatisfiable:
                sendRangeNotSatisfiable(totalLength: data.count, connection: connection)
                return
            case .none:
                break
            }
        }
        sendHTTPResponse(status: "200 OK", contentType: contentType, body: data, connection: connection, cacheSeconds: cacheSeconds, etag: etag)
    }

    internal enum ParsedHTTPByteRange: Equatable {
        case none
        case satisfiable(start: Int, end: Int)
        case notSatisfiable
    }

    internal static func parseHTTPByteRange(rangeHeader: String?, totalLength: Int) -> ParsedHTTPByteRange {
        guard let raw = rangeHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased().hasPrefix("bytes=") else {
            return .none
        }
        let spec = String(raw.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        let firstRange = spec.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? spec
        let parts = firstRange.components(separatedBy: "-")
        guard parts.count >= 2 else { return .none }

        let startStr = parts[0].trimmingCharacters(in: .whitespaces)
        let endStr = parts[1].trimmingCharacters(in: .whitespaces)
        guard totalLength > 0 else { return .notSatisfiable }

        let start: Int
        let end: Int
        if startStr.isEmpty {
            guard let suffix = Int(endStr), suffix > 0 else {
                return .notSatisfiable
            }
            start = max(0, totalLength - suffix)
            end = totalLength - 1
        } else {
            guard let parsedStart = Int(startStr), parsedStart >= 0, parsedStart < totalLength else {
                return .notSatisfiable
            }
            start = parsedStart
            if endStr.isEmpty {
                end = totalLength - 1
            } else if let parsedEnd = Int(endStr), parsedEnd >= start {
                end = min(parsedEnd, totalLength - 1)
            } else {
                return .notSatisfiable
            }
        }
        return (start <= end && start < totalLength) ? .satisfiable(start: start, end: end) : .notSatisfiable
    }

    // MARK: - HTTP Response Writers

    internal func consumeHeadRequestFlag(for connection: NWConnection) -> Bool {
        clientLock.lock()
        defer { clientLock.unlock() }
        return headRequestConnections.remove(ObjectIdentifier(connection)) != nil
    }

    internal func sendForbiddenWithoutCORS(connection: NWConnection) {
        let isHead = consumeHeadRequestFlag(for: connection)
        let body = Data("{\"status\":\"error\",\"error\":\"Forbidden\"}".utf8)
        let header = "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var respData = Data(header.utf8)
        if !isHead {
            respData.append(body)
        }
        connection.send(content: respData, completion: .contentProcessed({ [weak self, weak connection] _ in
            if let c = connection {
                self?.untrackTCPConnection(c)
                c.cancel()
            }
        }))
    }

    internal func sendMethodNotAllowed(allowed: String, connection: NWConnection) {
        _ = consumeHeadRequestFlag(for: connection)
        let header = "HTTP/1.1 405 Method Not Allowed\r\nAllow: \(allowed)\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed({ [weak self, weak connection] _ in
            if let c = connection {
                self?.untrackTCPConnection(c)
                c.cancel()
            }
        }))
    }

    internal func sendRangeNotSatisfiable(totalLength: Int, connection: NWConnection) {
        _ = consumeHeadRequestFlag(for: connection)
        let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalLength)\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed({ [weak self, weak connection] _ in
            if let c = connection {
                self?.untrackTCPConnection(c)
                c.cancel()
            }
        }))
    }

    internal func sendNotModified(
        etag: String,
        cacheSeconds: Int,
        varyGzip: Bool,
        referrerPolicy: String = "no-referrer",
        connection: NWConnection
    ) {
        _ = consumeHeadRequestFlag(for: connection)
        let keepAlive = isKeepAliveEnabled(for: connection)
        var header = "HTTP/1.1 304 Not Modified\r\n" +
            "ETag: \(etag)\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: \(referrerPolicy)\r\n"
        if varyGzip {
            header += "Vary: Accept-Encoding\r\n"
        }
        if cacheSeconds > 0 {
            header += "Cache-Control: public, max-age=\(cacheSeconds)\r\n"
        } else {
            header += "Cache-Control: no-cache\r\n"
        }
        if keepAlive {
            header += "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=200\r\n\r\n"
        } else {
            header += "Connection: close\r\n\r\n"
        }
        connection.send(content: Data(header.utf8), completion: .contentProcessed({ [weak self, weak connection] error in
            if let c = connection {
                self?.finishHTTPResponseCycle(connection: c, forceClose: error != nil || !keepAlive)
            }
        }))
    }

    internal func sendHTTPResponse(
        status: String,
        contentType: String,
        body: Data,
        connection: NWConnection,
        cacheSeconds: Int = 0,
        setCookie: String? = nil,
        headOnly: Bool = false,
        contentEncoding: String? = nil,
        etag: String? = nil
    ) {
        let isHead = headOnly || consumeHeadRequestFlag(for: connection)
        let statusForceClose = status.hasPrefix("400") || status.hasPrefix("403") || status.hasPrefix("413")
        let keepAlive = !statusForceClose && isKeepAliveEnabled(for: connection)
        let isHtmlDoc = contentType.lowercased().contains("text/html")
        // MusicKit.js v3 requires `document.referrer` origin on `https://authorize.music.apple.com/woa`
        // to establish its postMessage / redirect channel; `strict-origin-when-cross-origin` sends ONLY
        // the origin (`http://<host>:<port>/`) without leaking path or `?invite=` query parameters.
        let referrerPolicy = isHtmlDoc ? "strict-origin-when-cross-origin" : "no-referrer"
        var header = "HTTP/1.1 \(status)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: \(referrerPolicy)\r\n" +
            "Accept-Ranges: bytes\r\n" +
            "Access-Control-Allow-Methods: GET, POST, OPTIONS, HEAD\r\n" +
            "Access-Control-Allow-Headers: Range, Content-Type, X-AMR-Device-ID, X-AMR-Device-Secret, X-AMR-API-Token, Authorization\r\n"
        if keepAlive {
            header += "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=200\r\n"
        } else {
            header += "Connection: close\r\n"
        }
        if isHtmlDoc {
            header += "Content-Security-Policy: \(Self.htmlContentSecurityPolicy)\r\n"
        }
        if let etag = etag, !etag.isEmpty {
            header += "ETag: \(etag)\r\n"
        }
        if let enc = contentEncoding, !enc.isEmpty {
            header += "Content-Encoding: \(enc)\r\nVary: Accept-Encoding\r\n"
        }
        if let cookie = setCookie, !cookie.isEmpty {
            header += "Set-Cookie: \(cookie)\r\n"
        }
        if cacheSeconds > 0 {
            header += "Cache-Control: public, max-age=\(cacheSeconds)\r\n"
        } else {
            header += "Cache-Control: no-cache\r\n"
        }
        header += "\r\n"
        var respData = Data(header.utf8)
        if !isHead {
            respData.append(body)
        }
        connection.send(content: respData, completion: .contentProcessed({ [weak self, weak connection] error in
            if let c = connection {
                self?.finishHTTPResponseCycle(connection: c, forceClose: error != nil || !keepAlive)
            }
        }))
    }

    internal func sendPartialHTTPResponse(
        contentType: String,
        rangeStart: Int,
        rangeEnd: Int,
        totalLength: Int,
        body: Data,
        connection: NWConnection,
        cacheSeconds: Int = 2592000,
        etag: String? = nil
    ) {
        let isHead = consumeHeadRequestFlag(for: connection)
        let keepAlive = isKeepAliveEnabled(for: connection)
        var header = "HTTP/1.1 206 Partial Content\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Range: bytes \(rangeStart)-\(rangeEnd)/\(totalLength)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
            "Accept-Ranges: bytes\r\n" +
            "Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n" +
            "Access-Control-Allow-Headers: Range, Content-Type, X-AMR-Device-ID, X-AMR-Device-Secret, X-AMR-API-Token, Authorization\r\n"
        if let etag = etag, !etag.isEmpty {
            header += "ETag: \(etag)\r\n"
        }
        if cacheSeconds > 0 {
            header += "Cache-Control: public, max-age=\(cacheSeconds)\r\n"
        } else {
            header += "Cache-Control: no-cache\r\n"
        }
        if keepAlive {
            header += "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=200\r\n\r\n"
        } else {
            header += "Connection: close\r\n\r\n"
        }
        var respData = Data(header.utf8)
        if !isHead {
            respData.append(body)
        }
        connection.send(content: respData, completion: .contentProcessed({ [weak self, weak connection] error in
            if let c = connection {
                self?.finishHTTPResponseCycle(connection: c, forceClose: error != nil || !keepAlive)
            }
        }))
    }

    internal func sendDefaultArtwork(connection: NWConnection) {
        if let pngData = loadWebBinaryAsset(subpath: "apple-touch-icon-512.png") ?? loadWebBinaryAsset(subpath: "apple-touch-icon.png") {
            sendHTTPResponse(status: "200 OK", contentType: "image/png", body: pngData, connection: connection, cacheSeconds: 0)
        } else {
            let fallback = loadWebAsset(filename: "apple-touch-icon.svg") ?? WebUIContent.appleTouchIconSVG
            sendHTTPResponse(status: "200 OK", contentType: "image/svg+xml; charset=utf-8", body: Data(fallback.utf8), connection: connection, cacheSeconds: 0)
        }
    }

    internal func sendCORSPreflight(connection: NWConnection) {
        _ = consumeHeadRequestFlag(for: connection)
        let keepAlive = isKeepAliveEnabled(for: connection)
        let connHdr = keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=200\r\n" : "Connection: close\r\n"
        let header = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS, HEAD\r\nAccess-Control-Allow-Headers: Range, Content-Type, X-AMR-Device-ID, X-AMR-Device-Secret, X-AMR-API-Token, Authorization\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\n\(connHdr)\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed({ [weak self, weak connection] error in
            if let c = connection {
                self?.finishHTTPResponseCycle(connection: c, forceClose: error != nil || !keepAlive)
            }
        }))
    }

    internal func sendRedirect(location: String, connection: NWConnection, cacheSeconds: Int = 0) {
        _ = consumeHeadRequestFlag(for: connection)
        let keepAlive = isKeepAliveEnabled(for: connection)
        let safeLocation = location.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        var header = "HTTP/1.1 302 Found\r\nLocation: \(safeLocation)\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\n"
        header += keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=200\r\n" : "Connection: close\r\n"
        if cacheSeconds > 0 {
            header += "Cache-Control: public, max-age=\(cacheSeconds)\r\n"
        } else {
            header += "Cache-Control: no-cache, no-store, must-revalidate\r\n"
        }
        header += "\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed({ [weak self, weak connection] error in
            if let c = connection {
                self?.finishHTTPResponseCycle(connection: c, forceClose: error != nil || !keepAlive)
            }
        }))
    }

    internal func loadDiskOnlyWebAsset(filename: String) -> String? {
        guard !filename.isEmpty,
              !filename.contains(".."),
              !filename.hasPrefix("/"),
              !filename.hasPrefix("\\") else {
            return nil
        }

        for baseWebURL in candidateWebDirectories() {
            let basePath = baseWebURL.standardizedFileURL.path
            let resolvedURL = baseWebURL.appendingPathComponent(filename).standardizedFileURL
            guard resolvedURL.path.hasPrefix(basePath + "/") else { continue }
            if FileManager.default.fileExists(atPath: resolvedURL.path),
               let content = try? String(contentsOfFile: resolvedURL.path, encoding: .utf8) {
                return content
            }
        }
        return nil
    }

    internal func loadWebAsset(filename: String) -> String? {
        if let disk = loadDiskOnlyWebAsset(filename: filename) {
            return disk
        }
        switch filename {
        case "index.html": return WebUIContent.fallbackDiagnosticHTML
        case "manifest.json": return WebUIContent.manifestJSON
        case "sw.js": return WebUIContent.swJS
        case "apple-touch-icon.svg": return WebUIContent.appleTouchIconSVG
        default: return nil
        }
    }

    internal func loadWebBinaryAsset(subpath: String) -> Data? {
        guard !subpath.isEmpty,
              !subpath.contains(".."),
              !subpath.hasPrefix("/"),
              !subpath.hasPrefix("\\") else {
            return nil
        }

        for baseWebURL in candidateWebDirectories() {
            let basePath = baseWebURL.standardizedFileURL.path
            let resolvedURL = baseWebURL.appendingPathComponent(subpath).standardizedFileURL
            guard resolvedURL.path.hasPrefix(basePath + "/") else { continue }
            if FileManager.default.fileExists(atPath: resolvedURL.path),
               let data = try? Data(contentsOf: resolvedURL) {
                return data
            }
        }
        return nil
    }
}
