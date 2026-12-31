import XCTest
@testable import VLSWMPlayer

final class ZenTests: XCTestCase {
    private func track(
        _ id: Int,
        artist: String = "artist",
        artistKey: String? = nil,
        uploaderID: Int? = nil,
        duration: Int = 180,
        hasMedia: Bool = true
    ) -> Track {
        Track(
            id: id,
            title: "title \(id)",
            artist: artist,
            artistKey: artistKey ?? artist,
            duration: duration,
            permalink: "https://soundcloud.com/\(artist)/\(id)",
            artwork: nil,
            genre: "",
            tags: "",
            media: hasMedia
                ? [Transcoding(url: "u", preset: "aac_160k", proto: "hls")]
                : [],
            authorization: "",
            uploaderID: uploaderID
        )
    }

    private func candidate(
        _ track: Track,
        signals: Int = 1,
        sameArtist: Bool = false,
        fromLikes: Bool = false,
        fromTracks: Bool = false
    ) -> ZenCandidate {
        ZenCandidate(
            track: track,
            signals: signals,
            sameArtist: sameArtist,
            fromLikes: fromLikes,
            fromTracks: fromTracks
        )
    }

    func testEmptyLikesDoNotStart() {
        var zen = ZenState()
        XCTAssertFalse(zen.begin(likes: []))
        XCTAssertFalse(zen.active)
    }

    func testCandidateThresholdNeedsTwoSignalsOrSameArtist() {
        var zen = ZenState()
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([
            candidate(track(1, artist: "one"), signals: 1),
            candidate(track(2, artist: "two"), signals: 2),
            candidate(track(3, artist: "three"), signals: 1, sameArtist: true)
        ])
        XCTAssertEqual(Set(zen.queue.map(\.id)), Set([2, 3]))
    }

    func testCandidateScoreFormulaAndOrdering() {
        XCTAssertEqual(ZenState.score(candidate(track(1), signals: 1)), 10)
        XCTAssertEqual(
            ZenState.score(candidate(
                track(1),
                signals: 2,
                sameArtist: true,
                fromLikes: true,
                fromTracks: true
            )),
            40
        )

        var zen = ZenState()
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([
            candidate(track(1, artist: "a"), signals: 2),
            candidate(track(2, artist: "b"), signals: 2, fromLikes: true),
            candidate(track(3, artist: "c"), signals: 2, fromTracks: true),
            candidate(track(4, artist: "d"), signals: 1, sameArtist: true),
            candidate(track(5, artist: "e"), signals: 3)
        ])
        XCTAssertEqual(zen.queue.map(\.id), [5, 4, 3, 2, 1])
    }

    func testEnqueueFiltersLikedShortAndMediaLess() {
        var zen = ZenState()
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        let short = track(1, artist: "a", duration: 10)
        let noMedia = track(2, artist: "b", hasMedia: false)

        zen.enqueue([
            candidate(track(99, artist: "seed"), signals: 2),
            candidate(short, signals: 2),
            candidate(noMedia, signals: 2),
            candidate(track(3, artist: "c"), signals: 2)
        ])

        XCTAssertEqual(zen.queue.map(\.id), [3])
    }

    func testArtistWindowKeepsOneTrackPerArtist() {
        var zen = ZenState()
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        let candidates = (0..<15).map { index in
            candidate(
                track(index + 1, artist: index < 3 ? "same" : "other"),
                signals: 2
            )
        }
        zen.enqueue(candidates)
        XCTAssertEqual(zen.queue.count, 2)
        XCTAssertEqual(zen.queue[0].artist, "same")
        XCTAssertEqual(zen.queue[1].artist, "other")
    }

    func testArtistWindowForgetsAfterTenArtists() {
        var zen = ZenState()
        XCTAssertTrue(zen.begin(likes: [track(999, artist: "seed")]))
        let first = (0..<11).map { index in
            candidate(track(index + 1, artist: "artist \(index)"), signals: 2)
        }
        zen.enqueue(first)
        XCTAssertEqual(zen.queue.count, 11)
        zen.enqueue([candidate(track(100, artist: "artist 0"), signals: 2)])
        XCTAssertEqual(zen.queue.count, 12)
        XCTAssertEqual(zen.queue.last?.id, 100)
        zen.enqueue([candidate(track(101, artist: "artist 10"), signals: 2)])
        XCTAssertEqual(zen.queue.count, 12)
    }

    func testNextAndPrevious() {
        var zen = ZenState()
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([
            candidate(track(1, artist: "a"), signals: 2),
            candidate(track(2, artist: "b"), signals: 2)
        ])
        XCTAssertEqual(zen.current?.id, 1)
        XCTAssertEqual(zen.next()?.id, 2)
        XCTAssertEqual(zen.previous()?.id, 1)
        XCTAssertNil(zen.previous())
    }

