//
//  LibraryServiceTests.swift
//  AMRMacTests
//

import XCTest
@testable import AMRMac

final class LibraryServiceTests: XCTestCase {

    func testIsValidTrackFiltering() {
        let service = LibraryService.shared

        // Valid track
        XCTAssertTrue(service.isValidTrack(name: "Karma Police", artist: "Radiohead", duration: 260.0))

        // Empty track name
        XCTAssertFalse(service.isValidTrack(name: "", artist: "Radiohead", duration: 260.0))

        // Zero or negative duration
        XCTAssertFalse(service.isValidTrack(name: "Karma Police", artist: "Radiohead", duration: 0.0))
        XCTAssertFalse(service.isValidTrack(name: "Karma Police", artist: "Radiohead", duration: -5.0))

        // Purely numeric stream track names
        XCTAssertFalse(service.isValidTrack(name: "1849104812", artist: "Apple Music", duration: 200.0))

        // M3U playlist file names
        XCTAssertFalse(service.isValidTrack(name: "track.m3u", artist: "Artist", duration: 200.0))
        XCTAssertFalse(service.isValidTrack(name: "video.mkv.m3u", artist: "Artist", duration: 200.0))
    }

    func testPlaylistTracksCachingAndInvalidation() {
        let service = LibraryService.shared
        let testTracks = [
            TrackInfo(id: "1", name: "Track 1", artist: "Artist 1"),
            TrackInfo(id: "2", name: "Track 2", artist: "Artist 2")
        ]

        // 1. Update cache
        service.updatePlaylistTracksCache(name: "Test Cache Playlist", tracks: testTracks)

        // 2. Query cache
        let cached = service.getPlaylistTracks(name: "Test Cache Playlist")
        XCTAssertEqual(cached.count, 2)
        XCTAssertEqual(cached[0].id, "1")
        XCTAssertEqual(cached[1].id, "2")

        // 3. Invalidate cache
        service.invalidatePlaylistCache(name: "Test Cache Playlist")

        // 4. Empty name returns empty array immediately
        XCTAssertTrue(service.getPlaylistTracks(name: "").isEmpty)
    }

    func testAddToLibraryEmptyParametersReturnsFalse() {
        let service = LibraryService.shared
        let result = service.addToLibrary(trackId: nil, name: "", artist: "", url: nil)
        XCTAssertFalse(result)

        let resultNil = service.addToLibrary(trackId: nil, name: nil, artist: nil, url: nil)
        XCTAssertFalse(resultNil)
    }

    func testGetCachedLibrarySongsDoesNotCrash() {
        let service = LibraryService.shared
        let songs = service.getCachedLibrarySongs()
        XCTAssertGreaterThanOrEqual(songs.count, 0)
    }

    func testOptimisticAddedLibrarySongImmediatelyAppearsBeforeITLibrarySyncAndClearsOnRemoval() {
        let service = LibraryService.shared
        let tombstones = LibraryDeletionTombstoneStore.shared
        let uniqueTitle = "AMR QA92 Optimistic Add Song \(UUID().uuidString.prefix(8))"
        let uniqueArtist = "AMR QA92 Unit Artist"
        let uniqueAlbum = "AMR QA92 Unit Album"
        let catalogId = "1998877665"

        defer {
            _ = service.removeOptimisticallyAddedSongs(
                matchingId: catalogId,
                name: uniqueTitle,
                artist: uniqueArtist
            )
            tombstones.clearForAddedTrack(
                catalogId: catalogId,
                name: uniqueTitle,
                artist: uniqueArtist,
                album: uniqueAlbum
            )
        }

        // 1. Even if previously deleted (tombstoned), explicit Add to Library must clear tombstone & inject song immediately
        tombstones.recordDeletedTrack(
            catalogId: catalogId,
            name: uniqueTitle,
            artist: uniqueArtist,
            album: uniqueAlbum
        )
        XCTAssertTrue(tombstones.isTrackTombstoned(catalogId: catalogId, name: uniqueTitle, artist: uniqueArtist, album: uniqueAlbum))

        service.recordOptimisticallyAddedSong(
            id: catalogId,
            trackId: nil,
            name: uniqueTitle,
            artist: uniqueArtist,
            album: uniqueAlbum,
            url: nil
        )
        XCTAssertFalse(tombstones.isTrackTombstoned(catalogId: catalogId, name: uniqueTitle, artist: uniqueArtist, album: uniqueAlbum))

        let songsAfterAdd = service.getLibrarySongs(forceRefresh: false)
        XCTAssertTrue(
            songsAfterAdd.contains(where: { $0.name == uniqueTitle && $0.artist == uniqueArtist && $0.catalogId == catalogId }),
            "Newly added cloud track must immediately appear in getLibrarySongs() before ITLibrary iCloud sync completes"
        )

        // 2. Removing the freshly added track immediately purges the optimistic entry & restores tombstone
        let deleted = service.removeTrackFromLibrary(
            id: catalogId,
            trackId: nil,
            name: uniqueTitle,
            artist: uniqueArtist,
            album: uniqueAlbum
        )
        XCTAssertEqual(deleted, 1)
        let songsAfterRemove = service.getLibrarySongs(forceRefresh: false)
        XCTAssertFalse(
            songsAfterRemove.contains(where: { $0.name == uniqueTitle && $0.artist == uniqueArtist }),
            "Removed optimistic track must immediately disappear from getLibrarySongs()"
        )
    }

