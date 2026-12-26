//
//  LibraryService+Removals.swift
//  AMRMac
//
//  Removal of tracks, albums, artists, and playlists from the library.
//

import Foundation

extension LibraryService {

    // MARK: - Remove From Library (Track / Album / Artist / Playlist)

    internal func deleteLibraryTrackDbIds(_ dbIds: [Int]) -> Int {
        var seen = Set<Int>()
        var uniqueIds: [Int] = []
        for rawId in dbIds where rawId > 0 && rawId < 10_000_000 {
            if seen.insert(rawId).inserted {
                uniqueIds.append(rawId)
            }
        }
        guard !uniqueIds.isEmpty else { return 0 }

        let targetSet = seen
        var priorTrackMetaById: [Int: (name: String, artist: String, album: String, hex: String?)] = [:]
        for id in uniqueIds {
            let hex = ITLibraryReader.shared.persistentIDHex(forTrackId: id)
            if let meta = PlaybackStateStore.shared.getTrackMetadata(id: id) {
                priorTrackMetaById[id] = (meta.name, meta.artist, meta.album, hex)
            } else if let hex {
                priorTrackMetaById[id] = ("", "", "", hex)
            }
        }
        lock.lock()
        if let cached = rawLibrarySongsCache?.tracks {
            for s in cached {
                let tid = s.numericId ?? Int(s.id) ?? 0
                if tid > 0 && targetSet.contains(tid) {
                    let existingHex = priorTrackMetaById[tid]?.hex ?? ITLibraryReader.shared.persistentIDHex(forTrackId: tid)
                    priorTrackMetaById[tid] = (s.name, s.artist, s.album, existingHex)
                }
            }
        }
        lock.unlock()

        // Detach matching tracks from active custom / shuffle queues and staged temporary set
        var updatedStagedSnapshot: [Int]? = nil
        var shouldResumeNextQueueTrack = false
        var nextQueueIdxToPlay = 0
        PlaybackStateStore.shared.withLock {
            let store = PlaybackStateStore.shared
            if !store.activeCustomQueue.isEmpty {
                var removedBeforeCurrent = 0
                var removedCurrent = false
                var filteredQueue: [TrackInfo] = []
                filteredQueue.reserveCapacity(store.activeCustomQueue.count)
                for (idx, trk) in store.activeCustomQueue.enumerated() {
                    let tid = trk.numericId ?? Int(trk.id) ?? 0
                    if tid > 0 && targetSet.contains(tid) {
                        if idx < store.activeCustomQueueIndex {
                            removedBeforeCurrent += 1
                        } else if idx == store.activeCustomQueueIndex {
                            removedCurrent = true
                        }
                    } else {
                        filteredQueue.append(trk)
                    }
                }
                if filteredQueue.count != store.activeCustomQueue.count {
                    store.activeCustomQueue = filteredQueue
                    if filteredQueue.isEmpty {
                        store.activeCustomQueueIndex = 0
                        store.isCustomQueuePlayback = false
                        store.isUserPaused = true
                        store.lastKnownPosition = 0.0
                        store.currentTrackPlaybackConfirmed = false
                        store.hasTriggeredAdvanceForCurrentTrack = false
                        store.lastWasPlayingCloud = false
                        store.lastCloudPlayTime = nil
                    } else {
                        let shifted = max(0, store.activeCustomQueueIndex - removedBeforeCurrent)
                        store.activeCustomQueueIndex = min(shifted, filteredQueue.count - 1)
                        if removedCurrent {
                            store.lastKnownPosition = 0.0
                            store.currentTrackPlaybackConfirmed = false
                            store.hasTriggeredAdvanceForCurrentTrack = false
                            store.lastWasPlayingCloud = false
                            store.lastSkipTime = Date()
                            if !store.isUserPaused {
                                shouldResumeNextQueueTrack = true
                                nextQueueIdxToPlay = store.activeCustomQueueIndex
                            }
                        }
                    }
                    let curIdx = store.activeCustomQueueIndex
                    store.latestUpcomingTracks = (curIdx + 1 < filteredQueue.count)
                        ? Array(filteredQueue[(curIdx + 1)...])
                        : []
                    store.playbackQueueCache = nil
                    store.lastPlayerStatusCache = nil
                }
            }
            if !store.originalCustomQueue.isEmpty {
                store.originalCustomQueue.removeAll {
                    let tid = $0.numericId ?? Int($0.id) ?? 0
                    return tid > 0 && targetSet.contains(tid)
                }
            }
            if !store.activeShuffledQueue.isEmpty {
                store.activeShuffledQueue.removeAll {
                    let tid = $0.numericId ?? Int($0.id) ?? 0
                    return tid > 0 && targetSet.contains(tid)
                }
            }
            if !store.stagedTemporaryTrackDbIds.isDisjoint(with: targetSet) {
                store.stagedTemporaryTrackDbIds.subtract(targetSet)
                updatedStagedSnapshot = Array(store.stagedTemporaryTrackDbIds)
            }
            for id in targetSet {
                store.trackMetadataCache.removeValue(forKey: id)
            }
        }

        if let snap = updatedStagedSnapshot, !PlaybackRouter.shared.isTestingEnvironment {
            AppStorageProvider.shared.set(snap, forKey: "AMRStagedTemporaryTrackDbIds")
        }

        if PlaybackRouter.shared.isTestingEnvironment {
            let deletedTs = Date().timeIntervalSince1970
            for (_, meta) in priorTrackMetaById {
                LibraryDeletionTombstoneStore.shared.recordDeletedTrack(
                    persistentIDHex: meta.hex,
                    name: meta.name,
                    artist: meta.artist,
                    album: meta.album,
                    deletedAt: deletedTs
                )
            }
            ITLibraryReader.shared.invalidate()
            lock.lock()
            if var cached = rawLibrarySongsCache {
                cached.tracks.removeAll {
                    let tid = $0.numericId ?? Int($0.id) ?? 0
                    return tid > 0 && targetSet.contains(tid)
                }
                rawLibrarySongsCache = (cached.timestamp, cached.tracks)
            }
            for (norm, list) in librarySongsByNormalizedTitle {
                let filtered = list.filter {
                    let tid = $0.numericId ?? Int($0.id) ?? 0
                    return !(tid > 0 && targetSet.contains(tid))
                }
                if filtered.isEmpty {
                    librarySongsByNormalizedTitle.removeValue(forKey: norm)
                } else {
                    librarySongsByNormalizedTitle[norm] = filtered
                }
            }
            cachedHomeFeed = nil
            homeFeedTimestamp = nil
            playlistsCache = nil
            playlistTracksCache.removeAll()
            removeUnlockedPlaylistFetchLocksLocked { _ in true }
            lock.unlock()
            return uniqueIds.count
        }

        MusicAppProvider.shared.ensureMusicAppRunning()

        let preDeletionPlaylistTracksSnapshot: [String: [TrackInfo]] = lock.withLock {
            playlistTracksCache.mapValues(\.tracks)
        }
        var totalConfirmedDeleted = 0
        var pendingPlaybackResumeHint: String = ""
        let batchSize = 100
        var startIdx = 0

        while startIdx < uniqueIds.count {
            let endIdx = min(startIdx + batchSize, uniqueIds.count)
            let batch = uniqueIds[startIdx..<endIdx]
            var realDbIds: [Int] = []
            var persistentHexIds: [String] = []
            for id in batch {
                if let hex = ITLibraryReader.shared.persistentIDHex(forTrackId: id) {
                    persistentHexIds.append(hex)
                } else {
                    realDbIds.append(id)
                }
            }
            let idList = realDbIds.map { "\($0)" }.joined(separator: ", ")
            let hexList = persistentHexIds.map { "\"\($0)\"" }.joined(separator: ", ")

            let script = """
            tell application "Music"
                with timeout of 6 seconds
                    if not (exists library playlist 1) then return "-1||AMR_DEL||"
                    set wasPlayingBefore to false
                    set prevPl to missing value
                    set prevPlName to ""
                    set prevPlClass to ""
                    set prevTrackIdx to 0
                    set prevTrackName to ""
                    set prevTrackArtist to ""
                    try
                        if player state is playing then
                            set wasPlayingBefore to true
                            try
                                set prevPl to current playlist
                                set prevPlName to (name of prevPl)
                                set prevPlClass to (class of prevPl as string)
                            end try
                            try
                                set prevTrackIdx to (index of current track)
                            end try
                            try
                                set prevTrackName to (name of current track)
                                set prevTrackArtist to (artist of current track)
                            end try
                        end if
                    end try
                    set deletedCount to 0
                    repeat with tid in {\(idList)}
                        set tVal to (contents of tid)
                        set existedBefore to false
                        try
                            if (count of (every track of library playlist 1 whose database ID is tVal)) > 0 then
                                set existedBefore to true
                            end if
                        end try
                        if existedBefore then
                            try
                                delete (every track of library playlist 1 whose database ID is tVal)
                            end try
                            try
                                if (count of (every track of library playlist 1 whose database ID is tVal)) > 0 then
                                    if wasPlayingBefore and (player state is playing) then
                                        try
                                            next track
                                        end try
                                        try
                                            delete (every track of library playlist 1 whose database ID is tVal)
                                        end try
                                    end if
                                    if (count of (every track of library playlist 1 whose database ID is tVal)) > 0 and (player state is not stopped) then
                                        try
                                            stop
                                        end try
                                        try
                                            delete (every track of library playlist 1 whose database ID is tVal)
                                        end try
                                    end if
                                end if
                            end try
                            try
                                if (count of (every track of library playlist 1 whose database ID is tVal)) = 0 then
                                    set deletedCount to deletedCount + 1
                                end if
                            end try
                        end if
                    end repeat
                    repeat with pid in {\(hexList)}
                        set pVal to (contents of pid)
                        set existedBefore to false
                        try
                            ignoring case
                                if (count of (every track of library playlist 1 whose persistent ID is pVal)) > 0 then
                                    set existedBefore to true
                                end if
                            end ignoring
                        end try
                        if existedBefore then
                            try
                                ignoring case
                                    repeat with trk in (get every track of library playlist 1 whose persistent ID is pVal)
                                        try
                                            delete trk
                                        end try
                                    end repeat
                                end ignoring
                            end try
                            try
                                ignoring case
                                    if (count of (every track of library playlist 1 whose persistent ID is pVal)) > 0 then
                                        if wasPlayingBefore and (player state is playing) then
                                            try
                                                next track
                                            end try
                                            try
                                                repeat with trk in (get every track of library playlist 1 whose persistent ID is pVal)
                                                    try
                                                        delete trk
                                                    end try
                                                end repeat
                                            end try
                                        end if
                                    end if
                                end ignoring
                            end try
                            try
                                ignoring case
                                    if (count of (every track of library playlist 1 whose persistent ID is pVal)) > 0 and (player state is not stopped) then
                                        try
                                            stop
                                        end try
                                        repeat with trk in (get every track of library playlist 1 whose persistent ID is pVal)
                                            try
                                                delete trk
                                            end try
                                        end repeat
                                    end if
                                end ignoring
                            end try
                            try
                                ignoring case
                                    if (count of (every track of library playlist 1 whose persistent ID is pVal)) = 0 then
                                        set deletedCount to deletedCount + 1
                                    end if
                                end ignoring
                            end try
                        else
                            -- Track came from on-disk ITLibrary snapshot (`persistentHex`) and is ALREADY absent from live Music.app
                            -- `library playlist 1` (e.g. deleted moments ago before amplibraryd flushed `Music Library.musiclibrary` to disk).
                            set deletedCount to deletedCount + 1
                        end if
                    end repeat
                    set resumeHint to ""
                    if wasPlayingBefore then
                        try
                            if player state is not playing then
                                set resumedInPlace to false
                                if prevPl is not missing value and prevPlClass is not "subscription playlist" and prevPlName is not "Буфер AMR" and prevPlName is not "Очередь AMR" then
                                    try
                                        set remCnt to (count of tracks of prevPl)
                                        if remCnt > 0 then
                                            if prevTrackIdx >= 1 and prevTrackIdx <= remCnt then
                                                play track prevTrackIdx of prevPl
                                                set resumedInPlace to true
                                            else if (song repeat is all) then
                                                play track 1 of prevPl
                                                set resumedInPlace to true
                                            end if
                                        end if
                                    end try
                                end if
                                if not resumedInPlace then
                                    set resumeHint to "RESUME||" & prevPlClass & "||" & prevPlName & "||" & (prevTrackIdx as string) & "||" & prevTrackName & "||" & prevTrackArtist
                                end if
                            end if
                        end try
                    end if
                    return (deletedCount as string) & "||AMR_DEL||" & resumeHint
                end timeout
            end tell
            """

            if let desc = AppleScriptExecutor.shared.executeDescriptor(script, maxWait: 6.5, reportTimeout: false) {
                let parsed = Self.parseDeletionScriptDescriptor(desc)
                if parsed.deletedCount > 0 {
                    totalConfirmedDeleted += parsed.deletedCount
                }
                if !parsed.resumeHint.isEmpty {
                    pendingPlaybackResumeHint = parsed.resumeHint
                }
            }
            startIdx = endIdx
        }

        if totalConfirmedDeleted > 0 {
            let deletedTs = Date().timeIntervalSince1970
            for (_, meta) in priorTrackMetaById {
                LibraryDeletionTombstoneStore.shared.recordDeletedTrack(
                    persistentIDHex: meta.hex,
                    name: meta.name,
                    artist: meta.artist,
                    album: meta.album,
                    deletedAt: deletedTs
                )
            }
        }

        ITLibraryReader.shared.invalidate()
        lock.lock()
        rawLibrarySongsCache = nil
        subscriptionSongsCache = nil
        librarySongsByNormalizedTitle.removeAll()
        for (normKey, list) in stagedBufferTracksByNormalizedTitle {
            let filtered = list.filter { item in
                let nid = item.numericId ?? Int(item.id) ?? 0
                return nid <= 0 || !targetSet.contains(nid)
            }
            if filtered.isEmpty {
                stagedBufferTracksByNormalizedTitle.removeValue(forKey: normKey)
            } else if filtered.count != list.count {
                stagedBufferTracksByNormalizedTitle[normKey] = filtered
            }
        }
        cachedHomeFeed = nil
        homeFeedTimestamp = nil
        playlistsCache = nil
        playlistTracksCache.removeAll()
        removeUnlockedPlaylistFetchLocksLocked { _ in true }
        lock.unlock()

        PlaybackStateStore.shared.invalidateStatusCache()
        if !PlaybackRouter.shared.isTestingEnvironment {
            resumePlaybackAfterLibraryDeletionIfNeeded(
                resumeHint: pendingPlaybackResumeHint,
                shouldResumeCustomQueue: shouldResumeNextQueueTrack,
                nextCustomQueueIndex: nextQueueIdxToPlay,
                preDeletionPlaylistTracksSnapshot: preDeletionPlaylistTracksSnapshot
            )
        }
        return totalConfirmedDeleted
    }

