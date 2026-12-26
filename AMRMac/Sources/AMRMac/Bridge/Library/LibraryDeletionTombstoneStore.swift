//
//  LibraryDeletionTombstoneStore.swift
//  AMRMac
//
//  Thread-safe, persisted tombstone registry for user-deleted tracks, albums, and artists.
//  Bridges the delayed persistence / iCloud Music Library sync gap between live Music.app
//  AppleScript deletions, on-disk `ITLibrary.reloadData()`, and `/v1/me/library/albums`
//  so deleted items (e.g. single-track releases like "Veil") never resurrect on PWA refresh,
//  while clearing automatically if the user re-adds the item in AMR or externally in Music.app.
//

import Foundation

public final class LibraryDeletionTombstoneStore: @unchecked Sendable {
    public static let shared = LibraryDeletionTombstoneStore()

    internal static let storageKey = "AMRLibraryDeletedTombstonesV1"
    internal static let tombstoneTTL: TimeInterval = 14.0 * 86_400.0

    internal struct DeletedAlbumRecord: Codable, Sendable {
        var name: String
        var artist: String
        var deletedAt: TimeInterval
    }

    internal struct PersistedSnapshot: Codable, Sendable {
        var persistentHexes: [String: TimeInterval] = [:]
        var persistentHexTrackKeys: [String: String] = [:]
        var catalogIds: [String: TimeInterval] = [:]
        var trackKeys: [String: TimeInterval] = [:]
        var scopedTrackKeys: [String: TimeInterval] = [:]
        var albumIds: [String: TimeInterval] = [:]
        var albums: [String: DeletedAlbumRecord] = [:]
        var artistKeys: [String: TimeInterval] = [:]

        var isEmpty: Bool {
            persistentHexes.isEmpty
                && catalogIds.isEmpty
                && trackKeys.isEmpty
                && scopedTrackKeys.isEmpty
                && albumIds.isEmpty
                && albums.isEmpty
                && artistKeys.isEmpty
        }
    }

    private let lock = NSLock()
    private var state = PersistedSnapshot()

