import Foundation

struct ZenCandidate: Equatable {
    var track: Track
    var signals: Int
    var sameArtist: Bool
    var fromLikes: Bool
    var fromTracks: Bool

    init(
        track: Track,
        signals: Int = 1,
        sameArtist: Bool = false,
        fromLikes: Bool = false,
        fromTracks: Bool = false
    ) {
        self.track = track
        self.signals = signals
        self.sameArtist = sameArtist
        self.fromLikes = fromLikes
        self.fromTracks = fromTracks
    }
}

enum ZenGraphSource: String, Hashable {
    case related
    case likes
    case tracks
}

private struct ZenObservationKey: Hashable {
    let seedID: Int
    let source: ZenGraphSource
    let trackID: Int
}

/// Aggregates per-seed source observations into ranked candidates. One
/// seed+source pair contributes at most one signal per track id.
struct ZenGraphPool {
    private struct Item {
        var track: Track
        var signals: Int
        var fromLikes: Bool
        var fromTracks: Bool
    }

    private var items: [Item] = []
    private var indexByID: [Int: Int] = [:]
    private var seen: Set<ZenObservationKey> = []

    init() {}

    mutating func add(seedID: Int, source: ZenGraphSource, _ list: [Track]) {
        for track in list {
            guard track.id != 0 else { continue }
            let key = ZenObservationKey(seedID: seedID, source: source, trackID: track.id)
            guard seen.insert(key).inserted else { continue }
            if let index = indexByID[track.id] {
                items[index].signals += 1
                if source == .likes { items[index].fromLikes = true }
                if source == .tracks { items[index].fromTracks = true }
            } else {
                indexByID[track.id] = items.count
                items.append(Item(
                    track: track,
                    signals: 1,
                    fromLikes: source == .likes,
                    fromTracks: source == .tracks
                ))
            }
        }
    }

    func candidates(uploaderIDs: Set<Int>, artistKeys: Set<String>) -> [ZenCandidate] {
        items.map { item in
            ZenCandidate(
                track: item.track,
                signals: item.signals,
                sameArtist: Self.matchesSameArtist(
                    item.track,
                    uploaderIDs: uploaderIDs,
                    artistKeys: artistKeys
                ),
                fromLikes: item.fromLikes,
                fromTracks: item.fromTracks
            )
        }
    }

    static func matchesSameArtist(
        _ track: Track,
        uploaderIDs: Set<Int>,
        artistKeys: Set<String>
    ) -> Bool {
        if let uploader = track.uploaderID, uploaderIDs.contains(uploader) { return true }
        let key = ZenState.artistKey(for: track)
        return !key.isEmpty && artistKeys.contains(key)
    }
}

struct ZenState {
    static let queueTarget = 20
    static let queueLow = 5
    static let artistWindow = 10
    static let recentTrackLimit = 100
    static let forgetStep = 20

    private(set) var queue: [Track] = []
    private(set) var index = 0
    private(set) var active = false
    private(set) var loading = false
    private(set) var serial = 0
    private(set) var error: String?
    private(set) var recentTracks: [Int] = []
    private(set) var recentArtists: [String] = []

    private var recentTrackSet: Set<Int> = []
    private var sessionArtists: [String] = []
    private var seen: Set<Int> = []
    private var excluded: Set<Int> = []
    private var liked: Set<Int> = []

