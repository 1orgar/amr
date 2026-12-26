//
//  MusicKitManager+StagingState.swift
//  AMRMac
//
//  Cloud song staging deduplication, unstageable/preferred-alternate catalog tracking,
//  temporary staging playlist cleanup, and `/v1/me/library` song staging POSTs.
//

import AppKit
import Foundation

extension MusicKitManager {

    // MARK: - Fast Cloud Song Library Staging State

    internal static let stageDedupLock = NSLock()
    internal static var recentlyStagedCatalogIds: [String: Date] = [:]
    internal static var lastCloudMenuNudgeAt: Date = .distantPast
    internal static var lastCloudStagePostAt: Date = .distantPast
    internal static let unstageableLock = NSLock()
    internal static var unstageableCatalogIds: [String: Date] = [:]
    internal static var preferredAlternateCatalogSongs: [String: (id: String, name: String, artist: String, recordedAt: Date)] = [:]
    internal static let stagingPlaylistOpsLock = NSLock()
    internal static let stagePollLock = NSLock()

    public static func clearRecentlyStagedCatalogIds() {
        stageDedupLock.withLock {
            recentlyStagedCatalogIds.removeAll()
        }
    }

    public static func extractNumericCatalogId(from track: TrackInfo) -> String? {
        if let cat = track.catalogId?.trimmingCharacters(in: .whitespacesAndNewlines),
           let num = Int(cat), num >= 1_000_000, !ITLibraryReader.isSyntheticTrackId(num) {
            return cat
        }
        let rawId = track.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if let num = Int(rawId), num >= 10_000_000 {
            return rawId
        }
        if let u = track.url, let comp = URLComponents(string: u),
           let qi = comp.queryItems?.first(where: { $0.name == "i" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
           let num = Int(qi), num >= 1_000_000, !ITLibraryReader.isSyntheticTrackId(num) {
            return qi
        }
        return nil
    }

    public func isUnstageableCatalogId(_ catalogId: String) -> Bool {
        let clean = catalogId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return Self.unstageableLock.withLock {
            guard let ts = Self.unstageableCatalogIds[clean] else { return false }
            if Date().timeIntervalSince(ts) > 1800.0 {
                Self.unstageableCatalogIds.removeValue(forKey: clean)
                return false
            }
            return true
        }
    }

    internal func markUnstageableCatalogId(_ catalogId: String) {
        let clean = catalogId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        Self.unstageableLock.withLock {
            let now = Date()
            if Self.unstageableCatalogIds.count >= 1000 {
                Self.unstageableCatalogIds = Self.unstageableCatalogIds.filter { now.timeIntervalSince($0.value) <= 1800.0 }
                if Self.unstageableCatalogIds.count >= 1000,
                   let oldestKey = Self.unstageableCatalogIds.min(by: { $0.value < $1.value })?.key {
                    Self.unstageableCatalogIds.removeValue(forKey: oldestKey)
                }
            }
            Self.unstageableCatalogIds[clean] = now
        }
        _ = Self.stageDedupLock.withLock {
            Self.recentlyStagedCatalogIds.removeValue(forKey: clean)
        }
    }

    internal func unmarkUnstageableCatalogId(_ catalogId: String) {
        let clean = catalogId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        _ = Self.unstageableLock.withLock {
            Self.unstageableCatalogIds.removeValue(forKey: clean)
        }
    }

    private static let preferredAlternateCatalogStorageKey = "amr_preferred_alternate_catalog_songs_v1"
    private static let preferredAlternateCatalogTTL: TimeInterval = 604_800.0 // 7 days
    private static var didLoadPreferredAlternatesFromDisk = false

    internal static func loadPreferredAlternatesLockedIfNeeded() {
        guard !didLoadPreferredAlternatesFromDisk else { return }
        didLoadPreferredAlternatesFromDisk = true
        guard !PlaybackRouter.shared.isTestingEnvironment,
              let rawDict = storageDefaults.dictionary(forKey: preferredAlternateCatalogStorageKey) as? [String: [String: Any]] else {
            return
        }
        let now = Date()
        for (orig, entry) in rawDict {
            guard let id = entry["id"] as? String, isValidResourceIdentifier(id),
                  let ts = entry["ts"] as? TimeInterval else { continue }
            let recDate = Date(timeIntervalSince1970: ts)
            guard now.timeIntervalSince(recDate) <= preferredAlternateCatalogTTL else { continue }
            let name = (entry["name"] as? String) ?? ""
            let artist = (entry["artist"] as? String) ?? ""
            if preferredAlternateCatalogSongs.count < 300 {
                preferredAlternateCatalogSongs[orig] = (id: id, name: name, artist: artist, recordedAt: recDate)
            }
        }
    }

    internal static func savePreferredAlternatesLocked() {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return }
        let now = Date()
        var out: [String: [String: Any]] = [:]
        for (orig, entry) in preferredAlternateCatalogSongs where now.timeIntervalSince(entry.recordedAt) <= preferredAlternateCatalogTTL {
            out[orig] = [
                "id": entry.id,
                "name": entry.name,
                "artist": entry.artist,
                "ts": entry.recordedAt.timeIntervalSince1970
            ]
        }
        storageDefaults.set(out, forKey: preferredAlternateCatalogStorageKey)
    }

    internal func clearUnstageableCatalogIdsForTesting() {
        Self.unstageableLock.withLock {
            Self.unstageableCatalogIds.removeAll()
            Self.preferredAlternateCatalogSongs.removeAll()
            Self.didLoadPreferredAlternatesFromDisk = true
        }
        Self.stageDedupLock.withLock {
            Self.recentlyStagedCatalogIds.removeAll()
        }
    }

    public func preferredAlternateCatalogSong(for catalogId: String?) -> (id: String, name: String, artist: String)? {
        guard let raw = catalogId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return Self.unstageableLock.withLock {
            Self.loadPreferredAlternatesLockedIfNeeded()
            guard let entry = Self.preferredAlternateCatalogSongs[raw] else { return nil }
            if Date().timeIntervalSince(entry.recordedAt) > Self.preferredAlternateCatalogTTL {
                Self.preferredAlternateCatalogSongs.removeValue(forKey: raw)
                Self.savePreferredAlternatesLocked()
                return nil
            }
            if let ts = Self.unstageableCatalogIds[entry.id], Date().timeIntervalSince(ts) <= 1800.0 {
                Self.preferredAlternateCatalogSongs.removeValue(forKey: raw)
                Self.savePreferredAlternatesLocked()
                return nil
            }
            if PlaybackRouter.hasDirectSeedMismatch(catalogId: entry.id) {
                Self.preferredAlternateCatalogSongs.removeValue(forKey: raw)
                Self.savePreferredAlternatesLocked()
                return nil
            }
            return (id: entry.id, name: entry.name, artist: entry.artist)
        }
    }

    internal func recordPreferredAlternateCatalogSong(
        for originalCatalogId: String,
        alternate: (id: String, name: String, artist: String)
    ) {
        let orig = originalCatalogId.trimmingCharacters(in: .whitespacesAndNewlines)
        let altId = alternate.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidResourceIdentifier(orig),
              Self.isValidResourceIdentifier(altId),
              orig != altId else { return }
        Self.unstageableLock.withLock {
            Self.loadPreferredAlternatesLockedIfNeeded()
            if Self.preferredAlternateCatalogSongs.count >= 300,
               let oldestKey = Self.preferredAlternateCatalogSongs.min(by: { $0.value.recordedAt < $1.value.recordedAt })?.key {
                Self.preferredAlternateCatalogSongs.removeValue(forKey: oldestKey)
            }
            Self.preferredAlternateCatalogSongs[orig] = (
                id: altId,
                name: alternate.name,
                artist: alternate.artist,
                recordedAt: Date()
            )
            Self.savePreferredAlternatesLocked()
        }
        appendCachedTitleVariant(catalogId: orig, name: alternate.name, artist: alternate.artist)
    }

    internal static func recordConfirmedStagedCatalogIds(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let now = Date()
        stageDedupLock.withLock {
            recentlyStagedCatalogIds = recentlyStagedCatalogIds.filter { now.timeIntervalSince($0.value) < 90.0 }
            for cid in ids {
                if recentlyStagedCatalogIds.count >= 1000,
                   let oldest = recentlyStagedCatalogIds.min(by: { $0.value < $1.value })?.key {
                    recentlyStagedCatalogIds.removeValue(forKey: oldest)
                }
                recentlyStagedCatalogIds[cid] = now
            }
        }
    }

    internal func persistReusableStagingPlaylistId(_ playlistId: String?) {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return }
        let clean = (playlistId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        withLock {
            if clean.isEmpty {
                Self.storageDefaults.removeObject(forKey: Self.reusableStagingCloudPlaylistIdKey)
            } else {
                Self.storageDefaults.set(clean, forKey: Self.reusableStagingCloudPlaylistIdKey)
            }
            Self.storageDefaults.set(clean.isEmpty ? [] : [clean], forKey: Self.stagingCloudPlaylistIdsKey)
        }
    }

    internal func removePersistedStagingPlaylistId(_ playlistId: String) {
        let clean = playlistId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !PlaybackRouter.shared.isTestingEnvironment else { return }
        withLock {
            var current = Set(Self.storageDefaults.stringArray(forKey: Self.stagingCloudPlaylistIdsKey) ?? [])
            if current.remove(clean) != nil {
                Self.storageDefaults.set(Array(current), forKey: Self.stagingCloudPlaylistIdsKey)
            }
            if Self.storageDefaults.string(forKey: Self.reusableStagingCloudPlaylistIdKey) == clean {
                Self.storageDefaults.removeObject(forKey: Self.reusableStagingCloudPlaylistIdKey)
            }
        }
    }

    internal func configureReusableStagingStateForTesting(
        reusableId: String?,
        trackCount: Int,
        legacyTempQueueId: String? = nil
    ) {
        withLock {
            activeStagingCloudPlaylistId = reusableId
            activeStagingCloudPlaylistTrackCount = trackCount
            lastTemporaryCloudPlaylistId = legacyTempQueueId
        }
    }

    internal func reusableStagingStateSnapshot() -> (reusableId: String?, trackCount: Int, legacyTempQueueId: String?) {
        withLock {
            (activeStagingCloudPlaylistId, activeStagingCloudPlaylistTrackCount, lastTemporaryCloudPlaylistId)
        }
    }

    /// Resets in-memory & persisted legacy temporary staging state without touching `Music.app` or Apple Music Cloud API
    /// (since `SystemMusicPlayerBridge` performs `0 library writes` and creates no temporary playlists).
    public func cleanupTemporaryPlaybackPlaylists(keepingActiveQueue: Bool = false, synchronous: Bool = false) {
        if !keepingActiveQueue {
            let isIdle = PlaybackStateStore.shared.withLock {
                !PlaybackStateStore.shared.isCustomQueuePlayback
                    && !PlaybackStateStore.shared.isStagingCloudTrack
                    && PlaybackStateStore.shared.stagedTemporaryTrackDbIds.isEmpty
            }
            if isIdle || synchronous {
                LibraryService.shared.clearStagedBufferCache()
                Self.stageDedupLock.withLock {
                    Self.recentlyStagedCatalogIds.removeAll()
                }
            }
        }

        withLock {
            activeStagingCloudPlaylistId = nil
            activeStagingCloudPlaylistTrackCount = 0
            if !keepingActiveQueue {
                lastTemporaryCloudPlaylistId = nil
            }
            guard !PlaybackRouter.shared.isTestingEnvironment else { return }
            Self.storageDefaults.removeObject(forKey: Self.reusableStagingCloudPlaylistIdKey)
            Self.storageDefaults.removeObject(forKey: Self.stagingCloudPlaylistIdsKey)
            AppStorageProvider.shared.removeObject(forKey: Self.reusableStagingCloudPlaylistIdKey)
            AppStorageProvider.shared.removeObject(forKey: Self.stagingCloudPlaylistIdsKey)
        }
    }
}
