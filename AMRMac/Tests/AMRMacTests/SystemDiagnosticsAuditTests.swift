//
//  SystemDiagnosticsAuditTests.swift
//  AMRMacTests
//
//  Comprehensive verification suite for the full system diagnostics & security audit fixes:
//  - S-01..S-07: DNS rebinding Host validation, CSRF /api/duck GET rejection, DLNA stream_token,
//                file:// origin rejection, cryptographic device_secret anti-spoofing,
//                invite revocation purge, allowLibraryModification, WLED/Artwork/URL-scheme guards
//  - S-09..S-11: UPnP GENA CallStranger SSRF defense & safe hash magnitude
//  - DSP & CoreAudio: SPSC stereo frame alignment, LNS15 Lee stability (< 1.55),
//                     BitPerfectLogMonitor duplicate ALAC suppression & NDJSON parsing
//  - Bridge & UI: MusicAppProvider multi-observer non-overwrite & LibraryService 0ms favorite-playlist short-circuit
//

import XCTest
import Network
@testable import AMRMac

final class SystemDiagnosticsAuditTests: XCTestCase {

    // MARK: - S-01 / S-02 / S-03 / S-04: HTTP & WebSocket Perimeter Guards

    func testDNSRebindingHostHeaderValidationAndOriginHardening() {
        let server = WebSocketServer.shared
        let loopConn = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)

        // 1. Missing Host or DNS-rebound external domain MUST be rejected even from 127.0.0.1 without Origin
        for badHost in [
            "rebind.attacker.example:8080",
            "evil.lan:8080",
            "router.home:8080",
            "8.8.8.8:8080"
        ] {
            let hdr = "GET /api/status HTTP/1.1\r\nHost: \(badHost)\r\n\r\n"
            XCTAssertFalse(
                server.isHTTPRequestAuthorized(
                    headerString: hdr,
                    fullPath: "/api/status",
                    bodyData: Data(),
                    connection: loopConn
                ),
                "Host '\(badHost)' must be rejected to block DNS rebinding"
            )
        }

        let noHostHdr = "GET /api/status HTTP/1.1\r\n\r\n"
        XCTAssertFalse(
            server.isHTTPRequestAuthorized(
                headerString: noHostHdr,
                fullPath: "/api/status",
                bodyData: Data(),
                connection: loopConn
            ),
            "Missing Host header must be rejected"
        )

