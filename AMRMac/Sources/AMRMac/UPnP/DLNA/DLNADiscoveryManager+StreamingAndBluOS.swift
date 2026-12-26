//
//  DLNADiscoveryManager+StreamingAndBluOS.swift
//  AMRMac
//
//  BluOS two-way long-polling status monitor (percent-encoded etag, LAN SSRF &
//  no-redirect guard) and authenticated live WAV stream / artwork URL builder.
//

import Foundation

extension DLNADiscoveryManager {
    public func startBluOSStatusMonitoring(renderer: DiscoveredDLNARenderer) {
        stopBluOSStatusMonitoring()
        lock.withLock {
            lastKnownBluOSState = ""
        }
        guard renderer.isBluOS,
              let baseURL = renderer.bluOSBaseURL,
              Self.isAllowedLANRendererURL(baseURL) else { return }

        bluOSPollingTask = Task { [weak self] in
            if PlaybackRouter.shared.isTestingEnvironment {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                return
            }
            var lastEtag: String? = nil
            var isFirst = true
            while !Task.isCancelled {
                guard let self = self, self.hasActiveRenderer else { break }

                var comps = URLComponents(string: "\(baseURL.absoluteString)/Status")
                if let etag = lastEtag, !isFirst {
                    comps?.queryItems = [
                        URLQueryItem(name: "timeout", value: "15"),
                        URLQueryItem(name: "etag", value: etag)
                    ]
                }
                isFirst = false

                guard let url = comps?.url, Self.isAllowedLANRendererURL(url) else { break }
                var req = URLRequest(url: url)
                req.timeoutInterval = 20.0

                do {
                    let (data, httpResp) = try await BoundedNoRedirectHTTPClient.shared.fetchAsync(request: req, maxBytes: 256 * 1024)
                    if Task.isCancelled { break }
                    guard (200...299).contains(httpResp.statusCode) else {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        continue
                    }
                    if let xml = String(data: data, encoding: .utf8) {
                        if let etag = self.extractXMLAttribute(attr: "etag", from: xml) {
                            lastEtag = etag
                        }
                        self.handleBluOSVolumeFromXML(xml: xml, rendererID: renderer.id)
                        let service = self.extractXMLTagValue(tag: "service", from: xml) ?? ""
                        let notifyURL = self.extractXMLTagValue(tag: "notifyurl", from: xml) ?? ""
                        if let state = self.extractXMLTagValue(tag: "state", from: xml) {
                            self.handleBluOSStateUpdate(state: state, service: service, notifyURL: notifyURL)
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
    }

    public func stopBluOSStatusMonitoring() {
        bluOSPollingTask?.cancel()
        bluOSPollingTask = nil
        lock.withLock {
            lastKnownBluOSState = ""
        }
    }

    internal func handleBluOSVolumeFromXML(xml: String, rendererID: String, ignoreSuppressionWindow: Bool = false) {
        let volVal: Int? = {
            if let vStr = extractXMLTagValue(tag: "volume", from: xml)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let d = Double(vStr), d.isFinite {
                return max(0, min(100, Int(d.rounded())))
            }
            return nil
        }()
        let muteVal: Bool? = {
            if let mStr = extractXMLTagValue(tag: "mute", from: xml)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                return mStr == "1" || mStr.lowercased() == "true"
            }
            return nil
        }()
        guard volVal != nil || muteVal != nil else { return }

        var didChange = false
        lock.lock()
        let sinceLocalVol = Date().timeIntervalSince(lastLocalVolumeCommandDate)
        if ignoreSuppressionWindow || sinceLocalVol > 3.0 {
            if let v = volVal, v >= 0 {
                if rendererVolumesByUID[rendererID] != v {
                    rendererVolumesByUID[rendererID] = v
                    AppStorageProvider.shared.set(rendererVolumesByUID, forKey: Self.rendererVolumesDefaultsKey)
                    didChange = true
                }
            }
            if let m = muteVal, rendererMutedState != m {
                rendererMutedState = m
                didChange = true
            }
        }
        lock.unlock()

        if didChange {
            PlaybackStateStore.shared.invalidateStatusCache()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }

    internal static func isExternalBluOSService(_ rawService: String) -> Bool {
        let s = rawService.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return false }
        let external: Set<String> = [
            "spotify", "tidal", "qobuz", "deezer", "airplay", "bluetooth", "roon", "radio paradise", "amazon"
        ]
        return external.contains(s)
    }

    internal func handleBluOSStateUpdate(state: String, service: String = "", notifyURL: String = "") {
        let cleanState = state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanNotify = notifyURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let (prevState, wasExplicitlyPaused): (String, Bool) = lock.withLock {
            let prev = lastKnownBluOSState
            let wasPaused = isExplicitlyPaused
            lastKnownBluOSState = cleanState
            return (prev, wasPaused)
        }

        let elapsed = timeSinceLastLocalAction()
        let musicStatus = MusicBridge.shared.getPlayerStatus()
        let isExternalService = Self.isExternalBluOSService(service)

        if cleanState == "pause" || cleanState == "stop" {
            // Self-heal if BluOS aborted our live WAV stream with `/error?9` while Apple Music is actively playing
            if cleanNotify.hasPrefix("/error"), musicStatus.isPlaying, !isExternalService {
                let canRecover: Bool = lock.withLock {
                    guard Date().timeIntervalSince(lastBluOSStreamRecoveryDate) > 6.0 else { return false }
                    lastBluOSStreamRecoveryDate = Date()
                    return true
                }
                if canRecover {
                    NSLog("[DLNADiscovery] 🔄 BluOS reported stream error '%@' while playing — re-pushing live WAV stream.", cleanNotify)
                    play()
                    return
                }
            }

            if elapsed < 3.5 {
                NSLog("[DLNADiscovery] ⏳ Ignoring BluOS state '%@' (recent local action %.1fs ago)", cleanState, elapsed)
                return
            }

            lock.withLock { isExplicitlyPaused = true }
            if musicStatus.isPlaying {
                NSLog("[DLNADiscovery] ⏸️ BluOS reported %@ state. Pausing Apple Music.", cleanState)
                markLocalAction()
                _ = MusicBridge.shared.pause()
                UPnPMediaRendererServer.shared.notifySubscribers(force: true)
                WebSocketServer.shared.broadcastStatus()
            }
        } else if cleanState == "stream" || cleanState == "play" || cleanState == "connecting" {
            let resumedFromPaused = (prevState == "pause" || prevState == "stop" || wasExplicitlyPaused)
            // Once BluOS already confirmed 'pause'/'stop', only a short 0.55s settle guard is needed so fast HA Pause->Play works!
            let suppressionWindow: TimeInterval = resumedFromPaused ? 0.55 : 3.5
            if elapsed < suppressionWindow {
                NSLog("[DLNADiscovery] ⏳ Ignoring BluOS state '%@' (recent local action %.1fs ago)", cleanState, elapsed)
                return
            }

            lock.withLock { isExplicitlyPaused = false }
            if !musicStatus.isPlaying && resumedFromPaused {
                NSLog("[DLNADiscovery] ▶️ BluOS transitioned from '%@' to '%@'. Resuming Apple Music & refreshing live stream.", prevState, cleanState)
                markLocalAction()
                _ = MusicBridge.shared.play()
                if !isExternalService {
                    // Unseekable `/stream/live.wav` cannot be reliably resumed on BluOS after a pause wait or UPnP Play;
                    // re-push a fresh `/Play?url=...` stream URI exactly like the AMR Web UI Play action!
                    play()
                }
                UPnPMediaRendererServer.shared.notifySubscribers(force: true)
                WebSocketServer.shared.broadcastStatus()
            } else if musicStatus.isPlaying && !isExternalService && !PlaybackRouter.shared.isTestingEnvironment && !WebSocketServer.shared.hasActiveLiveStreamConnections {
                let canRecover: Bool = lock.withLock {
                    guard Date().timeIntervalSince(lastBluOSStreamRecoveryDate) > 6.0 else { return false }
                    lastBluOSStreamRecoveryDate = Date()
                    return true
                }
                if canRecover {
                    NSLog("[DLNADiscovery] 🔄 BluOS entered '%@' with 0 live stream subscribers — re-attaching live WAV stream.", cleanState)
                    play()
                }
            }
        }
    }

    // MARK: - Sample Rate Change & Stream URL Resolution

    public func closeLiveStreamConnectionsForFormatSwitch() {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return }
        WebSocketServer.shared.closeLiveStreamConnections()
    }

    @objc internal func handleFormatChangedNotification(_ notification: Notification) {
        let activeSDMLink = (getActiveRenderer()?.isSDMLink == true)
        guard BitPerfectLogMonitor.shared.isEnabled
            || AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough
            || activeSDMLink else { return }
        guard let userInfo = notification.userInfo,
              let rate = userInfo["sampleRate"] as? Double else { return }
        if let reason = userInfo["reason"] as? String,
           (reason == "PreInspectedTrackFormat"
            || reason.hasPrefix("PendingNextTrackPrebuffer")
            || reason.hasPrefix("GaplessPrebufferedNextTrackFormat")) {
            // Defer initial 0.0s pre-lock ONLY while a cloud track switch is still loading OR before
            // `handleTrackChanged` has advanced `lastTrackTitle` to the incoming track (preserving True Gapless `AckGapless`),
            // while immediately applying it if `handleTrackChanged` already ran earlier with stale rate metadata!
            let isActivelyLoadingCloud = PlaybackStateStore.shared.withLock {
                let stageAge = PlaybackStateStore.shared.activeLoadingStartedAt.map { Date().timeIntervalSince($0) } ?? 999.0
                let stagingNow = (PlaybackStateStore.shared.isStagingCloudTrack && stageAge < 15.0)
                    || (PlaybackStateStore.shared.activeLoadingStage == "cloud" && stageAge < 2.5)
                return stagingNow && !PlaybackStateStore.shared.currentTrackPlaybackConfirmed
            }
            if isActivelyLoadingCloud {
                return
            }
            if let lockedKey = BitPerfectLogMonitor.shared.currentLockedTrackKey, !lockedKey.isEmpty {
                let lastDLNAKey: String = lock.withLock {
                    guard !lastTrackTitle.isEmpty else { return "" }
                    return "\(lastTrackArtist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()):\(lastTrackTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
                }
                if lastDLNAKey != lockedKey {
                    return
                }
            }
        }
        let bitDepth = (userInfo["bitDepth"] as? Int) ?? (rate >= 48000.0 ? 24 : 16)
        handleTrackFormatChanged(sampleRate: Int(rate.rounded()), bitDepth: bitDepth)
    }

    public func resolveStreamAndImageURLs(
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        isBluOS: Bool? = nil,
        overrideTitle: String? = nil
    ) -> (streamURL: String, imageURL: String, title: String, metadata: String) {
        let activeRenderer = getActiveRenderer()
        let peerHost = activeRenderer?.bluOSBaseURL?.host ?? activeRenderer?.locationURL.host
        let lanIP = WebSocketServer.shared.preferredLANIPAddress(forPeerHost: peerHost)
        let port = WebSocketServer.shared.port
        let status = MusicBridge.shared.getPlayerStatus()
        let statusCatalogId = status.track.flatMap { MusicKitManager.extractNumericCatalogId(from: $0) }
        let isLiveLocked = BitPerfectLogMonitor.shared.isLockedTrackMatching(
            artist: status.track?.artist ?? "",
            title: status.track?.name ?? "",
            catalogId: statusCatalogId
        )
        let detectedRate = isLiveLocked ? BitPerfectLogMonitor.shared.currentDetectedSampleRate.map { Int($0.rounded()) } : nil
        let cachedFmt = BitPerfectLogMonitor.shared.getCachedFormat(
            artist: status.track?.artist ?? "",
            title: status.track?.name ?? "",
            catalogId: statusCatalogId
        )
        let isAwaitingDecoder = sampleRate == nil
            && cachedFmt == nil
            && detectedRate == nil
            && (!isLiveLocked || BitPerfectLogMonitor.shared.isAwaitingInitialTrackFormatLock)
        let isLossy = !isAwaitingDecoder && (
            status.audioQuality.contains("AAC")
            || status.audioQuality.contains("MP3")
            || (isLiveLocked && !BitPerfectLogMonitor.shared.currentIsLossless && sampleRate == nil)
        )
        let detectedDepth = isLiveLocked ? BitPerfectLogMonitor.shared.currentDetectedBitDepth : nil
        let preferredLiveOrTrackRate = isLiveLocked
            ? (detectedRate ?? status.track?.sampleRate)
            : status.track?.sampleRate
        let preferredLiveOrTrackDepth = isLiveLocked
            ? (detectedDepth ?? status.track?.bitDepth)
            : status.track?.bitDepth
        let rawRate = sampleRate ?? (
            isAwaitingDecoder
                ? max(44_100, AudioProcessTapService.shared.sampleRate)
                : (isLossy
                    ? (preferredLiveOrTrackRate ?? 44100)
                    : (preferredLiveOrTrackRate ?? AudioProcessTapService.shared.sampleRate))
        )
        let rate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: rawRate)
        let depth: Int
        if let explicitDepth = bitDepth {
            depth = explicitDepth
        } else if isAwaitingDecoder {
            depth = (AudioProcessTapService.shared.bitDepth == 16) ? 16 : 24
        } else if sampleRate != nil {
            depth = rate >= 48000 ? 24 : (isLossy ? 16 : (preferredLiveOrTrackDepth ?? 16))
        } else if isLossy {
            depth = 16
        } else {
            depth = preferredLiveOrTrackDepth ?? (rate >= 48000 ? 24 : 16)
        }

        let effectiveDepth = (depth == 16) ? 16 : 24
        if (AudioProcessTapService.shared.subscriberCount > 0 || AudioEngineController.shared.networkSubscriberCount > 0),
           (AudioProcessTapService.shared.sampleRate != rate || AudioProcessTapService.shared.bitDepth != effectiveDepth) {
            lock.withLock {
                seekRefreshWorkItem?.cancel()
                seekRefreshWorkItem = nil
            }
            closeLiveStreamConnectionsForFormatSwitch()
        }
        AudioProcessTapService.shared.setFormat(sampleRate: rate, bitDepth: depth)

        let bluOS = isBluOS ?? activeRenderer?.isBluOS ?? false
        let supportsNetworkDSP = !bluOS && (activeRenderer?.supportsNetworkDSPEngine == true)
        let dspCfg = AudioEngineController.shared.currentConfigurationSnapshot()

        let timestamp = Int(Date().timeIntervalSince1970)
        let token = currentStreamSessionToken
        let streamInstanceID = ClientDeviceRecord.generateRandomHexSecret(byteCount: 6)
        lock.withLock {
            activeStreamInstanceID = streamInstanceID
            activeStreamFirstConnectedAt = nil
            activeStreamLastClientDisconnectedAt = nil
        }

        let streamURL: String
        let resMimeType: String
        let resSampleRate: Int
        let resBitsPerSample: Int

        if supportsNetworkDSP && dspCfg.mode != .bitPerfectPassthrough {
            let maxDSD = activeRenderer?.effectiveMaxDSDRate ?? 0
            let maxDSDMult: DSDRateMultiplier? = {
                if maxDSD >= 512 { return .dsd512 }
                if maxDSD >= 256 { return .dsd256 }
                if maxDSD >= 128 { return .dsd128 }
                if maxDSD >= 64  { return .dsd64 }
                return nil
            }()
            var effectiveNetCfg = dspCfg
            if effectiveNetCfg.mode == .sdmDoP && maxDSD == 0 {
                effectiveNetCfg.mode = (activeRenderer?.supportsHiResNOS == true) ? .hqNOSPCM : .bitPerfectPassthrough
            }
            if effectiveNetCfg.mode == .bitPerfectPassthrough {
                streamURL = "http://\(lanIP):\(port)/stream/live.wav?rate=\(rate)&bits=\(depth)&t=\(timestamp)&sid=\(streamInstanceID)&stream_token=\(token)"
                resMimeType = "audio/wav"
                resSampleRate = rate
                resBitsPerSample = effectiveDepth
            } else {
                let route = SampleRateRouter.resolveRoute(
                    inputSampleRateHz: rate,
                    configuration: effectiveNetCfg,
                    supportedDeviceSampleRates: [],
                    allowDSD512: maxDSD >= 512,
                    isNativeDSDTransport: maxDSD > 0 && (activeRenderer?.supportsNativeDSD == true),
                    maxNativeDSDMultiplier: maxDSDMult
                )
                if route.effectiveMode == .sdmDoP {
                    let container = activeRenderer?.preferredDSDContainer ?? .dff
                    let mime = activeRenderer?.preferredDSDMimeType ?? container.defaultMimeType
                    let encodedMime = mime.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? mime
                    streamURL = "http://\(lanIP):\(port)\(container.streamPath)?dsd=\(route.dsdMultiplier.rawValue)&rate=\(route.targetModulatorRateHz)&in_rate=\(rate)&mime=\(encodedMime)&t=\(timestamp)&sid=\(streamInstanceID)&stream_token=\(token)&ext=.\(container.rawValue)"
                    resMimeType = mime
                    resSampleRate = route.targetModulatorRateHz
                    resBitsPerSample = 1
                } else {
                    streamURL = "http://\(lanIP):\(port)/stream/live-dsp.wav?rate=\(route.targetModulatorRateHz)&in_rate=\(rate)&bits=24&t=\(timestamp)&sid=\(streamInstanceID)&stream_token=\(token)&ext=.wav"
                    resMimeType = "audio/wav"
                    resSampleRate = route.targetModulatorRateHz
                    resBitsPerSample = 24
                }
            }
        } else {
            streamURL = "http://\(lanIP):\(port)/stream/live.wav?rate=\(rate)&bits=\(depth)&t=\(timestamp)&sid=\(streamInstanceID)&stream_token=\(token)"
            resMimeType = "audio/wav"
            resSampleRate = rate
            resBitsPerSample = effectiveDepth
        }

        let trimmedOverride = overrideTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trackName = !trimmedOverride.isEmpty ? trimmedOverride : (status.track?.name ?? "Apple Music")
        let trackArtist = !trimmedOverride.isEmpty ? "" : (status.track?.artist ?? "")
        let fullTitle = trackArtist.isEmpty ? trackName : "\(trackArtist) - \(trackName)"

        let imageURL: String
        if !bluOS, let art = status.track?.artworkUrl, art.hasPrefix("http://") || art.hasPrefix("https://") {
            imageURL = art
        } else {
            imageURL = "http://\(lanIP):\(port)/api/artwork.jpg?t=\(timestamp)&stream_token=\(token)"
        }

        let escapedTitle = Self.escapeXMLText(trackName)
        let escapedArtist = Self.escapeXMLText(trackArtist)
        let escapedArt = Self.escapeXMLText(imageURL)
        let escapedStream = Self.escapeXMLText(streamURL)
        let escapedMime = Self.escapeXMLText(resMimeType)

        let resElement = bluOS
            ? ""
            : "<res protocolInfo=\"http-get:*:\(escapedMime):*\" sampleFrequency=\"\(resSampleRate)\" bitsPerSample=\"\(resBitsPerSample)\" nrAudioChannels=\"2\">\(escapedStream)</res>"

        let metadata = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="0" parentID="-1" restricted="1"><dc:title>\(escapedTitle)</dc:title><dc:creator>\(escapedArtist)</dc:creator><upnp:albumArtURI>\(escapedArt)</upnp:albumArtURI>\(resElement)<upnp:class>object.item.audioItem.musicTrack</upnp:class></item></DIDL-Lite>
        """

        return (streamURL, imageURL, fullTitle, metadata)
    }

    internal func resolveExpectedOutboundStreamSpec(
        inputSampleRate: Int,
        bitDepth: Int,
        renderer: DiscoveredDLNARenderer
    ) -> (effectiveTapRate: Int, outRate: Int, outDepth: Int, outPath: String, isNetworkDSP: Bool) {
        let dspCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let effectiveTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: max(44_100, inputSampleRate))

        if renderer.isSDMLink, let sdmInfo = renderer.sdmLink {
            let plan = SDMLinkTransportManager.resolveOutboundPlan(
                renderer: renderer,
                sdmInfo: sdmInfo,
                inputSampleRateHz: effectiveTapRate,
                inputBitDepth: bitDepth,
                dspConfig: dspCfg,
                streamTitle: "AMR"
            )
            let outDepth = plan.spec.isNativeDSD ? 1 : (plan.spec.wireFormat == .s16LE ? 16 : 24)
            let outPath = "sdmlink://\(sdmInfo.host):\(sdmInfo.tcpPort)/\(plan.spec.wireFormat.tokenName)"
            return (effectiveTapRate, plan.targetModulatorOrPCMRateHz, outDepth, outPath, plan.dspChunkFormat != nil)
        }

        let isNetworkDSP = renderer.supportsNetworkDSPEngine && dspCfg.mode != .bitPerfectPassthrough
        if isNetworkDSP {
            let maxDSD = renderer.effectiveMaxDSDRate
            let maxDSDMult: DSDRateMultiplier? = {
                if maxDSD >= 512 { return .dsd512 }
                if maxDSD >= 256 { return .dsd256 }
                if maxDSD >= 128 { return .dsd128 }
                if maxDSD >= 64  { return .dsd64 }
                return nil
            }()
            var effectiveNetCfg = dspCfg
            if effectiveNetCfg.mode == .sdmDoP && maxDSD == 0 {
                effectiveNetCfg.mode = renderer.supportsHiResNOS ? .hqNOSPCM : .bitPerfectPassthrough
            }
            if effectiveNetCfg.mode == .bitPerfectPassthrough {
                return (effectiveTapRate, effectiveTapRate, bitDepth, "/stream/live.wav", false)
            }
            let route = SampleRateRouter.resolveRoute(
                inputSampleRateHz: effectiveTapRate,
                configuration: effectiveNetCfg,
                supportedDeviceSampleRates: [],
                allowDSD512: maxDSD >= 512,
                isNativeDSDTransport: maxDSD > 0 && renderer.supportsNativeDSD,
                maxNativeDSDMultiplier: maxDSDMult
            )
            if route.effectiveMode == .sdmDoP {
                return (effectiveTapRate, route.targetModulatorRateHz, 1, renderer.preferredDSDContainer.streamPath, true)
            } else {
                return (effectiveTapRate, route.targetModulatorRateHz, 24, "/stream/live-dsp.wav", true)
            }
        }
        return (effectiveTapRate, effectiveTapRate, bitDepth, "/stream/live.wav", false)
    }

    public func handleTrackChanged(status: PlayerStatus) {
        guard hasActiveRenderer else { return }
        guard status.isPlaying else { return }
        guard let renderer = getActiveRenderer() else { return }
        guard let track = status.track else { return }

        let curId = track.id
        let curTitle = track.name
        let curArtist = track.artist
        let expectedFullTitle = curArtist.isEmpty ? curTitle : "\(curArtist) - \(curTitle)"

        let catalogId = MusicKitManager.extractNumericCatalogId(from: track)
        let cachedFmt = BitPerfectLogMonitor.shared.getCachedFormat(artist: curArtist, title: curTitle, catalogId: catalogId)
        let isLockedOnThisTrack = BitPerfectLogMonitor.shared.isLockedTrackMatching(
            artist: curArtist,
            title: curTitle,
            catalogId: catalogId
        )
        let liveMatchedRate = isLockedOnThisTrack
            ? BitPerfectLogMonitor.shared.currentDetectedSampleRate.map { Int($0.rounded()) }
            : nil
        let liveMatchedDepth = isLockedOnThisTrack
            ? BitPerfectLogMonitor.shared.currentDetectedBitDepth
            : nil
        let isExplicitLossyQuality = status.audioQuality.contains("AAC") || status.audioQuality.contains("MP3")
        let isAwaitingDecoder = !isExplicitLossyQuality
            && !isLockedOnThisTrack
            && cachedFmt == nil
            && liveMatchedRate == nil
            && (status.audioQuality.contains("Определение")
                || status.audioQuality.contains("Detecting")
                || status.audioQuality.contains("Буферизация")
                || status.audioQuality.contains("Buffering")
                || BitPerfectLogMonitor.shared.isAwaitingInitialTrackFormatLock)
        let isLossy = !isAwaitingDecoder && (
            isExplicitLossyQuality
            || (isLockedOnThisTrack && !BitPerfectLogMonitor.shared.currentIsLossless)
        )
        let targetRate = isAwaitingDecoder
            ? max(44_100, AudioProcessTapService.shared.sampleRate)
            : (isLossy
                ? (liveMatchedRate ?? status.track?.sampleRate ?? 44_100)
                : (liveMatchedRate ?? cachedFmt.map { Int($0.sampleRate) } ?? status.track?.sampleRate ?? AudioProcessTapService.shared.sampleRate))
        let targetDepth = isAwaitingDecoder
            ? ((AudioProcessTapService.shared.bitDepth == 16) ? 16 : 24)
            : (isLossy
                ? 16
                : (liveMatchedDepth ?? cachedFmt?.bitDepth ?? status.track?.bitDepth ?? (targetRate >= 48_000 ? 24 : 16)))
        let spec = resolveExpectedOutboundStreamSpec(inputSampleRate: targetRate, bitDepth: targetDepth, renderer: renderer)

        let curPos = max(0.0, status.position)
        let curDur = max(status.duration, track.duration)
        let now = Date()
        let resolvedCatalogIdStr = catalogId ?? ""

        lock.lock()
        let titleAndArtistMatch = !curTitle.isEmpty && curTitle == lastTrackTitle && curArtist == lastTrackArtist
        let idsRepresentSameTrack = (curId == lastTrackId)
            || (!resolvedCatalogIdStr.isEmpty && resolvedCatalogIdStr == lastTrackCatalogId)
            || (!resolvedCatalogIdStr.isEmpty && resolvedCatalogIdStr == lastTrackId)
            || (!lastTrackCatalogId.isEmpty && curId == lastTrackCatalogId)
            || (curId == "0" || lastTrackId == "0")
        let isSameTrack = titleAndArtistMatch && idsRepresentSameTrack
        let hadPreviousTrack = (!lastTrackId.isEmpty || !lastTrackTitle.isEmpty)
        let prevPos = lastObservedTrackPosition
        let prevDur = lastObservedTrackDuration
        let prevPosDate = lastObservedTrackPositionDate
        let prevWasPlaying = lastObservedTrackWasPlaying
        let wasExplicitManualSkip = now.timeIntervalSince(lastManualDiscontinuityDate) < 6.0
        let pathMatches = lastSentStreamPath.isEmpty || lastSentStreamPath == spec.outPath
        let alreadySentSameStream = (
            lastSentStreamTitle == expectedFullTitle
            && lastSentStreamRate == spec.outRate
            && lastSentStreamDepth == spec.outDepth
            && pathMatches
            && now.timeIntervalSince(lastSentStreamDate) < 3.5
        )
        let outboundChanged = (!lastSentStreamPath.isEmpty && lastSentStreamPath != spec.outPath)
            || (lastSentStreamRate > 0 && lastSentStreamRate != spec.outRate)
            || (lastSentStreamDepth > 0 && lastSentStreamDepth != spec.outDepth)
        let hasMatchingInFlightFormatSwitch = !outboundChanged
            && pathMatches
            && lastSentStreamRate == spec.outRate
            && lastSentStreamDepth == spec.outDepth
            && inFlightAVTransportTransitionGen != 0
            && now.timeIntervalSince(lastSentStreamDate) < 2.5
        if isSameTrack {
            if !curId.isEmpty && curId != "0" {
                lastTrackId = curId
            }
            if !resolvedCatalogIdStr.isEmpty {
                lastTrackCatalogId = resolvedCatalogIdStr
            }
            if curPos > 0.0 || lastObservedTrackPosition == 0.0 {
                lastObservedTrackPosition = curPos
                lastObservedTrackPositionDate = now
            }
            lastObservedTrackWasPlaying = status.isPlaying
            if curDur > 0.0 {
                lastObservedTrackDuration = curDur
            }
        } else {
            lastTrackId = curId
            lastTrackCatalogId = resolvedCatalogIdStr
            lastTrackTitle = curTitle
            lastTrackArtist = curArtist
            lastObservedTrackPosition = curPos
            lastObservedTrackDuration = curDur
            lastObservedTrackPositionDate = now
            lastObservedTrackWasPlaying = status.isPlaying
            lastManualDiscontinuityDate = .distantPast
        }
        lock.unlock()

        let sdmNeedsTransitionResume = renderer.isSDMLink && SDMLinkTransportManager.shared.isInTransitionClockHold
        guard (!isSameTrack && !alreadySentSameStream) || sdmNeedsTransitionResume else { return }

        let elapsedSincePrevObs = (prevWasPlaying && prevPosDate > .distantPast)
            ? max(0.0, now.timeIntervalSince(prevPosDate))
            : 0.0
        let estimatedPrevPos = (prevDur > 0.0)
            ? min(prevDur, prevPos + elapsedSincePrevObs)
            : (prevPos + elapsedSincePrevObs)
        let wasNaturalTrackEnd = hadPreviousTrack && prevDur > 5.0 && estimatedPrevPos >= max(1.0, prevDur - 5.5)
        let hasLiveStreamNow = WebSocketServer.shared.hasActiveLiveStreamConnections
        let isSeamlessGaplessContinuation = !outboundChanged
            && !wasExplicitManualSkip
            && wasNaturalTrackEnd
            && !renderer.isBluOS
            && renderer.supportsNativeDSD
            && hasLiveStreamNow
            && !RoomAcousticService.shared.isTestSignalPlaying

        if renderer.isSDMLink {
            let wantGapless = !wasExplicitManualSkip && wasNaturalTrackEnd && !RoomAcousticService.shared.isTestSignalPlaying
            let shouldHoldForCrossRateNaturalTransition = outboundChanged
                && hadPreviousTrack
                && wantGapless
                && status.isPlaying
                && !PlaybackRouter.shared.isTestingEnvironment
            if shouldHoldForCrossRateNaturalTransition {
                if AudioEngineController.shared.acquireMusicTransportHoldForClockLockIfNeeded(forceRewindIntroIfNearStart: true) {
                    scheduleUPnPTransportHoldSafetyRelease()
                }
            }
            if spec.isNetworkDSP && (AudioProcessTapService.shared.sampleRate != spec.effectiveTapRate || AudioProcessTapService.shared.bitDepth != targetDepth) {
                AudioEngineController.shared.requestSourceSampleRateChange(Double(spec.effectiveTapRate))
            }
            lock.withLock {
                isExplicitlyPaused = false
                lastSentStreamRate = spec.outRate
                lastSentStreamDepth = spec.outDepth
                lastSentStreamPath = spec.outPath
                lastSentStreamTitle = expectedFullTitle
                lastSentStreamDate = Date()
            }
            SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                renderer: renderer,
                inputSampleRateHz: spec.effectiveTapRate,
                inputBitDepth: targetDepth,
                streamTitle: expectedFullTitle,
                isGaplessTrackContinuation: !outboundChanged && wantGapless,
                flushForSeek: !wantGapless
            )
            return
        }

        if AudioProcessTapService.shared.sampleRate != spec.effectiveTapRate || AudioProcessTapService.shared.bitDepth != targetDepth {
            if spec.isNetworkDSP {
                AudioEngineController.shared.requestSourceSampleRateChange(Double(spec.effectiveTapRate))
            }
            AudioProcessTapService.shared.setFormat(
                sampleRate: spec.effectiveTapRate,
                bitDepth: targetDepth,
                notifyEngineOnRateChange: !spec.isNetworkDSP
            )
        }

        if isSeamlessGaplessContinuation {
            lock.withLock {
                lastSentStreamTitle = expectedFullTitle
                lastSentStreamDate = Date()
            }
            NSLog("[DLNADiscovery] 🔗 Gapless Native DSP track continuation on \(renderer.friendlyName): '\(curArtist) - \(curTitle)' (\(spec.outPath) \(spec.outRate) Hz — preserving continuous ALSA clock lock)")
            return
        }

        if hasMatchingInFlightFormatSwitch && !wasExplicitManualSkip && !renderer.isBluOS && !RoomAcousticService.shared.isTestSignalPlaying {
            lock.withLock {
                lastSentStreamTitle = expectedFullTitle
            }
            if spec.isNetworkDSP {
                AudioEngineController.shared.requestDiscontinuityFlush()
            }
            NSLog("[DLNADiscovery] 🛡 Coalesced track-change notification for '\(curArtist) - \(curTitle)' into already-in-flight UPnP format switch (\(spec.outPath) \(spec.outRate) Hz)")
            return
        }

        lock.withLock {
            seekRefreshWorkItem?.cancel()
            seekRefreshWorkItem = nil
        }
        closeLiveStreamConnectionsForFormatSwitch()
        if spec.isNetworkDSP {
            AudioEngineController.shared.requestDiscontinuityFlush()
        }

        NSLog("[DLNADiscovery] 🎵 Track changed while streaming to \(renderer.friendlyName): '\(curArtist) - \(curTitle)' (source \(spec.effectiveTapRate) Hz / \(targetDepth)-bit -> \(spec.outPath) \(spec.outRate) Hz)")

        let (streamURL, imageURL, fullTitle, metadata) = resolveStreamAndImageURLs(sampleRate: spec.effectiveTapRate, bitDepth: targetDepth)
        dispatchSerializedUPnPStreamSwitch(
            renderer: renderer,
            shouldStopFirst: outboundChanged && hadPreviousTrack,
            holdMusicTransportForCrossRate: outboundChanged && status.isPlaying,
            streamURL: streamURL,
            metadata: metadata,
            imageURL: imageURL,
            title: fullTitle,
            shouldPlayIfPlaying: status.isPlaying && !renderer.isBluOS
        )
    }

    public func handleTrackFormatChanged(sampleRate: Int, bitDepth: Int = 16) {
        guard hasActiveRenderer else { return }
        guard let renderer = getActiveRenderer() else { return }
        let currentRate = AudioProcessTapService.shared.sampleRate
        let currentDepth = AudioProcessTapService.shared.bitDepth
        let (sentRate, sentDepth, sentPath) = lock.withLock { (lastSentStreamRate, lastSentStreamDepth, lastSentStreamPath) }

        guard sampleRate > 0, (bitDepth == 16 || bitDepth == 24) else { return }

        let spec = resolveExpectedOutboundStreamSpec(inputSampleRate: sampleRate, bitDepth: bitDepth, renderer: renderer)
        let effectiveTapRate = spec.effectiveTapRate
        let expectedOutRate = spec.outRate
        let expectedOutDepth = spec.outDepth
        let expectedOutPath = spec.outPath
        let isNetworkDSP = spec.isNetworkDSP

        let inputChanged = (effectiveTapRate != currentRate || bitDepth != currentDepth)
        let outboundStreamChanged = (expectedOutRate != sentRate || expectedOutDepth != sentDepth || (!sentPath.isEmpty && expectedOutPath != sentPath))
        guard inputChanged || outboundStreamChanged else { return }

        if outboundStreamChanged {
            lock.withLock {
                seekRefreshWorkItem?.cancel()
                seekRefreshWorkItem = nil
            }
            closeLiveStreamConnectionsForFormatSwitch()
        }
        if isNetworkDSP {
            AudioEngineController.shared.requestSourceSampleRateChange(Double(effectiveTapRate))
        }
        AudioProcessTapService.shared.setFormat(
            sampleRate: effectiveTapRate,
            bitDepth: bitDepth,
            notifyEngineOnRateChange: !isNetworkDSP
        )
        PlaybackStateStore.shared.invalidateStatusCache()

        guard outboundStreamChanged else {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            return
        }

        let status = MusicBridge.shared.getPlayerStatus()
        let hasLiveOutboundSession = !isRendererPausedOrStopped && (
            SDMLinkTransportManager.shared.hasActiveSession ||
            WebSocketServer.shared.hasActiveLiveStreamConnections
        )
        guard status.isPlaying || RoomAcousticService.shared.isTestSignalPlaying || hasLiveOutboundSession else {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            return
        }

        // Re-check outbound stream state under `lock` after `getPlayerStatus()` returns (`150–300 ms` AppleScript poll):
        // if `handleTrackChanged` concurrently switched the renderer to this exact format while `getPlayerStatus()`
        // was in flight, avoid a duplicate stream recreation and a second `0.19s -> 0.00s` transport hold!
        let (latestSentRate, latestSentDepth, latestSentPath) = lock.withLock {
            (lastSentStreamRate, lastSentStreamDepth, lastSentStreamPath)
        }
        let stillOutboundChanged = (
            expectedOutRate != latestSentRate
            || expectedOutDepth != latestSentDepth
            || (!latestSentPath.isEmpty && expectedOutPath != latestSentPath)
        )
        guard stillOutboundChanged else {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            return
        }

        markLocalAction()
        NSLog("[DLNADiscovery] 🎛️ Stream format changed to \(expectedOutPath) (\(expectedOutRate) Hz / \(expectedOutDepth)-bit, source \(effectiveTapRate) Hz) on \(renderer.friendlyName). Recreating stream...")

        if let curTrack = status.track {
            let cid = MusicKitManager.extractNumericCatalogId(from: curTrack) ?? ""
            lock.lock()
            lastTrackId = curTrack.id
            if !cid.isEmpty { lastTrackCatalogId = cid }
            lastTrackTitle = curTrack.name
            lastTrackArtist = curTrack.artist
            lock.unlock()
        }

        let hadPriorSentStream = (sentRate > 0 || !sentPath.isEmpty)
        let wasExplicitManualSkip = lock.withLock { Date().timeIntervalSince(lastManualDiscontinuityDate) < 6.0 }

        if renderer.isSDMLink {
            let fullTitle: String = {
                guard let t = status.track else { return "Apple Music" }
                return t.artist.isEmpty ? t.name : "\(t.artist) - \(t.name)"
            }()
            if hadPriorSentStream
                && outboundStreamChanged
                && !wasExplicitManualSkip
                && status.isPlaying
                && !RoomAcousticService.shared.isTestSignalPlaying
                && !PlaybackRouter.shared.isTestingEnvironment {
                if AudioEngineController.shared.acquireMusicTransportHoldForClockLockIfNeeded() {
                    scheduleUPnPTransportHoldSafetyRelease()
                }
            }
            lock.withLock {
                isExplicitlyPaused = false
                lastSentStreamRate = expectedOutRate
                lastSentStreamDepth = expectedOutDepth
                lastSentStreamPath = expectedOutPath
                lastSentStreamTitle = fullTitle
                lastSentStreamDate = Date()
            }
            SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                renderer: renderer,
                inputSampleRateHz: effectiveTapRate,
                inputBitDepth: bitDepth,
                streamTitle: fullTitle,
                isGaplessTrackContinuation: false,
                flushForSeek: false
            ) { _, _ in
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
            return
        }

        let (streamURL, imageURL, fullTitle, metadata) = resolveStreamAndImageURLs(sampleRate: effectiveTapRate, bitDepth: bitDepth)
        dispatchSerializedUPnPStreamSwitch(
            renderer: renderer,
            shouldStopFirst: hadPriorSentStream && outboundStreamChanged,
            holdMusicTransportForCrossRate: hadPriorSentStream && outboundStreamChanged && status.isPlaying && !RoomAcousticService.shared.isTestSignalPlaying,
            streamURL: streamURL,
            metadata: metadata,
            imageURL: imageURL,
            title: fullTitle,
            shouldPlayIfPlaying: !renderer.isBluOS
        ) { _, _ in
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }

    /// Переподключает живой UPnP-поток (`.dff` / `.dsf` / `.wav`) на активном Native-DSD рендерере
    /// при переключении режима DSP, кратности `DSD64..DSD512` или потолка `HQ NOS PCM`.
    public func refreshActiveRendererStreamForDSPChange() {
        guard hasActiveRenderer,
              let renderer = getActiveRenderer(),
              !renderer.isBluOS else { return }

        let (sentRate, sentDepth, sentPath) = lock.withLock { (lastSentStreamRate, lastSentStreamDepth, lastSentStreamPath) }
        let curTapFmt = AudioProcessTapService.shared.currentFormatSync()
        let spec = resolveExpectedOutboundStreamSpec(
            inputSampleRate: max(44_100, curTapFmt.sampleRate),
            bitDepth: curTapFmt.bitDepth,
            renderer: renderer
        )

        let changed = sentPath.isEmpty
            || spec.outPath != sentPath
            || spec.outRate != sentRate
            || spec.outDepth != sentDepth
        guard changed else { return }

        lock.withLock {
            seekRefreshWorkItem?.cancel()
            seekRefreshWorkItem = nil
        }
        closeLiveStreamConnectionsForFormatSwitch()
        let isPinkNoise = RoomAcousticService.shared.isTestSignalPlaying
        let status = MusicBridge.shared.getPlayerStatus()
        guard (status.isPlaying || isPinkNoise), (!isRendererPausedOrStopped || isPinkNoise) else { return }

        markLocalAction()
        let pinkTitle = isPinkNoise
            ? AMRLocalization.tr("AMR — Reference Pink Noise (Room EQ)", "AMR — Тестовый розовый шум (АЧХ)")
            : nil

        if renderer.isSDMLink {
            let sdmTitle: String = {
                if let pinkTitle { return pinkTitle }
                guard let t = status.track else { return "Apple Music" }
                return t.artist.isEmpty ? t.name : "\(t.artist) - \(t.name)"
            }()
            lock.withLock {
                isExplicitlyPaused = false
                lastSentStreamRate = spec.outRate
                lastSentStreamDepth = spec.outDepth
                lastSentStreamPath = spec.outPath
                lastSentStreamTitle = sdmTitle
                lastSentStreamDate = Date()
            }
            SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                renderer: renderer,
                inputSampleRateHz: spec.effectiveTapRate,
                inputBitDepth: curTapFmt.bitDepth,
                streamTitle: sdmTitle,
                isGaplessTrackContinuation: false,
                flushForSeek: true,
                forceReconfig: true
            )
            return
        }

        let (streamURL, imageURL, fullTitle, metadata) = resolveStreamAndImageURLs(overrideTitle: pinkTitle)
        dispatchSerializedUPnPStreamSwitch(
            renderer: renderer,
            shouldStopFirst: !sentPath.isEmpty || sentRate > 0,
            holdMusicTransportForCrossRate: false,
            streamURL: streamURL,
            metadata: metadata,
            imageURL: imageURL,
            title: fullTitle,
            shouldPlayIfPlaying: true
        )
    }

    /// Re-pushes the live WAV stream to the active DLNA/BluOS renderer after a user `Seek` or same-track `0:00` rewind
    /// so the streamer flushes its ~5s PCM buffer and plays from the new position immediately.
    public func refreshStreamAfterSeekIfNeeded() {
        guard hasActiveRenderer else { return }
        let seekPos = PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.seekTargetPosition ?? PlaybackStateStore.shared.lastKnownPosition
        }
        lock.withLock {
            lastObservedTrackPosition = max(0.0, seekPos)
            lastObservedTrackPositionDate = Date()
        }
        if getActiveRenderer()?.isSDMLink == true {
            SDMLinkTransportManager.shared.flushForSeekIfActive()
            return
        }
        lock.lock()
        seekRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.hasActiveRenderer else { return }
            let status = MusicBridge.shared.getPlayerStatus()
            guard status.isPlaying else { return }
            self.markLocalAction()
            self.play(forceStreamRefresh: true)
        }
        seekRefreshWorkItem = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    public func noteDLNALiveStreamClientDisconnected(sid: String?) {
        guard let sid = sid?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else { return }
        lock.withLock {
            if sid == activeStreamInstanceID {
                activeStreamLastClientDisconnectedAt = Date()
            }
        }
    }

    public func noteDLNALiveStreamConnected(sid: String?) {
        guard let sid = sid?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
            releaseUPnPTransportHoldIfNeeded()
            return
        }
        let matchesActiveSid = lock.withLock { sid == activeStreamInstanceID }
        if matchesActiveSid {
            releaseUPnPTransportHoldIfNeeded()
        }
        let now = Date()
        let shouldTriggerPrev: Bool = lock.withLock {
            guard sid == activeStreamInstanceID else { return false }
            if activeStreamFirstConnectedAt == nil {
                activeStreamFirstConnectedAt = now
                activeStreamLastClientDisconnectedAt = nil
                return false
            }
            guard let firstConn = activeStreamFirstConnectedAt,
                  let lastDisc = activeStreamLastClientDisconnectedAt else {
                return false
            }
            activeStreamLastClientDisconnectedAt = nil
            let streamAge = now.timeIntervalSince(firstConn)
            let reconnectGap = now.timeIntervalSince(lastDisc)
            let sinceLocal = now.timeIntervalSince(lastLocalActionDate)
            let sinceLastPrev = now.timeIntervalSince(lastBluOSPrevTriggerDate)
            guard !isExplicitlyPaused,
                  streamAge >= 1.5,
                  reconnectGap >= 0.002 && reconnectGap <= 0.45,
                  sinceLocal > 2.0,
                  sinceLastPrev > 1.2 else {
                return false
            }
            lastBluOSPrevTriggerDate = now
            return true
        }

        guard shouldTriggerPrev else { return }
        guard let renderer = getActiveRenderer(), renderer.isBluOS else { return }
        let (isUserPaused, cachedStatus) = PlaybackStateStore.shared.withLock {
            (PlaybackStateStore.shared.isUserPaused, PlaybackStateStore.shared.lastPlayerStatusCache?.status)
        }
        guard !isUserPaused else { return }
        if let s = cachedStatus, !s.isPlaying {
            return
        }

        NSLog("[DLNADiscovery] ⏮️ Detected BluOS stream restart (/Back Prev button) on %@ — triggering previousTrack!", renderer.friendlyName)
        markLocalAction()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let prevId = cachedStatus?.track?.id ?? ""
            let prevName = cachedStatus?.track?.name ?? ""
            _ = MusicBridge.shared.previousTrack(forceTrackChange: true)
            for delay in [0.2, 0.85, 1.6] {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
                    MusicBridge.shared.invalidateStatusCache()
                    let updated = MusicBridge.shared.getPlayerStatus()
                    UPnPMediaRendererServer.shared.notifySubscribers(status: updated, force: true)
                    WebSocketServer.shared.broadcastStatus(status: updated, includeQueue: true)
                    if delay == 0.2 && (updated.track?.id ?? "") == prevId && (updated.track?.name ?? "") == prevName && updated.isPlaying {
                        self?.refreshStreamAfterSeekIfNeeded()
                    }
                }
            }
        }
    }
}
