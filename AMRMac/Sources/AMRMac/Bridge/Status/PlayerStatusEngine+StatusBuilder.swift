//
//  PlayerStatusEngine+StatusBuilder.swift
//  AMRMac
//
//  Assembles Radio, Stopped, and Active-Track PlayerStatus snapshots from raw Music.app samples.
//

import Foundation

extension PlayerStatusEngine {

    func assemblePlayerStatusLocked(
        sample: RawMusicAppStatusSample,
        isRadio: Bool,
        stationName: String?,
        isCustom: Bool,
        customQueue: [TrackInfo],
        customIndex: Int,
        customName: String?,
        storeRepMode: String,
        origPl: String?
    ) -> PlayerStatus {
        let rawState = sample.rawState
        var rawPos = sample.rawPos
        let vol = sample.vol
        var dur = sample.dur
        var tName = sample.tName
        var tArtist = sample.tArtist
        var tAlbum = sample.tAlbum
        var dbId = sample.dbId
        var persistentId = sample.persistentId
        let shuf = sample.shuf
        let repMode = sample.repMode
        var hasLoc = sample.hasLoc
        let curPlNameRaw = sample.curPlNameRaw
        var knd = sample.knd
        var bRate = sample.bRate
        var sRate = sample.sRate
        var isFavorited = sample.isFavorited

        let isUserPaused = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused }
        var stateStr = (rawState == "playing") ? "playing" : ((rawState == "paused") ? "paused" : "stopped")
        if isUserPaused && stateStr == "playing" {
            let isRadioActive = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isRadioPlayback }
            if isRadioActive {
                PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isUserPaused = false }
            } else {
                stateStr = "paused"
            }
        } else if !isUserPaused
                    && (stateStr == "paused" || (stateStr == "stopped" && (!tName.isEmpty || lastCanonicalTrackKey != nil)))
                    && AudioEngineController.shared.isHoldingTransportForHardwareClockLock {
            stateStr = "playing"
        }

        // Honor active AutoMix / Smart Cross-Fade overlap (`OverlappedTransitionState` before `pivotPoint`):
        // while `Music.app` already plays the incoming track in speakers (`smartTransitionWillBegin`)
        // yet AppleScript `current track` still reports the fading-out outgoing track, keep AMR's UI
        // locked onto the incoming track with live interpolated position (`initialPosition + elapsed`).
        var activeOverlapIncomingTrack: TrackInfo? = nil
        if let ov = PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.activeOverlapTransition }) {
            let elapsed = Date().timeIntervalSince(ov.startedAt)
            if stateStr != "playing" || elapsed >= 15.0 {
                PlaybackStateStore.shared.withLock {
                    PlaybackStateStore.shared.activeOverlapTransition = nil
                }
            } else if !tName.isEmpty {
                let normSample = QueueManager.shared.normalizeTrackTitle(tName)
                let normOutgoing = QueueManager.shared.normalizeTrackTitle(ov.outgoingName)
                let matchesIncoming = QueueManager.shared.isTrackMatching(
                    expected: ov.incomingTrack,
                    candidateName: tName,
                    candidateArtist: tArtist,
                    candidateDbId: dbId > 0 ? dbId : nil
                )
                let isStillOutgoing = !normOutgoing.isEmpty && (
                    tName.localizedCaseInsensitiveCompare(ov.outgoingName) == .orderedSame
                    || normSample == normOutgoing
                )
                if matchesIncoming && (!isStillOutgoing || ov.incomingTrack.name.localizedCaseInsensitiveCompare(ov.outgoingName) == .orderedSame) {
                    PlaybackStateStore.shared.withLock {
                        PlaybackStateStore.shared.activeOverlapTransition = nil
                    }
                } else if isStillOutgoing {
                    let inc = ov.incomingTrack
                    activeOverlapIncomingTrack = inc
                    tName = inc.name
                    if !inc.artist.isEmpty { tArtist = inc.artist }
                    if !inc.album.isEmpty { tAlbum = inc.album }
                    if inc.duration > 0 { dur = inc.duration }
                    dbId = max(0, inc.numericId ?? 0)
                    persistentId = inc.persistentId ?? ""
                    hasLoc = inc.isLocal ?? false
                    knd = ""
                    bRate = 0
                    sRate = inc.sampleRate ?? 0
                    isFavorited = inc.favorited
                    rawPos = ov.initialPosition + max(0.0, elapsed)
                    if dur > 0 {
                        rawPos = min(rawPos, dur)
                    }
                }
            }
        }

        let matchedQueueTrackForKey: TrackInfo? = {
            guard isCustom, customIndex >= 0, customIndex < customQueue.count, !tName.isEmpty else { return nil }
            let expected = customQueue[customIndex]
            if QueueManager.shared.matchesExpectedQueueTrack(
                expected,
                candidateName: tName,
                candidateArtist: tArtist,
                candidateDbId: dbId > 0 ? dbId : nil
            ) {
                return expected
            }
            return nil
        }()
        let canonicalArtistForKey = (matchedQueueTrackForKey?.artist.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? tArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalTitleForKey = (matchedQueueTrackForKey?.name.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? tName.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalKey = (!tName.isEmpty)
            ? "\(canonicalArtistForKey.lowercased()):\(canonicalTitleForKey.lowercased())"
            : ""
        if !canonicalKey.isEmpty {
            if let favOverride = PlaybackStateStore.shared.withLock({ self.lookupFavoritedOverrideLocked(for: canonicalKey) }) {
                isFavorited = favOverride
            }
        }
        let lowerKind = knd.lowercased()
        let isAppleMusicCatalogDownload = hasLoc && (lowerKind.contains("hls") || lowerKind.contains("apple music"))
        let matchedCatalogId: String? = matchedQueueTrackForKey.flatMap { MusicKitManager.extractNumericCatalogId(from: $0) }
            ?? activeOverlapIncomingTrack.flatMap { MusicKitManager.extractNumericCatalogId(from: $0) }
        if !canonicalKey.isEmpty && stateStr == "playing" {
            if lastCanonicalTrackKey != canonicalKey {
                var preRate: Double? = nil
                var preDepth: Int? = nil
                if let cached = BitPerfectLogMonitor.shared.getCachedFormat(artist: canonicalArtistForKey, title: canonicalTitleForKey, catalogId: matchedCatalogId)
                    ?? (matchedCatalogId == nil ? BitPerfectLogMonitor.shared.getCachedFormat(artist: tArtist, title: tName) : nil) {
                    preRate = cached.sampleRate
                    preDepth = cached.bitDepth
                } else if hasLoc && !isAppleMusicCatalogDownload && sRate > 0 {
                    let locQuality = AudioQualityDetector.determineAudioQuality(kind: knd, bitRate: bRate, sampleRate: sRate)
                    let locIsLossless = !locQuality.contains("AAC") && !locQuality.contains("MP3")
                    preRate = Double(sRate)
                    preDepth = !locIsLossless ? 16 : ((sRate >= 48000) ? 24 : (bRate > 1000 ? 24 : 16))
                }
                NSLog("[PlayerStatusEngine] 🎵 Track changed to '%@' (pre-inspected format: %@)", canonicalKey, preRate != nil ? "\(preRate! / 1000.0) kHz" : "awaiting ALAC decoder")
                BitPerfectLogMonitor.shared.resetTrackState(trackKey: canonicalKey, catalogId: matchedCatalogId, expectedSampleRate: preRate, expectedBitDepth: preDepth)
                lastCanonicalTrackKey = canonicalKey
                lastObservedCanonicalRawPos = rawPos
            } else {
                if lastObservedCanonicalRawPos >= 8.0 && rawPos < 2.5 {
                    NSLog("[PlayerStatusEngine] 🔁 Same-track replay detected for '%@' (%.1fs -> %.1fs) — re-arming HLS upgrade window", canonicalKey, lastObservedCanonicalRawPos, rawPos)
                    BitPerfectLogMonitor.shared.rearmUpgradeWindowForSameTrackReplay()
                }
                lastObservedCanonicalRawPos = rawPos
            }
        } else if stateStr == "stopped" && lastCanonicalTrackKey != nil {
            let inActiveTransitionOrClockHold: Bool = {
                if AudioEngineController.shared.isHoldingTransportForHardwareClockLock
                    || CoreAudioDeviceManager.shared.isMutingGuardActive
                    || AudioEngineController.shared.isHardwareReconfigurationInFlight {
                    return true
                }
                return PlaybackStateStore.shared.withLock {
                    guard !PlaybackStateStore.shared.isUserPaused else { return false }
                    return PlaybackStateStore.shared.isTransitioningTrack
                        || (!PlaybackRouter.shared.isTestingEnvironment
                            && Date().timeIntervalSince(PlaybackStateStore.shared.lastCloudPlayTime ?? .distantPast) < 2.8)
                }
            }()
            if !inActiveTransitionOrClockHold {
                lastCanonicalTrackKey = nil
                lastObservedCanonicalRawPos = 0.0
                BitPerfectLogMonitor.shared.resetTrackState()
            }
        }

        let isStreamTrack = (!hasLoc && !tName.isEmpty)
        let isRadioPlaylistContainer = Self.isLikelyRadioPlaylistName(
            curPlNameRaw,
            activeStationName: stationName,
            isCurrentlyRadio: isRadio,
            hasLocalFile: hasLoc
        )
        var isRadioDetected = isRadio
        var effectiveStationName = stationName
        if isCustom {
            isRadioDetected = false
        } else if isRadioPlaylistContainer {
            isRadioDetected = true
            let resolvedStation = (stationName?.isEmpty == false) ? stationName! : curPlNameRaw
            effectiveStationName = resolvedStation
            if !isRadio || stationName == nil {
                PlaybackStateStore.shared.withLock {
                    PlaybackStateStore.shared.isRadioPlayback = true
                    PlaybackStateStore.shared.isShuffleQueueActive = false
                    if PlaybackStateStore.shared.repeatMode == "all" {
                        PlaybackStateStore.shared.repeatMode = "off"
                    }
                    if PlaybackStateStore.shared.activeStationName == nil && !resolvedStation.isEmpty {
                        PlaybackStateStore.shared.activeStationName = resolvedStation
                    }
                }
            }
        } else if !curPlNameRaw.isEmpty && curPlNameRaw != "Музыка" && curPlNameRaw != "Music" && curPlNameRaw != "Медиатека" {
            isRadioDetected = false
            if isRadio {
                PlaybackStateStore.shared.withLock {
                    PlaybackStateStore.shared.isRadioPlayback = false
                    PlaybackStateStore.shared.activeStationName = nil
                }
            }
        } else if let orig = origPl, !orig.isEmpty {
            isRadioDetected = false
            if isRadio {
                PlaybackStateStore.shared.withLock {
                    PlaybackStateStore.shared.isRadioPlayback = false
                    PlaybackStateStore.shared.activeStationName = nil
                }
            }
        } else if isStreamTrack && curPlNameRaw.isEmpty && (knd.lowercased().contains("stream") || knd.lowercased().contains("поток") || tName.lowercased().hasPrefix("станция:") || tName.lowercased().hasPrefix("station:") || dur <= 0) {
            isRadioDetected = true
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isRadioPlayback = true
                PlaybackStateStore.shared.isShuffleQueueActive = false
                if PlaybackStateStore.shared.repeatMode == "all" {
                    PlaybackStateStore.shared.repeatMode = "off"
                }
            }
        }

        let pos = computeOptimisticPosition(rawPosition: rawPos, isPlaying: (stateStr == "playing"), duration: dur)

        // 1. Radio / Station Playback Mode
        if isRadioDetected {
            return buildRadioPlayerStatusLocked(
                stateStr: stateStr,
                pos: pos,
                dur: dur,
                vol: vol,
                repMode: repMode,
                tName: tName,
                tArtist: tArtist,
                tAlbum: tAlbum,
                dbId: dbId,
                persistentId: persistentId,
                isFavorited: isFavorited,
                effectiveStationName: effectiveStationName,
                stationName: stationName
            )
        }

        // 2. Stopped state handling
        if stateStr == "stopped" {
            return buildStoppedPlayerStatusLocked(
                stateStr: stateStr,
                vol: vol,
                shuf: shuf,
                storeRepMode: storeRepMode,
                isCustom: isCustom,
                customQueue: customQueue,
                customIndex: customIndex,
                customName: customName
            )
        }

        // 3. Active Track / Queue Mode
        if isCustom && customIndex < customQueue.count {
            let curQueueTrack = customQueue[customIndex]
            let isNumeric = !tName.isEmpty && tName.allSatisfy { $0.isNumber }
            if tName.isEmpty || isNumeric {
                tName = !curQueueTrack.name.isEmpty ? curQueueTrack.name : tName
                tArtist = !curQueueTrack.artist.isEmpty ? curQueueTrack.artist : tArtist
                tAlbum = !curQueueTrack.album.isEmpty ? curQueueTrack.album : tAlbum
                if dur <= 0 { dur = curQueueTrack.duration }
            } else if dur <= 0 && curQueueTrack.duration > 0 && QueueManager.shared.isTrackMatching(expected: curQueueTrack, candidateName: tName, candidateArtist: tArtist) {
                dur = curQueueTrack.duration
                if tAlbum.isEmpty && !curQueueTrack.album.isEmpty {
                    tAlbum = curQueueTrack.album
                }
            }
        }

        var currentPlName = "Музыка"
        if isCustom, let qn = customName, !qn.isEmpty {
            currentPlName = qn
        } else if !curPlNameRaw.isEmpty && curPlNameRaw != "Музыка" && curPlNameRaw != "Music" && curPlNameRaw != "Медиатека" {
            if curPlNameRaw == "Очередь AMR" {
                if let orig = origPl, !orig.isEmpty, orig != "Очередь AMR" {
                    currentPlName = orig
                } else {
                    currentPlName = "Очередь"
                }
            } else {
                currentPlName = curPlNameRaw
            }
        } else if let orig = origPl, !orig.isEmpty, orig != "Очередь AMR" {
            currentPlName = orig
        }

        var curQuality = "AAC (256 kbps)"
        var isLocalLossless = false
        if hasLoc {
            curQuality = AudioQualityDetector.determineAudioQuality(kind: knd, bitRate: bRate, sampleRate: sRate)
            isLocalLossless = !curQuality.contains("AAC") && !curQuality.contains("MP3") && !curQuality.contains("Atmos") && !curQuality.contains("Dolby")
        }

        var trackObj: TrackInfo? = nil
        if dbId > 0 && !tName.isEmpty {
            PlaybackStateStore.shared.setTrackMetadata(id: dbId, name: tName, artist: tArtist, album: tAlbum)
        }

        if !tName.isEmpty {
            let encName = tName.amrQueryValueEncoded
            let encArtist = tArtist.amrQueryValueEncoded
            let encAlbum = tAlbum.amrQueryValueEncoded

            let (historySnap, upcomingSnap) = PlaybackStateStore.shared.withLock {
                (PlaybackStateStore.shared.latestHistoryTracks, PlaybackStateStore.shared.latestUpcomingTracks)
            }
            let allKnownQueueTracks: [TrackInfo] = {
                var arr = customQueue
                if let ov = activeOverlapIncomingTrack { arr.insert(ov, at: 0) }
                arr.append(contentsOf: historySnap)
                arr.append(contentsOf: upcomingSnap)
                return arr
            }()

            var resolvedCatalogId: String? = nil
            if let mCid = matchedCatalogId, AppleSoundCheckService.isValidCatalogId(mCid) {
                resolvedCatalogId = mCid
                MusicKitManager.shared.cacheTrackCatalogId(mCid, name: tName, artist: tArtist, album: tAlbum)
            }
            if resolvedCatalogId == nil, isCustom && customIndex < customQueue.count {
                let curQueueTrack = customQueue[customIndex]
                if QueueManager.shared.isTrackMatching(expected: curQueueTrack, candidateName: tName, candidateArtist: tArtist) {
                    let cid = curQueueTrack.catalogId ?? curQueueTrack.id
                    if AppleSoundCheckService.isValidCatalogId(cid) {
                        resolvedCatalogId = cid
                        MusicKitManager.shared.cacheTrackCatalogId(cid, name: tName, artist: tArtist, album: tAlbum)
                    }
                }
            }
            if resolvedCatalogId == nil, let matchTrack = allKnownQueueTracks.first(where: {
                QueueManager.shared.isTrackMatching(expected: $0, candidateName: tName, candidateArtist: tArtist)
            }) {
                let cid = matchTrack.catalogId ?? matchTrack.id
                if AppleSoundCheckService.isValidCatalogId(cid) {
                    resolvedCatalogId = cid
                    MusicKitManager.shared.cacheTrackCatalogId(cid, name: tName, artist: tArtist, album: tAlbum)
                }
            }
            if resolvedCatalogId == nil, let ovTrack = activeOverlapIncomingTrack {
                let cid = ovTrack.catalogId ?? ovTrack.id
                if AppleSoundCheckService.isValidCatalogId(cid) {
                    resolvedCatalogId = cid
                    MusicKitManager.shared.cacheTrackCatalogId(cid, name: tName, artist: tArtist, album: tAlbum)
                }
            }
            if resolvedCatalogId == nil,
               let cachedCid = MusicKitManager.shared.getCachedTrackCatalogId(name: tName, artist: tArtist, album: tAlbum),
               AppleSoundCheckService.isValidCatalogId(cachedCid) {
                resolvedCatalogId = cachedCid
            }

            let matchedKnownTrackForArt: TrackInfo? = {
                if let cid = resolvedCatalogId {
                    if let byCid = allKnownQueueTracks.first(where: {
                        !$0.artworkUrl.isEmpty && (($0.catalogId == cid) || ($0.id == cid))
                    }) {
                        return byCid
                    }
                }
                return allKnownQueueTracks.first(where: {
                    !$0.artworkUrl.isEmpty && QueueManager.shared.isTrackMatching(expected: $0, candidateName: tName, candidateArtist: tArtist)
                })
            }()

            var artUrl = ""
            if hasLoc && dbId > 0 {
                artUrl = "/api/artwork/track?id=\(dbId)&name=\(encName)&artist=\(encArtist)&album=\(encAlbum)"
            }
            if artUrl.isEmpty, let ovArt = activeOverlapIncomingTrack?.artworkUrl, !ovArt.isEmpty {
                artUrl = ovArt
            }
            if artUrl.isEmpty && isCustom && customIndex < customQueue.count {
                let customArt = customQueue[customIndex].artworkUrl
                if !customArt.isEmpty {
                    artUrl = customArt
                }
            }
            if artUrl.isEmpty, let knownArt = matchedKnownTrackForArt?.artworkUrl, !knownArt.isEmpty {
                artUrl = knownArt
                if knownArt.hasPrefix("http") {
                    MusicKitManager.shared.cacheTrackArtworkUrl(knownArt, name: tName, artist: tArtist, album: tAlbum, catalogId: resolvedCatalogId, persist: false)
                }
            }
            if artUrl.isEmpty {
                if let cached = MusicKitManager.shared.getCachedTrackArtwork(name: tName, artist: tArtist, album: tAlbum, catalogId: resolvedCatalogId), !cached.isEmpty {
                    artUrl = cached
                } else if let local = ArtworkService.shared.findLocalTrackArtwork(name: tName, artist: tArtist) {
                    artUrl = local
                } else {
                    let cidParam = resolvedCatalogId.map { "&cid=\($0.amrQueryValueEncoded)" } ?? ""
                    artUrl = "/api/artwork/search?name=\(encName)&artist=\(encArtist)&album=\(encAlbum)\(cidParam)"
                    let searchName = tName
                    let searchArtist = tArtist
                    let searchAlbum = tAlbum
                    let searchCid = resolvedCatalogId
                    Task.detached(priority: .userInitiated) {
                        if let fetched = await MusicKitManager.shared.searchTrackArtwork(name: searchName, artist: searchArtist, album: searchAlbum, catalogId: searchCid), !fetched.isEmpty {
                            WebSocketServer.shared.broadcastStatus(includeQueue: false)
                        }
                    }
                }
            }

            let cachedFmt = BitPerfectLogMonitor.shared.getCachedFormat(artist: tArtist, title: tName, catalogId: resolvedCatalogId)
            let isLockedOnThisTrack = BitPerfectLogMonitor.shared.isLockedTrackMatching(
                artist: tArtist,
                title: tName,
                catalogId: resolvedCatalogId
            )
            let isLiveLossyLocked = isLockedOnThisTrack && !BitPerfectLogMonitor.shared.currentIsLossless
            let isLiveFormatLocked = isLockedOnThisTrack && BitPerfectLogMonitor.shared.currentIsLossless
            let isAuthoritativeLiveLossless = isLiveFormatLocked && BitPerfectLogMonitor.shared.isAuthoritativelyLocked
            let detectedRate = isLockedOnThisTrack ? BitPerfectLogMonitor.shared.currentDetectedSampleRate.map { Int($0) } : nil
            let detectedDepth = isLockedOnThisTrack ? BitPerfectLogMonitor.shared.currentDetectedBitDepth : nil
            let isStreamLossless = !isLiveLossyLocked && ((cachedFmt != nil) || (isLockedOnThisTrack && BitPerfectLogMonitor.shared.currentIsLossless && detectedRate != nil))
            let isAwaitingLiveStreamDecoder = (!hasLoc || isAppleMusicCatalogDownload)
                && !isLiveLossyLocked
                && cachedFmt == nil
                && detectedRate == nil
                && (!isLockedOnThisTrack || BitPerfectLogMonitor.shared.isAwaitingInitialTrackFormatLock)
            let effectiveTrackRate: Int?
            let effectiveTrackDepth: Int?
            if isAuthoritativeLiveLossless, let liveRate = detectedRate {
                effectiveTrackRate = liveRate
                effectiveTrackDepth = detectedDepth ?? (liveRate >= 48000 ? 24 : 16)
            } else if hasLoc && !isAppleMusicCatalogDownload && sRate > 0 {
                effectiveTrackRate = sRate
                effectiveTrackDepth = !isLocalLossless ? 16 : ((sRate >= 48000) ? 24 : (bRate > 1000 ? 24 : (detectedDepth ?? 16)))
            } else if isStreamLossless {
                effectiveTrackRate = isLiveFormatLocked ? (detectedRate ?? cachedFmt.map { Int($0.sampleRate) }) : (cachedFmt.map { Int($0.sampleRate) } ?? detectedRate)
                if let d = isLiveFormatLocked ? (detectedDepth ?? cachedFmt?.bitDepth) : (cachedFmt?.bitDepth ?? detectedDepth) {
                    effectiveTrackDepth = d
                } else if let r = effectiveTrackRate {
                    effectiveTrackDepth = r >= 48000 ? 24 : 16
                } else {
                    effectiveTrackDepth = nil
                }
            } else if isAwaitingLiveStreamDecoder {
                let heldPipelineRate: Int? = {
                    if AudioEngineController.shared.isActivePipelineHook,
                       AudioEngineController.shared.currentSourceSampleRateHz >= 44_100 {
                        return AudioEngineController.shared.currentSourceSampleRateHz
                    }
                    if AudioProcessTapService.shared.isCapturing,
                       AudioProcessTapService.shared.sampleRate >= 44_100 {
                        return AudioProcessTapService.shared.sampleRate
                    }
                    if !PlaybackRouter.shared.isTestingEnvironment,
                       let defRate = CoreAudioDeviceManager.shared.getDefaultOutputDevice()?.currentSampleRate,
                       defRate >= 44_100.0 && defRate <= 384_000.0 {
                        return Int(defRate.rounded())
                    }
                    return (AudioProcessTapService.shared.sampleRate >= 44_100)
                        ? AudioProcessTapService.shared.sampleRate
                        : nil
                }()
                effectiveTrackRate = heldPipelineRate
                effectiveTrackDepth = heldPipelineRate.map { $0 >= 48_000 ? 24 : 16 }
            } else {
                effectiveTrackRate = detectedRate ?? 44100
                effectiveTrackDepth = 16
            }

            let trackInUserLib = hasLoc || ITLibraryReader.shared.isSongInUserLibrary(
                persistentIDHex: persistentId.isEmpty ? nil : persistentId,
                title: tName,
                artist: tArtist
            )
            trackObj = TrackInfo(
                id: "\(dbId)",
                numericId: dbId,
                name: tName,
                artist: tArtist,
                album: tAlbum,
                duration: dur,
                hasArtwork: !artUrl.isEmpty,
                artworkUrl: artUrl,
                favorited: isFavorited,
                isLocal: hasLoc,
                sampleRate: effectiveTrackRate,
                bitDepth: effectiveTrackDepth,
                bitRate: bRate > 0 ? bRate : nil,
                catalogId: resolvedCatalogId,
                persistentId: persistentId.isEmpty ? nil : persistentId,
                inLibrary: trackInUserLib
            )
        }

        if stateStr == "playing" && hasLoc && !isAppleMusicCatalogDownload && sRate > 0 && BitPerfectLogMonitor.shared.isEnabled {
            let depth = !isLocalLossless ? 16 : (sRate >= 48000 ? 24 : (bRate > 1000 ? 24 : 16))
            BitPerfectLogMonitor.shared.reportLocalTrackFormat(sampleRate: Double(sRate), bitDepth: depth, isLossless: isLocalLossless)
        }

        let isLockedOnStatusTrack = BitPerfectLogMonitor.shared.isLockedTrackMatching(
            artist: tArtist,
            title: tName,
            catalogId: trackObj?.catalogId
        )
        let matchedStatusDetectedRate: Double? = isLockedOnStatusTrack ? BitPerfectLogMonitor.shared.currentDetectedSampleRate : nil
        let matchedStatusDetectedDepth: Int? = isLockedOnStatusTrack ? BitPerfectLogMonitor.shared.currentDetectedBitDepth : nil
        let isLosslessTrack: Bool = {
            if isLockedOnStatusTrack && !BitPerfectLogMonitor.shared.currentIsLossless {
                return false
            }
            if hasLoc && !isAppleMusicCatalogDownload {
                return isLocalLossless || (isLockedOnStatusTrack && BitPerfectLogMonitor.shared.isAuthoritativelyLocked && BitPerfectLogMonitor.shared.currentIsLossless && matchedStatusDetectedRate != nil)
            }
            return (BitPerfectLogMonitor.shared.getCachedFormat(artist: tArtist, title: tName, catalogId: trackObj?.catalogId) != nil)
                || (isLockedOnStatusTrack && BitPerfectLogMonitor.shared.currentIsLossless && matchedStatusDetectedRate != nil)
        }()
        let isAwaitingLiveStreamDecoderForStatus = (!hasLoc || isAppleMusicCatalogDownload)
            && !(isLockedOnStatusTrack && !BitPerfectLogMonitor.shared.currentIsLossless)
            && !isLosslessTrack
            && matchedStatusDetectedRate == nil
            && (!isLockedOnStatusTrack || BitPerfectLogMonitor.shared.isAwaitingInitialTrackFormatLock)
        let activeSourceRate: Double? = trackObj?.sampleRate.map { Double($0) }
            ?? matchedStatusDetectedRate
            ?? (isLosslessTrack ? nil : 44100.0)
        let activeSourceDepth = (!isLosslessTrack && !isAwaitingLiveStreamDecoderForStatus)
            ? 16
            : (trackObj?.bitDepth ?? matchedStatusDetectedDepth)
        let dspConfigured = AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough
        let dlnaActive = DLNADiscoveryManager.shared.hasActiveRenderer
        if BitPerfectLogMonitor.shared.isEnabled || dspConfigured || dlnaActive || isAppleMusicCatalogDownload {
            if isLosslessTrack, let rate = activeSourceRate {
                let depth = activeSourceDepth ?? (rate >= 48000.0 ? 24 : 16)
                let khz = rate / 1000.0
                let khzStr = (khz.truncatingRemainder(dividingBy: 1) == 0) ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
                if rate > 48000.0 {
                    curQuality = "Hi-Res Lossless (ALAC \(depth)-bit/\(khzStr)kHz)"
                } else {
                    curQuality = "Lossless (ALAC \(depth)-bit/\(khzStr)kHz)"
                }
            } else if !hasLoc || isAppleMusicCatalogDownload {
                if isLockedOnStatusTrack && !BitPerfectLogMonitor.shared.currentIsLossless && BitPerfectLogMonitor.shared.currentIsSpatialAtmos {
                    curQuality = BitPerfectLogMonitor.shared.currentQualityDescription
                } else if isAwaitingLiveStreamDecoderForStatus {
                    curQuality = AMRLocalization.tr("Detecting Format…", "Определение формата…")
                } else {
                    curQuality = "AAC (256 kbps)"
                }
            }
        }

        var status = PlayerStatus(
            playerState: stateStr,
            position: pos,
            duration: dur,
            volume: vol,
            shuffle: shuf,
            repeatMode: repMode,
            playlist: currentPlName,
            isRadio: false,
            audioQuality: curQuality,
            track: trackObj,
            audioDeviceName: AMRLocalization.tr("Audio Device", "Аудиоустройство"),
            audioDeviceSampleRate: 44100.0,
            audioDeviceBitDepth: activeSourceDepth ?? 16,
            isBitPerfect: false
        )
        applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: stateStr != "stopped")

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), status)
        }
        return status
    }

    func buildRadioPlayerStatusLocked(
        stateStr: String,
        pos: Double,
        dur: Double,
        vol: Int,
        repMode: String,
        tName: String,
        tArtist: String,
        tAlbum: String,
        dbId: Int,
        persistentId: String,
        isFavorited: Bool,
        effectiveStationName: String?,
        stationName: String?
    ) -> PlayerStatus {
        let radName = tName.isEmpty ? (effectiveStationName ?? "Apple Music Radio") : tName
        let radArtist = tArtist.isEmpty ? "Apple Music" : tArtist

        if dbId > 0 && !tName.isEmpty {
            PlaybackStateStore.shared.setTrackMetadata(id: dbId, name: tName, artist: tArtist, album: tAlbum)
        }

        var hasArt = false
        var artUrl = ""

        let checkName = radName.lowercased()
        if checkName.contains("моя станция") {
            artUrl = "/assets/stations/CoverPersonal.png"
            hasArt = true
        } else if checkName.contains("станция открытий") {
            artUrl = "/assets/stations/CoverDiscovery.png"
            hasArt = true
        } else if checkName.contains("сейчас на повторе") {
            artUrl = "/assets/stations/CoverHeavyRotation.svg"
            hasArt = true
        } else if checkName.contains("apple music 1") {
            artUrl = "/assets/stations/CoverAppleMusic1.png"
            hasArt = true
        }

        if artUrl.isEmpty && !radName.isEmpty {
            if let cached = MusicKitManager.shared.getCachedTrackArtwork(name: radName, artist: radArtist, album: tAlbum), !cached.isEmpty {
                artUrl = cached
                hasArt = true
            } else if let local = ArtworkService.shared.findLocalTrackArtwork(name: radName, artist: radArtist) {
                artUrl = local
                hasArt = true
            } else {
                let encName = radName.amrQueryValueEncoded
                let encArtist = radArtist.amrQueryValueEncoded
                let encAlbum = tAlbum.amrQueryValueEncoded
                artUrl = "/api/artwork/search?name=\(encName)&artist=\(encArtist)&album=\(encAlbum)"
                hasArt = true
                let searchAlbum = tAlbum
                Task.detached(priority: .userInitiated) {
                    if let fetched = await MusicKitManager.shared.searchTrackArtwork(name: radName, artist: radArtist, album: searchAlbum), !fetched.isEmpty {
                        if !PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isTransitioningTrack }) {
                            WebSocketServer.shared.broadcastStatus(includeQueue: false)
                        }
                    }
                }
            }
        }

        let cachedFmt = BitPerfectLogMonitor.shared.getCachedFormat(artist: radArtist, title: radName)
        let detectedRate = BitPerfectLogMonitor.shared.currentDetectedSampleRate
        let detectedDepth = BitPerfectLogMonitor.shared.currentDetectedBitDepth
        let isRadLossless = (cachedFmt != nil) || (BitPerfectLogMonitor.shared.currentIsLossless && detectedRate != nil)
        let radRate: Int
        let radDepth: Int
        let radQuality: String
        if isRadLossless, let r = cachedFmt?.sampleRate ?? detectedRate {
            radRate = Int(r)
            radDepth = cachedFmt?.bitDepth ?? detectedDepth ?? (r >= 48000.0 ? 24 : 16)
            let khz = r / 1000.0
            let khzStr = (khz.truncatingRemainder(dividingBy: 1) == 0) ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
            radQuality = (r > 48000.0)
                ? "Hi-Res Lossless (ALAC \(radDepth)-bit/\(khzStr)kHz)"
                : "Lossless (ALAC \(radDepth)-bit/\(khzStr)kHz)"
        } else {
            radRate = 44100
            radDepth = 16
            radQuality = "AAC (256 kbps)"
        }

        let radCatalogId = MusicKitManager.shared.getCachedTrackCatalogId(name: radName, artist: radArtist, album: tAlbum)
        var effectiveRadDur = dur > 0 ? dur : 0
        if effectiveRadDur <= 0 {
            effectiveRadDur = PlaybackStateStore.shared.withLock {
                guard let pinned = PlaybackStateStore.shared.repeatOnePinnedTrack,
                      pinned.name.localizedCaseInsensitiveCompare(radName) == .orderedSame,
                      pinned.duration > 0 else {
                    return 0.0
                }
                return pinned.duration
            }
        }
        let radInUserLib = ITLibraryReader.shared.isSongInUserLibrary(
            persistentIDHex: persistentId.isEmpty ? nil : persistentId,
            title: radName,
            artist: radArtist
        )
        let track = TrackInfo(
            id: "\(dbId)",
            numericId: dbId,
            name: radName,
            artist: radArtist,
            album: tAlbum,
            duration: effectiveRadDur,
            hasArtwork: hasArt,
            artworkUrl: artUrl,
            favorited: isFavorited,
            isLocal: false,
            sampleRate: radRate,
            bitDepth: radDepth,
            catalogId: radCatalogId,
            persistentId: persistentId.isEmpty ? nil : persistentId,
            inLibrary: radInUserLib
        )
        if stateStr == "playing" {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.recordRadioTrackTransitionLocked(current: track, stationName: effectiveStationName ?? stationName)
            }
        }

        let radioRepeatMode = (repMode == "one") ? "one" : "off"
        var status = PlayerStatus(
            playerState: stateStr,
            position: pos,
            duration: effectiveRadDur,
            volume: vol,
            shuffle: false,
            repeatMode: radioRepeatMode,
            playlist: effectiveStationName ?? stationName ?? "Apple Music Radio",
            isRadio: true,
            audioQuality: radQuality,
            track: track,
            audioDeviceName: AMRLocalization.tr("Audio Device", "Аудиоустройство"),
            audioDeviceSampleRate: 44100.0,
            audioDeviceBitDepth: isRadLossless ? radDepth : 16,
            isBitPerfect: false
        )
        applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: stateStr != "stopped")

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), status)
        }
        return status
    }

    internal func buildQueueTrackFallbackStatus(
        qTrack: TrackInfo,
        playerState: String,
        position: Double = 0.0,
        vol: Int,
        shuf: Bool,
        storeRepMode: String,
        customName: String?,
        isBuffering: Bool,
        loadStage: String?
    ) -> PlayerStatus {
        let isRu = MusicKitManager.shared.isSystemLocaleRussian
        let cleanName = qTrack.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = qTrack.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = qTrack.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalKey = !cleanName.isEmpty ? "\(cleanArtist.lowercased()):\(cleanName.lowercased())" : ""
        let resolvedFavorited: Bool = {
            if !canonicalKey.isEmpty,
               let favOverride = PlaybackStateStore.shared.withLock({ self.lookupFavoritedOverrideLocked(for: canonicalKey) }) {
                return favOverride
            }
            return qTrack.favorited
        }()

        let resolvedCid: String? = {
            if let extracted = MusicKitManager.extractNumericCatalogId(from: qTrack),
               AppleSoundCheckService.isValidCatalogId(extracted) {
                return extracted
            }
            if !cleanName.isEmpty,
               let cachedCid = MusicKitManager.shared.getCachedTrackCatalogId(
                   name: cleanName,
                   artist: cleanArtist,
                   album: cleanAlbum
               ),
               AppleSoundCheckService.isValidCatalogId(cachedCid) {
                return cachedCid
            }
            return qTrack.catalogId
        }()

        let encName = qTrack.name.amrQueryValueEncoded
        let encArtist = qTrack.artist.amrQueryValueEncoded
        let encAlbum = qTrack.album.amrQueryValueEncoded
        var artUrl = ""
        if qTrack.isLocal == true,
           let dbId = qTrack.numericId,
           dbId > 0,
           !ITLibraryReader.isSyntheticTrackId(dbId) {
            artUrl = "/api/artwork/track?id=\(dbId)&name=\(encName)&artist=\(encArtist)&album=\(encAlbum)"
        }
        if artUrl.isEmpty && !qTrack.artworkUrl.isEmpty {
            artUrl = qTrack.artworkUrl
        }
        if artUrl.isEmpty && !cleanName.isEmpty {
            if let cachedArt = MusicKitManager.shared.getCachedTrackArtwork(
                name: cleanName,
                artist: cleanArtist,
                album: cleanAlbum,
                catalogId: resolvedCid
            ), !cachedArt.isEmpty {
                artUrl = cachedArt
            } else if let localArt = ArtworkService.shared.findLocalTrackArtwork(name: cleanName, artist: cleanArtist) {
                artUrl = localArt
            } else {
                let cidParam = resolvedCid.map { "&cid=\($0.amrQueryValueEncoded)" } ?? ""
                artUrl = "/api/artwork/search?name=\(encName)&artist=\(encArtist)&album=\(encAlbum)\(cidParam)"
            }
        }

        let cachedFmt = !cleanName.isEmpty
            ? BitPerfectLogMonitor.shared.getCachedFormat(
                artist: cleanArtist,
                title: cleanName,
                catalogId: resolvedCid
            )
            : nil
        let resolvedRate: Int? = cachedFmt.map { Int($0.sampleRate.rounded()) } ?? qTrack.sampleRate
        let resolvedDepth: Int? = cachedFmt?.bitDepth ?? qTrack.bitDepth ?? resolvedRate.map { $0 >= 48_000 ? 24 : 16 }
        let resolvedQuality: String = {
            if let r = resolvedRate, r > 0, (cachedFmt != nil || qTrack.sampleRate != nil) {
                let depth = resolvedDepth ?? (r >= 48_000 ? 24 : 16)
                let khz = Double(r) / 1000.0
                let khzStr = (khz.truncatingRemainder(dividingBy: 1) == 0)
                    ? String(format: "%.0f", khz)
                    : String(format: "%.1f", khz)
                return (r > 48_000)
                    ? "Hi-Res Lossless (ALAC \(depth)-bit/\(khzStr)kHz)"
                    : "Lossless (ALAC \(depth)-bit/\(khzStr)kHz)"
            }
            if isBuffering {
                return isRu ? "Запуск из облака…" : "Starting Cloud Stream…"
            }
            return "Lossless (ALAC 24-bit/48kHz)"
        }()

        var status = PlayerStatus(
            playerState: playerState,
            position: max(0.0, position),
            duration: qTrack.duration,
            volume: vol,
            shuffle: shuf,
            repeatMode: storeRepMode,
            playlist: customName ?? (isRu ? "Очередь" : "Queue"),
            isRadio: false,
            audioQuality: resolvedQuality,
            track: TrackInfo(
                id: qTrack.id,
                numericId: qTrack.numericId,
                name: qTrack.name,
                artist: qTrack.artist,
                album: qTrack.album,
                duration: qTrack.duration,
                hasArtwork: !artUrl.isEmpty,
                artworkUrl: artUrl,
                favorited: resolvedFavorited,
                isLocal: qTrack.isLocal,
                sampleRate: resolvedRate,
                bitDepth: resolvedDepth,
                bitRate: qTrack.bitRate,
                catalogId: resolvedCid,
                persistentId: qTrack.persistentId,
                inLibrary: qTrack.inLibrary
            )
        )
        status.isBuffering = isBuffering
        status.isStagingBuffer = false
        status.loadingStage = loadStage
        applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: false)
        return status
    }

    func buildStoppedPlayerStatusLocked(
        stateStr: String,
        vol: Int,
        shuf: Bool,
        storeRepMode: String,
        isCustom: Bool,
        customQueue: [TrackInfo],
        customIndex: Int,
        customName: String?
    ) -> PlayerStatus {
        let isClockOrGuardSwitchInFlight = AudioEngineController.shared.isHoldingTransportForHardwareClockLock
            || CoreAudioDeviceManager.shared.isMutingGuardActive
            || AudioEngineController.shared.isHardwareReconfigurationInFlight

        if isCustom && customIndex >= 0 && customIndex < customQueue.count {
            let (isActivelyLoadingCloud, shouldKeepPlayingAcrossSwitch, loadStage) = PlaybackStateStore.shared.withLock { () -> (Bool, Bool, String?) in
                guard !PlaybackStateStore.shared.isUserPaused else { return (false, false, nil) }
                let waitingCloudStart = !PlaybackStateStore.shared.currentTrackPlaybackConfirmed
                    && !PlaybackRouter.shared.isTestingEnvironment
                    && Date().timeIntervalSince(PlaybackStateStore.shared.lastCloudPlayTime ?? .distantPast) < 8.5
                let loading = PlaybackStateStore.shared.isStagingCloudTrack
                    || PlaybackStateStore.shared.isTransitioningTrack
                    || waitingCloudStart
                let recentLiveSwitch = (!PlaybackRouter.shared.isTestingEnvironment && (
                    isClockOrGuardSwitchInFlight
                    || Date().timeIntervalSince(PlaybackStateStore.shared.lastCloudPlayTime ?? .distantPast) < 2.8
                )) || isClockOrGuardSwitchInFlight
                let stage = loading ? (PlaybackStateStore.shared.activeLoadingStage ?? "cloud") : nil
                return (loading, loading || recentLiveSwitch, stage)
            }
            let status = buildQueueTrackFallbackStatus(
                qTrack: customQueue[customIndex],
                playerState: shouldKeepPlayingAcrossSwitch ? "playing" : "stopped",
                position: 0.0,
                vol: vol,
                shuf: shuf,
                storeRepMode: storeRepMode,
                customName: customName,
                isBuffering: isActivelyLoadingCloud,
                loadStage: loadStage
            )
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), status)
            }
            return status
        }

        if let preserved = PlaybackStateStore.shared.withLock({ () -> PlayerStatus? in
            guard !PlaybackStateStore.shared.isUserPaused else { return nil }
            let inNativeSwitch = isClockOrGuardSwitchInFlight
                || PlaybackStateStore.shared.isTransitioningTrack
                || (!PlaybackRouter.shared.isTestingEnvironment
                    && Date().timeIntervalSince(PlaybackStateStore.shared.lastCloudPlayTime ?? .distantPast) < 2.8)
            guard inNativeSwitch else { return nil }
            if let ov = PlaybackStateStore.shared.activeOverlapTransition,
               Date().timeIntervalSince(ov.startedAt) < 12.0 {
                return self.buildQueueTrackFallbackStatus(
                    qTrack: ov.incomingTrack,
                    playerState: "playing",
                    position: ov.initialPosition,
                    vol: vol,
                    shuf: shuf,
                    storeRepMode: storeRepMode,
                    customName: PlaybackStateStore.shared.currentOriginalPlaylistName,
                    isBuffering: false,
                    loadStage: nil
                )
            }
            if let fb = PlaybackStateStore.shared.lastFallbackPlayerStatus,
               fb.status.track != nil,
               (fb.generation == PlaybackStateStore.shared.playbackGeneration || Date().timeIntervalSince(fb.timestamp) < 12.0) {
                var copy = fb.status
                copy.playerState = "playing"
                return copy
            }
            return nil
        }) {
            var livePreserved = preserved
            applyLiveAudioPipelineOverlay(to: &livePreserved, updateTapFormatIfNeeded: false)
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), livePreserved)
            }
            return livePreserved
        }

        var status = PlayerStatus(
            playerState: stateStr,
            position: 0,
            duration: 0,
            volume: vol,
            shuffle: shuf,
            repeatMode: storeRepMode,
            playlist: "Музыка",
            isRadio: false,
            audioQuality: "Lossless (ALAC 24-bit/48kHz)",
            track: nil
        )
        applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: false)
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.lastPlayerStatusCache = (Date(), status)
        }
        return status
    }
}