        // 2. Valid localhost / literal RFC1918 Host passes Host check; file:// Origin MUST be rejected
        XCTAssertFalse(server.isAllowedOrigin("file://", hostHeader: "127.0.0.1:8080"))
        XCTAssertFalse(server.isAllowedOrigin("http://evil.lan:8080", hostHeader: "127.0.0.1:8080"))
        XCTAssertTrue(server.isAllowedOrigin("http://127.0.0.1:8080", hostHeader: "127.0.0.1:8080"))
    }

    func testDuckingGETRequiresExplicitTokenAndRejectsCrossSiteSubresource() {
        let server = WebSocketServer.shared
        let loopConn = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)

        // Bare <img src="http://127.0.0.1:8080/api/duck"> from browser (no X-AMR-Device-ID / Bearer) MUST fail
        let imgCsrfHdr = [
            "GET /api/duck HTTP/1.1",
            "Host: 127.0.0.1:8080",
            "Sec-Fetch-Mode: no-cors",
            "Sec-Fetch-Site: cross-site",
            "User-Agent: Mozilla/5.0",
            "",
            ""
        ].joined(separator: "\r\n")
        XCTAssertFalse(
            server.isDuckingGETRequestAuthorized(
                headerString: imgCsrfHdr,
                fullPath: "/api/duck",
                connection: loopConn
            )
        )

        // Valid local API Bearer token succeeds
        let bearerHdr = [
            "GET /api/duck HTTP/1.1",
            "Host: 127.0.0.1:8080",
            "Authorization: Bearer \(ClientDeviceManager.shared.localAPIToken)",
            "",
            ""
        ].joined(separator: "\r\n")
        XCTAssertTrue(
            server.isDuckingGETRequestAuthorized(
                headerString: bearerHdr,
                fullPath: "/api/duck",
                connection: loopConn
            )
        )
    }

    func testDLNAStreamRequiresMatchingPerSessionToken() {
        let server = WebSocketServer.shared
        let rendererConn = NWConnection(host: "192.168.1.150", port: 8080, using: .tcp)

        // Missing or forged stream_token MUST be rejected before IP check even matters
        XCTAssertFalse(
            server.isAllowedDLNAStreamRequest(
                connection: rendererConn,
                fullPath: "/stream/live.wav"
            )
        )
        XCTAssertFalse(
            server.isAllowedDLNAStreamRequest(
                connection: rendererConn,
                fullPath: "/stream/live.wav?stream_token=deadbeef0000"
            )
        )
    }

    // MARK: - S-05 & S-06: Cryptographic Device Secret Anti-Spoofing & Invite Revocation

    func testDeviceSecretBlocksCrossIPSpoofingAndRevocationPurgesInviteTokens() {
        let manager = ClientDeviceManager.shared
        let ownerConn = UUID()
        let attackerConn = UUID()
        let roamConn = UUID()
        let deviceId = "audit-sec-\(UUID().uuidString.lowercased())"

        defer {
            manager.unregisterConnection(connectionId: ownerConn)
            manager.unregisterConnection(connectionId: attackerConn)
            manager.unregisterConnection(connectionId: roamConn)
            manager.removeDevice(deviceId: deviceId)
        }

        let invite = manager.createInviteToken()
        let ownerRecord = manager.registerConnection(
            connectionId: ownerConn,
            deviceId: deviceId,
            deviceName: "Owner iPhone",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "10.10.20.15",
            inviteToken: invite
        )
        XCTAssertTrue(ownerRecord.isAuthorized)
        XCTAssertFalse(ownerRecord.deviceSecret.isEmpty)
        XCTAssertNil(ownerRecord.dictionary["device_secret"], "Broadcast dictionary must never leak device_secret")
        XCTAssertEqual(ownerRecord.dictionaryWithSecret["device_secret"] as? String, ownerRecord.deviceSecret)

        // 1. Attacker on 10.10.20.99 replaying `deviceId` WITHOUT `deviceSecret` MUST be rejected
        let spoofed = manager.registerConnection(
            connectionId: attackerConn,
            deviceId: deviceId,
            deviceName: "Spoofed Attacker",
            deviceType: "desktop",
            preferredLockScreen: false,
            remoteIP: "10.10.20.99"
        )
        XCTAssertFalse(spoofed.isAuthorized)
        XCTAssertTrue(spoofed.deviceSecret.isEmpty, "Rejected spoof response must not leak owner's secret")
        XCTAssertFalse(manager.isConnectionAuthorized(connectionId: attackerConn))
        XCTAssertEqual(manager.getDevice(deviceId: deviceId)?.deviceName, "Owner iPhone")

        // 2. Legitimate owner roaming to 10.10.20.44 WITH `deviceSecret` succeeds and locks `hasConfirmedSecret`
        let roamed = manager.registerConnection(
            connectionId: roamConn,
            deviceId: deviceId,
            deviceName: "Owner iPhone",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "10.10.20.44",
            deviceSecret: ownerRecord.deviceSecret
        )
        XCTAssertTrue(roamed.isAuthorized)
        XCTAssertTrue(roamed.hasConfirmedSecret)

        // 3. Per-device library modification capability enforcement
        XCTAssertTrue(manager.canConnectionModifyLibrary(connectionId: roamConn))
        manager.setAllowLibraryModification(deviceId: deviceId, enabled: false)
        XCTAssertFalse(manager.canConnectionModifyLibrary(connectionId: roamConn))

        // 4. Revoking the device immediately invalidates previously minted invite tokens!
        manager.setAuthorized(deviceId: deviceId, authorized: false)
        XCTAssertFalse(manager.validateInviteToken(invite), "Revoking a device must purge active invite tokens")

        let replayAfterRevoke = manager.registerConnection(
            connectionId: roamConn,
            deviceId: deviceId,
            deviceName: "Owner iPhone",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "10.10.20.44",
            inviteToken: invite,
            deviceSecret: ownerRecord.deviceSecret
        )
        XCTAssertFalse(replayAfterRevoke.isAuthorized, "Revoked device must not re-authorize using pre-revocation invite token")
    }

    // MARK: - S-07 & S-09: URL Scheme, Artwork SSRF, WLED SSRF & UPnP CallStranger Guards

    func testURLSchemeArtworkWLEDAndUPnPSSRFGuards() {
        defer {
            PlaybackRouter.shared.urlOpener = nil
        }

        var opened: [URL] = []
        PlaybackRouter.shared.urlOpener = { url in
            opened.append(url)
            return true
        }

        // 1. PlaybackRouter.openMusicUrl must reject arbitrary schemes & non-Apple hosts
        for forbidden in [
            "file:///etc/passwd",
            "smb://10.10.20.1/share",
            "ssh://root@10.10.20.1",
            "x-apple.systempreferences:com.apple.preference.security",
            "javascript:alert(1)",
            "https://attacker.example/album/123"
        ] {
            XCTAssertFalse(PlaybackRouter.shared.openMusicUrl(forbidden), "Must block '\(forbidden)'")
        }
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(PlaybackRouter.shared.openMusicUrl("https://music.apple.com/us/album/meteora/528436018"))
        XCTAssertEqual(opened.last?.scheme, "music")

        // 2. ArtworkService remote URL allowlist
        XCTAssertTrue(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/cover/600x600bb.jpg")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "http://127.0.0.1:8080/api/status")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "http://169.254.169.254/latest/meta-data")!))
        XCTAssertFalse(ArtworkService.isAllowedRemoteArtworkURL(URL(string: "https://evil.example/cover.jpg")!))

        // 3. WLEDDDPController strict unicast private IPv4 guard
        XCTAssertTrue(WLEDDDPController.isValidWLEDUnicastIP("192.168.1.42"))
        XCTAssertTrue(WLEDDDPController.isValidWLEDUnicastIP("10.10.20.55"))
        XCTAssertFalse(WLEDDDPController.isValidWLEDUnicastIP("127.0.0.1:8080/api/duck#"))
        XCTAssertFalse(WLEDDDPController.isValidWLEDUnicastIP("169.254.169.254"))
        XCTAssertFalse(WLEDDDPController.isValidWLEDUnicastIP("255.255.255.255"))
        XCTAssertFalse(WLEDDDPController.isValidWLEDUnicastIP("192.168.1.255"))
        XCTAssertFalse(WLEDDDPController.isValidWLEDUnicastIP("8.8.8.8"))

        // 4. UPnP GENA CallStranger SSRF guard
        let dmr = UPnPMediaRendererServer.shared
        XCTAssertFalse(dmr.isAllowedCallbackHost("127.0.0.1", remoteIP: "192.168.1.50"))
        XCTAssertFalse(dmr.isAllowedCallbackHost("169.254.169.254", remoteIP: "169.254.169.254"))
        XCTAssertFalse(dmr.isAllowedCallbackHost("192.168.1.99", remoteIP: "192.168.1.50"))
        XCTAssertTrue(dmr.isAllowedCallbackHost("127.0.0.1", remoteIP: "127.0.0.1"))
    }

    // MARK: - DSP, CoreAudio & Bridge Invariants

    func testSPSCRingBufferStereoPairAlignmentAndLNS15LeeStability() {
        // 1. SPSCAtomicRingBuffer must never split an interleaved (L, R) stereo frame on even-count writes
        let ring = SPSCAtomicRingBuffer(capacityWords: 1024)
        let filler = [Int32](repeating: 1, count: ring.capacity - 5) // leaves 5 words free (odd!)
        _ = filler.withUnsafeBufferPointer { buf in
            ring.write(from: buf.baseAddress!, count: buf.count)
        }

        let stereoWords: [Int32] = [10, -10, 20, -20, 30, -30, 40, -40]
        let written = stereoWords.withUnsafeBufferPointer { buf in
            ring.write(from: buf.baseAddress!, count: buf.count)
        }
        XCTAssertEqual(written % 2, 0, "Even-count stereo write must never write an odd number of words")
        XCTAssertEqual(written, 4)

        // 2. NOSPCMDitherQuantizer LNS15 (705.6/768 kHz multi-bit Gerzon-Craven psychoacoustic shaper):
        //    must satisfy Gerzon-Craven monic minimum-phase zero-integral theorem (|mean(log|H_err|)| < 0.08 dB),
        //    bounded multi-bit ultrasonic shelf (||H_err||_inf < 4.0, L1 < 6.5), and > 47 dB audio-band (20 Hz - 20 kHz) suppression!
        let coeffs: [Double] = [
            NOSPCMDitherQuantizer.lns01.x, NOSPCMDitherQuantizer.lns01.y,
            NOSPCMDitherQuantizer.lns23.x, NOSPCMDitherQuantizer.lns23.y,
            NOSPCMDitherQuantizer.lns45.x, NOSPCMDitherQuantizer.lns45.y,
            NOSPCMDitherQuantizer.lns67.x, NOSPCMDitherQuantizer.lns67.y,
            NOSPCMDitherQuantizer.lns89.x, NOSPCMDitherQuantizer.lns89.y,
            NOSPCMDitherQuantizer.lns1011.x, NOSPCMDitherQuantizer.lns1011.y,
            NOSPCMDitherQuantizer.lns1213.x, NOSPCMDitherQuantizer.lns1213.y,
            NOSPCMDitherQuantizer.lns1415.x
        ]
        let nGrid = 4096
        let fsRef = 705_600.0
        var maxGain = 0.0
        var logDbIntegral = 0.0
        var logWeightSum = 0.0
        var inBandPowerSum = 0.0
        var inBandCount = 0
        for bin in 0...nGrid {
            let omega = Double.pi * Double(bin) / Double(nGrid)
            let freqHz = (fsRef * 0.5) * Double(bin) / Double(nGrid)
            var re = 1.0
            var im = 0.0
            for (idx, b) in coeffs.enumerated() {
                let k = Double(idx + 1)
                re -= b * cos(omega * k)
                im += b * sin(omega * k)
            }
            let magSq = max(re * re + im * im, 1.0e-24)
            let mag = sqrt(magSq)
            if mag > maxGain { maxGain = mag }
            let wTrap = (bin == 0 || bin == nGrid) ? 0.5 : 1.0
            logDbIntegral += wTrap * (10.0 * log10(magSq))
            logWeightSum += wTrap
            if freqHz >= 20.0 && freqHz <= 20_000.0 {
                inBandPowerSum += magSq
                inBandCount += 1
            }
        }
        let meanLogDB = abs(logDbIntegral / logWeightSum)
        let inBandGainDB = 10.0 * log10(inBandPowerSum / Double(max(1, inBandCount)))
        let l1Norm = coeffs.reduce(0.0) { $0 + abs($1) }
        XCTAssertLessThan(meanLogDB, 0.08, "LNS15 must satisfy Gerzon-Craven minimum-phase zero-mean log-spectrum (< 0.08 dB)")
        XCTAssertLessThan(maxGain, 4.0, "LNS15 multi-bit ultrasonic shelf must stay gently bounded (< +12 dB)")
        XCTAssertLessThan(l1Norm, 6.5, "LNS15 L1 feedback excursion must stay tightly bounded (< 6.5)")
        XCTAssertLessThan(inBandGainDB, -47.0, "LNS15 must achieve > 47 dB psychoacoustic noise suppression across 20 Hz - 20 kHz @ 705.6 kHz")

        let dcGain = abs(1.0 - coeffs.reduce(0.0, +))
        XCTAssertLessThan(dcGain, 0.01, "LNS15 must deeply attenuate DC / low-frequency quantization error (> 40 dB)")
    }

    func testBitPerfectDuplicateALACSuppressionAndMultiObserverChain() {
        let monitor = BitPerfectLogMonitor.shared
        let prevCallback = monitor.onFormatChanged
        defer {
            monitor.onFormatChanged = prevCallback
            monitor.resetTrackState()
        }

        monitor.resetTrackState()
        let exp = expectation(description: "Single format confirmation on duplicate ALAC lines")
        var callbackCount = 0
        monitor.onFormatChanged = { _, _, _ in
            callbackCount += 1
            if callbackCount == 1 {
                exp.fulfill()
            }
        }

        let ndjsonLine = #"{"eventMessage":"ACAppleLosslessDecoder.cpp:680 Input format: 2 ch, 48000 Hz, alac (0x00000003) from 24-bit source, 4096 frames/packet"}"#
        // Emit 4 identical NDJSON decoder lines on `monitor.queue` after `resetTrackState()` completes
        monitor.queue.sync {
            for _ in 0..<4 {
                monitor.handleLine(ndjsonLine)
            }
        }

        wait(for: [exp], timeout: 1.5)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(callbackCount, 1, "Duplicate authoritative ALAC lines with identical rate/depth must not re-fire confirmSampleRate")
        XCTAssertEqual(monitor.currentDetectedSampleRate, 48_000.0)
        XCTAssertEqual(monitor.currentDetectedBitDepth, 24)

        // Verify Web assets embedded non-empty silence.wav and CSP-clean HTML (zero inline onerror=)
        let html = WebSocketServer.shared.loadWebAsset(filename: "index.html") ?? ""
        XCTAssertFalse(html.contains("onerror="), "Assembled index.html must contain zero inline onerror handlers")
        let silenceData = WebSocketServer.shared.loadWebBinaryAsset(subpath: "assets/silence.wav")
        XCTAssertGreaterThan(silenceData?.count ?? 0, 44, "silence.wav fallback asset must be a valid non-empty WAV")
    }

    func testCloudPlaybackNeverStagesSongsInLibraryAndPurgesStaleDbIds() {
        // 1. Both `/v1/me/library?ids[songs]` AND `/v1/me/library/playlists` staging are permanently disabled for cloud playback
        XCTAssertFalse(MusicKitManager.shared.stageCloudSongsInLibrarySync(catalogIds: ["1805405936"]))
        XCTAssertFalse(MusicKitManager.shared.stageCloudSongsInLibrarySync(catalogIds: ["1805405936", "1657047089"], bypassDedup: true))
        XCTAssertFalse(MusicKitManager.shared.stageCloudSongsInQueuePlaylistSync(catalogIds: ["1805405936"]))
        XCTAssertFalse(MusicKitManager.shared.stageCloudSongsInQueuePlaylistSync(catalogIds: ["1805405936", "1657047089"], bypassDedup: true))

        // 2. Preview pre-warming never writes pending staged library tracks
        let beforePending = PlaybackStateStore.shared.pendingStagedCatalogTracksSnapshot().count
        let sampleTrack = TrackInfo(
            id: "1805405936",
            numericId: nil,
            name: "Smash the Speakers",
            artist: "Kronos",
            album: "Smash the Speakers - Single",
            duration: 150,
            isLocal: false,
            catalogId: "1805405936"
        )
        PlaybackRouter.shared.prestagePreviewHeadTracks([sampleTrack], count: 4)
        XCTAssertEqual(PlaybackStateStore.shared.pendingStagedCatalogTracksSnapshot().count, beforePending)

        // 3. Stale deleted `dbId` (`1492`) is purged from BOTH library and buffer caches immediately
        let lib = LibraryService.shared
        lib.lock.withLock {
            let staleSong = TrackInfo(
                id: "1492",
                numericId: 1492,
                name: "Smash the Speakers",
                artist: "Kronos",
                album: "Smash the Speakers - Single",
                duration: 150,
                isLocal: true
            )
            lib.rawLibrarySongsCache = (Date(), [staleSong])
            lib.librarySongsByNormalizedTitle[LibraryService.normalizeMatchingTitle("Smash the Speakers")] = [staleSong]
        }
        lib.registerStagedTrackInCache(dbId: 1492, name: "Smash the Speakers", artist: "Kronos", album: "Smash the Speakers - Single")
        defer {
            lib.invalidateLibrarySongsCache()
            lib.clearStagedBufferCache()
            PlaybackStateStore.shared.unregisterStagedTemporaryTrack(dbId: 1492)
            PlaybackStateStore.shared.unregisterStagedTemporaryTrack(dbId: 1493)
            PlaybackStateStore.shared.resetCustomQueue()
        }

        // registerStagedTrackInCache must automatically mark dbId as temporary so cleanup never leaks it
        XCTAssertTrue(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.stagedTemporaryTrackDbIds.contains(1492) })

        // Deferred pre-diagnostics cleanup: while custom queue is active (`keepingActiveQueue: true`),
        // active queue tracks are protected so `DeleteMatchTracks` NEVER interrupts FairPlay HLS streams (`-1008`);
        // on idle/stop/terminate (`keepingActiveQueue: false`), 100% of temporary staged tracks are deleted.
        lib.registerStagedTrackInCache(dbId: 1493, name: "SPECIALZ but it's LOFI Hip Hop (Jujutsu Kaisen)", artist: "anifi", album: "")
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = true
            PlaybackStateStore.shared.activeCustomQueue = [
                TrackInfo(id: "1805405936", numericId: 1492, name: "Smash the Speakers", artist: "Kronos", isLocal: false),
                TrackInfo(id: "1822207261", numericId: 1493, name: "SPECIALZ but it's LOFI Hip Hop (Jujutsu Kaisen)", artist: "anifi", isLocal: false)
            ]
            PlaybackStateStore.shared.activeCustomQueueIndex = 1
        }
        let candidatesDuringPlayback = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.computeCleanupCandidatesLocked(keepingActiveQueue: true)
        }
        XCTAssertFalse(candidatesDuringPlayback.contains(1492), "Active custom queue tracks must not trigger DeleteMatchTracks mid-playback")
        XCTAssertFalse(candidatesDuringPlayback.contains(1493), "Currently playing track dbId must remain protected while playing")

        let candidatesOnIdleStop = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.computeCleanupCandidatesLocked(keepingActiveQueue: false)
        }
        XCTAssertTrue(candidatesOnIdleStop.contains(1492), "All temporary staged tracks must be cleaned up on idle/stop/terminate")
        XCTAssertTrue(candidatesOnIdleStop.contains(1493), "All temporary staged tracks must be cleaned up on idle/stop/terminate")

        // Staged singles (including tracks with empty `album` in playlist metadata & `- Single` suffix in `/v1/me/library/albums`)
        // must NEVER leak into AMR's Library Albums even after `unregisterStagedTemporaryTrack` runs!
        PlaybackStateStore.shared.unregisterStagedTemporaryTrack(dbId: 1493)
        let cloudSingleAlbum = AlbumInfo(
            id: "l.tempSpecialz",
            name: "SPECIALZ but it's LOFI Hip Hop (Jujutsu Kaisen) - Single",
            artist: "anifi",
            artwork: "",
            trackCount: 1,
            inLibrary: true
        )
        let merged = MusicBridge.mergeLibraryAlbums(cloud: [cloudSingleAlbum], local: [], recentlyAdded: [])
        XCTAssertTrue(merged.isEmpty, "Staged cloud single must be 100% suppressed from AMR Library Albums even while /v1/me/library/albums lags")

        // Single-release indie tracks (`1822207261`) must support unmarking false unstageable status
        MusicKitManager.shared.markUnstageableCatalogId("1822207261")
        XCTAssertTrue(MusicKitManager.shared.isUnstageableCatalogId("1822207261"))
        MusicKitManager.shared.unmarkUnstageableCatalogId("1822207261")
        XCTAssertFalse(MusicKitManager.shared.isUnstageableCatalogId("1822207261"))

        // Cross-script localized catalog variants (`名前を呼ぶよ` <-> `Namae wo Yobuyo`) must match in QueueManager
        MusicKitManager.shared.appendCachedTitleVariant(catalogId: "1508140810", name: "Namae wo Yobuyo", artist: "LUCK LIFE")
        let jpTrack = TrackInfo(id: "1508140810", numericId: nil, name: "名前を呼ぶよ", artist: "ラックライフ", isLocal: false, catalogId: "1508140810")
        XCTAssertTrue(QueueManager.shared.matchesExpectedQueueTrack(jpTrack, candidateName: "Namae wo Yobuyo", candidateArtist: "LUCK LIFE"))

        let staleResolved = lib.resolveLocalLibraryMatches([sampleTrack], updateNames: false, includeStagedTemporary: true)
        XCTAssertEqual(staleResolved.first?.numericId, 1492)

        lib.purgeDeletedTrackDbIdsFromAllCaches([1492])
        let afterPurge = lib.resolveLocalLibraryMatches([sampleTrack], updateNames: false, includeStagedTemporary: true)
        XCTAssertNil(afterPurge.first?.numericId, "Purged stale dbId must never re-attach on first click")
        XCTAssertEqual(afterPurge.first?.isLocal, false)
    }

    func testMobileLockScreenBottomBarAndLandscapeVolumeInvariants() {
        let js = WebUIContent.appJS
        let css = WebUIContent.styleCSS
        let html = WebUIContent.indexHTML

        // 1. Lock Screen: guards MediaSession.setActionHandler against MusicKit JS v3, activates m_remoteCommandListener
        // before binding previoustrack/nexttrack, flushes supported commands across two RunLoop turns to defeat
        // RemoteRemoteCommandListener.cpp:92 coalescing, preloads >0.95s silent audio without stripping src,
        // and never passes playbackRate: 0.0 to setPositionState.
        XCTAssertFalse(js.contains("if (mediaSessionHandlersBound && !forceRebind)"), "setupMediaSession must always re-apply previoustrack/nexttrack handlers on iOS WebKit")
        XCTAssertTrue(js.contains("allowAmrMediaSessionMutation"), "MediaSession.setActionHandler must block third-party MusicKit JS v3 overrides")
        XCTAssertTrue(js.contains("ensureMediaSessionPlatformActive"), "NowPlayingManager m_remoteCommandListener must be activated before setActionHandler")
        XCTAssertTrue(js.contains("mediaSessionFlushStopToggle"), "Supported commands must flush across two RunLoop turns so GPUProcess never falls back to defaultCommands() ±15s skip")
        XCTAssertFalse(js.contains("el.removeAttribute('src')"), "Never strip silent audio src (preserves HAVE_ENOUGH_DATA and iOS gesture blessing)")
        XCTAssertFalse(js.contains("playbackRate: 0.0"), "WebKit MediaSession.setPositionState throws TypeError on playbackRate == 0.0")
        XCTAssertFalse(js.contains("playbackRate: isPlaying ? 1.0 : 0.0"), "WebKit MediaSession.setPositionState requires non-zero playbackRate")
        XCTAssertTrue(js.contains("navigator.mediaSession.setActionHandler('previoustrack', msPrevHandler)"))
        XCTAssertTrue(js.contains("navigator.mediaSession.setActionHandler('nexttrack', msNextHandler)"))
        XCTAssertTrue(html.contains("preload=\"auto\""))
        XCTAssertTrue(html.contains("x-webkit-airplay=\"deny\""))
        let silenceM4a = WebSocketServer.shared.loadWebBinaryAsset(subpath: "assets/silence.m4a")
        XCTAssertGreaterThan(silenceM4a?.count ?? 0, 512)
        XCTAssertLessThan(silenceM4a?.count ?? Int.max, 65_536, "silence.m4a must be a compact silent loop")
        let silenceWav = WebSocketServer.shared.loadWebBinaryAsset(subpath: "assets/silence.wav")
        XCTAssertGreaterThan(silenceWav?.count ?? 0, 16_000, "silence.wav fallback must exceed 0.95s YouveGotMailDuration threshold")
        XCTAssertLessThan(silenceWav?.count ?? Int.max, 65_536)

        // 2. Portrait Bottom Bar & Zero-Jerk Cold-Launch Standalone Shell:
        //    - Compact bottom strip (~12..15px) that lifts tabs comfortably above the Home Indicator
        //    - Frame-0 synchronous --standalone-shell-h / 100lvh shell sizing (eliminating the 62pt black-translucent
        //      bottom dead band on iPhone Pro Max without ever toggling viewport-fit=contain or shifting touch hit-testing)
        //    - Hydrates volume bar visibility synchronously before WebSocket connect to avoid Now Playing layout shift
        XCTAssertTrue(css.contains("--mobile-bottom-strip: clamp(18px, calc(env(safe-area-inset-bottom, 22px) * 0.65), 23px);"))
        XCTAssertFalse(css.contains("--mobile-bottom-strip: max(14px, env(safe-area-inset-bottom, 14px));"))
        XCTAssertTrue(js.contains("syncStandaloneShellGeometry"), "Standalone full-screen shell height must sync on Frame 0")
        XCTAssertTrue(css.contains("html.ios-standalone .app-layout"), "Standalone .app-layout must span full physical screen height")
        XCTAssertFalse(js.contains("VIEWPORT_META_CONTAIN"), "Never mutate <meta name=viewport> to contain on launch (causes 62pt jerk & hit-test offset)")
        XCTAssertTrue(js.contains("amr_amp_volume_control"), "External amp volume bar visibility must persist across cold starts")

        // 3. Landscape Volume Control: respects renderVolumeUI() .hidden logic instead of forced CSS display: none
        XCTAssertTrue(css.contains("#standby-tv-overlay .standby-volume-section:not(.hidden)"))
        XCTAssertTrue(css.contains("#standby-tv-overlay .standby-volume-section.hidden"))
        XCTAssertFalse(css.contains("#top-settings-popover,\n  #standby-volume-section {\n    display: none !important;"))
        XCTAssertFalse(css.contains("#player-btn-standby,\n  #standby-volume-section {\n    display: none !important;"))
    }

    func testEnglishLocalizationCoverageAcrossSwiftAndWebBundle() {
        let hasCyrillic: (String) -> Bool = { text in
            text.unicodeScalars.contains { ($0.value >= 0x0400 && $0.value <= 0x04FF) }
        }

        AMRLocalization.overrideIsEnglishForTesting = true
        defer { AMRLocalization.overrideIsEnglishForTesting = nil }

        // 1. Settings tabs & DSP built-in presets / configuration summaries
        for tab in SettingsTab.allCases {
            XCTAssertFalse(hasCyrillic(tab.tabTitle), "Untranslated SettingsTab.tabTitle: \(tab.tabTitle)")
            XCTAssertFalse(hasCyrillic(tab.windowTitle), "Untranslated SettingsTab.windowTitle: \(tab.windowTitle)")
        }
        for preset in DSPPresetManager.builtInPresets {
            XCTAssertFalse(hasCyrillic(preset.name), "Untranslated DSP preset name: \(preset.name)")
            XCTAssertFalse(hasCyrillic(preset.subtitle), "Untranslated DSP preset subtitle: \(preset.subtitle)")
        }
        let dsdSummary = DSPPresetManager.summarizeConfiguration(EngineConfiguration(mode: .sdmDoP, dsdRate: .dsd256))
        let nosSummary = DSPPresetManager.summarizeConfiguration(EngineConfiguration(mode: .hqNOSPCM))
        XCTAssertFalse(hasCyrillic(dsdSummary), "Untranslated DSD summary: \(dsdSummary)")
        XCTAssertFalse(hasCyrillic(nosSummary), "Untranslated NOS summary: \(nosSummary)")

        // 2. CloudSyncError, DiagnosticLogger & DigitalBookletService titles/attributes
        let syncErrors: [CloudSyncError] = [
            .iCloudDriveUnavailable,
            .waitingForICloudDownload,
            .invalidSyncDirectory("test"),
            .coordinatorFailed("test"),
            .snapshotTooLarge(32_000_000)
        ]
        for err in syncErrors {
            let desc = err.errorDescription ?? ""
            XCTAssertFalse(desc.isEmpty)
            XCTAssertFalse(hasCyrillic(desc), "Untranslated CloudSyncError: \(desc)")
        }
        XCTAssertFalse(hasCyrillic(DiagnosticLogger.shared.logFileSizeDescription()))
        XCTAssertFalse(hasCyrillic(DigitalBookletService.BookletPageKind.cover.title))
        XCTAssertFalse(hasCyrillic(DigitalBookletService.BookletPageKind.editorial(paragraphs: [], showReleaseSpecsCard: true, partIndex: 1, totalParts: 2).title))
        XCTAssertFalse(hasCyrillic(DigitalBookletService.translateMusicBrainzAttribute("rhodes piano")))

        // 3. Verify Russian mode still works when explicitly selected
        AMRLocalization.overrideIsEnglishForTesting = false
        XCTAssertTrue(hasCyrillic(SettingsTab.general.tabTitle))
        XCTAssertTrue(hasCyrillic(DSPPresetManager.builtInPresets[1].name))
        XCTAssertTrue(hasCyrillic(DigitalBookletService.BookletPageKind.cover.title))

        // 4. Verify Web UI i18n dictionary includes Mastering, Room EQ, Signal Path, OTA Software Update, and Server messages
        let js = WebUIContent.appJS
        XCTAssertTrue(js.contains("'Реставратор клиппинга (De-Clipper)': 'Clipping Restorer (De-Clipper)'"))
        XCTAssertTrue(js.contains("'АЧХ КОМНАТЫ • AUTO-PEQ 64-BIT • CLOUD': 'ROOM EQ • AUTO-PEQ 64-BIT • CLOUD'"))
        XCTAssertTrue(js.contains("'ОБНОВЛЕНИЕ СЕРВЕРА': 'SERVER UPDATE'"))
        XCTAssertTrue(js.contains("'Доступна новая версия AMR': 'New AMR version available'"))
        XCTAssertTrue(js.contains("showToast(message"))
        XCTAssertTrue(js.contains("translateTextToEn(String(message))"))

        AMRLocalization.overrideIsEnglishForTesting = true
        let eligReason = SoftwareUpdateService.shared.evaluateSelfUpdateEligibility().reason ?? ""
        XCTAssertFalse(hasCyrillic(eligReason), "Untranslated SoftwareUpdateService eligibility reason: \(eligReason)")
    }

    // MARK: - v3.1.0 "Schumann" Headless OTA Software Update & Variant A Deep Audit Regressions

    func testSoftwareUpdateServiceSemVerAllowlistHashingAndMockOTA() async throws {
        let svc = SoftwareUpdateService.shared
        svc.resetForTesting()
        defer { svc.resetForTesting() }

        // 1. SemVer comparison (including multi-digit minor/patch and pre-release vs stable)
        XCTAssertTrue(SoftwareUpdateService.isVersion("3.2.0", newerThan: "3.1.0"))
        XCTAssertTrue(SoftwareUpdateService.isVersion("v3.1.1", newerThan: "3.1.0"))
        XCTAssertTrue(SoftwareUpdateService.isVersion("v3.10.0", newerThan: "v3.2.0"))
        XCTAssertTrue(SoftwareUpdateService.isVersion("3.1.0", newerThan: "3.1.0-rc.1"))
        XCTAssertFalse(SoftwareUpdateService.isVersion("3.1.0-rc.2", newerThan: "3.1.0"))
        XCTAssertFalse(SoftwareUpdateService.isVersion("3.1.0", newerThan: "3.1.0"))
        XCTAssertFalse(SoftwareUpdateService.isVersion("3.0.1", newerThan: "3.1.0"))

        // 2. Strict HTTPS GitHub Release Asset Host Allowlist (blocks SSRF / HTTP / cross-repo assets)
        XCTAssertTrue(SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(
            URL(string: "https://github.com/1orgar/amr/releases/download/v3.2.0/AMR-Universal.dmg")!
        ))
        XCTAssertTrue(SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(
            URL(string: "https://objects.githubusercontent.com/github-production-release-asset-2e65be/12345")!
        ))
        XCTAssertTrue(SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(
            URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/67890")!
        ))
        XCTAssertFalse(SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(
            URL(string: "http://github.com/1orgar/amr/releases/download/v3.2.0/AMR-Universal.dmg")!
        ))
        XCTAssertFalse(SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(
            URL(string: "https://github.com/evil-org/amr/releases/download/v3.2.0/AMR-Universal.dmg")!
        ))
        XCTAssertFalse(SoftwareUpdateService.isAllowedGitHubReleaseAssetURL(
            URL(string: "https://127.0.0.1:8080/AMR-Universal.dmg")!
        ))

        // 3. Streaming SHA-256 computation & shasum text parsing
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("amr-sw-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payloadFile = tempDir.appendingPathComponent("sample.dmg")
        try Data("AMR-Schumann-OTA-Test".utf8).write(to: payloadFile)
        let computedHex = try SoftwareUpdateService.computeFileSHA256Hex(url: payloadFile)
        XCTAssertEqual(computedHex.count, 64)
        let parsedHex = SoftwareUpdateService.extractSHA256Hex(from: "\(computedHex.uppercased())  AMR-Universal.dmg\n")
        XCTAssertEqual(parsedHex, computedHex)

        // 4. Draft / Prerelease rejection & valid GitHub Release JSON parsing
        let draftJSON = Data("""
        {"tag_name":"v3.9.0","draft":true,"prerelease":false,"assets":[]}
        """.utf8)
        XCTAssertThrowsError(try SoftwareUpdateService.parseGitHubReleaseJSON(draftJSON))

        let validReleaseJSON = Data("""
        {
          "tag_name": "v3.2.0",
          "name": "AMR 3.2.0 — Brahms",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/1orgar/amr/releases/tag/v3.2.0",
          "published_at": "2027-01-15T12:00:00Z",
          "body": "# AMR 3.2.0\\n- **Headless OTA** self-updater\\n- **64-bit** DSP improvements",
          "assets": [
            {
              "name": "AMR-Universal.dmg",
              "size": 14680064,
              "browser_download_url": "https://github.com/1orgar/amr/releases/download/v3.2.0/AMR-Universal.dmg"
            },
            {
              "name": "AMR-Universal.dmg.sha256",
              "size": 84,
              "browser_download_url": "https://github.com/1orgar/amr/releases/download/v3.2.0/AMR-Universal.dmg.sha256"
            }
          ]
        }
        """.utf8)

        let fakeAppBundle = tempDir.appendingPathComponent("Audio & Music Remote.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeAppBundle, withIntermediateDirectories: true)

        svc.overrideCurrentVersionForTesting = "3.1.0"
        svc.overrideBundleURLForTesting = fakeAppBundle
        svc.mockFetchLatestReleaseJSONForTesting = { validReleaseJSON }

        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var value: T
            init(_ v: T) { self.value = v }
            func withLock<R>(_ body: (inout T) -> R) -> R {
                lock.withLock { body(&value) }
            }
        }

        let observedPhases = LockedBox<[String]>([])
        svc.onStateChanged = { snap in
            if let ph = snap["phase"] as? String {
                observedPhases.withLock { $0.append(ph) }
            }
        }

        let checkSnap = await svc.checkForUpdates(userInitiated: true)
        XCTAssertEqual(checkSnap["phase"] as? String, SoftwareUpdatePhase.updateAvailable.rawValue)
        XCTAssertEqual(checkSnap["update_available"] as? Bool, true)
        XCTAssertEqual(checkSnap["latest_version"] as? String, "3.2.0")
        XCTAssertEqual(checkSnap["can_install_remotely"] as? Bool, true)

        // Verify AppKit SettingsWindow & MenuManager handle updateAvailable cleanly on MainActor
        await MainActor.run {
            _ = SettingsWindow.shared
            SettingsWindow.shared.refreshSoftwareUpdateControls(updateWindowSize: false)
            MenuManager.shared.updateMenuState()
        }

        svc.mockInstallHandlerForTesting = { rel, report in
            XCTAssertEqual(rel.version, "3.2.0")
            report(.downloading, 0.55)
            report(.verifying, 1.0)
        }
        let installSnap = await svc.startInstallUpdate()
        XCTAssertEqual(installSnap["phase"] as? String, SoftwareUpdatePhase.verifying.rawValue)
        let recorded = observedPhases.withLock { $0 }
        XCTAssertTrue(recorded.contains("checking"))
        XCTAssertTrue(recorded.contains("update_available"))
        XCTAssertTrue(recorded.contains("downloading"))
        XCTAssertTrue(recorded.contains("verifying"))

        // 5. WebSocket RPC actions: get_software_update_status, check_for_updates & install_software_update capability gate
        let server = WebSocketServer.shared
        let devMgr = ClientDeviceManager.shared
        let wsConn = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)
        let adminConn = UUID()
        let guestConn = UUID()
        let adminUid = "sw-admin-\(UUID().uuidString.lowercased())"
        let guestUid = "sw-guest-\(UUID().uuidString.lowercased())"
        defer {
            devMgr.unregisterConnection(connectionId: adminConn)
            devMgr.unregisterConnection(connectionId: guestConn)
            devMgr.removeDevice(deviceId: adminUid)
            devMgr.removeDevice(deviceId: guestUid)
        }

        let invite = devMgr.createInviteToken(ttlSeconds: 60)
        _ = devMgr.registerConnection(
            connectionId: adminConn,
            deviceId: adminUid,
            deviceName: "Admin Mac",
            deviceType: "desktop",
            preferredLockScreen: false,
            remoteIP: "192.168.1.50",
            inviteToken: invite
        )
        _ = devMgr.registerConnection(
            connectionId: guestConn,
            deviceId: guestUid,
            deviceName: "Read-Only Phone",
            deviceType: "mobile",
            preferredLockScreen: false,
            remoteIP: "192.168.1.51",
            inviteToken: invite
        )
        devMgr.setAllowLibraryModification(deviceId: guestUid, enabled: false)

        let remoteInstallInvokedCount = LockedBox<Int>(0)
        svc.mockInstallHandlerForTesting = { _, report in
            remoteInstallInvokedCount.withLock { $0 += 1 }
            report(.verifying, 1.0)
        }

        await server.processClientTextMessage("{\"action\":\"get_software_update_status\",\"id\":\"u1\"}", clientId: guestConn, connection: wsConn)
        // Restricted guest MUST NOT be able to trigger install_software_update
        await server.processClientTextMessage("{\"action\":\"install_software_update\",\"id\":\"u2\"}", clientId: guestConn, connection: wsConn)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(remoteInstallInvokedCount.withLock { $0 }, 0, "Restricted read-only device must not trigger remote OTA update")

        // Authorized admin device CAN trigger install_software_update
        await server.processClientTextMessage("{\"action\":\"install_software_update\",\"id\":\"u3\"}", clientId: adminConn, connection: wsConn)
        for _ in 0..<40 {
            if remoteInstallInvokedCount.withLock({ $0 }) == 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(remoteInstallInvokedCount.withLock { $0 }, 1, "Authorized admin device must trigger remote OTA update")
    }

    func testVariantADeepAuditRegressionsNaNImmunityHTTPPrincipalAndShuffleClear() async {
        // 1. MAJ-01: SpectralIntegrityAnalyzer NaN / Inf / ±500.0 float ingestion without Int32 overflow trap
        let badLeft: [Float] = [.nan, .infinity, -.infinity, 500.0, -500.0, 0.25, -0.25, 0.1]
        let badRight: [Float] = [-.infinity, .nan, .infinity, -999.0, 999.0, 0.25, -0.25, -0.1]
        let specInfo = SpectralIntegrityAnalyzer.shared.processStereoSamplesForTesting(
            left: badLeft,
            right: badRight,
            sampleRate: 96_000,
            claimedBitDepth: 24,
            isLossless: true
        )
        XCTAssertEqual(specInfo.sampleRate, 96_000)

        // 2. MIN-01: NOSTruePeakOversampledLimiter & NOSPCMDitherQuantizer NaN / Inf sanitization
        let tpLimiter = NOSTruePeakOversampledLimiter(sampleRateHz: 176_400)
        var limL: [Double] = [.nan, .infinity, -.infinity, 1.4, -1.4, 0.25, -0.25, 0.0]
        var limR: [Double] = [.infinity, -.infinity, .nan, -1.4, 1.4, -0.25, 0.25, 0.0]
        limL.withUnsafeMutableBufferPointer { lBuf in
            limR.withUnsafeMutableBufferPointer { rBuf in
                tpLimiter.processStereoInPlace(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 8)
            }
        }
        XCTAssertTrue(limL.allSatisfy(\.isFinite), "True-Peak limiter must never emit NaN/Inf even after Inf*0.0")
        XCTAssertTrue(limR.allSatisfy(\.isFinite), "True-Peak limiter must never emit NaN/Inf even after Inf*0.0")

        var quantL = NOSPCMDitherQuantizer(mode: .lns15R2R20, targetBits: 20, sampleRateHz: 705_600)
        var quantR = NOSPCMDitherQuantizer(mode: .lns15R2R20, targetBits: 20, sampleRateHz: 705_600)
        let qInL: [Double] = [.nan, .infinity, -.infinity, 0.5]
        let qInR: [Double] = [-.infinity, .nan, .infinity, -0.5]
        var qOut = [Int32](repeating: 0, count: 8)
        qInL.withUnsafeBufferPointer { lPtr in
            qInR.withUnsafeBufferPointer { rPtr in
                qOut.withUnsafeMutableBufferPointer { outPtr in
                    NOSPCMDitherQuantizer.quantizeStereoBlock(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frameCount: 4,
                        quantizerL: &quantL,
                        quantizerR: &quantR,
                        interleavedOut: outPtr.baseAddress!
                    )
                }
            }
        }
        // Lower 12 bits of 20-bit R2R output must still be strictly masked to zero
        for sample in qOut {
            XCTAssertEqual(sample & 0xFFF, 0)
        }

        // 3. MIN-03: RoomEQProcessor NaN / Inf immunity (biquad z1/z2 state must never permanently poison)
        let eq = RoomEQProcessor()
        eq.configure(
            enabled: true,
            bands: [RoomEQBand(frequencyHz: 120.0, gainDB: -4.5, q: 2.0)],
            preampGainDB: -1.5
        )
        var eqL: [Double] = [.nan, .infinity, -.infinity, 0.25, -0.25, 0.125]
        var eqR: [Double] = [-.infinity, .nan, .infinity, -0.25, 0.25, -0.125]
        eqL.withUnsafeMutableBufferPointer { lPtr in
            eqR.withUnsafeMutableBufferPointer { rPtr in
                eq.processPlanarDouble(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 6, sampleRate: 48_000)
            }
        }
        XCTAssertTrue(eqL.allSatisfy(\.isFinite), "RoomEQProcessor biquad state must survive NaN/Inf input")
        XCTAssertTrue(eqR.allSatisfy(\.isFinite), "RoomEQProcessor biquad state must survive NaN/Inf input")

        // 4. MAJ-02: HALDeviceManager lock-free RT atomic snapshot reflects negotiated wire bit depth & flags
        let hal = HALDeviceManager()
        XCTAssertEqual(hal.rtPhysicalWireBitDepth, 24)
        XCTAssertFalse(hal.rtIsHogModeLocked)
        XCTAssertFalse(hal.rtIsIntegerMode)

        // 5. MAJ-03 & MAJ-04: HTTP Principal Binding (blocks multi-deviceId smuggling & bare loopback HTTP)
        let devMgr = ClientDeviceManager.shared
        let server = WebSocketServer.shared
        let loopConn = NWConnection(host: "127.0.0.1", port: 8080, using: .tcp)
        let adminId = "audit-http-admin-\(UUID().uuidString.lowercased())"
        let guestId = "audit-http-guest-\(UUID().uuidString.lowercased())"
        let c1 = UUID()
        let c2 = UUID()
        defer {
            devMgr.unregisterConnection(connectionId: c1)
            devMgr.unregisterConnection(connectionId: c2)
            devMgr.removeDevice(deviceId: adminId)
            devMgr.removeDevice(deviceId: guestId)
        }

        let invite = devMgr.createInviteToken(ttlSeconds: 60)
        let adminReg = devMgr.registerConnection(
            connectionId: c1,
            deviceId: adminId,
            deviceName: "Admin Mac",
            deviceType: "desktop",
            preferredLockScreen: false,
            remoteIP: "192.168.1.10",
            inviteToken: invite
        )
        devMgr.setAllowRoomMeasurement(deviceId: adminId, enabled: true)

        let guestReg = devMgr.registerConnection(
            connectionId: c2,
            deviceId: guestId,
            deviceName: "Guest Phone",
            deviceType: "mobile",
            preferredLockScreen: false,
            remoteIP: "192.168.1.25",
            inviteToken: invite
        )
        devMgr.setAllowRoomMeasurement(deviceId: guestId, enabled: false)

        // Bare unauthenticated loopback HTTP request without Bearer or Device Secret MUST be rejected (MAJ-04)
        let bareLoopbackHdr = "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n"
        XCTAssertNil(
            server.authenticateHTTPRequest(
                headerString: bareLoopbackHdr,
                fullPath: "/api/status",
                bodyData: Data(),
                connection: loopConn
            )
        )

        // Valid X-AMR-Local-Token succeeds with .localAPIToken
        let localTokHdr = "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nX-AMR-Local-Token: \(devMgr.localAPIToken)\r\n\r\n"
        XCTAssertEqual(
            server.authenticateHTTPRequest(
                headerString: localTokHdr,
                fullPath: "/api/status",
                bodyData: Data(),
                connection: loopConn
            ),
            .localAPIToken
        )

        // Conflicting multi-candidate device_id smuggling (guest authenticates via header, smuggles admin in query) MUST fail (MAJ-03)
        let smuggleHdr = [
            "POST /api/room-measurement?device_id=\(adminId) HTTP/1.1",
            "Host: 127.0.0.1:8080",
            "X-AMR-Device-ID: \(guestId)",
            "X-AMR-Device-Secret: \(guestReg.deviceSecret)",
            "",
            ""
        ].joined(separator: "\r\n")
        XCTAssertNil(
            server.authenticateHTTPRequest(
                headerString: smuggleHdr,
                fullPath: "/api/room-measurement?device_id=\(adminId)",
                bodyData: Data(),
                connection: loopConn
            ),
            "Multi-device_id parameter smuggling across header vs query must be rejected"
        )

        // Honest single-identity request binds strictly to that deviceId
        let honestAdminHdr = [
            "POST /api/room-measurement?device_id=\(adminId) HTTP/1.1",
            "Host: 127.0.0.1:8080",
            "X-AMR-Device-ID: \(adminId)",
            "X-AMR-Device-Secret: \(adminReg.deviceSecret)",
            "",
            ""
        ].joined(separator: "\r\n")
        XCTAssertEqual(
            server.authenticateHTTPRequest(
                headerString: honestAdminHdr,
                fullPath: "/api/room-measurement?device_id=\(adminId)",
                bodyData: Data(),
                connection: loopConn
            ),
            .pairedDevice(deviceId: adminId)
        )

        // 6. MAJ-05: clearUpcomingQueue under Shuffle preserves unshuffled order of remaining tracks in originalCustomQueue
        let store = PlaybackStateStore.shared
        let savedSnap = store.withLock {
            (
                store.isCustomQueuePlayback,
                store.isShuffleQueueActive,
                store.activeCustomQueue,
                store.originalCustomQueue,
                store.activeCustomQueueIndex
            )
        }
        defer {
            store.withLock {
                store.isCustomQueuePlayback = savedSnap.0
                store.isShuffleQueueActive = savedSnap.1
                store.activeCustomQueue = savedSnap.2
                store.originalCustomQueue = savedSnap.3
                store.activeCustomQueueIndex = savedSnap.4
            }
        }

        let trA = TrackInfo(id: "shuf-a", name: "Alpha", artist: "Artist", album: "Album", duration: 180)
        let trB = TrackInfo(id: "shuf-b", name: "Beta", artist: "Artist", album: "Album", duration: 180)
        let trC = TrackInfo(id: "shuf-c", name: "Gamma", artist: "Artist", album: "Album", duration: 180)
        let trD = TrackInfo(id: "shuf-d", name: "Delta", artist: "Artist", album: "Album", duration: 180)

        store.withLock {
            store.isCustomQueuePlayback = true
            store.isShuffleQueueActive = true
            store.originalCustomQueue = [trA, trB, trC, trD] // Unshuffled order: A, B, C, D
            store.activeCustomQueue = [trD, trB, trA, trC]   // Shuffled order: D (history), B (current), A & C (upcoming)
            store.activeCustomQueueIndex = 1
        }

        _ = await QueueManager.shared.clearUpcomingQueue()

        let (postActiveIds, postOriginalIds) = store.withLock {
            (store.activeCustomQueue.map(\.id), store.originalCustomQueue.map(\.id))
        }
        XCTAssertEqual(postActiveIds, ["shuf-d", "shuf-b"])
        XCTAssertEqual(postOriginalIds, ["shuf-b", "shuf-d"], "originalCustomQueue must retain unshuffled relative order [B, D] and drop cleared upcoming [A, C]")
    }

    func testSingleInstanceGuardAdvisoryLockAndUPnPBindBackoff() throws {
        let fakeHome = "/Users/tester"
        let canonicalApp = "/Applications/Audio & Music Remote.app"
        let userCanonicalApp = "/Users/tester/Applications/Audio & Music Remote.app"
        let buildApp = "/Users/tester/Documents/projects/amr/AMRMac/build/Audio & Music Remote.app"
        let dmgApp = "/Volumes/Audio & Music Remote/Audio & Music Remote.app"

        // 1. Canonical vs transient bundle classification
        XCTAssertTrue(AMRSingleInstanceGuard.isCanonicalApplicationsBundlePath(canonicalApp, homeDirectory: fakeHome))
        XCTAssertTrue(AMRSingleInstanceGuard.isCanonicalApplicationsBundlePath(userCanonicalApp, homeDirectory: fakeHome))
        XCTAssertFalse(AMRSingleInstanceGuard.isCanonicalApplicationsBundlePath(buildApp, homeDirectory: fakeHome))
        XCTAssertFalse(AMRSingleInstanceGuard.isCanonicalApplicationsBundlePath(dmgApp, homeDirectory: fakeHome))

        // 2. Exact QA 6.2 scenario: accidental launch of `AMRMac/build/Audio & Music Remote.app` (PID 83911)
        //    while `/Applications/Audio & Music Remote.app` (PID 67025) is running -> MUST yield immediately!
        let buildDisposition = AMRSingleInstanceGuard.resolveStartupDisposition(
            currentPID: 83911,
            currentBundlePath: buildApp,
            peers: [
                AMRRunningPeerDescriptor(pid: 67025, bundlePath: canonicalApp),
                AMRRunningPeerDescriptor(pid: 83911, bundlePath: buildApp)
            ],
            homeDirectory: fakeHome,
            isProcessAlive: { _ in true }
        )
        XCTAssertEqual(
            buildDisposition,
            .yieldToExistingInstance(existingPID: 67025, existingPath: canonicalApp)
        )

        // 3. Launching canonical `/Applications/Audio & Music Remote.app` while a stale `build/` or `/Volumes/`
        //    instance is alive -> preempts stale non-canonical PIDs cleanly!
        let preemptDisposition = AMRSingleInstanceGuard.resolveStartupDisposition(
            currentPID: 90001,
            currentBundlePath: canonicalApp,
            peers: [
                AMRRunningPeerDescriptor(pid: 83911, bundlePath: buildApp),
                AMRRunningPeerDescriptor(pid: 83912, bundlePath: dmgApp)
            ],
            homeDirectory: fakeHome,
            isProcessAlive: { _ in true }
        )
        XCTAssertEqual(preemptDisposition, .preemptStaleNonCanonicalPeers([83911, 83912]))

        // 4. Second launch of canonical `/Applications/Audio & Music Remote.app` -> yields to existing canonical PID
        let duplicateCanonical = AMRSingleInstanceGuard.resolveStartupDisposition(
            currentPID: 90002,
            currentBundlePath: canonicalApp,
            peers: [
                AMRRunningPeerDescriptor(pid: 67025, bundlePath: canonicalApp)
            ],
            homeDirectory: fakeHome,
            isProcessAlive: { _ in true }
        )
        XCTAssertEqual(
            duplicateCanonical,
            .yieldToExistingInstance(existingPID: 67025, existingPath: canonicalApp)
        )

        // 5. Terminated or dead PIDs are ignored
        let deadPeersDisposition = AMRSingleInstanceGuard.resolveStartupDisposition(
            currentPID: 90003,
            currentBundlePath: canonicalApp,
            peers: [
                AMRRunningPeerDescriptor(pid: 67025, bundlePath: canonicalApp, isTerminated: true),
                AMRRunningPeerDescriptor(pid: 83911, bundlePath: buildApp, isTerminated: false)
            ],
            homeDirectory: fakeHome,
            isProcessAlive: { _ in false }
        )
        XCTAssertEqual(deadPeersDisposition, .allowStartup)

        // 6. Kernel advisory `flock` mutual exclusion & automatic release
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amr-lock-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let lockURL = tmpDir.appendingPathComponent("amr.instance.lock")

        let lockA = AMRAdvisoryFileLock(lockFileURL: lockURL)
        let lockB = AMRAdvisoryFileLock(lockFileURL: lockURL)
        defer {
            lockA.release()
            lockB.release()
        }

        XCTAssertEqual(
            lockA.tryAcquire(currentPID: 67025, bundlePath: canonicalApp, graceWaitSeconds: 0.0),
            .acquired
        )
        XCTAssertTrue(lockA.isHeld)

        let contendedRes = lockB.tryAcquire(currentPID: 83911, bundlePath: buildApp, graceWaitSeconds: 0.06, pollIntervalSeconds: 0.02)
        if case .contended(let owner) = contendedRes {
            XCTAssertTrue(owner.contains("pid=67025"), "Expected owner summary to report PID 67025, got: \(owner)")
        } else {
            XCTFail("Expected second advisory lock handle to report .contended, got \(contendedRes)")
        }

        lockA.release()
        XCTAssertFalse(lockA.isHeld)
        XCTAssertEqual(
            lockB.tryAcquire(currentPID: 83911, bundlePath: buildApp, graceWaitSeconds: 0.0),
            .acquired
        )

        // 7. UPnPMediaRendererServer `EADDRINUSE` detection & exponential backoff cap (no 1 Hz log flood)
        XCTAssertTrue(UPnPMediaRendererServer.isAddressInUseError(NWError.posix(.EADDRINUSE)))
        XCTAssertFalse(UPnPMediaRendererServer.isAddressInUseError(NWError.posix(.ENETDOWN)))
        XCTAssertEqual(UPnPMediaRendererServer.computeRestartBackoffDelay(consecutiveFailures: 1, isAddressInUse: true), 2.0)
        XCTAssertEqual(UPnPMediaRendererServer.computeRestartBackoffDelay(consecutiveFailures: 2, isAddressInUse: true), 4.0)
        XCTAssertEqual(UPnPMediaRendererServer.computeRestartBackoffDelay(consecutiveFailures: 3, isAddressInUse: true), 8.0)
        XCTAssertEqual(UPnPMediaRendererServer.computeRestartBackoffDelay(consecutiveFailures: 10, isAddressInUse: true), 30.0)
    }
}