    public var hasAnyActiveTombstones: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !state.isEmpty
    }

    private init() {
        loadFromStorage()
    }

    private func loadFromStorage() {
        guard let data = AppStorageProvider.shared.data(forKey: Self.storageKey),
              var decoded = try? JSONDecoder().decode(PersistedSnapshot.self, from: data) else {
            return
        }
        let now = Date().timeIntervalSince1970
        Self.pruneExpired(in: &decoded, now: now)
        lock.lock()
        state = decoded
        lock.unlock()
    }

    private static func pruneExpired(in snap: inout PersistedSnapshot, now: TimeInterval) {
        let ttl = Self.tombstoneTTL
        snap.persistentHexes = snap.persistentHexes.filter { now - $0.value <= ttl }
        snap.persistentHexTrackKeys = snap.persistentHexTrackKeys.filter { snap.persistentHexes[$0.key] != nil }
        snap.catalogIds = snap.catalogIds.filter { now - $0.value <= ttl }
        snap.trackKeys = snap.trackKeys.filter { now - $0.value <= ttl }
        snap.scopedTrackKeys = snap.scopedTrackKeys.filter { now - $0.value <= ttl }
        snap.albumIds = snap.albumIds.filter { now - $0.value <= ttl }
        snap.albums = snap.albums.filter { now - $0.value.deletedAt <= ttl }
        snap.artistKeys = snap.artistKeys.filter { now - $0.value <= ttl }
    }

    private func persistSnapshot(_ snapshot: PersistedSnapshot) {
        if snapshot.isEmpty {
            AppStorageProvider.shared.removeObject(forKey: Self.storageKey)
            return
        }
        if let data = try? JSONEncoder().encode(snapshot) {
            AppStorageProvider.shared.set(data, forKey: Self.storageKey)
        }
    }

    public func resetForTesting() {
        lock.lock()
        state = PersistedSnapshot()
        lock.unlock()
        AppStorageProvider.shared.removeObject(forKey: Self.storageKey)
    }

    internal static func makeTrackKey(name: String, artist: String) -> String {
        let n = LibraryService.normalizeMatchingTitle(name)
        let a = LibraryService.normalizedArtistName(artist)
        guard !n.isEmpty else { return "" }
        return "\(n)|\(a)"
    }

    internal static func makeScopedTrackKey(name: String, artist: String, album: String) -> String {
        let base = makeTrackKey(name: name, artist: artist)
        let alb = MusicKitManager.normalizedAlbumTitle(album)
        guard !base.isEmpty, !alb.isEmpty else { return "" }
        return "\(base)|\(alb)"
    }

    @inline(__always)
    private static func isTombstoneTimestampActive(
        _ deletedAt: TimeInterval,
        now: TimeInterval,
        itemDateAdded: TimeInterval?
    ) -> Bool {
        guard now - deletedAt <= Self.tombstoneTTL else { return false }
        if let added = itemDateAdded, added > deletedAt + 5.0 {
            return false
        }
        return true
    }

    // MARK: - Recording Deletions

    public func recordDeletedTrack(
        persistentIDHex: String? = nil,
        catalogId: String? = nil,
        name: String,
        artist: String,
        album: String = "",
        deletedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanHex = persistentIDHex?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let cleanCat = catalogId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)

        let tKey = Self.makeTrackKey(name: cleanName, artist: cleanArtist)
        let sKey = Self.makeScopedTrackKey(name: cleanName, artist: cleanArtist, album: cleanAlbum)
        let isValidCat = (Int(cleanCat) ?? 0) >= 10_000_000

        guard !cleanHex.isEmpty || isValidCat || !tKey.isEmpty else { return }

        let snapshot: PersistedSnapshot = lock.withLock {
            Self.pruneExpired(in: &state, now: deletedAt)
            if !cleanHex.isEmpty {
                state.persistentHexes[cleanHex] = deletedAt
                if !tKey.isEmpty {
                    state.persistentHexTrackKeys[cleanHex] = tKey
                }
            }
            if isValidCat {
                state.catalogIds[cleanCat] = deletedAt
            }
            if !sKey.isEmpty {
                state.scopedTrackKeys[sKey] = deletedAt
            }
            if !tKey.isEmpty && cleanAlbum.isEmpty {
                state.trackKeys[tKey] = deletedAt
            } else if !tKey.isEmpty && sKey.isEmpty {
                state.trackKeys[tKey] = deletedAt
            }
            return state
        }
        persistSnapshot(snapshot)
    }

    public func recordDeletedTrackUnscopedAndScoped(
        persistentIDHex: String? = nil,
        catalogId: String? = nil,
        name: String,
        artist: String,
        album: String = "",
        deletedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanHex = persistentIDHex?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let cleanCat = catalogId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)

        let tKey = Self.makeTrackKey(name: cleanName, artist: cleanArtist)
        let sKey = Self.makeScopedTrackKey(name: cleanName, artist: cleanArtist, album: cleanAlbum)
        let isValidCat = (Int(cleanCat) ?? 0) >= 10_000_000
        guard !cleanHex.isEmpty || isValidCat || !tKey.isEmpty else { return }

        let snapshot: PersistedSnapshot = lock.withLock {
            Self.pruneExpired(in: &state, now: deletedAt)
            if !cleanHex.isEmpty {
                state.persistentHexes[cleanHex] = deletedAt
                if !tKey.isEmpty {
                    state.persistentHexTrackKeys[cleanHex] = tKey
                }
            }
            if isValidCat {
                state.catalogIds[cleanCat] = deletedAt
            }
            if !tKey.isEmpty {
                state.trackKeys[tKey] = deletedAt
            }
            if !sKey.isEmpty {
                state.scopedTrackKeys[sKey] = deletedAt
            }
            return state
        }
        persistSnapshot(snapshot)
    }

    public func recordDeletedAlbum(
        albumId: String? = nil,
        catalogAlbumId: String? = nil,
        name: String,
        artist: String,
        deletedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanId = albumId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cleanCatId = catalogAlbumId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let albKey = cleanName.isEmpty ? "" : MusicKitManager.normalizedAlbumKey(name: cleanName, artist: cleanArtist)

        let validLibOrCatId = !cleanId.isEmpty && (cleanId.hasPrefix("l.") || (Int(cleanId) ?? 0) >= 10_000_000)
        let validExtraCatId = !cleanCatId.isEmpty && (cleanCatId.hasPrefix("l.") || (Int(cleanCatId) ?? 0) >= 10_000_000)
        guard validLibOrCatId || validExtraCatId || !albKey.isEmpty else { return }

        let snapshot: PersistedSnapshot = lock.withLock {
            Self.pruneExpired(in: &state, now: deletedAt)
            if validLibOrCatId {
                state.albumIds[cleanId] = deletedAt
            }
            if validExtraCatId {
                state.albumIds[cleanCatId] = deletedAt
            }
            if !albKey.isEmpty {
                state.albums[albKey] = DeletedAlbumRecord(
                    name: cleanName,
                    artist: cleanArtist,
                    deletedAt: deletedAt
                )
            }
            return state
        }
        persistSnapshot(snapshot)
    }

    public func recordDeletedArtist(
        artist: String,
        deletedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        let normArtist = LibraryService.normalizedArtistName(artist)
        guard !normArtist.isEmpty else { return }
        let snapshot: PersistedSnapshot = lock.withLock {
            Self.pruneExpired(in: &state, now: deletedAt)
            state.artistKeys[normArtist] = deletedAt
            return state
        }
        persistSnapshot(snapshot)
    }

    // MARK: - Clearing on Explicit User Re-Add

    public func clearForAddedTrack(
        persistentIDHex: String? = nil,
        catalogId: String? = nil,
        name: String? = nil,
        artist: String? = nil,
        album: String? = nil
    ) {
        let cleanHex = persistentIDHex?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let cleanCat = catalogId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanAlbum = album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let snapshotToSave: PersistedSnapshot? = lock.withLock {
            guard !state.isEmpty else { return nil }
            var changed = false

            if !cleanHex.isEmpty {
                if state.persistentHexes.removeValue(forKey: cleanHex) != nil {
                    changed = true
                }
                state.persistentHexTrackKeys.removeValue(forKey: cleanHex)
            }
            if !cleanCat.isEmpty && state.catalogIds.removeValue(forKey: cleanCat) != nil {
                changed = true
            }
            if !cleanArtist.isEmpty {
                let normArt = LibraryService.normalizedArtistName(cleanArtist)
                if !normArt.isEmpty && state.artistKeys.removeValue(forKey: normArt) != nil {
                    changed = true
                }
            }
            if !cleanName.isEmpty {
                let normTitle = LibraryService.normalizeMatchingTitle(cleanName)
                let normArt = LibraryService.normalizedArtistName(cleanArtist)
                for (hex, ownerKey) in Array(state.persistentHexTrackKeys) {
                    let parts = ownerKey.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                    let kTitle = parts.first.map(String.init) ?? ""
                    let kArt = parts.count > 1 ? String(parts[1]) : ""
                    if kTitle == normTitle && (normArt.isEmpty || kArt.isEmpty || kArt == normArt) {
                        state.persistentHexes.removeValue(forKey: hex)
                        state.persistentHexTrackKeys.removeValue(forKey: hex)
                        changed = true
                    }
                }
                let exactKey = Self.makeTrackKey(name: cleanName, artist: cleanArtist)
                if !exactKey.isEmpty && state.trackKeys.removeValue(forKey: exactKey) != nil {
                    changed = true
                }
                for key in Array(state.trackKeys.keys) {
                    let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                    let kTitle = parts.first.map(String.init) ?? ""
                    let kArt = parts.count > 1 ? String(parts[1]) : ""
                    if kTitle == normTitle && (normArt.isEmpty || kArt.isEmpty || kArt == normArt) {
                        state.trackKeys.removeValue(forKey: key)
                        changed = true
                    }
                }
                for key in Array(state.scopedTrackKeys.keys) {
                    let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                    let kTitle = parts.first.map(String.init) ?? ""
                    let kArt = parts.count > 1 ? String(parts[1]) : ""
                    if kTitle == normTitle && (normArt.isEmpty || kArt.isEmpty || kArt == normArt) {
                        state.scopedTrackKeys.removeValue(forKey: key)
                        changed = true
                    }
                }
                for (albKey, rec) in state.albums {
                    if (!cleanAlbum.isEmpty && MusicKitManager.albumMatches(rec.name, rec.artist, cleanAlbum, cleanArtist))
                        || MusicKitManager.albumMatches(rec.name, rec.artist, cleanName, cleanArtist) {
                        state.albums.removeValue(forKey: albKey)
                        changed = true
                    }
                }
            }
            return changed ? state : nil
        }
        if let snap = snapshotToSave {
            persistSnapshot(snap)
        }
    }

    public func clearForAddedAlbum(
        albumId: String? = nil,
        name: String,
        artist: String,
        tracks: [TrackInfo] = []
    ) {
        let cleanId = albumId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let normAlb = MusicKitManager.normalizedAlbumTitle(cleanName)

        let snapshotToSave: PersistedSnapshot? = lock.withLock {
            guard !state.isEmpty else { return nil }
            var changed = false

            if !cleanId.isEmpty && state.albumIds.removeValue(forKey: cleanId) != nil {
                changed = true
            }
            if !cleanArtist.isEmpty {
                let normArt = LibraryService.normalizedArtistName(cleanArtist)
                if !normArt.isEmpty && state.artistKeys.removeValue(forKey: normArt) != nil {
                    changed = true
                }
            }
            if !cleanName.isEmpty {
                for (albKey, rec) in state.albums {
                    if MusicKitManager.albumMatches(rec.name, rec.artist, cleanName, cleanArtist) {
                        state.albums.removeValue(forKey: albKey)
                        changed = true
                    }
                }
                if !normAlb.isEmpty {
                    let suffix = "|\(normAlb)"
                    for sKey in Array(state.scopedTrackKeys.keys) where sKey.hasSuffix(suffix) {
                        state.scopedTrackKeys.removeValue(forKey: sKey)
                        changed = true
                    }
                }
            }
            for trk in tracks {
                if let tid = trk.numericId ?? Int(trk.id),
                   let hex = ITLibraryReader.shared.persistentIDHex(forTrackId: tid),
                   state.persistentHexes.removeValue(forKey: hex.uppercased()) != nil {
                    changed = true
                }
                let cid = (trk.catalogId ?? trk.id).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cid.isEmpty && state.catalogIds.removeValue(forKey: cid) != nil {
                    changed = true
                }
                let tKey = Self.makeTrackKey(name: trk.name, artist: trk.artist)
                if !tKey.isEmpty && state.trackKeys.removeValue(forKey: tKey) != nil {
                    changed = true
                }
                let sKey = Self.makeScopedTrackKey(name: trk.name, artist: trk.artist, album: trk.album.isEmpty ? cleanName : trk.album)
                if !sKey.isEmpty && state.scopedTrackKeys.removeValue(forKey: sKey) != nil {
                    changed = true
                }
            }
            return changed ? state : nil
        }
        if let snap = snapshotToSave {
            persistSnapshot(snap)
        }
    }

    // MARK: - Querying Tombstones

    public func isTrackTombstoned(
        persistentIDHex: String? = nil,
        catalogId: String? = nil,
        name: String,
        artist: String,
        album: String = "",
        dateAdded: TimeInterval? = nil
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !state.isEmpty else { return false }

        let now = Date().timeIntervalSince1970
        if let hex = persistentIDHex?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           !hex.isEmpty,
           let ts = state.persistentHexes[hex],
           Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
            return true
        }
        if let cid = catalogId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cid.isEmpty,
           let ts = state.catalogIds[cid],
           Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
            return true
        }
        if !state.artistKeys.isEmpty && !artist.isEmpty {
            let normArt = LibraryService.normalizedArtistName(artist)
            if !normArt.isEmpty,
               let ts = state.artistKeys[normArt],
               Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
                return true
            }
            for (targetArt, ts) in state.artistKeys where Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
                if LibraryService.artistMatchesLibraryTarget(trackArtist: artist, targetArtist: targetArt) {
                    return true
                }
            }
        }
        if !state.albums.isEmpty && !album.isEmpty {
            let directAlbKey = MusicKitManager.normalizedAlbumKey(name: album, artist: artist)
            if let rec = state.albums[directAlbKey],
               Self.isTombstoneTimestampActive(rec.deletedAt, now: now, itemDateAdded: dateAdded) {
                return true
            }
            for rec in state.albums.values where Self.isTombstoneTimestampActive(rec.deletedAt, now: now, itemDateAdded: dateAdded) {
                if MusicKitManager.albumMatches(album, artist, rec.name, rec.artist) {
                    return true
                }
            }
        }
        if !name.isEmpty {
            if !album.isEmpty && !state.scopedTrackKeys.isEmpty {
                let sKey = Self.makeScopedTrackKey(name: name, artist: artist, album: album)
                if !sKey.isEmpty,
                   let ts = state.scopedTrackKeys[sKey],
                   Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
                    return true
                }
            }
            if !state.trackKeys.isEmpty {
                let tKey = Self.makeTrackKey(name: name, artist: artist)
                if !tKey.isEmpty,
                   let ts = state.trackKeys[tKey],
                   Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
                    return true
                }
            }
        }
        return false
    }

    public func isAlbumTombstoned(
        albumId: String? = nil,
        catalogAlbumId: String? = nil,
        name: String,
        artist: String,
        dateAdded: TimeInterval? = nil
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !state.isEmpty else { return false }

        let now = Date().timeIntervalSince1970
        if let aid = albumId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !aid.isEmpty,
           let ts = state.albumIds[aid],
           Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
            return true
        }
        if let cid = catalogAlbumId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !cid.isEmpty,
           let ts = state.albumIds[cid],
           Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
            return true
        }
        if !state.artistKeys.isEmpty && !artist.isEmpty {
            let normArt = LibraryService.normalizedArtistName(artist)
            if !normArt.isEmpty,
               let ts = state.artistKeys[normArt],
               Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
                return true
            }
            for (targetArt, ts) in state.artistKeys where Self.isTombstoneTimestampActive(ts, now: now, itemDateAdded: dateAdded) {
                if LibraryService.artistMatchesLibraryTarget(trackArtist: artist, targetArtist: targetArt) {
                    return true
                }
            }
        }
        if !state.albums.isEmpty && !name.isEmpty {
            let directKey = MusicKitManager.normalizedAlbumKey(name: name, artist: artist)
            if let rec = state.albums[directKey],
               Self.isTombstoneTimestampActive(rec.deletedAt, now: now, itemDateAdded: dateAdded) {
                return true
            }
            for rec in state.albums.values where Self.isTombstoneTimestampActive(rec.deletedAt, now: now, itemDateAdded: dateAdded) {
                if MusicKitManager.albumMatches(name, artist, rec.name, rec.artist) {
                    return true
                }
            }
        }
        return false
    }
}
