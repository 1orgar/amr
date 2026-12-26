//
//  QueueManager+Mutation.swift
//  AMRMac
//
//  Linn Kazoo-style live queue mutations (Play Next, Add to Queue, Move/Reorder,
//  Remove, Clear Upcoming) with Optimistic Queue Revision and full Shuffle-Off restoration.
//

import Foundation
import ScriptingBridge

extension QueueManager {
    private func syncQueueSlicesAndReindexUnlocked() {
        let curIdx = PlaybackStateStore.shared.activeCustomQueueIndex
        for i in 0..<PlaybackStateStore.shared.activeCustomQueue.count {
            PlaybackStateStore.shared.activeCustomQueue[i].index = i + 1
            PlaybackStateStore.shared.activeCustomQueue[i].isCurrent = (i == curIdx)
        }
        for i in 0..<PlaybackStateStore.shared.originalCustomQueue.count {
            PlaybackStateStore.shared.originalCustomQueue[i].index = i + 1
        }
        let q = PlaybackStateStore.shared.activeCustomQueue
        if curIdx + 1 < q.count {
            PlaybackStateStore.shared.latestUpcomingTracks = Array(q[(curIdx + 1)...])
        } else {
            PlaybackStateStore.shared.latestUpcomingTracks = []
        }
        if curIdx > 0 && curIdx <= q.count {
            PlaybackStateStore.shared.latestHistoryTracks = Array(q[0..<curIdx].reversed())
        } else {
            PlaybackStateStore.shared.latestHistoryTracks = []
        }
        PlaybackStateStore.shared.nativeQueuedUpcomingCatalogIds.removeAll()
        PlaybackStateStore.shared.playbackQueueCache = nil
        PlaybackStateStore.shared.bumpQueueRevisionLocked()
    }