    func testSkipExcludesOnlyCurrentWave() {
        var zen = ZenState()
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([
            candidate(track(1, artist: "a"), signals: 2),
            candidate(track(2, artist: "b"), signals: 2)
        ])
        XCTAssertEqual(zen.skip()?.id, 2)

        zen.enqueue([candidate(track(1, artist: "a"), signals: 2)])
        XCTAssertEqual(zen.queue.map(\.id), [1, 2])

        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([candidate(track(1, artist: "a"), signals: 2)])
        XCTAssertEqual(zen.queue.map(\.id), [1])
    }

    func testRecentWindowLoadsRecordsAndForgets() {
        var zen = ZenState()
        zen.loadRecent(
            played: Array(0..<120),
            artists: (0..<15).map { "Artist \($0)" }
        )
        XCTAssertEqual(zen.recentTracks.count, 100)
        XCTAssertEqual(zen.recentTracks.first, 20)
        XCTAssertEqual(zen.recentTracks.last, 119)
        XCTAssertEqual(zen.recentArtists.count, 10)
        XCTAssertEqual(zen.recentArtists.first, "artist 5")
        XCTAssertEqual(zen.recentArtists.last, "artist 14")

        zen.recordStarted(track(500, artist: "New Artist"))
        XCTAssertEqual(zen.recentTracks.count, 100)
        XCTAssertEqual(zen.recentTracks.first, 21)
        XCTAssertEqual(zen.recentTracks.last, 500)
        XCTAssertEqual(zen.recentArtists.count, 10)
        XCTAssertEqual(zen.recentArtists.last, "new artist")

        XCTAssertEqual(zen.forgetOldestRecent(20), 20)
        XCTAssertEqual(zen.recentTracks.count, 80)
        XCTAssertEqual(zen.recentTracks.first, 41)
        XCTAssertEqual(zen.forgetOldestRecent(200), 80)
        XCTAssertEqual(zen.forgetOldestRecent(), 0)
    }

    func testRecentFiltersCandidatesAndSurvivesBegin() {
        var zen = ZenState()
        zen.loadRecent(played: [1, 2], artists: ["artist"])
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([
            candidate(track(1, artist: "a"), signals: 2),
            candidate(track(2, artist: "artist"), signals: 2),
            candidate(track(3, artist: "c"), signals: 2)
        ])
        XCTAssertEqual(zen.queue.map(\.id), [3])

        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        XCTAssertEqual(zen.recentTracks, [1, 2])
        XCTAssertEqual(zen.recentArtists, ["artist"])
    }

    func testStopPreservesRecent() {
        var zen = ZenState()
        zen.loadRecent(played: [1, 2], artists: ["artist"])
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([candidate(track(3, artist: "a"), signals: 2)])
        zen.stop()
        XCTAssertFalse(zen.active)
        XCTAssertTrue(zen.queue.isEmpty)
        XCTAssertEqual(zen.recentTracks, [1, 2])
        XCTAssertEqual(zen.recentArtists, ["artist"])

        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.reset()
        XCTAssertFalse(zen.active)
        XCTAssertEqual(zen.recentTracks, [1, 2])
        XCTAssertEqual(zen.recentArtists, ["artist"])
    }

    func testMergeKeepsPlayPositionAndRecent() {
        var zen = ZenState()
        zen.loadRecent(played: [1, 2, 3], artists: ["old"])
        XCTAssertTrue(zen.begin(likes: [track(99, artist: "seed")]))
        zen.enqueue([
            candidate(track(10, artist: "a"), signals: 2),
            candidate(track(11, artist: "b"), signals: 2),
            candidate(track(12, artist: "c"), signals: 2)
        ])
        XCTAssertEqual(zen.next()?.id, 11)

        var refreshed = zen
        refreshed.enqueue([
            candidate(track(13, artist: "d"), signals: 2),
            candidate(track(14, artist: "e"), signals: 2)
        ])
        zen.mergeQueue(refreshed)

        XCTAssertEqual(zen.index, 1)
        XCTAssertEqual(zen.current?.id, 11)
        XCTAssertGreaterThanOrEqual(zen.queue.count, 5)
        XCTAssertEqual(zen.recentTracks, [1, 2, 3])
        XCTAssertEqual(zen.recentArtists, ["old"])
    }

