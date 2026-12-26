//
//  DLNADiscoveryManager+Transport.swift
//  AMRMac
//
//  AVTransport SOAP, RenderingControl SOAP, and BluOS HTTP transport/volume/mute
//  commands executed via BoundedNoRedirectHTTPClient with LAN SSRF verification.
//

import Foundation

extension DLNADiscoveryManager {
    public func sendAVTransportAction(action: String, bodyContent: String, completion: ((Bool, String) -> Void)? = nil) {
        guard let renderer = getActiveRenderer(),
              let controlURL = renderer.avTransportControlURL,
              Self.isAllowedLANRendererURL(controlURL) else {
            completion?(false, "No active DLNA renderer or valid controlURL")
            return
        }

        var request = URLRequest(url: controlURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 4.0
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")

        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
              <InstanceID>0</InstanceID>
              \(bodyContent)
            </u:\(action)>
          </s:Body>
        </s:Envelope>
        """
        request.httpBody = Data(envelope.utf8)

        BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 256 * 1024) { data, response, error in
            if let error = error {
                NSLog("[DLNADiscovery] ❌ SOAP %@ failed on %@: %@", action, renderer.friendlyName, error.localizedDescription)
                completion?(false, error.localizedDescription)
                return
            }
            let respStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let statusCode = response?.statusCode ?? 200
            let hasSoapFault = respStr.contains(":Fault>") || respStr.contains("<Fault>")
            guard (200..<300).contains(statusCode) && !hasSoapFault else {
                NSLog("[DLNADiscovery] ❌ SOAP %@ rejected on %@ (HTTP %d): %@", action, renderer.friendlyName, statusCode, respStr)
                completion?(false, respStr.isEmpty ? "HTTP \(statusCode)" : respStr)
                return
            }
            NSLog("[DLNADiscovery] ✅ SOAP %@ succeeded on %@", action, renderer.friendlyName)
            completion?(true, respStr)
        }
    }

    public func play(forceStreamRefresh: Bool = false, completion: ((Bool, String) -> Void)? = nil) {
        markLocalAction()
        lock.withLock {
            isExplicitlyPaused = false
            lastObservedTrackPositionDate = Date()
            lastObservedTrackWasPlaying = true
        }
        guard let renderer = getActiveRenderer() else {
            completion?(false, "No active renderer")
            return
        }
        if !PlaybackRouter.shared.isTestingEnvironment {
            AudioProcessTapService.shared.startCapture()
        }
        if renderer.isSDMLink {
            refreshSDMLinkLiveCapabilitiesIfNeeded(for: renderer, force: false)
            let status = MusicBridge.shared.getPlayerStatus()
            let isPinkNoise = RoomAcousticService.shared.isTestSignalPlaying
            let isLiveLocked = BitPerfectLogMonitor.shared.isLockedTrackMatching(
                artist: status.track?.artist ?? "",
                title: status.track?.name ?? "",
                catalogId: status.track.flatMap { MusicKitManager.extractNumericCatalogId(from: $0) }
            )
            let isLossy = !isPinkNoise && (
                status.audioQuality.contains("AAC")
                || status.audioQuality.contains("MP3")
                || (isLiveLocked && !BitPerfectLogMonitor.shared.currentIsLossless)
            )
            let detectedRate = isLiveLocked ? BitPerfectLogMonitor.shared.currentDetectedSampleRate.map { Int($0.rounded()) } : nil
            let detectedDepth = isLiveLocked ? BitPerfectLogMonitor.shared.currentDetectedBitDepth : nil
            let preferredRate = isLiveLocked ? (detectedRate ?? status.track?.sampleRate) : status.track?.sampleRate
            let preferredDepth = isLiveLocked ? (detectedDepth ?? status.track?.bitDepth) : status.track?.bitDepth
            let rawRate = isLossy
                ? (preferredRate ?? 44_100)
                : (preferredRate ?? max(44_100, AudioProcessTapService.shared.sampleRate))
            let depth = isLossy
                ? 16
                : (preferredDepth ?? (rawRate >= 48_000 ? 24 : 16))
            let fullTitle: String = {
                if isPinkNoise {
                    return AMRLocalization.tr("AMR — Reference Pink Noise (Room EQ)", "AMR — Тестовый розовый шум (АЧХ)")
                }
                guard let t = status.track else { return "Apple Music" }
                return t.artist.isEmpty ? t.name : "\(t.artist) - \(t.name)"
            }()
            let spec = resolveExpectedOutboundStreamSpec(inputSampleRate: rawRate, bitDepth: depth, renderer: renderer)
            lock.withLock {
                lastSentStreamRate = spec.outRate
                lastSentStreamDepth = spec.outDepth
                lastSentStreamPath = spec.outPath
                lastSentStreamTitle = fullTitle
                lastSentStreamDate = Date()
            }
            SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                renderer: renderer,
                inputSampleRateHz: spec.effectiveTapRate,
                inputBitDepth: depth,
                streamTitle: fullTitle,
                isGaplessTrackContinuation: false,
                flushForSeek: forceStreamRefresh,
                forceReconfig: forceStreamRefresh
            ) { [weak self] ok, msg in
                if ok || PlaybackRouter.shared.isTestingEnvironment || renderer.avTransportControlURL == nil {
                    completion?(ok, msg)
                } else if let self {
                    // Graceful UPnP HTTP fallback if TCP :49153 was unreachable on a dual-stack endpoint
                    let (streamURL, imageURL, fbTitle, metadata) = self.resolveStreamAndImageURLs()
                    self.setAVTransportURI(uri: streamURL, metadata: metadata, imageURL: imageURL, title: fbTitle) { upnpOK, upnpMsg in
                        if upnpOK {
                            self.sendAVTransportAction(action: "Play", bodyContent: "<Speed>1</Speed>", completion: completion)
                        } else {
                            completion?(false, upnpMsg)
                        }
                    }
                }
            }
            return
        }

        if renderer.isBluOS {
            if forceStreamRefresh {
                closeLiveStreamConnectionsForFormatSwitch()
            }
            let (streamURL, imageURL, fullTitle, metadata) = resolveStreamAndImageURLs()
            setAVTransportURI(uri: streamURL, metadata: metadata, imageURL: imageURL, title: fullTitle, completion: completion)
        } else {
            let (hasSentStream, sentRate, sentDepth, sentPath, sentTitle) = lock.withLock {
                (
                    lastSentStreamDate != Date.distantPast,
                    lastSentStreamRate,
                    lastSentStreamDepth,
                    lastSentStreamPath,
                    lastSentStreamTitle
                )
            }
            let hasLiveSubscriber = PlaybackRouter.shared.isTestingEnvironment || WebSocketServer.shared.hasActiveLiveStreamConnections
            let curTapFmt = AudioProcessTapService.shared.currentFormatSync()
            let spec = resolveExpectedOutboundStreamSpec(
                inputSampleRate: max(44_100, curTapFmt.sampleRate),
                bitDepth: curTapFmt.bitDepth,
                renderer: renderer
            )
            let cachedTrack = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.lastPlayerStatusCache?.status.track }
            let curTitle: String = {
                guard let t = cachedTrack else { return "" }
                return t.artist.isEmpty ? t.name : "\(t.artist) - \(t.name)"
            }()
            let formatOrTrackChanged = (!sentPath.isEmpty && sentPath != spec.outPath)
                || (sentRate > 0 && sentRate != spec.outRate)
                || (sentDepth > 0 && sentDepth != spec.outDepth)
                || (!sentTitle.isEmpty && !curTitle.isEmpty && sentTitle != curTitle)

            if forceStreamRefresh || !hasSentStream || !hasLiveSubscriber || formatOrTrackChanged {
                if forceStreamRefresh || formatOrTrackChanged {
                    closeLiveStreamConnectionsForFormatSwitch()
                    AudioEngineController.shared.requestDiscontinuityFlush()
                }
                let (streamURL, imageURL, fullTitle, metadata) = resolveStreamAndImageURLs()
                let rateOrPathChanged = hasSentStream && (
                    (!sentPath.isEmpty && sentPath != spec.outPath)
                    || (sentRate > 0 && sentRate != spec.outRate)
                    || (sentDepth > 0 && sentDepth != spec.outDepth)
                )
                dispatchSerializedUPnPStreamSwitch(
                    renderer: renderer,
                    shouldStopFirst: rateOrPathChanged,
                    holdMusicTransportForCrossRate: false,
                    streamURL: streamURL,
                    metadata: metadata,
                    imageURL: imageURL,
                    title: fullTitle,
                    shouldPlayIfPlaying: false,
                    forcePlay: true,
                    completion: completion
                )
            } else {
                sendAVTransportAction(action: "Play", bodyContent: "<Speed>1</Speed>", completion: completion)
            }
        }
    }

    /// Отправляет команду `AVTransport:1#Play` сразу после уже выполненного `SetAVTransportURI`,
    /// не создавая повторный `SetAVTransportURI` до подключения HTTP-клиента `MPD / upmpdcli`.
    public func sendTransportPlayOnly(completion: ((Bool, String) -> Void)? = nil) {
        markLocalAction()
        lock.withLock {
            isExplicitlyPaused = false
            lastObservedTrackPositionDate = Date()
            lastObservedTrackWasPlaying = true
        }
        guard let renderer = getActiveRenderer() else {
            completion?(false, "No active renderer")
            return
        }
        if !PlaybackRouter.shared.isTestingEnvironment {
            AudioProcessTapService.shared.startCapture()
        }
        if PlaybackRouter.shared.isTestingEnvironment || renderer.isBluOS {
            completion?(true, "ok")
            return
        }
        if renderer.isSDMLink {
            if SDMLinkTransportManager.shared.hasActiveSession {
                completion?(true, "ok")
            } else {
                play(forceStreamRefresh: false, completion: completion)
            }
            return
        }
        sendAVTransportAction(action: "Play", bodyContent: "<Speed>1</Speed>", completion: completion)
    }

    public func pause(completion: ((Bool, String) -> Void)? = nil) {
        markLocalAction()
        let now = Date()
        lock.withLock {
            if lastObservedTrackWasPlaying && lastObservedTrackPositionDate > .distantPast {
                let elapsed = max(0.0, now.timeIntervalSince(lastObservedTrackPositionDate))
                lastObservedTrackPosition = (lastObservedTrackDuration > 0.0)
                    ? min(lastObservedTrackDuration, lastObservedTrackPosition + elapsed)
                    : (lastObservedTrackPosition + elapsed)
            }
            lastObservedTrackPositionDate = now
            lastObservedTrackWasPlaying = false
            isExplicitlyPaused = true
        }
        guard let renderer = getActiveRenderer() else {
            completion?(false, "No active renderer")
            return
        }
        if PlaybackRouter.shared.isTestingEnvironment {
            completion?(true, "test")
            return
        }
        if renderer.isSDMLink {
            if SDMLinkTransportManager.shared.hasConnectedOrHeldSession
                || !WebSocketServer.shared.hasActiveLiveStreamConnections
                || renderer.avTransportControlURL == nil {
                SDMLinkTransportManager.shared.pauseWithClockHold(completion: completion)
                return
            }
        }
        if renderer.isBluOS, let base = renderer.bluOSBaseURL {
            sendBluOSCommand(endpoint: "Pause", base: base, completion: completion)
        } else {
            sendAVTransportAction(action: "Pause", bodyContent: "", completion: completion)
        }
    }

    public func stop(completion: ((Bool, String) -> Void)? = nil) {
        markLocalAction()
        lock.withLock {
            lastObservedTrackWasPlaying = false
            lastObservedTrackPositionDate = Date()
            isExplicitlyPaused = true
        }
        guard let renderer = getActiveRenderer() else {
            completion?(false, "No active renderer")
            return
        }
        if PlaybackRouter.shared.isTestingEnvironment {
            completion?(true, "test")
            return
        }
        if renderer.isSDMLink {
            if SDMLinkTransportManager.shared.hasConnectedOrHeldSession
                || !WebSocketServer.shared.hasActiveLiveStreamConnections
                || renderer.avTransportControlURL == nil {
                SDMLinkTransportManager.shared.stopSession(sendEOS: true, completion: completion)
                return
            }
        }
        if renderer.isBluOS, let base = renderer.bluOSBaseURL {
            sendBluOSCommand(endpoint: "Pause", base: base, completion: completion)
        } else {
            sendAVTransportAction(action: "Stop", bodyContent: "", completion: completion)
        }
    }

    internal func stopSpecificRenderer(_ renderer: DiscoveredDLNARenderer) {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return }
        if renderer.isSDMLink {
            let hadSDMSession = SDMLinkTransportManager.shared.hasConnectedOrHeldSession
            SDMLinkTransportManager.shared.stopSession(sendEOS: true)
            if hadSDMSession || renderer.avTransportControlURL == nil {
                return
            }
        }
        if renderer.isBluOS, let base = renderer.bluOSBaseURL {
            sendBluOSCommand(endpoint: "Pause", base: base, completion: nil)
        } else if let controlURL = renderer.avTransportControlURL, Self.isAllowedLANRendererURL(controlURL) {
            var request = URLRequest(url: controlURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 3.0
            request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            request.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#Stop\"", forHTTPHeaderField: "SOAPACTION")
            let envelope = """
            <?xml version="1.0" encoding="utf-8"?>
            <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
              <s:Body>
                <u:Stop xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
                  <InstanceID>0</InstanceID>
                </u:Stop>
              </s:Body>
            </s:Envelope>
            """
            request.httpBody = Data(envelope.utf8)
            BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 64 * 1024) { _, _, _ in }
        }
    }

    public func stopPlayback(completion: ((Bool, String) -> Void)? = nil) {
        stop(completion: completion)
    }

    public func pausePlayback(completion: ((Bool, String) -> Void)? = nil) {
        pause(completion: completion)
    }

    public func startPlayback(completion: ((Bool, String) -> Void)? = nil) {
        play(completion: completion)
    }

    public func setVolume(_ level: Int, completion: ((Bool, String) -> Void)? = nil) {
        let clamped = max(0, min(100, level))
        let isTestEnv = PlaybackRouter.shared.isTestingEnvironment
        var scheduledWork: DispatchWorkItem?
        var didClearMute = false
        lock.lock()
        lastLocalVolumeCommandDate = Date()
        if let uid = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) {
            let cleanId = uid.hasPrefix("dlna:") ? String(uid.dropFirst(5)) : uid
            rendererVolumesByUID[cleanId] = clamped
            if clamped > 0 && rendererMutedState {
                rendererMutedState = false
                didClearMute = true
            }
            if !isTestEnv {
                AppStorageProvider.shared.set(rendererVolumesByUID, forKey: Self.rendererVolumesDefaultsKey)
            }
        }
        let supersededCompletion = pendingVolumeCompletion
        pendingVolumeCompletion = nil
        pendingVolumeWorkItem?.cancel()
        if isTestEnv {
            pendingVolumeWorkItem = nil
        } else {
            pendingVolumeCompletion = completion
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let cb: ((Bool, String) -> Void)? = self.lock.withLock {
                    let stored = self.pendingVolumeCompletion
                    self.pendingVolumeCompletion = nil
                    self.pendingVolumeWorkItem = nil
                    return stored
                }
                self.dispatchImmediateRendererVolume(clamped, completion: cb)
            }
            pendingVolumeWorkItem = work
            scheduledWork = work
        }
        lock.unlock()

        supersededCompletion?(true, "superseded")
        if didClearMute,
           !CoreAudioDeviceManager.shared.isMutingGuardActive,
           !PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isDLNAMuted }) {
            AudioProcessTapService.shared.setMutingGuardZeroFill(false)
        }

        PlaybackStateStore.shared.invalidateStatusCache()
        if let work = scheduledWork {
            queue.asyncAfter(deadline: .now() + 0.045, execute: work)
        } else {
            completion?(true, "test")
        }
    }

    private func dispatchImmediateRendererVolume(_ clamped: Int, completion: ((Bool, String) -> Void)?) {
        guard let renderer = getActiveRenderer() else {
            completion?(false, "No active renderer")
            return
        }
        if PlaybackRouter.shared.isTestingEnvironment {
            completion?(true, "test")
            return
        }
        if renderer.isBluOS, let base = renderer.bluOSBaseURL {
            let endpoint = (clamped > 0) ? "Volume?level=\(clamped)&mute=0" : "Volume?level=0"
            guard let url = URL(string: "\(base.absoluteString)/\(endpoint)"),
                  Self.isAllowedLANRendererURL(url) else {
                completion?(false, "Invalid BluOS URL")
                return
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 2.0
            BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 128 * 1024) { [weak self] data, response, error in
                guard let self = self else {
                    completion?(false, "Released")
                    return
                }
                if let error = error {
                    self.fetchBluOSRendererVolumeOnce(renderer: renderer)
                    completion?(false, error.localizedDescription)
                    return
                }
                let respStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let code = response?.statusCode ?? 0
                let ok = (200...299).contains(code)
                if ok {
                    self.lock.withLock { self.lastLocalVolumeCommandDate = Date() }
                } else {
                    self.fetchBluOSRendererVolumeOnce(renderer: renderer)
                }
                completion?(ok, respStr)
            }
        } else if let controlURL = renderer.renderingControlURL, Self.isAllowedLANRendererURL(controlURL) {
            var request = URLRequest(url: controlURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 2.5
            request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            request.setValue("\"urn:schemas-upnp-org:service:RenderingControl:1#SetVolume\"", forHTTPHeaderField: "SOAPACTION")
            let envelope = """
            <?xml version="1.0" encoding="utf-8"?>
            <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
              <s:Body>
                <u:SetVolume xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1">
                  <InstanceID>0</InstanceID>
                  <Channel>Master</Channel>
                  <DesiredVolume>\(clamped)</DesiredVolume>
                </u:SetVolume>
              </s:Body>
            </s:Envelope>
            """
            request.httpBody = Data(envelope.utf8)
            BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 128 * 1024) { [weak self] data, response, error in
                guard let self = self else {
                    completion?(false, "Released")
                    return
                }
                if let error = error {
                    self.fetchUPnPRendererVolume(renderer: renderer, ignoreSuppressionWindow: true)
                    completion?(false, error.localizedDescription)
                    return
                }
                let respStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let statusCode = response?.statusCode ?? 200
                let hasSoapFault = respStr.contains(":Fault>") || respStr.contains("<Fault>")
                let ok = (200..<300).contains(statusCode) && !hasSoapFault
                if ok {
                    self.lock.withLock { self.lastLocalVolumeCommandDate = Date() }
                } else {
                    self.fetchUPnPRendererVolume(renderer: renderer, ignoreSuppressionWindow: true)
                }
                completion?(ok, respStr)
            }
        } else if renderer.isSDMLink {
            completion?(true, "sdmlink-fixed-0db")
        } else {
            completion?(false, "No RenderingControl URL")
        }
    }

    internal func fetchBluOSRendererVolumeOnce(renderer: DiscoveredDLNARenderer) {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              renderer.isBluOS,
              let base = renderer.bluOSBaseURL,
              let url = URL(string: "\(base.absoluteString)/Volume"),
              Self.isAllowedLANRendererURL(url) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 2.0
        let rendererID = renderer.id
        BoundedNoRedirectHTTPClient.shared.fetch(request: req, maxBytes: 128 * 1024) { [weak self] data, response, _ in
            guard let self = self,
                  let d = data,
                  let statusCode = response?.statusCode,
                  (200...299).contains(statusCode),
                  let xml = String(data: d, encoding: .utf8) else {
                return
            }
            self.handleBluOSVolumeFromXML(xml: xml, rendererID: rendererID, ignoreSuppressionWindow: true)
        }
    }

    internal func fetchUPnPRendererVolume(renderer: DiscoveredDLNARenderer, ignoreSuppressionWindow: Bool = false) {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              let controlURL = renderer.renderingControlURL,
              Self.isAllowedLANRendererURL(controlURL) else { return }
        var request = URLRequest(url: controlURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 2.5
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-upnp-org:service:RenderingControl:1#GetVolume\"", forHTTPHeaderField: "SOAPACTION")
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:GetVolume xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1">
              <InstanceID>0</InstanceID>
              <Channel>Master</Channel>
            </u:GetVolume>
          </s:Body>
        </s:Envelope>
        """
        request.httpBody = Data(envelope.utf8)
        let rendererID = renderer.id
        BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 128 * 1024) { [weak self] data, response, _ in
            guard let self = self,
                  let d = data,
                  let statusCode = response?.statusCode,
                  (200..<300).contains(statusCode),
                  let xml = String(data: d, encoding: .utf8),
                  let volStr = self.extractXMLTagValue(tag: "CurrentVolume", from: xml),
                  let parsedVol = Int(volStr.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return
            }
            let clamped = max(0, min(100, parsedVol))
            var changed = false
            self.lock.lock()
            if ignoreSuppressionWindow || Date().timeIntervalSince(self.lastLocalVolumeCommandDate) > 3.0 {
                if self.rendererVolumesByUID[rendererID] != clamped {
                    self.rendererVolumesByUID[rendererID] = clamped
                    AppStorageProvider.shared.set(self.rendererVolumesByUID, forKey: Self.rendererVolumesDefaultsKey)
                    changed = true
                }
            }
            self.lock.unlock()
            if changed {
                PlaybackStateStore.shared.invalidateStatusCache()
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
        }
    }

    public func setMute(_ mute: Bool, completion: ((Bool, String) -> Void)? = nil) {
        markLocalAction()
        lock.lock()
        lastLocalVolumeCommandDate = Date()
        rendererMutedState = mute
        lock.unlock()
        PlaybackStateStore.shared.invalidateStatusCache()
        guard let renderer = getActiveRenderer() else {
            if !mute,
               !CoreAudioDeviceManager.shared.isMutingGuardActive,
               !PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isDLNAMuted }) {
                AudioProcessTapService.shared.setMutingGuardZeroFill(false)
            }
            completion?(false, "No active renderer")
            return
        }
        if mute && !renderer.isBluOS && (renderer.supportsNativeDSD || renderer.isSDMLink) {
            // ALSA Native DSD / SDM-Link direct hw: operates at fixed 0 dB without PCM mixer — feed digital zero frames into SDM/NOS/Tap
            AudioProcessTapService.shared.setMutingGuardZeroFill(true)
        } else if !mute,
                  !CoreAudioDeviceManager.shared.isMutingGuardActive,
                  !PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isDLNAMuted }) {
            AudioProcessTapService.shared.setMutingGuardZeroFill(false)
        }
        if PlaybackRouter.shared.isTestingEnvironment {
            completion?(true, "test")
            return
        }
        if renderer.isBluOS, let base = renderer.bluOSBaseURL {
            sendBluOSCommand(endpoint: "Volume?mute=\(mute ? 1 : 0)", base: base, completion: completion)
        } else if let controlURL = renderer.renderingControlURL, Self.isAllowedLANRendererURL(controlURL) {
            var request = URLRequest(url: controlURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 4.0
            request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            request.setValue("\"urn:schemas-upnp-org:service:RenderingControl:1#SetMute\"", forHTTPHeaderField: "SOAPACTION")
            let desiredMute = mute ? "1" : "0"
            let envelope = """
            <?xml version="1.0" encoding="utf-8"?>
            <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
              <s:Body>
                <u:SetMute xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1">
                  <InstanceID>0</InstanceID>
                  <Channel>Master</Channel>
                  <DesiredMute>\(desiredMute)</DesiredMute>
                </u:SetMute>
              </s:Body>
            </s:Envelope>
            """
            request.httpBody = Data(envelope.utf8)
            BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 128 * 1024) { data, response, error in
                if let error = error {
                    completion?(false, error.localizedDescription)
                    return
                }
                let respStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let statusCode = response?.statusCode ?? 200
                let hasSoapFault = respStr.contains(":Fault>") || respStr.contains("<Fault>")
                guard (200..<300).contains(statusCode) && !hasSoapFault else {
                    completion?(false, respStr.isEmpty ? "HTTP \(statusCode)" : respStr)
                    return
                }
                completion?(true, respStr)
            }
        } else if renderer.isSDMLink {
            completion?(true, "sdmlink-zero-fill-mute")
        } else {
            completion?(false, "No RenderingControl URL")
        }
    }

    /// Atomically reserves the new outbound UPnP stream signature (`lastSentStreamPath/Rate/Depth/Title`) under `lock`,
    /// cancels any superseded in-flight SOAP transition via `avTransportTransitionGeneration`, optionally holds & rewinds
    /// `Music.app` across cross-rate ALSA teardown (`22.5792 <-> 24.576 MHz`, `705.6 <-> 768.0 kHz`, `44.1 <-> 48..192 kHz`),
    /// and issues `AVTransport:Stop -> SetAVTransportURI -> Play` so `upmpdcli / MPD` closes its prior ALSA `hw_params` cleanly.
    internal func dispatchSerializedUPnPStreamSwitch(
        renderer: DiscoveredDLNARenderer,
        shouldStopFirst: Bool,
        holdMusicTransportForCrossRate: Bool,
        streamURL: String,
        metadata: String,
        imageURL: String?,
        title: String,
        shouldPlayIfPlaying: Bool,
        forcePlay: Bool = false,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        let useStopBase = shouldStopFirst
            && !renderer.isBluOS
            && (!PlaybackRouter.shared.isTestingEnvironment || allowTransportStopBeforeSwitchInTesting)
        let (transitionGen, useStop): (UInt64, Bool) = lock.withLock {
            avTransportTransitionGeneration &+= 1
            let inheritedPendingStop = inFlightTransitionPendingStop
                && !renderer.isBluOS
                && (!PlaybackRouter.shared.isTestingEnvironment || allowTransportStopBeforeSwitchInTesting)
            let effectiveStop = useStopBase || inheritedPendingStop
            inFlightAVTransportTransitionGen = avTransportTransitionGeneration
            inFlightTransitionPendingStop = effectiveStop
            if let uriComps = URLComponents(string: streamURL) {
                let parsedPath = uriComps.path
                let qItems = uriComps.queryItems ?? []
                let parsedRate = qItems.first(where: { $0.name == "rate" })?.value.flatMap { Int($0) }
                let parsedBits = qItems.first(where: { $0.name == "bits" || $0.name == "depth" })?.value.flatMap { Int($0) }
                if !parsedPath.isEmpty { lastSentStreamPath = parsedPath }
                if let r = parsedRate { lastSentStreamRate = r }
                if let b = parsedBits {
                    lastSentStreamDepth = b
                } else if parsedPath.hasSuffix(".dff") || parsedPath.hasSuffix(".dsf") {
                    lastSentStreamDepth = 1
                }
            }
            if !title.isEmpty {
                lastSentStreamTitle = title
            }
            isExplicitlyPaused = false
            lastSentStreamDate = Date()
            return (avTransportTransitionGeneration, effectiveStop)
        }

        if holdMusicTransportForCrossRate && !renderer.isBluOS && !PlaybackRouter.shared.isTestingEnvironment {
            let didHold = AudioEngineController.shared.acquireMusicTransportHoldForClockLockIfNeeded()
            if didHold {
                scheduleUPnPTransportHoldSafetyRelease()
            }
        }

        let finishInFlightIfCurrent: @Sendable (Bool, String) -> Void = { [weak self] ok, resp in
            self?.lock.withLock {
                if self?.inFlightAVTransportTransitionGen == transitionGen {
                    self?.inFlightAVTransportTransitionGen = 0
                    self?.inFlightTransitionPendingStop = false
                }
            }
            completion?(ok, resp)
        }

        let performSetAndPlay: () -> Void = { [weak self] in
            guard let self = self else { return }
            let stillCurrent = self.lock.withLock {
                if self.avTransportTransitionGeneration == transitionGen {
                    self.inFlightTransitionPendingStop = false
                    return true
                }
                return false
            }
            guard stillCurrent else {
                completion?(false, "Superseded by newer UPnP stream transition")
                return
            }
            self.setAVTransportURI(uri: streamURL, metadata: metadata, imageURL: imageURL, title: title) { [weak self] success, msg in
                guard let self = self else { return }
                let stillLatest = self.lock.withLock { self.avTransportTransitionGeneration == transitionGen }
                guard stillLatest else {
                    completion?(false, "Superseded by newer UPnP stream transition")
                    return
                }
                guard success else {
                    self.releaseUPnPTransportHoldIfNeeded()
                    finishInFlightIfCurrent(false, msg)
                    return
                }
                if renderer.isBluOS {
                    finishInFlightIfCurrent(true, msg)
                    return
                }
                if forcePlay {
                    self.sendAVTransportAction(action: "Play", bodyContent: "<Speed>1</Speed>", completion: finishInFlightIfCurrent)
                } else if shouldPlayIfPlaying {
                    let isHeldForSwitch = AudioEngineController.shared.isHoldingTransportForHardwareClockLock
                        && !PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isUserPaused })
                    let latestStatus = MusicBridge.shared.getPlayerStatus()
                    if latestStatus.isPlaying || isHeldForSwitch || RoomAcousticService.shared.isTestSignalPlaying {
                        self.sendTransportPlayOnly(completion: finishInFlightIfCurrent)
                    } else {
                        self.releaseUPnPTransportHoldIfNeeded()
                        finishInFlightIfCurrent(true, msg)
                    }
                } else {
                    self.releaseUPnPTransportHoldIfNeeded()
                    finishInFlightIfCurrent(true, msg)
                }
            }
        }

        if useStop {
            sendAVTransportAction(action: "Stop", bodyContent: "") { _, _ in
                performSetAndPlay()
            }
        } else {
            performSetAndPlay()
        }
    }

    internal func scheduleUPnPTransportHoldSafetyRelease(afterSeconds: TimeInterval = 1.35) {
        lock.withLock {
            upnpHoldSafetyWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.releaseUPnPTransportHoldIfNeeded()
            }
            upnpHoldSafetyWorkItem = item
            queue.asyncAfter(deadline: .now() + afterSeconds, execute: item)
        }
    }

    internal func releaseUPnPTransportHoldIfNeeded() {
        lock.withLock {
            upnpHoldSafetyWorkItem?.cancel()
            upnpHoldSafetyWorkItem = nil
        }
        AudioProcessTapService.shared.clearTransientCrossGridBoundaryMute()
        AudioEngineController.shared.releaseMusicTransportHoldAfterClockLockIfNeeded()
    }

    public func setAVTransportURI(
        uri: String,
        metadata: String = "",
        imageURL: String? = nil,
        title: String? = nil,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        markLocalAction()
        guard let renderer = getActiveRenderer() else {
            completion?(false, "No active renderer")
            return
        }
        if let uriComps = URLComponents(string: uri) {
            let parsedPath = uriComps.path
            let qItems = uriComps.queryItems ?? []
            let parsedRate = qItems.first(where: { $0.name == "rate" })?.value.flatMap { Int($0) }
            let parsedBits = qItems.first(where: { $0.name == "bits" || $0.name == "depth" })?.value.flatMap { Int($0) }
            lock.lock()
            if !parsedPath.isEmpty { lastSentStreamPath = parsedPath }
            if let r = parsedRate { lastSentStreamRate = r }
            if let b = parsedBits {
                lastSentStreamDepth = b
            } else if parsedPath.hasSuffix(".dff") || parsedPath.hasSuffix(".dsf") {
                lastSentStreamDepth = 1
            }
            if let t = title, !t.isEmpty { lastSentStreamTitle = t }
            isExplicitlyPaused = false
            lastSentStreamDate = Date()
            lock.unlock()
        }
        if PlaybackRouter.shared.isTestingEnvironment {
            completion?(true, "test")
            return
        }
        if renderer.isBluOS, let base = renderer.bluOSBaseURL {
            var comps = URLComponents(string: "\(base.absoluteString)/Play")
            var queryItems: [URLQueryItem] = [URLQueryItem(name: "url", value: uri)]
            if let t = title, !t.isEmpty {
                // BluOS firmware ignores title2/title3 for service=http custom URLs and only displays title1
                queryItems.append(URLQueryItem(name: "title1", value: t))
            }
            if let img = imageURL, !img.isEmpty {
                queryItems.append(URLQueryItem(name: "image", value: img))
            }
            comps?.queryItems = queryItems
            guard let url = comps?.url, Self.isAllowedLANRendererURL(url) else {
                completion?(false, "Invalid BluOS URL")
                return
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 4.0
            BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 256 * 1024) { data, response, error in
                if let error = error {
                    NSLog("[DLNADiscovery] ❌ BluOS Play failed: %@", error.localizedDescription)
                    completion?(false, error.localizedDescription)
                    return
                }
                let respStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let statusCode = response?.statusCode ?? 0
                guard (200...299).contains(statusCode) else {
                    NSLog("[DLNADiscovery] ❌ BluOS Play rejected (HTTP %d): %@", statusCode, respStr)
                    completion?(false, respStr.isEmpty ? "HTTP \(statusCode)" : respStr)
                    return
                }
                NSLog("[DLNADiscovery] ✅ BluOS Play succeeded: %@", url.absoluteString)
                completion?(true, respStr)
            }
        } else {
            let escapedURI = Self.escapeXMLText(uri)
            let escapedMeta = Self.escapeXMLText(metadata)
            let body = "<CurrentURI>\(escapedURI)</CurrentURI><CurrentURIMetaData>\(escapedMeta)</CurrentURIMetaData>"
            sendAVTransportAction(action: "SetAVTransportURI", bodyContent: body) { [weak self] success, respMsg in
                if !success,
                   let self = self,
                   (respMsg.contains("701") || respMsg.localizedCaseInsensitiveContains("Transition not available")) {
                    NSLog("[DLNADiscovery] ⚠️ SetAVTransportURI returned 701 (Transition not available) — issuing Stop and retrying once...")
                    self.sendAVTransportAction(action: "Stop", bodyContent: "") { _, _ in
                        self.sendAVTransportAction(action: "SetAVTransportURI", bodyContent: body, completion: completion)
                    }
                    return
                }
                completion?(success, respMsg)
            }
        }
    }

    internal static func escapeXMLText(_ raw: String) -> String {
        let xml10Clean = String(raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v == 0x09 || v == 0x0A || v == 0x0D || (v >= 0x20 && v <= 0xD7FF) || (v >= 0xE000 && v <= 0xFFFD) || (v >= 0x10000 && v <= 0x10FFFF)
        })
        return xml10Clean
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    public func sendBluOSCommand(endpoint: String, base: URL, completion: ((Bool, String) -> Void)? = nil) {
        if PlaybackRouter.shared.isTestingEnvironment {
            completion?(true, "test")
            return
        }
        guard let url = URL(string: "\(base.absoluteString)/\(endpoint)"),
              Self.isAllowedLANRendererURL(url) else {
            completion?(false, "Invalid BluOS URL")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 4.0
        BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 256 * 1024) { data, response, error in
            if let error = error {
                NSLog("[DLNADiscovery] ❌ BluOS %@ failed: %@", endpoint, error.localizedDescription)
                completion?(false, error.localizedDescription)
                return
            }
            let respStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let statusCode = response?.statusCode ?? 0
            guard (200...299).contains(statusCode) else {
                NSLog("[DLNADiscovery] ❌ BluOS %@ rejected (HTTP %d): %@", endpoint, statusCode, respStr)
                completion?(false, respStr.isEmpty ? "HTTP \(statusCode)" : respStr)
                return
            }
            NSLog("[DLNADiscovery] ✅ BluOS %@ succeeded", endpoint)
            completion?(true, respStr)
        }
    }
}