    internal static func parseDeletionScriptDescriptor(_ desc: NSAppleEventDescriptor) -> (deletedCount: Int, resumeHint: String) {
        if let rawStr = desc.stringValue, rawStr.contains("||AMR_DEL||") {
            let parts = rawStr.components(separatedBy: "||AMR_DEL||")
            let countVal = Int(parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            let hint = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return (countVal, hint)
        }
        let intCount = Int(desc.int32Value)
        if intCount != 0 {
            return (intCount, "")
        }
        if let strVal = desc.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Int(strVal) {
            return (parsed, "")
        }
        return (0, "")
    }

    internal static func resolveNextPlaylistResumeIndex(
        tracks: [TrackInfo],
        previousOneBasedIndex: Int,
        previousTrackName: String,
        previousTrackArtist: String,
        repeatMode: String
    ) -> Int? {
        guard !tracks.isEmpty else { return nil }
        let normPrevName = normalizeMatchingTitle(previousTrackName)
        let normPrevArtist = normalizedArtistName(previousTrackArtist)

        var matchedIdx: Int? = nil
        if previousOneBasedIndex >= 1 && previousOneBasedIndex <= tracks.count {
            let candidate = tracks[previousOneBasedIndex - 1]
            if normPrevName.isEmpty || normalizeMatchingTitle(candidate.name) == normPrevName {
                matchedIdx = previousOneBasedIndex - 1
            }
        }
        if matchedIdx == nil && !normPrevName.isEmpty {
            matchedIdx = tracks.firstIndex(where: { item in
                guard normalizeMatchingTitle(item.name) == normPrevName else { return false }
                let itemArtist = normalizedArtistName(item.artist)
                return normPrevArtist.isEmpty || itemArtist.isEmpty || itemArtist == normPrevArtist
                    || artistMatchesLibraryTarget(trackArtist: item.artist, targetArtist: previousTrackArtist)
                    || artistMatchesLibraryTarget(trackArtist: previousTrackArtist, targetArtist: item.artist)
            })
        }
        if matchedIdx == nil && previousOneBasedIndex >= 1 {
            matchedIdx = min(tracks.count - 1, previousOneBasedIndex - 1)
        }

        let baseIdx = matchedIdx ?? 0
        if baseIdx + 1 < tracks.count {
            return baseIdx + 1
        }
        if repeatMode.lowercased() == "all" {
            return 0
        }
        return nil
    }

    internal func resumePlaybackAfterLibraryDeletionIfNeeded(
        resumeHint: String,
        shouldResumeCustomQueue: Bool,
        nextCustomQueueIndex: Int,
        preDeletionPlaylistTracksSnapshot: [String: [TrackInfo]]
    ) {
        if shouldResumeCustomQueue {
            _ = QueueManager.shared.playQueueIndexUnlocked(nextCustomQueueIndex)
            return
        }
        guard resumeHint.hasPrefix("RESUME||") else { return }

        // 1. If an AMR custom queue (`activeCustomQueue` / `"Буфер AMR"`) was actively playing when `Music.app`
        //    stopped due to deleting a newly-added library copy of the current catalog song, advance & resume it.
        let customQueueContext: (isActive: Bool, curIdx: Int, count: Int, repeatMode: String, isPaused: Bool) =
            PlaybackStateStore.shared.withLock {
                let s = PlaybackStateStore.shared
                return (
                    s.isCustomQueuePlayback && !s.activeCustomQueue.isEmpty,
                    s.activeCustomQueueIndex,
                    s.activeCustomQueue.count,
                    s.repeatMode,
                    s.isUserPaused
                )
            }
        if customQueueContext.isActive && !customQueueContext.isPaused {
            let nextIdx: Int? = {
                if customQueueContext.curIdx + 1 < customQueueContext.count {
                    return customQueueContext.curIdx + 1
                }
                if customQueueContext.repeatMode.lowercased() == "all" && customQueueContext.count > 0 {
                    return 0
                }
                return nil
            }()
            if let idx = nextIdx {
                _ = QueueManager.shared.playQueueIndexUnlocked(idx)
            }
            return
        }

        // 2. Native `Music.app` playlist (e.g. Apple Music `subscription playlist` where `play track k of pl`
        //    is unsupported via AppleEvents once `Music.app` drops to `stopped`): resume at the next track
        //    using AMR's cached / fetched playlist track list.
        let fields = resumeHint.components(separatedBy: "||")
        guard fields.count >= 6 else { return }
        let plName = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let prevOneBasedIdx = Int(fields[3].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let prevTrackName = fields[4]
        let prevTrackArtist = fields[5]

        guard !plName.isEmpty,
              !Self.masterLibraryPlaylistNames.contains(plName.lowercased()) else {
            return
        }

        let cachedSnapshotTracks = preDeletionPlaylistTracksSnapshot[plName]
            ?? preDeletionPlaylistTracksSnapshot.first(where: { $0.key.caseInsensitiveCompare(plName) == .orderedSame })?.value
        let plTracks = (cachedSnapshotTracks?.isEmpty == false)
            ? cachedSnapshotTracks!
            : getPlaylistTracks(name: plName)
        guard !plTracks.isEmpty else { return }

        let (repMode, isShuffled) = PlaybackStateStore.shared.withLock {
            (PlaybackStateStore.shared.repeatMode, PlaybackStateStore.shared.isShuffleQueueActive)
        }
        guard let nextIdx = Self.resolveNextPlaylistResumeIndex(
            tracks: plTracks,
            previousOneBasedIndex: prevOneBasedIdx,
            previousTrackName: prevTrackName,
            previousTrackArtist: prevTrackArtist,
            repeatMode: repMode
        ) else {
            return
        }

        NSLog(
            "[LibraryService] ▶️ Resuming playlist '%@' at track %d/%d after deleting current track '%@' from library",
            plName,
            nextIdx + 1,
            plTracks.count,
            prevTrackName
        )
        if MusicKitManager.shared.hasUserToken {
            Task.detached(priority: .userInitiated) {
                _ = await MusicBridge.shared.playSearchResults(
                    tracks: plTracks,
                    startIndex: nextIdx,
                    shuffle: isShuffled,
                    queueName: plName
                )
                WebSocketServer.shared.broadcastStatus(includeQueue: true)
            }
        } else {
            _ = MusicBridge.shared.playCustomTracks(
                plTracks,
                startIndex: nextIdx,
                shuffle: isShuffled,
                queueName: plName
            )
            WebSocketServer.shared.broadcastStatus(includeQueue: true)
        }
    }

    internal static func escapeForAppleScriptLiteral(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    internal func fallbackDeleteTracksInMusicAppByMetadata(
        trackName: String? = nil,
        albumName: String? = nil,
        artistName: String? = nil
    ) -> Int {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return 0 }
        let cleanTrack = trackName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanAlbum = albumName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanArtist = artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cleanTrack.isEmpty || !cleanAlbum.isEmpty || !cleanArtist.isEmpty else { return 0 }

        let preDeletionPlaylistTracksSnapshot: [String: [TrackInfo]] = lock.withLock {
            playlistTracksCache.mapValues(\.tracks)
        }

        var clauses: [String] = []
        if !cleanTrack.isEmpty {
            clauses.append("name is \"\(Self.escapeForAppleScriptLiteral(cleanTrack))\"")
        }
        if !cleanAlbum.isEmpty {
            clauses.append("album is \"\(Self.escapeForAppleScriptLiteral(cleanAlbum))\"")
        }
        if !cleanArtist.isEmpty {
            clauses.append("artist contains \"\(Self.escapeForAppleScriptLiteral(cleanArtist))\"")
        }
        let whereExpr = clauses.joined(separator: " and ")

        let script = """
        tell application "Music"
            with timeout of 5 seconds
                if not (exists library playlist 1) then return "0||AMR_DEL||"
                set wasPlayingBefore to false
                set prevPl to missing value
                set prevPlName to ""
                set prevPlClass to ""
                set prevTrackIdx to 0
                set prevTrackName to ""
                set prevTrackArtist to ""
                try
                    if player state is playing then
                        set wasPlayingBefore to true
                        try
                            set prevPl to current playlist
                            set prevPlName to (name of prevPl)
                            set prevPlClass to (class of prevPl as string)
                        end try
                        try
                            set prevTrackIdx to (index of current track)
                        end try
                        try
                            set prevTrackName to (name of current track)
                            set prevTrackArtist to (artist of current track)
                        end try
                    end if
                end try
                set deletedCount to 0
                set hadMatchesBefore to false
                try
                    ignoring case
                        set matchedTracks to (get every track of library playlist 1 whose \(whereExpr))
                        if (count of matchedTracks) > 0 then
                            set hadMatchesBefore to true
                        end if
                        repeat with trk in matchedTracks
                            try
                                delete trk
                                set deletedCount to deletedCount + 1
                            end try
                        end repeat
                        if hadMatchesBefore and (count of (every track of library playlist 1 whose \(whereExpr))) > 0 then
                            if wasPlayingBefore and (player state is playing) then
                                try
                                    next track
                                end try
                                repeat with trk in (get every track of library playlist 1 whose \(whereExpr))
                                    try
                                        delete trk
                                        set deletedCount to deletedCount + 1
                                    end try
                                end repeat
                            end if
                            if (count of (every track of library playlist 1 whose \(whereExpr))) > 0 and (player state is not stopped) then
                                try
                                    stop
                                end try
                                repeat with trk in (get every track of library playlist 1 whose \(whereExpr))
                                    try
                                        delete trk
                                        set deletedCount to deletedCount + 1
                                    end try
                                end repeat
                            end if
                        end if
                    end ignoring
                end try
                set resumeHint to ""
                if wasPlayingBefore then
                    try
                        if player state is not playing then
                            set resumedInPlace to false
                            if prevPl is not missing value and prevPlClass is not "subscription playlist" and prevPlName is not "Буфер AMR" and prevPlName is not "Очередь AMR" then
                                try
                                    set remCnt to (count of tracks of prevPl)
                                    if remCnt > 0 then
                                        if prevTrackIdx >= 1 and prevTrackIdx <= remCnt then
                                            play track prevTrackIdx of prevPl
                                            set resumedInPlace to true
                                        else if (song repeat is all) then
                                            play track 1 of prevPl
                                            set resumedInPlace to true
                                        end if
                                    end if
                                end try
                            end if
                            if not resumedInPlace then
                                set resumeHint to "RESUME||" & prevPlClass & "||" & prevPlName & "||" & (prevTrackIdx as string) & "||" & prevTrackName & "||" & prevTrackArtist
                            end if
                        end if
                    end try
                end if
                return (deletedCount as string) & "||AMR_DEL||" & resumeHint
            end timeout
        end tell
        """
        if let desc = AppleScriptExecutor.shared.executeDescriptor(script, maxWait: 5.5, reportTimeout: false) {
            let parsed = Self.parseDeletionScriptDescriptor(desc)
            if !parsed.resumeHint.isEmpty {
                resumePlaybackAfterLibraryDeletionIfNeeded(
                    resumeHint: parsed.resumeHint,
                    shouldResumeCustomQueue: false,
                    nextCustomQueueIndex: 0,
                    preDeletionPlaylistTracksSnapshot: preDeletionPlaylistTracksSnapshot
                )
            }
            if parsed.deletedCount > 0 {
                return parsed.deletedCount
            }
        }
        return 0
    }

    public func removeTrackFromLibrary(
        id: String? = nil,
        trackId: Int? = nil,
        name: String? = nil,
        artist: String? = nil,
        album: String? = nil
    ) -> Int {
        let cleanId = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanAlbum = album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var targetDbIds = Set<Int>()
        if let tid = trackId, tid > 0, tid < 10_000_000 {
            targetDbIds.insert(tid)
        }
        if let pid = Int(cleanId), pid > 0, pid < 10_000_000 {
            targetDbIds.insert(pid)
        }

        let rawSongs = fetchRawLibrarySongs()
        if !cleanName.isEmpty {
            let exactFoldedName = cleanName.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            let normTargetName = Self.normalizeMatchingTitle(cleanName)
            let normTargetArtist = Self.normalizedArtistName(cleanArtist)
            let hasAlbumFilter = !cleanAlbum.isEmpty

            func collectMatchingDbIds(from songs: [TrackInfo], requireAlbumMatch: Bool) -> [Int] {
                var ids: [Int] = []
                for s in songs {
                    let sDbId = s.numericId ?? Int(s.id) ?? 0
                    guard sDbId > 0, sDbId < 10_000_000 else { continue }
                    let sFoldedName = s.name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let nameOk = (sFoldedName == exactFoldedName)
                        || (!normTargetName.isEmpty && Self.normalizeMatchingTitle(s.name) == normTargetName)
                    guard nameOk else { continue }

                    let sNormArtist = Self.normalizedArtistName(s.artist)
                    let artistOk = normTargetArtist.isEmpty
                        || sNormArtist.isEmpty
                        || Self.artistMatchesLibraryTarget(trackArtist: s.artist, targetArtist: cleanArtist)
                        || sNormArtist.contains(normTargetArtist)
                        || normTargetArtist.contains(sNormArtist)
                    guard artistOk else { continue }

                    if requireAlbumMatch && hasAlbumFilter {
                        guard MusicKitManager.albumMatches(s.album, s.artist, cleanAlbum, cleanArtist) else { continue }
                    }
                    ids.append(sDbId)
                }
                return ids
            }

            var matchedByMeta = collectMatchingDbIds(from: rawSongs, requireAlbumMatch: hasAlbumFilter)
            if matchedByMeta.isEmpty && hasAlbumFilter {
                matchedByMeta = collectMatchingDbIds(from: rawSongs, requireAlbumMatch: false)
            }
            for mid in matchedByMeta {
                targetDbIds.insert(mid)
            }

            if targetDbIds.isEmpty && !PlaybackRouter.shared.isTestingEnvironment {
                if let directDbId = MusicKitManager.shared.findTrackDatabaseIdInMusicApp(
                    name: cleanName,
                    artist: cleanArtist,
                    checkSubscriptionPlaylists: false
                ), directDbId > 0 {
                    targetDbIds.insert(directDbId)
                }
            }
        }

        let matchedSongsToDelete = rawSongs.filter { s in
            let sDbId = s.numericId ?? Int(s.id) ?? 0
            return sDbId > 0 && targetDbIds.contains(sDbId)
        }
        var emptiedAlbums: [(name: String, artist: String)] = []
        var checkedAlbumKeys = Set<String>()
        for deletedSong in matchedSongsToDelete {
            let albName = deletedSong.album.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !albName.isEmpty else { continue }
            let albKey = MusicKitManager.normalizedAlbumKey(name: albName, artist: deletedSong.artist)
            guard checkedAlbumKeys.insert(albKey).inserted else { continue }
            let hasRemainingSibling = rawSongs.contains { other in
                let oDbId = other.numericId ?? Int(other.id) ?? 0
                guard oDbId <= 0 || !targetDbIds.contains(oDbId) else { return false }
                return MusicKitManager.albumMatches(other.album, other.artist, albName, deletedSong.artist)
            }
            if !hasRemainingSibling {
                emptiedAlbums.append((albName, deletedSong.artist))
            }
        }
        if emptiedAlbums.isEmpty && !cleanAlbum.isEmpty {
            let hasRemainingOnCleanAlbum = rawSongs.contains { other in
                let oDbId = other.numericId ?? Int(other.id) ?? 0
                guard oDbId <= 0 || !targetDbIds.contains(oDbId) else { return false }
                return MusicKitManager.albumMatches(other.album, other.artist, cleanAlbum, cleanArtist)
            }
            if !hasRemainingOnCleanAlbum {
                emptiedAlbums.append((cleanAlbum, cleanArtist))
            }
        }
        var singleReleaseCloudMatch: AlbumInfo? = nil
        if emptiedAlbums.isEmpty && !cleanName.isEmpty {
            if let cloudSingle = MusicKitManager.shared.getCachedUserLibraryAlbumMatch(
                albumId: "",
                name: cleanName,
                artist: cleanArtist
            ), (cloudSingle.trackCount ?? 1) <= 1 {
                let hasRemaining = rawSongs.contains { other in
                    let oDbId = other.numericId ?? Int(other.id) ?? 0
                    guard oDbId <= 0 || !targetDbIds.contains(oDbId) else { return false }
                    return MusicKitManager.albumMatches(other.album, other.artist, cloudSingle.name, cloudSingle.artist)
                }
                if !hasRemaining {
                    singleReleaseCloudMatch = cloudSingle
                }
            }
        }

        PlaybackStateStore.shared.removePermanentlySavedTrack(
            id: cleanId.isEmpty ? nil : cleanId,
            name: cleanName.isEmpty ? nil : cleanName,
            artist: cleanArtist.isEmpty ? nil : cleanArtist
        )
        PlaybackStateStore.shared.clearPendingStagedCatalogTrack(
            catalogId: cleanId.isEmpty ? nil : cleanId,
            name: cleanName,
            artist: cleanArtist
        )

        let removedOptimisticCount = removeOptimisticallyAddedSongs(
            matchingId: cleanId.isEmpty ? nil : cleanId,
            trackId: trackId,
            name: cleanName.isEmpty ? nil : cleanName,
            artist: cleanArtist.isEmpty ? nil : cleanArtist
        )
        var deletedCount = deleteLibraryTrackDbIds(Array(targetDbIds))
        if deletedCount == 0 && !cleanName.isEmpty && !PlaybackRouter.shared.isTestingEnvironment {
            deletedCount = fallbackDeleteTracksInMusicAppByMetadata(
                trackName: cleanName,
                albumName: cleanAlbum.isEmpty ? nil : cleanAlbum,
                artistName: cleanArtist.isEmpty ? nil : cleanArtist
            )
            if deletedCount == 0 && !cleanAlbum.isEmpty {
                deletedCount = fallbackDeleteTracksInMusicAppByMetadata(
                    trackName: cleanName,
                    albumName: nil,
                    artistName: cleanArtist.isEmpty ? nil : cleanArtist
                )
            }
            if deletedCount > 0 {
                invalidateLibrarySongsCache()
            }
        }
        if deletedCount == 0 && removedOptimisticCount > 0 {
            deletedCount = removedOptimisticCount
            invalidateLibrarySongsCache()
        }

        if deletedCount > 0 {
            let deletedTs = Date().timeIntervalSince1970
            if !cleanName.isEmpty {
                if cleanAlbum.isEmpty {
                    LibraryDeletionTombstoneStore.shared.recordDeletedTrackUnscopedAndScoped(
                        catalogId: cleanId.isEmpty ? nil : cleanId,
                        name: cleanName,
                        artist: cleanArtist,
                        deletedAt: deletedTs
                    )
                } else {
                    LibraryDeletionTombstoneStore.shared.recordDeletedTrack(
                        catalogId: cleanId.isEmpty ? nil : cleanId,
                        name: cleanName,
                        artist: cleanArtist,
                        album: cleanAlbum,
                        deletedAt: deletedTs
                    )
                }
            }
            for alb in emptiedAlbums {
                let cloudMatch = MusicKitManager.shared.getCachedUserLibraryAlbumMatch(
                    albumId: "",
                    name: alb.name,
                    artist: alb.artist
                )
                _ = MusicKitManager.shared.removeRecordedAlbumFromLibrary(
                    albumId: cloudMatch?.id,
                    name: alb.name,
                    artist: alb.artist
                )
                LibraryDeletionTombstoneStore.shared.recordDeletedAlbum(
                    albumId: cloudMatch?.id,
                    catalogAlbumId: cloudMatch?.catalogAlbumId,
                    name: alb.name,
                    artist: alb.artist,
                    deletedAt: deletedTs
                )
            }
            if let cloudSingle = singleReleaseCloudMatch {
                _ = MusicKitManager.shared.removeRecordedAlbumFromLibrary(
                    albumId: cloudSingle.id,
                    name: cloudSingle.name,
                    artist: cloudSingle.artist
                )
                LibraryDeletionTombstoneStore.shared.recordDeletedAlbum(
                    albumId: cloudSingle.id,
                    catalogAlbumId: cloudSingle.catalogAlbumId,
                    name: cloudSingle.name,
                    artist: cloudSingle.artist,
                    deletedAt: deletedTs
                )
            }
        }
        MusicKitManager.shared.invalidateUserLibraryAlbumsCache()

        return deletedCount
    }

    public func removeAlbumFromLibrary(albumId: String? = nil, name: String, artist: String = "") -> Int {
        let cleanId = albumId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)

        let matchedCloudAlbum = MusicKitManager.shared.getCachedUserLibraryAlbumMatch(
            albumId: cleanId,
            name: cleanName,
            artist: cleanArtist
        )

        var targetDbIds = Set<Int>()
        if let aid = Int(cleanId), aid > 0, aid < 10_000_000 {
            targetDbIds.insert(aid)
        }

        func collectAlbumTrackIds(from songs: [TrackInfo]) {
            guard !cleanName.isEmpty else { return }
            for s in songs {
                let sDbId = s.numericId ?? Int(s.id) ?? 0
                guard sDbId > 0, sDbId < 10_000_000 else { continue }
                if MusicKitManager.albumMatches(s.album, s.artist, cleanName, cleanArtist) {
                    targetDbIds.insert(sDbId)
                    PlaybackStateStore.shared.removePermanentlySavedTrack(
                        id: s.catalogId ?? s.id,
                        name: s.name,
                        artist: s.artist
                    )
                }
            }
        }

        collectAlbumTrackIds(from: fetchRawLibrarySongs())
        if targetDbIds.isEmpty && !cleanName.isEmpty && !PlaybackRouter.shared.isTestingEnvironment {
            collectAlbumTrackIds(from: fetchRawLibrarySongs(forceRefresh: true))
        }

        let removedFromRecentCloud = MusicKitManager.shared.removeRecordedAlbumFromLibrary(
            albumId: cleanId.isEmpty ? matchedCloudAlbum?.id : cleanId,
            name: cleanName,
            artist: cleanArtist
        )
        var deletedCount = deleteLibraryTrackDbIds(Array(targetDbIds))
        if deletedCount == 0 && !cleanName.isEmpty && !PlaybackRouter.shared.isTestingEnvironment {
            deletedCount = fallbackDeleteTracksInMusicAppByMetadata(
                albumName: cleanName,
                artistName: cleanArtist.isEmpty ? nil : cleanArtist
            )
            if deletedCount > 0 {
                invalidateLibrarySongsCache()
            }
        }

        let removedOptimisticAlbumSongs = removeOptimisticallyAddedSongs(
            artist: cleanArtist.isEmpty ? nil : cleanArtist,
            albumOnly: cleanName.isEmpty ? (matchedCloudAlbum?.name ?? "") : cleanName
        )
        let effectiveDeleted = max(
            deletedCount,
            max(removedOptimisticAlbumSongs, (removedFromRecentCloud || matchedCloudAlbum != nil) ? 1 : 0)
        )
        if effectiveDeleted > 0 {
            LibraryDeletionTombstoneStore.shared.recordDeletedAlbum(
                albumId: cleanId.isEmpty ? matchedCloudAlbum?.id : cleanId,
                catalogAlbumId: matchedCloudAlbum?.catalogAlbumId,
                name: cleanName.isEmpty ? (matchedCloudAlbum?.name ?? "") : cleanName,
                artist: cleanArtist.isEmpty ? (matchedCloudAlbum?.artist ?? "") : cleanArtist
            )
            invalidateLibrarySongsCache()
            MusicKitManager.shared.invalidateUserLibraryAlbumsCache()
        }
        return effectiveDeleted
    }

    public func removeArtistFromLibrary(artist: String) -> Int {
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanArtist.isEmpty else { return 0 }

        let hadCloudArtistAlbums = MusicKitManager.shared.getCachedUserLibraryAlbumsSnapshot().contains {
            Self.artistMatchesLibraryTarget(trackArtist: $0.artist, targetArtist: cleanArtist)
        }

        var targetDbIds = Set<Int>()
        func collectArtistTrackIds(from songs: [TrackInfo]) {
            for s in songs {
                let sDbId = s.numericId ?? Int(s.id) ?? 0
                guard sDbId > 0, sDbId < 10_000_000 else { continue }
                if Self.artistMatchesLibraryTarget(trackArtist: s.artist, targetArtist: cleanArtist) {
                    targetDbIds.insert(sDbId)
                    PlaybackStateStore.shared.removePermanentlySavedTrack(
                        id: s.catalogId ?? s.id,
                        name: s.name,
                        artist: s.artist
                    )
                }
            }
        }

        collectArtistTrackIds(from: fetchRawLibrarySongs())
        if targetDbIds.isEmpty && !PlaybackRouter.shared.isTestingEnvironment {
            collectArtistTrackIds(from: fetchRawLibrarySongs(forceRefresh: true))
        }

        let removedRecentAlbums = MusicKitManager.shared.removeRecordedAlbumsForArtistFromLibrary(artist: cleanArtist)
        var deletedCount = deleteLibraryTrackDbIds(Array(targetDbIds))
        if deletedCount == 0 && !PlaybackRouter.shared.isTestingEnvironment {
            deletedCount = fallbackDeleteTracksInMusicAppByMetadata(artistName: cleanArtist)
            if deletedCount > 0 {
                invalidateLibrarySongsCache()
            }
        }
        let removedOptimisticArtistSongs = removeOptimisticallyAddedSongs(artistOnly: cleanArtist)
        let effectiveDeleted = max(
            deletedCount,
            max(removedOptimisticArtistSongs, max(removedRecentAlbums, hadCloudArtistAlbums ? 1 : 0))
        )
        if effectiveDeleted > 0 {
            LibraryDeletionTombstoneStore.shared.recordDeletedArtist(artist: cleanArtist)
            invalidateLibrarySongsCache()
            MusicKitManager.shared.invalidateUserLibraryAlbumsCache()
        }
        return effectiveDeleted
    }

    public func removePlaylistFromLibrary(
        playlistId: String? = nil,
        name: String
    ) async -> Bool {
        let cleanId = playlistId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        guard (!cleanName.isEmpty || !cleanId.isEmpty),
              !Self.isProtectedSystemPlaylist(cleanName) else {
            return false
        }

        let matchedLocal = findMatchingLocalPlaylist(
            id: cleanId.isEmpty ? nil : cleanId,
            name: cleanName.isEmpty ? nil : cleanName
        )
        var targetNames: [String] = []
        if !cleanName.isEmpty && !Self.isProtectedSystemPlaylist(cleanName) {
            targetNames.append(cleanName)
        }
        if let localName = matchedLocal?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !localName.isEmpty,
           !Self.isProtectedSystemPlaylist(localName),
           !targetNames.contains(where: { $0.caseInsensitiveCompare(localName) == .orderedSame }) {
            targetNames.append(localName)
        }

        // 1. Delete the playlist itself from Music.app (both user playlists and subscribed Apple Music playlists)
        var localPlaylistDeleted = false
        if !targetNames.isEmpty && !PlaybackRouter.shared.isTestingEnvironment {
            let appleScriptNamesList = targetNames.map { raw in
                let esc = raw
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(esc)\""
            }.joined(separator: ", ")

            let deletePlaylistScript = """
            tell application "Music"
                try
                    with timeout of 5 seconds
                        set deletedPl to 0
                        set targetNames to {\(appleScriptNamesList)}
                        ignoring case
                            repeat with p in (get every user playlist)
                                try
                                    if (special kind of p is none) and (targetNames contains (name of p as string)) then
                                        delete p
                                        set deletedPl to deletedPl + 1
                                    end if
                                end try
                            end repeat
                            repeat with sp in (get every subscription playlist)
                                try
                                    if targetNames contains (name of sp as string) then
                                        delete sp
                                        set deletedPl to deletedPl + 1
                                    end if
                                end try
                            end repeat
                        end ignoring
                        return deletedPl
                    end timeout
                on error
                    return 0
                end try
            end tell
            """
            if let desc = AppleScriptExecutor.shared.executeDescriptor(deletePlaylistScript, maxWait: 5.5, reportTimeout: false) {
                let count = Int(desc.int32Value)
                if count > 0 {
                    localPlaylistDeleted = true
                } else if let s = desc.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          let parsed = Int(s), parsed > 0 {
                    localPlaylistDeleted = true
                }
            }
        }

        let effectiveDeleteId: String? = {
            if let lid = matchedLocal?.id, lid.lowercased().hasPrefix("p.") {
                return lid
            }
            if !cleanId.isEmpty {
                return cleanId
            }
            return matchedLocal?.catalogId
        }()
        let cloudPlaylistDeleted = await MusicKitManager.shared.deleteUserLibraryPlaylist(
            playlistId: effectiveDeleteId,
            name: matchedLocal?.name ?? cleanName
        )

        var playlistDeleted = localPlaylistDeleted || cloudPlaylistDeleted

        // Clear active custom queue playlist label if it pointed to this playlist
        if !targetNames.isEmpty {
            PlaybackStateStore.shared.withLock {
                if let activeName = PlaybackStateStore.shared.activeCustomQueueName,
                   targetNames.contains(where: { $0.caseInsensitiveCompare(activeName) == .orderedSame }) {
                    PlaybackStateStore.shared.activeCustomQueueName = nil
                }
            }
        }

        // 2. Invalidate playlist caches & prune TV Mode selected playlists if present
        let cachedRemoved: Bool = lock.withLock {
            var hadMatch = false
            let beforeRecent = recentlyAddedPlaylists.count
            recentlyAddedPlaylists.removeAll { entry in
                if targetNames.contains(where: { entry.playlist.name.caseInsensitiveCompare($0) == .orderedSame || Self.playlistsSharePersonalMixAlias(entry.playlist.name, $0) }) {
                    return true
                }
                if !cleanId.isEmpty {
                    if let eId = entry.playlist.id, eId.caseInsensitiveCompare(cleanId) == .orderedSame {
                        return true
                    }
                    if let eCat = entry.playlist.catalogId, eCat.caseInsensitiveCompare(cleanId) == .orderedSame {
                        return true
                    }
                }
                return false
            }
            if recentlyAddedPlaylists.count < beforeRecent {
                hadMatch = true
            }
            if let cachedPls = playlistsCache?.playlists {
                let filtered = cachedPls.filter { pl in
                    if targetNames.contains(where: { pl.name.caseInsensitiveCompare($0) == .orderedSame }) {
                        return false
                    }
                    if !cleanId.isEmpty && (pl.id?.caseInsensitiveCompare(cleanId) == .orderedSame || pl.catalogId?.caseInsensitiveCompare(cleanId) == .orderedSame) {
                        return false
                    }
                    return true
                }
                if filtered.count < cachedPls.count {
                    hadMatch = true
                }
            }
            cloudPlaylistMetadataItems.removeAll { meta in
                if !cleanId.isEmpty && (meta.libraryId.caseInsensitiveCompare(cleanId) == .orderedSame || meta.catalogId?.caseInsensitiveCompare(cleanId) == .orderedSame) {
                    return true
                }
                return meta.names.contains { mName in
                    targetNames.contains { $0.caseInsensitiveCompare(mName) == .orderedSame }
                }
            }
            cloudPlaylistMetaTimestamp = nil
            playlistsCache = nil
            for tName in targetNames {
                let prefix = "\(tName)#limit:"
                for k in Array(playlistTracksCache.keys) where k.caseInsensitiveCompare(tName) == .orderedSame || k.lowercased().hasPrefix(prefix.lowercased()) {
                    playlistTracksCache.removeValue(forKey: k)
                }
                removeUnlockedPlaylistFetchLocksLocked { $0.caseInsensitiveCompare(tName) == .orderedSame }
            }
            cachedHomeFeed = nil
            homeFeedTimestamp = nil
            return hadMatch
        }
        MusicKitManager.shared.invalidateCloudLibraryPlaylistsCache()
        if cachedRemoved {
            playlistDeleted = true
        }

        for tName in targetNames {
            ArtworkService.shared.clearPlaylistArtworkCache(name: tName)
        }
        if !targetNames.isEmpty && !PlaybackRouter.shared.isTestingEnvironment {
            _ = TVLibraryConfigurationStore.shared.update { cfg in
                cfg.selectedPlaylistNames.removeAll { sel in
                    targetNames.contains { $0.caseInsensitiveCompare(sel) == .orderedSame }
                }
            }
        }
        PlaybackStateStore.shared.invalidateStatusCache()

        return playlistDeleted
    }
}