    private func syncMusicAppAfterCustomQueuePromotion() {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return }
        let (repMode, stopAfter) = PlaybackStateStore.shared.withLock {
            (PlaybackStateStore.shared.repeatMode, PlaybackStateStore.shared.stopAfterCurrentTrack)
        }
        if let app = MusicAppProvider.shared.getMusicApp() {
            if app.shuffleEnabled == true {
                app.shuffleEnabled = false
            }
            if repMode == "all" || stopAfter {
                app.songRepeat = .off
            }
        }
        if repMode == "all" || stopAfter {
            _ = SystemMusicPlayerBridge.shared.setRepeatMode("off")
        }
    }

    private func insertIntoOriginalCustomQueueUnlocked(
        tracks newTracks: [TrackInfo],
        playNext: Bool,
        anchorTrack: TrackInfo?
    ) {
        if PlaybackStateStore.shared.originalCustomQueue.isEmpty {
            PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
            return
        }
        if playNext, let anchor = anchorTrack {
            let orig = PlaybackStateStore.shared.originalCustomQueue
            if let anchorIdx = orig.firstIndex(where: { !anchor.id.isEmpty && $0.id == anchor.id })
                ?? orig.firstIndex(where: { !anchor.name.isEmpty && $0.name == anchor.name && $0.artist == anchor.artist }) {
                let insertPos = min(orig.count, anchorIdx + 1)
                PlaybackStateStore.shared.originalCustomQueue.insert(contentsOf: newTracks, at: insertPos)
                return
            }
        }
        PlaybackStateStore.shared.originalCustomQueue.append(contentsOf: newTracks)
    }

    private func buildCustomQueueFromNativePlaylistSnapshot(
        _ q: PlaybackQueueInfo,
        currentTrack: TrackInfo?
    ) -> (activeQueue: [TrackInfo], activeIndex: Int, unshuffledBase: [TrackInfo]) {
        if !q.tracks.isEmpty {
            let clampedIdx = min(max(0, q.currentIndex), q.tracks.count - 1)
            if !q.shuffle {
                return (q.tracks, clampedIdx, q.tracks)
            }
            // In native shuffle mode, construct [history (oldest..newest)] + [currentTrack] + [upcoming]
            let historyChronological = Array(q.historyTracks.reversed())
            let cur = currentTrack ?? q.tracks[clampedIdx]
            let combined = historyChronological + [cur] + q.upcomingTracks
            return (combined, historyChronological.count, q.tracks)
        }
        var fallbackQueue = [TrackInfo]()
        if let cur = currentTrack {
            fallbackQueue.append(cur)
        }
        if !q.upcomingTracks.isEmpty {
            fallbackQueue.append(contentsOf: q.upcomingTracks)
        }
        return (fallbackQueue, 0, fallbackQueue)
    }

    private func applyPromotedSnapshotBaseStateUnlocked(
        _ converted: (activeQueue: [TrackInfo], activeIndex: Int, unshuffledBase: [TrackInfo]),
        queueSnapshot q: PlaybackQueueInfo
    ) {
        PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
        PlaybackStateStore.shared.activeSearchQuery = nil
        PlaybackStateStore.shared.isFetchingNextSearchPage = false
        PlaybackStateStore.shared.activeCuratorPrompt = nil
        PlaybackStateStore.shared.isFetchingNextCuratorPage = false
        PlaybackStateStore.shared.isRadioPlayback = false
        PlaybackStateStore.shared.activeStationName = nil
        PlaybackStateStore.shared.lastCloudPlayTime = Date()
        PlaybackStateStore.shared.lastWasPlayingCloud = true
        PlaybackStateStore.shared.activeCustomQueue = converted.activeQueue
        PlaybackStateStore.shared.originalCustomQueue = converted.unshuffledBase
        PlaybackStateStore.shared.activeCustomQueueIndex = converted.activeIndex
        PlaybackStateStore.shared.isCustomQueuePlayback = true
        PlaybackStateStore.shared.isShuffleQueueActive = q.shuffle
        PlaybackStateStore.shared.currentTrackPlaybackConfirmed = true
        PlaybackStateStore.shared.activeCustomQueueName = q.playlist.isEmpty ? "Очередь" : q.playlist
    }

    // MARK: - Enqueue Operations

    public func enqueueTrack(_ track: TrackInfo, playNext: Bool) async -> Bool {
        let (hasCustom, genBefore) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isCustomQueuePlayback && !PlaybackStateStore.shared.activeCustomQueue.isEmpty,
                PlaybackStateStore.shared.playbackGeneration
            )
        }

        if !hasCustom {
            let q = await getPlaybackQueue()
            let curTrack = PlayerStatusEngine.shared.getPlayerStatus().track

            var shouldPlayFirst = false
            var didPromote = false
            let res = PlaybackStateStore.shared.withLock { () -> Bool in
                if PlaybackStateStore.shared.playbackGeneration != genBefore {
                    guard PlaybackStateStore.shared.isCustomQueuePlayback &&
                          !PlaybackStateStore.shared.activeCustomQueue.isEmpty else {
                        return false
                    }
                    let curIdx = PlaybackStateStore.shared.activeCustomQueueIndex
                    let anchor = (curIdx >= 0 && curIdx < PlaybackStateStore.shared.activeCustomQueue.count)
                        ? PlaybackStateStore.shared.activeCustomQueue[curIdx]
                        : nil
                    PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
                    if playNext {
                        let insertIdx = min(PlaybackStateStore.shared.activeCustomQueue.count, curIdx + 1)
                        PlaybackStateStore.shared.activeCustomQueue.insert(track, at: insertIdx)
                    } else {
                        PlaybackStateStore.shared.activeCustomQueue.append(track)
                    }
                    insertIntoOriginalCustomQueueUnlocked(tracks: [track], playNext: playNext, anchorTrack: anchor)
                    syncQueueSlicesAndReindexUnlocked()
                    return true
                }

                let converted = buildCustomQueueFromNativePlaylistSnapshot(q, currentTrack: curTrack)
                if converted.activeQueue.isEmpty {
                    PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
                    PlaybackStateStore.shared.activeSearchQuery = nil
                    PlaybackStateStore.shared.isFetchingNextSearchPage = false
                    PlaybackStateStore.shared.activeCuratorPrompt = nil
                    PlaybackStateStore.shared.isFetchingNextCuratorPage = false
                    PlaybackStateStore.shared.isRadioPlayback = false
                    PlaybackStateStore.shared.activeStationName = nil
                    PlaybackStateStore.shared.lastCloudPlayTime = Date()
                    PlaybackStateStore.shared.activeCustomQueue = [track]
                    PlaybackStateStore.shared.originalCustomQueue = [track]
                    PlaybackStateStore.shared.activeCustomQueueIndex = 0
                    PlaybackStateStore.shared.isCustomQueuePlayback = true
                    PlaybackStateStore.shared.activeCustomQueueName = "Очередь"
                    syncQueueSlicesAndReindexUnlocked()
                    shouldPlayFirst = true
                    return true
                }

                let baseIdx = converted.activeIndex
                let anchor = (baseIdx >= 0 && baseIdx < converted.activeQueue.count) ? converted.activeQueue[baseIdx] : curTrack
                applyPromotedSnapshotBaseStateUnlocked(converted, queueSnapshot: q)
                didPromote = true

                if playNext {
                    let insertIdx = min(PlaybackStateStore.shared.activeCustomQueue.count, baseIdx + 1)
                    PlaybackStateStore.shared.activeCustomQueue.insert(track, at: insertIdx)
                } else {
                    PlaybackStateStore.shared.activeCustomQueue.append(track)
                }
                insertIntoOriginalCustomQueueUnlocked(tracks: [track], playNext: playNext, anchorTrack: anchor)
                syncQueueSlicesAndReindexUnlocked()
                return true
            }
            PlaybackStateStore.shared.invalidateQueueCache()
            if didPromote {
                syncMusicAppAfterCustomQueuePromotion()
            }
            if res {
                startQueueMonitoring()
                let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
                PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 5, immediate: true)
            }
            if shouldPlayFirst {
                return playQueueIndexUnlocked(0)
            }
            return res
        }

        let res = PlaybackStateStore.shared.withLock { () -> Bool in
            let curIdx = PlaybackStateStore.shared.activeCustomQueueIndex
            let anchor = (curIdx >= 0 && curIdx < PlaybackStateStore.shared.activeCustomQueue.count)
                ? PlaybackStateStore.shared.activeCustomQueue[curIdx]
                : nil
            if PlaybackStateStore.shared.originalCustomQueue.isEmpty {
                PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
            }
            PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
            if playNext {
                let insertIdx = min(PlaybackStateStore.shared.activeCustomQueue.count, curIdx + 1)
                PlaybackStateStore.shared.activeCustomQueue.insert(track, at: insertIdx)
            } else {
                PlaybackStateStore.shared.activeCustomQueue.append(track)
            }
            insertIntoOriginalCustomQueueUnlocked(tracks: [track], playNext: playNext, anchorTrack: anchor)
            syncQueueSlicesAndReindexUnlocked()
            return true
        }
        PlaybackStateStore.shared.invalidateQueueCache()
        if res {
            let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
            PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 5, immediate: true)
        }
        return res
    }

    public func enqueueTracks(_ tracks: [TrackInfo], playNext: Bool) async -> Bool {
        guard !tracks.isEmpty else { return false }
        let (hasCustom, genBefore) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isCustomQueuePlayback && !PlaybackStateStore.shared.activeCustomQueue.isEmpty,
                PlaybackStateStore.shared.playbackGeneration
            )
        }

        if !hasCustom {
            let q = await getPlaybackQueue()
            let curTrack = PlayerStatusEngine.shared.getPlayerStatus().track

            var shouldPlayCustomTracks = false
            var didPromote = false
            let res = PlaybackStateStore.shared.withLock { () -> Bool in
                if PlaybackStateStore.shared.playbackGeneration != genBefore {
                    guard PlaybackStateStore.shared.isCustomQueuePlayback &&
                          !PlaybackStateStore.shared.activeCustomQueue.isEmpty else {
                        return false
                    }
                    let curIdx = PlaybackStateStore.shared.activeCustomQueueIndex
                    let anchor = (curIdx >= 0 && curIdx < PlaybackStateStore.shared.activeCustomQueue.count)
                        ? PlaybackStateStore.shared.activeCustomQueue[curIdx]
                        : nil
                    PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
                    if playNext {
                        let insertIdx = min(PlaybackStateStore.shared.activeCustomQueue.count, curIdx + 1)
                        PlaybackStateStore.shared.activeCustomQueue.insert(contentsOf: tracks, at: insertIdx)
                    } else {
                        PlaybackStateStore.shared.activeCustomQueue.append(contentsOf: tracks)
                    }
                    insertIntoOriginalCustomQueueUnlocked(tracks: tracks, playNext: playNext, anchorTrack: anchor)
                    syncQueueSlicesAndReindexUnlocked()
                    return true
                }

                let converted = buildCustomQueueFromNativePlaylistSnapshot(q, currentTrack: curTrack)
                if converted.activeQueue.isEmpty {
                    shouldPlayCustomTracks = true
                    return true
                }

                let baseIdx = converted.activeIndex
                let anchor = (baseIdx >= 0 && baseIdx < converted.activeQueue.count) ? converted.activeQueue[baseIdx] : curTrack
                applyPromotedSnapshotBaseStateUnlocked(converted, queueSnapshot: q)
                didPromote = true

                if playNext {
                    let insertIdx = min(PlaybackStateStore.shared.activeCustomQueue.count, baseIdx + 1)
                    PlaybackStateStore.shared.activeCustomQueue.insert(contentsOf: tracks, at: insertIdx)
                } else {
                    PlaybackStateStore.shared.activeCustomQueue.append(contentsOf: tracks)
                }
                insertIntoOriginalCustomQueueUnlocked(tracks: tracks, playNext: playNext, anchorTrack: anchor)
                syncQueueSlicesAndReindexUnlocked()
                return true
            }
            if shouldPlayCustomTracks {
                return PlaybackRouter.shared.playCustomTracksUnlocked(tracks, startIndex: 0, shuffle: false, queueName: "Очередь")
            }
            PlaybackStateStore.shared.invalidateQueueCache()
            if didPromote {
                syncMusicAppAfterCustomQueuePromotion()
            }
            if res {
                startQueueMonitoring()
                let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
                PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 6, immediate: true)
            }
            return res
        }

        let res = PlaybackStateStore.shared.withLock { () -> Bool in
            let curIdx = PlaybackStateStore.shared.activeCustomQueueIndex
            let anchor = (curIdx >= 0 && curIdx < PlaybackStateStore.shared.activeCustomQueue.count)
                ? PlaybackStateStore.shared.activeCustomQueue[curIdx]
                : nil
            if PlaybackStateStore.shared.originalCustomQueue.isEmpty {
                PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
            }
            PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
            if playNext {
                let insertIdx = min(PlaybackStateStore.shared.activeCustomQueue.count, curIdx + 1)
                PlaybackStateStore.shared.activeCustomQueue.insert(contentsOf: tracks, at: insertIdx)
            } else {
                PlaybackStateStore.shared.activeCustomQueue.append(contentsOf: tracks)
            }
            insertIntoOriginalCustomQueueUnlocked(tracks: tracks, playNext: playNext, anchorTrack: anchor)
            syncQueueSlicesAndReindexUnlocked()
            return true
        }
        PlaybackStateStore.shared.invalidateQueueCache()
        if res {
            let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
            PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 6, immediate: true)
        }
        return res
    }

    // MARK: - Live Reorder (`↑` / Play Next Promotion / Drag)

    public func moveQueueTrack(from sourceIndex: Int, to destinationIndex: Int) async -> Bool {
        guard sourceIndex >= 0 && destinationIndex >= 0 else { return false }

        var handledCustom = false
        var customResult = false
        var genBefore: UInt64 = 0

        PlaybackStateStore.shared.withLock {
            genBefore = PlaybackStateStore.shared.playbackGeneration
            guard PlaybackStateStore.shared.isCustomQueuePlayback,
                  !PlaybackStateStore.shared.activeCustomQueue.isEmpty else {
                return
            }
            handledCustom = true
            let curIdx = PlaybackStateStore.shared.activeCustomQueueIndex
            let upcomingCount = max(0, PlaybackStateStore.shared.activeCustomQueue.count - (curIdx + 1))
            guard sourceIndex < upcomingCount && destinationIndex < upcomingCount else {
                customResult = false
                return
            }
            if sourceIndex == destinationIndex {
                customResult = true
                return
            }
            let absFrom = curIdx + 1 + sourceIndex
            let absTo = curIdx + 1 + destinationIndex
            PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
            let moved = PlaybackStateStore.shared.activeCustomQueue.remove(at: absFrom)
            PlaybackStateStore.shared.activeCustomQueue.insert(moved, at: absTo)
            if !PlaybackStateStore.shared.isShuffleQueueActive {
                PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
            } else if PlaybackStateStore.shared.originalCustomQueue.isEmpty {
                PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
            }
            syncQueueSlicesAndReindexUnlocked()
            customResult = true
        }

        if handledCustom {
            PlaybackStateStore.shared.invalidateQueueCache()
            if customResult && min(sourceIndex, destinationIndex) < 5 {
                let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
                PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 5, immediate: true)
            }
            return customResult
        }

        let q = await getPlaybackQueue()
        let curTrack = PlayerStatusEngine.shared.getPlayerStatus().track
        var didPromote = false

        let res = PlaybackStateStore.shared.withLock { () -> Bool in
            guard PlaybackStateStore.shared.playbackGeneration == genBefore else {
                return false
            }
            let converted = buildCustomQueueFromNativePlaylistSnapshot(q, currentTrack: curTrack)
            let curIdx = converted.activeIndex
            let upcomingCount = max(0, converted.activeQueue.count - (curIdx + 1))
            guard sourceIndex < upcomingCount && destinationIndex < upcomingCount else {
                return false
            }
            applyPromotedSnapshotBaseStateUnlocked(converted, queueSnapshot: q)
            didPromote = true
            if sourceIndex != destinationIndex {
                let absFrom = curIdx + 1 + sourceIndex
                let absTo = curIdx + 1 + destinationIndex
                let moved = PlaybackStateStore.shared.activeCustomQueue.remove(at: absFrom)
                PlaybackStateStore.shared.activeCustomQueue.insert(moved, at: absTo)
                if !PlaybackStateStore.shared.isShuffleQueueActive {
                    PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
                }
            }
            syncQueueSlicesAndReindexUnlocked()
            return true
        }
        PlaybackStateStore.shared.invalidateQueueCache()
        if didPromote {
            syncMusicAppAfterCustomQueuePromotion()
        }
        if res {
            startQueueMonitoring()
            if min(sourceIndex, destinationIndex) < 5 {
                let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
                PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 5, immediate: true)
            }
        }
        return res
    }

    // MARK: - Live Remove & Clear

    public func removeQueueTrack(at index: Int) async -> Bool {
        var handledCustom = false
        var customResult = false
        var genBefore: UInt64 = 0

        PlaybackStateStore.shared.withLock {
            genBefore = PlaybackStateStore.shared.playbackGeneration
            guard PlaybackStateStore.shared.isCustomQueuePlayback,
                  !PlaybackStateStore.shared.activeCustomQueue.isEmpty else {
                return
            }
            handledCustom = true
            let targetIdx = PlaybackStateStore.shared.activeCustomQueueIndex + 1 + index
            guard index >= 0
                    && targetIdx > PlaybackStateStore.shared.activeCustomQueueIndex
                    && targetIdx < PlaybackStateStore.shared.activeCustomQueue.count else {
                customResult = false
                return
            }
            PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
            let removed = PlaybackStateStore.shared.activeCustomQueue.remove(at: targetIdx)
            if let origIdx = PlaybackStateStore.shared.originalCustomQueue.lastIndex(where: {
                (!removed.id.isEmpty && $0.id == removed.id) || ($0.name == removed.name && $0.artist == removed.artist)
            }) {
                PlaybackStateStore.shared.originalCustomQueue.remove(at: origIdx)
            }
            syncQueueSlicesAndReindexUnlocked()
            customResult = true
        }

        if handledCustom {
            PlaybackStateStore.shared.invalidateQueueCache()
            if customResult {
                let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
                PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 4, immediate: true)
            }
            return customResult
        }

        let q = await getPlaybackQueue()
        guard index >= 0 else { return false }
        let curTrack = PlayerStatusEngine.shared.getPlayerStatus().track
        var didPromote = false

        let res = PlaybackStateStore.shared.withLock { () -> Bool in
            guard PlaybackStateStore.shared.playbackGeneration == genBefore else {
                return false
            }
            let converted = buildCustomQueueFromNativePlaylistSnapshot(q, currentTrack: curTrack)
            let curIdx = converted.activeIndex
            let targetIdx = curIdx + 1 + index
            guard targetIdx > curIdx && targetIdx < converted.activeQueue.count else {
                return false
            }
            applyPromotedSnapshotBaseStateUnlocked(converted, queueSnapshot: q)
            didPromote = true
            let removed = PlaybackStateStore.shared.activeCustomQueue.remove(at: targetIdx)
            if let origIdx = PlaybackStateStore.shared.originalCustomQueue.firstIndex(where: {
                (!removed.id.isEmpty && $0.id == removed.id) || ($0.name == removed.name && $0.artist == removed.artist)
            }) {
                PlaybackStateStore.shared.originalCustomQueue.remove(at: origIdx)
            }
            syncQueueSlicesAndReindexUnlocked()
            return true
        }
        PlaybackStateStore.shared.invalidateQueueCache()
        if didPromote {
            syncMusicAppAfterCustomQueuePromotion()
        }
        if res {
            startQueueMonitoring()
            let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
            PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 4, immediate: true)
        }
        return res
    }

    public func clearUpcomingQueue() async -> Bool {
        PlaybackStateStore.shared.invalidateQueueCache()
        let (hasCustom, genBefore) = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isCustomQueuePlayback && !PlaybackStateStore.shared.activeCustomQueue.isEmpty,
                PlaybackStateStore.shared.playbackGeneration
            )
        }

        if hasCustom {
            let res = PlaybackStateStore.shared.withLock { () -> Bool in
                PlaybackStateStore.shared.currentOriginalPlaylistName = "Очередь AMR"
                PlaybackStateStore.shared.activeSearchQuery = nil
                PlaybackStateStore.shared.isFetchingNextSearchPage = false
                PlaybackStateStore.shared.activeCuratorPrompt = nil
                PlaybackStateStore.shared.isFetchingNextCuratorPage = false
                if PlaybackStateStore.shared.activeCustomQueueIndex + 1 < PlaybackStateStore.shared.activeCustomQueue.count {
                    PlaybackStateStore.shared.activeCustomQueue.removeSubrange((PlaybackStateStore.shared.activeCustomQueueIndex + 1)...)
                }
                if PlaybackStateStore.shared.isShuffleQueueActive && !PlaybackStateStore.shared.originalCustomQueue.isEmpty {
                    let surviving = PlaybackStateStore.shared.activeCustomQueue
                    PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.originalCustomQueue.filter { orig in
                        surviving.contains(where: {
                            (!orig.id.isEmpty && $0.id == orig.id) || ($0.name == orig.name && $0.artist == orig.artist)
                        })
                    }
                } else {
                    PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
                }
                syncQueueSlicesAndReindexUnlocked()
                return true
            }
            PlaybackStateStore.shared.invalidateQueueCache()
            if res {
                let nextIdx = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeCustomQueueIndex + 1 }
                PlaybackRouter.shared.prestageUpcomingCloudTracks(fromIndex: nextIdx, count: 4, immediate: true)
            }
            return res
        }

        let q = await getPlaybackQueue()
        let curTrack = PlayerStatusEngine.shared.getPlayerStatus().track
        var didPromote = false
        let res = PlaybackStateStore.shared.withLock { () -> Bool in
            guard PlaybackStateStore.shared.playbackGeneration == genBefore else {
                return false
            }
            let converted = buildCustomQueueFromNativePlaylistSnapshot(q, currentTrack: curTrack)
            applyPromotedSnapshotBaseStateUnlocked(converted, queueSnapshot: q)
            didPromote = true
            let curIdx = PlaybackStateStore.shared.activeCustomQueueIndex
            if !PlaybackStateStore.shared.activeCustomQueue.isEmpty && curIdx >= 0 && curIdx + 1 < PlaybackStateStore.shared.activeCustomQueue.count {
                PlaybackStateStore.shared.activeCustomQueue.removeSubrange((curIdx + 1)...)
            } else if PlaybackStateStore.shared.activeCustomQueue.isEmpty, let cur = curTrack {
                PlaybackStateStore.shared.activeCustomQueue = [cur]
                PlaybackStateStore.shared.activeCustomQueueIndex = 0
            }
            PlaybackStateStore.shared.originalCustomQueue = PlaybackStateStore.shared.activeCustomQueue
            syncQueueSlicesAndReindexUnlocked()
            return true
        }
        PlaybackStateStore.shared.invalidateQueueCache()
        if didPromote {
            syncMusicAppAfterCustomQueuePromotion()
        }
        if res {
            startQueueMonitoring()
        }
        return res
    }
}