    var current: Track? {
        guard queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    /// Tracks still waiting after the current one.
    var remaining: Int {
        max(0, queue.count - index - 1)
    }

    var needsRefill: Bool {
        remaining < Self.queueLow
    }

    var recent: (tracks: [Int], artists: [String]) {
        (tracks: recentTracks, artists: recentArtists)
    }

    static func qualifies(_ candidate: ZenCandidate) -> Bool {
        candidate.signals >= 2 || candidate.sameArtist
    }

    static func score(_ candidate: ZenCandidate) -> Int {
        candidate.signals * 10
            + (candidate.sameArtist ? 15 : 0)
            + (candidate.fromLikes ? 2 : 0)
            + (candidate.fromTracks ? 3 : 0)
    }

    static func artistKey(for track: Track) -> String {
        var key = track.artistKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            key = track.artist
        }
        if let cut = key.firstIndex(where: { $0 == "(" || $0 == "[" }) {
            key = String(key[..<cut])
        }
        return key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    mutating func loadRecent(played: [Int], artists: [String]) {
        recentTracks = []
        recentTrackSet = []
        for id in played {
            if recentTrackSet.insert(id).inserted {
                recentTracks.append(id)
            }
        }
        if recentTracks.count > Self.recentTrackLimit {
            recentTracks.removeFirst(recentTracks.count - Self.recentTrackLimit)
            recentTrackSet = Set(recentTracks)
        }

        recentArtists = []
        for artist in artists {
            let key = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, !recentArtists.contains(key) else { continue }
            recentArtists.append(key)
        }
        if recentArtists.count > Self.artistWindow {
            recentArtists.removeFirst(recentArtists.count - Self.artistWindow)
        }
    }

    mutating func recordStarted(_ track: Track) {
        if let existing = recentTracks.firstIndex(of: track.id) {
            recentTracks.remove(at: existing)
        }
        recentTracks.append(track.id)
        if recentTracks.count > Self.recentTrackLimit {
            recentTracks.removeFirst(recentTracks.count - Self.recentTrackLimit)
        }
        recentTrackSet = Set(recentTracks)

        let artist = Self.artistKey(for: track)
        guard !artist.isEmpty else { return }
        recentArtists.removeAll { $0 == artist }
        recentArtists.append(artist)
        if recentArtists.count > Self.artistWindow {
            recentArtists.removeFirst(recentArtists.count - Self.artistWindow)
        }
    }

    @discardableResult
    mutating func forgetOldestRecent(_ count: Int = 20) -> Int {
        let removed = min(count, recentTracks.count)
        guard removed > 0 else { return 0 }
        recentTracks.removeFirst(removed)
        recentTrackSet = Set(recentTracks)
        return removed
    }

    mutating func begin(likes: [Track]) -> Bool {
        queue = []
        index = 0
        active = false
        loading = false
        serial += 1
        error = nil
        sessionArtists = []
        seen = []
        excluded = []
        liked = Set(likes.map(\.id))
        guard !likes.isEmpty else { return false }
        active = true
        return true
    }

    mutating func beginLoading() {
        loading = true
        error = nil
    }

    mutating func finishLoading(error message: String? = nil) {
        loading = false
        error = message
    }

    /// Stops the current wave and keeps the recent window.
    mutating func stop() {
        queue = []
        index = 0
        active = false
        loading = false
        error = nil
        sessionArtists = []
        seen = []
        excluded = []
        liked = []
    }

    mutating func reset() {
        stop()
    }

    mutating func enqueue(_ candidates: [ZenCandidate]) {
        var scored: [(score: Int, order: Int, candidate: ZenCandidate)] = []
        for (order, candidate) in candidates.enumerated() {
            guard Self.qualifies(candidate), accepts(candidate.track) else { continue }
            scored.append((Self.score(candidate), order, candidate))
        }
        scored.sort { left, right in
            if left.score != right.score { return left.score > right.score }
            return left.order < right.order
        }

        for item in scored {
            guard remaining < Self.queueTarget else { break }
            guard accepts(item.candidate.track) else { continue }
            guard seen.insert(item.candidate.track.id).inserted else { continue }

            let artist = Self.artistKey(for: item.candidate.track)
            if !artist.isEmpty {
                sessionArtists.append(artist)
                if sessionArtists.count > Self.artistWindow {
                    sessionArtists.removeFirst(sessionArtists.count - Self.artistWindow)
                }
            }
            queue.append(item.candidate.track)
        }
    }

    private func acceptsWithoutRecent(_ track: Track) -> Bool {
        guard track.id != 0,
              !track.media.isEmpty,
              track.duration >= 30,
              !seen.contains(track.id),
              !excluded.contains(track.id),
              !liked.contains(track.id) else { return false }
        let artist = Self.artistKey(for: track)
        guard !artist.isEmpty else { return true }
        return !sessionArtists.contains(artist) && !recentArtists.contains(artist)
    }

    private func accepts(_ track: Track) -> Bool {
        acceptsWithoutRecent(track) && !recentTrackSet.contains(track.id)
    }

    /// True when an accepted candidate is rejected only because its id is
    /// still inside the persisted recent window, so forgetting old ids can help.
    func blockedByRecent(_ candidates: [ZenCandidate]) -> Bool {
        candidates.contains { candidate in
            Self.qualifies(candidate)
                && acceptsWithoutRecent(candidate.track)
                && recentTrackSet.contains(candidate.track.id)
        }
    }

    mutating func next() -> Track? {
        guard index + 1 < queue.count else { return nil }
        index += 1
        return current
    }

    mutating func previous() -> Track? {
        guard index > 0 else { return nil }
        index -= 1
        return current
    }

    mutating func skip() -> Track? {
        if let track = current {
            excluded.insert(track.id)
        }
        return next()
    }

    mutating func markFailed() {
        if let track = current {
            excluded.insert(track.id)
        }
    }

    mutating func mergeQueue(_ other: ZenState, forgotten: [Int] = []) {
        if other.queue.count >= queue.count {
            queue = other.queue
            seen = other.seen
            sessionArtists = other.sessionArtists
            dropForgottenRecent(forgotten, keeping: other.recentTracks)
        }
        loading = false
        if index >= queue.count {
            index = max(0, queue.count - 1)
        }
    }

    /// Drops only the forgotten leading entries that are still at the front of
    /// the live history in their original order, stopping at any kept,
    /// concurrently started or replayed/moved track.
    private mutating func dropForgottenRecent(_ forgotten: [Int], keeping keptTracks: [Int]) {
        guard !forgotten.isEmpty else { return }
        var order: [Int: Int] = [:]
        for (position, id) in forgotten.enumerated() where order[id] == nil {
            order[id] = position
        }
        let kept = Set(keptTracks)
        var lastPosition = -1
        var removeCount = 0
        while removeCount < recentTracks.count {
            let id = recentTracks[removeCount]
            guard !kept.contains(id),
                  let position = order[id],
                  position > lastPosition else { break }
            lastPosition = position
            removeCount += 1
        }
        if removeCount > 0 {
            recentTracks.removeFirst(removeCount)
            recentTrackSet = Set(recentTracks)
        }
    }
}