    func testPlaylistPlaybackResumeResolutionAfterDeletingCurrentTrackFromLibrary() {
        let parsedWithResume = LibraryService.parseDeletionScriptDescriptor(
            NSAppleEventDescriptor(
                string: "1||AMR_DEL||RESUME||subscription playlist||Anime Top Hits | Openings, Endings, & OST||1||Vengeance||coldrain"
            )
        )
        XCTAssertEqual(parsedWithResume.deletedCount, 1)
        XCTAssertEqual(
            parsedWithResume.resumeHint,
            "RESUME||subscription playlist||Anime Top Hits | Openings, Endings, & OST||1||Vengeance||coldrain"
        )

        let parsedPlain = LibraryService.parseDeletionScriptDescriptor(NSAppleEventDescriptor(int32: 2))
        XCTAssertEqual(parsedPlain.deletedCount, 2)
        XCTAssertEqual(parsedPlain.resumeHint, "")

        let playlistTracks = [
            TrackInfo(id: "101", name: "Vengeance", artist: "coldrain", album: "Vengeance - Single"),
            TrackInfo(id: "102", name: "Like Flames", artist: "MindaRyn", album: "Shine"),
            TrackInfo(id: "103", name: "しるし", artist: "LUCK LIFE", album: "Symbol")
        ]

        // 1. Deleting Track 1 ('Vengeance') while playing playlist must resolve next track index 1 ('Like Flames')
        XCTAssertEqual(
            LibraryService.resolveNextPlaylistResumeIndex(
                tracks: playlistTracks,
                previousOneBasedIndex: 1,
                previousTrackName: "Vengeance",
                previousTrackArtist: "coldrain",
                repeatMode: "off"
            ),
            1
        )

        // 2. Title+artist fallback when previousOneBasedIndex is 0 (unknown index on stream)
        XCTAssertEqual(
            LibraryService.resolveNextPlaylistResumeIndex(
                tracks: playlistTracks,
                previousOneBasedIndex: 0,
                previousTrackName: "Like Flames",
                previousTrackArtist: "MindaRyn",
                repeatMode: "off"
            ),
            2
        )

        // 3. Last track with repeatMode == "off" returns nil; with repeatMode == "all" wraps to 0
        XCTAssertNil(
            LibraryService.resolveNextPlaylistResumeIndex(
                tracks: playlistTracks,
                previousOneBasedIndex: 3,
                previousTrackName: "しるし",
                previousTrackArtist: "LUCK LIFE",
                repeatMode: "off"
            )
        )
        XCTAssertEqual(
            LibraryService.resolveNextPlaylistResumeIndex(
                tracks: playlistTracks,
                previousOneBasedIndex: 3,
                previousTrackName: "しるし",
                previousTrackArtist: "LUCK LIFE",
                repeatMode: "all"
            ),
            0
        )
    }
}