    func testMergeQueueDropsForgottenTracksAndKeepsConcurrentStarts() {
        var live = ZenState()
        live.loadRecent(played: Array(1...100), artists: ["artist"])
        XCTAssertTrue(live.begin(likes: [track(999, artist: "seed")]))

        var refreshed = live
        let forgottenIDs = Array(refreshed.recentTracks.prefix(20))
        XCTAssertEqual(refreshed.forgetOldestRecent(20), 20)
        XCTAssertEqual(refreshed.recentTracks.first, 21)

        live.recordStarted(track(500, artist: "new artist"))
        live.recordStarted(track(50, artist: "replayed"))
        live.mergeQueue(refreshed, forgotten: forgottenIDs)

        XCTAssertEqual(live.recentTracks.first, 21)
        XCTAssertEqual(Array(live.recentTracks.suffix(2)), [500, 50])
        XCTAssertEqual(live.recentTracks.count, 81)
        XCTAssertFalse(live.recentTracks.contains(2))
        XCTAssertFalse(live.recentTracks.contains(20))
        XCTAssertTrue(live.recentTracks.contains(21))
        XCTAssertEqual(live.recentArtists, ["artist", "new artist", "replayed"])
    }

    func testMergeQueuePreservesLiveOrderingAndNewStarts() {
        var live = ZenState()
        live.loadRecent(played: [1, 2, 3], artists: ["a", "b", "c"])
        let refreshed = live
        live.recordStarted(track(1, artist: "a"))
        live.recordStarted(track(4, artist: "d"))
        live.mergeQueue(refreshed, forgotten: [])
        XCTAssertEqual(live.recentTracks, [2, 3, 1, 4])
        XCTAssertEqual(live.recentArtists, ["b", "c", "a", "d"])
    }

    func testMergeQueueKeepsConcurrentStartWhenWholeWindowForgotten() {
        var live = ZenState()
        live.loadRecent(played: Array(1...100), artists: ["artist"])
        XCTAssertTrue(live.begin(likes: [track(999, artist: "seed")]))

        var refreshed = live
        let forgottenIDs = refreshed.recentTracks
        XCTAssertEqual(refreshed.forgetOldestRecent(100), 100)
        XCTAssertTrue(refreshed.recentTracks.isEmpty)

        live.recordStarted(track(500, artist: "new artist"))
        live.mergeQueue(refreshed, forgotten: forgottenIDs)

        XCTAssertEqual(live.recentTracks, [500])
        XCTAssertEqual(live.recentArtists, ["artist", "new artist"])
    }

    func testMergeQueueKeepsReplayedForgottenTrack() {
        var live = ZenState()
        live.loadRecent(played: [1, 2, 3], artists: [])
        var refreshed = live
        let forgottenIDs = refreshed.recentTracks
        XCTAssertEqual(refreshed.forgetOldestRecent(3), 3)

        live.recordStarted(track(2, artist: "artist"))
        live.mergeQueue(refreshed, forgotten: forgottenIDs)

        XCTAssertEqual(live.recentTracks, [2])
    }

    func testBlockedByRecentOnlyReportsWindowBlocks() {
        var zen = ZenState()
        zen.loadRecent(played: [10, 20], artists: ["blocked artist"])
        XCTAssertTrue(zen.blockedByRecent([candidate(track(10, artist: "fresh"), signals: 2)]))
        XCTAssertFalse(zen.blockedByRecent([candidate(track(10, artist: "blocked artist"), signals: 2)]))
        XCTAssertFalse(zen.blockedByRecent([candidate(track(30, artist: "fresh"), signals: 2)]))
        XCTAssertFalse(zen.blockedByRecent([candidate(track(30, artist: "fresh"), signals: 1)]))
    }

