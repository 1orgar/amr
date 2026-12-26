//
//  QueueManager+Advance.swift
//  AMRMac
//
//  Queue timer lifecycle, deduplicated cutoff wakeups, Smart Transition intercepts,
//  custom queue advancement, and Radio Repeat-One enforcement.
//

import Foundation
import ScriptingBridge

extension QueueManager {

    public func startQueueMonitoring() {
        if PlaybackRouter.shared.isTestingEnvironment {
            return
        }
        timerLock.lock()
        defer { timerLock.unlock() }
        queueTimer?.cancel()
        queueTimer = nil
        pendingCutoffWakeupWorkItem?.cancel()
        pendingCutoffWakeupWorkItem = nil
        pendingCutoffWakeupDeadline = nil
        let timer = DispatchSource.makeTimerSource(queue: queueTimerQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            self?.checkAndAutoAdvanceCloudQueue()
        }
        timer.resume()
        self.queueTimer = timer
    }

    public func stopQueueMonitoring() {
        timerLock.lock()
        defer { timerLock.unlock() }
        queueTimer?.cancel()
        queueTimer = nil
        pendingCutoffWakeupWorkItem?.cancel()
        pendingCutoffWakeupWorkItem = nil
        pendingCutoffWakeupDeadline = nil
    }