    func testGraphPoolAggregatesSignalsPerSeedAndSource() {
        let x = track(10, artist: "x")
        let y = track(11, artist: "y")
        var pool = ZenGraphPool()
        pool.add(seedID: 1, source: .related, [x, x])
        pool.add(seedID: 1, source: .related, [x])
        pool.add(seedID: 1, source: .likes, [x, y])
        pool.add(seedID: 2, source: .related, [x])
        let candidates = pool.candidates(uploaderIDs: [], artistKeys: [])
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.track.id, $0) })
        XCTAssertEqual(byID[10]?.signals, 3)
        XCTAssertEqual(byID[10]?.fromLikes, true)
        XCTAssertEqual(byID[10]?.fromTracks, false)
        XCTAssertEqual(byID[10]?.sameArtist, false)
        XCTAssertEqual(byID[11]?.signals, 1)
        XCTAssertEqual(byID[11]?.fromLikes, true)
    }

    func testGraphPoolSameArtistMatchesUploaderIDOrArtistKey() {
        let byUploader = track(1, artist: "Someone", uploaderID: 42)
        let byKey = track(2, artist: "Other", artistKey: "Aphex Twin (feat. X)", uploaderID: 99)
        let other = track(3, artist: "Other", uploaderID: 99)
        var pool = ZenGraphPool()
        pool.add(seedID: 7, source: .related, [byUploader, byKey, other])
        let candidates = pool.candidates(uploaderIDs: [42], artistKeys: ["aphex twin"])
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.track.id, $0) })
        XCTAssertEqual(byID[1]?.sameArtist, true)
        XCTAssertEqual(byID[2]?.sameArtist, true)
        XCTAssertEqual(byID[3]?.sameArtist, false)
        XCTAssertTrue(ZenState.qualifies(byID[1]!))
        XCTAssertTrue(ZenState.qualifies(byID[2]!))
        XCTAssertFalse(ZenState.qualifies(byID[3]!))
    }

    func testLikesHydrationFillsUploaderIDAndArtistKey() {
        let items = [
            StoredTrack(
                id: 1,
                title: "one",
                artist: "uploader",
                duration: 10,
                permalink: "p",
                artwork: nil
            ),
            StoredTrack(
                id: 2,
                title: "two",
                artist: "uploader",
                duration: 10,
                permalink: "p",
                artwork: nil,
                uploaderID: 42,
                artistKey: "Stored Key"
            ),
            StoredTrack(
                id: 3,
                title: "three",
                artist: "uploader",
                duration: 10,
                permalink: "p",
                artwork: nil,
                uploaderID: 7,
                artistKey: ""
            )
        ]
        XCTAssertEqual(LikesHydration.idsToFetch(items), [1, 3])
        let full = [
            track(1, artist: "user one", artistKey: "Publisher One", uploaderID: 99),
            track(3, artist: "user three", artistKey: "Publisher Three", uploaderID: 7)
        ]
        let merged = LikesHydration.merge(items, full: full)
        XCTAssertEqual(merged[0].uploaderID, 99)
        XCTAssertEqual(merged[0].artistKey, "Publisher One")
        XCTAssertEqual(merged[0].track.artistKey, "Publisher One")
        XCTAssertEqual(merged[1].uploaderID, 42)
        XCTAssertEqual(merged[1].artistKey, "Stored Key")
        XCTAssertEqual(merged[2].uploaderID, 7)
        XCTAssertEqual(merged[2].artistKey, "Publisher Three")
        XCTAssertNil(LikesHydration.merge([items[0]], full: []).first?.uploaderID)
    }

    func testRefillAfterAdvancingAppendsRemainingTracks() {
        var zen = ZenState()
        zen.loadRecent(played: [500], artists: ["old artist"])
        XCTAssertTrue(zen.begin(likes: [track(999, artist: "seed")]))
        let initial = (0..<25).map { index in
            candidate(track(index + 1, artist: "artist \(index)"), signals: 2)
        }
        zen.enqueue(initial)
        XCTAssertEqual(zen.queue.count, 21)
        XCTAssertEqual(zen.queue.map(\.id), Array(1...21))

        for _ in 0..<16 {
            XCTAssertNotNil(zen.next())
        }
        XCTAssertEqual(zen.index, 16)
        XCTAssertEqual(zen.current?.id, 17)
        XCTAssertEqual(zen.queue.count - zen.index - 1, 4)
        XCTAssertTrue(zen.needsRefill)

        var refreshed = zen
        let more = (0..<25).map { index in
            candidate(track(1000 + index, artist: "refill \(index)"), signals: 2)
        }
        refreshed.enqueue(more)
        XCTAssertEqual(refreshed.queue.count, 37)
        XCTAssertEqual(refreshed.queue.count - refreshed.index - 1, 20)
        XCTAssertFalse(refreshed.needsRefill)
        XCTAssertEqual(Array(refreshed.queue.suffix(16).map(\.id)), Array(1000...1015))

        XCTAssertEqual(zen.next()?.id, 18)
        XCTAssertEqual(zen.next()?.id, 19)
        zen.recordStarted(track(19, artist: "artist 18"))
        zen.mergeQueue(refreshed)

        XCTAssertEqual(zen.index, 18)
        XCTAssertEqual(zen.current?.id, 19)
        XCTAssertEqual(zen.queue.count, 37)
        XCTAssertEqual(zen.next()?.id, 20)
        XCTAssertEqual(zen.next()?.id, 21)
        XCTAssertEqual(zen.next()?.id, 1000)
        XCTAssertEqual(zen.recentTracks, [500, 19])
        XCTAssertEqual(zen.recentArtists, ["old artist", "artist 18"])
    }

    func testArtistKeyNormalization() {
        let item = Track(
            id: 1,
            title: "title",
            artist: "Artist",
            artistKey: "  ARTIST (feat. X) ",
            duration: 180,
            permalink: "",
            artwork: nil,
            genre: "",
            tags: "",
            media: [],
            authorization: ""
        )
        XCTAssertEqual(ZenState.artistKey(for: item), "artist")
    }
}