    /// Deduplicates sub-second smooth-cutoff `asyncAfter` wakeups so overlapping poller ticks cannot cascade exponentially.
    func schedulePrecisionCutoffWakeup(delay: TimeInterval) {
        let clampedDelay = max(0.015, delay)
        let targetDeadline = Date().addingTimeInterval(clampedDelay)
        timerLock.lock()
        if let existingDeadline = pendingCutoffWakeupDeadline,
           existingDeadline <= targetDeadline.addingTimeInterval(0.012) {
            timerLock.unlock()
            return
        }
        pendingCutoffWakeupWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.timerLock.withLock {
                self.pendingCutoffWakeupWorkItem = nil
                self.pendingCutoffWakeupDeadline = nil
            }
            self.checkAndAutoAdvanceCloudQueue()
        }
        pendingCutoffWakeupWorkItem = item
        pendingCutoffWakeupDeadline = targetDeadline
        timerLock.unlock()
        queueTimerQueue.asyncAfter(deadline: .now() + clampedDelay, execute: item)
    }

    internal func stopMusicAppImmediatelyForQueueCutoff() {
        if PlaybackRouter.shared.isTestingEnvironment {
            return
        }
        if PlaybackRouter.shared.urlOpener == nil {
            if SystemMusicPlayerBridge.shared.stop() {
                return
            }
            MusicAppProvider.shared.getMusicApp()?.pause()
        }
        _ = AppleScriptExecutor.shared.execute("tell application \"Music\" to stop", maxWait: 1.2, reportTimeout: false)
    }

    /// Coordinates clean end-of-queue handling when the user presses Next on the final track with `repeatMode == "off"`.
    /// Stops live playback cleanly without falling through to `app.nextTrack()` while keeping the custom queue intact for Previous/Play.
    public func handleEndOfQueueManualNext() {
        PlaybackStateStore.shared.clearSeekTarget()
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = true
            PlaybackStateStore.shared.isStagingCloudTrack = false
            PlaybackStateStore.shared.isActivelyStagingInBuffer = false
            PlaybackStateStore.shared.activeLoadingStage = nil
            PlaybackStateStore.shared.activeLoadingStartedAt = nil
            PlaybackStateStore.shared.lastKnownPosition = 0.0
            PlaybackStateStore.shared.scheduledSmartTransitionStart = nil
            PlaybackStateStore.shared.lastSkipTime = .distantPast
        }
        PlaybackStateStore.shared.invalidateStatusCache(optimisticState: "stopped")
        PlaybackStateStore.shared.invalidateQueueCache()
        if !PlaybackRouter.shared.isTestingEnvironment {
            stopMusicAppImmediatelyForQueueCutoff()
            WebSocketServer.shared.broadcastStatus(includeQueue: true)
        }
    }

    /// Cleanly stops playback at the natural end of the active track when `stopAfterCurrentTrack` is armed,
    /// preserving the remaining custom queue (primed at the next track `0:00` for subsequent Play) and restoring Repeat/Shuffle invariants.
    public func completeStopAfterCurrentTrack(reason: String) {
        PlaybackStateStore.shared.clearSeekTarget()
        let (wasArmed, isCustom, repMode, isRadio) = PlaybackStateStore.shared.withLock { () -> (Bool, Bool, String, Bool) in
            let store = PlaybackStateStore.shared
            guard store.stopAfterCurrentTrack else {
                return (false, store.isCustomQueuePlayback, store.repeatMode, store.isRadioPlayback)
            }
            store.stopAfterCurrentTrack = false
            store.stopAfterCurrentPinnedTrack = nil
            store.isUserPaused = true
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
            store.activeLoadingStage = nil
            store.activeLoadingStartedAt = nil
            store.lastKnownPosition = 0.0
            store.scheduledSmartTransitionStart = nil
            store.activeOverlapTransition = nil
            store.hasTriggeredAdvanceForCurrentTrack = false
            store.currentTrackPlaybackConfirmed = false
            store.lastWasPlayingCloud = false
            store.lastSkipTime = .distantPast
            store.nativeQueuedUpcomingCatalogIds.removeAll()

            if store.isCustomQueuePlayback && !store.activeCustomQueue.isEmpty {
                let qCount = store.activeCustomQueue.count
                let curIdx = store.activeCustomQueueIndex
                var nextPrimedIdx = curIdx
                if curIdx + 1 < qCount {
                    nextPrimedIdx = curIdx + 1
                } else if store.repeatMode == "all" && qCount > 0 {
                    if store.isShuffleQueueActive && qCount > 1 {
                        let lastId = (curIdx >= 0 && curIdx < qCount) ? store.activeCustomQueue[curIdx].id : ""
                        var reshuffled = store.activeCustomQueue
                        reshuffled.shuffle()
                        if reshuffled.first?.id == lastId && reshuffled.count > 1 {
                            let swapIdx = Int.random(in: 1..<reshuffled.count)
                            reshuffled.swapAt(0, swapIdx)
                        }
                        store.activeCustomQueue = reshuffled
                    }
                    nextPrimedIdx = 0
                }
                store.activeCustomQueueIndex = nextPrimedIdx
                for i in 0..<store.activeCustomQueue.count {
                    store.activeCustomQueue[i].index = i + 1
                    store.activeCustomQueue[i].isCurrent = (i == nextPrimedIdx)
                }
                if nextPrimedIdx + 1 < store.activeCustomQueue.count {
                    store.latestUpcomingTracks = Array(store.activeCustomQueue[(nextPrimedIdx + 1)...])
                } else {
                    store.latestUpcomingTracks = []
                }
                if nextPrimedIdx > 0 && nextPrimedIdx <= store.activeCustomQueue.count {
                    store.latestHistoryTracks = Array(store.activeCustomQueue[0..<nextPrimedIdx].reversed())
                } else {
                    store.latestHistoryTracks = []
                }
            }
            store.bumpQueueRevisionLocked()
            return (true, store.isCustomQueuePlayback && !store.activeCustomQueue.isEmpty, store.repeatMode, store.isRadioPlayback)
        }
        guard wasArmed else { return }

        NSLog("[QueueManager] ⏸ Stop After Current Track triggered (%@) — stopping cleanly with queue intact", reason)
        PlaybackStateStore.shared.invalidateStatusCache(optimisticState: "stopped")
        PlaybackStateStore.shared.invalidateQueueCache()
        ExternalAmpTCPController.shared.notifyPlaybackState(isPlaying: false)

        if !PlaybackRouter.shared.isTestingEnvironment {
            stopMusicAppImmediatelyForQueueCutoff()
            if DLNADiscoveryManager.shared.hasActiveRenderer {
                DLNADiscoveryManager.shared.pause()
            }
            let restoredMusicAppRepeat = (isRadio || (isCustom && repMode == "all")) ? "off" : repMode
            if !isRadio {
                _ = SystemMusicPlayerBridge.shared.setRepeatMode(restoredMusicAppRepeat)
            }
            if let app = MusicAppProvider.shared.getMusicApp() {
                var rMode: MusicERpt = .off
                if restoredMusicAppRepeat == "all" { rMode = .all }
                else if restoredMusicAppRepeat == "one" { rMode = .one }
                app.songRepeat = rMode
            }
            if !isCustom && repMode != "one" {
                stopQueueMonitoring()
            }
            WebSocketServer.shared.broadcastStatus(includeQueue: true)
            WebSocketServer.shared.broadcastEvent(
                name: "toast",
                data: [
                    "message_ru": "⏸ Воспроизведение остановлено по окончании трека",
                    "message_en": "⏸ Playback stopped after current track"
                ]
            )
        }
    }

    public func handleSmartTransitionScheduleDetected(startSeconds: Double) {
        // Intentionally do NOT pre-cut custom/cloud queue tracks at MediaPlaybackCore's fade-out timestamp
        // (which occurs 3-25s before EOF and would chop off the song's ending).
    }

    public func handleImmediateSmartTransitionBegan(
        outgoingTitle: String? = nil,
        incomingTitle: String? = nil,
        incomingStartPos: Double? = nil
    ) {
        let shouldStopAfterCurrent: Bool = PlaybackStateStore.shared.withLock {
            let store = PlaybackStateStore.shared
            return store.stopAfterCurrentTrack && !store.isUserPaused
        }
        if shouldStopAfterCurrent {
            completeStopAfterCurrentTrack(reason: "smart-transition-stop-after")
            return
        }

        // Radio Repeat-One: immediately seek to 0:00 when Music.app begins an early station crossfade / Smart Transition,
        // preserving the active Apple Music Radio session without ever resetting or leaving radio!
        let isRadioRepeatOneCandidate: Bool = PlaybackStateStore.shared.withLock {
            let store = PlaybackStateStore.shared
            return !store.isCustomQueuePlayback
                && store.isRadioPlayback
                && store.repeatMode == "one"
                && !store.isUserPaused
                && Date().timeIntervalSince(store.lastRepeatOneRewindTime) >= 2.0
        }
        if isRadioRepeatOneCandidate {
            queueTimerQueue.async {
                let shouldRewindRadio: Bool = PlaybackStateStore.shared.withLock {
                    let store = PlaybackStateStore.shared
                    guard !store.isCustomQueuePlayback,
                          store.isRadioPlayback,
                          store.repeatMode == "one",
                          !store.isUserPaused,
                          Date().timeIntervalSince(store.lastRepeatOneRewindTime) >= 2.0 else {
                        return false
                    }
                    let cachedPos = store.lastPlayerStatusCache?.status.position ?? 0.0
                    let livePos = PlaybackRouter.shared.isTestingEnvironment ? cachedPos : (MusicAppProvider.shared.getMusicApp()?.playerPosition ?? cachedPos)
                    guard livePos > 2.5 else { return false }
                    store.lastRepeatOneRewindTime = Date()
                    return true
                }
                if shouldRewindRadio {
                    NSLog("[QueueManager] 🔂 Radio Repeat ONE: Immediate Smart Transition intercept — seeking radio track to 0:00!")
                    _ = PlaybackTransportController.shared.seek(to: 0.0)
                    if !PlaybackRouter.shared.isTestingEnvironment {
                        WebSocketServer.shared.broadcastStatus(includeQueue: false)
                    }
                }
            }
            return
        }

        // Instant Zero-Lag UI Transition when MediaPlaybackCore begins overlapped playback (`smartTransitionWillBegin` /
        // `overlappedPlaybackWillBegin`), which occurs 1-6s BEFORE Music.app reaches `pivotPoint` and emits `playerInfo`.
        // Runs synchronously in RAM (< 1 ms, zero AppleScript) so neither log parsing nor UI broadcast ever stalls!
        guard let outName = outgoingTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !outName.isEmpty,
              let inName = incomingTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !inName.isEmpty,
              outName.localizedCaseInsensitiveCompare(inName) != .orderedSame else {
            return
        }
        let startPos = max(0.0, incomingStartPos ?? 0.0)

        let customAdvanceTarget: (oldIdx: Int, newIdx: Int)? = PlaybackStateStore.shared.withLock {
            let store = PlaybackStateStore.shared
            guard store.isCustomQueuePlayback,
                  !store.activeCustomQueue.isEmpty,
                  !store.isUserPaused,
                  store.repeatMode != "one" else {
                return nil
            }
            let idx = store.activeCustomQueueIndex
            guard idx >= 0 && idx < store.activeCustomQueue.count else { return nil }
            let curExpected = store.activeCustomQueue[idx]
            // Single-shot idempotency: once activeIdx advances to `inName`, duplicate log lines with `outName` no longer match `curExpected`
            guard self.matchesExpectedQueueTrack(curExpected, candidateName: outName, candidateArtist: nil) else {
                return nil
            }
            let isAMR = (store.currentOriginalPlaylistName == "Очередь AMR")
            guard let nextIdx = self.resolveForwardMatchIndex(
                queueTracks: store.activeCustomQueue,
                activeIdx: idx,
                isAMRPlaylist: isAMR,
                candidateName: inName,
                candidateArtist: nil
            ) else {
                return nil
            }
            return (idx, nextIdx)
        }

        if let target = customAdvanceTarget {
            self.completeNaturalForwardQueueAdvance(
                from: target.oldIdx,
                to: target.newIdx,
                initialPosition: startPos,
                outgoingTitleOverride: outName
            )
            return
        }

        // Path B: Native Music.app playlist playing sequentially (`isCustomQueuePlayback == false`)
        // Strictly honor global lock hierarchy (`statusLock -> PlaybackStateStore.lock`): never acquire `statusLock` inside `PlaybackStateStore.withLock`.
        let nativeOverlapGate: (eligible: Bool, originalPl: String?) = PlaybackStateStore.shared.withLock {
            let store = PlaybackStateStore.shared
            guard !store.isCustomQueuePlayback,
                  !store.isRadioPlayback,
                  !store.isUserPaused,
                  store.repeatMode != "one" else {
                return (false, nil)
            }
            if let existing = store.activeOverlapTransition,
               existing.incomingTrack.name.localizedCaseInsensitiveCompare(inName) == .orderedSame,
               Date().timeIntervalSince(existing.startedAt) < 12.0 {
                return (false, nil)
            }
            return (true, store.currentOriginalPlaylistName)
        }
        guard nativeOverlapGate.eligible else { return }
        let nativePlName: String? = nativeOverlapGate.originalPl ?? PlayerStatusEngine.shared.cachedCurrentPlaylistName
        guard let plName = nativePlName?.trimmingCharacters(in: .whitespacesAndNewlines), !plName.isEmpty else {
            return
        }

        let cachedTracks = LibraryService.shared.peekCachedPlaylistTracks(name: plName)
        let matchedIncoming: TrackInfo = {
            if let outIdx = cachedTracks.firstIndex(where: { $0.name.localizedCaseInsensitiveCompare(outName) == .orderedSame }),
               outIdx + 1 < cachedTracks.count,
               cachedTracks[outIdx + 1].name.localizedCaseInsensitiveCompare(inName) == .orderedSame {
                return cachedTracks[outIdx + 1]
            }
            if let anyMatch = cachedTracks.first(where: { $0.name.localizedCaseInsensitiveCompare(inName) == .orderedSame }) {
                return anyMatch
            }
            return TrackInfo(id: "overlap", name: inName, artist: "")
        }()

        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.activeOverlapTransition = OverlapTransitionSnapshot(
                outgoingName: outName,
                incomingTrack: matchedIncoming,
                startedAt: Date(),
                initialPosition: startPos
            )
        }
        PlaybackStateStore.shared.invalidateQueueCache()
        PlaybackStateStore.shared.invalidateStatusCache()
        if !PlaybackRouter.shared.isTestingEnvironment {
            DispatchQueue.global(qos: .userInitiated).async {
                WebSocketServer.shared.broadcastStatus(includeQueue: true)
            }
        }
    }

    private enum QueueAdvanceAction {
        case none
        case stopAfterCurrent
        case playIndex(Int)
        case stopSingleTrack
        case transitionToArtistRadio(TrackInfo)
    }

    /// Advances, repeats, stops, or transitions to radio when a track in customQueue finishes or needs auto-advance.
    func advanceOrEndCustomQueueUnlocked(reason: String) {
        monitorLock.lock()
        defer { monitorLock.unlock() }

        let action: QueueAdvanceAction = PlaybackStateStore.shared.withLock {
            if PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack && reason != "manual-next" {
                NSLog("[QueueManager] ⏭ Ignoring duplicate advance trigger (%@) — already triggered for index %d", reason, PlaybackStateStore.shared.activeCustomQueueIndex)
                return .none
            }
            let activeIdx = PlaybackStateStore.shared.activeCustomQueueIndex
            let queueTracks = PlaybackStateStore.shared.activeCustomQueue
            guard !queueTracks.isEmpty else { return .none }

            if PlaybackStateStore.shared.stopAfterCurrentTrack && reason != "manual-next" {
                return .stopAfterCurrent
            }

            let repeatMode = PlaybackStateStore.shared.repeatMode
            let isShuf = PlaybackStateStore.shared.isShuffleQueueActive

            // Case 1: Repeat ONE track
            if repeatMode == "one" && activeIdx >= 0 && activeIdx < queueTracks.count {
                NSLog("[QueueManager] 🔂 Repeat ONE (%@): Replaying index %d: '%@'", reason, activeIdx, queueTracks[activeIdx].name)
                PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = true
                PlaybackStateStore.shared.lastWasPlayingCloud = false
                PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
                return .playIndex(activeIdx)
            }

            // Case 2: Next track in queue
            if activeIdx + 1 < queueTracks.count {
                let nextIdx = activeIdx + 1
                NSLog("[QueueManager] ⏭ Auto-advancing (%@) to index %d/%d: '%@' — '%@'", reason, nextIdx + 1, queueTracks.count, queueTracks[nextIdx].artist, queueTracks[nextIdx].name)
                PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = true
                PlaybackStateStore.shared.lastWasPlayingCloud = false
                PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
                return .playIndex(nextIdx)
            }

            let (searchQ, isFetching, curatorP, isFetchingCurator) = (
                PlaybackStateStore.shared.activeSearchQuery,
                PlaybackStateStore.shared.isFetchingNextSearchPage,
                PlaybackStateStore.shared.activeCuratorPrompt,
                PlaybackStateStore.shared.isFetchingNextCuratorPage
            )
            if (searchQ != nil && isFetching) || (curatorP != nil && isFetchingCurator) {
                return .none
            }

            // Case 3: End of queue reached (activeIdx + 1 >= queueTracks.count)
            if repeatMode == "all" {
                if isShuf && queueTracks.count > 1 {
                    let lastTrackId = (activeIdx < queueTracks.count) ? queueTracks[activeIdx].id : ""
                    var newQueue = queueTracks
                    newQueue.shuffle()
                    if newQueue.first?.id == lastTrackId && newQueue.count > 1 {
                        let swapIdx = Int.random(in: 1..<newQueue.count)
                        newQueue.swapAt(0, swapIdx)
                    }
                    for i in 0..<newQueue.count {
                        newQueue[i].index = i + 1
                    }
                    NSLog("[QueueManager] 🔁 Infinite shuffle loop (%@): Reshuffled %d tracks for next cycle. First track: '%@'", reason, newQueue.count, newQueue[0].name)
                    PlaybackStateStore.shared.activeCustomQueue = newQueue
                    PlaybackStateStore.shared.activeCustomQueueIndex = 0
                    PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = true
                    PlaybackStateStore.shared.lastWasPlayingCloud = false
                    PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
                    return .playIndex(0)
                } else {
                    NSLog("[QueueManager] 🔁 Repeat ALL loop (%@): Looping back to index 0: '%@'", reason, queueTracks[0].name)
                    PlaybackStateStore.shared.activeCustomQueueIndex = 0
                    PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = true
                    PlaybackStateStore.shared.lastWasPlayingCloud = false
                    PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
                    return .playIndex(0)
                }
            }

            // Case 4: No repeat (repeatMode == "off")
            if queueTracks.count <= 1 {
                NSLog("[QueueManager] ⏹ Single track completed with repeat=off (%@). Stopping playback cleanly without radio fallback.", reason)
                PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = true
                PlaybackStateStore.shared.isUserPaused = true
                PlaybackStateStore.shared.isCustomQueuePlayback = false
                PlaybackStateStore.shared.activeCustomQueue.removeAll()
                PlaybackStateStore.shared.activeCustomQueueIndex = 0
                PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
                PlaybackStateStore.shared.lastWasPlayingCloud = false
                return .stopSingleTrack
            } else {
                let lastTrack = (activeIdx < queueTracks.count) ? queueTracks[activeIdx] : queueTracks.last!
                NSLog("[QueueManager] 📻 Custom queue finished all %d tracks (%@)! Transitioning to artist radio for '%@'", queueTracks.count, reason, lastTrack.artist)
                PlaybackStateStore.shared.hasTriggeredAdvanceForCurrentTrack = true
                PlaybackStateStore.shared.isCustomQueuePlayback = false
                PlaybackStateStore.shared.activeCustomQueue.removeAll()
                PlaybackStateStore.shared.activeCustomQueueIndex = 0
                PlaybackStateStore.shared.currentTrackPlaybackConfirmed = false
                PlaybackStateStore.shared.lastWasPlayingCloud = false
                return .transitionToArtistRadio(lastTrack)
            }
        }

        switch action {
        case .none:
            return
        case .stopAfterCurrent:
            completeStopAfterCurrentTrack(reason: reason)
            return
        case .playIndex(let idx):
            let runPlayBlock = { [weak self] in
                guard let self = self else { return }
                let started = self.playQueueIndexUnlocked(idx)
                if PlaybackRouter.shared.isTestingEnvironment || !started {
                    PlaybackStateStore.shared.invalidateQueueCache()
                    PlaybackStateStore.shared.invalidateStatusCache()
                    WebSocketServer.shared.broadcastStatus(includeQueue: true)
                }
                if !PlaybackRouter.shared.isTestingEnvironment {
                    let capturedGen = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.playbackGeneration }
                    let schedulePostSwitchRefresh: (TimeInterval) -> Void = { delaySec in
                        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delaySec) {
                            let stillSameGen = PlaybackStateStore.shared.withLock {
                                PlaybackStateStore.shared.playbackGeneration == capturedGen
                            }
                            guard stillSameGen else { return }
                            let isClockSwitchStillBusy = AudioEngineController.shared.isHoldingTransportForHardwareClockLock
                                || CoreAudioDeviceManager.shared.isMutingGuardActive
                                || AudioEngineController.shared.isHardwareReconfigurationInFlight
                            if isClockSwitchStillBusy && delaySec < 1.0 {
                                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.65) {
                                    let stillValid = PlaybackStateStore.shared.withLock {
                                        PlaybackStateStore.shared.playbackGeneration == capturedGen
                                    }
                                    guard stillValid else { return }
                                    PlaybackStateStore.shared.invalidateQueueCache()
                                    PlaybackStateStore.shared.invalidateStatusCache()
                                    WebSocketServer.shared.broadcastStatus(includeQueue: true)
                                }
                                return
                            }
                            PlaybackStateStore.shared.invalidateQueueCache()
                            PlaybackStateStore.shared.invalidateStatusCache()
                            WebSocketServer.shared.broadcastStatus(includeQueue: true)
                        }
                    }
                    schedulePostSwitchRefresh(0.65)
                }
            }
            if PlaybackRouter.shared.isTestingEnvironment {
                runPlayBlock()
            } else {
                DispatchQueue.global(qos: .userInitiated).async(execute: runPlayBlock)
            }
        case .stopSingleTrack:
            _ = AppleScriptExecutor.shared.execute("tell application \"Music\" to stop")
            stopQueueMonitoring()
            PlaybackStateStore.shared.invalidateQueueCache()
            PlaybackStateStore.shared.invalidateStatusCache()
            WebSocketServer.shared.broadcastStatus(includeQueue: true)
        case .transitionToArtistRadio(let lastTrack):
            _ = AppleScriptExecutor.shared.execute("tell application \"Music\" to stop")
            stopQueueMonitoring()
            PlaybackStateStore.shared.invalidateQueueCache()
            PlaybackStateStore.shared.invalidateStatusCache()
            WebSocketServer.shared.broadcastStatus(includeQueue: true)
            Task.detached(priority: .userInitiated) {
                _ = await PlaybackRouter.shared.playStation(
                    url: "",
                    name: "Станция «\(lastTrack.artist)»",
                    type: "artist",
                    trackTitle: lastTrack.name,
                    artistName: lastTrack.artist
                )
            }
        }
    }

    /// Asynchronously resolves catalog duration when `Music.app` reports `duration == 0` for an Apple Music Radio stream,
    /// enabling exact pre-EOF `seek(to: 0.0)` looping without exiting the radio station.
    public func resolveRadioPinnedTrackDurationIfNeeded(name: String, artist: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !PlaybackRouter.shared.isTestingEnvironment else { return }
        let key = "\(cleanArtist.lowercased()):\(cleanName.lowercased())"
        let shouldStart: Bool = PlaybackStateStore.shared.withLock {
            if PlaybackStateStore.shared.resolvingRadioDurationTrackKey == key {
                return false
            }
            if let pinned = PlaybackStateStore.shared.repeatOnePinnedTrack,
               pinned.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame,
               pinned.duration > 5.0 {
                return false
            }
            PlaybackStateStore.shared.resolvingRadioDurationTrackKey = key
            return true
        }
        guard shouldStart else { return }

        Task.detached(priority: .userInitiated) {
            var resolvedDur: Double = 0
            if let sbDur = MusicAppProvider.shared.getMusicApp()?.currentTrack?.sbDuration, sbDur > 5.0 {
                resolvedDur = sbDur
            }
            if resolvedDur <= 5.0 {
                var cid = MusicKitManager.shared.getCachedTrackCatalogId(name: cleanName, artist: cleanArtist, album: "")
                if cid == nil {
                    cid = await MusicKitManager.shared.resolveCatalogSongIdInUserStorefront(name: cleanName, artist: cleanArtist)
                }
                if let validCid = cid,
                   let info = await MusicKitManager.shared.inspectCatalogSongDirectCloudEligibility(catalogId: validCid),
                   let catDur = info.durationSeconds, catDur > 5.0 {
                    resolvedDur = catDur
                }
            }
            PlaybackStateStore.shared.withLock {
                if PlaybackStateStore.shared.resolvingRadioDurationTrackKey == key {
                    PlaybackStateStore.shared.resolvingRadioDurationTrackKey = nil
                }
                guard resolvedDur > 5.0 else { return }
                if var pinned = PlaybackStateStore.shared.repeatOnePinnedTrack,
                   pinned.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame {
                    pinned.duration = resolvedDur
                    PlaybackStateStore.shared.repeatOnePinnedTrack = pinned
                }
                if var cached = PlaybackStateStore.shared.lastPlayerStatusCache,
                   cached.status.isRadio,
                   cached.status.track?.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame,
                   cached.status.duration <= 0 {
                    cached.status.duration = resolvedDur
                    cached.status.track?.duration = resolvedDur
                    PlaybackStateStore.shared.lastPlayerStatusCache = cached
                }
            }
        }
    }

    /// Enforces `repeatMode == "one"` during Apple Music Radio, Subscription Playlists, and Native Playlists:
    /// - On Radio: seeks to `0:00` before track end / station crossfade without leaving the radio station.
    /// - On Native / Subscription Playlists: lets `Music.app` loop sample-accurately when `songRepeat == .one`,
    ///   while catching pre-buffered `AVQueuePlayer` next-track jumps (`previousTrack`) or streaming containers that refuse `songRepeat == .one`.
    func enforceRadioRepeatOneLocked(triggerTrackName: String? = nil, triggerArtistName: String? = nil) {
        let (repMode, isRadio, stationName, pinnedTrack, lastRewind, lastSkip, isUserPaused, isStaging, scheduledSmartStart) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.repeatMode,
                PlaybackStateStore.shared.isRadioPlayback,
                PlaybackStateStore.shared.activeStationName,
                PlaybackStateStore.shared.repeatOnePinnedTrack,
                PlaybackStateStore.shared.lastRepeatOneRewindTime,
                PlaybackStateStore.shared.lastSkipTime,
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.isStagingCloudTrack,
                PlaybackStateStore.shared.scheduledSmartTransitionStart
            )
        }
        guard repMode == "one", !isUserPaused, !isStaging else { return }

        let status = PlayerStatusEngine.shared.getPlayerStatus()
        let activeRadio = isRadio || status.isRadio
        if !activeRadio && status.playerState == "stopped",
           pinnedTrack != nil,
           !PlaybackRouter.shared.isTestingEnvironment,
           Date().timeIntervalSince(lastRewind) >= 2.0 {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastRepeatOneRewindTime = Date()
            }
            NSLog("[QueueManager] 🔂 Native Repeat ONE: Track stopped at EOF — restarting pinned track from 0:00")
            if let app = MusicAppProvider.shared.getMusicApp() {
                app.songRepeat = .one
                app.playpause()
                if app.playerState != .playing {
                    _ = AppleScriptExecutor.shared.execute(
                        "tell application \"Music\" to try\nset song repeat to one\nplay\nend try",
                        maxWait: 1.5,
                        reportTimeout: false
                    )
                }
            } else {
                _ = AppleScriptExecutor.shared.execute(
                    "tell application \"Music\" to try\nset song repeat to one\nplay\nend try",
                    maxWait: 1.5,
                    reportTimeout: false
                )
            }
            PlaybackStateStore.shared.invalidateStatusCache()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            return
        }
        guard status.playerState == "playing" else { return }

        let rawName = (triggerTrackName?.isEmpty == false) ? triggerTrackName! : (status.track?.name ?? "")
        let curName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let curArtist = ((triggerArtistName != nil) ? triggerArtistName! : (status.track?.artist ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !curName.isEmpty else { return }

        let lowerName = curName.lowercased()
        if (lowerName.hasPrefix("станция:") || lowerName.hasPrefix("station:") || curName == (stationName ?? "")) &&
            (curArtist.isEmpty || curArtist == "Apple Music") {
            return
        }

        if !activeRadio {
            let isRecentUserSkip = Date().timeIntervalSince(lastSkip) < 3.5
            if pinnedTrack == nil || isRecentUserSkip {
                let candidate = status.track ?? TrackInfo(
                    id: "native_pinned",
                    numericId: nil,
                    name: curName,
                    artist: curArtist,
                    album: "",
                    duration: status.duration,
                    hasArtwork: false,
                    artworkUrl: "",
                    favorited: false,
                    isLocal: false,
                    url: nil,
                    index: 1
                )
                PlaybackStateStore.shared.withLock {
                    PlaybackStateStore.shared.repeatOnePinnedTrack = candidate
                }
                return
            }

            if let pinned = pinnedTrack,
               !matchesExpectedQueueTrack(pinned, candidateName: curName, candidateArtist: curArtist),
               Date().timeIntervalSince(lastRewind) >= 2.5 {
                PlaybackStateStore.shared.withLock {
                    PlaybackStateStore.shared.lastRepeatOneRewindTime = Date()
                }
                NSLog("[QueueManager] 🔂 Native Repeat ONE: Music.app advanced from '%@' to pre-buffered '%@' — stepping back to pinned track!",
                      pinned.name, curName)
                BitPerfectLogMonitor.shared.clearPendingNextTrackFormat()
                if !PlaybackRouter.shared.isTestingEnvironment {
                    _ = SystemMusicPlayerBridge.shared.setRepeatMode("one")
                    if let app = MusicAppProvider.shared.getMusicApp() {
                        app.songRepeat = .one
                        app.previousTrack()
                    } else {
                        _ = AppleScriptExecutor.shared.execute(
                            "tell application \"Music\"\ntry\nset song repeat to one\nprevious track\nend try\nend tell",
                            maxWait: 1.5,
                            reportTimeout: false
                        )
                    }
                    PlaybackStateStore.shared.invalidateStatusCache()
                    PlaybackStateStore.shared.invalidateQueueCache()
                    WebSocketServer.shared.broadcastStatus(includeQueue: true)
                }
                return
            }

            // If Music.app refuses `songRepeat == .one` on a streaming subscription playlist container,
            // proactively loop at `dur - 0.35s` so Repeat One still works seamlessly.
            if !PlaybackRouter.shared.isTestingEnvironment,
               let app = MusicAppProvider.shared.getMusicApp() {
                if app.songRepeat != .one {
                    app.songRepeat = .one
                }
                if app.songRepeat != .one {
                    let dur = max(status.duration, pinnedTrack?.duration ?? 0.0)
                    guard dur > 5.0 else { return }
                    var livePos = status.position
                    if dur - livePos <= 5.0 {
                        let directPos = app.playerPosition
                        if directPos > 0 { livePos = directPos }
                    }
                    let remaining = max(1.0, dur - 0.35) - livePos
                    if remaining <= 0.0 && Date().timeIntervalSince(lastRewind) >= 2.0 {
                        PlaybackStateStore.shared.withLock {
                            PlaybackStateStore.shared.lastRepeatOneRewindTime = Date()
                        }
                        NSLog("[QueueManager] 🔂 Subscription Repeat ONE: Seeking '%@' at %.2f/%.2fs to 0:00", curName, livePos, dur)
                        _ = PlaybackTransportController.shared.seek(to: 0.0)
                        WebSocketServer.shared.broadcastStatus(includeQueue: false)
                    } else if remaining > 0.0 && remaining <= 0.65 {
                        let wakeDelay = max(0.02, min(remaining + 0.01, remaining * 0.6))
                        self.schedulePrecisionCutoffWakeup(delay: wakeDelay)
                    }
                }
            }
            return
        }

        var currentPinned = pinnedTrack
        if currentPinned == nil || !isTrackMatching(expected: currentPinned!, candidateName: curName, candidateArtist: curArtist) {
            // Update pinned track in-place (e.g. after manual Next or station start) — NEVER call `playSearchResults`,
            // which would exit and destroy the active Apple Music Radio session!
            let candidate = status.track ?? TrackInfo(
                id: "radio_pinned",
                numericId: nil,
                name: curName,
                artist: curArtist,
                album: "",
                duration: status.duration,
                hasArtwork: false,
                artworkUrl: "",
                favorited: false,
                isLocal: false,
                url: nil,
                index: 1
            )
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.repeatOnePinnedTrack = candidate
                PlaybackStateStore.shared.scheduledSmartTransitionStart = nil
            }
            currentPinned = candidate
        }

        var dur = status.duration
        if dur <= 5.0, let pinnedDur = currentPinned?.duration, pinnedDur > 5.0 {
            dur = pinnedDur
        }
        if dur <= 5.0, !PlaybackRouter.shared.isTestingEnvironment,
           let sbDur = MusicAppProvider.shared.getMusicApp()?.currentTrack?.sbDuration, sbDur > 5.0 {
            dur = sbDur
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.repeatOnePinnedTrack?.duration = sbDur
            }
        }
        if dur <= 5.0 {
            resolveRadioPinnedTrackDurationIfNeeded(name: curName, artist: curArtist)
            return
        }

        var livePos = status.position
        if dur - livePos <= 8.0, !PlaybackRouter.shared.isTestingEnvironment, let app = MusicAppProvider.shared.getMusicApp() {
            let directPos = app.playerPosition
            if directPos > 0 {
                livePos = directPos
            }
        }

        let validSmartStart: Double? = {
            guard let s = scheduledSmartStart,
                  dur > 8.0,
                  s >= max(4.0, max(dur * 0.55, dur - 38.0)),
                  s <= dur + 0.5 else {
                return nil
            }
            return s
        }()
        let baseRewindPos = max(1.0, dur - 1.85)
        let rewindThreshold = validSmartStart.map { max(1.0, min(baseRewindPos, $0 - 0.45)) } ?? baseRewindPos
        let remaining = rewindThreshold - livePos

        if remaining <= 0.0 && Date().timeIntervalSince(lastRewind) >= 2.0 {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastRepeatOneRewindTime = Date()
            }
            NSLog("[QueueManager] 🔂 Radio Repeat ONE: Seeking '%@' at %.2f/%.2fs to 0:00 (keeping radio station active)", curName, livePos, dur)
            _ = PlaybackTransportController.shared.seek(to: 0.0)
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        } else if !PlaybackRouter.shared.isTestingEnvironment && remaining > 0.0 && remaining <= 0.85 {
            let wakeDelay = max(0.02, min(remaining + 0.01, remaining * 0.6))
            self.schedulePrecisionCutoffWakeup(delay: wakeDelay)
        }
    }

    /// Enforces `stopAfterCurrentTrack` when playing a native local playlist, album, or radio station (`isCustomQueuePlayback == false`).
    func enforceNativeStopAfterCurrentLocked(triggerTrackName: String? = nil, triggerArtistName: String? = nil) {
        let (stopArmed, pinnedTrack, lastSkip, isUserPaused, isStaging, stationName) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.stopAfterCurrentTrack,
                PlaybackStateStore.shared.stopAfterCurrentPinnedTrack,
                PlaybackStateStore.shared.lastSkipTime,
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.isStagingCloudTrack,
                PlaybackStateStore.shared.activeStationName
            )
        }
        guard stopArmed, !isUserPaused, !isStaging else { return }

        let status = PlayerStatusEngine.shared.getPlayerStatus()
        if status.playerState == "stopped" {
            if pinnedTrack != nil {
                completeStopAfterCurrentTrack(reason: "native-eof-stopped")
            }
            return
        }
        guard status.playerState == "playing" else { return }

        let rawName = (triggerTrackName?.isEmpty == false) ? triggerTrackName! : (status.track?.name ?? "")
        let curName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let curArtist = ((triggerArtistName != nil) ? triggerArtistName! : (status.track?.artist ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !curName.isEmpty else { return }

        let lowerName = curName.lowercased()
        if (lowerName.hasPrefix("станция:") || lowerName.hasPrefix("station:") || curName == (stationName ?? "")) &&
            (curArtist.isEmpty || curArtist == "Apple Music") {
            return
        }

        let isRecentUserSkip = Date().timeIntervalSince(lastSkip) < 3.5
        if pinnedTrack == nil || isRecentUserSkip {
            let candidate = status.track ?? TrackInfo(
                id: "stop_after_pinned",
                numericId: nil,
                name: curName,
                artist: curArtist,
                album: "",
                duration: status.duration
            )
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.stopAfterCurrentPinnedTrack = candidate
            }
            if isRecentUserSkip {
                return
            }
        } else if let pinned = pinnedTrack,
                  !matchesExpectedQueueTrack(pinned, candidateName: curName, candidateArtist: curArtist, candidateDbId: status.track?.numericId) {
            completeStopAfterCurrentTrack(reason: "native-track-transition")
            return
        }

        var dur = status.duration
        if dur <= 5.0, let pDur = pinnedTrack?.duration, pDur > 5.0 {
            dur = pDur
        }
        guard dur > 5.0 else { return }

        var livePos = status.position
        if dur - livePos <= 5.0, !PlaybackRouter.shared.isTestingEnvironment, let app = MusicAppProvider.shared.getMusicApp() {
            let directPos = app.playerPosition
            if directPos > 0 {
                livePos = directPos
            }
        }
        let cutoffPos = dur - 0.18
        let remaining = cutoffPos - livePos
        if livePos > 1.0 && remaining <= 0.0 {
            completeStopAfterCurrentTrack(reason: "native-smooth-eof")
        } else if !PlaybackRouter.shared.isTestingEnvironment && livePos > 1.0 && remaining > 0.0 && remaining <= 0.45 {
            let wakeDelay = max(0.015, min(remaining + 0.008, remaining * 0.65))
            self.schedulePrecisionCutoffWakeup(delay: wakeDelay)
        }
    }
}
